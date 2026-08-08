// SPDX-License-Identifier: MIT
//
// PS3 Eye demo and benchmark.
//
//   ./capture_demo [--device /dev/videoN] [--width W] [--height H] [--fps N]
//                  [--frames N] [--bayer] [--save out.png] [--flow] [--bench]
//
// --flow   sparse Lucas-Kanade optical flow on the luma view, which is the job
//          this camera is actually good at: high frame rate, low resolution.
// --bench  sweep every mode and print the table in docs/camera-guide.md, so the
//          published numbers can be reproduced on your own hardware.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include <sys/resource.h>

#include "ps3eye.hpp"

#ifdef PS3EYE_WITH_OPENCV
#include <opencv2/imgproc.hpp>
#include <opencv2/imgcodecs.hpp>
#include <opencv2/video/tracking.hpp>
#include <opencv2/features2d.hpp>
#endif

namespace {

struct Stats {
    int frames = 0;
    double fps = 0, mean = 0, sd = 0, p50 = 0, p99 = 0;
    double mbps = 0, cpu_pct = 0;
};

double cpu_seconds() {
    rusage ru{};
    getrusage(RUSAGE_SELF, &ru);
    return ru.ru_utime.tv_sec + ru.ru_utime.tv_usec / 1e6 +
           ru.ru_stime.tv_sec + ru.ru_stime.tv_usec / 1e6;
}

Stats measure(ps3eye::Camera& cam, int n) {
    ps3eye::Frame f;
    for (int i = 0; i < 30; ++i) cam.read(f);   // settle

    std::vector<double> ivl;
    ivl.reserve(static_cast<size_t>(n));
    double first = 0, last = 0, prev = 0;
    unsigned long long bytes = 0;
    int count = 0;
    const double cpu0 = cpu_seconds();

    while (count < n) {
        if (!cam.read(f)) break;
        if (prev > 0) ivl.push_back((f.timestamp - prev) * 1000.0);
        if (count == 0) first = f.timestamp;
        last = f.timestamp;
        prev = f.timestamp;
        bytes += f.size;
        ++count;
    }
    const double cpu = cpu_seconds() - cpu0;

    Stats s;
    s.frames = count;
    // Wall time spans (count-1) intervals, so both rates use the same base.
    const double wall = (last > first) ? (last - first) : 1e-9;
    s.fps = (count - 1) / wall;
    s.mbps = static_cast<double>(bytes) * (count - 1) / count / wall / 1e6;
    s.cpu_pct = 100.0 * cpu / wall;

    if (!ivl.empty()) {
        double sum = 0;
        for (double v : ivl) sum += v;
        s.mean = sum / static_cast<double>(ivl.size());
        double var = 0;
        for (double v : ivl) var += (v - s.mean) * (v - s.mean);
        s.sd = ivl.size() > 1 ? std::sqrt(var / static_cast<double>(ivl.size() - 1)) : 0;
        std::vector<double> sorted = ivl;
        std::sort(sorted.begin(), sorted.end());
        s.p50 = sorted[sorted.size() / 2];
        s.p99 = sorted[static_cast<size_t>(static_cast<double>(sorted.size()) * 0.99)];
    }
    return s;
}

void run_bench(const std::string& dev) {
    struct Mode { int w, h, fps, n; ps3eye::Format fmt; const char* name; };
    const Mode modes[] = {
        {640, 480, 60,  300, ps3eye::Format::YUYV,       "YUYV 640x480@60 "},
        {640, 480, 60,  300, ps3eye::Format::BAYER_GRBG, "GRBG 640x480@60 "},
        {320, 240, 187, 600, ps3eye::Format::YUYV,       "YUYV 320x240@187"},
        {320, 240, 187, 600, ps3eye::Format::BAYER_GRBG, "GRBG 320x240@187"},
    };
    printf("# PS3 Eye benchmark (zero-copy V4L2 mmap)\n");
    printf("# %-18s %8s %10s %8s %8s %8s %9s %7s\n",
           "mode", "fps", "mean ms", "sd ms", "p50", "p99", "MB/s", "CPU");
    for (const auto& m : modes) {
        ps3eye::Camera cam(dev);
        cam.open(m.w, m.h, m.fps, m.fmt);
        cam.set_manual(60, 20);
        Stats s = measure(cam, m.n);
        printf("  %-18s %8.2f %10.3f %8.3f %8.3f %8.3f %9.2f %6.1f%%\n",
               m.name, s.fps, s.mean, s.sd, s.p50, s.p99, s.mbps, s.cpu_pct);
        cam.close();
    }
}

const char* next_arg(int argc, char** argv, int& i, const char* flag) {
    if (i + 1 >= argc) {
        fprintf(stderr, "error: %s needs a value\n", flag);
        std::exit(2);
    }
    return argv[++i];
}

int to_int(const char* s, const char* flag) {
    char* end = nullptr;
    long v = std::strtol(s, &end, 10);
    if (end == s || *end != '\0' || v <= 0) {
        fprintf(stderr, "error: %s needs a positive integer, got '%s'\n", flag, s);
        std::exit(2);
    }
    return static_cast<int>(v);
}

}  // namespace

int main(int argc, char** argv) {
    int W = 640, H = 480, FPS = 60, N = 300;
    bool bayer = false, flow = false, bench = false;
    std::string save, dev;

    for (int i = 1; i < argc; ++i) {
        std::string a = argv[i];
        if (a == "--width")        W = to_int(next_arg(argc, argv, i, "--width"), "--width");
        else if (a == "--height")  H = to_int(next_arg(argc, argv, i, "--height"), "--height");
        else if (a == "--fps")     FPS = to_int(next_arg(argc, argv, i, "--fps"), "--fps");
        else if (a == "--frames")  N = to_int(next_arg(argc, argv, i, "--frames"), "--frames");
        else if (a == "--device")  dev = next_arg(argc, argv, i, "--device");
        else if (a == "--save")    save = next_arg(argc, argv, i, "--save");
        else if (a == "--bayer")   bayer = true;
        else if (a == "--flow")    flow = true;
        else if (a == "--bench")   bench = true;
        else if (a == "-h" || a == "--help") {
            printf("usage: %s [--device N] [--width W] [--height H] [--fps N]\n"
                   "          [--frames N] [--bayer] [--flow] [--save out.png] [--bench]\n",
                   argv[0]);
            return 0;
        } else {
            fprintf(stderr, "unknown argument: %s\n", a.c_str());
            return 2;
        }
    }

    try {
        if (bench) { run_bench(dev); return 0; }

        ps3eye::Camera cam(dev);
        cam.open(W, H, FPS, bayer ? ps3eye::Format::BAYER_GRBG : ps3eye::Format::YUYV);
        cam.set_manual(/*exposure=*/60, /*gain=*/20);

        printf("%s  %dx%d @%d %s (driver reports %.0f fps)\n",
               cam.device().c_str(), cam.width(), cam.height(), FPS,
               bayer ? "BAYER_GRBG" : "YUYV", cam.actual_fps());
        printf("  exposure=%d gain=%d (readback)\n",
               cam.get_ctrl(V4L2_CID_EXPOSURE), cam.get_ctrl(V4L2_CID_GAIN));

#ifdef PS3EYE_WITH_OPENCV
        if (flow && !bayer) {
            ps3eye::Frame f;
            for (int i = 0; i < 30; ++i) cam.read(f);
            cv::Mat prev_gray;
            std::vector<cv::Point2f> pts;
            long tracked = 0;
            int n = 0;
            double t0 = 0, t1 = 0;
            while (n < N) {
                if (!cam.read(f)) break;
                if (n == 0) t0 = f.timestamp;
                t1 = f.timestamp;
                cv::Mat g = cam.gray(f);            // no conversion, just a view
                if (!prev_gray.empty()) {
                    if (pts.size() < 40)
                        cv::goodFeaturesToTrack(prev_gray, pts, 120, 0.01, 8);
                    if (!pts.empty()) {
                        std::vector<cv::Point2f> nxt;
                        std::vector<uchar> st;
                        std::vector<float> err;
                        cv::calcOpticalFlowPyrLK(prev_gray, g, pts, nxt, st, err);
                        std::vector<cv::Point2f> keep;
                        for (size_t k = 0; k < st.size(); ++k)
                            if (st[k]) keep.push_back(nxt[k]);
                        tracked += static_cast<long>(keep.size());
                        pts = keep;
                    }
                }
                prev_gray = g.clone();              // clone: the buffer is recycled
                ++n;
            }
            double wall = (t1 > t0) ? (t1 - t0) : 1e-9;
            printf("  %d frames, %.2f fps with optical flow\n", n, (n - 1) / wall);
            printf("  %.1f points tracked per frame (avg)\n",
                   static_cast<double>(tracked) / std::max(1, n - 1));
            return 0;
        }
#endif

        Stats s = measure(cam, N);
        printf("  %d frames, %.2f fps\n", s.frames, s.fps);
        printf("  interval mean %.3f ms  sd %.3f ms  p50 %.3f  p99 %.3f\n",
               s.mean, s.sd, s.p50, s.p99);
        printf("  payload %.2f MB/s   capture CPU %.1f%% of one core\n",
               s.mbps, s.cpu_pct);

        if (!save.empty()) {
#ifdef PS3EYE_WITH_OPENCV
            ps3eye::Frame f;
            if (cam.read(f)) {
                cv::imwrite(save, cam.bgr(f));
                printf("  wrote %s\n", save.c_str());
            }
#else
            printf("  (rebuild with OpenCV for --save)\n");
#endif
        }
#ifndef PS3EYE_WITH_OPENCV
        if (flow) printf("  (rebuild with OpenCV for --flow)\n");
#endif
        cam.close();
    } catch (const std::exception& e) {
        fprintf(stderr, "error: %s\n", e.what());
        return 1;
    }
    return 0;
}
