---
upstream:
  - https://github.com/canonical/curtin/pull/72
  - https://github.com/canonical/curtin/pull/73
waiting_since: 2026-12-07
---
# Installer writes should use bmap block maps: 4.8 GiB not 21.5 GB

Local work is done. The installer is superseded by the minimal flasher
(20261209-minimal-installer-flasher.md), which writes bmap ranges
natively in Go; the upstream curtin PRs remain for MAAS and other
curtin users. Waiting on review of canonical/curtin#72 (dd-zst
support) and #73 (bmap writer, stacked on #72).

## Impact / Priority

Priority: Medium. Installer impact is resolved by the flasher; the
remaining impact is on curtin users such as MAAS. Every raw-image
install writes the FULL image stream to the target — ~21.5 GB
including ~14G of padding/zeros the target does not need — where a
bmap-block-map write needs only the 4.8 GiB of allocated extents.
Install time scales with --image-size (a 50G image would write 50G);
the note calls the full-stream write "unacceptable for the product
installer".

Impact derived from the original note's described symptoms.

## background

The thin installer prototype (installer/ branch in
~/git/ucd-installer-iso, see its README) dd's the raw core image onto
the target via curtin. Measured during the first successful
end-to-end install (QEMU/UEFI, 64G target, KDE image):

    virtio0: wr 21.553 GB over 21135 ops

That is the FULL image stream written to the target, zeros included.
Install time is dominated by writing ~14G of padding/zeros that the
target does not need. This scales with --image-size: a 50G image
would write 50G. Unacceptable for the product installer.

## confirmed current behaviour

Root cause, exact location:

    curtin/commands/block_meta.py :: write_image_to_disk()

        util.subp(args=[
            'sh', '-c',
            fetch + extractor[source['type']] + ' | dd bs=4M of="$2"',
            '--', uri, devnode])

`dd bs=4M of="$2"` has no conv=sparse: every byte of the decompressed
stream is written, zero runs included. Verified empirically:

  - install blockstats: 21.553 GB written (matches full image size)
  - the dd layout comes from subiquity: for dd sources the storage
    controller emits {"layout": {"name": "dd", "match": {"path": ...}}}
    (subiquity/server/controllers/storage.py, dd_target / render())

Note this code path is shared with MAAS raw-image deployment, so the
fix benefits MAAS too.

## why not just conv=sparse

`dd bs=4M conv=sparse of="$2"` is a one-line fix and was validated on
our image: decompressing pc.img.xz with conv=sparse allocates 4.9G
instead of 21G. BUT conv=sparse changes the contract of the write:

  - it skips ALL-ZERO blocks, conflating "block contains zeros" with
    "block content does not matter". Regions the image author
    intended to be zero end up containing stale data from the target
    disk.
  - filesystems do not care (ext4/vfat free-space content is
    unspecified), but byte-exactness is lost, and on reinstalls
    stale data remains recoverable from free blocks.

ChromiumOS faced the same choice and requires the destination to be
zero-filled first (image_to_vm.sh documents this explicitly). Zeroing
the destination first is correct but expensive on slow media, and
blkdiscard only gives zero-readback on devices reporting RZAT/DRAT
(and not at all on USB HDDs).

## recommended fix: bmap block maps

bmaptool (yoctoproject/bmap-tools, packaged in Ubuntu) is a smarter
dd: a small .bmap sidecar lists exactly which block ranges of the
image contain data (allocated extents). Copies write only those
ranges. Unlike conv=sparse it is EXACT: allocated blocks containing
zeros are still written; only genuine holes (never written at build
time) are skipped. Every range carries a SHA256, so the installer
verifies the write as it goes.

Measured on our actual image (pc.img, KDE variant):

    pc.img:            21G apparent, 4.8G allocated (ubuntu-image
                       writes its output sparsely -- verified)
    bmap:              28 KB sidecar
    BlocksCount:       5,246,976 blocks  = 21.5 GB
    MappedBlocksCount: 1,254,196 blocks  =  4.8 GiB (23.9%)
    bmaptool copy:     51.6s, 94.9 MiB/s (to a local file, container)

4.5x less written, checksum-verified, and the ratio improves for
GNOME (less content) and does not degrade for larger --image-size
(padding is never mapped). bmaptool decompresses the .xz on the fly,
so the shipped artifact stays pc.img.xz + a 28 KB .bmap.

This is the standard embedded-Linux deployment flow (Yocto ships
image.wic.bz2 + image.wic.bmap for exactly this reason).

## proposed implementation

1. build pipeline: after ubuntu-image, run `bmaptool create pc.img`
   and ship pc.img.xz + pc.img.bmap. (ubuntu-image could grow a
   --bmap option upstream.)
2. curtin MR: write_image_to_disk() uses `bmaptool copy "$uri"
   --bmap "$bmap" "$devnode"` when a bmap accompanies the source,
   falling back to plain dd otherwise. The dd layout config gains an
   optional bmap path (subiquity passes it from the source catalog).
3. subiquity: the source catalog / dd layout carries the bmap
   reference (convention: same basename, .bmap suffix, like Yocto).
4. live env: bmap-tools must be present (small python package;
   check whether snapd's deps already pull it into the live image,
   else add it to the installer environment's packages).
5. contract: document "ranges not present in the bmap are
   unspecified on the target". Optionally blkdiscard the target
   first for hygiene/privacy on reinstall (near-instant on
   solid-state media; skip on devices without discard).

## caveats

- bmap skips holes, not zero-filled blocks: it only helps because
  ubuntu-image writes sparse output. If the build pipeline ever
  changes to allocate the full file, regenerate or the map covers
  everything. (Could assert: mapped% sanity-check in CI.)
- COMPRESSION IS MANDATORY FOR THE ISO (do not "optimise" it away):
  ISO9660 cannot represent sparse files, so an uncompressed pc.img
  in the ISO would materialise its ~15G of unwritten free space as
  zeros: a 20 GiB ISO instead of 4.5 GiB. The gzip/zstd saving comes
  almost entirely from those holes, NOT from the snap payload (the
  squashfs snaps are incompressible and pass through ~1:1; the data
  partition's preseeded snap copies likewise).
- decompression cost on the target: MEASURED (2026-11-12, full
  21.5G stream to /dev/null): zcat (gz) 8.6s, zstd -d 3.2s, raw cat
  3.0s. The format choice is a ROUNDING ERROR per install -- the
  zero runs decompress at memcpy speed in every format. bmap does
  the heavy lifting (21.5 GB -> 4.8 GiB written); do not add zstd
  support for install time. zstd is only marginally interesting for
  ISO size (4.4G vs 4.5G) -- not worth the stage-packages/base
  coupling. NOTE: if a future "download + write" flow uses bmaptool
  over HTTP (range requests), the artifact can be the RAW image +
  bmap with no compression at all: only mapped ranges are
  downloaded.
- FDE unaffected: with FDE the initramfs creates/encrypts
  ubuntu-data at install regardless of the dd shape; the bmap only
  changes how the image bytes reach the disk.

## related findings from the same session (context)

- modeenv burn-in trap: build.opt2/pc.img has modeenv mode=run /
  good_recovery_systems set -- the image file was booted during
  development, so its first-boot (device initialisation) is already
  burned in. Any dd of it skips install mode entirely; that is why
  our installed system showed no initialisation and kept the baked
  12.4G ubuntu-data. NEVER test installer flows with a reused image
  file; the payload must be a fresh CI-style build.
- snapd does not grow an EXISTING ubuntu-data: 21G image on a 64G
  disk installs with data at its baked size (12.4G), ~45G
  unallocated. The gadget declares ubuntu-data: 1G, and the docs
  state the data partition is "often minimally sized in the image
  but extended during device initialisation to use all the space
  available" -- i.e. the designed flow is a minimal fresh image
  whose data is extended at first boot. Verify extension on a fresh
  (never-booted) image; if it does not happen, the fallback is an
  install-device hook in the gadget (growpart + resize2fs).
- ubuntu-seed content is only 2.2G inside a 7G partition (gadget
  declares 7000M, sized for rollback headroom: UC keeps the
  previous recovery system). With bmap, partition padding costs
  nothing at install time, so oversized seed/boot are fine; shrink
  them only if artifact/download size ever matters (the xz already
  compresses the padding to nothing).

## artifact strategy (agreed)

- source of truth: the minimal, never-initialised image + .bmap,
  consumed by the ISO installer.
- the 20G ready-to-run dev image remains a dev convenience (the dev
  run flow burns its first boot anyway -- it is a consumable, never
  shipped).
- shipping a pre-expanded disk image artifact is optional; it can
  be derived from the minimal one (truncate + growpart + resize2fs)
  or dropped in favour of ISO-only.

## todos

- [x] LOCAL PROOF OF CONCEPT DONE (2026-11-12): the curtin bundled
      in the subiquity snap is patched (installer/patch_curtin_bmap.py)
      and shipped via a casper overlay layer; the ISO carries
      pc.img.gz + pc.img.gz.bmap. Verified end-to-end: install wrote
      7.47 GB (vs 21.5 GB full-dd), all 233 bmap range sha256 checks
      passed, the installed system booted to a serial login prompt.
      See ~/git/ucd-installer-iso installer/README.md.
- [x] artifact switched to zstd (commit a6c07d3): pc.img.zst +
      pc.img.zst.bmap, catalog type dd-zst:file, the patched writer
      streams with "zstd -d -c" (zstd is in the live env AND the
      subiquity snap ships the full zstd toolset usr/bin/zstd* --
      the snap is classic-confined so it sees the live env too;
      verified in the snap tree inside the ISO). zstd -1 builds the
      artifact in 27.8s; decompress of the 21.5G stream = 3.2s
      (vs 8.6s gz). dd-zst:file was recognized by subiquity/curtin
      in the verification install (the extract started).
- [x] ROOT CAUSE of the zstd install failure (2026-11-12, the
      current blocker): subiquity's Integrity controller aborts the
      install because CASPER'S MEDIUM MD5 CHECK FAILED
      (/run/casper-md5check.json, read by
      subiquity/server/controllers/integrity.py -- casper-md5check
      verifies every file in the medium's md5sum.txt). Local
      verification of the built ISO found THREE bad entries in our
      md5sum.txt:

        1. ./md5sum.txt lists itself with the hash of an EMPTY file
           (the shell redirect creates it before find runs) --
           d41d8cd98f00b204e9800998ecf8427e -- guaranteed mismatch.
        2. ./casper/efiboot.img and 3. ./casper/bios.img are listed
           but EXCLUDED from the ISO graft (xorriso -m, they are
           eltorito intermediates) -- "FAILED open or read".

      Fix in build-installer.sh: generate md5sum.txt excluding
      md5sum.txt, efiboot.img, bios.img:

        (cd "$ISO_STAGING" && find . -type f ! -name md5sum.txt \
         ! -name efiboot.img ! -name bios.img -print0 | \
         xargs -0 md5sum) > "$ISO_STAGING/md5sum.txt"

      (cd first so the entries are ./casper/... like casper expects).
      NOTE: the earlier full-dd (gz-era) install completed despite
      the same md5sum.txt bug -- the casper-md5check result likely
      raced the install or was skipped; do not rely on that.
      STATUS 2026-11-12: FIXED (commit b9154d5) and verified against
      the rebuilt ISO: all 18 entries pass, no excluded names. The
      next install run got PAST the Integrity check (no abort).
- [x] SECOND root cause of the zstd install failure (2026-11-12,
      found via the installer shell + serial dump of the curtin
      log): CURTIN'S util.sanitize_source() whitelist. It matches
      the source URI prefix against a hardcoded supported list
      (tgz, dd-tgz, dd-tbz, dd-txz, dd-tar, dd-bz2, dd-gz, dd-xz,
      dd-raw, fsimage, fsimage-layered) and DEFAULTS unknown
      prefixes to {'type': 'tgz', 'uri': <full uri>}. dd-zst was
      not in the list, so the source became type tgz; curtin
      extract only SKIPS types starting with dd- (source['type']
      .startswith('dd-') -> continue) and otherwise runs the
      generic wget pipeline -- hence "Resolving dd-zst (dd-zst)...
      failed: name resolution" and the install abort. dd-gz worked
      in the verified gz-era run ONLY because it happens to be
      whitelisted. Recognized dd-* sources are written by
      block-meta's write_image_to_disk() -- which is exactly the
      patched function (bmap branch sits before the extractor map
      lookup, so the bmap path needs only the whitelist; the
      dd-zst extractor-map entry is for the no-bmap fallback).
      FIX (commit 5cd5ac3): patch_curtin_bmap.py now also patches
      curtin/util.py (adds 'dd-zst' to the supported list,
      anchored on "'dd-gz', 'dd-xz', 'dd-raw',"); dry-run verified
      on a fresh snap extraction (py_compile OK).
- [x] FOURTH root cause (2026-11-12, the decisive one): the
      patched snap was never RUNNING at all. The installer layer
      pre-places the ORIGINAL subiquity snap at the RUNTIME path
      var/lib/snapd/snaps/ in addition to the seed path; the patch
      layer only shadowed seed/snaps/. snapd loop-mounts the
      runtime path, validates it against the seed assertions (the
      original matches -- it IS the asserted snap) and never reads
      our patched seed copy. Verified live in the VM: the union
      seed file is the patched snap (md5 e43dde90...), but
      /var/lib/snapd/snaps/ and /snap/subiquity/7403 were the
      ORIGINAL (f6d7e9f9..., dd-zst count 0). So BOTH curtin
      patches (bmap writer AND the sanitize_source whitelist)
      never executed -- the wget failure was the UNPATCHED curtin.
      Fix (commit 307e3d7): the patch layer now shadows
      var/lib/snapd/snaps/ as well.
- [x] FIFTH root cause (2026-11-12): the bmap branch
      BARE-RETURNED from write_image_to_disk(), discarding the
      return value meta_simple needs: rootdev =
      write_image_to_disk(...); mount rootdev /target. Symptom: the
      bmap write COMPLETED (all 233 ranges, 5137186816 bytes --
      blockstats 5.139 GB matched exactly), partprobe ran, then
      curtin crashed with "TypeError: expected str, bytes or
      os.PathLike object, not NoneType" at block_meta.py
      meta_simple's mount (rootdev=None). Fix (commit 641a179):
      the branch only skips the dd pipeline (_wrote_bmap flag
      wraps the dd subp call); the upstream tail (partprobe, 3x
      udevadm trigger/settle loop,
      block.get_root_device([devname], paths=["curtin",
      "system-data/var/lib/snapd", "snaps"])) runs for both paths.
      HISTORY CORRECTION: with the bare return present since
      1030aaa, NO TUI-driven install could have completed through
      the bmap path -- the earlier "end-to-end verified" runs
      completed via the dd fallback (21.5 GB), and the 7.47 GB /
      checksum / cmp evidence verified the WRITER alone (not the
      install flow). The zstd+bmap install pipeline is verified
      END-TO-END only after this fix.
- [x] THIRD issue found and fixed (2026-11-12): the PATCH LAYER
      CACHING. build-installer.sh built the patched-snap layer
      only if absent; staging persists across builds, so the
      previous ISO shipped the GZ-ERA layer (zcat writer, no
      dd-zst extractor entry) even though the patcher had been
      updated -- the zstd writer never reached the ISO. Fix (same
      commit): rebuild the layer when patch_curtin_bmap.py is
      newer (-nt) than the layer. LESSON (twice now): ANY change
      to build inputs (patcher, artifacts) must invalidate the
      staging cache, or verify the shipped ISO contents before
      trusting a rebuild.
- [x] NEXT STEP -- DONE (2026-11-12 16:3x): the zstd+bmap install
      is VERIFIED END-TO-END. Rebuilt ISO (8529c41d, 6.0G;
      pre-flight green: md5 all-pass, seed==runtime snap
      identical, util.py dd-zst=1, _wrote_bmap guard=3, helper=2,
      rootdev tail intact), fresh 64G VM, TUI drive: Integrity
      PASS -> dd-zst recognized -> bmap write 233 ranges /
      5137186816 bytes, all sha256 pass -> "Installation
      complete!" (total guest write 5.199 GB vs 21.5 GB full-dd =
      4.1x less data) -> ISO ejected via QMP -> reboot -> the
      installed system boots to "Ubuntu Core 26 ... core-desktop
      login:" on serial; partition layout on the installed disk
      verified with sfdisk --dump (bios 1M / seed 7G / boot 750M /
      save 32M / data 12.4G, data NOT extended -- expected: the
      source image is pre-initialised, modeenv burned in).
      Commits: b9154d5 (md5), 5cd5ac3 (sanitize_source), 307e3d7
      (runtime-path shadow), 641a179 (rootdev return). The
      clean-room desktop confirmation + the
      device-initialisation extension test still need a FRESH
      never-booted image (plain `build.sh --desktop gnome` -- see
      the correction at the extension-test todo below).
- [x] curtin MRs FILED (2026-12-07): canonical/curtin#72 adds dd-zst
      (sanitize_source + extractor map); canonical/curtin#73 adds the
      bmap writer (new curtin/bmap.py, used when <image>.bmap exists,
      dd fallback otherwise; stacked on #72 because the compressed-image
      case needs the dd-zst type). Both carry unit tests; #73's writer
      verifies BmapFileChecksum/ChecksumType, handles a partial last
      block and checks the stream length. The local installer patch
      and these PRs share the same logic (the PR version is the cleaned
      up module).
- [x] bmap create step in the image build pipeline: DONE 2026-12-07
      as `build.sh --bmap` (writes pc.img.bmap after the optional
      truncate and prints mapped blocks + ratio); build-installer.sh
      copies <image>.bmap when present and falls back to bmaptool
      create. The product pipeline should pass --bmap and assert the
      mapped ratio (a bmap covering ~100% of the image would mean the
      build stopped writing sparse output).
- [x] bmap path plumbing: DECIDED 2026-12-07 -- keep the Yocto
      filename convention (<image>.bmap next to the image), so no
      subiquity change is needed; both the patched curtin and the
      upstream PR resolve it after stripping file://. An explicit
      source-catalog field can follow if subiquity ever wants to
      advertise it in the UI.
- [x] bmap-tools dependency: N/A -- the writer is stdlib only (zstd
      CLI as for dd-zst). The upstream PR uses the same approach, so
      no bmap-tools package is needed in the live env or the snap.
- [x] verify device-initialisation extension on a FRESH image:
      DONE (2026-11-12 23:5x) -- THE DECISIVE ANSWER: YES, IT
      EXTENDS. The owner built a fresh never-booted image
      (build/pc.img, 21G apparent, 2.3G allocated, mtime
      2026-11-12 23:23). Installed via the zstd+bmap ISO (total
      guest write 2.436 GB = exactly the 594316-block bmap; ~40s
      write phase), rebooted, first boot ran device
      initialisation (snapd seeding ~4 min), then the serial
      login appeared. Logged in as your_username: lsblk shows
      ubuntu-data EXTENDED 12.4G -> 56.4G (filling the 64G disk),
      df confirms the ext4 was resized too (/dev/vda5 56G, 6.4G
      used), modeenv mode=run with recovery system 20261112.
      CONSEQUENCE: minimal images are SAFE -- ship a small
      ubuntu-data, device initialisation claims the rest of the
      disk on first boot. No gadget install-device hook needed,
      no growpart/resize2fs instructions needed for the normal
      path. See `20261112-investigate-smaller-image-size.md`
      test 3.
      CONTEXT: at the time of the original note, no --image-size
      flag existed on build.sh (the 20G was hardcoded at build.sh's
      ubuntu-image call; an unknown flag makes build.sh exit "Unknown
      flag") -- the
      fresh 20G image was enough for the test; building SMALL
      images natively (the smaller-size note) needs a temporary
      local edit of that line or a real --image-size flag (small
      upstreamable improvement). /input in the build container
      is a READONLY bind of the build dir -- a different image
      goes to /root/newimg/ via lxc file push.
      HARDWARE GOTCHA (2026-11-12 23:32): lxc file push does NOT
      preserve sparseness -- the pushed pc.img materialized to
      21G dense in the container, and bmaptool create mapped
      5246976 blocks (~20 GiB/install -- the optimization
      silently dead). FIX in the container: "fallocate
      --dig-holes <img>" (content unchanged, md5 identical,
      allocation back to 2.3G), then regenerate the bmap. The
      artifact pc.img.zst was never affected (zstd compresses
      zeros either way; 2.1G for this image). Bind mounts (like
      /input) DO preserve sparseness.
- [x] decide blkdiscard-before-write (hygiene on reinstall):
      DECIDED 2026-12-07 -- not needed for the GPT reason: curtin wipes
      previous storage before a dd/bmap write, including the old backup
      GPT (verified by reinstalling onto a first-booted disk). The old
      data itself survives in the untouched part of each partition; see
      the reinstall section at the end.
- [x] optionally: gadget PR shrinking ubuntu-seed 7000M ->
      5000M: DONE (2026-11-13, branch smaller-seed in
      pc-amd64-gadget-desktop, both amd64+arm64 yamls). Seed
      content measured 2.34 GiB (1.6G shared snaps + 649M
      per-system snaps + EFI); 5000M holds a worst-case
      full-seed remodel duplication (4.68 GiB). The PR is NOT
      hygiene-only anymore: the build-time image carries only
      BIOS Boot + ubuntu-seed (boot/save/data are created on
      first boot, verified), so the seed declaration sets the
      minimum image size. See
      `20261112-investigate-smaller-image-size.md` (which has
      the full measurements and the seed<declaration boot-loop
      proof). Install time is already solved by bmap
      (unchanged: the mapped block count is identical for the
      minimal image).
- [x] installer/README updated 2026-12-07 with the minimal-image
      install, the build container setup, the harness caveat and the
      new limits. (No standalone PR#95 parity note exists in this
      tracker; the imagecraft-parity item lives in the smaller-image
      note's history.)

## verification state at compaction (2026-11-12 ~15:30)

- the md5-fixed ISO (b8aa16a6...) passed the Integrity check but
  the install STILL aborted: curtin wget'd the dd-zst URI
  (sanitize_source whitelist, see above). Its VM died at the
  "problem completing the installation" dialog; both root causes
  are now fixed (b9154d5, 5cd5ac3) and a rebuild with BOTH
  patches is in flight.
- debugging technique that worked: installer shell (TUI Help menu
  -> Enter shell), then type commands IN SMALL CHUNKS (qmp
  send-key drops keystrokes on long batches) writing to
  /dev/ttyS0, read via serial.log on the host. Key files in the
  live env: /var/log/installer/curtin-install.log,
  subiquity-traceback.txt, curtin-errors.tar.
- the harness: a QEMU-driven VM, the drive helper
  installer/test/qmp-drive.py, the TUI flow: language Enter ->
  storage Tab+Enter -> confirm down+Enter.
- worktree: ~/git/ucd-installer-iso branch installer-iso; the
  patcher regex cleanup (no-backslash) is UNCOMMITTED -- commit
  it.

## 2026-12-07: minimal-image install verified; writer hardened; MRs filed

The installer now consumes a `build.sh --minimal --bmap` image and the
whole flow is verified end-to-end (QEMU UEFI, 64G target):

- image: 5000M seed (gadget PR #18 landed directly on desktop/26 as
  7c23218), 4.9G apparent, 2.3G allocated, bmap 597,153 blocks.
- install: 2,448,037,888 bytes written (2.45 GB, 46% of the image);
  previously 5.14G for the 20G image, and a full dd of this image would
  be 4.9G.
- integrity: the installed seed is byte-identical to the source image
  (compared pc-kernel snap md5s); the ISO's bmap is identical to the
  build artifact.
- first boot: created ubuntu-boot 750M / ubuntu-save 32M / ubuntu-data
  58.35 GiB (filling the disk; ext4 resized to match), seeded, and
  reached the login prompt in that same boot -- no second reboot.
- ISO: 3.7G (01ebc35c...), md5sum.txt has 19 entries and no
  pc.img.zst.

Writer hardening before the run (commit 395316c): the old writer
trusted a bmap whose own checksum it never checked, so a truncated map
parsed as a subset of ranges and the install "succeeded" with data
missing. It now verifies BmapFileChecksum (and BmapFileSHA1 for 1.3),
refuses a checksummed format with no checksum, honours ChecksumType,
derives the decompressor from the source type, sizes the last range
from ImageSize (partial last block) and checks the total stream length.
Exercised against bmaptool 3.9 maps plus corrupt/truncated/wrong-image/
short-stream inputs.

Other changes: build-installer.sh refuses an image with more than the
two build-time partitions (a booted image would skip device init),
invalidates the cached zst+bmap on image size/mtime change, drops
pc.img.zst from md5sum.txt (the bmap covers the same bytes better),
builds the patch layer in tmpfs with trusted.* xattrs excluded (the
unprivileged build container cannot write the overlay xattrs carried by
the published subiquity snap), and leaves an already-bmap-capable
curtin unpatched.

Open: reinstall hygiene (old data in free space survives a reinstall;
see the 2026-12-07 reinstall section -- the GPT part is resolved, the
data-erasure part is a product decision); upstream review of #72/#73;
seed floor measurement (see 20261207 seed-sizing note in
20261004-installer.md).

## 2026-12-07: reinstall onto a used disk (stale GPT) verified

The open question was whether a bmap write onto a disk that already
has an OS leaves a stale backup GPT behind and whether first boot
repairs it. Measured on QEMU UEFI with a 64G qcow2 target:

1. Installed the ISO on a blank disk, first-booted it to the login
   prompt: 5 partitions, ubuntu-data to the disk end, backup GPT at
   LBA 134217727, ubuntu-boot/save/data UUIDs
   b290d744/0f8aa729/2c3787ad.
2. Booted the same ISO again with the used disk attached (OVMF picks
   the installed ESP first; ESC at the TianoCore splash opens the boot
   manager, or use the installed GRUB's "UEFI Firmware Settings"),
   installed over it, and powered off at the completion dialog so the
   disk could be inspected *before* first boot.
3. Offline inspection of that intermediate disk (2 partitions only):
   - the GPT is internally consistent at the image's size: primary
     alternate LBA 10246143, backup there too, last usable 10246110;
   - it does not match the 64G disk: `sgdisk -v` reports "The secondary
     header's self-pointer indicates that it doesn't reside at the end
     of the disk", and the next kernel boot prints "Primary header
     thinks Alt. header is not at the end of the disk. 10246143 !=
     134217727 / Use GNU Parted to correct GPT errors", then continues
     with vda1 vda2 (same warning as a first install on a blank disk --
     it comes from writing a 5.25G image to a bigger disk, not from the
     reinstall);
   - proof of what removed the old layout: the disk's last sector (old
     backup GPT) and the first/last 1 MiB of every old partition are
     zero, while the rest of the old filesystems is intact (the old
     ubuntu-data backup superblock, 128 MiB in, still carries UUID
     2c3787ad). curtin wipes previous storage before a dd/bmap write:
     clear_holders -> wipe_volume(dev, 'superblock') -> quick_zero()
     runs wipefs -a and writes 1 MiB at each end of the disk and of
     every pre-existing partition (curtin/block/__init__.py:1194).
     So "a stale GPT backup from a previous layout survives a bmap
     write" is NOT true for this pipeline; it would need the bmap
     writer used outside curtin (e.g. a bare bmaptool copy).
4. First boot of the reinstalled disk: same as a first install --
   kernel uses the primary GPT, gadget install mode creates
   ubuntu-boot 750M / ubuntu-save 32M / ubuntu-data 58.35 GiB with new
   ext4 UUIDs (b9614868/031d5869/bef43f12), seeds and reaches the
   login prompt. Final offline `sgdisk -v`: "No problems found",
   backup GPT at LBA 134217727, identical layout to the first install.

Decision: no blkdiscard-before-write for the GPT reason -- curtin
already removes the old table and the first boot relocates the backup
GPT. The remaining, separate issue is data erasure: a reinstall leaves
the old filesystems' data on disk (only their first/last 1 MiB are
zeroed and the image's mapped ranges overwritten). That is a product
decision, not a correctness bug, and a silent whole-disk erase in the
installer would be a costly and risky extra step; if it is wanted it
should be an explicit "erase disk" option.

## 2026-12-10: the flasher implements the writer; the oracle passes

The flasher (20261209-minimal-installer-flasher.md) carries this
issue's writer natively in Go: it streams `/images/pc.img.zst`,
decompresses with an embedded zstd decoder and writes only the
bmap-mapped ranges, verifying each range's sha256 and the bmap's own
checksum before the target is touched. The offline writer test
proves the mapped ranges are byte-identical to `pc.img` and
cross-checks them against `patch_curtin_bmap.py --verify`, the same
oracle the patched curtin used. The write is unchanged at 2.28 GiB
of the 4.9G apparent image; only the writer changed, and installs
now take seconds rather than the ~40 s of the subiquity path.

The upstream curtin PRs canonical/curtin#72 and #73 remain separate
work for MAAS and other curtin users; nothing in the installer
depends on them. This issue stays open for that upstream review and
for the reinstall data-erasure decision (now tracked in
20261004-installer.md), not for any installer implementation work.

## 2026-12-09: superseded for the installer by the minimal flasher

The flasher (20261209-minimal-installer-flasher.md) implements the bmap
writer natively in Go; the patched curtin/subiquity path in this issue
was the prototype. The installer no longer ships a subiquity snap, so
the patch layer and the dd-zst whitelist patch are not part of the new
build. The upstream curtin PRs canonical/curtin#72 and #73 remain
useful for MAAS and other curtin users but no longer block the
installer. The reinstall-hygiene and seed-floor notes above remain as
recorded.
