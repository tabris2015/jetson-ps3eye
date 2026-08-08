#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# install-ps3eye.sh — build and install the gspca_ov534 driver so a PlayStation 3
# Eye (USB 1415:2000) produces a /dev/video* node on a Jetson.
#
# Why this is needed: the PS3 Eye is not a UVC camera. Its video interface is
# vendor-specific (class 0xff, OV534 bridge), so uvcvideo never binds it, and
# JetPack ships `# CONFIG_USB_GSPCA is not set`. The camera enumerates in lsusb
# and then nothing happens.
#
# What this does: downloads four GPL-2.0-or-later source files from kernel.org,
# verifies their checksums, builds gspca_main + gspca_ov534 against your installed
# kernel headers, installs them, and loads them. No device tree, no overlay, no
# reboot. Nothing GPL is redistributed by this repository — see NOTICE.md.
#
# Run it ON the Jetson:
#   ./install-ps3eye.sh
#
# Homepage: https://github.com/tabris2015/jetson-ps3eye

set -Eeuo pipefail

VERSION="1.0.0"

# ---------------------------------------------------------------------------
# Exit codes (stable — scripts and CI depend on these)
#   0 success   2 usage   3 preflight failed
#   4 fetch/checksum failed   5 build failed   6 install/load failed
# ---------------------------------------------------------------------------
readonly EX_USAGE=2 EX_PREFLIGHT=3 EX_FETCH=4 EX_BUILD=5 EX_INSTALL=6

readonly CAM_VID="1415" CAM_PID="2000"
readonly SRC_FILES=(gspca.c gspca.h autogain_functions.c ov534.c)
readonly KMODS=(gspca_main gspca_ov534)
readonly DKMS_NAME="ps3eye-gspca"
readonly CGIT="https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git/plain/drivers/media/usb/gspca"

# Content allowlist. Kept identical to sources.sha256 (CI asserts this); embedded
# so the script also works when downloaded on its own. See sources.sha256 for the
# reasoning — matching is by content, not by tag, because these files rarely change.
readonly ALLOWED_HASHES="
f5d9cc0f18993638133b5210921d7960cc52a596fd5af3cf56b65103624aa094  gspca.c  v5.10
bf545254040eba87c1f787b08afb150169805fbcedcd580c975f80c0f1938166  gspca.c  v5.15
f6bddf8ec9807ceb00d58f8cf7e332baae2f440172f9aad5e7070905ab80e084  gspca.c  v6.1..v6.6
45e9f532634542b800ed0774cb7a3b0673813fec12f6870064a1261d31518dfa  gspca.c  v6.8..v6.12
6584fe70e54f21c23177464a9121ae5e580fc0df6178b3d4bce0be42ff3e6b78  gspca.c  v6.14..v6.16
b714d667be4e3ebe2973fd98f3236306469ac9609213d348a2d3b4f80d12750f  gspca.h  v5.10
318c1dca7fe3f3d6e695ec65a0253e969b1ec6d538d35b35d66c319c95711d71  gspca.h  v5.15..v6.16
9d88c9a43f5f2f587267def4635252c9e0fc915f4f2aca6ef2f11539d8b79cac  autogain_functions.c  v5.10..v6.16
350c54348864e18353070fa8f11ab8f287fc4a89418c6304b0245b9088bef7c0  ov534.c  v5.10
54e981e66a754134e2695b0297c5dfed68aacf696548bf54940aef7d02002c73  ov534.c  v5.15..v6.12
ae7e8520b9c88c40550df7ab710e4bde8cf66f34c986f6d8dfdcff4fe39c649a  ov534.c  v6.14..v6.16
"

# ---------------------------------------------------------------------------
# Options
# ---------------------------------------------------------------------------
FORCE=0 DRY_RUN=0 DO_VERIFY=0 DO_UNINSTALL=0 ASSUME_YES=0
USE_DKMS=auto FIX_ACL=0 INSTALL_UDEV=0 ACCEPT_UNVERIFIED=0
SRC_DIR="" KERNEL_TAG="" LOG_FILE=""

usage() {
  cat <<EOF
install-ps3eye.sh $VERSION — PS3 Eye (USB $CAM_VID:$CAM_PID) driver for Jetson / Linux

Usage: ./install-ps3eye.sh [options]

  (no options)          preflight, build, install, load
  --verify              report system + driver state and exit (use this in bug reports)
  --uninstall           remove the modules, DKMS entry, and udev rule
  --force               rebuild even if modules for this kernel are already installed
  --dry-run             show what would happen; touch nothing

  --dkms / --no-dkms    register with DKMS so kernel upgrades rebuild automatically
                        (default: on when dkms is installed)
  --fix-acl             permanently drop the inherited default ACL on /lib/modules
                        (root-cause fix; see docs/troubleshooting.md)
  --udev                install /etc/udev/rules.d/99-ps3eye.rules -> /dev/ps3eye

  --src-dir DIR         use local source files instead of downloading
  --kernel-tag TAG      override the kernel.org tag (default: derived from uname -r)
  --accept-unverified   proceed even if a source hash is not in the allowlist
  --log FILE            also write output here (default: a temp file)
  -y, --yes             do not prompt
  -h, --help            this text
  --version             print version

Exit codes: 0 ok, $EX_USAGE usage, $EX_PREFLIGHT preflight, $EX_FETCH fetch/checksum,
            $EX_BUILD build, $EX_INSTALL install/load
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --verify) DO_VERIFY=1 ;;
    --uninstall) DO_UNINSTALL=1 ;;
    --force) FORCE=1 ;;
    --dry-run) DRY_RUN=1 ;;
    --dkms) USE_DKMS=yes ;;
    --no-dkms) USE_DKMS=no ;;
    --fix-acl) FIX_ACL=1 ;;
    --udev) INSTALL_UDEV=1 ;;
    --accept-unverified) ACCEPT_UNVERIFIED=1 ;;
    --src-dir) SRC_DIR="${2:-}"; [[ -n "$SRC_DIR" ]] || { echo "--src-dir needs a value" >&2; exit $EX_USAGE; }; shift ;;
    --kernel-tag) KERNEL_TAG="${2:-}"; [[ -n "$KERNEL_TAG" ]] || { echo "--kernel-tag needs a value" >&2; exit $EX_USAGE; }; shift ;;
    --log) LOG_FILE="${2:-}"; [[ -n "$LOG_FILE" ]] || { echo "--log needs a value" >&2; exit $EX_USAGE; }; shift ;;
    -y|--yes) ASSUME_YES=1 ;;
    -h|--help) usage; exit 0 ;;
    --version) echo "$VERSION"; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit $EX_USAGE ;;
  esac
  shift
done

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------
if [[ -t 1 ]]; then
  C_RST=$'\033[0m'; C_R=$'\033[31m'; C_G=$'\033[32m'; C_Y=$'\033[33m'; C_B=$'\033[1m'
else
  C_RST=""; C_R=""; C_G=""; C_Y=""; C_B=""
fi
info()  { printf '%s\n' "$*"; }
step()  { printf '%s==>%s %s\n' "$C_B" "$C_RST" "$*"; }
ok()    { printf '  %s[ ok ]%s %s\n' "$C_G" "$C_RST" "$*"; }
warn()  { printf '  %s[warn]%s %s\n' "$C_Y" "$C_RST" "$*"; }
bad()   { printf '  %s[fail]%s %s\n' "$C_R" "$C_RST" "$*"; }
die()   { printf '%serror:%s %s\n' "$C_R" "$C_RST" "$1" >&2; exit "${2:-1}"; }

trap 'rc=$?; [[ $rc -ne 0 ]] && printf "%serror:%s line %s: %s (exit %s)\n" \
      "$C_R" "$C_RST" "$LINENO" "$BASH_COMMAND" "$rc" >&2; exit $rc' ERR

# ---------------------------------------------------------------------------
# stdin / sudo interaction guard
#
# `curl ... | bash` is fatal here: bash is reading the script itself from stdin,
# and interactive sudo also wants stdin. sudo would eat the rest of the script as
# a password guess. We cannot recover from that, so refuse with the fix.
# ---------------------------------------------------------------------------
SELF="${BASH_SOURCE[0]:-}"
if [[ ! -r "$SELF" || "$SELF" == "bash" || "$SELF" == "-bash" ]]; then
  cat >&2 <<EOF
error: this script is being piped into bash, which breaks the sudo prompt.

Download it first, then run it:

  curl -fsSLO https://raw.githubusercontent.com/tabris2015/jetson-ps3eye/main/install-ps3eye.sh
  chmod +x install-ps3eye.sh
  ./install-ps3eye.sh
EOF
  exit $EX_USAGE
fi
# Script is a real file, so reattaching stdin is safe (handles `./install.sh </dev/null`).
# /dev/tty can exist as a path yet fail to open when there is no controlling
# terminal (e.g. `ssh host ./install-ps3eye.sh --verify`), so test opening it.
# The 2>/dev/null must come first: redirections are applied left to right, so
# putting it last lets the failing open still print to the real stderr.
# Commands in an `if` condition are exempt from errexit, so a failure here is safe.
if [[ ! -t 0 ]] && : 2>/dev/null </dev/tty; then exec </dev/tty; fi

[[ $EUID -eq 0 ]] && SUDO="" || SUDO="sudo"

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
KVER="$(uname -r)"
KBUILD="/lib/modules/${KVER}/build"
KMODDIR="/lib/modules/${KVER}"
INSTALL_DIR="${KMODDIR}/updates/ps3eye"     # own subdir: uninstall is a safe rm -rf
UDEV_RULE="/etc/udev/rules.d/99-ps3eye.rules"

# 6.8.12-1021-tegra -> v6.8.12 ; 5.15.148-tegra -> v5.15.148
derive_tag() {
  local base="${KVER%%-*}"
  printf 'v%s' "$base"
}
[[ -n "$KERNEL_TAG" ]] || KERNEL_TAG="$(derive_tag)"

WORKDIR=""
# Must return 0: this runs from the EXIT trap, and a non-zero last command there
# fires the ERR trap and turns a clean `exit 0` into a spurious error.
cleanup() {
  if [[ -n "$WORKDIR" && -d "$WORKDIR" ]]; then rm -rf "$WORKDIR"; fi
  return 0
}
trap cleanup EXIT

have() { command -v "$1" >/dev/null 2>&1; }

# `cmd | grep -q` is a trap under `set -o pipefail`: grep -q exits on the first
# match, cmd gets SIGPIPE, and the pipeline reports failure even though the
# pattern matched. Capture first, then match a here-string.
greps() {  # greps <pattern> <text> [extra grep flags...]
  local pat="$1" text="$2"; shift 2
  grep -q "$@" -e "$pat" <<<"$text"
}

run() {  # honour --dry-run for anything that changes the system
  if [[ $DRY_RUN -eq 1 ]]; then printf '  [dry-run] %s\n' "$*"; return 0; fi
  "$@"
}

kernel_config() {  # print the running kernel's config, wherever it lives
  if [[ -r /proc/config.gz ]] && have zcat; then zcat /proc/config.gz
  elif [[ -r "/boot/config-${KVER}" ]]; then cat "/boot/config-${KVER}"
  elif [[ -r "${KBUILD}/.config" ]]; then cat "${KBUILD}/.config"
  fi
}

# ---------------------------------------------------------------------------
# Preflight — run every check, then print one summary. Nobody wants to discover
# five missing prerequisites one `apt install` at a time.
# ---------------------------------------------------------------------------
PF_FAIL=() PF_HINT=()
pf_fail() { PF_FAIL+=("$1"); [[ -n "${2:-}" ]] && PF_HINT+=("$2"); bad "$1"; }

preflight() {
  step "Preflight (kernel ${KVER})"
  local cfg; cfg="$(kernel_config || true)"
  local missing_pkgs=()

  # 1. Does this kernel already ship the driver? Then we should not shadow it.
  if grep -qE '^CONFIG_USB_GSPCA(_OV534)?=(m|y)' <<<"$cfg" 2>/dev/null; then
    ok "kernel already builds gspca — nothing to install"
    info
    info "Your kernel has CONFIG_USB_GSPCA enabled. Just load it:"
    info "    sudo modprobe gspca_ov534"
    exit 0
  fi
  ok "CONFIG_USB_GSPCA is not set (expected on JetPack — this is why you are here)"

  # 2. Kernel build tree: three genuinely different failures.
  if [[ ! -e "$KBUILD" ]]; then
    pf_fail "no kernel build tree at $KBUILD" "linux-headers-${KVER}"
    missing_pkgs+=("linux-headers-${KVER}")
  elif [[ -L "$KBUILD" && ! -d "$KBUILD" ]]; then
    pf_fail "$KBUILD is a dangling symlink — headers are for a different kernel" \
            "you probably upgraded the kernel without rebooting"
  elif [[ ! -e "$KBUILD/Makefile" ]]; then
    pf_fail "$KBUILD has no Makefile — headers package looks incomplete"
  else
    ok "kernel build tree present"
    if [[ ! -s "$KBUILD/Module.symvers" ]]; then
      pf_fail "$KBUILD/Module.symvers missing or empty" \
              "modules would build but fail to load with 'disagrees about version of symbol'"
    else
      ok "Module.symvers present"
      # 3. The one symbol that bites: gspca_main needs vb2_vmalloc_memops, and on
      #    Jetson nothing else pulls videobuf2_vmalloc in (the Tegra camera stack
      #    uses dma_contig). Catch it here instead of at modprobe time.
      if grep -q 'vb2_vmalloc_memops' "$KBUILD/Module.symvers"; then
        ok "vb2_vmalloc_memops exported"
      else
        pf_fail "vb2_vmalloc_memops not exported by this kernel" \
                "gspca_main cannot load without CONFIG_VIDEOBUF2_VMALLOC"
      fi
    fi
  fi

  # Running kernel vs newest installed — the classic post-apt-upgrade trap.
  local newest
  newest="$(ls -1 /lib/modules 2>/dev/null | sort -V | tail -1 || true)"
  if [[ -n "$newest" && "$newest" != "$KVER" ]]; then
    warn "running $KVER but $newest is installed — reboot first, or you will build for a kernel you are not running"
  fi

  # 4. Module signature enforcement. If enforcing, building is pointless.
  local enforcing=0
  [[ "$(cat /sys/module/module/parameters/sig_enforce 2>/dev/null || echo N)" == "Y" ]] && enforcing=1
  grep -q '^CONFIG_MODULE_SIG_FORCE=y' <<<"$cfg" 2>/dev/null && enforcing=1
  if [[ -r /sys/kernel/security/lockdown ]] &&
     grep -qE '\[(integrity|confidentiality)\]' /sys/kernel/security/lockdown 2>/dev/null; then
    enforcing=1
  fi
  if have mokutil && greps 'enabled' "$(mokutil --sb-state 2>/dev/null || true)" -i; then enforcing=1; fi
  if [[ $enforcing -eq 1 ]]; then
    pf_fail "this kernel enforces module signatures (Secure Boot / lockdown)" \
            "either enroll a MOK and sign with ${KBUILD}/scripts/sign-file, or disable Secure Boot"
  else
    ok "unsigned modules can load (loading will taint the kernel — expected)"
  fi

  # 5. Toolchain.
  local t
  for t in make gcc; do
    have "$t" || { pf_fail "$t not found"; missing_pkgs+=(build-essential); }
  done
  have bc || missing_pkgs+=(bc)
  if [[ -z "$SRC_DIR" ]] && ! have curl && ! have wget; then
    pf_fail "neither curl nor wget found"; missing_pkgs+=(curl)
  fi
  have sha256sum || { pf_fail "sha256sum not found"; missing_pkgs+=(coreutils); }
  [[ ${#PF_FAIL[@]} -eq 0 ]] && ok "toolchain present"

  # gcc major mismatch only. The docs promise a minor mismatch is benign; say so.
  local kgcc bgcc
  kgcc="$(grep -oP 'CONFIG_CC_VERSION_TEXT="\Kgcc[^"]*' <<<"$cfg" 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -1 || true)"
  bgcc="$(gcc -dumpfullversion 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' || true)"
  if [[ -n "$kgcc" && -n "$bgcc" ]]; then
    if [[ "${kgcc%%.*}" != "${bgcc%%.*}" ]]; then
      warn "gcc major mismatch: kernel built with $kgcc, you have $bgcc — build may fail"
    elif [[ "$kgcc" != "$bgcc" ]]; then
      ok "gcc $bgcc vs kernel's $kgcc — minor mismatch, harmless for this driver"
    else
      ok "gcc $bgcc matches the kernel"
    fi
  fi

  # 6. Will the user be able to open /dev/video* afterwards?
  if ! greps '^video$' "$(id -nG "${SUDO_USER:-$USER}" 2>/dev/null | tr ' ' '\n' || true)"; then
    warn "user ${SUDO_USER:-$USER} is not in the 'video' group — opening /dev/video* will fail with EACCES"
    warn "  fix: sudo usermod -aG video ${SUDO_USER:-$USER}   (then log out and back in)"
  fi

  # 7. Camera present? Not fatal — installing before plugging in is fine.
  if camera_present; then ok "camera $CAM_VID:$CAM_PID detected on the bus"
  else warn "camera $CAM_VID:$CAM_PID not detected — you can still install now and plug it in later"; fi

  if [[ ${#PF_FAIL[@]} -gt 0 ]]; then
    info
    info "${C_R}Preflight failed:${C_RST}"
    local i
    for i in "${!PF_FAIL[@]}"; do info "  - ${PF_FAIL[$i]}"; done
    for i in "${!PF_HINT[@]}"; do info "    hint: ${PF_HINT[$i]}"; done
    if [[ ${#missing_pkgs[@]} -gt 0 ]]; then
      local uniq; uniq="$(printf '%s\n' "${missing_pkgs[@]}" | sort -u | tr '\n' ' ')"
      info
      info "  Install what is missing:"
      info "    sudo apt-get install -y $uniq"
    fi
    exit $EX_PREFLIGHT
  fi
  info
}

camera_present() {
  local d
  for d in /sys/bus/usb/devices/*/; do
    [[ -r "$d/idVendor" && -r "$d/idProduct" ]] || continue
    if [[ "$(<"$d/idVendor")" == "$CAM_VID" && "$(<"$d/idProduct")" == "$CAM_PID" ]]; then
      return 0
    fi
  done
  return 1
}

# ---------------------------------------------------------------------------
# Fetch + verify
# ---------------------------------------------------------------------------
fetch_one() {
  local f="$1" dest="$2" url="${CGIT}/${1}?h=${KERNEL_TAG}"
  if have curl; then
    curl -fsSL --retry 3 --retry-delay 2 -m 60 -o "$dest" "$url"
  else
    wget -q --tries=3 --timeout=60 -O "$dest" "$url"
  fi
}

fetch_sources() {
  if [[ -n "$SRC_DIR" ]]; then
    step "Using local sources from $SRC_DIR"
    local f
    for f in "${SRC_FILES[@]}"; do
      [[ -r "$SRC_DIR/$f" ]] || die "missing $SRC_DIR/$f" $EX_FETCH
      cp "$SRC_DIR/$f" "$WORKDIR/$f"
      ok "$f"
    done
    return
  fi

  step "Fetching gspca sources at ${KERNEL_TAG} from kernel.org"
  local f
  for f in "${SRC_FILES[@]}"; do
    # autogain_functions.h does not exist upstream — its prototypes live in gspca.h.
    if ! fetch_one "$f" "$WORKDIR/$f"; then
      info
      bad "could not fetch $f at ${KERNEL_TAG}"
      info "    If ${KERNEL_TAG} is not a real kernel.org tag, pass --kernel-tag."
      info "    Your kernel is ${KVER}; try the nearest upstream tag, e.g. --kernel-tag v${KVER%%-*}"
      exit $EX_FETCH
    fi
    ok "$(printf '%-22s %8s bytes' "$f" "$(stat -c%s "$WORKDIR/$f")")"
  done
}

verify_sources() {
  step "Verifying checksums"
  local f h line matched range bad_any=0
  for f in "${SRC_FILES[@]}"; do
    h="$(sha256sum "$WORKDIR/$f" | cut -d' ' -f1)"
    matched=0; range=""
    while read -r line; do
      [[ -z "$line" || "$line" == \#* ]] && continue
      # shellcheck disable=SC2086
      set -- $line
      if [[ "$1" == "$h" && "$2" == "$f" ]]; then matched=1; range="${3:-}"; break; fi
    done <<<"$ALLOWED_HASHES"

    if [[ $matched -eq 1 ]]; then
      ok "$(printf '%-22s %s' "$f" "known-good (${range})")"
    else
      bad_any=1
      bad "$(printf '%-22s %s' "$f" "$h")"
    fi
  done

  if [[ $bad_any -eq 1 ]]; then
    info
    if [[ $ACCEPT_UNVERIFIED -eq 1 ]]; then
      warn "unrecognised source hash, continuing because --accept-unverified was given"
      return 0
    fi
    info "${C_R}One or more sources are not in the allowlist.${C_RST}"
    info "  This usually just means a newer kernel than this release knows about."
    info "  The hashes above are what kernel.org served for ${KERNEL_TAG}."
    info
    info "  Please open an issue with the output of:  ./install-ps3eye.sh --verify"
    info "  https://github.com/tabris2015/jetson-ps3eye/issues"
    info
    info "  To proceed anyway (you are trusting kernel.org over TLS):"
    info "    ./install-ps3eye.sh --accept-unverified"
    exit $EX_FETCH
  fi
}

write_kbuild_makefile() {
  # Object mapping taken from the kernel's drivers/media/usb/gspca/Makefile.
  # Generated here rather than committed so no GPL text ships in this repo.
  cat >"$WORKDIR/Makefile" <<'MK'
obj-m += gspca_main.o
obj-m += gspca_ov534.o
gspca_main-objs  := gspca.o autogain_functions.o
gspca_ov534-objs := ov534.o
MK
}

build_modules() {
  step "Building against ${KBUILD}"
  write_kbuild_makefile
  local blog="$WORKDIR/build.log"
  if [[ $DRY_RUN -eq 1 ]]; then info "  [dry-run] make -C $KBUILD M=$WORKDIR modules"; return 0; fi
  if ! make -C "$KBUILD" M="$WORKDIR" modules >"$blog" 2>&1; then
    bad "build failed — last 30 lines:"
    tail -30 "$blog" | sed 's/^/    /'
    info
    info "  Full log: $blog"
    exit $EX_BUILD
  fi
  grep -E 'CC \[M\]|LD \[M\]' "$blog" | sed 's/^/  /' || true
  local m
  for m in "${KMODS[@]}"; do
    [[ -e "$WORKDIR/${m}.ko" ]] || { bad "build produced no ${m}.ko"; exit $EX_BUILD; }
  done
  ok "built ${KMODS[*]}"
}

# ---------------------------------------------------------------------------
# The /lib/modules default-ACL problem.
#
# NVIDIA's JetPack images ship /lib/modules/<kver> carrying a POSIX *default* ACL
# with `other::---` (plus a stale uid from their build host). Files created there
# afterwards inherit it, so every `depmod` rewrites modules.dep and modules.alias
# as 0640 root:root — and non-root modprobe/modinfo then fail for EVERY module on
# the machine with a misleading "not found in directory".
#
# chmod fixes the symptom until the next depmod. setfacl -k fixes the cause.
# Both are gated on actually detecting the ACL: silently chmod'ing a system
# directory on a machine that does not have the problem is not acceptable.
# ---------------------------------------------------------------------------
has_default_acl() {
  have getfacl || return 1
  greps '^other::---' "$(getfacl -d "$KMODDIR" 2>/dev/null || true)"
}

fix_module_index_perms() {
  has_default_acl || { ok "no restrictive default ACL on $KMODDIR — nothing to fix"; return 0; }
  warn "$KMODDIR carries a default ACL with other::--- (a JetPack image defect)"
  warn "  depmod output would be 0640 and break non-root modprobe/modinfo"
  if [[ $FIX_ACL -eq 1 ]]; then
    run $SUDO setfacl -k "$KMODDIR"
    ok "removed the inherited default ACL (permanent fix)"
    info "    revert with: sudo setfacl -d -m u::rwx,g::rx,o::--- $KMODDIR"
  else
    ok "restoring 0644 on the depmod-generated index files"
    info "    this is a symptom fix — the next depmod (kernel upgrade, DKMS,"
    info "    update-initramfs) will undo it. Use --fix-acl to fix the cause."
  fi
  run $SUDO chmod 0644 "$KMODDIR"/modules.* 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# DKMS — the fix for the worst failure mode: a kernel upgrade silently killing
# the camera with no warning at all.
# ---------------------------------------------------------------------------
want_dkms() {
  case "$USE_DKMS" in
    yes) have dkms || die "--dkms given but dkms is not installed (sudo apt-get install dkms)"; return 0 ;;
    no)  return 1 ;;
    *)   have dkms ;;
  esac
}

dkms_install() {
  local ver="${VERSION}"
  local src="/usr/src/${DKMS_NAME}-${ver}"
  step "Registering with DKMS ($DKMS_NAME/$ver)"

  # Staging GPL sources on the user's own disk at install time is fine; this repo
  # still redistributes none of them.
  run $SUDO rm -rf "$src"
  run $SUDO mkdir -p "$src"
  local f
  for f in "${SRC_FILES[@]}" Makefile; do
    run $SUDO cp "$WORKDIR/$f" "$src/$f"
  done

  if [[ $DRY_RUN -eq 0 ]]; then
    $SUDO tee "$src/dkms.conf" >/dev/null <<EOF
PACKAGE_NAME="${DKMS_NAME}"
PACKAGE_VERSION="${ver}"
BUILT_MODULE_NAME[0]="gspca_main"
BUILT_MODULE_NAME[1]="gspca_ov534"
DEST_MODULE_LOCATION[0]="/updates/ps3eye"
DEST_MODULE_LOCATION[1]="/updates/ps3eye"
MAKE[0]="make -C \${kernel_source_dir} M=\${dkms_tree}/${DKMS_NAME}/${ver}/build modules"
CLEAN="make -C \${kernel_source_dir} M=\${dkms_tree}/${DKMS_NAME}/${ver}/build clean"
AUTOINSTALL="yes"
EOF
  else
    info "  [dry-run] write $src/dkms.conf"
  fi

  $SUDO dkms remove -m "$DKMS_NAME" -v "$ver" --all >/dev/null 2>&1 || true
  if [[ $DRY_RUN -eq 0 ]]; then
    if $SUDO dkms install -m "$DKMS_NAME" -v "$ver" -k "$KVER" --force >/dev/null 2>&1; then
      ok "DKMS registered — kernel upgrades will rebuild automatically"
      return 0
    fi
    warn "DKMS registration failed; falling back to a plain install"
    return 1
  fi
  return 0
}

install_modules() {
  step "Installing to $INSTALL_DIR"
  run $SUDO install -d "$INSTALL_DIR"
  local m
  for m in "${KMODS[@]}"; do
    run $SUDO install -m 0644 "$WORKDIR/${m}.ko" "$INSTALL_DIR/"
  done
  ok "installed ${KMODS[*]}"
}

install_udev() {
  step "Installing udev rule"
  if [[ $DRY_RUN -eq 0 ]]; then
    $SUDO tee "$UDEV_RULE" >/dev/null <<EOF
# PS3 Eye — stable symlink so you do not have to guess which /dev/videoN it is
SUBSYSTEM=="video4linux", ATTRS{idVendor}=="${CAM_VID}", ATTRS{idProduct}=="${CAM_PID}", ATTR{index}=="0", SYMLINK+="ps3eye", MODE="0660", GROUP="video"
EOF
    $SUDO udevadm control --reload-rules >/dev/null 2>&1 || true
    $SUDO udevadm trigger --subsystem-match=video4linux >/dev/null 2>&1 || true
  else
    info "  [dry-run] write $UDEV_RULE"
  fi
  ok "$UDEV_RULE -> /dev/ps3eye"
}

load_modules() {
  step "Loading"
  run $SUDO depmod -a
  fix_module_index_perms
  if [[ $DRY_RUN -eq 1 ]]; then info "  [dry-run] modprobe gspca_ov534"; return 0; fi
  if ! $SUDO modprobe gspca_ov534; then
    bad "modprobe gspca_ov534 failed"
    info "  Recent kernel messages:"
    $SUDO dmesg 2>/dev/null | tail -15 | sed 's/^/    /' || info "    (dmesg needs root: sudo dmesg | tail)"
    exit $EX_INSTALL
  fi
  ok "gspca_ov534 loaded"
}

# ---------------------------------------------------------------------------
# Reporting
# ---------------------------------------------------------------------------
# Resolve the camera's node by walking sysfs up to the USB device and matching
# VID:PID. /dev/video0 is NOT reliably this camera on a board with a CSI camera
# or a second webcam.
find_camera_node() {
  local d name usbdev
  for d in /sys/class/video4linux/*; do
    [[ -e "$d" ]] || continue
    name="$(basename "$d")"
    usbdev="$(readlink -f "$d/device" 2>/dev/null || true)"
    # walk up until we find idVendor (the USB device node)
    while [[ -n "$usbdev" && "$usbdev" != "/" ]]; do
      if [[ -r "$usbdev/idVendor" ]]; then
        if [[ "$(<"$usbdev/idVendor")" == "$CAM_VID" && "$(<"$usbdev/idProduct")" == "$CAM_PID" ]]; then
          printf '/dev/%s\n' "$name"; return 0
        fi
        break
      fi
      usbdev="$(dirname "$usbdev")"
    done
  done
  return 1
}

report_state() {
  step "State"
  info "  kernel          : $KVER"
  [[ -r /etc/nv_tegra_release ]] && info "  L4T             : $(head -1 /etc/nv_tegra_release)"
  have gcc && info "  gcc             : $(gcc -dumpfullversion 2>/dev/null)"
  info "  source tag      : $KERNEL_TAG"
  info "  install dir     : $INSTALL_DIR"

  local m loaded=() lsmod_out
  lsmod_out="$(lsmod 2>/dev/null || true)"
  for m in "${KMODS[@]}"; do greps "^${m} " "$lsmod_out" && loaded+=("$m") || true; done
  info "  modules loaded  : ${loaded[*]:-none}"
  info "  modules on disk : $(ls "$INSTALL_DIR" 2>/dev/null | tr '\n' ' ' || echo none)"

  if have dkms; then
    info "  dkms            : $(dkms status -m "$DKMS_NAME" 2>/dev/null | tr '\n' ' ' || echo 'not registered')"
  else
    info "  dkms            : not installed"
  fi

  if has_default_acl; then
    info "  /lib/modules ACL: ${C_Y}restrictive default ACL present${C_RST} (see --fix-acl)"
  else
    info "  /lib/modules ACL: clean"
  fi
  info "  modules.dep mode: $(stat -c '%a' "$KMODDIR/modules.dep" 2>/dev/null || echo '?')"
  info "  kernel tainted  : $(cat /proc/sys/kernel/tainted 2>/dev/null || echo '?') (non-zero is expected with an unsigned module)"

  if camera_present; then
    info "  camera          : present ($CAM_VID:$CAM_PID)"
  else
    info "  camera          : NOT on the bus"
  fi
  local node; node="$(find_camera_node || true)"
  info "  video node      : ${node:-none found}"
  if [[ -n "$node" ]] && have v4l2-ctl; then
    v4l2-ctl -d "$node" --info 2>/dev/null | grep -E 'Driver name|Card type' | sed 's/^/  /' || true
  fi
  info "  udev rule       : $([[ -e $UDEV_RULE ]] && echo present || echo absent)"
}

do_uninstall() {
  step "Uninstalling"
  $SUDO modprobe -r gspca_ov534 2>/dev/null || true
  $SUDO modprobe -r gspca_main 2>/dev/null || true
  ok "modules unloaded"

  if have dkms && greps "$DKMS_NAME" "$(dkms status -m "$DKMS_NAME" 2>/dev/null || true)"; then
    $SUDO dkms remove -m "$DKMS_NAME" -v "$VERSION" --all >/dev/null 2>&1 || true
    $SUDO rm -rf "/usr/src/${DKMS_NAME}-${VERSION}"
    ok "DKMS entry removed"
  fi

  $SUDO rm -rf "$INSTALL_DIR"
  ok "removed $INSTALL_DIR"

  if [[ -e "$UDEV_RULE" ]]; then
    $SUDO rm -f "$UDEV_RULE"
    $SUDO udevadm control --reload-rules >/dev/null 2>&1 || true
    ok "removed $UDEV_RULE"
  fi

  $SUDO depmod -a
  fix_module_index_perms
  info
  ok "uninstalled. The camera will stop producing /dev/video* after unplug/replug."
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
  if [[ -z "$LOG_FILE" ]]; then
    LOG_FILE="$(mktemp -t ps3eye-install-XXXXXX.log)"
  fi

  info "${C_B}install-ps3eye.sh ${VERSION}${C_RST}  —  PS3 Eye (${CAM_VID}:${CAM_PID}) on ${KVER}"
  info

  if [[ $DO_VERIFY -eq 1 ]]; then report_state; exit 0; fi
  if [[ $DO_UNINSTALL -eq 1 ]]; then do_uninstall; exit 0; fi

  preflight

  # One sudo prompt up front, before the long-running build, so the timestamp
  # cannot expire midway and re-prompt from inside a pipeline.
  if [[ -n "$SUDO" && $DRY_RUN -eq 0 ]]; then
    info "Root is needed to install the module and run depmod."
    $SUDO -v || die "sudo authentication failed" $EX_INSTALL
    info
  fi

  local skip_build=0
  if [[ $FORCE -eq 0 && -e "$INSTALL_DIR/gspca_ov534.ko" ]] &&
     greps "vermagic: *$KVER" "$(modinfo "$INSTALL_DIR/gspca_ov534.ko" 2>/dev/null || true)"; then
    step "Modules for $KVER are already installed — skipping build (--force to rebuild)"
    skip_build=1
  fi

  if [[ $skip_build -eq 0 ]]; then
    WORKDIR="$(mktemp -d -t ps3eye-build-XXXXXX)"
    fetch_sources
    verify_sources
    build_modules
    local dkms_ok=1
    if want_dkms; then dkms_install || dkms_ok=0; else dkms_ok=0; fi
    [[ $dkms_ok -eq 1 ]] || install_modules
  fi

  [[ $INSTALL_UDEV -eq 1 ]] && install_udev
  load_modules

  info
  report_state
  info
  local node; node="$(find_camera_node || true)"
  if [[ -n "$node" ]]; then
    info "${C_G}Done.${C_RST} Your camera is $node"
    info
    info "Try it:"
    info "    v4l2-ctl -d $node --list-formats-ext"
    info "    python3 python/ps3eye.py --mode gray --frames 300"
  elif ! camera_present; then
    info "${C_G}Driver installed.${C_RST} Plug the camera in and it will appear automatically."
  else
    info "${C_Y}Driver installed, but no video node appeared.${C_RST}"
    info "  See docs/troubleshooting.md, and include './install-ps3eye.sh --verify' in any bug report."
  fi
}

main "$@"
