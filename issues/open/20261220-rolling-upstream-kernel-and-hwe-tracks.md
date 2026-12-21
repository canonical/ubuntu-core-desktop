# Add rolling upstream pc-kernel track and day-one 26.04-hwe publishing

## Impact / Priority

Priority: Medium for future hardware support; not blocking current 26.04
images.

A real user on the LTS Core Desktop model gets the 7.0 GA kernel and has
no supported way to follow newer kernels without manually switching
tracks. Pointing the model at `26.04-hwe/stable` today fails because the
track has no published revision, so a fresh install cannot start on the
HWE track the way classic Ubuntu Desktop does. The rolling
`upstream/stable` ask is an upstream feature request: no current image or
workflow depends on it, and the main user gain would be newer laptop,
GPU, Wi-Fi and camera support between LTS kernel updates. The day-one
HWE ask affects future installs only; existing users can still switch
channels manually.

## Problem and Background

`pc-kernel` store state as of 2026-12-20 (amd64 revisions):

- `latest/stable` is pinned to the legacy Ubuntu Core 16 series:
  `4.4.0-295.329` (rev `4001`).
- `26/stable` and `26.04/stable` carry `7.0.0-48.48` (rev `4023`;
  arm64 rev `4037`).
- `26-rt/stable` carries `7.0.0-44.44.1` (rev `3972`; arm64 rev `3973`).
- `26.10/stable` carries `7.3.0-11.12` (rev `3931`; arm64 rev `3932`).
- `26.10-rt/beta` carries `7.3.0-11.12.1` (rev `3974`; arm64 rev `3975`).

`pc-kernel` snaps are built downstream from Ubuntu `.deb` kernel builds,
combined with `ubuntu-core-initramfs`, packaged into signed Unified
Kernel Images (`kernel.efi`) for Secure Boot and TPM-backed FDE, and
gated on Canonical certification testing.

Ubuntu Core's release notes state: "kernel snaps based on interim
(non-LTS) releases are not supported in Ubuntu Core images."

Ubuntu Core Desktop is a good place to relax this policy. Core provides
atomic refreshes, automatic boot verification, fallback recovery systems,
and retained previous snap revisions (`refresh.retain` defaults to `3` on
Core, configurable from `2` to `20`). A kernel refresh that fails to boot
can roll back automatically. That reduces the boot risk of an opt-in
rolling kernel, though it does not cover runtime regressions or the loss
of Ubuntu kernel security maintenance. Desktop users also buy new
laptops, GPUs, Wi-Fi chipsets and cameras that need kernels newer than an
LTS GA branch provides.

## Ask 1: populate 26.04-hwe/stable from day one

Classic Ubuntu Desktop installs `linux-generic-hwe-26.04` from day one.
Before 26.04.2 it resolves to the same 7.0 GA kernel as `linux-generic`,
so machines roll onto HWE kernels when 26.04.2 lands (scheduled
2027-02-18).

On `pc-kernel`, Canonical created the `26.04-hwe`, `26.04-hwe-next`,
`26-lts` and `26.04-lts` tracks in March 2026 (track request and creation
in the snapcraft forum thread below). The tracks exist but `26.04-hwe`
has no published revision. A Core Desktop model assertion therefore
cannot set `default-channel: 26.04-hwe/stable` today, because image
builds fail when the channel has no revision.

Ask Canonical to mirror the 7.0 GA build into `26.04-hwe/stable` from
day one. The track already exists; the missing piece is a Launchpad
recipe whose `store_channels` includes `26.04-hwe/*` and a promotion to
stable. This lets the LTS Core Desktop model default to HWE immediately
and pick up the 26.04.2+ HWE kernel with no model change.

## Ask 2: lift the LTS-only kernel restriction and add an upstream/stable track

Ask Canonical to officially support non-LTS kernel tracks on Ubuntu Core
Desktop. Separate two pieces:

1. Policy: allow Ubuntu interim-release kernels (for example the 26.10
   kernel) in Core Desktop images.
2. Engineering: add an opt-in `pc-kernel` track that follows kernel.org
   stable directly. The current upstream stable release is `7.3.10`,
   released 2026-12-19.

We propose the channel name `upstream/stable`, with the standard
`candidate`, `beta` and `edge` risk channels. `rolling/stable` reads as
redundant, and `upstream/stable` names the source of the kernel. This is
a new proposed track, not an existing store track. Track creation is a
Snap Store admin request (snapcraft forum store-requests/tracks), and the
builds need kernel-team Launchpad recipes; no pull request can add
either.

As a near-term fallback, ask whether Canonical would first lift the
interim-kernel restriction and publish a floating track that rolls
across Ubuntu interim release kernels (`26.10` -> `27.04` -> `27.10`).
That is much closer to the existing Ubuntu kernel build and signing
pipeline than a kernel.org stable build.

## Ask 3: clearer upstream-aligned kernel versioning

Ubuntu kernel versions freeze the upstream patch digit at `.0` and append
`-<ABI>.<upload>` (plus trailing respin segments such as `.1`). For
example, `7.3.0-11.12.1` has ABI `11`, upload `12` and respin `.1`; the
numbers after the dash are not the upstream stable patch level. The real
upstream patch level is only visible in the kernel source `Makefile` or
the Ubuntu packaging. For users checking whether a hardware fix landed,
`snap info pc-kernel` is opaque.

Ask for the `upstream/stable` track to show the real upstream version
number, for example `7.3.10`.

Out-of-tree DKMS-style kernel modules are not a practical target on
Ubuntu Core Desktop and can reasonably stay unsupported. The main
real-world exception is NVIDIA, which Core 24+ handles with prebuilt snap
components tied to exact `pc-kernel` revisions (`pc-kernel+nvidia-*-ko`
and `pc-kernel+nvidia-*-user`). If an internal packaging or ABI suffix is
still needed for component matching or Snap Store ordering, ask how to
keep the upstream version unambiguous, for example `7.3.10` in the snap
`version` or a `7.3.10-<rev>` form.

## Track switching, editions and the recovery-system caveat

Core 20+ / Core 26 models declare `pc-kernel` under `snaps:` with
`default-channel` as the initial tracking channel only. Switching tracks
does not need `snap remodel`. Verified on stock
`canonical/ubuntu-core-26-amd64` (rev 2, `grade: signed`):
`snap refresh pc-kernel --channel=26-rt/stable` succeeds, reboots
automatically into the new kernel, and needs no remodel.

Store-asserted `type: app` desktop snaps (`gnome-core26`, `upower`,
`udisks2`, etc.) can also switch tracks with
`snap refresh --channel=...`, unless an enforced validation set
constrains them. Local unasserted snaps on dangerous images cannot
refresh from the store at all.

Proposed editions:

| Aspect | LTS / Binary-Stable | Upstream Rolling |
| --- | --- | --- |
| Kernel track | `pc-kernel` on `26.04-hwe/stable` | `pc-kernel` on `upstream/stable` |
| Desktop stack | Ubuntu 26.04 LTS binaries (`core26-desktop`, LTS desktop snaps) | Source-built upstream stable GNOME (`desktop/upstream-stable` branches) and latest upstream stable system/desktop snaps |
| Target user | Users wanting LTS support and predictable updates | Developers and users wanting newer hardware support; `grade: dangerous` models for local sideloading |
| Recovery / switching | Track switch via `snap refresh --channel`; recovery system stays on original seed | Same, plus separate model/remodel needed for recovery-system alignment |

Current repo state differs from the proposed editions: both existing
model JSONs are `grade: dangerous`, the base is `core26-desktop`, the
release model still points at `26/stable`, and the existing
`--upstream stable` GNOME variant uses the existing model with local snap
paths (see `20261220-upstream-stable-gnome-source-variant.md`).

Recovery-system caveat: a track switch with
`snap refresh --channel=...` updates the running system, but leaves the
recovery system on `ubuntu-seed` on the original model's channels. A
later factory reset reverts to the original edition. Reinstalling from an
installer ISO is a separate path and uses the installer's model. The
snapd fork has an experimental `seed-refresh` feature (enabled with
`snap set core experimental.seed-refresh=true`) that creates a new
recovery system during model snap refresh; `snap recovery --create` also
exists, but it may use the model's default channels. Clarify the supported
way to align the recovery system with a switched track.

Two separate release images or `snap remodel` still matter when:

- keeping `ubuntu-seed` recovery systems aligned with the chosen edition;
- shipping the rolling kernel under a separate snap name/ID instead of a
  track on `pc-kernel`;
- changing `base`, `gadget` or enforced validation sets.

## Open questions for maintainers

- Day-one HWE timeline: can Canonical mirror the 7.0 GA build into
  `26.04-hwe/stable` now instead of leaving the track empty until
  26.04.2?
- Signing and UKI pipeline: what is required to run upstream stable
  kernel builds through Canonical's Secure Boot and TPM-backed UKI
  signing pipeline?
- Support model: would an `upstream/stable` track be supported and
  certified, or developer-only? What security maintenance would it get?
- NVIDIA components and firmware: how should prebuilt NVIDIA snap
  components and `linux-firmware` stay synchronized with a fast-moving
  `upstream/stable` kernel track?
- Recovery-system UX: for users who switch tracks with
  `snap refresh --channel=...` (to `26.04-hwe`, `26-rt` or
  `upstream/stable`), what is the recommended way to refresh or add a
  matching recovery system on `ubuntu-seed` without a full model
  remodel?
- Track ownership: if Canonical accepts `upstream/stable`, who creates
  the store track and owns the Launchpad recipes and builds?

## References

- `20261220-upstream-stable-gnome-source-variant.md`
- `20261103-publish-core-desktop-snaps-to-the-store.md` (store request
  process and forum categories)
- Ubuntu Core release notes:
https://documentation.ubuntu.com/core/reference/release-notes/
- Track request:
https://forum.snapcraft.io/t/request-tracks-for-26-04-kernel-snaps/50820
- `pc-kernel` source recipes:
https://git.launchpad.net/~canonical-kernel-snaps/canonical-kernel-snaps/+git/kernel-snaps-u26.04
- Launchpad snap recipes:
https://launchpad.net/~canonical-kernel-snaps/+snaps
