# Troubleshooting

Start here:

```sh
./install-ps3eye.sh --verify
```

That prints the whole picture — kernel, driver state, ACL state, taint, whether
the camera is on the bus, which node it resolved to. Include its output in any
bug report.

---

### The camera shows in `lsusb` but there is no `/dev/video*`

That is the problem this repository exists to fix. The PS3 Eye is not a UVC
camera, and JetPack ships `# CONFIG_USB_GSPCA is not set`. Run
`./install-ps3eye.sh`. Background in [driver.md](driver.md).

### Another USB camera enumerates but produces no video node

Check its interface class:

```sh
lsusb -t
```

`Class=Video` means UVC and should work out of the box. `Class=Vendor Specific
Class` means it needs a gspca-family driver, which JetPack does not build. The
same recipe applies with a different sensor `.c` file, but only the PS3 Eye is
tested here.

### `modprobe`/`modinfo` says "Module not found" for modules that plainly exist

Non-root only, and it affects **every** module on the machine, not just this one.
A `depmod` run rewrote `modules.dep` and `modules.alias` as `0640` because
`/lib/modules/<kver>` carries a default ACL with `other::---`.

```sh
sudo chmod 0644 /lib/modules/$(uname -r)/modules.*     # symptom
./install-ps3eye.sh --fix-acl                          # cause
```

Full explanation in [driver.md](driver.md).

### `gspca_main: Unknown symbol vb2_vmalloc_memops`

`videobuf2_vmalloc` is not loaded. It is built on Jetson but nothing else pulls
it in. `depmod` fixes it permanently, which the installer does — so if you are
seeing this you probably loaded a `.ko` by hand with `insmod`. Use `modprobe`.

### It worked, then a kernel upgrade broke it

Expected without DKMS: a new kernel means a new `updates/` directory and a
vermagic mismatch.

```sh
./install-ps3eye.sh --force
```

Install `dkms` first (`sudo apt install dkms`) and the installer will register
with it, so future upgrades rebuild automatically.

### `Permission denied` opening `/dev/video0`

You are not in the `video` group:

```sh
sudo usermod -aG video $USER      # then log out and back in
```

Note that a desktop session grants a per-seat ACL on the video node, so the same
board can work locally and fail over SSH.

### `/dev/video0` is not my camera

It will not be, on a board with a CSI camera or a second webcam. Both examples
resolve the node by USB VID:PID rather than assuming. For a stable name:

```sh
./install-ps3eye.sh --udev        # gives you /dev/ps3eye
```

### `fatal error: opencv2/core.hpp: No such file or directory`

JetPack's `opencv4.pc` declares `prefix=/usr/local`, which does not exist. Use
CMake's `find_package(OpenCV)`, which resolves correctly, or pass
`-I/usr/include/opencv4 -L/usr/lib` by hand. See
[camera-guide.md §3.2](camera-guide.md).

### Colours look wrong — everything warm has gone blue

You demosaiced raw Bayer with `COLOR_BayerGR2BGR`. V4L2's `GRBG` is OpenCV's
**`COLOR_BayerGB2BGR`**; the naming is offset by one row and column. See
[camera-guide.md §6](camera-guide.md).

### Colours are washed out or too warm, and drift between frames

Two separate things:

- **Drift** means auto exposure/gain is still on. Locking it takes *two*
  controls: `auto_exposure=1` (1 means manual) **and** `gain_automatic=0`.
- **A fixed warm cast** is what you get with AWB off — this sensor has no manual
  white balance gains. Correct it downstream with fixed per-channel gains. See
  [camera-guide.md §5.2](camera-guide.md).

### The 187 fps mode is dark and noisy

Not a fault. At 187 fps the exposure ceiling is 5.3 ms, so indoors the AE runs out
of exposure and pins the gain. That mode needs bright light. See
[camera-guide.md §5.4](camera-guide.md).

### Horizontal banding under artificial light

The driver's flicker filter offers `Disabled` and `50 Hz` only. On 60 Hz mains
there is no correct setting — choose an exposure that is a multiple of 1/120 s,
or use continuous lighting. See [camera-guide.md §5.6](camera-guide.md).

### Frames are dropping, but only sometimes

The driver uses bulk transfers, so bandwidth is not reserved and contention
causes silent frame loss rather than an error. Check what else is on the same USB
bus (`lsusb -t`) — a USB SSD is the usual culprit. 640×480@60 YUYV is 36.8 MB/s;
switching to raw Bayer halves it. See [camera-guide.md §5.5](camera-guide.md).

### The installer says a source hash is not in the allowlist

Usually just a kernel newer than this release knows about. The installer prints
the hash it got. Please open an issue with `--verify` output so the allowlist can
be extended. To proceed anyway:

```sh
./install-ps3eye.sh --accept-unverified
```

Be aware that sources from a kernel far from yours may build and then fail to
load, or not build at all.

### The installer refuses because the script was piped into bash

`curl … | bash` cannot work here: bash is reading the script from stdin and
interactive `sudo` needs stdin too. Download it first, then run it.

### Secure Boot / lockdown

The installer refuses to build when module signature enforcement is on, because
the result could not be loaded. Either enroll a MOK and sign the modules with
`/lib/modules/$(uname -r)/build/scripts/sign-file`, or disable Secure Boot.
