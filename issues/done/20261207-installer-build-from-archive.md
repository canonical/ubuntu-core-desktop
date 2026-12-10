# Installer: build the live environment from the archive instead of repacking the server ISO

## Impact / Priority

Priority: Medium / architecture decision. The prototype installer is a
remaster of the official live-server ISO: it inherits that ISO's live
environment wholesale — its package versions, its release cadence, its
bugs (the casper shutdown issues, LP #2169202 / LP #2169209), and its
internal layout (the casper layer chain and the LAYERFS_PATH trick we
rely on to shadow the subiquity snap). Every Ubuntu Server change lands
in our installer whether we want it or not, and we cannot add or remove
live-environment packages. No user-facing bug today: the remastered ISO
is verified end to end, including Secure Boot (installs in 2.45G of
writes, first boot creates the partitions and seeds).

The point of migrating is to own a minimal live environment: casper +
subiquity/curtin + the signed boot chain + our payload, nothing else.

## Correction to an earlier assumption (Secure Boot)

Earlier in this project it was assumed that a valid Secure Boot chain
could only be obtained by reusing the official media, because the
shim/GRUB are signed by Canonical's signing service. That is wrong.

`shim-signed`, `grub-efi-amd64-signed` and the signed kernel
(`linux-image-*-signed`) are ordinary public packages in the Ubuntu
archive, and they are the *same* Microsoft/Canonical-signed binaries
that end up on official media. Any local from-scratch build
(debootstrap + xorriso, live-build, ubuntu-image, imagecraft) that
installs those packages and wires them into the El Torito / EFI layout
gets an identical Secure Boot chain with no signing service.

Evidence from the repack work (2026-12-07): OVMF with the Microsoft
keys enrolled boots the remastered ISO to the installer TUI, while the
earlier ISO built with an unsigned `grub-mkstandalone` binary is
rejected by the same firmware with "Access Denied -- rejected probably
by Secure Boot" and falls through to PXE. That negative control is the
test any replacement build must keep passing.

## What the live environment actually needs

- casper (live boot, squashfs layers, medium detection, the shutdown
  prompt)
- subiquity (TUI/server backend) and curtin (today bundled inside the
  subiquity snap; a curtin deb exists too)
- the signed boot chain: `shim-signed`, `grub-efi-amd64-signed`, a
  signed kernel
- squashfs-tools, zstd, cpio, gzip (layer unpacking/packing, initrd
  overrides)
- our payload: `pc.img.zst` + `.bmap`, the `install-sources.yaml`
  catalog, the autoinstall config, the md5sum integrity list, and the
  patched curtin until canonical/curtin#72/#73 ship in a released
  subiquity snap

The server live env additionally carries an apt repository (`/pool` +
`/dists`, 1.2G of driver packages) that this installer never uses — the
repack now drops it, and a from-scratch build simply would not include
it.

## Where the current build stands (2026-12-07)

- Remaster of the live-server ISO, trimmed: 3,916,365,824 bytes
  (under the 4 GiB FAT32 limit), no `/pool`/`/dists`.
- Verified: Secure Boot OVMF boots the installer; plain UEFI install
  writes 2,448,046,080 bytes; casper's "remove the medium" prompt;
  reboot into the installed system; first boot creates
  ubuntu-boot/save/data, extends ubuntu-data to fill the disk and seeds
  to the login prompt.
- Verified (2026-12-07): reinstall over an already-installed disk.
  curtin wipes the previous storage before the write (including the old
  backup GPT at the disk end); the intermediate GPT points its backup
  at the image's end, the kernel prints one GPT warning and uses the
  primary, and first boot repairs the layout to the same 5-partition
  disk as a fresh install (`sgdisk -v`: no problems). The old
  filesystems' bulk data is *not* erased -- see the reinstall section in
  `20261111-installer-bmap-write-optimization.md`.
- The curtin/bmap support is upstream as canonical/curtin#72 (dd-zst)
  and #73 (bmap). Until a released subiquity snap carries them, the
  installer ships a patched snap through a casper layer.

## Options

1. **ubuntu-image classic** (the builder the project already knows):
   builds a classic image from a model/seed, which would make the live
   environment ours. An earlier attempt was parked because it needs Snap
   Store access for the subiquity snap; its image definition and ISO
   assembly script were removed with the dead installer path (they are
   in git history). That constraint is about the store, not the design.
2. **imagecraft** (the newer image builder the image pipeline is moving
   to; see the imagecraft PR #95 parity note). If it can emit installer
   media / a live ISO, it is the most consistent choice with the rest of
   the project. Needs a feasibility check first.
3. **live-build + livecd-rootfs locally**: debootstrap the live env from
   the archive, include casper/subiquity and the signed chain, assemble
   with xorriso. Closest to how official Ubuntu ISOs are built and the
   hooks are upstream, but it is a heavier, hook-driven machine.
4. **mmdebstrap + xorriso, hand-rolled**: the smallest possible live
   env, fully controlled, fewest dependencies on Canonical's build
   machinery — but we then own the casper/live-boot glue and the initrd,
   which is where subtle breakage lives.
5. **Keep repacking**: today's approach; lowest risk, inherits the
   server environment.

## Recommendation (staged, each stage independently verifiable)

1. **Now**: ship the trimmed repack as the prototype installer. Done.
2. **Prototype a from-scratch live env**, in parallel and without
   touching the shipped build: prefer (1) or (2) if the builder can be
   used; otherwise (4) as the minimal reference implementation. Target a
   live env with only casper + subiquity/curtin + the signed chain +
   our payload.
3. **Prove it against the same tests the repack passes**: Secure Boot
   OVMF (including the unsigned negative control), plain UEFI install
   with the 2.45G bmap write, first boot to the login prompt, a disk too
   small for first boot being refused, a corrupt image being caught
   before the target is touched, and a reinstall onto a used disk.
4. **Switch the build**, keep the repack recipe as a fallback until the
   from-scratch ISO has a few clean runs.
5. **Delete the patch layer**: once curtin#72/#73 are in a released
   subiquity snap (or the live env uses the curtin/subiquity debs), the
   casper LAYERFS_PATH override and the snap shadowing go away.
6. **Official media, only later**: a `livecd-rootfs` image config +
   Launchpad livefs + cdimage cron is the right home once the snaps are
   store-published and asserted and cdimage is the project's download
   home — the gates in `20261109-build-images-on-launchpad.md`.

## Requirements for the from-scratch build

- Secure Boot: signed shim/grub/kernel from the archive, verified with
  OVMF's Microsoft keys and the unsigned negative control.
- Size: 2.09 GiB compressed image + a live env under 0.8 GiB,
  targeting an ISO of 3.0-3.2 GiB; the measured budget and the
  size-reduction options are in 20261208-installer-iso-size.md.
- Reproducibility: pin the package set (snapshot mirror) and record the
  manifest on the ISO; the live env's subiquity/curtin versions must be
  known and reported.
- Integrity: keep `pc.img.zst` in md5sum.txt (casper-md5check runs
  before the disk is touched) and the bmap range checksums.
- Behaviour parity: subiquity starts on tty1, casper finds the medium,
  the autoinstall (interactive locale + storage) works, the catalog is
  `dd-zst:file`.
- Do not lose the free `grub-efi-amd64-signed` / `shim-signed`
  integration with the hybrid BIOS+UEFI El Torito layout.

## Open questions

- Do we still need the subiquity *snap* in a from-scratch live env, or
  is the `subiquity` deb with the curtin deb enough? The deb path would
  remove the snap-shadowing complication entirely.
- imagecraft vs ubuntu-image classic for installer media — which one can
  produce (or be extended to produce) a live ISO with a signed boot
  chain?
- How much of the live-boot glue (initrd, casper layer chain) can we
  take from packages rather than owning it ourselves?
- How do we track upstream subiquity/curtin changes without inheriting
  the whole server environment?

## Resolution (2026-12-09): superseded by the minimal flasher

No from-scratch Ubuntu live environment will be built. The 2026-12-09
decision in 20261004-installer.md replaces the live environment with a
single-purpose initramfs flasher
(20261209-minimal-installer-flasher.md): the installer only writes the
prebuilt image, so there is no live rootfs to own, no Subiquity snap to
seed, and no Casper layer chain.

The facts in this issue remain useful: the Secure Boot correction
(signed shim/GRUB/kernel are public packages), the live-environment
requirements, the test matrix and the size analysis fed the flasher
design. The flasher's initramfs is built from the archive's signed
kernel and busybox packages rather than a full Ubuntu rootfs.
