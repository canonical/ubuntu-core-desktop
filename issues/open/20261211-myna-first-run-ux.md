# Myna first-run UX: no terminal, no manual setup

## Impact / Priority

High. Myna dictation works only after a chain of terminal steps
(install two snaps, connect interfaces, set an experimental flag,
select an engine and model, create a desktop entry, fix a broken
shortcut). A user who installs or launches Myna from the GUI must
not need any of that.

## Decisions (2026-12-11)

- Preinstall `myna` and `myna-parakeet` in the image, on `edge`.
  Do **not** seed the 696 MB `model-parakeet-int8` component (nor
  the 1.5 GB CUDA component). The model is a first-run download;
  image growth is ~30 MB.
- The HUD is the preferred app-grid entry. Make it work rather
  than falling back to the toggle.
- Everything must be upstreamable: a temporary local Myna branch
  is acceptable for testing, but the changes go to
  `canonical/myna` as PRs; no permanent Myna fork. Session,
  snapd and image changes go to their respective repos.
- snapd `userDaemonsOverrides` now contains the Myna snap-id
  `4AW3BXBJoMUBcVNAD8IDv1GqY0dfkGsr` (`85e0558`), so installing
  Myna no longer needs `snap set system
  experimental.user-daemons=true`.

## Current state

- `snaps/snapd.snap` is `2.76.3+gdev.40` (includes the Myna
  override and the `desktop-launch` libseccomp fix).
- Session snap cache is `20261211+gitc417f43`.
- Myna 0.3.3 rev 45 and myna-parakeet 30 + int8 model are
  installed manually in the test VM (10.77.0.88).
- `myna:wayland` and `myna:x11` are unconnected, so the HUD
  cannot get a display; the session snap has no `wayland`/`x11`
  slots for its private compositor socket.
- `myna.install-shortcut` writes `/snap/bin/myna.toggle` as the
  shortcut command, which fails from the confined session with
  `cannot join mount namespace of pid 1` (inherited seccomp
  filter). It also reads the real home's dconf while the session
  dconf-service writes the session snap's private database.
- Myna notifications are AppArmor-denied; portal
  Realtime/Properties and `snap.myna.status` are denied.
- The `desktop-launch` profile fix lets `snap run` compute the
  system key, but `snap run` from a confined terminal still hits
  the `setns` seccomp denial. The GUI path must use the
  privileged desktop launcher.

## Tasks

1. **Session snap: wayland/x11 slots.** Add `wayland` and `x11`
   slots so `myna:wayland`/`myna:x11` can connect and the HUD
   gets the session's compositor socket. PR to
   `canonical/ubuntu-desktop-session-snap`.
2. **Myna snap: HUD desktop entry + model auto-select +
   status bus.** Add `snap/gui/myna.desktop` and an icon for the
   HUD; select the installed model automatically in the parakeet
   install hook; give `myna.status` the user bus (`desktop-legacy`
   or the control socket). PR to `canonical/myna`.
3. **Image: model + gadget connections.** Add `myna` and
   `myna-parakeet` to the model; add the gadget connections
   (`backend`, `pipewire`, `desktop`, `wayland`, `x11`, parakeet
   observe); no model component. PR to
   `canonical/ubuntu-core-desktop`.
4. **Shortcut: GlobalShortcuts portal.** Replace the dconf
   installer with `org.freedesktop.portal.GlobalShortcuts` so the
   daemon handles the shortcut itself. PR to `canonical/myna`.
5. **First-run model download.** Decide App Center component
   install vs. a small unconfined helper; implement the
   GUI-triggered 700 MB download and auto-select.
6. **Verification.** Fresh image, no terminal: Myna + parakeet
   present, HUD in the app grid, model download, dictation,
   shortcut, notifications, reboot; amd64 and arm64.

## Acceptance

- Fresh image, no terminal commands: the HUD is in the app grid,
  opens, downloads the model with progress, and dictates into a
  focused field.
- The dictation shortcut is registered by Myna and works.
- Notifications show the dictation state.
- No `snap set`, `snap connect`, `snap run`, `use-engine`,
  `use-model` or manual desktop-file steps.
- Reboot and repeat; amd64 and arm64.

## References

- `20261211-myna-session-integration-anomalies.md`
- `20261211-snap-run-confined-session-seccomp.md`
- `20261211-verify-myna-dictation-in-vm.md`
- `20261211-xdg-dirs-leak-to-external-snaps.md`
- Myna source: `canonical/myna` at `53809a1`

## Progress (2026-12-11)

- **Image PR #105** (`80da948`): adds `myna`
  (`4AW3BXBJoMUBcVNAD8IDv1GqY0dfkGsr`) and `myna-parakeet`
  (`KAhS3MFXHSvvp5xo7jeU6ctvweA0Xq79`) to both GNOME dangerous
  models on `latest/edge`, with gadget connections for backend,
  pipewire, desktop, wayland and parakeet observe. No model
  component. The `myna:wayland` edge is inert until the session
  snap ships the slot; `myna:x11` is deferred until then. The
  committed CI models were re-signed with the test key, which also
  refreshed the stale `upower` channel from 24/stable to 26/stable
  to match the JSON source. Checks pending.
- **snapd**: `snaps/snapd.snap` is `2.76.3+gdev.40`, including
  the Myna user-daemons override and the desktop-launch libseccomp
  fix.
- The test VM `10.77.0.88` is no longer reachable; the fresh-image
  verification will build and boot a new VM.

### Session slots (PR #45)

`be02f86` declares the session snap's `wayland` and `x11` slots
explicitly and adds a host test; CI pending. Key finding: the
session snap already had **implicit** slots from the app-level
`slots:` lists, so `myna:wayland - -` meant unconnected, not
missing. The gadget connection is the actual fix for the HUD.
The x11 slot stays for X11 clients (Firefox); Myna is
Wayland-only and does not connect it.

### Image PR #105

Squashed to one commit `f4172e0` (tree identical to the reviewed
`cb2dfd0`): six Myna connections (backend, pipewire, desktop,
wayland, parakeet observe), no model component, no `myna:x11`.
Checks pending.

### Model download study

App Center/snapd.dart has no component support, so the model
cannot be installed from App Center today. The parakeet server is
the right installer: it is a root system daemon and can run
`snapctl install +model-parakeet-int8`, writing a model-status
file for the HUD. The install hook must **not** call
`use-engine --auto`/`use-model` in a way that queues component
installs into the seed change (GPU machines would pull the fp32 +
CUDA components). The hook agent is fixing that; a separate agent
is implementing the server install/status and the modelctl
`--no-install-components` flag. snapd 2.76.3 exposes no
percentage/change polling from `snapctl`, so the HUD shows an
indeterminate "downloading ~700 MB" state. The int8 model only;
the GPU stack is a later opt-in.

### Merged

- Session PR #45 merged as `42c898f` (rebase; author Chris). The
  local source `local-sources/ubuntu-desktop-session-snap` is
  fast-forwarded to `desktop/26` at `42c898f`. The cache
  `snaps/ubuntu-desktop-session.snap` is still `c417f43`; the next
  `build-snaps.sh sync --desktop gnome` rebuilds it with the
  explicit slots.
- Image PR #105 squashed to `f4172e0`; checks pending.

### Myna PR #122

Rebased onto current `canonical/myna` main (`70ace78`), head
`0d68bad`, mergeable; CI pending. Three commits: HUD
`snap/gui/myna.desktop` + icon, `myna.status` session bus
(`desktop-legacy`), and the parakeet hook fix. The packed snap
(9.9 MB) contains `meta/gui/myna.desktop` and `myna.svg`; the
desktop file has `Exec=myna.hud` and a `Toggle` action. The hook
fix writes `snapctl set cache.active-engine=cpu` (the exact key
modelctl reads) instead of `use-engine`, and the
hardware-observe connect hook is a no-op; no parakeet hook runs
`use-engine`/`use-model`. 278 packaging tests pass; shellcheck
and expand-extensions pass.

**Seed blocker:** the image model currently seeds the edge
`myna-parakeet` revision with the old hook, which would install
the 812 MB int8 model during seeding. The image PR must not merge
until the parakeet snap with the hook fix is released to edge (or
the model pins the fixed revision). The image CI is in its boot
gate; the image build step is pending.

### GlobalShortcuts portal (PR #123)

`62f5320`, rebased onto `70ace78`, mergeable; CI pending. The
portal interface is available in the session; `myna:desktop` must
be connected (image PR #105 does). The daemon creates a portal
session at login, binds `dictate` (preferred `<Super>t`), and
pokes the existing ControlTrigger on `Activated`; retries with
backoff and leaves the control socket as fallback. A fake-portal
test covers CreateSession/BindShortcuts/Activated/Deactivated and
repeat suppression; cargo tests/clippy/fmt pass. First bind shows
the desktop confirmation dialog; real `Activated` delivery after
confirmation is not yet verified (the test VM shut down). The
`--install-shortcut` dconf fallback is unchanged.

PRs #122 and #123 both touch `myna-snap/snap/snapcraft.yaml` in
different sections; after one merges, the other may need a
rebase. The Myna CI checks are still running.

### First-run model install (PR #124, inference #485)

Myna PR #124 (`4cb4e09`, mergeable, CI pending): the parakeet
server installs `+model-parakeet-int8` on first start via
`snapctl`, writes `model-status` (downloading/ready/error) beside
`provider.env`, retries with backoff and never fails the seed; the
orchestrator/HUD shows "Downloading speech model, ~700 MB…".
Tests: 6 fake-snapctl dry runs, orchestrator/controller tests,
shellcheck, ruff, i18n. Inference PR #485 (mergeable, green) adds
`--no-install-components` to `use-engine`/`use-model` in the
`canonical/inference-snaps` monorepo; the old CLI repo is
archived. The parakeet snapcraft pins modelctl
`v2.0.0-beta.14`, which predates the flag, but the hook fix in
#122 writes the cache key directly and no longer calls
`use-engine`, so the flag is not blocking the first-run path; bump
it when a release with the flag exists.

The parakeet snap needs a new edge release containing #122's hook
fix and #124's server install before the final first-run image.

### Image PR #105 artifact

The GNOME arm64 image artifact is 2.227 GB; there is no evidence
of the 812 MB model in the image. The old edge parakeet hook may
download at first boot rather than seed, so the image-size
constraint holds; the new parakeet release fixes the first-run
notice/status. The GNOME amd64 image check is still running.

### Boot gate failure (PR #105)

The GNOME amd64 boot gate failed at the 30-minute timeout:
`snap seeding did not finish within 30 minutes`. The image seeds
the edge `myna-parakeet` revision whose install hook calls
`modelctl use-engine`, which ends in `snapctl install` and
downloads the 812 MB int8 model during seeding. The arm64 job
passes because it does not run the amd64 boot gate; the image
artifact is 2.227 GB (no model in the artifact; the gate VM
downloads it and times out).

The image PR is blocked until a new `myna-parakeet` edge release
contains both:
- #122: the install/connect hooks no longer call `use-engine`/
  `use-model`; the install hook writes `cache.active-engine=cpu`.
- #124: the server installs `+model-parakeet-int8` on first start
  with `model-status` and retries.

After the release, re-run the image checks; the model/gadget
content is unchanged. The boot gate should then take roughly the
KDE gate's ~16 minutes (the arm64 image build is ~5 minutes, but
it does not run the amd64 boot gate).

### Myna PR CI (2026-12-12)

- #122 and #124: mergeable, 0 failed, 15 checks still
  pending/running. Wait for green, then rebase-merge (or the user
  merges).
- #123 (portal): coverage and e2e (noble, kde/resolute) failed;
  the agent pushed a fix at `663dfba` and the new runs are
  pending.
- Image PR #105 is now a **draft** with a comment explaining the
  30-minute seed timeout; it stays blocked on the parakeet edge
  release.
- Critical path: merge #122 + #124, then a new `myna-parakeet`
  edge release (publisher charles05) containing the hook fix and
  the server install. The `myna` edge release with #122's
  `snap/gui`/status and #123's portal is also needed for the HUD
  and shortcut. After both releases, re-run #105's checks.
