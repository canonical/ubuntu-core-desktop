# Ubuntu core desktop needs a proper bootable installer

## Impact / Priority

Users must download a raw .img file and dd it to a drive, and there is
no user-friendly path for installing to a device like a laptop's
internal drive — a user who wanted to install on a laptop would have to
boot some kind of Linux USB drive, download the image, and dd it to the
laptop's internal drive. The majority of users are not going to go
through that hassle, so most cannot install Ubuntu Core Desktop at all.

Impact derived from the original note's symptoms.

The current Ubuntu core desktop install process is to download a drive
.img file and then use dd to write it to a drive. This is A poor user
experience for the average user.  Most importantly, there is no
user-friendly path for installing to a device like a laptop instead of
a USB drive (ubuntu core was designed for OEMs who pre-create a model
for their device, create an image, and then use their internal
production tooling to write the image to the device drive). Today, A
user who wanted to install on a laptop would have to boot some kind of
Linux USB drive and then download the image and then DD it to the
laptop internal drive. The majority of users are not going to go
through that hassle.

## goal

The user should have a simple, easy to use and reliable process for
installing Ubuntu Core Desktop.

- When installing the user should get an up-to-date system.

- The current install process for Ubuntu Core consists of a multi-boot
  process. On first boot, The root partition is created filling the
  drive and it is seeded using snaps from the seed partition. Ideally
  we would Just do a single install to the drive and everything would
  be ready. There would be no need for the second seed and reboot.
  However, this is the way Ubuntu Core was designed and it does verify
  on every device that a factory reset will work and restore it to its
  default setup. So if it's going to be too much work or too difficult
  to change this, then we can live with it.
  DECISION: live with it. This design is fundamental to how snapd
  manages recovery modes, full-disk encryption, and factory resets.

- Users are used to a process where they take some ISO image and write
  it to a USB drive using this software of choice, whether that is DD
  or something else, and then take that USB drive and boot it on their
  target install system. This process has the advantage that by
  publishing some kind of standard format images, it doesn't matter
  whether the user has Windows or an Apple or Linux because there are
  existing software to write ISO images to drives for all of these
  systems. Much of this software will also write raw images too. So we
  can use this flow if we want to.

  One consideration is that many users will want to install a laptop
  where they can't remove the physical drive. So we need to support an
  installer that boots on the device and then writes to the physical
  drive of that device. But some tool that allows users to create and
  pre-configure an Ubuntu Core desktop image. For example, a cli tool
  that Enables adding a user, setting up timezones, configuring
  accessibility, and anything else that is configurable, would be
  useful. It would also be useful for us in our development because
  our existing build.sh does a lot of these things by manipulating
  stuff.

## ideal install process for laptop

- user boots USB drive

- user installs to laptop internal drive

- laptop reboots once

## ideal install process for external USB drive

- user configures image settings from some cli/desktop tool
- tool creates/configures/writes image to selected USB drive

## questions

1. is the Regular ubuntu desktop installer A suitable base to be
   modified for ubuntu core desktop? The process it does is quite
   different - It repartitions a drive and then installs Debian
   packages onto it and then mounts the drive and creates a user and
   sets up things like the locale and timezone and debian repositories
   to install from. I suspect that modifying this might be quite
   challenging, and it would require maintaining two separate paths in
   the installer at different points which it might not have been ever
   designed to do.
   - no, the legacy installer (which provisions partitions, extracts
     .deb packages, and chroots to set up users) is not designed to do
     this.

2. Should we use Subiquity or something else?
   DECISION - yes because Subiquity already works with ubuntu core.
   Revised 2026-12-09: the minimal flasher does not use Subiquity; see
   the decision section below.

3. Does Ubuntu Core have anything that does what we want?
   - ubuntu-image allows you to build an image And pre-configure some
     properties (we already use this to build images).
   - ubuntu-core-desktop-installer was the path used for the
     legacy/prototype ubuntu-core-desktop.

4. Some new desktop installers For other distributions are presenting
   HTTP and HTML to the user. So basically what happens is The user
   can boot from a USB drive but then they can use their phone or
   another laptop to connect to the website of the installer and drive
   it from there. Is that something that would be useful for us?

5. https://github.com/canonical/ubuntu-core-desktop-installer exists
   but has not been updated in three years. Is it any use to us?
   MAYBE - this needs review. ubuntu-core-desktop-installer uses
   Subiquity as its backend. It handles the complex task of taking a
   live environment and provisioning Ubuntu Core's strict,
   multi-partition layout (ubuntu-seed, ubuntu-boot, ubuntu-save,
   ubuntu-data) onto a target internal drive.

## next steps

- review ubuntu-core-desktop-installer and make a recommendation on
  whether this is the right thing for us. What do we need to do to fit
  this into our existing process? If this is not the right thing, then
  what should we do? We can write something from scratch, or we can
  adopt something that other people have used.

## 2026-12-07: minimal-image installer verified end to end

The installer prototype (installer/ in the installer-iso worktree) now
installs the minimal seed-only image produced by `build.sh --minimal
--bmap`, and the whole chain is verified in QEMU/UEFI on a 64G target:

- the installer writes 2.45G (the bmap-mapped ranges of the 4.9G
  image), verified byte-identical to the source image;
- the installed disk boots, and the first boot creates
  ubuntu-boot/save/data and extends ubuntu-data to 58.35G (filling the
  disk) in that same boot, then seeds to the login prompt -- one reboot
  after the installer, no second reboot (UC26 canInstallAndRunAtOnce);
- ISO is 3.7G. The medium integrity check deliberately still hashes the
  2.1G embedded image: a damaged medium must fail before the target is
  touched (the bmap range checks only fire during the write).

## 2026-12-09: decision — replace the live environment with a flasher

The installer only writes a prebuilt image; it does not use Subiquity's
partitioning, LVM/ZFS/RAID, network or autoinstall features. The
inherited live-server environment is therefore unnecessary weight:
1.43 GiB of the 3.65 GiB ISO. Decision: replace it with a single-purpose
initramfs flasher.

- Boot: the signed Ubuntu kernel plus shim/GRUB (Secure Boot is
  unchanged).
- Live part: an initramfs with busybox-static, a static Go installer
  and the storage/input kernel modules; no systemd, udev, Casper,
  snapd, Python, cloud-init or Subiquity.
- Payload: `/images/pc.img.zst` + `.bmap` on the same medium, streamed
  through a native zstd + bmap writer with per-range sha256 checks.
- Size: the ISO is about 2.35 GB (2.2 GiB): the 2.09 GiB image, a
  30-50 MB initramfs, ~17 MB kernel and the boot files, instead of
  3.65 GiB.

The image write and first-boot flow do not change: the flasher writes
the same mapped ranges, the installed disk boots, and snapd install
mode creates ubuntu-boot/save/data on first boot. The boot medium is
excluded from the target list, the old GPT/signatures are wiped the way
curtin does, and the compressed image's sha256 is checked before the
target is touched.

Pass criteria are end-to-end, not a TUI screenshot: install in QEMU,
boot the installed disk to the login prompt, reinstall over a used
disk, abort on a corrupt image before touching the target, Secure Boot
under OVMF with the Microsoft keys, and the serial console. Hardware
coverage must include VMD/NVMe, AHCI, USB and virtio.

This supersedes the from-scratch Ubuntu live environment
(20261207-installer-build-from-archive.md) and the no-snapd Subiquity
path; both are no longer needed. The target's first-boot wizard, seed
sizing and product integration are unchanged. The flasher work is
tracked in 20261209-minimal-installer-flasher.md.

Remaining before this is a product installer:

The items below were the remaining work for the Subiquity remaster; the
2026-12-09 flasher supersedes the live-environment parts.
- reboot UX: casper already handles this -- "Reboot Now" prints
  "Please remove the installation medium, then press ENTER" and waits
  for the medium to go before rebooting. Verified clean end to end
  (remove at the prompt, ENTER, the installed disk boots and seeds).
  Two related upstream bugs apply: LP #2169202 (casper-stop's shutdown
  cache warming is a no-op and misses the late-shutdown files, so
  removing the medium can still produce I/O errors in late hooks) and
  LP #2169209 (the desktop live session waits 90s for
  session-1.scope). Removing the medium BEFORE the prompt wedges the
  shutdown (observed) -- that is the same casper fragility, not an
  installer bug. Needs a real-hardware run, and the casper fix carried
  into the live-server environment the ISO is built from.
- the first-boot user wizard is still a separate step (the tested image
  has no baked-in user, so the serial console ends at the login prompt;
  the desktop session requires the wizard).
- seed sizing: the gadget declares ubuntu-seed 5000M, which is content
  (2.34G) plus a worst-case full-seed remodel, not a measured floor.
  `build.sh --seed-size` now exists to measure a candidate, and the
  build reports the declaration against the image's allocated size and
  warns when a second seed cannot fit. The floor depends on whether a
  new recovery system shares snap blobs (~+0.65G) or duplicates the
  seed (4.68G); measuring it needs a forced recovery-system creation
  (refresh an essential snap to another revision, or remodel) on a
  small-seed image. The seed cannot be grown later, so this number
  must be right before release.
- product integration: the installer build currently lives in the
  installer-iso worktree and consumes a pc.img path; the imagecraft/
  build.sh output interface is still to be settled.

## 2026-12-10: flasher passed the QEMU matrix; product items remain

The minimal flasher (20261209-minimal-installer-flasher.md) now
installs and boots end to end in QEMU: clean UEFI install, Secure
Boot under OVMF with the Microsoft keys, reinstall over a used disk,
abort on a corrupt medium before the target is touched, boot-medium
exclusion, the serial console and the BIOS entry. It ships on a
2.12 GiB ISO with a ~20 MB live part
(20261208-installer-iso-size.md), so the download-size goal is met as
well.

Remaining before this is a product installer:

- real-hardware VMD/NVMe validation. QEMU covers virtio, AHCI and
  the emulated USB paths only; the Intel VMD/NVMe path has not been
  run on a physical machine.
- arm64 timing. The measured write and first-boot times are amd64
  only; the flasher build and the matrix need repeating on arm64.
- installer language and minimum target disk size: the flasher is
  English-only v1 and checks the target against the image size, but
  neither the language list nor the minimum-disk product answer has
  been decided.
- the reinstall data-erasure decision: a reinstall leaves the old
  filesystems' data outside the written ranges (see
  20261111-installer-bmap-write-optimization.md). Keep it or add an
  explicit erase option.
- native 4Kn disk support: the flasher refuses 4096-byte-logical-sector
  targets because the image's GPT is 512-byte. About 99% of consumer
  drives are 512n/512e, so this is accepted for now; supporting 4Kn
  needs a separate image variant.

The docs and default build now point at the flasher, and the remaster
scripts were removed on 2026-12-10.

## 2026-12-10: resolution — installer delivered

The issue's deliverable is met. The minimal flasher
(20261209-minimal-installer-flasher.md) is the installer: it boots from
a USB stick or optical medium, lists whole disks, requires a typed
confirmation, writes the prebuilt image, and reboots into the installed
system. It passed the full QEMU matrix (UEFI, Secure Boot, BIOS,
serial console, USB medium, reinstall, corrupt-medium abort,
boot-medium exclusion) and a clean install plus first boot.

Publishing is part of the daily workflow: build-image publishes the
GNOME image as an uncompressed 64K-cluster qcow2 split into <2 GiB
parts, builds the installer ISO from the same image, boot-tests it,
and publishes the ISO parts with SHA256SUMS and INSTALLER-README.txt.
The KDE image is published in the same qcow2 format, and both
variants publish an installer ISO (KDE installer job e15ae95, run
48648117725 green). The published parts were reassembled and their
hashes matched SHA256SUMS.

The remaining items are tracked separately in
20261210-installer-followups.md: real-hardware VMD/NVMe validation,
the minimum-target-disk decision (docs say 20 GiB, the code checks the
image size), installer language, reinstall data-erasure policy, arm64
timing, and native 4Kn. None of these blocks the delivered install
flow.
