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

## Progress log

- 2026-12-11: Reconnaissance. Prior art has no executable ASR
  recipe; audio injection is proven; Myna packaging and
  `audio-record` behavior are the main unknowns. No existing
  issue covers Myna or IBus dictation.

## Findings and anomalies

- (to be filled in as work proceeds)
