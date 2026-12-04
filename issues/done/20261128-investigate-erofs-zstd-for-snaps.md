# Investigate EROFS+zstd as a squashfs replacement for snaps

## Impact / Priority

Priority when opened: Medium, potentially High if the hypothesis had
survived measurement. What a user sees today: the first launch of a
large snap (Firefox, Chromium, an Electron app) is slower than a warm
launch, because the snap is a compressed read-only image and the kernel
must read and decompress far more bytes than the application asks for.
On Ubuntu Core Desktop the effect is broader than app launch, because
everything is a snap including the root filesystem: the base is mounted
from a squashfs image, and the kernel modules, gadget, snapd, GNOME
session, runtime and services all come from further snaps. Boot, login,
session start and every app launch therefore sit on the snap read path.

Nobody had measured whether EROFS would improve any of this for snaps;
the circulating numbers came from Android/embedded microbenchmarks. The
migration is expensive (snapd, snapcraft, store, kernel/initramfs,
delta format), so the evidence bar was set high and the user-visible
impact was explicitly left unquantified until the measurement existed.
This item records the impact as it was when open; the outcome is in the
resolution note at the bottom.

## Summary and recommendation

**Desktop: rebuild the xz/lzo snaps as squashfs zstd (128 KiB blocks).
EROFS is not justified.** A later boot reaches the desktop session
26-29% sooner than the shipped-compression baseline, but essentially
all of that comes from leaving xz/lzo: squashfs zstd alone lands within
0.3 s of every EROFS arm, at 90.6% of the baseline seed size and with
mkfs as fast as today. System boot (`graphical.target`) is flat; the
gain is session startup after it. EROFS's only clear advantage is a
4-6x faster cold read of the mounted snap set than the
shipped-compression baseline (1.2-1.6x versus squashfs zstd), which
converts into about 0.3 s of boot time and costs a patched snapd plus
a kernel with EROFS in the initramfs.

**Headless IoT: squashfs zstd shows no boot or memory regression at
1 vCPU / 512 MB.** On the official Ubuntu Core 26 seed it seeds about
5 s (18%) sooner on first boot, reaches SSH ~7% sooner, and leaves
settled memory essentially unchanged, for about 2.3% more seed size
(1.05% against the official blob sum).

**The pc-kernel snap must stay xz in every case.** Signed grub
loop-mounts it in install mode with its own squashfs driver, which
cannot read zstd.

## Background

Snaps are squashfs images. The UC Desktop seed is mostly xz with some
lzo blobs; the image build itself repacks the gadget and the base with
squashfs zstd. EROFS uses fixed-size compressed output clusters
(pclusters) instead of fixed-size uncompressed input blocks, so a 4 KiB
page fault reads about 4 KiB rather than a whole 128 KiB block, at the
cost of somewhat larger images.

Home Assistant OS moved its rootfs to EROFS zstd-9 in
home-assistant/operating-system#5218 (merged 2026-11-27), with
multithreaded mkfs in #5219. Its findings shaped this work: with
`-Efragments` the packed inode ignores compress hints; lz4hc plus
fragments has a slow kernel path for small files; zstd with fragments
at 64K or 256K pclusters read faster than at 1 MiB; the PR settled on
level 9 at 256K, which built 8.5x faster than level 19 for a few
percent more size.

The question asked here was whether EROFS+zstd actually beats squashfs
for snaps, and how much of any win squashfs zstd would get on its own.

## Method

The image was built from this repo with `./go-build gnome` (UC Desktop
GNOME, tree a60b29374d). All seed snaps except pc-kernel were rebuilt
from the identical content trees; pc-kernel stayed squashfs in every
arm because of the grub constraint above. The arms were:

| arm | format and flags |
|---|---|
| V0 | shipped as built: xz/lzo/zstd squashfs, 128K (product reference) |
| V0L | each blob's shipped compression, squashfs 128K (baseline) |
| V1 | squashfs zstd, 128K |
| V2 | erofs lz4hc,12 `-C4096`, no fragments |
| V3 | erofs zstd,9 `-C65536 -Efragments,ztailpacking` |
| V4 | erofs zstd,9 `-C262144 -Efragments,ztailpacking` |
| V5 | erofs zstd,19 `-C262144 -Efragments` |

V0L is the decision baseline, not V0. Blobs that are byte-identical to
a store revision resolve as asserted: they get a snap-id, their
declaration-granted plugs and the gadget's snap-id connections, for 133
connections. Locally repacked blobs are unasserted and get 106. EROFS
blobs can never match the store, so comparing them against asserted V0
would mix format with connection policy. V0L therefore repacks V0's
blobs with their shipped compression, all local, and every compared arm
must produce the identical 106-connection set. V0 is reported as a
product reference only. The store-assertion behaviour behind the 133/106
split is the subject of
`20261201-store-assertions-deny-polkit-wedge-seeding.md`.

EROFS needs a snapd that understands the format and a kernel with the
erofs module available to the initramfs. That patched snapd and kernel
were used identically in every compared arm, so the filesystem format is
the only variable.

The harness ran one VM at a time (4 vCPU / 8 GiB), with a fresh qcow2
overlay in RAM per session (`cache=unsafe`, identical for every arm)
over a read-only image on NVMe; every boot wrote 0 B to the backing
image. Caches were dropped before each boot. Boots used UEFI without
Secure Boot and captured the serial console.

The run plan was committed before the first measured boot and not
changed afterwards: N=5 sessions per arm (one first boot plus two later
boots each), arm order randomised in blocks with a fixed seed, and a
strict co-tenant rule. A boot was invalid if any 1 Hz host sample in its
window saw another VM above 100% of one host CPU; invalid boots were
kept, replaced up to three times, then recorded MISSING and never
retried. Each boot also had to match the arm's smoke-boot connection
set, mount pattern and failed-unit count.

Metrics: seed partition bytes excluding pc-kernel; mkfs wall time for
the gnome-46-2404 payload at 4 and 16 workers; later-boot time to a
ready desktop session (primary); first-boot time to session and the
`snapd.seeded` marker (co-primary); `graphical.target`; a cold read of
every file in every mounted snap after `drop_caches`; and memory 150 s
after the session marker.

The decision rule, applied per arm against V0L: later-boot session
ready at least 5% faster **and** first-boot seeding at least 15%
faster, each with Welch p<0.001 after Holm correction across V1-V5,
|Cohen d|>=0.8 (negative is faster), seed size excluding pc-kernel
<=110% of V0L, and no correctness regression. Anything less is a
measured result, not a migration.

## Desktop results

Medians, seconds from qemu start; (n) is valid boots, shown for the
first-boot-session and later-boot columns (the seeded median uses the
same first boots). Size excludes pc-kernel. The cold read covers
11.87 GB of snap files.

| arm | size % V0L | mkfs 4w/16w | first boot to session | seeded | later boot to session | graphical.target | cold read |
|---|---|---|---|---|---|---|---|
| V0 (ref) | 103.2 | - | 100.6 (4) | 85.3 | 19.6 (9) | 17.1 | 40.7 s |
| V0L | 100.0 | 12.3/12.6 s | 94.1 (5) | 78.3 | 19.9 (7) | 17.0 | 40.8 s |
| V1 | 90.6 | 13.0/13.2 s | 87.5 (4) | 76.9 | 14.5 (10) | 16.9 | 11.1 s |
| V2 | 151.0 | 15.6/9.3 s | 84.6 (5) | 74.4 | 14.3 (10) | 17.3 | 6.9 s |
| V3 | 97.0 | 67.2/37.4 s | 84.6 (3) | 74.2 | 14.3 (7) | 17.2 | 8.9 s |
| V4 | 93.2 | 73.7/40.0 s | 84.1 (4) | 73.8 | 14.4 (8) | 17.3 | 8.2 s |
| V5 | 83.3 | 1169.4/863.8 s | 84.1 (4) | 73.7 | 14.7 (10) | 17.4 | 9.2 s |

Every arm fails the rule:

| arm | later boot vs V0L | boot Holm p | cluster Holm p (n) | d | seeded vs V0L | seeded p | outcome |
|---|---|---|---|---|---|---|---|
| V1 | -27.3% | 1.4e-13 | 3.2e-09 (5) | -23 | +0.4% | 0.91 | no: seeding not faster |
| V2 | -28.6% | 3.5e-15 | 3.6e-10 (5) | -20 | -5.8% | 0.02 | no: seeding, size 151% |
| V3 | -28.4% | 1.2e-13 | 2.3e-09 (4) | -23 | -6.6% | 0.02 | no: seeding; first n=3 |
| V4 | -28.0% | 3.0e-14 | 2.5e-08 (4) | -21 | -6.4% | 0.02 | no: seeding |
| V5 | -25.9% | 2.1e-14 | 1.8e-07 (5) | -14 | -7.0% | 0.02 | no: seeding |

The later-boot criterion passes everywhere, with boot-level p values of
1e-13 to 1e-15 and cluster-level p values still far below 0.001. The
first-boot seeding criterion fails everywhere: 15% is needed, the best
observation is 7.0%, so the shortfall is 2.2x, not a matter of a few
more boots. V2 additionally exceeds the size budget at 151%.

Reading the numbers:

- **System boot did not get faster.** `graphical.target` is flat at
  16.9-17.4 s across all formats. On every V1-V5 later boot the user
  session starts 2.4-3.0 s before `graphical.target`; on V0/V0L it
  starts about 2.8 s after. The roughly 5.5 s difference is entirely
  gnome-shell/user-session startup.
- **The gain is xz/lzo to zstd, not EROFS.** V1 (squashfs zstd) is
  within 0.3 s of all EROFS arms; EROFS's incremental later-boot benefit
  over squashfs zstd is about zero.
- **Cold read is where EROFS separates.** V0L 40.8 s at 253 MB/s, V1
  11.1 s at 931 MB/s, EROFS 6.9-9.2 s at 1292-1714 MB/s. Smaller
  pclusters are fastest; level 19 buys size, not speed. This is the
  mechanism EROFS exists for, but it converts into only about 0.3 s of
  boot time.
- **Build cost.** mkfs at zstd level 9 is about 3x the baseline
  (40.0 s vs 12.6 s at 16 workers for the GNOME payload); level 19 at
  C256K costs 21.6x level 9 at 16 workers (863.8 s vs 40.0 s), or 15.9x
  at 4 workers, for about 10 points of size.
- **Size.** V5 is smallest at 83.3%; V1, V3 and V4 fit the 110% budget;
  V2's lz4hc/4 KiB image is 151% and cannot qualify.

## Headless IoT results

A separate pre-registered sanity check used the official Ubuntu Core 26
image (all five seed blobs xz/128K), repacked into two arms at
1 vCPU / 512 MB, headless, N=5 sessions each (one first boot plus two
later boots). IoT-zstd used zstd/128K for console-conf, core26, pc and
snapd; pc-kernel stayed the same xz/128K repack in both arms.

| metric | IoT-xz | IoT-zstd | change | Welch p |
|---|---|---|---|---|
| first boot to ssh-ready | 19.672 s | 18.254 s | -7.2% | 0.017 |
| first boot to seeded | 29.344 s | 24.037 s | -18.1% | 0.0016 |
| later boot to ssh-ready | 18.667 s | 18.311 s | -1.9% | 4.0e-06 |
| MemAvailable | 325,520 kB | 325,668 kB | +0.0% | 0.90 |
| SUnreclaim | 37,128 kB | 36,464 kB | -1.8% | 0.32 |
| Cached | 293,648 kB | 294,280 kB | +0.2% | 0.63 |
| seed used | 522,997,760 B | 535,166,976 B | +2.3% | - |

There were no OOM kills and no meaningful PSI memory pressure in any
valid boot. The later-boot difference is at the 1 s poll resolution;
its direction is robust (per-session means, p=2.6e-04). The later-boot
SUnreclaim difference is real but only about 0.5 MB. This was a cheap
single-configuration check, not a decision rule.

## Other findings

- **Signed grub cannot read a zstd squashfs pc-kernel.** Repacking the
  kernel snap to zstd makes the image unbootable in install mode
  (`error: unknown filesystem`). GRUB's squashfs driver handles
  zlib/lzo/xz only, so pc-kernel is squashfs/xz in every arm of both
  experiments.
- **An erofs-utils corruption bug was found, root-caused and fixed on a
  branch.** `mkfs.erofs` with `-Efragments` plus `-Eztailpacking` writes
  an interlaced plain inline tail that its own userspace readers decode
  with the interlaced path; `fsck.erofs --extract` and `dump.erofs
  --cat` return wrong bytes while `fsck` still exits 0. It is not
  level-19-specific: the flag pair is the trigger. The image is valid
  for a kernel with the August 2026 interlaced/ztailpacking fix, but
  pre-fix kernels out-of-bounds read it. A two-part fix (mkfs stops
  taking the raw-inline branch for interlaced inodes; readers mirror the
  kernel condition) was pushed to a branch and reported as
  erofs/erofs-utils#64. V3/V4 were content-verified blob by blob (23/23)
  and rebuild byte-identically with the fix; the amended V5 drops
  ztailpacking. Until a fixed `mkfs.erofs` ships, such images must be
  content-checked with `fsck --extract` plus sha256.
- **lz4hc at 4 KiB pclusters is the size-worst option** (151% of V0L),
  confirming the prior-art warning that lz4hc makes large images.
- **Memory is mostly unchanged.** `SUnreclaim` and `MemAvailable` are
  essentially flat in both experiments (the IoT later-boot `SUnreclaim`
  gap is about 0.5 MB). The exception is page cache after a cold
  read: the large-pcluster EROFS arms keep about 1.72 GiB versus about
  1.2 GiB for V0L/V1, while 4 KiB pclusters keep the least. The earlier
  "memory: no difference" shorthand was wrong for `Cached`.

## Limitations

- **Partial N.** The registered N was 5 first boots and 10 later boots
  per arm; only V2 met it. V1, V4 and V5 have 4 first boots and V3 has
  3, because contention-missing sessions could not be retried under the
  plan. The decision is robust to this: even the best-case bound on the
  seeding effect (about -10%) is still below 15%.
- **Boot-level p overstates precision.** The two later boots of a
  session share one overlay, so they are not independent. The
  registered boot-level test is reported, but the honest precision is
  the cluster-level test on per-session means: Holm p 1.8e-07 to
  3.6e-10 on the desktop arms, and p=2.6e-04 for the IoT later-boot
  comparison. The conclusion survives that correction; the quoted
  1e-15 values do not describe it.
- **A VM, not real hardware.** Timings come from QEMU with
  virtio-backed storage over an NVMe host image. Absolute numbers will
  differ on a physical device; the relative ordering is what was
  measured. The IoT arm was a single 1 vCPU / 512 MB configuration.
- **Single host, contention-shaped sample.** All runs came from one
  host while other VMs were active. All 72 invalid desktop boots were
  co-tenant invalidations, and the 9 missing sessions all came from the
  contended day; the quiet resumed run was 60/60 valid. The co-tenant
  rule protects the medians but reduced N.
- **Measurement resolution.** The IoT later-boot SSH difference is
  about 0.35 s, at or below the 1 s poll plus SSH-handshake resolution.
  The first-boot IoT results rest on n=5.

## Reproducing

The harness, build recipes, patch series for snapd and erofs-utils
(plus a small ubuntu-image error-reporting fix), pre-registered plans,
per-boot CSVs, analysis scripts and independent verification notes are
published at:

https://github.com/chris-bainbridge/erofs-snaps

Its RETEST.md describes how to rebuild the variants and rerun the boot
sweeps. ubuntu-image needed no source edits for EROFS; its EROFS
support comes through the snapd go module, and the kernel changes are
confined to the kernel-snap rebuild script. The plans state the
exact arm flags, sample sizes and validity rules, so the sweep can be
repeated on other hardware.

## Resolution (2026-12-04)

Closed with no migration. EROFS is not justified for Ubuntu Core
Desktop on these numbers: the boot-to-session win is delivered by
switching the seed snaps from xz/lzo to squashfs zstd, which needs no
snapd or kernel change, and EROFS's remaining advantage is a faster
bulk cold read that barely affects boot. For headless IoT, squashfs
zstd shows no regression and is slightly faster to seed at 1 vCPU /
512 MB; pc-kernel stays xz everywhere because signed grub cannot read
it otherwise.

No code change was made in this repo. The recommendation is a separate
packaging/build decision: if session speed matters, rebuild the xz/lzo
snaps as squashfs zstd. The erofs-utils fix is upstream work
(erofs/erofs-utils#64); no arm or image from this investigation is
shipped.
