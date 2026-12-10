#!/bin/bash
# Boot the installer ISO in QEMU (UEFI) with a blank target disk and
# expose a monitor socket for driving the flasher TUI and taking
# screenshots.
#
# Usage: qemu-boot.sh [options] [installer.iso|none] [target-disk-size]
#                     [extra qemu args...]
#
# Options:
#   -h, --help      show the full usage and exit
#   --vnc[=ADDR]    add a VNC server (default 127.0.0.1:0); the same as
#                   QEMU_VNC=ADDR. A following address is consumed only
#                   when it contains ":" or is numeric, so a bare --vnc
#                   leaves the ISO positional in place.
#   --              end option parsing; the rest is positional
#
# With no ISO argument it boots this repository's freshly built
# installer ISO (installer/build/ucd-installer-flasher-amd64.iso). A
# window is opened when a display is available; QEMU_DISPLAY=none (or a
# headless session) keeps it headless.
#
# Environment:
#   SECURE_BOOT=1   boot the Microsoft-keyed Secure Boot firmware
#                   (OVMF_CODE_4M.ms.fd) as pflash instead of the plain
#                   -bios OVMF.fd. The VARS image is copied fresh into
#                   $DIR on every run and the system file is never
#                   written, so enrolled keys do not carry over between
#                   runs. If the medium's shim/GRUB chain is not
#                   Microsoft-signed, the firmware reports a security
#                   violation on serial and falls through to PXE.
#   QEMU_DIR=DIR    state dir for the target, monitor and serial capture
#                   (default: $SCRATCH when set, else /var/tmp/ucd-vm).
#                   One VM per dir, enforced by a lock on $DIR/lock.
#
# Monitor:   $DIR/monitor.sock   (HMP; use: socat - UNIX-CONNECT:$DIR/monitor.sock)
# Serial:    $DIR/serial.log     (kernel/init/flasher logs on the serial entry)
# Screens:   "screendump /abs/file.png -f png" over the monitor (never PPM:
#            QEMU's PPM screendump is corrupt for widths not divisible by 4)

set -euo pipefail

HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)

usage() {
    cat <<EOF
Usage: $(basename "$0") [options] [installer.iso|none] [target-disk-size]
                        [extra qemu args...]

Boot the installer ISO in QEMU (UEFI) with a target disk and monitor,
QMP and serial sockets.

Options:
  -h, --help      show this help and exit
  --vnc[=ADDR]    add a VNC server (default 127.0.0.1:0); same as
                  QEMU_VNC=ADDR. A following address is consumed only
                  when it contains ":" or is numeric, so a bare --vnc
                  leaves the ISO positional in place.
  --              end option parsing; the rest is positional

Positionals (both optional):
  installer.iso   ISO to boot, or "none" with QEMU_TARGET set
                  (default: $HERE/../build/ucd-installer-flasher-amd64.iso)
  target-size     size of a new target qcow2 (default: 64G)

Environment:
  SECURE_BOOT=1       boot the Microsoft-keyed Secure Boot firmware
  QEMU_DIR=DIR        state dir for the target and sockets
                      (default: \$SCRATCH, else /var/tmp/ucd-vm)
  QEMU_TARGET=FILE    boot an existing disk instead of creating one
  QEMU_DISPLAY=MODE   gtk, none, ... (default: gtk when a display is set)
  QEMU_VNC=ADDR       same as --vnc=ADDR

Examples:
  $(basename "$0") --vnc
  $(basename "$0") /path/to/installer.iso 64G --vnc=127.0.0.1:1
  SECURE_BOOT=1 $(basename "$0") --vnc :0
  $(basename "$0") -- <iso> 64G -smp 8 -m 8192
EOF
}

ISO=
SIZE=
EXTRA_ARGS=()

while [ $# -gt 0 ]; do
    case $1 in
        -h|--help)
            usage
            exit 0
            ;;
        --vnc=*)
            QEMU_VNC=${1#*=}
            shift
            ;;
        --vnc)
            # A value is only consumed when it looks like a VNC address;
            # otherwise a bare --vnc must not eat the ISO argument.
            if [ $# -ge 2 ] && [[ $2 == *:* || $2 =~ ^[0-9]+$ ]]; then
                QEMU_VNC=$2
                shift 2
            else
                QEMU_VNC=${QEMU_VNC:-127.0.0.1:0}
                shift
            fi
            ;;
        --)
            # End option parsing: the rest is positional (ISO, size,
            # extra qemu args), so a qemu option that looks like ours
            # can still be passed through.
            shift
            while [ $# -gt 0 ]; do
                if [ -z "$ISO" ]; then
                    ISO=$1
                elif [ -z "$SIZE" ]; then
                    SIZE=$1
                else
                    EXTRA_ARGS+=("$1")
                fi
                shift
            done
            break
            ;;
        -*)
            # After the two positionals, unknown options belong to qemu
            # (e.g. "-smp 8"); their values follow as ordinary arguments
            # and land in EXTRA_ARGS too.
            if [ -n "$ISO" ] && [ -n "$SIZE" ]; then
                EXTRA_ARGS+=("$1")
                shift
            else
                echo "qemu-boot.sh: unknown option: $1" >&2
                echo "    try: $0 --help" >&2
                exit 2
            fi
            ;;
        *)
            if [ -z "$ISO" ]; then
                ISO=$1
            elif [ -z "$SIZE" ]; then
                SIZE=$1
            else
                EXTRA_ARGS+=("$1")
            fi
            shift
            ;;
    esac
done

ISO=${ISO:-$HERE/../build/ucd-installer-flasher-amd64.iso}
SIZE=${SIZE:-64G}

if [ "$ISO" != "none" ] && [ ! -f "$ISO" ]; then
    echo "qemu-boot.sh: no installer ISO at $ISO" >&2
    echo "    build it first: $HERE/../build-flasher.sh" >&2
    exit 1
fi

DIR=${QEMU_DIR:-${SCRATCH:-/var/tmp/ucd-vm}}
mkdir -p "$DIR"
TARGET=$DIR/target.qcow2
MON=$DIR/monitor.sock

# One VM per state dir: QEMU unlinks and rebinds existing sockets, so a
# second instance would silently take over the first one's QMP socket
# and the driver would type into (and screenshot) the wrong VM. Take the
# lock before touching the target: qemu-img would otherwise fail with
# its own image lock error (or, for a target QEMU does not hold open,
# truncate the disk under a live VM).
exec 9> "$DIR/lock"
flock -n 9 || {
    echo "another VM is using $DIR (set QEMU_DIR)" >&2
    echo "    stop it with: printf 'quit\\n' | socat - UNIX-CONNECT:$MON" >&2
    exit 1
}

# QEMU_VNC=127.0.0.1:0  -> add a VNC server
# QEMU_DISPLAY=gtk      -> force a local window (the default when DISPLAY
#                          or WAYLAND_DISPLAY is set); "none" is headless
# QEMU_TARGET=/path.qcow2 -> boot an existing disk instead of a blank one
# ISO="none"          -> boot the target disk only (no installer medium)
if [ -n "${QEMU_TARGET:-}" ]; then
    TARGET=${QEMU_TARGET}
elif [ "$ISO" = "none" ]; then
    # booting "the target only" must never boot a freshly blanked disk:
    # that would destroy the install under test and report a boot failure
    echo "ISO=none needs QEMU_TARGET=<installed disk>" >&2
    exit 1
else
    qemu-img create -f qcow2 "$TARGET" "$SIZE" >/dev/null
fi

# keep the previous run's serial capture (e.g. the install) when the
# installed disk is booted afterwards in the same state dir
[ -s "$DIR/serial.log" ] && mv "$DIR/serial.log" "$DIR/serial.log.$(date +%s)"
EXTRA_DRIVES=()
if [ "$ISO" != "none" ]; then
    # Boot order: target disk first, installer medium second. OVMF
    # ignores `-boot order=/once=` on x86 (QEMU keeps those in the RTC
    # CMOS bytes that only SeaBIOS reads), but it honours the fw_cfg
    # "bootorder" list built from the devices' bootindex properties --
    # and that list is only reachable through -device on this QEMU, not
    # through -drive. So a blank disk still boots the ISO, and the
    # reboot after an install lands on the installed system even though
    # the ISO stays attached. Reinstalling over an installed disk needs
    # the firmware boot menu, which this host's OVMF does not expose to
    # keyboard input reliably (its interactive window is a few ms);
    # tests force the DVD first with a second ide-cd at bootindex=0.
    EXTRA_DRIVES+=(-drive file="$ISO",if=none,id=cdrom,media=cdrom,format=raw,readonly=on
                   -device ide-cd,drive=cdrom,bootindex=2)
fi
VNC_ARGS=()
if [ -n "${QEMU_VNC:-}" ]; then
    VNC_ARGS=(-vnc "$QEMU_VNC")
fi

# Firmware: plain OVMF by default, the Microsoft-keyed Secure Boot build
# on request. pflash needs a writable VARS image, and the package's copy
# must never be written (it is host-wide state), so each run gets a fresh
# copy in $DIR -- that also means an enrolment from an earlier run does
# not silently change what this run is testing.
FIRMWARE_ARGS=(-bios /usr/share/ovmf/OVMF.fd)
FIRMWARE_DESC="OVMF (plain UEFI, /usr/share/ovmf/OVMF.fd)"
if [ "${SECURE_BOOT:-0}" = 1 ]; then
    SB_CODE=/usr/share/OVMF/OVMF_CODE_4M.ms.fd
    SB_VARS_SRC=/usr/share/OVMF/OVMF_VARS_4M.ms.fd
    for f in "$SB_CODE" "$SB_VARS_SRC"; do
        if [ ! -f "$f" ]; then
            echo "qemu-boot.sh: SECURE_BOOT=1 needs $f" >&2
            echo "    install the ovmf package (Microsoft-keyed 4M images)" >&2
            exit 1
        fi
    done
    SB_VARS=$DIR/OVMF_VARS_4M.ms.fd
    cp -f "$SB_VARS_SRC" "$SB_VARS"
    FIRMWARE_ARGS=(-drive if=pflash,format=raw,readonly=on,file="$SB_CODE"
                   -drive if=pflash,format=raw,file="$SB_VARS")
    FIRMWARE_DESC="OVMF Secure Boot, Microsoft keys (code: $SB_CODE, vars: $SB_VARS)"
fi

# A window when the caller is on a display, headless otherwise; QEMU_DISPLAY
# always wins, so scripted/headless runs stay headless. VNC carries the
# display by itself, so asking for it does not also open a local window.
DISPLAY_MODE=${QEMU_DISPLAY:-}
if [ -z "$DISPLAY_MODE" ]; then
    if [ -n "${QEMU_VNC:-}" ]; then
        DISPLAY_MODE=none
    elif [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; then
        DISPLAY_MODE=gtk
    else
        DISPLAY_MODE=none
    fi
fi
echo "display:     $DISPLAY_MODE"
echo "firmware:    $FIRMWARE_DESC"

echo "target disk: $TARGET (${SIZE})"
[ -n "${QEMU_VNC:-}" ] && echo "vnc:         $QEMU_VNC"
echo "monitor:     $MON  (use: socat - UNIX-CONNECT:$MON)"
echo "serial:      $DIR/serial.sock (interactive) + $DIR/serial.log (capture)"

# exec keeps fd 9 (the lock) open for QEMU's lifetime
exec qemu-system-x86_64 \
    -enable-kvm -cpu host -machine q35 -m 4096 \
    "${FIRMWARE_ARGS[@]}" \
    -display "$DISPLAY_MODE" -vga std \
    "${VNC_ARGS[@]}" \
    "${EXTRA_DRIVES[@]}" \
    -drive file="$TARGET",if=none,id=target,format=qcow2 \
    -device virtio-blk-pci,drive=target,bootindex=1 \
    -device virtio-net-pci,netdev=n0 -netdev user,id=n0 \
    -monitor unix:"$MON",server,nowait \
    -qmp unix:"$DIR/qmp.sock",server,nowait \
    -chardev socket,id=ser0,path="$DIR/serial.sock",server=on,wait=off,logfile="$DIR/serial.log" \
    -serial chardev:ser0 \
    "${EXTRA_ARGS[@]}"
