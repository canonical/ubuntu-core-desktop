# Installer follow-ups after the flasher deliverable

## Impact / Priority

Priority: Medium. The installer works end to end on the common
512-byte-sector amd64 machine, so these are validation and product
items rather than a broken install.

Real-hardware VMD/NVMe is the main gap: Intel laptops that use VMD
have not been tested, and QEMU only covers virtio, AHCI and emulated
USB. The minimum target disk is inconsistent: README.md and
INSTALLER-README.txt say 20 GiB, while the flasher accepts any disk at
least as large as the image (~4.9 GB), so a user with a small disk can
start an install that the docs call unsupported. Native 4Kn disks are
refused by design and are about 1% of consumer drives. Installer
language and reinstall erasure are product decisions.

## Context

20261004-installer.md closed once the flasher and its daily publishing
landed. The delivered installer is
20261209-minimal-installer-flasher.md: it boots from USB or optical
media, writes the prebuilt image to the selected disk, and reboots
into the installed system. CI publishes the GNOME image and installer
daily; the KDE image and installer use the same qcow2/ISO flow.

These items were deliberately left out of that deliverable.

## Items

- Real-hardware validation: boot the published ISO on a physical
  Intel VMD/NVMe machine, a USB-SATA/NVMe enclosure, and a USB SSD
  that reports removable=0, under real UEFI Secure Boot.
- KDE end-to-end install: CI boot-tests the KDE installer TUI and the
  KDE image separately, but has not written the image to a disk and
  booted the installed KDE system. Run the clean-install and
  first-boot flow for KDE as was done for GNOME.
- Minimum target disk: decide the product floor, then either enforce
  it in the flasher or change README.md and INSTALLER-README.txt,
  which currently promise 20 GiB while the code checks only the image
  size.
- Installer language: v1 is English-only; decide whether a language
  list is needed.
- Reinstall data erasure: a reinstall leaves old filesystem data
  outside the bmap ranges
  (20261111-installer-bmap-write-optimization.md); decide whether to
  keep that or add an explicit erase option.
- arm64: repeat the flasher build and QEMU matrix on arm64 and record
  the timings; the current numbers are amd64 only.
- Native 4Kn: the flasher refuses 4096-byte-logical-sector targets
  because the image GPT is 512-byte; supporting them needs a separate
  image variant. Documented as an accepted limitation.
