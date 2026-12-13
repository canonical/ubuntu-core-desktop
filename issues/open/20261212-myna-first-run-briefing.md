# Myna first-run: briefing for the maintainer discussion

This is the review package for the Myna first-run work: goal,
architecture, PR map, fresh-image verification, release-owner actions
and known limits. The full history is in
`20261211-myna-first-run-ux.md`.

## The user-facing goal

Open Myna from the app grid on a fresh Ubuntu Core Desktop image and
see that the speech model is not installed. Press Download, answer a
normal polkit prompt, and the model is fetched and selected. Then press
Super+T in any application and dictate into the focused field: no
terminal, no manual snap commands, no 700 MB model in the image. The
HUD is the preferred overlay, a focus-safe pill that never takes focus
from the field being dictated into.

## Architecture in brief

- The image seeds `myna` and `myna-parakeet` on `latest/edge` without
  any model component. The app grid entry is the confined Settings app;
  the HUD is a hidden launcher started by the shell extension.
- The parakeet server owns its own components: on request it runs
  `snapctl install +model-parakeet-int8`, tracks the model states,
  retries, and never installs from a hook or at boot.
- The confined Settings app (`myna.settings`) calls the provider RPC
  (`models.list/status/install/remove`) over the existing
  `inference-provider` socket; it has no `pkexec`, `snap` or snapd REST.
- Polkit authorises install/remove: the server reads the caller's peer
  credentials and calls polkitd for `com.canonical.myna.install-model`,
  and the snap's `polkit` plug makes snapd install the action policy.
- The session snap builds and enables `myna-shell@canonical.com` from a
  pinned canonical/myna commit, because Mutter has no layer-shell and
  the HUD must be adopted by the shell as a focus-safe overlay. The
  same session snap makes GNOME Shell the session polkit agent.
- The daemon owns the shortcut via the GlobalShortcuts portal (preferred
  `<Super>t`), so there is no dconf or `custom0` binding.
- No base-image broker: it would fork core26 and need new snapd/D-Bus
  policy; the backend-owned component plus polkit is the upstreamable
  path.

## PR map

| PR | What it changes | Why | Status / dependency |
|---|---|---|---|
| `canonical/myna#122` | Parakeet hook fix, HUD app + icon, `myna.status` session bus, e2e harness | Stop the seed hook downloading the model; make the HUD and status usable in the session | Open, mergeable, head `f9cad9e1`. Hook fix is the seed prerequisite. Adds no visible app-grid entry: the grid entry is #125's Settings, the hidden HUD entry is #126's `hud.desktop`. e2e matrix red (pre-existing). |
| `canonical/myna#123` | GlobalShortcuts portal, daemon shortcut ownership, e2e harness fixes | The daemon registers Super+T itself; no manual shortcut setup | Open, mergeable, head `805c1c2d` (rebased). Supervises `Session.Closed` and portal owner loss. e2e matrix red (pre-existing); the build jobs fail only at the store upload queue. |
| `canonical/myna#124` | Provider model RPC, polkit authorisation, no-model server startup, polkit reply fix | Let the backend install/remove its own components on request, with a real prompt | Open, mergeable, head `e0ec8135`. Review fix: state file outside the writable share with `O_EXCL|O_NOFOLLOW` writes, `provider.env` hardened, disconnect during authorization. Build jobs fail only at the store upload queue; the `polkit` plug may need store review. Contract doc is the dependency for #125. |
| `canonical/myna#125` | Confined Settings app, model card, `settings.desktop`, `ModelAbsent` for the HUD | Give the user a GUI to see and install the model | Open, mergeable, head `ffc1427a`; depends on #124's contract. Review fixes: 130 s auth budget, single-flight operations, waker drop, distinct installing/removing/poll states, `ModelAbsent` from `model_not_installed`; non-e2e CI green. |
| `canonical/myna#126` | Extension starts the renderer through snapd's privileged desktop launcher; hidden `hud.desktop` | `snap run` from the confined shell dies on the inherited seccomp filter | Open, mergeable, head `dcae2a1e`. Disabling the extension quits the privileged HUD; the launch-guard reuse race is fixed. e2e matrix red; build jobs fail only at the store upload queue. Paired with #46, which pins `dcae2a1e`. |
| `canonical/ubuntu-desktop-session-snap#46` | Ship/enable the `myna-shell` extension, make the shell the polkit agent, add the dictation- and HUD-client plugs | No layer-shell; the HUD needs a host; auth needs an agent | **Merged** into `desktop/26` as `56c120d1`. Pins #126 `dcae2a1e`; the seeder fails closed when `disabled-extensions` cannot be read. The image consumes the session snap from the repo's `desktop-26-latest` release artifact. |
| `canonical/ubuntu-desktop-session-snap#47` | Pin `XDG_CURRENT_DESKTOP=ubuntu:GNOME` for the portal frontend | The frontend can be activated before `gnome-session` publishes the desktop value and lock in `gtk.portal` (no `GlobalShortcuts`) | **Merged** into `desktop/26` as `955f50d3` (rebased onto #46); six reboots verified. The `desktop-26-latest` artifact now includes both. |
| `canonical/ubuntu-core-desktop#105` | Seeds `myna` + `myna-parakeet`, six gadget connections, no model | Make Myna present on a fresh image without the model | Draft. The boot gate fails at the 30-minute seed timeout because store edge parakeet rev 30 downloads the model in its hook. Blocked on the parakeet release; three more connections are needed after the session release (polkit, dictation client, HUD client). |

## Verification evidence

A fresh image and a fresh VM overlay were built from the merged tree
(local integration branch merging #122, #123, #124, #125, #126 and
#46's pinned extension) and acceptance was run with no workarounds of
any kind. The final local commit that dropped the duplicate visible
desktop entry is now redundant because #122 itself adds no visible
entry. Tests: server 2492 passed, confined `myna-config` 38 suites,
shellcheck and extension GJS clean.

Step sequence:

1. First boot seeded cleanly (~100 s). `myna`/`myna-parakeet` at x1, no
   model component, all three parakeet components `available`; the
   parakeet server starts with no model and serves the RPC. All eight
   gadget edges are present, including `myna-parakeet:polkit` and
   `ubuntu-desktop-session:dbus-myna-dictation-client` ->
   `myna:dictation`; `pkaction` shows the install action as
   `auth_admin`.
2. The app grid has one Myna entry (`run2-10-appgrid.png`); Settings
   opens with the model card first, "Speech model not installed"
   (`run2-11-settings.png`).
3. Download produces the real in-session GUI polkit dialog
   (`run2-12-polkit-dialog.png`); authenticating (`run2-13-polkit-typed.png`)
   runs the GNOME Shell agent helper. The real `snapctl install` then
   returns `unasserted_snap` and the card shows the error with Retry
   (`run2-14-unasserted.png`).
4. Installing the local `.comp` (the simulated store transport) flips
   the card to "Parakeet TDT 0.6B v3 (int8) · 812 MB on disk"
   (`run2-15-ready.png`).
5. With App Center's search field focused (`run2-20-appcenter-field.png`),
   Super+T starts dictation. The extension launches the HUD through the
   privileged desktop launcher and adopts it; the "Listening" pill
   renders (`run2-26-dictation-pill.png`, `run2-21-pill-focus.png`).
   Typing while the pill is up lands in the field
   (`run2-25-typed-pill-silent.png`), and the committed transcript
   follows in the same field (`run2-logs/history.jsonl`,
   `outcome: typed`).
6. Reboot: component installed, shortcut binding and extension survive,
   dictation works with no prompts (`run2-30-reboot-desktop.png`,
   `run2-40-settings-ready.png`).
7. Backend down gives "The speech model is not running" plus Retry
   (`run2-41b-backend-down.png`); restarting the service returns to
   ready (`run2-42-backend-restored.png`).

Real versus simulated: everything is real except the store component
transport. The image, gadget connections, seeding, Settings app,
provider RPC, polkitd check with the in-session agent and password
dialog, `snapctl install` and its `unasserted_snap` rejection, int8
transcription, IBus typing, the focus-safe privileged-launcher HUD,
backend-down/Retry and reboot persistence all ran for real. A local
729 MB `.comp` installed with `snap install --dangerous` stood in for
the store download; separately, on the asserted store parakeet (rev 30)
`snapctl install +model-parakeet-int8` outside hooks was verified with a
real 729 MB download (~15 s). The virtual microphone and the history
keyfile are test harness settings, not product workarounds.

The run found and fixed four real bugs, which is evidence that the
verification was not a walkthrough:

- `server.sh` required an active model before starting; fixed in #124
  `58e2770e`, with a regression test on the real startup path.
- `polkit.py` unpacked jeepney's reply without the one-tuple wrapper, so
  every authorisation failed; fixed in #124 with real-shape tests.
- The extension's `snap run myna.hud` died in the confined shell
  (`cannot join mount namespace of pid 1`); #126 `9fb19d6` uses the
  privileged desktop launcher and hidden `hud.desktop`.
- The session shell was not registered as the polkit agent; #46
  `685d9b2` adds the app-level plug reference and pins the HUD commit.

An independent maintainer review then endorsed #122 and required
revisions to the rest. The blocking findings were fixed: the #124
state file is outside the writable provider share with atomic
`O_EXCL|O_NOFOLLOW` writes; #125 got a 130 s authorization budget,
single-flight operations, a cancellation-waker drop, distinct
installing/removing/poll states, and the real `model_not_installed`
mapping; #126 quits the privileged HUD on disable and fixes the reuse
race; #123 supervises `Session.Closed` and portal owner loss; #46
fails closed when `disabled-extensions` cannot be read.

A fixed-head re-run (run 3, fresh image and VM, no workarounds)
repeated the acceptance and additionally verified: a >10 s pause
before authenticating the polkit dialog, the state file at
`$SNAP_COMMON/model-state.json` (0600, outside the share), disabling
the extension quits the renderer in 0.182 s, and re-enabling
relaunches it. The one intermittent portal startup race from that run
is fixed in session PR #47 (`b02f2b5d`): the frontend can be
activated before `gnome-session` publishes `XDG_CURRENT_DESKTOP`, so
it locked in `gtk.portal`; pinning `ubuntu:GNOME` in the portal app
environment selects the GNOME backend on every boot. Six reboots
verified, with the daemon binding ~6-8 s after start and no portal
restart. The persisted `model-state.json` still keeps the old
`unasserted_snap` error after the out-of-band install while the live
card is ready (cosmetic).

## What is needed from the release owner

1. Review and merge the Myna PRs, in this order: #124 (contract),
   #122/#123 (rebase one; same `snapcraft.yaml`), #125 (its CI fixups
   are in), #126. Session #46 and #47 are already merged.
2. Release `myna` and `myna-parakeet` edge revisions from the merged
   branches. The myna revision must include #122/#123/#125/#126 (hidden
   `hud.desktop`, Settings, portal); store rev 45's HUD exits against
   the pinned extension. The parakeet revision must include #122's hook
   fix and #124 (no hook install, no-model startup, RPC and polkit).
   #105's boot gate times out because edge parakeet rev 30 downloads
   the 812 MB model while seeding.
3. Clear or reject the pending store upload queue that is blocking the
   branch channels (the "Waiting for previous upload(s) to complete
   their review process" failure), or confirm whether the new `polkit`
   plug needs a manual review. The `latest/edge/model-first-run`
   channel exists but is stale (rev 95, before the RPC/polkit).
4. The session artifact now includes #46/#47; after the parakeet release,
   add the three final gadget connections to #105:
   `ubuntu-desktop-session:dbus-myna-dictation-client` -> `myna:dictation`,
   `ubuntu-desktop-session:dbus-myna-hud-client` -> `myna:hud`, and
   `myna-parakeet:polkit` -> `system:polkit`. Then re-run #105's checks.
5. The snapd notification follow-up (`desktop.go` peer rules) is still
   needed for the daemon's notification fallback, but it does not block
   dictation: the extension's registration suppresses the fallback
   while the HUD runs.

## Model strategy decision (2026-12-13)

The quality target is the Android Cloud dictation experience most
users get by default, delivered locally. That bar cannot be met by a
70-100 MB model, so the product ships larger models (650 MB - 1.5 GB)
downloaded on demand, not baked into the image.

- Seed the Myna client and one engine runtime; the model is a snap
  component of the inference backend, downloaded on first activation,
  matched to the user's locale and hardware, and kept on the data
  partition across OS refreshes. A baked model costs roughly twice its
  size (seed + data) and is a language bet.
- First-run setup: dictation language (default system), shortcut
  through the GlobalShortcuts portal, engine/model choice with size,
  download with progress/polkit. After login, not in the pre-login
  wizard; the wizard passes the system language and hands off.
- Matrix: Parakeet v3 int8 (812 MB/~700 MB) for its 25 European
  languages; Whisper/language-specific engines outside them; Nemotron
  for GPU/NPU; FunASR/SenseVoice for CJK; IndicConformer for Indic;
  Whisper large-v3-turbo as the broad fallback. Generate it from the
  backend snaps' model metadata.
- English-specific Parakeet: evaluate the English-only variant against
  the multilingual v3 on the Myna English corpus; if it wins, use it
  for English locales (a core market) and keep the v3 for the other 24
  languages.
- Starter exception: if "dictation works on first boot" is a hard
  requirement, a baked Whisper base (150 MB, ~300 MB total) is the
  minimal exception; the large models are still downloaded.
- The acoustic model gets into Android's class on clean read speech;
  the context/formatting/correction layer remains Myna product work.

## Audio series status (2026-12-13)

The host-runtime audio series (snapd#47, pipewire#14, core-base#96,
session#43 + the host PIPEWIRE_RUNTIME_DIR fix, a11y#2) is merged into
local desktop/26 branches and verified on a local image: real sockets
in /run/user/1000, the session's audio clients connected, dictation
and the HUD working. The image repo also has the a11y build fix and
the /etc/environment.d host runtime dir fix. Not pushed yet; the
human pass and the coordinated push/release remain.

## Known limits and open questions

- Polkit uses `auth_admin`, so the admin password is required on every
  model install and remove; decide whether to keep that or use
  `auth_admin_keep`/`allow_active=yes` for a desktop user.
- `snapctl` exposes no download percentage, so the card shows an
  indeterminate "downloading ~700 MB" state. An upstream snapd request
  for change progress is filed.
- The model is 812 MB int8 on disk / 1.36 GB fp32; the int8 component
  download is 729 MB. Only int8 is offered for now; the GPU stack is a
  later opt-in.
- A sideloaded snap cannot fetch store components (`unasserted_snap`),
  which is why the demo simulates that transport; an asserted install
  outside hooks is proven, leaving only the store release.
- The e2e matrix fails on main's head too, so those red checks are
  pre-existing; #125's non-e2e checks are green at `ffc1427a`.
- The persisted model state can keep a stale `unasserted_snap` error
  after an out-of-band component install while the live card is ready
  (cosmetic).
- Notifications from `snap.myna.*` remain AppArmor-denied until the
  snapd `desktop.go` fix; the HUD path works without them.
- The session PR pins a moving project; the image's myna snap must be
  built from #126 or newer for `myna_hud.desktop` to exist.

## How to see it

The test VM (fresh image, no workarounds) is still running. Its IP,
VNC port and serial socket are machine-local; the manager can provide
access.

The local evidence directory has `README.md` (the run report), the
`run2-*.png` screenshots named above, `run2-logs/` (seed/connections,
polkit/server, unasserted install, HUD/focus, `history.jsonl`, state and
journals) and the `harness2/` build/VM scripts.
