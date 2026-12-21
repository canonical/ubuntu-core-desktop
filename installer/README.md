# Ubuntu Core Desktop installer (flasher)

A bootable ISO that installs Ubuntu Core Desktop onto a machine's
internal disk: boot it, pick the disk, type its name, and a prebuilt
image is streamed onto the disk. There is no live system and no package
installation — the medium carries the system image and writes it.

## What it is

```
shim (Microsoft-signed) -> GRUB -> signed Ubuntu kernel
                                   + busybox initramfs
                                     + static Go flasher (/flasher)
                                        |
                                        |  /images/pc.img.zst, streamed
                                        |  through /images/pc.img.bmap
                                        v
                                     target disk
```

The live part is one initramfs: `busybox-static`, the storage and input
modules of the pinned Ubuntu kernel, and a static Go binary. There is no
systemd, udev, snapd or Python on the medium.
`/init` is a busybox shell script that mounts proc/sysfs/devtmpfs,
`modprobe`s the module list and execs `/flasher`; a failing flasher, a
missing payload or the `rescue` kernel word drops to a shell.

The flasher finds the medium itself: only USB-attached and optical whole
disks are scanned. It reads the ISO9660 primary volume descriptor at
byte 32768 (ISO logical block 16, independent of the device's logical
sector size) and mounts only a valid ISO. USB SSDs and enclosures are
included by their USB transport even when they report removable=0;
internal disks are never probed or mounted.

Secure Boot is unchanged: shim, GRUB and the kernel come from the Ubuntu
archive, and the build checks the shim/GRUB signatures with `sbverify`
before it writes an ISO.

The image is written through its block map: only the mapped ranges are
transferred (2.28 GiB of a 4.9G apparent image), each range is checked
against the bmap's SHA256 while it is written, and the compressed
image's SHA256 is verified before the target is touched.

## Medium layout

```
/boot/vmlinuz                 signed Ubuntu kernel
/boot/initrd.img              cpio newc + gzip initramfs
/boot/grub/grub.cfg           the UEFI GRUB menu
/boot/bios-stub.img           Legacy BIOS refusal stub (prints a message, halts)
/efi.img                      FAT16 ESP: EFI/BOOT/{BOOTX64.EFI = shim,
                              grubx64.efi, mmx64.efi} + EFI/ubuntu/grub.cfg
/images/pc.img.zst            the system image, zstd -1
/images/pc.img.bmap           its block map (~3 KB)
/images/SHA256SUMS            sha256sum format, names relative to /images
```

The ISO is UEFI-only: the El Torito catalogue boots `efi.img` through
shim, and the EFI files are also present in the ISO filesystem, so
extracting it onto a FAT stick keeps a bootable `\EFI\BOOT`. A dd'd stick
also boots UEFI from its ESP partition (`-isohybrid-gpt-basdat`). The
volume label is `UCD-INSTALL`; the UEFI boot path finds the medium by
that label.

Legacy BIOS has no boot path: there is no `grub-pc-bin` or `i386-pc`
module set, and no BIOS GRUB/kernel entry. The El Torito BIOS entry and
the isohybrid MBR boot code are a tiny refusal stub that prints
`Please boot in EFI mode.` and halts, so a BIOS/CSM boot of the optical
medium or a dd'd stick explains the failure instead of showing only the
firmware's no-bootable-device message. On a UEFI machine with CSM
enabled, select UEFI boot (or disable CSM).

## Building

```
./installer/build-flasher.sh              # initramfs + ISO + QEMU matrix
./installer/build-flasher.sh --initrd-only  # initramfs only, boot it directly
./installer/build-flasher.sh --iso-only     # reuse the initramfs, build the ISO
./installer/build-flasher.sh --test-only    # run the matrix on the existing ISO
./installer/build-flasher.sh --no-test      # build only, no VMs
./installer/build-flasher.sh --rebuild      # re-extract the cached debs
./installer/build-flasher.sh --allow-placeholder  # dev only, never ships
```

Tools: Go (the payload), `apt-get`/`dpkg-deb` (kernel, busybox, shim,
GRUB debs), `modprobe`/`depmod`/`zstd`/`cpio`/`gzip` (initramfs),
`xorriso`, `mkfs.vfat`/`mcopy`/`mmd` (dosfstools + mtools),
`sbsigntool` (`sbverify`), `gcc`/`ld` (the BIOS refusal stub), `python3`,
`socat`, and `qemu-system-x86_64` + `qemu-img` for the VM matrix
(`--no-test` drops the last two). `SCRATCH` must point at a scratch
directory with room for the test VM's sparse 64G qcow2 disks.

Kernel: the version is pinned to the archive's `linux-image-generic`
candidate and printed. `UCD_KERNEL_VERSION` overrides it, either as
`7.0.0-48-generic` or as the metapackage version `7.0.0-48.48`. The
module set is resolved with `modprobe --show-depends`, so only the real
dependency closure is copied (much of the storage stack is built into
this kernel). Modules are decompressed at build time because busybox
`modprobe` cannot read `.ko.zst`, and there is no zstd binary in the
initramfs.

Deb cache: debs are downloaded unprivileged into
`~/.cache/ucd-installer/flasher/debs` (override the root with
`XDG_CACHE_HOME`) and reused across builds; `--rebuild` re-extracts
them. A matching deb already elsewhere in `~/.cache/ucd-installer` is
hardlinked in rather than downloaded again.

Payload image: by default the repo's `./build.sh --minimal --bmap`
output (`build/pc.img` + `build/pc.img.bmap`) is compressed with
`zstd -1` into `installer/build/cache/pc.img.zst` (+ `.bmap`), keyed on
the image and its bmap so an unchanged image is not compressed twice.
`UCD_FLASHER_IMAGE` overrides the source and accepts either an
uncompressed `pc.img` (compressed into the cache) or an already
compressed `pc.img.zst` with its `.bmap` next to it. The pair is
verified with `bmap_verify.py --verify` before anything is
assembled, so a stale or damaged image fails the build instead of the
user's install.

`--allow-placeholder` installs a shell script instead of the flasher,
for boot-path-only development. It warns loudly, the D1 test fails it,
and the ISO gate refuses to ship a medium without the real binary:
`/flasher` must be an ELF byte-identical to the binary built in the
same run. Never ship a placeholder.

Outputs (`UCD_FLASHER_OUT` overrides the directory):

```
installer/build/flasher/vmlinuz          the archive's signed kernel
installer/build/flasher/initrd.img       the initramfs (~3.6 MB)
installer/build/flasher/root/            the unpacked tree, inspectable
installer/build/flasher/modules.txt      requested -> copied module list
installer/build/flasher/iso/             the staged ISO tree
installer/build/flasher/serial-*.log     serial capture of each VM test
installer/build/flasher/d2-*.png         screendumps of each VM test
installer/build/ucd-installer-flasher-amd64.iso
installer/build/ucd-installer-flasher-amd64.iso.SHA256SUMS
```

The ISO is rebuilt when any input (kernel, initramfs, image, bmap, the
build script) is newer than it; otherwise the existing ISO is reused.

## Booting

GRUB menu (default entry 0, 5 s timeout, hotkey jumps straight to an
entry):

| Entry | Hotkey | Kernel command line |
| --- | --- | --- |
| Install Ubuntu Core Desktop | `i` | `console=ttyS0,115200 console=tty0` |
| Serial console | `s` | `console=tty0 console=ttyS0,115200` |
| Rescue shell | `r` | same as the default, plus `rescue` |

`/dev/console` is the LAST `console=` on the command line, so the
default entry puts the TUI on the VGA screen (kernel messages still go
to the serial line), and the serial entry puts it on `ttyS0` for
headless machines. `/init` mirrors its own log to `ttyS0` whenever that
is not already the console, so a serial capture shows the boot either
way. The rescue entry never starts the flasher; it drops to a shell.

`installer/test/qemu-boot.sh` boots the ISO with a blank target disk,
a monitor socket, a QMP socket and a serial socket:

```
SECURE_BOOT=1 QEMU_DIR=$SCRATCH/vm \
    installer/test/qemu-boot.sh installer/build/ucd-installer-flasher-amd64.iso 64G
```

- `SECURE_BOOT=1` uses OVMF with the Microsoft keys (a fresh VARS copy
  per run; the system file is never written).
- `QEMU_DIR` holds the target, sockets and serial capture; one VM per
  directory, enforced by a lock.
- `QEMU_TARGET=/path.qcow2` boots an existing disk instead of a blank
  one (`ISO=none` does that without the medium).
- `QEMU_DISPLAY=none` forces headless; `QEMU_VNC=127.0.0.1:0` serves
  the display instead.

Driving the TUI by hand:

```
socat - UNIX-CONNECT:$QEMU_DIR/serial.sock          # type into the TUI (serial entry)
printf 'sendkey down\n' | socat - UNIX-CONNECT:$QEMU_DIR/monitor.sock
printf 'screendump /abs/shot.png -f png\n' | socat - UNIX-CONNECT:$QEMU_DIR/monitor.sock
installer/test/qmp-drive.py $QEMU_DIR/qmp.sock key down ret
```

Take screendumps as PNG only: QEMU's PPM screendump is corrupt for
widths not divisible by 4. The build's matrix does all of this itself
(monitor `sendkey`, serial log, PNG screendumps) and is the reference
for scripted runs.

## Installing

The TUI (interactive mode, no arguments) is the product flow:

1. **Medium search** — mounts the medium under `/run/medium` (up to
   15 s for a slow stick) and starts hashing the image in the
   background.
2. **Disk list** — whole disks from `/sys/block` with model, size and
   serial. Up/Down or `j`/`k` move, `r` rescans, Enter selects. The
   installer medium and its partitions are listed as
   `installer medium: <dev> (not selectable)` and never offered as a
   target; optical drives are excluded too. A disk smaller than the
   image is refused with the size in the message.
3. **Confirmation** — the device path, kernel name, size, model and
   serial, then `ALL DATA WILL BE ERASED`. Type the disk's kernel name
   exactly (`sda`, `nvme0n1`, ...) and press Enter; `y`/`yes` are not
   accepted. Esc goes back without writing.
4. **Verify** — if the image hash is still running, the screen waits
   for it. A mismatch aborts before anything is written.
5. **Wipe** — zeroes the first and last 1 MiB of the disk and of every
   existing GPT partition, which removes the old partition table,
   protective MBR and filesystem signatures at both ends. It reads the
   GPT itself rather than running `wipefs`, so it needs no signature
   database in the initramfs, and it logs each span.
   The rest of the old filesystems' data is deliberately left alone.
6. **Write** — progress bar, bytes, rate, ETA and range count.
7. **Reboot** — "Installation complete. Remove the installation medium
   and press Enter to reboot." Enter unmounts, syncs and reboots.
   Ctrl-C aborts; before the destructive phase it reports "nothing was
   written", after it warns that the target is incomplete. The error
   screen offers `s` (rescue shell) and `r` (reboot).

Non-interactive use (the same writer, no TUI):

```
flasher --list                                    # every disk, with its exclusion status
flasher --write IMAGE BMAP DEV [--sha256 HEX]     # write a zstd image via its bmap
flasher --version
```

`--write` without `--sha256` reads the entry for IMAGE from a
`SHA256SUMS` next to it and refuses an unverified image. Neither mode
mounts anything; `--list` works unprivileged, and `--write` is also how
the same image is written to a stick from any Linux host. Outside the
installer (not PID 1) the interactive mode prints the reboot command
instead of rebooting unless `--reboot` is given.

## Size budget

| Component | Bytes | Size |
| --- | --- | --- |
| ISO | 3,000,188,928 | 2.79 GiB |
| kernel (`vmlinuz`) | 17,369,480 | ~17 MB |
| initramfs | 3,230,932 | ~3.1 MB |
| image (`pc.img.zst`) | 2,966,085,094 | 2.76 GiB |
| bmap | 2,943 | ~3 KB |

The live part (kernel, initramfs, the BIOS refusal stub and the EFI
files, which are on the medium twice: in `efi.img` and in the ISO
filesystem) is about 34 MB; kernel and initramfs alone are about 21 MB.
The rest of the ISO is the image the user asked for. The ISO is under
the 4 GiB FAT32 limit.

## First boot and reinstall

The installed disk is the image plus nothing else: one partition
(ubuntu-seed). The installed system's own first boot
creates `ubuntu-boot` (750M), `ubuntu-save` (32M) and `ubuntu-data`
(rest of the disk, ext4 grown to match), then seeds and reaches the
login prompt. The flasher reboots once, right after the write; after
that the boot sequence is the image's own (a reinstall's first boot
also takes the image's first-boot reboot before the login prompt).

- The first boot's GRUB prints `error: no such device: ubuntu-boot.`
  once: the partition it is looking for does not exist until that boot
  creates it. This is expected, not a failure.
- The installed kernel logs to `ttyS0` (the gadget's command line), so
  the harness serial log is the first-boot record; the login prompt
  marks the end of seeding.

Reinstalling needs the firmware to boot the medium again, because the
installed disk wins the boot order. On real hardware use the firmware
boot menu (or the installed GRUB's "UEFI Firmware Settings"). This
host's OVMF does not expose its boot menu to keyboard input reliably
(its interactive window is a few milliseconds), so the QEMU tests force
the DVD first with a second `ide-cd` at `bootindex=0` — OVMF builds its
fw_cfg boot order from device `bootindex` properties and ignores
`-boot order=`. The flasher wipes the old GPT and signatures and writes
the same ranges; the image's first boot recreates the layout with new
ext4 UUIDs. Data outside the mapped ranges is not erased, so a
reinstall is not a secure erase.

## Verification

The QEMU matrix (`installer/build-flasher.sh`, 64G target, 2026-12-21
for the UEFI-only boot matrix; install/reinstall/corrupt-medium checks
from 2026-12-09/10) passed:

- plain UEFI, default entry: boots `/init`, TUI takes over the VGA
  screen (screendump diff), writes, installed disk boots;
- Secure Boot (`SECURE_BOOT=1`): shim/GRUB chain accepted, guest
  reports the Secure Boot efivar and kernel lockdown;
- serial entry: the TUI answers keys on `ttyS0`, the CD-ROM is marked
  as the installer medium, no "could not be matched" warning;
- ISO as a USB hard disk: the stick is the installer medium and only
  `/dev/vda` is selectable;
- SeaBIOS/El Torito and SeaBIOS USB: the BIOS refusal stub prints
  `Please boot in EFI mode.` and halts; no kernel or flasher runs;
- UEFI Secure Boot end-to-end install with the single-partition
  gadget: the write completes, first boot creates `ubuntu-boot` (p2),
  `ubuntu-save` (p3) and `ubuntu-data` (p4), finishes seeding and
  reaches the serial login prompt; booting the installed disk under
  SeaBIOS runs the MBR refusal stub;
- reinstall over a used disk: old GPT and partitions wiped, image
  written, first boot recreates the layout and grows `ubuntu-data`;
- corrupt medium: checksum mismatch on the error screen, zero wipe
  lines, the target's first/last 1 MiB left unchanged.

Still to do on real hardware: the Intel VMD/NVMe path. QEMU covers
virtio, AHCI and the emulated USB paths only.

## Debugging notes

- Put VM disks and logs in `SCRATCH` (a disk-backed scratch directory;
  see the project scratch policy — do not fill `/ram` with 64G targets).
- PNG screendumps only; PPM is corrupt (upstream QEMU stride bug).
- GRUB hotkeys need two presses: the first key stops the countdown.
- busybox has no `blkid`, `lsblk` or `zstd`, and its `modprobe` cannot
  read `.ko.zst` — the build resolves the closure and decompresses the
  modules. `modules.dep` is text only (the `.bin` indexes are removed).
- The payload gate is deliberate: a stale or placeholder `/flasher`
  fails the build instead of shipping. If `--iso-only` reports a
  sha256 mismatch, the initramfs predates the current Go tree — drop
  `--iso-only` and rebuild.
- The pixel-diff check needs `python3-pil`; without it the build warns
  instead of comparing the screendumps.
