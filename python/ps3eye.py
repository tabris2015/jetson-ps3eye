#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""
PlayStation 3 Eye (USB 1415:2000) capture for Linux / Jetson.

Two classes, because there are two genuinely different jobs:

  PS3Eye     - OpenCV-based. Convenient. Needs opencv-python and v4l-utils.
  RawCamera  - zero-copy V4L2 mmap via ctypes. Needs only numpy. This is the
               only way to get the camera's raw Bayer format in Python, and it
               costs about 0.3% of one CPU core.

Three things this wraps up, because all three are easy to get wrong:

1. **Manual exposure/gain.** `exposure` and `gain` read as `inactive` until you
   switch auto off, and that takes TWO controls, not one: `auto_exposure=1`
   (1 means manual, per the standard V4L2 menu) AND `gain_automatic=0`. Left on
   auto, the AE/AGC retunes every frame and your model's inputs drift.

2. **The BGR conversion tax.** OpenCV's default BGR conversion costs roughly 9x
   the capture itself. In YUYV, byte 0 of each pixel is luma, so grayscale --
   what most classical CV actually consumes -- is a free stride-2 slice.

3. **Which /dev/videoN is the camera.** It is not reliably video0 on a board
   with a CSI camera or a second webcam. `find_device()` resolves it by USB
   VID:PID.

Requires the driver: see the repository README (install-ps3eye.sh).
"""
from __future__ import annotations

import ctypes
import fcntl
import glob
import mmap
import os
import select
import shutil
import subprocess

import numpy as np

try:
    import cv2
except ImportError:                       # RawCamera does not need OpenCV
    cv2 = None

VENDOR_ID = "1415"
PRODUCT_ID = "2000"

# (width, height) -> framerates the driver offers
MODES = {
    (640, 480): (60, 50, 40, 30, 15),
    (320, 240): (187, 150, 137, 125, 100, 75, 60, 50, 37, 30),
}


def find_device(default="/dev/video0"):
    """Return the /dev/videoN belonging to the PS3 Eye, by USB VID:PID.

    Falls back to `default` if nothing matches, so single-camera setups keep
    working even if sysfs looks unusual.
    """
    for sysdev in sorted(glob.glob("/sys/class/video4linux/video*")):
        node = "/dev/" + os.path.basename(sysdev)
        path = os.path.realpath(os.path.join(sysdev, "device"))
        # walk up to the USB device node, which is the one carrying idVendor
        while path and path != "/":
            vid = os.path.join(path, "idVendor")
            if os.path.exists(vid):
                try:
                    with open(vid) as f:
                        v = f.read().strip()
                    with open(os.path.join(path, "idProduct")) as f:
                        p = f.read().strip()
                except OSError:
                    break
                if v == VENDOR_ID and p == PRODUCT_ID:
                    return node
                break
            path = os.path.dirname(path)
    return default


def _check_mode(width, height, fps):
    if (width, height) not in MODES:
        raise ValueError(f"unsupported size {width}x{height}; try {list(MODES)}")
    if fps not in MODES[(width, height)]:
        raise ValueError(
            f"{width}x{height} supports {MODES[(width, height)]}, not {fps}")


# ---------------------------------------------------------------------------
# Raw V4L2 mmap capture.
#
# Struct sizes and ioctl numbers were taken from <linux/videodev2.h> on an
# aarch64 board, not assumed. That header is dual-licensed
# (GPL-2.0 WITH Linux-syscall-note) OR BSD-3-Clause precisely so userspace can
# transcribe them; this file relies on the BSD option. See NOTICE.md.
# ---------------------------------------------------------------------------
VIDIOC_S_FMT = 0xC0D05605
VIDIOC_REQBUFS = 0xC0145608
VIDIOC_QUERYBUF = 0xC0585609
VIDIOC_QBUF = 0xC058560F
VIDIOC_DQBUF = 0xC0585611
VIDIOC_STREAMON = 0x40045612
VIDIOC_STREAMOFF = 0x40045613
VIDIOC_S_PARM = 0xC0CC5616

V4L2_BUF_TYPE_VIDEO_CAPTURE = 1
V4L2_MEMORY_MMAP = 1


def _fourcc(s):
    return ord(s[0]) | (ord(s[1]) << 8) | (ord(s[2]) << 16) | (ord(s[3]) << 24)


PIXFMT = {"YUYV": _fourcc("YUYV"), "GRBG": _fourcc("GRBG")}


class _PixFormat(ctypes.Structure):
    _fields_ = [("width", ctypes.c_uint32), ("height", ctypes.c_uint32),
                ("pixelformat", ctypes.c_uint32), ("field", ctypes.c_uint32),
                ("bytesperline", ctypes.c_uint32), ("sizeimage", ctypes.c_uint32),
                ("colorspace", ctypes.c_uint32), ("priv", ctypes.c_uint32),
                ("flags", ctypes.c_uint32), ("ycbcr_enc", ctypes.c_uint32),
                ("quantization", ctypes.c_uint32), ("xfer_func", ctypes.c_uint32)]


class _Format(ctypes.Structure):
    # The fmt union is 200 bytes; sizeof(struct v4l2_format) is 208 on aarch64.
    class _U(ctypes.Union):
        _fields_ = [("pix", _PixFormat), ("raw", ctypes.c_uint8 * 200)]
    _fields_ = [("type", ctypes.c_uint32), ("_pad", ctypes.c_uint32), ("fmt", _U)]


class _RequestBuffers(ctypes.Structure):
    _fields_ = [("count", ctypes.c_uint32), ("type", ctypes.c_uint32),
                ("memory", ctypes.c_uint32), ("capabilities", ctypes.c_uint32),
                ("flags", ctypes.c_uint8), ("reserved", ctypes.c_uint8 * 3)]


class _TimeVal(ctypes.Structure):
    _fields_ = [("tv_sec", ctypes.c_long), ("tv_usec", ctypes.c_long)]


class _TimeCode(ctypes.Structure):
    _fields_ = [("type", ctypes.c_uint32), ("flags", ctypes.c_uint32),
                ("frames", ctypes.c_uint8), ("seconds", ctypes.c_uint8),
                ("minutes", ctypes.c_uint8), ("hours", ctypes.c_uint8),
                ("userbits", ctypes.c_uint8 * 4)]


class _Buffer(ctypes.Structure):
    class _M(ctypes.Union):
        _fields_ = [("offset", ctypes.c_uint32), ("userptr", ctypes.c_ulong),
                    ("planes", ctypes.c_void_p), ("fd", ctypes.c_int32)]
    _fields_ = [("index", ctypes.c_uint32), ("type", ctypes.c_uint32),
                ("bytesused", ctypes.c_uint32), ("flags", ctypes.c_uint32),
                ("field", ctypes.c_uint32), ("_pad", ctypes.c_uint32),
                ("timestamp", _TimeVal), ("timecode", _TimeCode),
                ("sequence", ctypes.c_uint32), ("memory", ctypes.c_uint32),
                ("m", _M), ("length", ctypes.c_uint32),
                ("reserved2", ctypes.c_uint32), ("request_fd", ctypes.c_int32)]


class _CaptureParm(ctypes.Structure):
    _fields_ = [("capability", ctypes.c_uint32), ("capturemode", ctypes.c_uint32),
                ("timeperframe_num", ctypes.c_uint32),
                ("timeperframe_den", ctypes.c_uint32),
                ("extendedmode", ctypes.c_uint32), ("readbuffers", ctypes.c_uint32),
                ("reserved", ctypes.c_uint32 * 4)]


class _StreamParm(ctypes.Structure):
    class _U(ctypes.Union):
        _fields_ = [("capture", _CaptureParm), ("raw", ctypes.c_uint8 * 200)]
    _fields_ = [("type", ctypes.c_uint32), ("parm", _U)]


def _selftest_abi():
    """Sanity-check the transcribed layouts. Cheap; catches a port to a new arch
    before it silently corrupts every frame."""
    problems = []
    for name, struct, expect in (("v4l2_format", _Format, 208),
                                 ("v4l2_buffer", _Buffer, 88),
                                 ("v4l2_requestbuffers", _RequestBuffers, 20),
                                 ("v4l2_streamparm", _StreamParm, 204)):
        got = ctypes.sizeof(struct)
        if got != expect:
            problems.append(f"sizeof({name}) is {got}, expected {expect}")
    return problems


class RawCamera:
    """Zero-copy V4L2 mmap capture. Supports YUYV and GRBG (raw Bayer).

    Frames are numpy views over the driver's buffer and are recycled on the next
    read() -- .copy() anything you keep.
    """

    def __init__(self, device=None, width=640, height=480, fps=60,
                 pixfmt="YUYV", nbuffers=4):
        if pixfmt not in PIXFMT:
            raise ValueError(f"pixfmt must be one of {list(PIXFMT)}")
        _check_mode(width, height, fps)
        problems = _selftest_abi()
        if problems:
            raise RuntimeError("V4L2 ABI mismatch on this platform: " +
                               "; ".join(problems))
        self.node = device or find_device()
        self.width, self.height = width, height
        self.fps, self.pixfmt, self.nbuffers = fps, pixfmt, nbuffers
        self.timestamp = None      # CLOCK_MONOTONIC of the most recent frame
        self.sequence = None
        self.fd = None
        self._maps = []
        self._held = None

    def open(self):
        try:
            self.fd = os.open(self.node, os.O_RDWR | os.O_NONBLOCK)
        except PermissionError as e:
            raise PermissionError(
                f"{self.node}: permission denied. Add yourself to the 'video' "
                f"group (sudo usermod -aG video $USER) and log back in.") from e
        except FileNotFoundError as e:
            raise FileNotFoundError(
                f"{self.node} does not exist -- is the driver installed and the "
                f"camera plugged in? Run ./install-ps3eye.sh --verify") from e

        f = _Format()
        f.type = V4L2_BUF_TYPE_VIDEO_CAPTURE
        f.fmt.pix.width = self.width
        f.fmt.pix.height = self.height
        f.fmt.pix.pixelformat = PIXFMT[self.pixfmt]
        f.fmt.pix.field = 1                                  # V4L2_FIELD_NONE
        fcntl.ioctl(self.fd, VIDIOC_S_FMT, f)
        if f.fmt.pix.pixelformat != PIXFMT[self.pixfmt]:
            raise RuntimeError(
                f"driver refused {self.pixfmt}; is this really a PS3 Eye?")
        self.width, self.height = f.fmt.pix.width, f.fmt.pix.height
        self.sizeimage = f.fmt.pix.sizeimage

        p = _StreamParm()
        p.type = V4L2_BUF_TYPE_VIDEO_CAPTURE
        p.parm.capture.timeperframe_num = 1
        p.parm.capture.timeperframe_den = self.fps
        fcntl.ioctl(self.fd, VIDIOC_S_PARM, p)
        # The driver clamps to the nearest supported rate; report what we got.
        den = p.parm.capture.timeperframe_den or self.fps
        num = p.parm.capture.timeperframe_num or 1
        self.actual_fps = den / num

        rb = _RequestBuffers()
        rb.count, rb.type, rb.memory = self.nbuffers, V4L2_BUF_TYPE_VIDEO_CAPTURE, V4L2_MEMORY_MMAP
        fcntl.ioctl(self.fd, VIDIOC_REQBUFS, rb)

        for i in range(rb.count):
            b = _Buffer()
            b.index, b.type, b.memory = i, V4L2_BUF_TYPE_VIDEO_CAPTURE, V4L2_MEMORY_MMAP
            fcntl.ioctl(self.fd, VIDIOC_QUERYBUF, b)
            mm = mmap.mmap(self.fd, b.length, mmap.MAP_SHARED,
                           mmap.PROT_READ | mmap.PROT_WRITE, offset=b.m.offset)
            self._maps.append(mm)
            fcntl.ioctl(self.fd, VIDIOC_QBUF, b)

        fcntl.ioctl(self.fd, VIDIOC_STREAMON,
                    ctypes.c_int(V4L2_BUF_TYPE_VIDEO_CAPTURE))
        return self

    def read(self, timeout=2.0):
        """Return (ok, frame). frame is a view; self.timestamp holds its
        CLOCK_MONOTONIC capture time."""
        if self._held is not None:
            fcntl.ioctl(self.fd, VIDIOC_QBUF, self._held)
            self._held = None
        r, _, _ = select.select([self.fd], [], [], timeout)
        if not r:
            return False, None
        b = _Buffer()
        b.type, b.memory = V4L2_BUF_TYPE_VIDEO_CAPTURE, V4L2_MEMORY_MMAP
        fcntl.ioctl(self.fd, VIDIOC_DQBUF, b)
        self._held = b
        self.timestamp = b.timestamp.tv_sec + b.timestamp.tv_usec / 1e6
        self.sequence = b.sequence
        buf = self._maps[b.index]
        if self.pixfmt == "YUYV":
            arr = np.frombuffer(buf, dtype=np.uint8, count=self.height * self.width * 2)
            return True, arr.reshape(self.height, self.width, 2)
        arr = np.frombuffer(buf, dtype=np.uint8, count=self.height * self.width)
        return True, arr.reshape(self.height, self.width)

    def frames(self, n=None):
        i = 0
        while n is None or i < n:
            ok, f = self.read()
            if not ok:
                break
            yield f
            i += 1

    def close(self):
        if self.fd is None:
            return
        try:
            fcntl.ioctl(self.fd, VIDIOC_STREAMOFF,
                        ctypes.c_int(V4L2_BUF_TYPE_VIDEO_CAPTURE))
        except OSError:
            pass
        for mm in self._maps:
            try:
                mm.close()
            except BufferError:
                # A frame view handed out by read() is still alive. The mapping
                # is released when that view is garbage collected; the fd below
                # still closes, so nothing leaks permanently.
                pass
        self._maps = []
        os.close(self.fd)
        self.fd = None

    def __enter__(self):
        return self.open()

    def __exit__(self, *exc):
        self.close()
        return False


class PS3Eye:
    """OpenCV capture wrapper. Use as a context manager.

    mode="gray"  -> (H, W)    uint8 luma, a free slice of YUYV   [cheapest]
    mode="yuyv"  -> (H, W, 2) uint8 raw YUYV as delivered
    mode="bgr"   -> (H, W, 3) uint8, OpenCV converts on the CPU  [~9x costlier]
    """

    def __init__(self, device=None, width=640, height=480, fps=60, mode="gray"):
        if cv2 is None:
            raise ImportError("PS3Eye needs opencv-python; use RawCamera instead")
        _check_mode(width, height, fps)
        if mode not in ("gray", "yuyv", "bgr"):
            raise ValueError("mode must be gray, yuyv or bgr")

        self.node = device or find_device()
        self.index = int("".join(c for c in os.path.basename(self.node) if c.isdigit()))
        self.width, self.height, self.fps, self.mode = width, height, fps, mode
        self.cap = None

    # -- V4L2 controls -----------------------------------------------------
    # Via v4l2-ctl rather than cv2.CAP_PROP_*: OpenCV's exposure property is
    # unit-ambiguous across backends, while the raw control is exactly the
    # 0-255 register the driver exposes.
    @staticmethod
    def _require_v4l2ctl():
        if shutil.which("v4l2-ctl") is None:
            raise RuntimeError(
                "v4l2-ctl not found -- install it with: sudo apt install v4l-utils")

    def _ctl(self, **kw):
        if not kw:
            return
        self._require_v4l2ctl()
        args = ",".join(f"{k}={int(v)}" for k, v in kw.items())
        r = subprocess.run(["v4l2-ctl", "-d", self.node, "-c", args],
                           capture_output=True, text=True)
        if r.returncode != 0:
            # Silently ignoring this is how you end up with drifting auto
            # exposure and no idea why.
            raise RuntimeError(
                f"failed to set {args}: {r.stderr.strip() or r.stdout.strip()}")

    def get_control(self, name):
        self._require_v4l2ctl()
        r = subprocess.run(["v4l2-ctl", "-d", self.node, "-C", name],
                           capture_output=True, text=True)
        out = r.stdout.strip()
        return int(out.split(":")[-1]) if ":" in out else None

    def set_manual(self, exposure=60, gain=20, auto_white_balance=False):
        """Lock exposure and gain. exposure 0-255, gain 0-63.

        auto_white_balance: this sensor exposes no manual R/B gains, only this
        boolean. Off gives reproducible frames but a warm colour cast; correct
        that downstream with fixed per-channel gains rather than turning AWB
        back on, if you need both neutral colour and determinism.
        """
        # Order matters: exposure/gain are inactive until auto is off.
        self._ctl(auto_exposure=1, gain_automatic=0,
                  white_balance_automatic=int(auto_white_balance))
        self._ctl(exposure=exposure, gain=gain)
        return self

    def set_auto(self):
        self._ctl(auto_exposure=0, gain_automatic=1, white_balance_automatic=1)
        return self

    # -- lifecycle ---------------------------------------------------------
    def open(self):
        cap = cv2.VideoCapture(self.index, cv2.CAP_V4L2)
        if not cap.isOpened():
            raise RuntimeError(
                f"cannot open {self.node}. Is the driver loaded and are you in "
                f"the 'video' group? Run ./install-ps3eye.sh --verify")
        cap.set(cv2.CAP_PROP_FOURCC, cv2.VideoWriter_fourcc(*"YUYV"))
        cap.set(cv2.CAP_PROP_FRAME_WIDTH, self.width)
        cap.set(cv2.CAP_PROP_FRAME_HEIGHT, self.height)
        cap.set(cv2.CAP_PROP_FPS, self.fps)
        if self.mode in ("gray", "yuyv"):
            cap.set(cv2.CAP_PROP_CONVERT_RGB, 0)   # the whole point
        cap.set(cv2.CAP_PROP_BUFFERSIZE, 2)        # freshest frame, not a backlog
        self.cap = cap

        # Some OpenCV builds ignore CAP_PROP_CONVERT_RGB. If that happens, the
        # "gray" slice below would silently return the BLUE channel of a BGR
        # frame instead of luma -- an error that looks plausible forever.
        if self.mode in ("gray", "yuyv"):
            ok, probe = cap.read()
            if not ok:
                raise RuntimeError(f"{self.node}: opened but no frames")
            if probe.ndim != 3 or probe.shape[2] != 2:
                cap.release()
                self.cap = None
                raise RuntimeError(
                    "this OpenCV build ignores CAP_PROP_CONVERT_RGB "
                    f"(got shape {probe.shape}, expected (H, W, 2)). "
                    "Use mode='bgr', or RawCamera for the cheap path.")
        return self

    def read(self):
        """Return (ok, frame) shaped per `mode`."""
        ok, f = self.cap.read()
        if not ok:
            return False, None
        if self.mode == "gray":
            # YUYV is Y0 U Y1 V; luma is every even byte -> a view, not a copy.
            # OpenCV may recycle its internal buffer, so .copy() if you keep it.
            return True, f[:, :, 0]
        return True, f

    def frames(self, n=None):
        i = 0
        while n is None or i < n:
            ok, f = self.read()
            if not ok:
                break
            yield f
            i += 1

    def release(self):
        if self.cap is not None:
            self.cap.release()
            self.cap = None

    def __enter__(self):
        return self.open()

    def __exit__(self, *exc):
        self.release()
        return False


# ---------------------------------------------------------------------------
# CLI: smoke test and benchmark. `--bench` reproduces the tables in
# docs/camera-guide.md on your own hardware.
# ---------------------------------------------------------------------------
def _bench(args):
    import resource
    import time

    node = args.device or find_device()
    print(f"# PS3 Eye benchmark on {node}")
    print(f"# {os.uname().sysname} {os.uname().release} {os.uname().machine}")
    if cv2 is not None:
        print(f"# OpenCV {cv2.__version__} (cuda devices: "
              f"{cv2.cuda.getCudaEnabledDeviceCount() if hasattr(cv2, 'cuda') else 'n/a'})")
    try:
        with open("/etc/nvpmodel.conf") as f:      # power mode changes CPU numbers
            pass
        mode = subprocess.run(["nvpmodel", "-q"], capture_output=True, text=True)
        if mode.returncode == 0:
            print("# " + " ".join(mode.stdout.split()))
    except (OSError, FileNotFoundError):
        pass
    print()

    print("## Raw V4L2 mmap capture (RawCamera)")
    print(f"  {'mode':<22} {'fps':>8}  {'interval sd':>12}  {'CPU':>6}")
    for pf, w, h, fps, n in (("YUYV", 640, 480, 60, 300),
                             ("GRBG", 640, 480, 60, 300),
                             ("YUYV", 320, 240, 187, 600),
                             ("GRBG", 320, 240, 187, 600)):
        with RawCamera(device=node, width=w, height=h, fps=fps, pixfmt=pf) as cam:
            for _ in range(30):
                cam.read()
            r0 = resource.getrusage(resource.RUSAGE_SELF)
            ivl, prev, first, cnt = [], None, None, 0
            for _ in range(n):
                ok, fr = cam.read()
                if not ok:
                    break
                if prev is not None:
                    ivl.append((cam.timestamp - prev) * 1000.0)
                if first is None:
                    first = cam.timestamp
                prev, cnt = cam.timestamp, cnt + 1
            r1 = resource.getrusage(resource.RUSAGE_SELF)
            wall = (prev - first) or 1e-9
            cpu = (r1.ru_utime - r0.ru_utime) + (r1.ru_stime - r0.ru_stime)
            a = np.array(ivl)
            print(f"  {pf} {w}x{h}@{fps:<4} {cnt/wall:8.2f}  {a.std():10.3f} ms  "
                  f"{100*cpu/wall:5.1f}%")
            del fr

    if cv2 is None:
        print("\n(OpenCV not installed -- skipping the OpenCV comparison)")
        return

    print("\n## OpenCV VideoCapture overhead")
    print(f"  {'mode':<22} {'fps':>8}  {'CPU':>6}")
    for w, h, fps, m, n in ((640, 480, 60, "gray", 240),
                            (640, 480, 60, "bgr", 240),
                            (320, 240, 187, "gray", 600),
                            (320, 240, 187, "bgr", 600)):
        with PS3Eye(device=node, width=w, height=h, fps=fps, mode=m) as cam:
            for _ in range(30):
                cam.read()
            r0 = resource.getrusage(resource.RUSAGE_SELF)
            t0, cnt = time.monotonic(), 0
            for _ in range(n):
                ok, _f = cam.read()
                if ok:
                    cnt += 1
            dt = time.monotonic() - t0
            r1 = resource.getrusage(resource.RUSAGE_SELF)
            cpu = (r1.ru_utime - r0.ru_utime) + (r1.ru_stime - r0.ru_stime)
            print(f"  {w}x{h}@{fps} {m:<8} {cnt/dt:8.2f}  {100*cpu/dt:5.1f}%")

    print("\n## White balance (exposure and gain locked)")
    with PS3Eye(device=node, mode="bgr") as cam:
        for awb in (True, False):
            cam.set_manual(exposure=60, gain=20, auto_white_balance=awb)
            for _ in range(25):
                cam.read()
            acc = []
            for _ in range(30):
                ok, fr = cam.read()
                if ok:
                    acc.append(fr.mean(axis=(0, 1)))
            m = np.array(acc).mean(axis=0)
            print(f"  AWB {'on ' if awb else 'off'}: B={m[0]:6.1f} G={m[1]:6.1f} "
                  f"R={m[2]:6.1f}  R/B={m[2]/max(m[0], 1e-6):.2f}")

    print("\n## Bayer demosaic constant (vs a YUYV reference of the same scene)")
    with RawCamera(device=node, pixfmt="YUYV") as cam:
        for _ in range(30):
            cam.read()
        ok, fr = cam.read()
        ref = cv2.cvtColor(fr, cv2.COLOR_YUV2BGR_YUYV).mean(axis=(0, 1))
        del fr
    with RawCamera(device=node, pixfmt="GRBG") as cam:
        for _ in range(30):
            cam.read()
        ok, raw = cam.read()
        raw = raw.copy()
    ref_rb = ref[2] / max(ref[0], 1e-9)
    print(f"  reference (YUYV->BGR) R/B = {ref_rb:.3f}")
    for name in ("COLOR_BayerGR2BGR", "COLOR_BayerGB2BGR",
                 "COLOR_BayerRG2BGR", "COLOR_BayerBG2BGR"):
        img = cv2.cvtColor(raw, getattr(cv2, name))
        m = img.mean(axis=(0, 1))
        rb = m[2] / max(m[0], 1e-9)
        flag = "  <-- correct" if name == "COLOR_BayerGB2BGR" else ""
        print(f"  {name:<20} B={m[0]:6.1f} G={m[1]:6.1f} R={m[2]:6.1f}  "
              f"R/B={rb:.3f}{flag}")


def main():
    import argparse
    import time

    p = argparse.ArgumentParser(description="PS3 Eye capture / benchmark")
    p.add_argument("--device", default=None, help="default: auto-detect by VID:PID")
    p.add_argument("--width", type=int, default=640)
    p.add_argument("--height", type=int, default=480)
    p.add_argument("--fps", type=int, default=60)
    p.add_argument("--mode", default="gray", choices=["gray", "yuyv", "bgr"])
    p.add_argument("--raw", action="store_true",
                   help="use RawCamera (no OpenCV) instead of PS3Eye")
    p.add_argument("--pixfmt", default="YUYV", choices=["YUYV", "GRBG"],
                   help="with --raw: GRBG is raw Bayer")
    p.add_argument("--frames", type=int, default=300)
    p.add_argument("--save", default=None, help="write the last frame here")
    p.add_argument("--bench", action="store_true",
                   help="run the full characterization")
    a = p.parse_args()

    if a.bench:
        _bench(a)
        return

    node = a.device or find_device()
    if a.raw:
        cam_cm = RawCamera(device=node, width=a.width, height=a.height,
                           fps=a.fps, pixfmt=a.pixfmt)
        label = f"RawCamera {a.pixfmt}"
    else:
        cam_cm = PS3Eye(device=node, width=a.width, height=a.height,
                        fps=a.fps, mode=a.mode)
        label = f"PS3Eye {a.mode}"

    with cam_cm as cam:
        if not a.raw:
            cam.set_manual(exposure=60, gain=20)
        for _ in range(30):
            cam.read()
        t0, last, n = time.monotonic(), None, 0
        for _ in range(a.frames):
            ok, f = cam.read()
            if not ok:
                break
            last, n = f, n + 1
        dt = time.monotonic() - t0
        print(f"{node} {a.width}x{a.height}@{a.fps} {label}: "
              f"{n} frames in {dt:.2f}s = {n/dt:.1f} fps, "
              f"shape={last.shape}, dtype={last.dtype}, mean={last.mean():.1f}")
        if a.save:
            if cv2 is None:
                raise SystemExit("--save needs OpenCV")
            if a.raw and a.pixfmt == "GRBG":
                # NOT COLOR_BayerGR2BGR -- OpenCV names Bayer patterns offset by
                # one row/column from V4L2, so V4L2 GRBG is OpenCV "GB".
                img = cv2.cvtColor(last, cv2.COLOR_BayerGB2BGR)
            elif last.ndim == 3 and last.shape[2] == 2:
                img = cv2.cvtColor(last, cv2.COLOR_YUV2BGR_YUYV)
            else:
                img = last
            cv2.imwrite(a.save, img)
            print("wrote", a.save)
        del last


if __name__ == "__main__":
    main()
