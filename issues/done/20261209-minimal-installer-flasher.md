# Replace the live environment with a minimal image flasher

## Impact / Priority

Priority: High. A user downloads a 3.65 GiB ISO to install a 2.09 GiB
system; 1.43 GiB is an inherited Ubuntu live environment that the
installer never uses as a live system. The flasher removes it: the ISO
becomes ~2.35 GB (~2.2 GiB), boots in seconds instead of a full
systemd/udev/Casper boot, and drops snapd, core24, Subiquity, curtin,
probert, Python and the snap-store/preseed problem from the installer.
The user-visible install flow is unchanged: boot the USB, choose the
disk, write the image, reboot.

The trade-off is a small custom TUI in place of Subiquity's
language/storage screens, and owning the disk selection/wipe safety.
Impact derived from the measured budget in
20261208-installer-iso-size.md and the prototype verification in
20261004-installer.md.

## Architecture

- Boot: the signed Ubuntu kernel plus shim/GRUB from the archive (or the
  official El Torito replayed), so Secure Boot is unchanged.
- Live part: an initramfs built from `busybox-static`, a static Go
  installer and the storage/input kernel modules. No systemd, udev,
  Casper, snapd, Python, cloud-init or Subiquity.
- Medium layout:

      /boot/vmlinuz
      /boot/initrd.img
      /boot/grub/grub.cfg
      /images/pc.img.zst
      /images/pc.img.bmap
      /images/SHA256SUMS

- Installer: enumerate whole disks from `/sys/block`, find and mount
  the medium without udev, exclude the boot medium and its partitions,
  show model/size/serial, require a typed confirmation, check the disk
  size, wipe the old GPT/signatures the way curtin does, verify the
  compressed image's sha256 (preloaded while the user chooses), stream
  zstd and write only the bmap ranges with per-range sha256 checks,
  show progress, then prompt to remove the medium and reboot.

## Requirements

- Storage modules: `vmd`, `nvme`, `nvme_core`, `ahci`, `libata`,
  `sd_mod`, `scsi_mod`, `usb-storage`, `uas`, `xhci_hcd`, `ehci_hcd`,
  `ohci_hcd`, `usbcore`, `virtio_blk`, `virtio_scsi`, `virtio_pci`,
  `mmc_core`, `sdhci`, `sdhci_pci`; `isofs`, `sr_mod`, `cdrom`, `vfat`,
  `ext4` and the `nls_*` modules vfat needs for the medium. `depmod`
  the trimmed tree and `modprobe -a` the list in `/init`.
- No udev: poll `/sys/block`/`/proc/partitions` for the medium for
  10-15 s; identify it by the ISO PVD volume label or by mounting and
  looking for `/images/pc.img.zst`. Do the same for target disks; offer
  a rescan.
- Boot-medium exclusion: map the mounted `/images` source to its
  major:minor, read `/sys/dev/block/<maj>:<min>`, walk to the parent
  whole disk, and filter it and its partitions from the target list.
- Image integrity: verify the compressed image's sha256 before the
  destructive write; the bmap's per-range sha256 verifies the
  decompressed data during the write.
- Console: `simpledrm`/`efifb`/`fbcon`, `usbhid`/`atkbd`, `TERM=linux`
  or a small terminfo entry; serial console entry.

## Acceptance criteria

- ISO ~2.35 GB (~2.2 GiB), live part <= 100 MB, with `pc.img.zst` +
  bmap unchanged.
- Full QEMU install: write to a 64G qcow2, boot the installed disk,
  first boot creates the partitions and reaches the login prompt.
- Reinstall over a used disk: old GPT/signatures removed, first boot
  repairs the layout.
- Corrupt image or bmap aborts before the target is touched.
- OVMF Secure Boot with the Microsoft keys; serial console.
- VMD/NVMe, AHCI, USB and virtio disks visible; the boot medium is
  never offered as a target.
- USB medium found within the timeout on a slow stick.

## Tasks

- [x] Go installer: block devices, medium scan/mount, TUI, confirmation,
  size check, wipe, sha256 preload, zstd+bmap writer, progress, reboot.
- [x] Offline writer test: mapped ranges byte-identical to `pc.img`;
  cross-check with `bmap_verify.py --verify`.
- [x] Initramfs build: cached debs, module subset, `depmod`, cpio.
- [x] ISO assembly: signed kernel/GRUB, image/bmap/SHA256SUMS,
  El Torito.
- [x] QEMU test matrix: clean UEFI install, Secure Boot, BIOS,
  reinstall, corrupt medium, boot-medium exclusion, serial console.
- [ ] Real-hardware VMD/NVMe/USB run. Needs the target hardware, so it
      is carried in 20261004-installer.md rather than here.
- [x] Update installer docs and remove the old remaster path.
      `installer/README.md` documents the flasher, the remaster
      scripts and `image_data/` are removed, and `build-flasher.sh`
      prepares the image from `build/pc.img` itself.

## Open questions

- Installer UI language: English-only v1, or a small language list? The
  target's first-boot wizard still handles the system locale.
- Minimum target disk size and the first-boot growth margin; use the
  current installer's check as the baseline.
- Data erasure on reinstall: the current behaviour leaves old filesystem
  data outside the mapped ranges; keep it or add an explicit erase
  option (see 20261111-installer-bmap-write-optimization.md).

These are product questions, not implementation gaps: the flasher ships
English-only v1, checks the target size against the image, and keeps
the current no-erase behaviour. They are carried in
20261004-installer.md.

## Resolution (2026-12-10)

Built and verified. The artifact is
`installer/build/ucd-installer-flasher-amd64.iso`: 2,279,473,152
bytes (2.12 GiB), volume label UCD-INSTALL, sha256
bf428071547f713e6103c0cbb87b94137c6f995009d8c3dd94db2bd7df33de4e.
It boots a signed
Ubuntu kernel with shim/GRUB (Secure Boot unchanged), runs a
busybox-static plus static Go initramfs with no systemd, udev,
casper, snapd, Python or subiquity, and carries
`/images/pc.img.zst`, `/images/pc.img.bmap` and
`/images/SHA256SUMS`. `installer/build-flasher.sh` builds it in one
command (cached debs, trimmed module closure, cpio initramfs, then
the hybrid ISO) and prepares the image from `build/pc.img`; the old
remaster was removed once this path passed.

Payload: `/flasher` is 3,104,930 bytes, sha256
cee9ad93a9d63ad3d59d91705f4e66f247c4765c5231309289288a6d64236380,
identical to a fresh build from HEAD and to the copy inside the ISO
initramfs. The writer test maps the bmap ranges byte-identically to
`pc.img` and cross-checks them against
`bmap_verify.py --verify`; the install write is the same
2.28 GiB of the 4.9G apparent image as before.

Matrix results (QEMU, 64G target, 2026-12-09/10):

- Clean UEFI install: 7 s write; the installed disk reached the
  GNOME first-boot wizard and a serial `localhost login:` in ~3
  min.
- Secure Boot under OVMF with the Microsoft keys: 4 s write, the
  kernel reported lockdown, first boot in ~3 min.
- Reinstall over a used disk: the wipe log shows the old GPT and
  its partitions; 5 s write; first boot and login in ~5.5 min,
  including the image's own first-boot reboot. Final GPT: p1 BIOS
  boot, p2 seed 4.9G, p3 boot 750M, p4 save 32M, p5 data 58.4G
  grown to the 64G target.
- Corrupt medium: checksum mismatch and an error screen, zero wipe
  lines, and the pre-filled first/last 1 MiB spans left unchanged;
  a 3 GiB variant exercised the confirm-then-verify path.
- USB medium exclusion: the stick is listed as the installer
  medium and only `/dev/vda` is selectable.
- Serial console and BIOS boot entries both work; the TUI fits 80
  columns.
- The final ISO's payload is byte-identical to the build that
  re-ran a clean UEFI install: 6 s write, GNOME first-boot wizard
  and a serial `localhost login:` 3 min after the reboot. The
  rebuilt ISO passed the full boot matrix.

Not reproduced: one serial capture showed a `/dev/vdda` frame
during disk enumeration. It has not recurred in any later run and
is recorded here so a future sighting is not treated as new.

Known limitation: native 4Kn disks (4096-byte logical sectors) are
refused. The image's GPT and the wipe's LBA-1 read assume 512-byte
sectors; on a 4Kn disk the firmware looks for the GPT at byte 4096 and
the image would not boot. 512n and 512e disks are supported, and about
99% of consumer drives are 512n/512e, so this is accepted for now. A
4Kn-capable image variant is future work (20261004-installer.md).

Remaining work, carried in 20261004-installer.md: the
real-hardware VMD/NVMe/USB run, the installer language and minimum
disk questions, and the reinstall data-erasure decision.

Commits 03ae9c2..6008a4f (13 commits): design adoption, block and
medium discovery, bmap writer and wipe, the interactive TUI, the
initramfs and ISO build, Secure Boot in the QEMU harness, and the
test fixes.
