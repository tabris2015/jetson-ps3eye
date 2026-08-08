# Notices and attribution

## This repository is MIT. The driver it builds is not.

Everything **in** this repository — the install script, the Python module, the C++
header, the demos, the benchmarks, the docs — is MIT licensed (see [LICENSE](LICENSE)).

The kernel module you end up with is **not** covered by that license. `gspca_main` and
`gspca_ov534` are **GPL-2.0-or-later** Linux kernel drivers. This repository does not
contain, modify, or redistribute them. `install-ps3eye.sh` downloads four source files
from kernel.org at install time, verifies their checksums against
[`sources.sha256`](sources.sha256), and builds them on your machine:

```
drivers/media/usb/gspca/gspca.c
drivers/media/usb/gspca/gspca.h
drivers/media/usb/gspca/autogain_functions.c
drivers/media/usb/gspca/ov534.c
```

If you redistribute the resulting `.ko` files, GPL-2.0-or-later terms apply to them.

## The gspca authors

This project is a packaging and documentation effort. The actual driver work — the part
that makes the camera produce frames — was done by other people over many years. From
the file headers of `gspca.c` and `ov534.c`:

- **Jean-François Moine** — gspca core
- **Antonio Ospite** — ov534 / OV772x
- **Jim Paris** — ov534
- **Mark Ferrell** — ov534
- **Richard Kaswy** — PS3 Eye enhancements
- **Max Thrun** — PS3 Eye brightness, contrast, AWB, AGC, AEC controls
- **Joseph Howse** — PS3 Eye FPS range extension

If this repository was useful to you, the credit for the hard part belongs to them.

## The kbuild Makefile

`install-ps3eye.sh` generates a four-line kbuild Makefile at build time. Its object
mapping is taken from the kernel's own `drivers/media/usb/gspca/Makefile`
(GPL-2.0). It is generated at runtime rather than committed here, so no GPL text is
redistributed by this repository.

## `<linux/videodev2.h>` constants in `python/ps3eye.py`

`python/ps3eye.py` transcribes V4L2 struct layouts and ioctl numbers from
`<linux/videodev2.h>`. That header is dual-licensed
`(GPL-2.0 WITH Linux-syscall-note) OR BSD-3-Clause` **specifically** so that userspace
programs can do this without becoming GPL works. This project relies on the
BSD-3-Clause option, which is compatible with MIT.

## Trademarks

"PlayStation", "PS3", and "PlayStation Eye" are trademarks of Sony Interactive
Entertainment Inc. "Jetson", "JetPack", "Orin", and "CUDA" are trademarks of NVIDIA
Corporation. Use here is nominative — to identify the hardware this project works with.
This project is not affiliated with, endorsed by, or sponsored by Sony or NVIDIA.
