# Verify Myna dictation through the confined IBus session

## Impact / Priority

High. Speech-to-text dictation (Myna) does not deliver text to
confined GTK applications in the Core Desktop session: the IBus
daemon writes its address and socket under the snap-private home,
the GTK IBus module is not exposed at the compiled-in path, and the
image does not gadget-connect the session's IBus plugs. A user who
relies on dictation or an input method sees no text in the focused
application. Two open pull requests fix this; this issue tracks
their review, merge and end-to-end verification.

## Context

- `ubuntu-desktop-session-snap` PR #44 ("session: run one IBus
  daemon for the user session") moves the daemon to a single
  normal-session instance, writes the address file to
  `~/.config/ibus/bus` and the socket to `~/.cache/ibus`, and
  builds a GTK IBus module cache from the `gnome-46-2404`
  content provider.
- `ubuntu-core-desktop` PR #102 ("build: gadget-connect the IBus
  session integration plugs") adds the three gadget connections
  (`ibus-address`, `ibus-cache`, `gnome-46-2404`) to
  `gnome_gadget_connections` in `build.sh`.
- The session snap is installed unasserted from the
  `desktop-26-latest` rolling release; the image is assembled
  from the same release assets.

## Current state (2026-12-11)

- PR #44 is open at `3572ba0`; PR #102 is open at `dec364da13`.
- Review of #44 found: the GTK cache helper and its tests hardcode
  `x86_64-linux-gnu` although the snap builds for amd64 and arm64;
  `GTK_IM_MODULE_FILE` is published to the shared session and
  systemd user-manager environment although it points into the
  session snap's private `SNAP_USER_COMMON`; the `gnome-46-2404`
  content plug is app-scoped while the `im-ibus.so` layout is
  snap-global, so the mount ordering must be checked in a VM;
  removal of the `ibus-service` app leaves the greeter without
  D-Bus activation for `org.freedesktop.IBus`.
- No prior whisper/ASR recipe exists. The orca/whisper item in
  `20261110-thin-line-a11y-snapped-provider-spike.md` was planned
  but never executed; no model, command or transcript was
  recorded.
- Audio injection is proven: QEMU `-audiodev pipewire` with
  `intel-hda` and `hda-duplex`, and host-side `pw-record` of the
  sink monitor.
- `audio-record` is deliberately not gadget-connected (see
  `20261029-migrate-gadget-connections-to-store-gadget.md` and
  `docs/provider-snaps.md`), so whether Myna can capture audio is
  the critical unknown.

## Plan

1. Fix #44: derive the multiarch triplet for arm64; keep
   `GTK_IM_MODULE_FILE` inside the session snap's own wrappers
   and publish only the IBus address to the shared environment;
   settle the `gnome-46-2404` plug scope; add a greeter smoke
   test.
2. Verify in a VM: build the session snap, build a Core Desktop
   image with it, boot, check the gadget connections, the IBus
   address and socket, the GTK module, and the greeter.
3. End-to-end Myna test: generate synthetic speech, feed it to
   the VM audio input, launch Myna, focus a GTK window, verify
   the transcription appears; repeat after a reboot.
4. Merge #44 then #102 with rebase merges, preserving the
   submitter's commits and authorship.
5. Record findings, anomalies and evidence here; move the issue
   to done with a resolution note.

## Myna test recipe

Myna is a store snap (`latest/edge`, strict, core24), not in the
image model. It captures native PipeWire and injects text through
an IBus engine (`org.freedesktop.IBus.Myna`). Its `desktop-legacy`
plug grants it the IBus address and socket paths.

Install in the VM (store reachable):

    snap set system experimental.user-daemons=true
    snap install --edge myna
    snap install --edge myna-parakeet+model-parakeet-int8
    snap connect myna:backend myna-parakeet:provider
    snap connect myna:pipewire pipewire:pipewire

Connect the `myna-parakeet` observe plugs if they are not
auto-connected, select the engine and model, restart the server,
then reboot or re-login so the user-scope daemon starts.

Virtual microphone (the VM has no physical microphone):

    snap run pipewire.pw-loopback \
      --capture-props='media.class=Audio/Sink node.name=myna-e2e-speaker audio.position=[FL FR] node.pause-on-idle=false' \
      --playback-props='media.class=Audio/Source node.name=myna-e2e-mic audio.position=[FL FR] node.pause-on-idle=false' &
    snap run pipewire.wpctl set-default myna-e2e-mic
    snap run pipewire.pw-play --target myna-e2e-speaker phrase.wav

Target window: Myna's end-to-end GTK4 field app, or a
`gnome-terminal-server` running `cat > out.txt` as the fallback.
Toggle dictation through the `com.canonical.Myna.Dictation.Toggle`
D-Bus call, check `State` and `AudioPeak`, then assert the
transcript in the field or terminal. Repeat after a reboot.

Synthetic speech is generated with the `ffmpeg` `flite` filter;
`whisper-cli` with `ggml-base.en` provides the reference
transcript.

## Progress log

- 2026-12-11: Reconnaissance. Prior art has no executable ASR
  recipe; audio injection is proven; Myna packaging and
  `audio-record` behavior are the main unknowns. No existing
  issue covers Myna or IBus dictation.
- 2026-12-11: Fixes for #44 pushed as four commits by Chris on
  top of Gabriele's three unchanged commits: `b6bc5d1` (arm64
  triplet), `40ae367` (GTK module cache leak), `b2e5762` (wiring
  test mode), `5a3e3dd` (keep the cache out of the shell
  environment). PR head is `5a3e3dd`; host tests pass; an
  independent verifier is running.
- 2026-12-11: Host-side reference tooling checked. `ffmpeg` with
  the `flite` filter generates a 16 kHz mono WAV from text; a
  2.8 s probe phrase was generated and `whisper-cli` with
  `ggml-base.en` transcribed it exactly as "The quick brown fox
  jumps over the lazy dog." This gives the VM test a known-good
  synthetic-speech and reference-transcript pair.
- 2026-12-11: Independent verification: REQUEST CHANGES. The
  arm64 and GTK_IM_MODULE_FILE findings are confirmed; the
  content plug/layout and greeter questions are cleared. New
  gap: the session snap's private XDG dirs leak to
  shell-launched external apps (cache/config hygiene; GTK's IM
  cache itself uses GTK_IM_MODULE_FILE or the compiled-in path).
  Follow-up: unset the XDG dirs for the shell, extend the scope
  test, add CI host tests and update the stale PR body. Known
  limitation: other session-snap apps that spawn external
  children; a snapd-level XDG override is a follow-up.

## Findings and anomalies

- 2026-12-11 audit of PR #44:
  - arm64: real bug. The GTK cache helper and its tests
    hardcode `x86_64-linux-gnu`; the snap builds for amd64 and
    arm64. Derive the multiarch triplet from `SNAP_ARCH` or
    `uname -m`.
  - `GTK_IM_MODULE_FILE`: real bug. It is exported to the whole
    session and published to the systemd user manager, but the
    path is inside the session snap's private `SNAP_USER_COMMON`;
    other snaps cannot read it and GTK 3 then loses all
    loadable input-method modules. Keep the variable in the
    session snap's own wrappers (`run.sh`, `run-gnome-shell.sh`)
    and publish only `IBUS_ADDRESS_FILE` to the shared
    environment.
  - `gnome-46-2404` app-level plug versus the snap-global
    layout: not a bug. `snap-update-ns` applies content mounts
    before layout mounts, so the layout source is the real
    module. Keep the app-level reference; only the launcher
    reads the content directly.
  - `ibus-service` removal and the greeter: not a bug. GNOME
    Shell spawns its own `ibus-daemon`; the greeter runs the
    real daemon with the default address under the gdm home.
    Add a greeter smoke test if practical.
  - Client access: `desktop-legacy` already grants
    `~/.config/ibus/bus/*` read access and
    `~/.cache/ibus/dbus-*` read/write access. Myna declares
    `desktop-legacy`, as do the session's GTK text-input apps
    (`gnome-shell`, `gnome-terminal-server`,
    `gnome-control-center`, `nautilus-service`), so the bus is
    reachable without the session snap's personal-files plugs.
    The personal-files plugs are only needed by the
    `gnome-shell` app that runs the daemon and writes the
    address/socket. Apps without `desktop-legacy` are not IBus
    clients; no extra plug is needed for them.
  - CI does not run the new tests, and the arm64 job is skipped
    on pull requests. Add a host-test step and fix the
    non-executable `tests/snapcraft-ibus-wiring.sh` mode.
- 2026-12-11 independent verifier (PR #44 at `5a3e3dd`):
  - REQUEST CHANGES. The arm64 and GTK_IM_MODULE_FILE fixes
    are correct and tested; the app-level plug/layout and
    greeter questions are cleared.
  - XDG leak: the snapcraft global environment sets
    `XDG_CACHE_HOME`, `XDG_CONFIG_HOME`, `XDG_DATA_HOME` and
    `XDG_STATE_HOME` to the session snap's private
    `SNAP_USER_COMMON`; shell-launched external apps inherit
    them and cannot read or write the paths. GTK's IM module
    cache is not affected (it uses `GTK_IM_MODULE_FILE` or the
    compiled-in path), but the external apps' caches and
    config are. Fix: unset the four XDG dirs in
    `run-gnome-shell.sh` for the normal user session; the
    shell's own HOME is its `SNAP_USER_DATA`, so its dirs
    remain writable.
  - Test gap: `tests/ibus-env-scope.sh` did not set or check
    the XDG dirs; add a shell to external-app case.
  - Residual: other session-snap apps (Nautilus,
    gnome-control-center) that spawn external children can
    still pass the session snap's XDG dirs; a complete fix
    needs snapd to override the XDG dirs per target snap.
  - CI does not run the host tests; add a step to both jobs.
  - PR body is stale (old GTK export description and test
    names); update before merge.
