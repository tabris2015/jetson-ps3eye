# PS3 Eye: measured specs and how to use it

Companion to [driver.md](driver.md), which covers getting the driver installed.
This one answers: **what is this camera actually capable of, and how do I use it
from Python and C++?**

## Measured on

Every number below was measured on:

| | |
|---|---|
| Board | Jetson Orin Nano 8 GB devkit, module p3767-0005, carrier p3768-0000 |
| Software | JetPack 7.2 / L4T R39.2.0, kernel `6.8.12-1021-tegra`, gcc 13.3.0 |
| Power mode | `MAXN_SUPER` (GPU 1020 MHz), `jetson_clocks` **not** applied |
| OpenCV | 4.8.0 (NVIDIA build, no CUDA support compiled in) |
| Date | 2026-08-08 |
| Bus | camera alone on the USB 2.0 root hub, board otherwise idle |

Those last two rows matter more than they look. **CPU percentages roughly double
between the 15 W and MAXN_SUPER power modes**, and the frame-loss behaviour in
§5.4 depends on the bus being quiet.

Reproduce all of it on your own hardware:

```sh
python3 python/ps3eye.py --bench          # needs numpy; OpenCV optional
./build/capture_demo --bench              # C++ zero-copy path
```

---

## 1. Specs

### 1.1 Sensor and optics

| | |
|---|---|
| Sensor | OmniVision **OV772x**. The driver probes the sensor ID and selects OV772x as the fallback when it is *not* an OV767x — so strictly, this confirms "not OV767x" |
| Bridge | OmniVision **OV534**, USB 2.0, vendor-specific class `0xff`, **bulk** transfers |
| Shutter | **Rolling.** Not global — see §5.3 |
| Optical format | 1/4″, ~6 µm pixels *(datasheet)* |
| Lens | Manual two-position ring on the bezel: **56°** and **75°** diagonal *(datasheet)*. A physical switch, not software |
| Mic array | 4-channel, USB Audio Class, works with stock `snd-usb-audio` — see §5.5 |
| Bus | USB 2.0 High Speed (480 Mb/s) |

### 1.2 Modes — all measured

| Resolution | Format | Rate | Achieved | Interval sd | Bandwidth | Capture CPU |
|---|---|---|---|---|---|---|
| 640×480 | YUYV | 60 | **60.02 fps** | 0.025 ms | 36.8 MB/s | 0.3% |
| 640×480 | GRBG raw Bayer | 60 | **60.02 fps** | 0.025 ms | **18.4 MB/s** | 0.3% |
| 320×240 | YUYV | 187 | **187.35 fps** | **0.009 ms** | 28.8 MB/s | 0.2% |
| 320×240 | GRBG raw Bayer | 187 | **187.35 fps** | 0.013 ms | **14.4 MB/s** | 0.2% |

Other rates the driver offers: 640×480 at 50/40/30/15; 320×240 at
150/137/125/100/75/60/50/37/30. Requesting an unlisted rate silently clamps —
`python/ps3eye.py` raises instead.

"Capture CPU" is percent of **one** core (the board has six), measured with
`getrusage` in the capturing process using zero-copy mmap. Byte counts came out
exact in every run — no dropped frames in any mode, on an idle bus.

### 1.3 Latency

`DQBUF` returns **0.017–0.020 ms** (mean) after the kernel's buffer timestamp, so
driver→application costs essentially nothing.

That is *not* glass-to-application latency, which has **not** been measured here —
doing it honestly needs an LED and a scope. Expect roughly
`exposure + sensor readout + USB transfer + ~0.02 ms`, i.e. on the order of one
frame period (16.7 ms at 60 fps, 5.3 ms at 187 fps) plus the exposure time. The
useful takeaway is that the software adds nothing measurable; the sensor and the
bus set the floor.

### 1.4 Controls

| Control | Range | Notes |
|---|---|---|
| `exposure` | 0–255 | **Inactive until `auto_exposure=1`.** Monotonic: image mean 13.2 → 218.6 across the range |
| `gain` | 0–63 | **Inactive until `gain_automatic=0`.** Monotonic: 51.3 → 236.6 |
| `brightness` | 0–255 | default 0 |
| `contrast` | 0–255 | default 32 |
| `saturation` | 0–255 | default 64 |
| `hue` | −90–90 | |
| `sharpness` | 0–63 | default 0 |
| `white_balance_automatic` | bool | **the only WB control — no manual R/B gains.** See §5.2 |
| `auto_exposure` | menu | 0 = Auto, 1 = Manual. That is the standard V4L2 menu, not a quirk of this camera — but it does surprise people |
| `gain_automatic` | bool | separate from `auto_exposure`; you must set **both** |
| `horizontal_flip` / `vertical_flip` | bool | free, done on the sensor |
| `power_line_frequency` | Disabled / **50 Hz only** | see §5.6 — this matters if you are on 60 Hz mains |

**No ROI or cropping.** `VIDIOC_G_SELECTION` and `VIDIOC_G_CROP` both return
`Inappropriate ioctl for device`, so windowing must happen after capture.

---

## 2. Python

`python/ps3eye.py` is a single self-contained file. `RawCamera` needs only
**numpy**; `PS3Eye` additionally needs **opencv-python** and **v4l-utils**
(`sudo apt install v4l-utils`), because it sets controls via `v4l2-ctl`.

### 2.1 The easy path — OpenCV

```python
from ps3eye import PS3Eye

with PS3Eye(width=640, height=480, fps=60, mode="gray") as cam:
    cam.set_manual(exposure=60, gain=20)      # lock AE/AGC — see §5.1
    for frame in cam.frames(300):
        ...                                    # (480, 640) uint8
```

`mode="gray"` is the one to reach for. In YUYV, luma is byte 0 of every pixel, so
grayscale is a **stride-2 view with no conversion** — and grayscale is what
optical flow, feature detection, ArUco and most classical CV actually consume.
Measured at 640×480@60:

| `mode` | Output | CPU |
|---|---|---|
| `"gray"` | `(H, W)` luma | **~2%** |
| `"yuyv"` | `(H, W, 2)` raw | ~2% |
| `"bgr"` | `(H, W, 3)` | **18.3%** (26.5% at 187 fps) |

OpenCV's default BGR conversion costs roughly 9× the capture itself. Ask for BGR
only when you need colour.

The device is found by USB VID:PID, not hardcoded to `/dev/video0`:

```python
from ps3eye import find_device
print(find_device())        # e.g. /dev/video2 on a board with a CSI camera
```

### 2.2 The fast path — raw V4L2, no OpenCV

Use `RawCamera` for raw Bayer or the lowest possible overhead. It is zero-copy
mmap driven by `ctypes`, and it is the **only** way to get Bayer in Python:
OpenCV's `VideoCapture` cannot stream this camera's Bayer format at all (it
returns a flat, all-zero buffer), and the plain `read()` interface sustains only
~40 fps.

```python
from ps3eye import RawCamera

with RawCamera(width=320, height=240, fps=187, pixfmt="GRBG") as cam:
    for _ in range(600):
        ok, frame = cam.read()      # (240, 320) uint8 Bayer
        if not ok:
            break
        ts = cam.timestamp          # CLOCK_MONOTONIC, set by the kernel
```

Measured: **187.4 fps at under 1% CPU**, interval sd 0.013 ms. Frames are views
over the driver's buffer and are recycled on the next `read()` — `.copy()`
anything you keep.

### 2.3 Demosaicing raw Bayer

```python
import cv2
bgr = cv2.cvtColor(frame, cv2.COLOR_BayerGB2BGR)   # NOT BayerGR — see §6
```

---

## 3. C++

`cpp/ps3eye.hpp` is header-only and depends only on libc and Linux headers.
OpenCV is optional and only enables the `gray()`/`bgr()` helpers.

```cpp
#include "ps3eye.hpp"

ps3eye::Camera cam;                  // auto-detects the node by VID:PID
cam.open(320, 240, 187, ps3eye::Format::YUYV);
cam.set_manual(/*exposure=*/60, /*gain=*/20);

ps3eye::Frame f;
while (cam.read(f)) {
    // f.data points into the mmap'd buffer, valid until the next read()
    // f.timestamp is CLOCK_MONOTONIC seconds, set by the kernel
    cv::Mat gray = cam.gray(f);      // no conversion, just a view
}
```

### 3.1 Building

```sh
cmake -S cpp -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j4
```

`cmake` is not installed on a stock JetPack 7.2 board *(checked 2026-08)*:
`sudo apt install cmake`.

### 3.2 The OpenCV pkg-config trap

**`pkg-config --cflags opencv4` returns a path that does not exist on JetPack**
*(checked 2026-08, JetPack 7.2 — NVIDIA may fix this)*. The shipped `.pc` file was
built with `prefix=/usr/local` while the files are installed under `/usr`:

```
$ pkg-config --cflags opencv4
-I/usr/local/include/opencv4          # this directory does not exist
$ ls -d /usr/include/opencv4          # the headers are actually here
```

So the usual `g++ $(pkg-config --cflags --libs opencv4)` fails with
`fatal error: opencv2/core.hpp: No such file or directory`.

**Use CMake** — `/usr/lib/cmake/opencv4/OpenCVConfig.cmake` derives its paths from
its own location and resolves correctly, which is why the supplied CMakeLists
just works. If you must use `g++` directly:

```sh
g++ -O2 -std=c++17 -I cpp -DPS3EYE_WITH_OPENCV -o demo cpp/capture_demo.cpp \
    -I/usr/include/opencv4 -L/usr/lib \
    -lopencv_core -lopencv_imgproc -lopencv_imgcodecs -lopencv_video -lopencv_features2d
```

Note `-L/usr/lib`, not the multiarch directory: on this image NVIDIA's OpenCV
**4.8.0** is in `/usr/lib` (`libopencv_core.so.408`) while Ubuntu's **4.6** — if
you have also installed it — sits in `/usr/lib/aarch64-linux-gnu`. Getting this
wrong links you against 4.6 silently.

### 3.3 Worked example

`capture_demo --flow` runs sparse Lucas-Kanade optical flow on the luma view.
Measured at 320×240@187 it holds **186.9 fps while tracking ~120 points per
frame** — the flow is nearly free at this resolution, which is the whole argument
for this camera.

---

## 4. GPU and pipeline integration

| Path | State *(JetPack 7.2, 2026-08)* |
|---|---|
| **GStreamer → NVMM** | Works: `v4l2src ! video/x-raw,format=YUY2,width=640,height=480,framerate=60/1 ! nvvidconv ! video/x-raw(memory:NVMM),format=NV12` — the route into DeepStream/NVMM. The caps are not optional; without them it negotiates 30 fps |
| **GStreamer → Bayer** | **Not available.** `v4l2src` advertises only `YUY2`; `video/x-bayer` fails to link. Bayer is V4L2-only |
| **`cv2.cuda`** | **Unavailable — device count 0.** The system OpenCV 4.8.0 is built without CUDA |
| **VPI** | 4.1.3 present, `CUDA`/`VIC`/`CPU` backends usable (`PVA` warns — the Orin Nano has no PVA hardware) |

For CUDA-accelerated CV the system OpenCV will not do — build your own, or hand
frames to VPI or PyTorch. Since capture is zero-copy and costs under 1% of a core,
the sane architecture is **capture raw → upload → do everything on the GPU**.

---

## 5. Getting good data out of it

### 5.1 Always lock exposure and gain

On auto, the AE/AGC retunes every frame and your model's input distribution
drifts with the scene. It takes two controls, and `exposure`/`gain` are inactive
until both are set:

```sh
v4l2-ctl -d /dev/video0 -c auto_exposure=1,gain_automatic=0
v4l2-ctl -d /dev/video0 -c exposure=60,gain=20
```

Measured effect: with AE/AGC off, 20 consecutive frames of a static scene had a
mean of 136.464 with **sd 0.113** — reproducible. Both controls are monotonic
over their full range, so simple closed-loop control works if you want to target
a brightness yourself.

### 5.2 White balance is the awkward one

There is only `white_balance_automatic` — **no manual R/B gain controls at all**.
Measured on a static scene with exposure and gain locked:

| | B | G | R | R/B |
|---|---|---|---|---|
| AWB **on** | 178.7 | 177.5 | 174.9 | **0.98** (neutral) |
| AWB **off** | 74.3 | 152.6 | 182.5 | **2.46** (strong warm cast) |

So the camera gives you neutral colour *or* determinism, not both. For ML the
right answer is usually **AWB off plus a fixed per-channel correction**, measured
once against a grey card under your actual lighting: that keeps frames
reproducible and gets the colour back. Grayscale pipelines can ignore all of this.

### 5.3 It is a rolling shutter

Worth being blunt, because 187 fps invites the opposite assumption: a high frame
*rate* is not a short *exposure*, and rows are still read out sequentially. Fast
lateral motion will skew. What this camera gives you cheaply is **temporal
resolution** — tracking, optical flow, gesture, latency-sensitive control loops —
not motion freezing. If you need a true global shutter, this is the wrong sensor.

### 5.4 187 fps needs bright light

At 320×240@187 the frame period is 5.3 ms, so exposure cannot exceed that. Indoors
under ordinary lighting the AE runs out of exposure, pins gain at maximum, and the
result is dark and noisy — which reads as "something is broken" on a first try. It
is not. Use the 187 fps mode in bright light, or accept 60 fps.

### 5.5 Bandwidth, and why two cameras is the wrong plan

640×480@60 YUYV is **36.8 MB/s**. Raw Bayer halves that to 18.4 MB/s, because the
OV534 sends YUYV at 2 bytes/pixel versus Bayer's 1 — so **raw Bayer is the
bandwidth-headroom format**, and you were probably going to demosaic on the GPU
anyway.

The driver uses **bulk** transfers (`bulk_size = 16384`, `bulk_nurbs = 2`), not
isochronous. Two consequences that matter:

- Bulk bandwidth is **not reserved**. Under contention you do not get a clean
  error — you get **silent frame loss**. A USB SSD on the same bus (common on
  Jetsons that boot from USB storage) will quietly steal from the camera.
- Only ~32 KB is in flight, about 0.9 ms of buffering at 37 MB/s. All the
  "byte-exact, no dropped frames" results above are **idle-bus** results.

### 5.6 The flicker filter is 50 Hz only

`power_line_frequency` offers only `Disabled` and `50 Hz` — the driver caps the
menu there. **If you are on 60 Hz mains (the Americas, Japan, parts of Asia) you
cannot enable a correct banding filter**, so flicker banding under artificial
light is not fixable through this control. Work around it by choosing an exposure
that is a multiple of 1/120 s, or by using continuous lighting.

### 5.7 The microphone array is free and nobody mentions it

The 4-mic array needs no driver work at all. For beamforming or direction-of-
arrival experiments this is a genuine 4-channel array at the price of a used
game accessory:

```sh
arecord -l                                    # find the card name
arecord -D plughw:CameraB409241,0 -c 4 -f S16_LE -r 16000 -d 5 test.wav
```

---

## 6. V4L2 `GRBG` is OpenCV `COLOR_BayerGB2BGR`, not `COLOR_BayerGR2BGR`

This applies to **every** V4L2 Bayer camera, not just this one, and it fails
silently.

OpenCV names a Bayer pattern by the 2×2 tile starting one row and one column into
the array, so its labels are offset by one from V4L2's. Using the same-looking
`GR` constant swaps red and blue — producing a picture that looks plausible until
you notice everything warm has gone blue.

Verified empirically rather than by reading the convention: the same scene was
captured in YUYV (reference) and in Bayer, then all four constants were compared
against the reference's channel ratio.

| Constant | B | G | R | R/B | vs reference (R/B 3.164) |
|---|---|---|---|---|---|
| `COLOR_BayerGR2BGR` | 156.8 | 135.9 | 86.8 | 0.554 | inverted |
| **`COLOR_BayerGB2BGR`** | 86.8 | 135.9 | **156.8** | **1.806** | **correct** |
| `COLOR_BayerRG2BGR` | 136.4 | 121.6 | 135.5 | 0.993 | washed out |
| `COLOR_BayerBG2BGR` | 135.5 | 121.6 | 136.4 | 1.007 | washed out |

The ratio does not match the reference exactly because the YUYV path has the
bridge's own colour processing applied while raw Bayer does not — but the channel
ordering is unambiguous. Reproduce it with `python3 python/ps3eye.py --bench`.

---

## 7. Choosing a mode

| If you want | Use |
|---|---|
| Classical CV (flow, tracking, ArUco, features) | 320×240@187 or 640×480@60, grayscale — luma is free |
| Highest temporal resolution | 320×240 @ 187 fps, **in bright light** |
| Best detail | 640×480 @ 60 fps |
| Colour for a model | YUYV → BGR, or Bayer + GPU demosaic; fix WB per §5.2 |
| Lowest bandwidth | raw `GRBG` — half the bytes |
| Lowest CPU | `RawCamera` (Python) or `ps3eye::Camera` (C++) — both under 1% of a core |
