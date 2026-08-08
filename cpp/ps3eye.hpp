// SPDX-License-Identifier: MIT
//
// PlayStation 3 Eye (USB 1415:2000) zero-copy V4L2 capture.
//
// Header-only, no dependencies beyond libc and Linux headers. OpenCV is
// optional and only enables the helpers guarded by PS3EYE_WITH_OPENCV.
//
// Capture costs well under 1% of a core because frames are never copied:
// read() hands back a pointer into the mmap'd buffer, valid until the next
// read().
//
// Requires the driver: see the repository README (install-ps3eye.sh).
#pragma once

#include <algorithm>
#include <cerrno>
#include <climits>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <stdexcept>
#include <string>
#include <vector>

#include <dirent.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/select.h>
#include <sys/stat.h>
#include <time.h>
#include <linux/videodev2.h>

#ifdef PS3EYE_WITH_OPENCV
#include <opencv2/core.hpp>
#include <opencv2/imgproc.hpp>
#endif

namespace ps3eye {

constexpr const char* kVendorId = "1415";
constexpr const char* kProductId = "2000";

enum class Format { YUYV, BAYER_GRBG };

struct Frame {
    const uint8_t* data = nullptr;  // into the mmap'd buffer; valid until next read()
    size_t size = 0;
    double timestamp = 0.0;         // CLOCK_MONOTONIC seconds, set by the kernel
    uint32_t sequence = 0;
    int width = 0, height = 0;
};

namespace detail {

inline std::string read_file(const std::string& path) {
    int fd = ::open(path.c_str(), O_RDONLY);
    if (fd < 0) return {};
    char buf[64];
    ssize_t n = ::read(fd, buf, sizeof buf - 1);
    ::close(fd);
    if (n <= 0) return {};
    while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == ' ')) --n;
    return std::string(buf, static_cast<size_t>(n));
}

inline std::string dirname_of(const std::string& p) {
    auto pos = p.find_last_of('/');
    return pos == std::string::npos ? std::string() : p.substr(0, pos);
}

}  // namespace detail

// Resolve the camera's node by walking sysfs up to the USB device and matching
// VID:PID. /dev/video0 is not reliably this camera on a board that also has a
// CSI camera or a second webcam. Returns "" if not found.
inline std::string find_device() {
    DIR* d = ::opendir("/sys/class/video4linux");
    if (!d) return {};
    std::vector<std::string> nodes;
    while (dirent* e = ::readdir(d)) {
        if (std::strncmp(e->d_name, "video", 5) == 0) nodes.emplace_back(e->d_name);
    }
    ::closedir(d);
    std::sort(nodes.begin(), nodes.end());

    for (const auto& n : nodes) {
        char real[PATH_MAX];
        std::string link = "/sys/class/video4linux/" + n + "/device";
        if (!::realpath(link.c_str(), real)) continue;
        std::string p(real);
        while (!p.empty() && p != "/") {
            struct stat st;
            if (::stat((p + "/idVendor").c_str(), &st) == 0) {
                if (detail::read_file(p + "/idVendor") == kVendorId &&
                    detail::read_file(p + "/idProduct") == kProductId) {
                    return "/dev/" + n;
                }
                break;
            }
            p = detail::dirname_of(p);
        }
    }
    return {};
}

class Camera {
public:
    // Empty device string means "auto-detect, falling back to /dev/video0".
    explicit Camera(std::string dev = "") {
        if (dev.empty()) {
            dev = find_device();
            if (dev.empty()) dev = "/dev/video0";
        }
        dev_ = std::move(dev);
    }
    ~Camera() { close(); }

    Camera(const Camera&) = delete;
    Camera& operator=(const Camera&) = delete;

    // 640x480 accepts 60/50/40/30/15; 320x240 accepts 187/150/137/125/100/75/60/50/37/30.
    void open(int width, int height, int fps, Format fmt = Format::YUYV,
              int nbuffers = 4) {
        fd_ = ::open(dev_.c_str(), O_RDWR | O_NONBLOCK, 0);
        if (fd_ < 0) {
            std::string hint = (errno == EACCES)
                ? " (permission denied — add yourself to the 'video' group)"
                : " (is the driver installed? run ./install-ps3eye.sh --verify)";
            throw std::runtime_error("open " + dev_ + ": " + std::strerror(errno) + hint);
        }

        v4l2_format f{};
        f.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
        f.fmt.pix.width = width;
        f.fmt.pix.height = height;
        f.fmt.pix.pixelformat =
            (fmt == Format::BAYER_GRBG) ? V4L2_PIX_FMT_SGRBG8 : V4L2_PIX_FMT_YUYV;
        f.fmt.pix.field = V4L2_FIELD_NONE;
        if (xioctl(VIDIOC_S_FMT, &f) < 0) throw std::runtime_error("VIDIOC_S_FMT");
        if (f.fmt.pix.pixelformat != ((fmt == Format::BAYER_GRBG)
                                      ? V4L2_PIX_FMT_SGRBG8 : V4L2_PIX_FMT_YUYV)) {
            throw std::runtime_error("driver refused the requested pixel format");
        }
        width_ = static_cast<int>(f.fmt.pix.width);
        height_ = static_cast<int>(f.fmt.pix.height);
        format_ = fmt;

        v4l2_streamparm parm{};
        parm.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
        parm.parm.capture.timeperframe.numerator = 1;
        parm.parm.capture.timeperframe.denominator = static_cast<unsigned>(fps);
        xioctl(VIDIOC_S_PARM, &parm);
        // The driver clamps to the nearest supported rate — read back what we
        // actually got rather than assuming the request was honoured.
        {
            unsigned num = parm.parm.capture.timeperframe.numerator;
            unsigned den = parm.parm.capture.timeperframe.denominator;
            actual_fps_ = (num > 0) ? static_cast<double>(den) / num : fps;
        }

        v4l2_requestbuffers rb{};
        rb.count = static_cast<unsigned>(nbuffers);
        rb.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
        rb.memory = V4L2_MEMORY_MMAP;
        if (xioctl(VIDIOC_REQBUFS, &rb) < 0) throw std::runtime_error("VIDIOC_REQBUFS");

        bufs_.resize(rb.count);
        for (unsigned i = 0; i < rb.count; ++i) {
            v4l2_buffer b{};
            b.type = rb.type; b.memory = rb.memory; b.index = i;
            if (xioctl(VIDIOC_QUERYBUF, &b) < 0) throw std::runtime_error("VIDIOC_QUERYBUF");
            bufs_[i].length = b.length;
            bufs_[i].start = static_cast<uint8_t*>(
                mmap(nullptr, b.length, PROT_READ | PROT_WRITE, MAP_SHARED, fd_, b.m.offset));
            if (bufs_[i].start == MAP_FAILED) throw std::runtime_error("mmap");
            if (xioctl(VIDIOC_QBUF, &b) < 0) throw std::runtime_error("VIDIOC_QBUF");
        }

        v4l2_buf_type t = V4L2_BUF_TYPE_VIDEO_CAPTURE;
        if (xioctl(VIDIOC_STREAMON, &t) < 0) throw std::runtime_error("VIDIOC_STREAMON");
        streaming_ = true;
    }

    // Lock exposure and gain. Without this the AE/AGC retunes every frame and
    // your model's inputs drift. exposure 0-255, gain 0-63.
    //
    // auto_white_balance: this sensor exposes no manual WB gains, only this
    // boolean. Off gives reproducible frames but a warm colour cast; correct it
    // downstream with fixed per-channel gains if you need neutral *and*
    // deterministic colour.
    void set_manual(int exposure = 60, int gain = 20, bool auto_white_balance = false) {
        // Order matters: EXPOSURE and GAIN are inactive until auto is off.
        set_ctrl(V4L2_CID_EXPOSURE_AUTO, V4L2_EXPOSURE_MANUAL);
        set_ctrl(V4L2_CID_AUTOGAIN, 0);
        set_ctrl(V4L2_CID_AUTO_WHITE_BALANCE, auto_white_balance ? 1 : 0);
        set_ctrl(V4L2_CID_EXPOSURE, exposure);
        set_ctrl(V4L2_CID_GAIN, gain);
    }

    void set_auto() {
        set_ctrl(V4L2_CID_EXPOSURE_AUTO, V4L2_EXPOSURE_AUTO);
        set_ctrl(V4L2_CID_AUTOGAIN, 1);
        set_ctrl(V4L2_CID_AUTO_WHITE_BALANCE, 1);
    }

    bool set_ctrl(uint32_t id, int value) {
        v4l2_control c{};
        c.id = id; c.value = value;
        return xioctl(VIDIOC_S_CTRL, &c) == 0;
    }

    int get_ctrl(uint32_t id) {
        v4l2_control c{};
        c.id = id;
        return xioctl(VIDIOC_G_CTRL, &c) == 0 ? c.value : -1;
    }

    // Zero-copy. The returned Frame points into a driver buffer that is recycled
    // on the next call — copy it if you need to keep it.
    bool read(Frame& out, int timeout_ms = 2000) {
        if (fd_ < 0) return false;
        requeue();

        fd_set fds;
        FD_ZERO(&fds);
        FD_SET(fd_, &fds);
        timeval tv{timeout_ms / 1000, (timeout_ms % 1000) * 1000};
        int r = select(fd_ + 1, &fds, nullptr, nullptr, &tv);
        if (r <= 0) return false;

        v4l2_buffer b{};
        b.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
        b.memory = V4L2_MEMORY_MMAP;
        if (xioctl(VIDIOC_DQBUF, &b) < 0) return false;

        held_ = static_cast<int>(b.index);
        out.data = bufs_[b.index].start;
        out.size = b.bytesused;
        out.timestamp = b.timestamp.tv_sec + b.timestamp.tv_usec / 1e6;
        out.sequence = b.sequence;
        out.width = width_;
        out.height = height_;
        return true;
    }

    void close() {
        if (fd_ < 0) return;
        if (streaming_) {
            v4l2_buf_type t = V4L2_BUF_TYPE_VIDEO_CAPTURE;
            xioctl(VIDIOC_STREAMOFF, &t);
            streaming_ = false;
        }
        for (auto& b : bufs_)
            if (b.start && b.start != MAP_FAILED) munmap(b.start, b.length);
        bufs_.clear();
        ::close(fd_);
        fd_ = -1;
    }

    const std::string& device() const { return dev_; }
    int width() const { return width_; }
    int height() const { return height_; }
    double actual_fps() const { return actual_fps_; }
    Format format() const { return format_; }

#ifdef PS3EYE_WITH_OPENCV
    // Grayscale with no conversion: in YUYV, luma is byte 0 of each pixel, so a
    // stride-2 view over the mmap'd buffer is already the luma plane.
    cv::Mat gray(const Frame& f) const {
        cv::Mat yuyv(f.height, f.width, CV_8UC2, const_cast<uint8_t*>(f.data));
        cv::Mat out;
        cv::extractChannel(yuyv, out, 0);
        return out;
    }
    // Wraps without copying — only valid until the next read().
    cv::Mat raw(const Frame& f) const {
        int type = (format_ == Format::BAYER_GRBG) ? CV_8UC1 : CV_8UC2;
        return cv::Mat(f.height, f.width, type, const_cast<uint8_t*>(f.data));
    }
    cv::Mat bgr(const Frame& f) const {
        cv::Mat out;
        if (format_ == Format::BAYER_GRBG)
            // NOT COLOR_BayerGR2BGR. OpenCV names a Bayer pattern by the 2x2
            // tile starting one row and one column in, so V4L2's SGRBG8 is
            // OpenCV's "GB". The same-looking GR constant silently swaps R and B.
            cv::cvtColor(raw(f), out, cv::COLOR_BayerGB2BGR);
        else
            cv::cvtColor(raw(f), out, cv::COLOR_YUV2BGR_YUYV);
        return out;
    }
#endif

private:
    struct Buf { uint8_t* start = nullptr; size_t length = 0; };

    int xioctl(unsigned long req, void* arg) {
        int r;
        do { r = ioctl(fd_, req, arg); } while (r == -1 && errno == EINTR);
        return r;
    }

    void requeue() {
        if (held_ < 0) return;
        v4l2_buffer b{};
        b.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
        b.memory = V4L2_MEMORY_MMAP;
        b.index = static_cast<uint32_t>(held_);
        xioctl(VIDIOC_QBUF, &b);
        held_ = -1;
    }

    std::string dev_;
    int fd_ = -1;
    int width_ = 0, height_ = 0;
    int held_ = -1;
    bool streaming_ = false;
    double actual_fps_ = 0.0;
    Format format_ = Format::YUYV;
    std::vector<Buf> bufs_;
};

}  // namespace ps3eye
