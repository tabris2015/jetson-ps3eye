# Why the PS3 Eye needs a driver, and what the installer does

## The short version

The PlayStation 3 Eye is not a UVC camera. Its video interface is
**vendor-specific** (USB interface class `0xff`, driven by an OmniVision OV534
bridge), so `uvcvideo` will never bind to it. It needs `gspca_ov534`, and JetPack
ships:

```
$ zcat /proc/config.gz | grep GSPCA
# CONFIG_USB_GSPCA is not set
```

So the camera enumerates, draws power, and produces no video node. Nothing in
userspace can fix that. The kernel's own help text for the missing option names
this exact camera:

```
config USB_GSPCA_OV534
	tristate "OV534 OV772x USB Camera Driver"
	  Say Y here if you want support for cameras based on the OV534 chip
	  and sensor OV772x (e.g. Sony Playstation EYE)
```

`CONFIG_USB_VIDEO_CLASS=m` *is* set, which is why an ordinary UVC webcam just
works on the same board and this one does not.

**Verified on** a Jetson Orin Nano 8 GB devkit (module p3767-0005, carrier
p3768-0000), JetPack 7.2 / L4T R39.2.0, kernel `6.8.12-1021-tegra`, on
2026-08-08. It should work on any Linux with kernel headers available and
`CONFIG_USB_GSPCA` unset; see the compatibility notes in the
[README](../README.md).

## What the board looks like before the fix

The camera is on the bus:

```
$ lsusb
Bus 001 Device 004: ID 1415:2000 ... Sony Playstation Eye
```

But there is no video node:

```
$ ls /dev/video*
ls: cannot access '/dev/video*': No such file or directory
```

The reason is one level down. The device exposes **three** interfaces and only
two get claimed:

```
$ lsusb -t
Port 001: Dev 004, If 0, Class=Vendor Specific Class, Driver=[none], 480M
Port 001: Dev 004, If 1, Class=Audio,                 Driver=snd-usb-audio, 480M
Port 001: Dev 004, If 2, Class=Audio,                 Driver=snd-usb-audio, 480M
```

Interface 0 is the video path — class `0xff`, so `uvcvideo` ignores it.
Interfaces 1 and 2 are the **4-microphone array**, which *is* USB Audio Class
compliant and therefore already works with the stock driver:

```
$ cat /proc/asound/cards
 2 [CameraB409241  ]: USB-Audio - USB Camera-B4.09.24.1
```

Only video was ever missing. See [camera-guide.md](camera-guide.md) for how to
use the mics.

## What the installer does

```sh
./install-ps3eye.sh
```

Roughly two minutes of build time once kernel headers are installed. No device
tree, no overlay, no reboot — this is a plain USB device that never touches the
Tegra camera subsystem (no VI, no ISP, no Argus).

Four things are worth knowing about how it works.

### 1. The sources are downloaded, not shipped

Your distribution's `linux-headers` package contains the directory structure,
`Makefile` and `Kconfig` for gspca, but no driver `.c` files — that is how
headers packages work everywhere, not a JetPack quirk. So the sources come from
the upstream stable tree at the tag matching your kernel:

```
gspca.c  gspca.h  autogain_functions.c  ov534.c
```

There is no `autogain_functions.h` upstream; its prototypes live in `gspca.h`.

Each file's SHA-256 is checked against [`sources.sha256`](../sources.sha256)
before anything is compiled. Matching is by **content**, not by tag, because
these files change very rarely — `autogain_functions.c` is byte-identical from
v5.10 through v6.16. If your kernel yields an unlisted hash the installer stops
and prints it; that usually just means a newer kernel than this release knows
about.

This also keeps the licensing clean: the driver is GPL-2.0-or-later and this
repository redistributes none of it. See [NOTICE.md](../NOTICE.md).

### 2. Two modules, and the object mapping matters

`gspca_ov534` is only the sensor front-end; the core is a separate module. The
mapping comes from the kernel's own gspca Makefile:

```make
gspca_main-objs  := gspca.o autogain_functions.o
gspca_ov534-objs := ov534.o
```

### 3. `videobuf2_vmalloc` has to be loadable

This is the one genuine stumble. Loading `gspca_main` directly fails with:

```
gspca_main: Unknown symbol vb2_vmalloc_memops (err -2)
```

followed by six cascading unknown symbols from `gspca_ov534`, which looks far
worse than it is. `videobuf2_vmalloc` is built (`=m`) but nothing else on a
Jetson pulls it in — the Tegra camera stack uses `videobuf2_dma_contig` instead.
Installing into `/lib/modules/<kver>/updates/ps3eye/` and running `depmod` makes
the dependency resolve permanently. The installer checks for the symbol during
preflight so you get a clear message instead of that cascade.

### 4. Autoload needs no configuration

After `depmod`, the module's `MODULE_DEVICE_TABLE` gives udev everything it
needs:

```
alias usb:v1415p2000d*dc*dsc*dp*ic*isc*ip*in* gspca_ov534
```

Verified by unloading both modules and running
`udevadm trigger --action=add --subsystem-match=usb`: the driver reloads and the
video node reappears on its own. Plugging the camera into a freshly booted board
needs no manual step.

Pass `--udev` if you also want a stable `/dev/ps3eye` symlink — worth it if the
board has a CSI camera or a second webcam, because `/dev/video0` is then not
necessarily this camera.

## A `depmod` side effect that affects the whole machine

Worth reading even if you never touch this camera.

NVIDIA's JetPack images ship `/lib/modules/<kver>/` carrying a POSIX **default
ACL** with `other::---`, plus a stale uid left over from their build host:

```
$ getfacl -d /lib/modules/$(uname -r)
user::rwx
user:1002:rwx
group::r-x
mask::rwx
other::---
```

Files laid down when the image was built are `0644`, but **anything created
later inherits that default**. So any `depmod -a` — for this driver, for any DKMS
package, or as part of a kernel upgrade — rewrites `modules.dep` and
`modules.alias` as `0640 root:root`, and every non-root `modprobe`/`modinfo` on
the machine then fails with a misleading message:

```
$ modprobe --show-depends gspca_ov534
modprobe: FATAL: Module gspca_ov534 not found in directory /lib/modules/6.8.12-1021-tegra
```

The module is present and correctly indexed; the user simply cannot read the
index. Root-run autoload via udev is unaffected, which is what makes this easy
to miss.

The installer detects the ACL and restores `0644` after each `depmod`. **That is
a symptom fix**: the next `depmod` — kernel upgrade, DKMS install,
`update-initramfs` — undoes it. To fix the cause once:

```sh
./install-ps3eye.sh --fix-acl        # runs setfacl -k /lib/modules/$(uname -r)
```

Both are gated on actually detecting the ACL, so on a machine without the problem
nothing is touched.

## Durability

- **Reboot:** survives. Modules live in `/lib/modules/<kver>/updates/ps3eye/` and
  autoload via the udev alias.
- **Kernel upgrade:** a new kernel means a new `updates/` directory and a vermagic
  mismatch, so the camera silently stops working. If `dkms` is installed the
  installer registers with it by default and upgrades rebuild automatically.
  Without DKMS, re-run `./install-ps3eye.sh --force`.
- **Unsigned modules:** loading taints the kernel
  (`module verification failed: signature and/or required key missing`). Harmless
  when `CONFIG_MODULE_SIG_FORCE` is not set. Under Secure Boot or kernel lockdown
  it is a hard blocker, and the installer refuses to build rather than wasting
  your time — you would need to enroll a MOK and sign the modules.
- **Toolchain mismatch:** a *minor* gcc difference from the one that built the
  kernel (e.g. 13.3 vs 13.2) is expected and harmless for a self-contained USB
  driver. The installer warns only on a major mismatch.

## Will my other USB camera work?

The failure mode here is silent — the device enumerates, its LED may light, and
no video node ever appears — so it is worth knowing how to check before buying.

```sh
lsusb -t
```

Find your device and look at its interface class:

- `Class=Video` → UVC. Works today, no driver needed.
- `Class=Vendor Specific Class` → needs a gspca-family driver, and
  `CONFIG_USB_GSPCA` is unset on JetPack. That is *every* gspca camera, not just
  the PS3 Eye.

The same build recipe covers the rest of the family by swapping the sensor `.c`
file and the `obj-m` lines, but only the PS3 Eye is tested here.

## The clean long-term fix

`CONFIG_USB_GSPCA=m` + `CONFIG_USB_GSPCA_OV534=m` in the shipped kernel config
would fix this camera and every other gspca camera at once, for everyone. That is
a kernel rebuild rather than a module build — worth it only if you are already
rebuilding, in which case it is two lines in the defconfig and costs nothing.
