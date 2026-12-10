# Reduce the installer ISO size (1.43 GiB live env for 2.09 GiB image)

## Impact / Priority

Priority: Medium. A user downloads a 3.65 GiB ISO to install a
2.09 GiB system; 1.43 GiB (39%) of the download is the installer's
live environment, inherited wholesale from the server ISO. The ISO has
only ~0.35 GiB headroom under the 4 GiB FAT32 limit that many USB
writers require, so growth in the live env, kernel or initrd can make
the artifact unflashable with those tools. The medium integrity check
also reads the whole ISO, so the extra 1.43 GiB costs install-time I/O.
No functional failure today: the installer is verified end to end,
including Secure Boot. Raise to High if the ISO crosses 4 GiB or if
download size becomes a product complaint.

Impact derived from the measurement below, not from a user-reported
failure.

## Measured budget (2026-12-08)

The current remastered ISO (3,916,431,360 bytes = 3.65 GiB):

```
component                                      bytes          size
pc.img.zst + bmap                        2,240,135,706      2.09 GiB
live environment squashfs                1,540,087,808      1.43 GiB
  ubuntu-server-minimal.squashfs         1,335,115,776      1.24 GiB
  ...minimal.ubuntu-server.squashfs        156,299,264       149 MiB
  ...installer.squashfs                     27,041,792        26 MiB
  ...installer.generic.patched.squashfs     21,532,672      20.5 MiB
  ...installer.generic.squashfs                 98,304        96 KiB
vmlinuz + initrd                           116,973,129      0.11 GiB
boot files, manifests, md5sum.txt           12,543,126        12 MiB
ISO 9660 / El Torito overhead                6,691,591       6.4 MiB
```

Reproduce with:

```
xorriso -osirrox on -indev installer/build/ucd-installer-amd64.iso \
    -find / -type f -exec lsdl
```

## The target image is at its floor

pc.img is 4.89 GiB apparent but only ~2.3 GiB allocated. The seed
partition holds 1.71 GB of snaps, dominated by content the product
needs: gnome-46-2404 (646 MB), mesa-2404 (421 MB), pc-kernel (388 MB),
gtk-common-themes (96 MB), core24 (70 MB) and core26 (64 MB), plus
690 MB under `systems/` (gnome-desktop-runtime 381 MB, core26-desktop
83 MB, snapd 53 MB, ...). That is ~2.4 GB of already-compressed
content, zstd-compressed to 2.09 GiB. Dropping core24 saves 70 MB but
it is a base for snaps in the set; the rest is the desktop itself. The
compressed image is essentially the seed content; the live environment
is the removable part.

## Why the live environment is 1.43 GiB

The server ISO's "minimal" squashfs is 1.24 GiB. "Minimal" describes
the server seed, not the installer footprint: it carries the full
server live userland (python3, snapd, cloud-init, kernel modules and
firmware, casper, and the rest). The 149 MiB and 26 MiB layers are the
server/installer additions, and the 20.5 MiB layer is our patched
subiquity snap. The 95 MiB initrd is the server's full initrd. The
repack keeps this chain because casper and the server's LAYERFS_PATH
walk depend on it; it cannot add or remove packages.

## Decision (2026-12-09)

The chosen fix is not a smaller Ubuntu live environment but no live
environment at all. The installer is a flasher for a prebuilt image: a
signed Ubuntu kernel, a busybox + static Go initramfs, and
`/images/pc.img.zst` + `.bmap` on the medium. That removes the 1.43 GiB
live environment entirely; the ISO becomes ~2.35 GB (~2.2 GiB): the
2.09 GiB image, a 30-50 MB initramfs, ~17 MB kernel and the boot files.

Consequences for the options below:

- Online install: rejected. It moves the 2.09 GiB image to install time,
  which is worse on slow connections, and does not reduce the total
  download.
- From-scratch Ubuntu live environment: superseded. The flasher has no
  live environment to build;
  20261207-installer-build-from-archive.md is closed.
- Target-image shrink: not pursued; the seed content is the product and
  is already at its floor.
- FAT32/4 GiB: not a product requirement. The target is download size,
  not a FAT32 file limit.
- EROFS/squashfs for the live environment: not applicable; the
  initramfs is 30-50 MB and the image is outside it.

The implementation and end-to-end pass criteria are in
20261209-minimal-installer-flasher.md.

## Options

The options below are the pre-decision analysis; the 2026-12-09
decision above supersedes them.

1. Build a minimal live environment from scratch (primary lever).
   This is the switch already planned in
   20261207-installer-build-from-archive.md. A live env with only
   casper, the subiquity snap, the signed boot chain and our payload
   should be roughly 0.6-0.8 GiB, putting the ISO near 3.0-3.2 GiB.
   Builder options and their privilege models are in that issue
   (ubuntu-image classic, mmdebstrap, livecd-rootfs). This issue owns
   the size budget and acceptance criteria; the builder choice and
   Secure Boot proof stay there.

2. Trim the extracted server squashfs in the repack. Remove unused
   files (firmware, docs, server-only tools, extra Python packages)
   and re-squash. This could save a few hundred MiB, but it is
   fragile: the layer is an opaque rootfs with no package database,
   and casper/subiquity dependencies are easy to break. Treat as a
   stopgap only if the 4 GiB limit is hit before the from-scratch
   build lands.

3. Shrink the target image. The compressed image is mostly the seed
   content. The seed carries 26 snaps, including both core24 and
   core26; a per-snap size table would show which are actually
   required. Other levers are the seed declaration and a higher zstd
   level. The target image is the product, so size work here must not
   remove functionality. Background in
   20261112-investigate-smaller-image-size.md and
   20261128-investigate-erofs-zstd-for-snaps.md.

4. Replace the embedded image with a network install. A netboot
   installer would be far smaller, but it needs network at install
   time and changes the product's offline story. Tracked separately
   in 20261116-network-install.md; it is a product decision, not a
   compression tweak.

5. Compression and initrd tuning. Recompressing the live env at a
   higher zstd level may save a little; the image itself is already
   snap-compressed. A storage/USB-only initrd could cut ~50-70 MiB
   from the 95 MiB server initrd, but it must keep casper and the
   subiquity boot path working.

## Recommendation

The chosen fix is the minimal flasher, not a smaller live environment.
Keep the measured budget above as the "before" picture and use the
flasher's measurement as the acceptance evidence. Do not build a
from-scratch Ubuntu live environment for this product; the installer
has no use for one.

Target: ISO <= 2.5 GB (expected ~2.35 GB / ~2.2 GiB), live part
<= 100 MB (expected 30-50 MB), with the bmap install write unchanged
(2.28 GiB / 2.45 GB).

## Open questions (answered 2026-12-09)

- Subiquity live-env floor: no longer relevant; the flasher has no live
  environment. Its initramfs is ~30-50 MB.
- Seed snaps in pc.img: the seed content is the product and is already
  at its floor (2.09 GiB compressed); no target-image shrink is
  pursued.
- FAT32/4 GiB: not a product requirement. The target is download size
  and the live part, not a FAT32 file limit.
- Offline installer: required. The online profile is rejected because
  it moves the 2.09 GiB image to install time and is worse on slow
  connections.
- Initrd: the server initrd is gone; the flasher uses a custom
  storage/input initramfs.

## Acceptance criteria

- A measured size budget for the flasher ISO, reproducible from the
  build.
- ISO <= 2.5 GB (expected ~2.35 GB / ~2.2 GiB); live part <= 100 MB.
- The flasher passes the end-to-end matrix in
  20261209-minimal-installer-flasher.md: Secure Boot, install, first
  boot to the login prompt, reinstall over a used disk, corrupt-image
  abort before the target is touched, VMD/NVMe/AHCI/USB/virtio, and
  boot-medium exclusion.
- No regression in the bmap write (2.28 GiB / 2.45 GB) or the
  first-boot seeding flow.

## Resolution (2026-12-10)

The live environment was removed entirely: the flasher has no Ubuntu
live session, only a signed kernel and a small initramfs. Measured on
the final artifact, `installer/build/ucd-installer-flasher-amd64.iso`:

```
ISO total                         2,279,473,152 bytes   2.12 GiB
live part (kernel + initramfs)                          ~20 MB
pc.img.zst + bmap                                       ~2.09 GiB
boot files and ISO overhead                             the rest
```

Both targets are met: the ISO is 2.12 GiB against <= 2.5 GB, and the
live part is ~20 MB against <= 100 MB. The 4 GiB FAT32 concern is
gone with ~1.7 GiB of headroom, and the medium integrity check now
reads ~2.1 GiB instead of 3.65 GiB.

The bmap write is unchanged: the same mapped ranges of the same
image, 2.28 GiB written per install, verified byte-identical and
range-by-range by sha256. The install and first-boot flow are
verified end to end in 20261209-minimal-installer-flasher.md; the
measured "before" budget above is kept as the historical record.
