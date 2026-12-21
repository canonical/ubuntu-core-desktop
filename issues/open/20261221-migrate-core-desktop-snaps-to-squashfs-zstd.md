# Migrate Ubuntu Core Desktop snaps to SquashFS zstd

## Impact / Priority

Priority: Medium, potentially High for desktop startup. The earlier
controlled boot study measured a later boot reaching the desktop session
27.3% sooner with SquashFS zstd (128 KiB blocks) than with the shipped
xz/lzo blobs, about 5.4 s, and a 9.4% smaller seed excluding pc-kernel.
No user sees that gain today because the Store, review tools, snapd and
snapcraft do not yet support zstd snaps end to end, and the local image
build still relies on unasserted local repacks.

## Summary and recommendation

Migrate only the snaps that have no Linux 4.4 / Ubuntu Core 16 exposure
to SquashFS zstd (128 KiB blocks), and keep `pc-kernel`, `snapd` and the
shared `core*` bases on xz. The migration needs single-artifact Store
support, `review-tools` validation, a snapd `assumes` capability with a
kernel probe, and snapcraft schema support. It does not need EROFS or
multi-format Store artifacts.

The audit below changes several assumptions in the original proposal:

- The current image build **already repacks the gadget and the
  `core26-desktop` base to SquashFS zstd**, but at level 1 with fragments
  and compression options, not the V1 settings (zstd level 15, no
  fragments). Both are local unasserted `x1` snaps. This conflicts with
  a blanket "no zstd on any `core*`" rule and needs an explicit policy
  decision.
- `build/seed.manifest` is stale: it predates the 2026-12-18 model
  change that added `gnome-core26` and `mesa-2604`, and it predates the
  local `colord` snap. The current source model plus build defaults
  seeds 31 snaps, not 28.
- The seed does **not** contain `firefox`, `chromium`, `thunderbird` or
  `libreoffice`. The only seeded desktop app in that list is
  `snap-store`; `distrobox` is also shared. The large lzo payload is the
  GNOME and Mesa content snaps (`gnome-46-2404`, `gnome-core26`,
  `mesa-2404`, `mesa-2604`, `gtk-common-themes`).
- `snapd`'s delta code already knows SquashFS compression id 6 (zstd),
  but rejects targets carrying a compression-options section. A zstd
  level other than the default writes that section; the current local
  level-1 repack would not be compatible with `snap-delta-format`.
- `snapd` `assumes` features are a static allowlist today. There is no
  `squashfs-zstd` feature and no runtime kernel probe; adding a static
  entry would wrongly accept a zstd snap on a 4.4 kernel.
- No `review-tools` checkout exists in this repo, so Store validation
  and ingestion behaviour still need an external audit.

## Background

`20261128-investigate-erofs-zstd-for-snaps.md` compared EROFS with
SquashFS for the seed. Its V1 arm rebuilt every seed snap except
`pc-kernel` as SquashFS zstd, 128 KiB blocks, no fragments, zstd level
15. It reached the desktop session in 14.5 s versus 19.9 s for the
shipped-compression baseline V0L, at 90.6% of the seed size, with mkfs
at 13.0/13.2 s at 4/16 workers. EROFS added only about 0.3 s beyond
SquashFS zstd. `pc-kernel` stayed xz because signed GRUB's SquashFS
driver cannot read zstd.

Ubuntu 16.04.0 and 16.04.1 desktops stayed on the Linux 4.4 GA kernel;
4.4 cannot mount SquashFS zstd (support arrived in 4.14). The affected
desktops can move to the 4.15 HWE kernel in place. Ubuntu Core 16
appliances cannot change their kernel snap, so shared snaps must not
force zstd on them. The current Core Desktop model already uses
`core26` and a 7.0 kernel, so Tier A snaps have no 16.04 exposure.

## Audit (2026-12-21)

### Seed inventory

The checked-in model `ubuntu-core-desktop-26-amd64-dangerous.json`
(2026-12-18) has 20 snaps. `build.sh` adds 11 local GNOME defaults
(`accountsservice`, `provd`, `fprintd`, `bolt`, `geoclue`, `colord`,
`ubuntu-desktop-a11y`, `gnome-desktop-runtime`, `pipewire`, `distrobox`,
`ubuntu-toolbox-seed`), for 31 seeded snaps. The checked-in
`build/seed.manifest` (2026-12-17) has only 28: it is missing
`gnome-core26`, `mesa-2604` and `colord`. The local `go-build` wrapper
can also add `gnome-console`, `terminator` and `ptyxis` from
`desktop-snaps/snaps` when built; they are xz and are not in the model
or the old seed manifest.

Sizes and compression are from the actual blobs in `snaps/` or, for
`gnome-core26` and `mesa-2604`, from current `latest/stable` downloads
(revisions 40 and 123). The "local" column says whether `build.sh`
repacks the blob at build time.

| snap | tier | source / seed | compression | bytes | local repack |
|---|---|---|---|---:|---|
| `pc-kernel` | 0 | store rev 4023 | xz | 387,784,704 | no |
| `snapd` | 0 | local `snaps/snapd.snap` | xz | 52,830,208 | no (local unasserted) |
| `core26` | 0 | store rev 848 | xz | 63,643,648 | no |
| `core24` | 0 | store rev 2322 | xz | 70,086,656 | no |
| `bare` | 0 | store rev 5 | xz | 4,096 | no |
| `pc-desktop` | A | model, seeded as local gadget | zstd level 1 | 2,146,304 | yes: `build/gadget.snap` |
| `core26-desktop` | A* | model, seeded as local base | zstd level 1 | 82,677,760 | yes: `build/custom-core.snap` |
| `ubuntu-desktop-session` | A | local `snaps/` | xz | 2,629,632 | no |
| `ubuntu-desktop-init` | A | local `snaps/` | xz | 29,442,048 | no |
| `gnome-desktop-runtime` | A | local `snaps/` | xz | 376,369,152 | no |
| `accountsservice` | A | local `snaps/` | xz | 2,072,576 | no |
| `provd` | A | local `snaps/` | xz | 20,664,320 | no |
| `fprintd` | A | local `snaps/` | xz | 905,216 | no |
| `bolt` | A | local `snaps/` | xz | 139,264 | no |
| `geoclue` | A | local, seed rev 1 | xz | 21,065,728 | no |
| `colord` | A | local `snaps/` | xz | 4,009,984 | no |
| `ubuntu-desktop-a11y` | A | local `snaps/` | xz | 79,933,440 | no |
| `pipewire` | A | local `snaps/` | xz | 14,458,880 | no |
| `ubuntu-toolbox-seed` | A | local `snaps/` | xz | 38,961,152 | no |
| `network-manager` | A | store rev 1074 | xz | 5,988,352 | no |
| `avahi` | A | store rev 918 | xz | 1,196,032 | no |
| `bluez` | A | store rev 444 | xz | 1,536,000 | no |
| `upower` | A | store rev 15 | xz | 462,848 | no |
| `udisks2` | A | store rev 126 | xz | 6,356,992 | no |
| `gnome-46-2404` | B | store rev 188 | lzo | 645,951,488 | no |
| `gnome-core26` | B | store rev 40 | lzo | 496,103,424 | no |
| `mesa-2404` | B | store rev 1839 | lzo | 421,507,072 | no |
| `mesa-2604` | B | store rev 123 | lzo | 215,195,648 | no |
| `gtk-common-themes` | B | store rev 1535 | lzo | 96,141,312 | no |
| `snap-store` | B | store rev 1522 | xz | 12,455,936 | no |
| `distrobox` | B | local `snaps/` | xz | 34,652,160 | no |

`A*`: `core26-desktop` is a Core Desktop-only base and is already
locally repacked to zstd, but the proposal's Tier 0 wording says no
zstd on `core*`. This needs an explicit decision: either exempt this
desktop-only base or revert its local repack to xz. The shared
`core26`/`core24` bases remain Tier 0.

Total: 3,187,372,032 bytes including pc-kernel; 2,799,587,328 bytes
excluding pc-kernel. By compression: lzo 1,874,898,944 bytes (58.8%),
xz 1,227,649,024 bytes (38.5%), zstd 84,824,064 bytes (2.7%). All five
large lzo snaps are Tier B content/theme snaps.

### Build and Store findings

- `build.sh` repacks the gadget and base with
  `mksquashfs ... -comp zstd -Xcompression-level 1` (default 128 KiB
  block size, fragments enabled). Both blobs have the SquashFS
  compressor-options flag set (`0x400`). V1 used zstd level 15, no
  fragments; that is also the mksquashfs default and sets no
  compressor-options section. Store artifacts should use level 15 (or
  the default) so `snap-delta-format` remains usable.
- `snapd` `snap pack` accepts only `xz`, `lzo` or empty compression
  (`snap/pack/pack.go`). `snap/squashfs` passes `-comp` to mksquashfs
  but the pack validation rejects `zstd` before it gets there.
- `snapd` delta support maps compression id 6 to `zstd`
  (`snap/squashfs/delta.go`), but `newDeltaHeaderFromSnap` and
  `superBlockFlagsToMksquashfsArgs` reject `flagCompressorOptions`.
  Explicit non-default zstd levels (1, 9, etc.) set that flag; level 15
  or the default does not. This was checked with a small mksquashfs
  test.
- `snapd` `assumes` checks a static `featureSet` in
  `overlord/snapstate/check_snap.go` (`common-data-dir`, `snap-env`,
  `command-chain`, `kernel-assets`, `app-refresh-mode`,
  `snap-uid-envvars`). There is no `squashfs-zstd` entry and no kernel
  capability probe. Older snapd versions reject unknown features with
  "unsupported features", which is the clean refusal the policy wants,
  but a new snapd on a 4.4 kernel must not claim support.
- `snapcraft`'s project and component schemas allow only `lzo` or `xz`
  (`snapcraft/models/project.py`). `snapcraft` packs through
  `snap pack`, so it inherits snapd's compression allowlist; it has no
  automatic `assumes: [squashfs-zstd]` injection.
- `snap/integrity` and dm-verity are format-agnostic; no zstd-specific
  code was found there, but the unit and spread tests still need to
  cover zstd snaps.
- No `review-tools` source is present in this repo. Store validation,
  upload acceptance and delta generation need to be audited in that
  repository and the Store service.

## Compatibility and fallback policy

The 16.04.0/16.04.1 Linux 4.4 case is real and applies to any snap
installable on classic 16.04 or Core 16. `pc-kernel`, `snapd` and the
shared `core*` bases stay xz unconditionally. Every zstd snap must
declare an `assumes` feature (for example `squashfs-zstd`) that a host
snapd only reports when its kernel actually supports zstd SquashFS;
snapd must also reject the feature on old versions and on 4.4 kernels
before mounting.

Tier A snaps are Core Desktop-only and have no 16.04 exposure, so they
can migrate first. Tier B content and app snaps are shared with classic
desktops; they need policy sign-off. If Store or snapd leadership
blocks Tier B, ship Tier A first and hold Tier B. If the big Tier B
content snaps (`gnome-46-2404`, `gnome-core26`, `mesa-2404`,
`mesa-2604`, `gtk-common-themes`) are blocked, the Phase 3
`V1_tier_a_only` vs `V1_tier_ab` run will quantify the exact loss; the
audit shows those five are the whole lzo payload, so the session win is
expected to be concentrated there.

## Plan

### Phase 1: Store, review tools and deltas

- [ ] Audit and update `review-tools`: accept SquashFS zstd (128 KiB,
  standard flags), require the `squashfs-zstd` assumes feature, reject
  zstd for `type: kernel`, `type: snapd` and shared base snaps, and
  check `unsquashfs` in Store scan workers.
- [ ] Enable single-artifact zstd upload and acceptance with the same
  1:1 revision-to-`snap-sha3-384` mapping as lzo; no format negotiation
  or multi-artifact revisions.
- [ ] Audit Store delta generation against zstd compression id 6 and
  the compressor-options restriction. Pin mksquashfs zstd level 15
  (or default), 128 KiB, no fragments, and verify consecutive zstd
  revisions still produce `snap-delta-format` deltas.

### Phase 2: snapd and snapcraft

- [ ] Add the `squashfs-zstd` `assumes` feature with a kernel probe
  (not a static map entry). Old snapd and 4.4 hosts must refuse
  installation cleanly; 4.15 HWE hosts must accept.
- [ ] Add zstd to `snap pack` and `snap/squashfs` with deterministic
  options (128 KiB, zstd level 15/default, no fragments). Keep the
  compressor-options flag clear so deltas work.
- [ ] Add zstd to `snapcraft` snap and component compression schema,
  inject the assumes feature and minimum snapd version, and reject
  zstd on kernel, snapd and shared base snaps.
- [ ] Test zstd with `snap/squashfs` extraction, `ApplyDelta`/
  `GenerateDelta`, `snap-integrity`/dm-verity and spread installs.

### Phase 3: Local validation

- [ ] Run the split-tier boot comparison using the existing
  `erofs-snaps` VM harness and V0L baseline: `V1_tier_a_only` (Tier A
  only) and `V1_tier_ab` (Tier A + Tier B), with Tier 0 strictly xz.
  Confirm the later-boot session win and seed-size reduction; report
  the Tier A-only loss.
- [ ] Measure cold first launch of a real app for Tier B. The current
  seed has no Firefox or Chromium; install a store app (for example
  Firefox or an Electron app) for this check rather than assuming it is
  seeded. Also measure `snap-store` and one optional terminal snap.
- [ ] Remove the build-time local repack of `pc-desktop` and
  `core26-desktop` once asserted Store blobs exist. This audit shows
  the local/unasserted set is larger than those two snaps: 15 of the 31
  seeded snaps are local or unasserted (including the provider snaps
  and `ubuntu-desktop-session`). Restoring the full asserted connection
  set requires Store releases for those snaps too, not only the
  gadget/base repack.

### Phase 4: Staged migration

- [ ] Stage 1: Tier A on `edge` (`ubuntu-desktop-session`,
  `ubuntu-desktop-init`, provider snaps and Core Desktop-only bases).
  Verify Store ingestion, `review-tools`, delta generation and clean
  refusal on a simulated 4.4/old-snapd host.
- [ ] Stage 2: Tier B content snaps (`gnome-46-2404`, `gnome-core26`,
  `mesa-2404`, `mesa-2604`, `gtk-common-themes`) on `edge`, subject to
  the 16.04 policy decision. Verify 4.4 refusal and 4.15 HWE install.
- [ ] Stage 3: Tier B apps (`snap-store`, `distrobox`, publisher apps)
  on `edge`; rebuild the image from fully asserted Store revisions with
  no local repacking.
- [ ] Stage 4: UEFI Secure Boot install-mode boot with `pc-kernel` still
  xz; check connections, zero failed units, dm-verity, seed size, and
  rerun the later-boot session sweep before promoting.

## Open questions

- Is `core26-desktop` exempt from the "no zstd on `core*`" rule? It is
  Core Desktop-only and the local build already produces it as zstd.
- Should the 26/stable service snaps (`network-manager`, `avahi`,
  `bluez`, `upower`, `udisks2`) be Tier A (modern-only) or Tier B
  (shared system snaps)? This audit tags them Tier A but they are not
  Core Desktop-exclusive.
- Does the Store accept zstd level 15 with no compressor options, and
  does its delta generator choose `snap-delta-format` for it? That
  needs the external Store/review-tools audit.

## References

- `20261128-investigate-erofs-zstd-for-snaps.md`
- `20261201-store-assertions-deny-polkit-wedge-seeding.md`
- `20261220-benchmark-erofs-squashfs-for-ai-model-snaps.md`
