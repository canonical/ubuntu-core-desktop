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

## Local HUD/portal test (2026-12-12)

A local Myna snap combining #122 + #123 (head `007f733`, 10.7 MB)
was installed over the edge snap in a booted overlay of the user's
image (which already had parakeet + the int8 model). Results:

- The app-grid entry was generated; the HUD launched via the
  privileged desktop launcher; the GlobalShortcuts dialog/binding
  worked; Super+T activated dictation; the transcript landed in the
  App Center search field; the daemon reported `Activation=Portal`,
  backend `myna-parakeet`, model `model-parakeet-int8`.
- Bugs found: (1) `myna:wayland` was unconnected in that image and
  the HUD SIGSEGV'd until connected (image PR #105's gadget
  connects it); (2) without the `myna-shell` extension the HUD is
  an ordinary window, takes focus and the daemon suppresses
  commits; (3) a pre-existing `custom0` Super+T entry shadowed the
  portal (no users/upgrades, so ignore); (4) the daemon's
  notification fallback is AppArmor-denied (`snap.myna.myna` ->
  shell notifications).
- The local test VM is at 10.77.0.88, VNC 127.0.0.1:5920, SSH root
  key, desktop `chrb`/`x`; base image untouched (overlay). The HUD
  is stopped; the transcript is in the App Center field.

## Revised plan (2026-12-12, reviewer verdict: revise)

An independent opus-5.5 maintainer review rejected the broker idea
and the no-backend seed. The broker would fork the base image
(thin/stock Core direction), need new D-Bus/snapd policy for a
confined Settings snap to reach it, duplicate snapd's polkit, and
its API is both too big (`InstallClient` is pointless if Myna is
seeded) and incomplete (a post-boot Myna lacks gadget
connections). `ConnectBackend` is mostly unnecessary: the content
plug/slot pair auto-connects for the same publisher; the only real
issue is multiple backends (Myna T48 + a `slots-per-plug` store
declaration). Dropping the backend from the seed saves ~30 MB but
needs network and a privileged install before first dictation; the
seed-hook coupling is fixed by #122.

### Revised architecture (no broker)

1. **Image:** seed `myna` + `myna-parakeet` on edge, no model;
   keep the six gadget connections from PR #105 (backend,
   pipewire, desktop, wayland, parakeet observe). Do not seed the
   model component.
2. **Parakeet hook:** #122's fix (write `cache.active-engine=cpu`;
   no `use-engine`/`use-model`/install in hooks). Release to edge.
3. **Model install owned by the backend server:** keep #124's
   own-component `snapctl install`, but change it from automatic
   at first start to on request:
   - RPC on the provider socket already shared through the
     `inference-provider` content: `ListModels`, `InstallModel(id)`,
     `RemoveModel(id)`, `Status` (downloading/ready/error + message).
   - Accept only allowlisted component names of the server's own
     snap.
   - Authorise with snapd's existing `polkit` interface
     (`com.canonical.myna.install-model`; the Myna daemon passes the
     caller credentials); no broker, no new snapd policy.
   - Progress is indeterminate for now (`snapctl` exposes none);
     file an upstream snapd request for `snapctl` change progress.
4. **Settings UI in the Myna snap:** a `myna.settings` app (gnome
   extension, like the HUD/captions); `myna-config` gets a confined
   adapter for its configurator trait that never runs `pkexec` or
   `snap`. It shows backend/model state, offers "Download speech
   model (~700 MB)", and opens `snap://<backend>` in App Center for
   other backends. The classic `myna-config` deb stays as-is.
5. **HUD:** the session snap builds `myna-shell@canonical.com`
   from a pinned canonical/myna tag and enables it by default. The
   HUD must fall back to not showing a focus-taking window when the
   extension is missing. Do not let arbitrary snaps
   content-connect shell extensions (an extension runs unconfined
   inside gnome-shell).
6. **Notifications:** fix the desktop-interface policy when the
   slot is snap-provided (snapd or session snap); tracked in
   `20261211-myna-session-integration-anomalies.md`.
7. **Shortcut:** GlobalShortcuts portal (#123) only. The image must
   not carry a `custom0`/`install-shortcut` binding.
8. **Multi-backend later:** Myna T48 gives each backend a distinct
   content source path; a snap-declaration `slots-per-plug: *` for
   `myna:backend` lets same-publisher backends auto-connect (store
   request). If refused, a `snapd-control` Settings snap under a
   Canonical publisher is the escalation, not a base broker.

### Phasing

1. **First dictation from the GUI:** release #122; change #124 to
   on-request with polkit/RPC; add the model-missing view/download
   button; re-run PR #105.
2. **HUD and shortcut polish:** merge #123; session snap's
   `myna-shell` extension; notification policy fix.
3. **Full Settings:** `myna-config` confined adapter, `snap://`
   backend handoff, T48 + auto-connect declaration.
4. **Optional first-boot wizard page** in `ubuntu-desktop-init`
   that only links to Myna Settings; do not download 700 MB before
   login.

### Acceptance test (fresh image, amd64/arm64, no terminal)

1. Boot gate: seeding finishes in about the KDE gate time; no
   component install in `snap changes` during seed;
   `snap components myna-parakeet` shows no model; repeat with the
   network blocked during seeding (must still complete).
2. After login: Myna in the app grid; opening it shows "model not
   installed"; download gives a polkit prompt (if chosen), then
   progress, then ready.
3. Shortcut: portal dialog appears; Super+T bound with no
   `custom0`; dictation lands in a GTK field and App Center search.
4. Feedback: notification or HUD pill shows recording state; no
   AppArmor DENIED for `snap.myna.*`.
5. Persistence: reboot, dictate again with no prompts.
6. Failure paths: pull the network mid-download; UI shows error and
   Retry works.

### Open questions / risks

- Settings storage: the deb writes host dconf; the confined
  session uses the session snap's private dconf. Decide before the
  Settings port.
- App-grid entry should open status/Settings; the shortcut does
  the dictation. Confirm the UX.
- Store grants: `slots-per-plug`, the `polkit` interface on
  `myna-parakeet`, charles05's publisher, validation sets for a
  signed model.
- `snapctl install` outside hooks on 2.76 needs testing.
- Release lag on charles05's snaps.

### Current PRs / state

- Image PR #105: draft, six gadget connections, no model; blocked
  on the parakeet edge release (boot gate seed timeout). Re-run
  after the release; no content change expected.
- Session PR #45 merged (`42c898f`); local source at `42c898f`; the
  session snap cache still needs a rebuild
  (`build-snaps.sh sync --desktop gnome`) before the verification
  image.
- Myna #122/#124: mergeable, 0 failed, checks pending. #123:
  portal, CI fixes pushed (`663dfba`), new runs pending.
- inference #485: `--no-install-components`, mergeable/green; not
  blocking the first-run path because #122's hook writes the cache
  key directly.
- snapd: `gdev.40` (Myna user-daemons override + desktop-launch
  libseccomp fix) in `snaps/snapd.snap`.
- Local test VM: 10.77.0.88, VNC 5920, overlay
  `$SCRATCH/myna-local/vm.qcow2`; base image untouched; HUD
  stopped.

## Task board (2026-12-12, manager run)

Store access: this environment has **no snapcraft store credentials**
(`snapcraft whoami` fails), so edge releases of `myna` and
`myna-parakeet` are an external dependency (publisher charles05 /
the user). All code work below is local/PR work; image PR #105 is
re-run only after the parakeet edge release.

CI note: #122 currently has 13 failing checks, all `e2e`
(noble/resolute/kde/xubuntu/stonking). This is systemic and most
likely the e2e setup assuming the install hook still provides the
model; the fix is to make the e2e setup select/install the model
explicitly. #123 has one failing e2e job (kde/resolute, likely
flaky).

### Wave 1 (parallel)

- **T1 — parakeet #122 CI.** Diagnose the 13 e2e failures, fix the
  e2e setup (explicit engine/model selection instead of relying on
  the hook), keep the hook fix (`cache.active-engine=cpu`, no
  `use-engine`/`use-model`/`snapctl install`). Push to
  `myna-first-run-ux`.
- **T2 — parakeet #124 rework.** Replace automatic first-start
  install with on-request install:
  - provider RPC `ListModels` / `InstallModel(id)` /
    `RemoveModel(id)` / `Status` (absent/downloading/ready/error +
    message) on the existing `inference-provider` socket;
  - only allowlisted components of the server's own snap;
  - authorise via snapd's `polkit` interface
    (`com.canonical.myna.install-model`), no auto-install;
  - write the RPC contract down in the branch
    (`docs/model-install-rpc.md` or equivalent) so the Settings
    work can implement against it;
  - fix CI. Push to `model-first-run`.
- **T3 — session snap: `myna-shell` + notifications.** Build
  `myna-shell@canonical.com` from a pinned `canonical/myna` commit,
  ship it in the session snap, enable it by default; fix the
  snap-provided `desktop` slot notification policy so
  `snap.myna.*` notifications are allowed. Open a PR against
  `canonical/ubuntu-desktop-session-snap`.
- **T4 — myna #123 CI.** Fix the one failing e2e job (kde,
  resolute) or prove it is flaky; keep the portal shortcut change.
  Push to `global-shortcuts`.
- **T5 — Settings design (read-only).** Read
  `client/myna-config` (`myna_settings.rs`, `onboarding*`,
  `snap_install.rs`, `ports.rs`, adapters), the Myna snap apps and
  D-Bus, the #122 status bus, and the daemon↔backend socket.
  Produce the implementation plan for `myna.settings`: app entry,
  model-missing view, download button, confined adapter (no
  `pkexec`/`snap`), dconf storage decision, and app-grid entry
  semantics (status vs dictation). No code edits.

### Wave 2 (after T2/T5)

- **T6 — `myna.settings` implementation.** App entry in the Myna
  snap, model-missing view and download button wired to T2's RPC,
  confined `myna-config` adapter, app-grid entry semantics.
- **T7 — verification.** Local snap builds (myna with
  #122+#123+settings, parakeet with T2), fresh VM boot, and the
  no-terminal acceptance test: app grid, model-missing view,
  download, shortcut, dictation, reboot, network failure + retry.
- **T8 — image.** After the parakeet edge release, re-run PR #105;
  rebuild the session snap cache with the extension
  (`build-snaps.sh sync --desktop gnome`).

Each agent output is reviewed by the manager; detailed independent
verification is a separate task (T7).

## Verification-first strategy (2026-12-12)

Store releases (`myna` edge, `myna-parakeet` edge) need agreement
with charles05 and may take weeks. We therefore verify with
**locally built snaps** and produce an evidence package that shows
the no-terminal flow working, to support that discussion. The store
releases and the image PR #105 re-run are a later handoff.

- Build `myna` (integration of #122 + #123 + Settings) and
  `myna-parakeet` (#122 + on-request #124) locally.
- Use the session snap PR's CI artifact for the `myna-shell`
  extension and notification policy if it is installable; build it
  locally otherwise.
- Preferred: build a local image that seeds the local snaps, so the
  app grid, seeding and connections are real. Fallback: boot the
  current image and provision the local snaps with a test script.
- Acceptance evidence: screenshots and logs for app grid, model
  missing, polkit prompt, download, shortcut, dictation, reboot,
  and network failure, with a short README Charles can follow.
- Deliver a short PR briefing for the charles05 discussion: what
  each PR changes, why, risk, and the verification evidence.

Verification tooling is kept in scratch, not committed, unless it
is generally useful to the image repo.

## Settings design (T5, 2026-12-12)

The confined Settings UI is a `confined` cargo feature of
`client/myna-config` shipped as `myna.settings` in the Myna snap:
a new `src/confined/` composition root, no `pkexec`/`snap`/snapd
REST, model state read over the `inference-provider` socket
(PR #124's RPC), GSettings kept on the snap-private keyfile
(`GSETTINGS_BACKEND=keyfile`, `$SNAP_USER_COMMON/.config`), and the
model card (Download/Remove/Retry) first on the General page.

**UX change:** the app-grid entry opens **Settings**, not the HUD.
The HUD renders nothing until dictation starts and takes focus
without the shell extension; it remains the overlay launched by
`myna-shell`/`myna-hud-host`. This supersedes "HUD is the preferred
app-grid entry". The shortcut does the dictation; opening Myna from
the grid shows status/settings and the model card while the model
is absent.

Key risks from the design:
- the provider's root service calling polkit may be authorized
  silently (UID 0) instead of prompting; verify the actual UX;
- `snapctl install` outside hooks on snapd 2.76 is the linchpin
  and still unverified (only fake-snapctl tests);
- the wire contract must match T2's `docs/model-install-rpc.md`;
- `myna.desktop` from #122 maps to the daemon app name via the
  file name; T6 replaces it with `settings.desktop`.

Status: T4 fixed #123's e2e failure (`5640edb`, CI pending).
T5 design complete; T6 (implementation) waits for T2's contract.

T6 result: `settings-confined` at `3477d8a` implements the confined
app, the model card (Download/Retry/Remove/App Center, indeterminate
spinner, 1 s/5 s polling, 3-failure tolerance), the `myna.settings`
entry and `settings.desktop`, the `settings` D-Bus slot, the
`blueprint-compiler`/po/icon parts, and `ResolveError::ModelAbsent`
for the HUD. It reconciled the RPC vocabulary with T2's
`docs/model-install-rpc.md` (`models.list/status/install/remove`,
`model.accepted`, `provider.error`, states
absent/downloading/installing/removing/ready/error). Tests:
`cargo test -p myna-config --features confined` (715 lib tests +
suites), orchestrator 138, GTK card tests 9, clippy/fmt/i18n
clean. `snapcraft pack` was skipped (T7a builds it). The v1
confined app ships only the Dictation page and model card;
captions/transcribe/diagnostics stay in the deb for now. The
`desktop-legacy` plug auto-connects to `:desktop-legacy` (verified
in the VM), so no gadget entry is needed for it.

## Verification tooling (T9, 2026-12-12)

- Local image build is feasible and cheap: `build.sh` drives
  `ubuntu-image`; `--snap <file>` replaces a model snap by name and
  seeds it as an unasserted `x1` revision. Use the PR #105 worktree
  model (it already has myna/parakeet and the six connections).
  With the warm snap cache the build is ~5-10 min; build in a disk
  scratch directory, VM overlay in RAM (needs a larger scratch
  lease than the current one).
- The session snap is downloaded prebuilt by the image CI. A PR
  artifact with the wayland/x11 slots already exists
  (`ubuntu-desktop-session_20261211+git23c4c3e_amd64.snap`); use it
  until T3's PR artifact is ready.
- Local myna/parakeet builds: snapcraft+LXD ~20-40 min / ~10 min.
  CI artifacts `snap-myna-amd64` and `snap-parakeet-amd64` (14-day
  retention) are an alternative.
- Components cannot be seeded, and for a sideloaded snap
  `snapctl install +component` is expected to fail (no store
  revision). The model download may need to be simulated with a
  local component install; T10 tests this before the demo design
  is fixed.
- Boot checks: reuse the CI gate steps (sshd after
  `snapd.seeded`, `snapd.seeded` active, gnome-shell, seat0
  session), not the workflow itself.
- Fallback: boot the current image, sideload the session snap
  (install + reboot), then myna/parakeet + connections + component.
- Do not use `--preseed`; local first boot is ~2-4 min.

## Component install on sideloaded snaps (T10, 2026-12-12)

Decisive: `snapctl install +<component>` fails for an unasserted
sideloaded snap: `cannot install components for a snap that is
unknown to the store`. The same call from inside the **store** snap
(rev 30, non-hook shell) succeeds and really downloads the 729 MB
component (~15 s), so snapd 2.76.3 allows on-request component
installs outside hooks; provenance is the only blocker.

Consequences:
- The real on-request download cannot be verified end-to-end with
  locally built snaps. The demo simulates the store: the harness
  installs the local `.comp` with `snap install --dangerous`
  (allowed on an unasserted snap) when the UI requests it, and the
  server's status poll flips to ready.
- `snapctl install` on an already-installed component is idempotent
  success, so a pre-installed `.comp` exercises the RPC/UI "ready"
  path.
- Sideloading a snap drops its components and increments x1->x2;
  install the `.comp` after the snap and do not re-sideload.
- T2 must map the "unknown to the store" error to a clear UI error
  and re-check component state on every Status so an out-of-band
  install flips to ready without a restart.
- Evidence for Charles: the store-snap `snapctl install` success
  outside hooks, plus the UI flow with the simulated component; the
  only unverified link is the store release itself.
- The test VM was restored to baseline (store rev 30, int8
  installed, server active; `myna:backend` reconnected manually).

## Store branch channels (2026-12-12)

The myna CI publishes every branch build to `latest/edge/<branch>`
(`.github/workflows/snaps.yml`; the channel is derived from
`GITHUB_REF_NAME`, and `edge/main` is excluded). The channels exist
and are **asserted**:
- `latest/edge/model-first-run` rev 95 (parakeet, T2)
- `latest/edge/myna-first-run-ux` rev 139 (myna, T1)
- `latest/edge/global-shortcuts` rev 141 (myna, T4)

The latest parakeet commit's upload is queued behind store review;
branch uploads are automatic but can lag.

This gives us asserted snaps for the demo, so `snapctl install
+component` works (T10's sideload limit does not apply). The
parakeet branch still carries the old install hook (it calls
`modelctl use-engine`), so the *no-auto-install* behaviour needs an
integration branch that merges #122's hook fix with T2's RPC.

Plan: push an integration branch `local/first-run` (T7a is merging
#122 + #123 + #124 now; T6 follows), let CI publish
`latest/edge/local-first-run`, and seed that channel in the local
image (model `default-channel`), with the session snap from PR #46.
The model download is then real: asserted parakeet + store
component + polkit.

The local image can be signed: the `test` signing key is in the
snap keyring and matches `ci/account-key.assert`, and `build.sh`
signs a model `.json` with `snap sign -k test`. So the model can be
edited to point myna/myna-parakeet at the branch channel and built
locally. The gadget needs two new connections beyond PR #105's six:
`ubuntu-desktop-session:dbus-myna-dictation-client` ->
`myna:dictation` and `myna-parakeet:polkit` -> `:polkit`.

### Branch-channel caveat (T11, 2026-12-12)

`latest/edge/model-first-run` rev 95 is stale: version
`0.3.3+git902.4cb4e098` (commit `4cb4e09`) predates the RPC/polkit
commits, so it has no `models.*` RPC and no `polkit` plug. The
branch-tip build (`9ca4bfa`) failed at "Upload and release" for the
parakeet on both arches; the likely cause is store review of the
new `polkit` plug, unproven. `latest/edge/local-first-run` does not
exist yet (T7a still building).

Cleared risk: `/usr/share/polkit-1/actions` **is writable** on the
image (`/dev/vda5[/system-data/...]`, ext4 rw), and the branch's
policy registers correctly when placed manually (`pkaction`
shows `auth_admin` for both actions). The blocker is the store
upload, not the rootfs.

Asserted component install works (rev 95): `snap remove
myna-parakeet+model-parakeet-int8` then `snapctl install
+model-parakeet-int8` from inside the snap succeeded (from the
local cache; the refresh itself downloaded 729 MB). So the real
path is proven once an asserted revision with the RPC exists.

Demo fallback if the branch upload stays blocked: sideload the
locally built integration parakeet (with the polkit plug), connect
`myna-parakeet:polkit` (test whether snapd installs the policy for
an unasserted snap), and install the local `.comp` as the simulated
store step. The RPC, polkit prompt and UI state machine are real;
only the download transport is simulated.

Verification readiness: the session PR #46 CI run is
`48921831735` (success); its `snap` artifact is the session snap
with the extension and the new plug. A 14 GB RAM scratch lease is
allocated for the VM overlay.

### Integration result (T7a, 2026-12-12)

Branch `local/first-run` at `1ab70edf`: merges #122, #123, #124
and the Settings branch (T6) with no textual conflicts; a final
commit drops `myna.desktop` so there is one app-grid entry
(Settings). Semantic checks: the parakeet hook only writes
`cache.active-engine=cpu`; the polkit plug/part/policy are present;
the server has the `models.*` RPC; the myna snap has `myna.settings`
and the status/portal changes; the portal is the default shortcut
path.

Tests: server 2486 passed, ruff/mypy clean; myna-config confined
tests pass; orchestrator tests pass; shellcheck clean. Local
artifacts (amd64): myna 12.9 MB, parakeet 46.1 MB, int8 component
729 MB; the myna snap contains `bin/myna-settings` and
`settings.desktop`, the parakeet snap contains the clean hook and
`meta/polkit/polkit.myna.policy`.

Store channel: `latest/edge/local-first-run` does not exist. The
slash branch `local/first-run` is rejected by the `store-edge`
environment protection rules; the slash-free alias
`local-first-run` built and smoke-tested, then failed only at
"Upload and release" on myna and parakeet with "Waiting for
previous upload(s) to complete their review process" (store queue).
The queue must be cleared in the store dashboard before any branch
can publish. The demo therefore uses the sideloaded local
artifacts.

`global-shortcuts` moved to `8121126` (a `shot-driver.py`-only e2e
fix) after the integration merge; it does not affect the snaps, but
the `diagnostics-drift` suite needs it. T7b is building the local
image and running the VM acceptance test.

## Final acceptance (T7d, 2026-12-12)

Fresh image + VM, **no workarounds**. Integration branch
`local/first-run` at `3ef8441b` (merges the fixed #124, the HUD PR
#126, the portal #123, the Settings PR #125, and session PR #46's
pinned extension).

- Seeding clean: myna/parakeet/session x1, no model component,
  `pkaction` shows `com.canonical.myna.install-model` (`auth_admin`),
  and all eight gadget edges are connected (including
  `myna-parakeet:polkit` and
  `ubuntu-desktop-session:dbus-myna-dictation-client` ->
  `myna:dictation`).
- The parakeet server starts with **no model** (the fixed
  `server.sh` reads the engine from the cache and execs the engine
  server directly; the RPC is served).
- App grid has one entry (Settings) plus the hidden `hud.desktop`;
  Settings opens with the model card first, "Speech model not
  installed".
- Download -> real **in-session GUI polkit dialog** -> authenticate
  `chrb`/`x` -> real `snapctl install` -> `unasserted_snap` + Retry
  (expected for a sideload) -> local `.comp` (simulated store) ->
  card flips to "812 MB on disk".
- Super+T -> the extension launches the HUD through the privileged
  desktop launcher and adopts it; the "Listening" pill renders
  **without stealing focus** (typing while the pill is up lands in
  App Center's field) and the transcript commits.
- Reboot: component, shortcut binding and extension survive;
  dictation works with no prompts. Backend stop -> "speech model is
  not running"/Retry -> restore -> ready.
- Only the store component transport is simulated; the RPC, polkit,
  UI, HUD, dictation and connection paths are real.

Bugs found and fixed during the run:
- `server.sh` required an active model before starting (fixed in
  #124 `58e2770e`; regression test runs the real startup path).
- `polkit.py` unpacked jeepney's reply without the one-tuple wrapper
  (fixed in #124; real-shape tests).
- The extension's `snap run` HUD spawn failed with the confined
  shell's inherited seccomp filter (`cannot join mount namespace of
  pid 1`); it now uses the privileged desktop launcher (myna PR
  #126, `9fb19d6`, hidden `hud.desktop`).
- The session shell was not registered as the polkit agent (the
  `polkit-agent` plug was only on gnome-control-center); PR #46
  `685d9b2` adds the app-level reference and pins the HUD PR.
- Notifications from `snap.myna.*` remain AppArmor-denied; the fix
  is in snapd's `desktop` interface (desktop.go peers), a follow-up.

## Maintainer review and fixes (2026-12-13)

The independent review ran on `moonshotai/kimi-k3.1-pro` (the
`gpt-6.2-sol` endpoints were blocked by ZDR guardrails). Verdicts:
#122 endorse; #123, #124, #125, #126, #46 and #105 revise.

Blocking findings and their fixes:
- #124: the model state file lived beside the socket inside the
  client-writable `inference-provider` share, and `_persist` used a
  predictable `.tmp` that followed symlinks; fixed at `e0ec8135`
  (state at `$SNAP_COMMON/model-state.json`, `O_EXCL|O_NOFOLLOW`
  atomic writes, `provider.env` hardened, peer-disconnect during
  authorization).
- #125: the 5 s reply timeout raced polkit authentication; polling
  could overwrite the pending operation; cancellation wakers leaked;
  removal/poll errors were collapsed; `ModelAbsent` was inferred from
  a missing socket. Fixed at `ffc1427a` (130 s auth budget,
  single-flight operations, waker drop, distinct installing/removing/
  poll-failure states, explicit `model_not_installed` mapping).
- #126: disabling the extension left the privileged HUD running, and
  a reuse/exit race could wedge supervision. Fixed at `dcae2a1e`
  (quit action + bounded name wait, `launchGuard.js`).
- #46: the seeder enabled the extension when reading
  `disabled-extensions` failed. Fixed at `0d8e2a27`, pin bumped to
  `dcae2a1e`.
- #123: portal session loss was not supervised; fixed at `805c1c2d`
  (rebased onto main, `Session.Closed` + portal owner loss, local
  tests green, CI queued).
- #105: unchanged; add **three** connections after the releases:
  `myna-parakeet:polkit` -> `system:polkit`,
  `ubuntu-desktop-session:dbus-myna-dictation-client` ->
  `myna:dictation`, and
  `ubuntu-desktop-session:dbus-myna-hud-client` -> `myna:hud`.

The integration branch was rebuilt from the five fixed heads at
`c851ad69` (`local-first-run-v3`) and published as
`local-first-run`. Run 3, fresh image and VM, no workarounds:
- A >10 s pause before authenticating the polkit dialog works (the
  130 s install budget); the state file is at
  `$SNAP_COMMON/model-state.json`, mode 600, outside the writable
  share.
- HUD pill via the privileged launcher without focus theft;
  disabling the extension quits the renderer in 0.182 s with no pill
  left; re-enabling relaunches and re-adopts.
- Nine connections, clean seed, no model; local `.comp` -> ready;
  reboot; backend down/Retry.
- The intermittent portal startup race was fixed in session PR #47
  (`b02f2b5d`): pin `XDG_CURRENT_DESKTOP=ubuntu:GNOME` in the portal
  app environment, so the frontend selects the GNOME backend even
  when a client activates it before gnome-session publishes the
  desktop value. Six reboots verified, the daemon binds ~6-8 s after
  start with no portal restart, and the session CI is green; the Myna
  daemon already retried `UnknownMethod` correctly. Merged into
  `desktop/26` as `955f50d3`; session #46 merged as `56c120d1`, so the
  `desktop-26-latest` artifact now carries the extension, the polkit
  agent, the dictation/HUD plugs and the portal pin.
- Session #43 (PipeWire host runtime socket, by another author) is
  **not merged**: its four coordinated dependencies
  (`ubuntu-core-desktop-snapd#47`, `pipewire-snap#14`,
  `core-base-desktop#96`, `ubuntu-desktop-a11y#2`) are still open, and
  merging it alone would point the session at a host PulseAudio socket
  the current snaps do not provide. Merge it later with a rebase merge
  (preserve the author) once those land.
- Remaining cosmetic: the persisted `model-state.json` keeps the old
  `unasserted_snap` error after the out-of-band install while the
  live card is ready.

## Status snapshot (2026-12-12)

| Task | State | Notes |
|---|---|---|
| T1 #122 e2e | final `f9cad9e1`, endorsed | harness fix + visible `myna.desktop` dropped (Settings is the grid entry; hidden HUD entry is #126); the 13 e2e failures are main-wide |
| T2 #124 rework | done `9ca4bfa` | `models.list/status/install/remove`, polkit with `SO_PEERCRED`, `unasserted_snap` handling, contract doc; 2 CI failures are store upload queue, not build |
| T3 session snap | PR #46 | myna-shell built/enabled; live VM verified; new `dbus-myna-dictation-client` plug; notification fix is in snapd |
| T4 #123 CI | fixed `805c1c2d`, mergeable | portal session-loss supervision (`Session.Closed` + owner loss), rebased onto main; local tests green, CI queued |
| T5 Settings design | done | see the design section |
| T6 Settings impl | `ffc1427a`, PR #125 | confined app, model card, RPC contract; review fixes for the auth timeout, single-flight, waker leak, removal/poll semantics and `ModelAbsent`; non-e2e CI green |
| T7 verification | run 3 passed on the fixed heads | fresh image + VM, no workarounds, >10 s polkit wait, state outside the share, HUD disable/relaunch, nine connections, reboot; only the store component transport simulated |
| T7a integration | done `c851ad69` | merges the five fixed heads (#122/#123/#124/#125/#126); local artifacts and run 3 built; published as `local-first-run`; store channel still blocked |
| T8 image #105 | blocked | parakeet edge release |
| T9 image/VM feasibility | done | local image is viable |
| T10 sideload component | done | fails; demo uses asserted branch channels |
| T11 asserted branch test | done | rev 95 is stale (pre-RPC/polkit); branch-tip upload blocked at store release; rootfs is polkit-writable; asserted component install works |

The demo will use a locally built image (or a provisioned VM) with
local myna/parakeet/session snaps, a simulated component install
for the download step, and the real store-snap `snapctl install`
as separate evidence.

## Session snap result (T3, 2026-12-12)

PR: https://github.com/canonical/ubuntu-desktop-session-snap/pull/46
(branch `myna-shell-extension`, 3 commits, CI `snap` job green):

- Builds `myna-shell@canonical.com` from the pinned canonical/myna
  commit `70ace78183fc212f858962e4c4e39d6b125ab4c4` (source, not a
  blob), installs it on the shell's `XDG_DATA_DIRS`, and fails the
  build on a uuid mismatch.
- Enables it by default through a one-shot seeder that merges the
  uuid into `org.gnome.shell enabled-extensions` in the session's
  own dconf store (`run-gnome-shell.sh` starts it detached). A
  gschema override is deliberately not used.
- Adds the `dbus-myna-dictation-client` plug so the shell extension
  can call `com.canonical.Myna.Dictation`; the **image gadget must
  add a seventh connection**:
  `ubuntu-desktop-session:dbus-myna-dictation-client` ->
  `myna:dictation` (the myna snap already declares the slot). Add it
  to image PR #105 only after the session snap release carries the
  plug; the local demo image build adds it locally against the PR
  #46 artifact.
- Live VM: the extension loaded, registered with the daemon, and
  all myna AppArmor denials disappeared; the HUD renderer launched
  through `snap run myna.hud`.
- The notification policy gap is in **snapd**, not the session
  snap: `interfaces/builtin/desktop.go` still hardcodes the
  notification/Properties peers to `{plasmashell,unconfined}` on
  the plug side and `unconfined` on the slot side. The exact change
  is recorded in the PR body. This needs an upstream snapd PR; it
  is not blocking the demo because the extension registration
  suppresses the daemon's notification fallback.
- Risk: the store myna rev 45 HUD exits immediately against the
  pinned extension; the image must ship a myna snap built from a
  matching commit (the integration build).

## Model strategy decision (2026-12-13)

The product bar is the dictation experience most Android users get by
default: the cloud-backed recogniser, not the on-device fallback. We
are matching that locally, so no audio leaves the machine. The
consequence is accepted explicitly: a local model in the 70-100 MB
class (Whisper tiny/base) cannot hold the acoustic, lexical and
punctuation capacity for that bar, so the product ships larger models,
in the 650 MB - 1.5 GB class, downloaded on demand rather than baked
into the image.

- **No baked model in the final image.** A model in the seed is copied
  to the data partition on first boot, so it occupies roughly twice its
  size; it is also a language bet that is wrong for every user outside
  the model's languages. The image seeds the Myna client (and one
  engine runtime); the model is a snap component of the inference
  backend, downloaded on first activation, matched to the user's locale
  and hardware. It lives on the data partition and survives OS
  refreshes.
- **First-run flow.** Ask the dictation language (default: system
  language), confirm the shortcut through the GlobalShortcuts portal,
  show the engine/model and its size, and download with progress and
  polkit. This belongs after login (the portal needs the user session),
  not in the pre-login wizard; the wizard can pass the system language
  and hand off. The shortcut confirmation and the language question are
  one flow, so the user is never told dictation is ready and then finds
  Super+T does nothing.
- **Model matrix.** Parakeet TDT 0.6B v3 int8 (812 MB disk, ~700 MB
  download) for its 25 European languages; Whisper small/large or a
  language-specific engine outside them; Nemotron for GPU/NPU
  hardware; FunASR/SenseVoice for Chinese/Japanese/Korean;
  IndicConformer for Indic languages; Whisper large-v3-turbo as the
  broad fallback. The matrix must be generated from the backend snaps'
  actual model metadata (`model.yaml` / `model-components.json`), not
  from a generic catalog. For reference, Myna's current components are
  Whisper tiny 80 MB, base 150 MB, small 500 MB float16 (~250 MB int8),
  large-v3 3.1 GB, large-v3-turbo 1.7 GB (653 MB AMD-NPU Q4NX).
- **English-specific Parakeet.** The multilingual v3 is the current
  model. NVIDIA also has an English-specific Parakeet variant with a
  lower English WER, and English is a core market. Evaluate it against
  the v3 on the Myna English corpus and, if it wins, offer it as the
  English-locale model (the multilingual v3 remains for the other 24
  languages). Confirm the exact model name/version and license before
  adopting it; the repo currently pins the v3 multilingual.
- **Starter exception.** If "dictation works on the first boot" is a
  hard product requirement, the minimal exception is a small baked
  starter (Whisper base, 150 MB, ~300 MB total) with the larger models
  downloaded on request. Baking the 812 MB Parakeet is the language bet
  the product rejects.
- **The other half of the bar.** The model gets the acoustic quality
  into Android's class on clean read speech; the Android experience
  also includes contextual biasing, formatting and correction, which
  is Myna product work, not a model download.

The test image keeps the baked Parakeet (and the first-boot model
install service) so dictation can be verified offline; the shipping
image must drop both.

## Audio series local verification (2026-12-13)

The host-runtime audio series is merged into local `desktop/26`
branches and verified on a local image. It is not pushed yet.

- Local branches (rebased on current `origin/desktop/26`):
  - ubuntu-core-desktop-snapd `7cc06a5`: #47 + #48 + #49.
  - pipewire-snap `75168f8`: #14.
  - core-base-desktop `6139352` + `ea4f211`: #96 + the
    `generate-changelog` Launchpad fallback for rebased local builds.
  - ubuntu-desktop-session-snap `2d7baab` + `526093c`: #43 + the host
    `PIPEWIRE_RUNTIME_DIR` publication fix.
  - ubuntu-desktop-a11y `7bf1be0`: #2.
  - Image repo: `30f3806` (pack a11y from the repo root) and
    `fcb0fe8` (publish the host PipeWire runtime dir in
    `/etc/environment.d` instead of the old `snap.pipewire` path).
- Verified on a local image with the local myna/parakeet snaps: the
  host sockets are real in `/run/user/1000`; the session's
  gsd-media-keys and gnome-shell are connected to them; the portal
  binds `<Super>t`; speech into the virtual microphone is transcribed
  and typed into the focused field; the HUD pill renders "Listening"
  and disappears on stop.
- The runnable myna image (`build-myna/pc.img`) has the `chrb`/`x`
  autologin account, the int8 model component in the base and a
  first-boot `myna-model-install.service`. Run it as `chrb` from the
  desktop session with `run-qemu.sh` (it adds the PipeWire audio when
  `${XDG_RUNTIME_DIR}/pipewire-0` exists).
- Remaining: push the five `desktop/26` branches and the image-repo
  commits after the human pass; rebuild/release the component snaps in
  the coordinated order; the image PR #105 model/first-run strategy
  above.

## Current state (2026-12-13)

- The myna PRs #122-#126 are still open; the image PR #105 is still a
  draft. The audio series is local-only and verified.
- The test image bakes the Parakeet model; the final product decision
  is no baked model, on-demand locale-matched downloads, and an
  English-specific Parakeet for the English core market.
- The next design step is the locale -> engine/model matrix and the
  first-run setup flow in the confined Myna Settings, plus the
  context/formatting/correction layer that closes the gap to the
  Android experience.

## Review follow-up (2026-12-15)

quine00 reviewed the open Myna PRs after main gained the CI publish fix
and the Core Desktop smoke job. The five Myna PRs are rebased on main
`5b7ba1d6` and their PR descriptions updated:

- #122 (`d0d78507`): rebased, parakeet hook/model docs and tests fixed,
  store suites skip the explicit model install, 460 server tests and
  shellcheck pass.
- #123 (`dc33d037`): rebased; portal binds lazily on first `Toggle`,
  startup quietly reattaches via `ListShortcuts`, pending
  `Request`/`Session` close on shutdown (6 s budget), early-Toggle race
  fixed, store/upgrade e2e forced to control activation; cargo tests,
  clippy, fmt, shellcheck and 180 e2e-runner tests pass.
- #124 (`fbcdc369`): rebased and review blockers fixed: async
  cancellable polkit check off the default executor, global single
  in-flight prompt plus per-peer busy before authorization, server
  shutdown cancels pending authorization, real `peer_connected` on
  asyncio TransportSocket, start-time snapshot at connection acceptance,
  int32 uid variant, no pre-auth state writes, residual-risk/flow docs.
  One follow-up cleanup race is being fixed (connect task completing
  during timeout/cancel, shutdown request race).
- #125 (`a9832161`): rebased with templates regenerated; confined model
  card stale-poll race and placement bug fixed; docs/AGENTS scoped;
  confined CLI rejects bad args; confined/core tests and i18n check
  pass.
- #126 (`79e5994b`): clean rebase; corrected commit message; extension
  tests pass.
- Image PR #105 (`bbb96522`): added the three final gadget connections
  (`dbus-myna-dictation-client -> myna:dictation`,
  `dbus-myna-hud-client -> myna:hud`,
  `myna-parakeet:polkit -> system:polkit`), nine Myna edges total,
  gadget patch validated idempotent; PR body updated. Boot gate remains
  blocked on the edge parakeet release.

Issue #50 (accessibility-provider third-party reader) is out of scope
for the Myna stack; the one-reader pin remains tracked separately by
`20261117-third-party-reader-snap.md`.

### Combined stack verification (2026-12-15)

The five Myna branches were rebased onto main `62f665ce` and merged
into local integration branch `integration-stack2` (pushed as
`myna-review-stack` at `f7eec74c`) with one README-only conflict
resolved. Full offline server suite: 2725 passed, 19 skipped; confined
`myna-config` suite: 1179 passed; desktop/orchestrator/core tests,
extension GJS tests, e2e tools, i18n, shellcheck and snap packaging
tests pass. A fresh E2E workflow was dispatched on `myna-review-stack`
after cancelling the stale queued run. Live VM verification of real
confined polkitd and real GNOME portal behavior is recorded above; at
the time of that verification the Core Desktop smoke still forced
control activation, so it did not exercise the portal itself (fixed in
`99cb2083` below).

Live Core Desktop VM verification (2026-12-15):

- #124 confined polkit PASS: policy installed and listed by `pkaction`;
  real `CheckAuthorization` captured with `unix-process` pid uint32,
  start-time uint64 from `/proc` in the snap, uid int32; start time
  matched polkitd's log; rule-allowed install reached real `snapctl`
  (`unasserted_snap` on sideload), state in `$SNAP_COMMON` mode 0600;
  real GNOME auth prompt accepted, dismissal returned `cancelled`, and
  server shutdown while pending sent `CancelCheckAuthorization`, closed
  the prompt and left state unchanged. Evidence posted on PR #124.
- #123 portal (follow-up verified on a fresh Core Desktop VM with a myna
  snap built from the stack, no control override): no dialog at login;
  first Toggle opens exactly one dialog; Add creates the `0700`/`0600`
  confirmed marker and Super+T works; daemon restart and reboot restore
  quietly at startup with one `BindShortcuts`, no dialog, and Super+T
  works immediately without a Toggle; restart while a dialog is pending
  leaves the new daemon quiet with no second dialog, while the old GNOME
  dialog remains open as a documented upstream limitation (portal-gnome
  50.0 returns success for `Request.Close`; the visible dialog belongs to
  `gnome-control-center-global-shortcuts-provider`, which has no cancel
  interface). Clicking Add on the orphan stores the shortcut and the next
  Toggle adopts it silently. Evidence posted on PR #123.

### PR follow-ups (2026-12-15, later)

quine00 asked for two more changes after the overnight rebase:

- #123 (`99cb2083`): dropped the `MYNA_ACTIVATION=control` drop-in from
  `e2e-tests/core-desktop/in-vm.sh`, keeping the Core Desktop lane on
  the portal default. The smoke waits for the shortcuts provider's
  `BindShortcuts` call, accepts the first-use "Add Keyboard Shortcuts"
  dialog with its `Alt+A` mnemonic over QMP (`vm.sh key alt a`), then
  waits for the confirmed marker and `Activation=portal` before
  dictating. Classic suites still force control. Verified on a fresh
  Core Desktop VM: the first Toggle opened one dialog, `Alt+A` bound the
  shortcut, wrote the `0700`/`0600` marker and published `portal`.
  Replied on the PR.
- #125 (`8c24cb03`): rebased onto current main after conflicts with the
  overnight rebase. Resolved the generated `myna-config.pot` conflict,
  regenerated the templates and moved the i18n regeneration commit to
  the end (`dev/i18n.sh --check` passes); `cargo test -p myna-config
  --features confined` passes. Force-pushed with lease.

Current PR heads: #122 `118a708b`, #123 `99cb2083`, #124 `4f77221f`
(including the raced polkit connect/shutdown gate fix), #125 `8c24cb03`,
#126 `f0ec73ee`, image #105 `bbb96522`; all open and mergeable. The
Core Desktop lane now exercises the portal path itself.

### Explicit setup gating (2026-12-15)

quine00 found that the first dictation opened the shortcut dialog in the
middle of the utterance, cutting the text, and that restarting the daemon
while the dialog was open let the next Toggle stack another dialog. The
daemon no longer binds the shortcut from a Toggle; setup is explicit and
gates dictation:

- #123 `48900753`: added the `RequestShortcut` D-Bus method and the `Setup`
  property (`model_ready`, `shortcut`, `complete`). The daemon tracks the
  portal shortcut status (`unbound`/`pending`/`bound`/`declined`/
  `unavailable`), polls the provider model state through `models.list`, and
  drops a Toggle through the `Poke` gate before setup completes, without
  capture or a dialog. The Core Desktop smoke verifies the gated Toggle
  and calls `RequestShortcut` for the first-use dialog.
- #125 `23095ae8`: the confined Settings shortcut row is no longer
  read-only; it shows the daemon's setup state and offers **Set Up
  Shortcut** backed by `RequestShortcut`. Set Up Dictation drives the
  model and shortcut setup steps, and the `myna-config.pot` template is
  refreshed.

Verified on a fresh Core Desktop VM with a myna snap built from the
integrated stack: before setup the Setup property was `model_ready=true`,
`shortcut=unbound`, `complete=false` and Toggle logged "dictation blocked"
with no dialog; clicking Set Up Shortcut in Myna Settings opened one
"Add Keyboard Shortcuts" dialog, Add changed Setup to `bound`/`complete`,
and the row updated to "Super+T is set up"; closing and resetting the
marker/dconf returned the fresh unbound state.

### Setup gate dropped (2026-12-16)

quine00 found that the setup gate regressed classic Ubuntu and desktops
without GlobalShortcuts: the deb's Settings writes a desktop custom
shortcut that sends `Toggle` / `myna.toggle`, while only the confined
Settings calls `RequestShortcut`, so the gate dropped every press.

- #123 `18fae144`: dropped the Toggle gate. `Toggle` and `myna.toggle`
  always dictate; explicit `RequestShortcut` and the `Setup` property stay
  for Myna Settings on Core Desktop. A missing model still reports the
  backend error. Core Desktop smoke and docs updated.
- #125 `dd1d2b61`: removed the gated wording from the confined Settings
  docs and snap README.

Verified:
- Core Desktop VM with the new myna snap: fresh unbound state showed
  `model_ready=true, shortcut=unbound, complete=false`; opening Myna
  Settings and clicking Set Up Shortcut opened the dialog, Add marked
  `shortcut=bound, complete=true`, and Super+T produced a portal press.
  Toggle before setup no longer logs "dictation blocked" or opens a dialog.
- Classic Ubuntu 26.04 VM with the new snap: no portal marker existed;
  both the deb shortcut's D-Bus `Toggle` command and `snap run myna.toggle`
  logged `ctrl: press: starting utterance` with no blocked message and no
  portal dialog.

### Rebased on main (2026-12-16)

Both PRs conflicted with main `d6bd3240`:

- #123 rebased onto main as `57c51361` (from `18fae144`). Resolved conflicts
  in `snapcraft.yaml` (kept the `desktop` and `notifications` plugs),
  `e2e-tests/core-desktop/in-vm.sh` (kept main's notification helpers and
  the branch's portal steps; dropped the old `control_activation` drop-in)
  and docs. `cargo test -p myna-desktop --lib --bin myna-desktop`,
  `cargo test -p myna-desktop --test portal`, clippy, rustfmt, shellcheck
  and `dev/i18n.sh --check` pass. Force-pushed with lease.
- #125 rebased onto main as `c6a67602` (from `dd1d2b61`). Resolved the
  generated `myna-config.pot` conflicts and refreshed the template after
  the rebase; `cargo test -p myna-config --features confined` and
  `dev/i18n.sh --check` pass. Force-pushed with lease.

Both PRs are mergeable again. Replied to quine00 on #123 and #125.

### Remaining Myna PRs rebased (2026-12-16)

#122 and #124 were still on older main bases (83 commits behind) with
failing CI runs from the previous base:

- #122 rebased onto main `d6bd3240` as `977f4b5d` (from `118a708b`).
  Server suite: 2610 passed, 19 skipped; ruff, mypy and shellcheck pass
  (the suite needs `SUDO_UID`/`SUDO_GID` and `SNAP_VERSION` unset in this
  harness; otherwise the snap-packaged `uv` and the agent scope set them
  and cause unrelated benchmarker/CLI failures). Force-pushed with lease.
- #124 rebased onto main `d6bd3240` as `c7bd8d59` (from `4f77221f`).
  Server suite: 2747 passed, 19 skipped; ruff, mypy and shellcheck pass.
  Force-pushed with lease.

Both are mergeable and their new CI runs are queued. All our open Myna PRs
are now based on main `d6bd3240`.

### PR #105 notifications gadget edge (2026-12-16)

gabelluardo noted that `myna:notifications` does not auto-connect on Core
Desktop, where `org.freedesktop.Notifications` is confined to the session
snap's `dbus-freedesktop-notifications` slot. Added
`("myna:notifications", f"{session}:dbus-freedesktop-notifications")` to
`gnome_gadget_connections()` in `build.sh` as `51a4da0`, with the comment
count updated to ten connections, and updated the PR description edge list
and validation counts.

Validated `bash -n build.sh` and the gadget patch on the real
`snaps/pc-desktop.snap` `gadget.yaml`: valid YAML, idempotent, 139
connections (138 before), including the new edge. Replied to the review
thread. `myna` latest/edge is still rev 45 (Nov 18), before the plug
landed, so fresh-image verification needs a newer edge revision containing
the notifications plug.

Also replied to quine00's earlier comment (7716587202): the three
connections it asked for (`dbus-myna-dictation-client`, `dbus-myna-hud-client`,
`myna-parakeet:polkit`) landed in `bbb9652`, are in the current PR head
`51a4da0`, and are emitted by the gadget patch validation.
