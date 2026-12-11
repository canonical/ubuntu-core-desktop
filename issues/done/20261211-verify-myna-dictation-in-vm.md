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
- 2026-12-11: Image-side #102 cherry-picked onto current
  `desktop/26` cleanly (author and message preserved); the local
  build branch is ready for the VM image.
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
    config are. The review tried unsetting the four XDG dirs in
    `run-gnome-shell.sh`, but the shell's HOME is
    `$SNAP_REAL_HOME`, not `SNAP_USER_DATA`; the shell's own
    caches and config were denied, so that change was reverted.
    The pre-existing leak is tracked separately in
    `20261211-xdg-dirs-leak-to-external-snaps.md`.
  - Test gap: `tests/ibus-env-scope.sh` did not set or check
    the XDG dirs; add a shell to external-app case.
  - Residual: other session-snap apps (Nautilus,
    gnome-control-center) that spawn external children can
    still pass the session snap's XDG dirs; a complete fix
    needs snapd to override the XDG dirs per target snap.
  - CI does not run the host tests; add a step to both jobs.
  - PR body is stale (old GTK export description and test
    names); update before merge.

## VM build and verification evidence (2026-12-11)

Subagent run for PR #44 head `a264b58` and the image-side #102
cherry-pick. No PR was merged or pushed; no commit was rewritten.

### Builds

Session snap, detached worktree at `$SCRATCH/build-44` (`a264b58`):

    snapcraft pack --verbose
    # -> ubuntu-desktop-session_20261211+gita264b58_amd64.snap
    # size 2572288 bytes
    # sha256 70d564c15cf6a66f1cdfc93b56c3e3ccd876ba48b40e0041b250ae3037d70b92

A `.craft-version` containing `a264b58` was written to the worktree
because a git worktree's `.git` file dangles inside the LXD build
instance. The first `snapcraft pack` failed in the `environment-broker`
part: the snapcraft LXD profile exports
`GOPROXY=http://10.178.189.1:3142/go,direct` and `HTTP_PROXY` pointing
at the host pkgproxy, whose Go handler loops back to itself and returns
403 ("cannot connect to this machine on behalf of a client"). The
scratch worktree only was given a part-level
`build-environment: - GOPROXY: https://proxy.golang.org,direct`; the
rebuilt snap payload is unaffected (no GOPROXY in its `meta/snap.yaml`).
This workaround is not part of the PR and must not be committed. The
`snapcraft-ubuntu-desktop-session-amd64-14300414` LXD container was
deleted after packing.

Image, `$SCRATCH/ucd-desktop` on `myna-build` (`f4d1487`):

    ./build.sh --desktop gnome \
      --model-account-key /home/chrb/git/ubuntu-core-desktop/ci/account-key.assert \
      --model /home/chrb/git/ubuntu-core-desktop/ci/ubuntu-core-desktop-26-amd64-dangerous.model \
      --snaps-dir /home/chrb/git/ubuntu-core-desktop/snaps \
      --snap "$SCRATCH/build-44/ubuntu-desktop-session_20261211+gita264b58_amd64.snap" \
      --build-dir /var/tmp/opencode/myna-build/build \
      --user ucd --password ubuntu --autologin \
      --root-password ubuntu \
      --ssh-authorized-keys /home/chrb/git/ubuntu-core-desktop/dev/authorized_keys \
      --ssh-host-key "$SCRATCH/myna-vm/ssh_host_ed25519_key"

- Build dir: `/var/tmp/opencode/myna-build/build` (outside the RAM
  lease; the image is 21.5 GB apparent, 2.3 GB allocated).
- Image: `/var/tmp/opencode/myna-build/build/pc.img`
- sha256: `3c8fd2a9072171cce8a5a7cc69628bab4922c0f9b03a6becb2b4d9e975b95bd3`
- 13 cached snaps reused from the main repo cache, 0 downloaded; the
  fixed session snap overrode the cached one via `--snap`.
- The built gadget's `meta/gadget.yaml` contains the three expected
  connections: `ubuntu-desktop-session:ibus-address` ->
  `snapd:personal-files`, `:ibus-cache` -> `snapd:personal-files`, and
  `:gnome-46-2404` -> `gnome-46-2404:gnome-46-2404`.
- Build note: `geoclue` and `ubuntu-desktop-a11y` local snaps matched
  store revisions by digest; `build.sh` rewrote those two to stay
  unasserted, as designed. The session snap was not affected.

### VM and boot

QEMU: 8 GiB / 4 vCPU, KVM, `-bios /usr/share/ovmf/OVMF.fd`, one
qcow2 overlay in RAM (`$SCRATCH/myna-vm/overlay.qcow2`, 2.7 GB after
boot) over the read-only image, `cache=unsafe`, user networking with
`hostfwd tcp:127.0.0.1:2222-:22`, MAC `52:54:00:5a:03:03` (free at
launch; two other qemus held `...:03:01` and `...:03:02`), VNC
`127.0.0.1:5909`, QMP and serial unix sockets under
`$SCRATCH/myna-vm/`.

- SSH: `ssh -p 2222 root@127.0.0.1` (the host `~/.ssh/id_ed25519`
  matches the baked `authorized_keys`); root password `ubuntu`.
- Serial: `nc -U $SCRATCH/myna-vm/serial.sock`, getty prompt
  `core-desktop login:`; root/`ubuntu` login verified, `uname -r` =
  `7.0.0-44-generic`, then logged out.
- The image booted through first-boot seeding and autologin; the
  desktop session came up with GNOME Shell 50 and the session snap at
  version `20261211+gita264b58`, revision `x1`.
- QEMU HMP `screendump ... -f png` returns "no surface" with this
  `-display egl-headless,gl=on` + virtio-vga-gl + VNC combination.
  Screenshots were taken as PNG through VNC (`vncdotool capture`); no
  PPM was used.

### IBus/session checks

Gadget connections (post-reboot):

    $ snap connections ubuntu-desktop-session | grep -E 'ibus|gnome-46'
    content[gnome-46-2404]  ubuntu-desktop-session:gnome-46-2404  gnome-46-2404:gnome-46-2404  gadget
    personal-files  ubuntu-desktop-session:ibus-address  :personal-files  gadget
    personal-files  ubuntu-desktop-session:ibus-cache    :personal-files  gadget

(`ubuntu-desktop-session:desktop-legacy` is also a gadget connection,
so confined GTK clients keep the IBus address/socket grants.)

Daemon and address:

    $ pgrep -a ibus-daemon
    3642 /snap/ubuntu-desktop-session/x1/gnome/usr/bin/ibus-daemon \
      --cache=refresh \
      --address=unix:path=/home/ucd/.cache/ibus/dbus-b8ec3a89-ca96-4e98-ace2-8acd0f2c709d \
      --panel disable

    $ cat /home/ucd/.config/ibus/bus/ubuntu-desktop-session
    IBUS_ADDRESS=unix:path=/home/ucd/.cache/ibus/dbus-b8ec3a89-ca96-4e98-ace2-8acd0f2c709d,guid=fdb3fae841e6fe084f902ff46b1c480c
    IBUS_DAEMON_PID=3642

    $ ls -l /home/ucd/.cache/ibus/
    srwxrwxr-x 1 ucd ucd 0 ... dbus-71ede451-9261-410a-ba9e-3dd2a43760ba
    srwxrwxr-x 1 ucd ucd 0 ... dbus-b8ec3a89-ca96-4e98-ace2-8acd0f2c709d

The first socket is stale from the pre-reboot boot; see anomalies.

User manager environment (as `ucd`):

    IBUS_ADDRESS_FILE=/home/ucd/.config/ibus/bus/ubuntu-desktop-session

There is no `GTK_IM_MODULE_FILE` (or `GTK_IM_MODULE`) in
`systemctl --user show-environment`, as intended.

GTK module layout and cache:

    # inside: snap run --shell ubuntu-desktop-session -c ...
    -rw-r--r-- 1 root root 39016 ... /usr/lib/x86_64-linux-gnu/gtk-3.0/3.0.0/immodules/im-ibus.so
    437adf4f38b355d8bfe2df7271d1edb61bd6cad77d72fb1782251184f3ce4a66  .../im-ibus.so
    437adf4f38b355d8bfe2df7271d1edb61bd6cad77d72fb1782251184f3ce4a66  $SNAP/gnome-46-2404/usr/lib/x86_64-linux-gnu/gtk-3.0/3.0.0/immodules/im-ibus.so

`gtk-query-immodules-3.0` registers the module:

    "/usr/lib/x86_64-linux-gnu/gtk-3.0/3.0.0/immodules/im-ibus.so"
    "ibus" "IBus (Intelligent Input Bus)" "ibus" "" "ja:ko:zh:*"

The squashfs contains a 0-byte placeholder at
`gnome-46-2404/.../im-ibus.so` (the content target path), but the
runtime content mount supplies the real 39016-byte module there; the
layout target is the real module, not the placeholder. The in-snap
`tests/gtk-ibus-module.sh` passes:
`PASS: GTK registered the confined IBus input module`.

Session GTK app: the D-Bus-activated `gnome-terminal-server` ran as
`ucd` with

    GTK_IM_MODULE=ibus
    GTK_IM_MODULE_FILE=/home/ucd/snap/ubuntu-desktop-session/common/.cache/gtk-3.0/3.0.0/immodules.cache
    IBUS_ADDRESS_FILE=/home/ucd/.config/ibus/bus/ubuntu-desktop-session

and the cache file (345 bytes) contains the `im-ibus.so` line. A
`run.sh /usr/bin/env` probe as `ucd` gives the same
`GTK_IM_MODULE=ibus` and cache path, so session-snap GTK apps do get
the confined module.

### Shell XDG finding (regression)

`run-gnome-shell.sh` unsets the four XDG dirs in the normal-user
branch, but the snap-wide environment sets `HOME=$SNAP_REAL_HOME`, so
the shell's home is `/home/ucd`, not `SNAP_USER_DATA` as the review
assumed. `/proc/3199/environ` has `HOME=/home/ucd` and
`IBUS_ADDRESS_FILE=/home/ucd/.config/ibus/bus/ubuntu-desktop-session`
but no `XDG_CACHE_HOME`, `XDG_CONFIG_HOME`, `XDG_DATA_HOME` or
`XDG_STATE_HOME`. The shell then tries to use the real home's hidden
dirs, which the `gnome-shell` AppArmor profile denies:

    gnome-shell[...]: Gio.IOErrorEnum: Error creating directory
      /home/ucd/.local/share/gnome-shell: Permission denied
    gnome-content-launch[...]: Fontconfig error: No writable cache directories
      /var/cache/fontconfig
      /home/ucd/.cache/fontconfig
      /home/ucd/.fontconfig
    gnome-shell[...]: can't init metadata tree
      /home/ucd/.local/share/gvfs-metadata/root: open: Permission denied

The first boot logged 111 AppArmor denials for the `gnome-shell`
profile, including `.cache/fontconfig`, `.fontconfig`,
`.local/share/gnome-shell`, `.config/pulse` and
`.local/share/gvfs-metadata/root`. The session still works (desktop,
dock and shell UI are usable), but its caches/config are not writable.
This was a real regression from `3e3e76d`: the shell needs writable
XDG dirs (for example its `SNAP_USER_DATA`/`SNAP_USER_COMMON`) and a
way to clear them only for child apps, or the denied paths need
`personal-files` grants. The change was reverted; the pre-existing
external-child leak is tracked in
`20261211-xdg-dirs-leak-to-external-snaps.md`. The greeter branch
keeps the snap-private XDG dirs and does not show these
fontconfig/denial messages.

### Greeter smoke test

Autologin was temporarily disabled (`/etc/gdm3/custom.conf`,
`AutomaticLoginEnable = false`), GDM restarted, and the live greeter
inspected, then autologin was restored and the VM rebooted.

- Greeter session: `gdm-greeter` (uid 60578), GNOME Shell
  `--mode=gdm --no-x11` from the session snap.
- Its own `ibus-daemon` (pid 25110) ran from
  `/snap/ubuntu-desktop-session/x1/gnome/usr/bin/ibus-daemon` with the
  standard per-display address file
  `/run/gdm3/home/gdm-greeter/snap/ubuntu-desktop-session/common/.config/ibus/bus/<machine-id>-unix-wayland-0`
  and socket under the matching `common/.cache/ibus/`.
- `ibus list-engine` works; `ibus engine` reports "No engine is set".
  The greeter shell also logs the `_setEngine` `Gio.IOErrorEnum:
  Timeout was reached` (same missing engine-simple issue below).
- The greeter's own cache/config writes are fine (it keeps the
  snap-private XDG dirs); no fontconfig denial in its branch.
- After restoring autologin and rebooting, the `ucd` autologin session
  came back with a fresh daemon (pid 3642) and address/socket.

### Anomalies / blockers found

1. **Default xkb IBus engine cannot start (likely blocker).** The
   `gnome-desktop-runtime` content provides
   `$SNAP/gnome/usr/libexec/ibus-engine-simple` (14712 bytes,
   executable), and `simple.xml` names the absolute exec path
   `/usr/libexec/ibus-engine-simple`, but the session snap's layout
   only binds `ibus-dconf` and `ibus-extension-gtk3` into
   `/usr/libexec`. The engine binary is therefore absent at the path
   the daemon executes. `ibus list-engine` lists the xkb engines, but
   `ibus engine xkb:us::eng` hangs (15 s timeout), GNOME Shell's
   `_setEngine` times out, and the daemon has no global engine. This
   also blocks the greeter's input-source activation. Add a layout
   bind for `ibus-engine-simple` (the other component execs are only
   needed if the panel is enabled).
2. **`ibus-portal-service` fails in the user session.** It restarted
   five times and failed with `Unable to locate the IBus address for
   display wayland-0`. `run-ibus-portal.sh` looks for the standard
   per-display file (`${XDG_CONFIG_HOME:-$HOME/.config}/ibus/bus/
   ${machine-id}-unix-${display}`), but the user-session daemon writes
   the flat `ubuntu-desktop-session` file and publishes only
   `IBUS_ADDRESS_FILE`; the portal script does not read it. The
   greeter uses the standard file, so this is user-session-specific.
3. **Shell XDG regression** (see above): real-home cache/config writes
   are AppArmor-denied after `3e3e76d`.
4. **Stale IBus sockets accumulate.** The daemon uses a new random
   socket name per start; after one reboot `~/.cache/ibus/` contained
   both the old and the new socket. Collision avoidance works, but
   nothing removes the stale socket.
5. Minor/pre-existing-looking noise: `libpxbackend-1.0.so` is missing,
   so `libgiolibproxy.so` fails to load in several session apps and
   the `ibus` CLI; `snap-store` has a bad
   `ubuntu-drivers-observe` plug warning; the dangerous-model
   `Initialize device` snap change reports "cannot deliver device
   serial request" (expected without a serial authority). None of
   these blocked the checks above.

### State left for the Myna end-to-end agent

- VM running: QEMU pid in `$SCRATCH/myna-vm/qemu.pid`; overlay
  `$SCRATCH/myna-vm/overlay.qcow2` (RAM, 2.7 GB); base image
  `/var/tmp/opencode/myna-build/build/pc.img` (read-only backing).
- SSH: `ssh -p 2222 root@127.0.0.1`; user `ucd` / `ubuntu`
  (autologin), root password `ubuntu`.
- VNC: `127.0.0.1:5909`; serial:
  `$SCRATCH/myna-vm/serial.sock`; QMP:
  `$SCRATCH/myna-vm/qmp.sock`.
- Scratch usage was 9.2 GB of the 10 GB RAM lease after the boot
  (overlay 2.7 GB); the Myna installs should be watched against that
  headroom.
- The session snap's `ibus-daemon` and GNOME Shell are running; the
  default xkb engine is not set (anomaly 1), so engine selection must
  be checked explicitly during the Myna test.

## End-to-end Myna verification (2026-12-11, session snap 34dfa1e)

Subagent run for PR #44 head `34dfa1e` (the engine and portal fixes plus
the XDG revert) on the image built from the old head `a264b58` and
image-side #102. No PR was merged or pushed; no commit was rewritten.
The new session snap was installed as revision `x2`; Myna 0.3.3
(edge, rev 45) and myna-parakeet 0.3.3 (edge, rev 30) with the int8
model component were installed from the store. Synthetic speech was
transcribed into a confined GTK terminal after the install and again
after a reboot.

### Session snap build and install

Worktree `$SCRATCH/build-44` (detached at `34dfa1e`; the old
`build-44` worktree pointed at a deleted `review-44` repository and
was recreated). The scratch-only part-level
`GOPROXY=https://proxy.golang.org,direct` workaround was applied to
`environment-broker` again; it is not in the payload (`meta/snap.yaml`
has no GOPROXY) and was not committed.

    snapcraft pack --verbose
    # -> ubuntu-desktop-session_20261211+git34dfa1e_amd64.snap
    # size 2572288
    # sha256 32f48de25ee13f7587945d2c3cd51cfaad5b7583e9d1bf0f4ffeda2af48d49a9

The `snapcraft-ubuntu-desktop-session-amd64-14357533` LXD container
was deleted after packing.

Installing over the running session failed: `snap install` refuses
while the snap's apps run, stopping GDM left the user session alive,
and stopping `user@1000` broke snapd's session agent ("connection
refused" on `/run/user/1000/snapd-session-agent.socket`). The install
was done from a multi-user boot:

    systemctl set-default multi-user.target
    systemctl reboot
    snap install --dangerous ubuntu-desktop-session_20261211+git34dfa1e_amd64.snap
    # -> revision x2, version 20261211+git34dfa1e
    systemctl set-default graphical.target
    systemctl reboot

After the reboot the desktop autologged in as `ucd` on x2 and the
gadget connections were unchanged:

    $ snap connections ubuntu-desktop-session | grep -E 'ibus|gnome-46|desktop-legacy'
    content[gnome-46-2404]  ubuntu-desktop-session:gnome-46-2404  gnome-46-2404:gnome-46-2404  gadget
    desktop-legacy          ubuntu-desktop-session:desktop-legacy  :desktop-legacy  gadget
    personal-files          ubuntu-desktop-session:ibus-address   :personal-files  gadget
    personal-files          ubuntu-desktop-session:ibus-cache     :personal-files  gadget

### Engine fix (bb9b33e)

    $ ls -l /usr/libexec/ibus-engine-simple      # inside the snap
    -rwxr-xr-x 1 root root 14712 Oct 15 10:09 /usr/libexec/ibus-engine-simple
    $ sha256sum /usr/libexec/ibus-engine-simple
    d28c2bd4e190b5e52daf29e5c5d2780c6970835cec92564a5bc19698ced02a23

`ibus list-engine` returns the full engine list. `ibus engine
xkb:us::eng` exits 1 because the CLI's `setxkbmap` helper cannot open
an X display on Wayland, but the engine is set and reads back:

    $ ibus engine xkb:us::eng
    IBUS-WARNING: main.vala:541: Execute setxkbmap failed: Cannot open display "default display"
    exit=1
    $ ibus engine
    xkb:us::eng

No `_setEngine` timeout and no "Timeout was reached" line in the
journal (`grep -c _setEngine` = 0). During dictation the global
engine became `myna-stt`; after the utterance Myna restored
`xkb:us::eng`.

### Portal fix (cf2bb1b)

    $ systemctl --user status snap.ubuntu-desktop-session.ibus-portal-service.service
    Active: active (running) ...
    Main PID: 4561 (ibus-portal)

The journal has zero "Unable to locate the IBus address" lines. The
service was D-Bus activated by the daemon
(`org.freedesktop.portal.IBus`) and stayed running across the reboot.
`desktop-legacy` remains a gadget connection.

### XDG revert (34dfa1e)

The shell environment again has the session snap's private dirs:

    /proc/3747/environ:
    HOME=/home/ucd
    XDG_CACHE_HOME=/home/ucd/snap/ubuntu-desktop-session/common/.cache
    XDG_CONFIG_HOME=/home/ucd/snap/ubuntu-desktop-session/common/.config
    XDG_DATA_HOME=/home/ucd/snap/ubuntu-desktop-session/common/.local/share
    XDG_STATE_HOME=/home/ucd/snap/ubuntu-desktop-session/common/.local/state
    XDG_RUNTIME_DIR=/run/user/1000/snap.ubuntu-desktop-session
    IBUS_ADDRESS_FILE=/home/ucd/.config/ibus/bus/ubuntu-desktop-session

No AppArmor denials for `.cache/fontconfig`, `.fontconfig`,
`.local/share/gnome-shell` or `.local/share/gvfs-metadata` this boot
(grep empty). The shell's caches are writable: `fontconfig`,
`gstreamer-1.0`, `gtk-3.0`, `ibus`, `mesa_shader_cache` and
`tracker3` exist under `common/.cache` and were written by the shell.
The known external-child leak remains: children launched by the
terminal server inherit the snap-private XDG dirs (the `cat`/`dd`
targets have `XDG_RUNTIME_DIR=/run/user/1000/snap.ubuntu-desktop-session`
and `GTK_IM_MODULE_FILE` under the session snap's common dir); this
is the separate `20261211-xdg-dirs-leak-to-external-snaps.md` issue.

### GTK module and cache

    -rw-r--r-- 1 root root 39016 ... /usr/lib/x86_64-linux-gnu/gtk-3.0/3.0.0/immodules/im-ibus.so
    437adf4f38b355d8bfe2df7271d1edb61bd6cad77d72fb1782251184f3ce4a66  .../im-ibus.so

`gtk-query-immodules-3.0` from the gnome-46-2404 content registers
the module; the 345-byte cache in
`$SNAP_USER_COMMON/.cache/gtk-3.0/3.0.0/immodules.cache` contains the
`im-ibus.so` line. The terminal server process has
`GTK_IM_MODULE=ibus` and `GTK_IM_MODULE_FILE` pointing at that cache;
the shared user environment has only `IBUS_ADDRESS_FILE` (no
`GTK_IM_MODULE_FILE`), as intended.

### Myna install

    snap set system experimental.user-daemons=true
    snap install --edge myna                       # 0.3.3, rev 45
    snap install --edge myna-parakeet+model-parakeet-int8
                                                   # 0.3.3, rev 30, component 1/3
    snap connect myna:backend myna-parakeet:provider   # already connected
    snap connect myna:pipewire pipewire:pipewire       # already connected
    # hardware-observe/system-observe on myna-parakeet already connected

Engine and model:

    snap run myna-parakeet.parakeet use-engine --auto --assume-yes --no-restart
    # cpu compatible, nvidia-gpu not compatible; selected cpu
    snap run myna-parakeet.parakeet use-model parakeet-tdt-0.6b-v3 --assume-yes
    # 812M on disk, selected

After a reboot the user-scope daemon starts automatically:

    systemctl --user status snap.myna.myna.service
    Active: active (running) ... Main PID: 2555 (myna-desktop)
    dbus: acquired com.canonical.Myna.Dictation

`snap services myna-parakeet` is active; the server logs
`serving adapter=parakeet candidate=model-parakeet-int8/onnxruntime-cpu/chunked-commit`.

### Audio path and the PipeWire runtime-dir gap

The VM has no sound card; a PipeWire loopback provides the speaker
and microphone:

    snap run pipewire.pw-loopback \
      --capture-props='media.class=Audio/Sink node.name=myna-e2e-speaker ...' \
      --playback-props='media.class=Audio/Source node.name=myna-e2e-mic ...' &
    snap run pipewire.wpctl set-default myna-e2e-mic

`wpctl status` shows `myna-e2e-mic` (Audio/Source, default) and
`myna-e2e-speaker` (Audio/Sink).

The first attempt failed: the daemon reported "Microphone unavailable
(audio device unavailable: cannot connect to PipeWire: Creation
failed)". Myna's native PipeWire client looks under
`$XDG_RUNTIME_DIR` (snap-private `/run/user/1000/snap.myna`); the
pipewire snap's socket is at `/run/user/1000/snap.pipewire/pipewire-0`
and the session does not publish `PIPEWIRE_RUNTIME_DIR` to the user
manager. A user-service drop-in fixed it for the test:

    /home/ucd/.config/systemd/user/snap.myna.myna.service.d/pipewire.conf
    [Service]
    Environment=PIPEWIRE_RUNTIME_DIR=/run/user/1000/snap.pipewire

After `daemon-reload` + restart the daemon's environment has
`PIPEWIRE_RUNTIME_DIR=/run/user/1000/snap.pipewire` and capture
works. This is an image/session integration gap, not a #44
regression: the image should publish `PIPEWIRE_RUNTIME_DIR` to the
user manager (or the pipewire interface should), so native PipeWire
clients in other snaps do not need per-snap drop-ins.

### Dictation target and transcripts

The primary target, the GTK4 field app (`e2e-tests/tools/field-app.py`)
inside the session snap, could not own its D-Bus name under the
`snap.ubuntu-desktop-session.gnome-terminal-server` profile:

    Failed to register: GDBus.Error:org.freedesktop.DBus.Error.AccessDenied:
    Connection ":1.127" is not allowed to own the service
    "com.canonical.Myna.E2eField" due to AppArmor policy

The host has no GTK4/PyGObject outside the snap, so the fallback was
used: a real confined `gnome-terminal-server` running
`cat`/`tee`/`dd > $HOME/myna-out*.txt`, focused with a VNC click.
This is still the real confined GTK client path (GTK 3 + im-ibus.so).

Toggling: the documented D-Bus `com.canonical.Myna.Dictation.Toggle`
call is not reachable from outside the Myna snap. The daemon's
profile only accepts peers labelled `snap.myna.*`; an unconfined
caller gets:

    Error org.freedesktop.DBus.Error.AccessDenied: An AppArmor policy
    prevents this sender from sending this message to this recipient;
    ... label="unconfined" ... destination="com.canonical.Myna.Dictation"
    (uid=1000 pid=15976 ... label="snap.myna.myna (enforce)")

The supported user-facing toggle is `/snap/bin/myna.toggle` (control
socket); it was used for all rounds. State and level were read with
`dbus-send` from a shell under the daemon's own profile (same-snap
peer), e.g.:

    runuser -u ucd -- env HOME=/home/ucd XDG_RUNTIME_DIR=/run/user/1000 \
      DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus \
      snap run --shell myna.myna -c \
      'dbus-send --session --print-reply --dest=com.canonical.Myna.Dictation \
       /com/canonical/Myna/Dictation org.freedesktop.DBus.Properties.Get \
       string:com.canonical.Myna.Dictation string:AudioPeak'

Round 1 (pre-reboot, `cat` target):

    State: idle -> recording -> finalizing -> idle
    /home/ucd/myna-out.txt: "The quick brown fox jumps over the lazy dog"
    (43 bytes, no trailing period)

Round 2 (pre-reboot, `tee` target):

    State: idle -> recording -> finalizing -> idle
    AudioPeak: 0.00198364, 0.343079, 0.15564, 0.660187
    /home/ucd/myna-out2.txt: "The quick brown fucks jumps over the lazy dug."
    (46 bytes)

Round 3 (post-reboot, `dd` target):

    State: loading (model load, ~4 s) -> recording -> finalizing -> idle
    AudioPeak: 0, 0.00198364, 0.0952148, 0.230438, 0.745667
    /home/ucd/myna-out3.txt: "The quick brown fox jumps over the lazy dog."
    (44 bytes, exact including the period)

The synthetic flite voice is sometimes misheard ("fox" -> "fucks",
"dog" -> "dug"); the host reference with whisper-cli/ggml-base.en was
exact. The transcript is delivered through IBus: the global engine
became `myna-stt` during the session, the text appeared in the
focused terminal, and `cat`/`tee`/`dd` wrote it to the file after
EOF/flush (the terminals buffer their output).

### Reboot test

After `systemctl reboot`:

- `ubuntu-desktop-session` stayed at x2; autologin worked; the three
  gadget connections and `desktop-legacy` were unchanged.
- `snap.myna.myna.service` started automatically (drop-in still
  applied); `snap.myna-parakeet.server.service` was active.
- The virtual mic was recreated with the same `pw-loopback` command;
  `wpctl` showed `myna-e2e-mic` as the default source again.
- Round 3 above transcribed the phrase exactly into
  `/home/ucd/myna-out3.txt`.
- The portal was active and the journal still had zero
  "Unable to locate the IBus address" and zero `_setEngine` lines.

### Anomalies / findings

1. PipeWire runtime dir: see above. Without `PIPEWIRE_RUNTIME_DIR`
   the Myna daemon cannot capture; the drop-in is a workaround, not
   part of the tested snap.
2. D-Bus Toggle is same-snap-only: the Myna daemon's AppArmor policy
   accepts peers labelled `snap.myna.*` only. The documented external
   `Toggle` call is denied to the desktop session; the control socket
   (`myna.toggle`) is the working user path. The HUD/panel button
   inside the Myna snap is the intended D-Bus caller.
3. Notifications: every Myna toast is denied
   (`org.freedesktop.Notifications` member Notify, sender
   `snap.myna.myna`, receiver
   `snap.ubuntu-desktop-session.gnome-shell-notifications`). The
   dictation still works, but the user gets no toast feedback.
4. `xdg-desktop-portal` Realtime/Properties: Myna's
   `MakeThreadRealtimeWithPID` and `Properties.Get` calls are denied
   in both directions; it falls back to non-realtime priority (the
   RTKit warnings in the journal are the same story). Non-blocking.
5. `snap.myna.status` cannot connect to the real session bus: it is
   denied `connect` to `/run/user/1000/bus` (its profile only allows
   the snap-private runtime dir). The daemon and toggle work; the
   status CLI is unusable on Core Desktop. The same pattern would
   affect any Myna app that assumes the unscoped `XDG_RUNTIME_DIR`.
6. `myna-parakeet` logs one AppArmor denial reading
   `/sys/fs/cgroup/.../memory.high`; harmless, but the
   system-observe plug does not cover that cgroup file.
7. Stale IBus sockets accumulate: after two reboots
   `~/.cache/ibus/` held four `dbus-*` sockets, one per daemon
   start. Pre-existing; nothing removes them.
8. `ibus engine xkb:us::eng` exits 1 on Wayland because its
   `setxkbmap` helper cannot open a display; the engine is still set.
   Pre-existing CLI quirk, not a #44 regression.
9. `libpxbackend-1.0.so` missing in several session apps
   (`libgiolibproxy.so` fails to load); pre-existing noise.
10. The field app's D-Bus name is not allowed under the session
    snap's confined profile; the fallback terminal was used. A
    proper field-app test needs either an unconfined GTK4 runtime
    (not present on this image) or a test app whose D-Bus name the
    session snap declares.

### State left for the verifier

- VM running (QEMU pid in `$SCRATCH/myna-vm/qemu.pid`), overlay
  `$SCRATCH/myna-vm/overlay.qcow2` (3.6 GB, RAM), base
  `/var/tmp/opencode/myna-build/build/pc.img` (read-only).
- SSH `ssh -p 2222 root@127.0.0.1`; user `ucd` / `ubuntu`
  (autologin), root password `ubuntu`.
- VNC `127.0.0.1:5909`; serial `$SCRATCH/myna-vm/serial.sock`; QMP
  `$SCRATCH/myna-vm/qmp.sock`.
- The session snap is x2 (`34dfa1e`); Myna 45 and myna-parakeet 30
  with the int8 model are installed; the PipeWire drop-in and the
  loopback are in place; the terminal with `dd` is still open.
- Screenshots: `$SCRATCH/myna-vm/after-dictation1.png` (round 1),
  `round2-after.png` (round 2), `reboot-after.png` (round 3),
  `term1.png`/`reboot-term.png` (targets).
- Raw evidence: `$SCRATCH/evidence/myna-e2e/pre-reboot.txt` and
  `post-reboot.txt`.

## Follow-up: published PIPEWIRE_RUNTIME_DIR without the drop-in (2026-12-11, session snap 5ef25ed)

Subagent run for PR #44 head `5ef25ed` ("fix(pipewire): publish the
pipewire runtime dir to the user manager"). The goal was to prove the
value published by `scripts/set-ibus-address-environment.sh` is
sufficient without the manual user-service drop-in used in the
previous round. It is sufficient once a client inherits it, but the
Myna user daemon starts before the helper runs, so a cold boot still
fails. No PR was merged or pushed; no commit was rewritten.

### Build and install

Worktree `$SCRATCH/build-44`, detached at `5ef25ed`, with the same
scratch-only part-level `GOPROXY=https://proxy.golang.org,direct`
workaround for `environment-broker` (not in the payload, not
committed). The helper is shipped at the snap root
(`$SNAP/set-ibus-address-environment.sh`) and now sets:

    set_values="'IBUS_ADDRESS_FILE=$SNAP_REAL_HOME/.config/ibus/bus/ubuntu-desktop-session','PIPEWIRE_RUNTIME_DIR=/run/user/$(id -u)/snap.pipewire'"

Build result:

    snapcraft pack --verbose
    # -> ubuntu-desktop-session_20261211+git5ef25ed_amd64.snap
    # size 2572288
    # sha256 24353c646b49bc3c8051f612075b2a87ebf5df885824b9911024e4cc3990a417

The `snapcraft-ubuntu-desktop-session-amd64-14357533` LXD container
was deleted after packing.

Installed over the live session with the same multi-user procedure as
before (the live install still refuses while the snap's apps run):

    systemctl set-default multi-user.target
    systemctl reboot
    snap install --dangerous ubuntu-desktop-session_20261211+git5ef25ed_amd64.snap
    # -> revision x3, version 20261211+git5ef25ed
    systemctl set-default graphical.target
    systemctl reboot

The desktop autologged in on x3; the gadget connections were
unchanged (`ibus-address`, `ibus-cache`, `gnome-46-2404` and
`desktop-legacy` all `gadget`).

### Drop-in removal

The only drop-in was the one from the previous round:

    rm -rf /home/ucd/.config/systemd/user/snap.myna.myna.service.d
    systemctl --user daemon-reload
    systemctl --user show snap.myna.myna.service -p DropInPaths -p Environment
    # DropInPaths=
    # Environment=

There was no `snap.myna-parakeet` user-service drop-in (parakeet is a
system service; none was ever created).

### Published manager environment

After the reboot the session helper had run and the user-manager
environment contained the new value:

    $ systemctl --user show-environment | grep -E 'IBUS|PIPEWIRE|GTK'
    IBUS_ADDRESS_FILE=/home/ucd/.config/ibus/bus/ubuntu-desktop-session
    PIPEWIRE_RUNTIME_DIR=/run/user/1000/snap.pipewire

No `GTK_IM_MODULE`/`GTK_IM_MODULE_FILE` is published, as intended.

### Cold boot: the daemon does not inherit the value

The Myna unit is `WantedBy=default.target` (generated by snapd,
`After=usr-lib-snapd.mount` only). It starts with the user manager;
the helper runs later from `run-session.sh`, just before
`exec gnome-session`. The already-started service therefore does not
inherit the variable. This was reproduced on two independent boots.

First no-drop-in boot (service started 19:39:39):

    $ systemctl --user show snap.myna.myna.service -p MainPID --value
    2517
    $ tr '\0' '\n' < /proc/2517/environ | grep -E 'PIPEWIRE_RUNTIME|XDG_RUNTIME'
    XDG_RUNTIME_DIR=/run/user/1000/snap.myna

Second no-drop-in boot (service started 19:42:21, after
`systemctl reboot`):

    $ systemctl --user show snap.myna.myna.service -p MainPID --value
    2574
    $ tr '\0' '\n' < /proc/2574/environ | grep -E 'PIPEWIRE_RUNTIME|XDG_RUNTIME'
    XDG_RUNTIME_DIR=/run/user/1000/snap.myna

The manager environment already had `PIPEWIRE_RUNTIME_DIR` in both
cases; only the long-running service missed it.

A cold-boot dictation attempt fails exactly as before the fix:

    State: loading -> error -> idle
    AudioPeak: 0, 0, 0, 0, 0
    no transcript

    journal:
    [myna + 65.142s] ctrl: utterance FAILED: Microphone unavailable
      (audio device unavailable: cannot connect to PipeWire: Creation failed)
    [myna + 65.138s] sound: Tine Start cue not played: cannot connect to PipeWire: Creation failed
    myna-desktop: Microphone unavailable (audio device unavailable: cannot connect to PipeWire: Creation failed)

After the failed cold attempt the global IBus engine was left at
`myna-stt`; it was reset to `xkb:us::eng` by hand for the hand-off.

### Restart after login: the value is sufficient

Restarting the service after the helper has published the value makes
it inherit the variable, with no drop-in:

    $ systemctl --user restart snap.myna.myna.service
    $ systemctl --user show snap.myna.myna.service -p MainPID --value
    9673
    $ tr '\0' '\n' < /proc/9673/environ | grep -E 'PIPEWIRE_RUNTIME|XDG_RUNTIME'
    PIPEWIRE_RUNTIME_DIR=/run/user/1000/snap.pipewire
    XDG_RUNTIME_DIR=/run/user/1000/snap.myna

The same round then works:

    State: recording -> finalizing -> idle
    AudioPeak: 0.559082, 0.0966797, 0.230438, 0.277924
    /home/ucd/myna-out6.txt: "The quick brown fox jumps over the lazy dog."
    (44 bytes, exact including the period)

The first no-drop-in boot behaved the same way: cold service 2517
failed; a restart (PID 10381) inherited the value and transcribed
exactly into `/home/ucd/myna-out4.txt` (44 bytes, AudioPeak up to
0.34314).

So the published value itself is correct and sufficient: no drop-in is
needed when the service starts after the helper. It is not sufficient
for the cold-boot path, because the Myna user daemon starts at
user-manager `default.target` before the session helper runs. A
follow-up is needed to publish the value before user services start
(for example a systemd user `environment.d` file generated by the
session snap, or a restart of affected services after publication, or
the pipewire interface setting it in snapd). Until then the manual
drop-in (or a post-login service restart) is still required for Myna.

### Engine / portal / XDG / gadget re-check on x3

All previous fixes still hold:

- Gadget connections unchanged (see above).
- `ibus-engine-simple` is the real 14712-byte binary
  (sha256 `d28c2bd4…`); `ibus list-engine` returns the full list;
  `ibus engine xkb:us::eng` sets it (CLI exits 1 only because
  `setxkbmap` has no X display) and `ibus engine` reads back
  `xkb:us::eng`. Zero `_setEngine` lines in the journal.
- `ibus-portal-service` is active (D-Bus activated by the daemon);
  zero "Unable to locate the IBus address" lines.
- Shell `/proc/3727/environ` has the session snap's private
  `XDG_{CACHE,CONFIG,DATA,STATE}_HOME` under
  `/home/ucd/snap/ubuntu-desktop-session/common`; no AppArmor
  denials for `.cache/fontconfig`, `.fontconfig`,
  `.local/share/gnome-shell` or `.local/share/gvfs-metadata`.
- `im-ibus.so` is 39016 bytes (sha256 `437adf4f…`); the 345-byte GTK
  cache registers it; the terminal server still gets
  `GTK_IM_MODULE=ibus` and `GTK_IM_MODULE_FILE` from `run.sh`.

### Remaining anomalies

1. **Cold-boot ordering** (new, the main finding): the published
   `PIPEWIRE_RUNTIME_DIR` reaches the user manager but not the
   already-running Myna daemon; cold dictation fails with
   "Microphone unavailable … cannot connect to PipeWire". A restart
   after login fixes it. The drop-in is therefore not yet redundant.
2. Field app: unchanged from the previous round. The confined
   session-snap profile denies owning `com.canonical.Myna.E2eField`;
   the terminal fallback was used again. Not retested unconfined
   (the host still has no GTK4/PyGObject outside the snap).
3. Notifications: every Myna toast is still AppArmor-denied between
   `snap.myna.myna` and
   `snap.ubuntu-desktop-session.gnome-shell-notifications`.
4. `xdg-desktop-portal` Realtime/Properties: still denied in both
   directions; Myna falls back to non-realtime priority.
5. `snap.myna.status` still cannot connect to `/run/user/1000/bus`
   (profile only allows the snap-private runtime dir).
6. Stale IBus sockets: eight `dbus-*` sockets accumulated across the
   boots in `~/.cache/ibus/`; nothing removes them.
7. ASR variance: this round's transcripts were exact, but the
   earlier `tee` round still misheard "fox" as "fucks" and "dog" as
   "dug"; the synthetic flite voice is the cause.
8. Minor: the failed cold-boot attempt leaves the global engine at
   `myna-stt` until it is reset; the root user manager can also
   start a Myna daemon because the user service is enabled globally
   (harmless, separate bus); `libpxbackend-1.0.so` /
   `libgiolibproxy.so` warnings remain.

### State left for the verifier

- VM running (QEMU pid 3048464), overlay
  `$SCRATCH/myna-vm/overlay.qcow2` (3.68 GB, RAM), base
  `/var/tmp/opencode/myna-build/build/pc.img` (read-only).
- SSH `ssh -p 2222 root@127.0.0.1`; user `ucd` / `ubuntu`
  (autologin), root password `ubuntu`.
- VNC `127.0.0.1:5909`; serial `$SCRATCH/myna-vm/serial.sock`; QMP
  `$SCRATCH/myna-vm/qmp.sock`.
- Session snap x3 (`5ef25ed`); Myna 45 and myna-parakeet 30 with the
  int8 model; no Myna drop-in; the service was restarted after the
  helper ran and is currently working; the loopback and the
  `dd` terminal are open; the global engine was reset to
  `xkb:us::eng`. A reboot reproduces the cold-boot failure.
- Evidence: `$SCRATCH/evidence/myna-e2e/x3-no-dropin.txt`;
  screenshots `$SCRATCH/myna-vm/coldboot-term.png`,
  `repeat-term.png`, and the earlier round images.

## environment.d cold-boot test (2026-12-11, session snap x3 / 5ef25ed)

Follow-up to the cold-boot ordering finding. Tested the mechanism the
image fix uses (`6ae274e`, `/etc/environment.d/90-pipewire.conf`): a
systemd user `environment.d` file. The result is positive: the user
manager reads it before starting user services and expands
`${XDG_RUNTIME_DIR}`, so the Myna daemon gets
`PIPEWIRE_RUNTIME_DIR` on a cold boot with no drop-in and no restart.
No PR was merged or pushed; no commit was rewritten.

### Test file and expansion

As `ucd`:

    mkdir -p ~/.config/environment.d
    cat > ~/.config/environment.d/90-pipewire.conf <<'EOF'
    PIPEWIRE_RUNTIME_DIR=${XDG_RUNTIME_DIR}/snap.pipewire
    MYNA_TEST_EXPAND=${XDG_RUNTIME_DIR}/foo
    EOF

The second variable is diagnostic only: the session helper does not
set it, so its presence in a cold-started service proves that the
user manager read `environment.d` and expanded `${XDG_RUNTIME_DIR}`.

After a reboot:

    $ systemctl --user show-environment | grep -E 'PIPEWIRE|MYNA_TEST'
    PIPEWIRE_RUNTIME_DIR=/run/user/1000/snap.pipewire
    MYNA_TEST_EXPAND=/run/user/1000/foo

    $ systemctl --user show snap.myna.myna.service -p MainPID --value
    2559
    $ tr '\0' '\n' < /proc/2559/environ | grep -E 'PIPEWIRE_RUNTIME|MYNA_TEST|XDG_RUNTIME'
    MYNA_TEST_EXPAND=/run/user/1000/foo
    PIPEWIRE_RUNTIME_DIR=/run/user/1000/snap.pipewire
    XDG_RUNTIME_DIR=/run/user/1000/snap.myna

The service started at 19:49:19; `gnome-shell` started at 19:49:22
(the helper runs from `run-session.sh` before `gnome-session`). The
service therefore started before the helper, yet has both values;
`MYNA_TEST_EXPAND` can only come from `environment.d`. Conclusion:
the user manager reads `environment.d` before starting user services
and **expands `${XDG_RUNTIME_DIR}`**. The literal
`/run/user/<uid>/snap.pipewire` form is not needed.

The image fix writes the same line to
`/etc/environment.d/90-pipewire.conf`; the user manager's environment
generator reads both `/etc/environment.d` and
`~/.config/environment.d` with the same expansion, so this user-level
test covers the image mechanism.

### Cold dictation (no service restart)

The virtual mic was recreated with the same `pw-loopback` command and
a confined `gnome-terminal-server` ran
`dd of=$HOME/myna-out7.txt`. The Myna service was the cold-boot
instance (PID 2559), not restarted:

    State: loading -> recording -> finalizing -> idle
    AudioPeak: 0.00198364, 0.0952148, 0.230438, 0.277924
    /home/ucd/myna-out7.txt: "The quick brown fox jumps over the lazy dog."
    (44 bytes, exact including the period)

The journal has zero "Microphone unavailable" / "cannot connect to
PipeWire" lines this boot. This fixes the cold-boot failure: no
drop-in and no service restart were needed.

### Re-checks on x3

- Gadget connections unchanged (`ibus-address`, `ibus-cache`,
  `gnome-46-2404` and `desktop-legacy` all `gadget`).
- `ibus engine` reads `xkb:us::eng`; `ibus list-engine` works;
  `ibus-engine-simple` is the real 14712-byte binary
  (sha256 `d28c2bd4…`); zero `_setEngine` lines.
- `ibus-portal-service` is active; zero "Unable to locate the IBus
  address" lines.
- Shell `/proc/3707/environ` has the session snap's private
  `XDG_{CACHE,CONFIG,DATA,STATE}_HOME`; no AppArmor denials for
  `.cache/fontconfig`, `.fontconfig`, `.local/share/gnome-shell` or
  `.local/share/gvfs-metadata`.
- `im-ibus.so` is 39016 bytes (sha256 `437adf4f…`); the 345-byte GTK
  cache registers it.

### Test file removed

`~/.config/environment.d/90-pipewire.conf` was removed after the
test, and the directory is gone, so the final image test is not
masked by a local workaround. The running boot keeps the loaded
values (PID 2559 still has `PIPEWIRE_RUNTIME_DIR`), but a reboot of
this x3 VM will lose them and reproduce the cold-boot failure until
the image fix is installed.

### Remaining anomalies

Unchanged from the previous round: the field app cannot own its
D-Bus name under the confined session profile (terminal fallback
used); Myna notifications are AppArmor-denied; portal
Realtime/Properties are denied (non-realtime fallback);
`snap.myna.status` cannot reach `/run/user/1000/bus`; stale IBus
sockets accumulate; the synthetic flite voice still produces ASR
variance in some rounds. No new anomaly came from `environment.d`.

### State left

- VM running, session snap x3 (`5ef25ed`), no Myna drop-in, no
  `environment.d` test file; the current Myna service still has the
  environment from this boot and is working.
- SSH `ssh -p 2222 root@127.0.0.1`; user `ucd` / `ubuntu`
  (autologin), root password `ubuntu`.
- VNC `127.0.0.1:5909`; serial `$SCRATCH/myna-vm/serial.sock`; QMP
  `$SCRATCH/myna-vm/qmp.sock`.
- Evidence: `$SCRATCH/evidence/myna-e2e/environmentd.txt`;
  screenshot `$SCRATCH/myna-vm/envd-term.png`.

## Final image cold-boot verification (2026-12-11, image 1162440d…, session snap 5ef25ed x1)

The image agent built an image with the system-wide
`/etc/environment.d/90-pipewire.conf` and the fixed session snap.
Myna was installed on that image and cold-boot dictation works with
**no user-level `environment.d` file and no service drop-in**. No PR
was merged or pushed; no commit was rewritten.

### Image and cold-boot environment

    pc.img sha256 1162440dc732a787089d6c8117a0a1cb37bc8af49b1978af9439d5bb33c9ef3b
    ubuntu-desktop-session 20261211+git5ef25ed, revision x1

    /etc/environment.d/90-pipewire.conf:
    PIPEWIRE_RUNTIME_DIR=${XDG_RUNTIME_DIR}/snap.pipewire

    ~/.config/environment.d: absent
    Myna service DropInPaths: empty

    $ systemctl --user show-environment | grep -E 'PIPEWIRE|IBUS'
    PIPEWIRE_RUNTIME_DIR=/run/user/1000/snap.pipewire
    IBUS_ADDRESS_FILE=/home/ucd/.config/ibus/bus/ubuntu-desktop-session

    $ systemctl --user show snap.myna.myna.service -p MainPID --value
    2579
    $ tr '\0' '\n' < /proc/2579/environ | grep -E 'PIPEWIRE_RUNTIME|XDG_RUNTIME'
    PIPEWIRE_RUNTIME_DIR=/run/user/1000/snap.pipewire
    XDG_RUNTIME_DIR=/run/user/1000/snap.myna

The Myna user service starts at `default.target`; the system-wide
`environment.d` file is read by the user manager before it, so the
daemon has the pipewire runtime dir on a cold boot with no user file
and no drop-in. The first cold boot after the install (PID 2555) and
the boot after the reboot (PID 2579) both had the value.

Tested-image caveat: this image has the base
`/etc/environment.d/90-pipewire.conf` but **not** the factory-tree
copy under
`/usr/share/factory/writable/system-data/etc/environment.d/`.
Follow-up `6ce3fc7` seeds the factory tree for real first boots; this
VM's `/etc` was already populated from the base, so the cold-boot test
is valid for the mechanism, but a fresh first boot needs the rebuilt
image.

### Myna install

    snap set system experimental.user-daemons=true
    snap install --edge myna                       # 0.3.3, rev 45
    snap install --edge myna-parakeet+model-parakeet-int8
                                                   # 0.3.3, rev 30, component 1/3
    # myna:backend -> myna-parakeet:provider, myna:pipewire -> pipewire:pipewire,
    # myna:desktop-legacy -> :desktop-legacy (all already connected)
    snap run myna-parakeet.parakeet use-engine --auto --assume-yes --no-restart
    # cpu compatible, nvidia-gpu not compatible; selected cpu
    snap run myna-parakeet.parakeet use-model parakeet-tdt-0.6b-v3 --assume-yes
    snap restart myna-parakeet

The install was done live; no multi-user boot was needed because only
Myna was installed and the session snap was already running. The
Myna user daemon started on the next reboot.

### Cold dictation (no restart, no user workaround)

Round 1 (first boot, `dd` target `out8`):

    State: loading -> recording -> finalizing -> idle
    AudioPeak: 0.00198364, 0.343079, 0.15564, 0.660187
    /home/ucd/myna-out8.txt: "The quick brown fucks jumps over the lazy dug."
    (46 bytes)

Round 2 (after `systemctl reboot`, `dd` target `out9`):

    State: loading -> recording -> finalizing -> idle
    AudioPeak: 0.00198364, 0.184998, 0.516083, 0.415497
    /home/ucd/myna-out9.txt: "The quick brown fox jumps over the lazy dug."
    (44 bytes)

The journal has zero "Microphone unavailable" / "cannot connect to
PipeWire" lines on both boots. The cold boot is fixed with no
workaround.

Harness note: the first attempt in round 1 played the WAV from
`/home/ucd/phrase.wav`, which the pipewire snap cannot read (no home
plug), so it captured silence (peaks 0, empty transcript, state
`notice`); the retry from `/var/snap/pipewire/common/phrase.wav`
worked. This is a test-harness path issue, not a product issue.

### Engine / portal / XDG / gadget

All previous fixes hold on the new image:

- Gadget connections unchanged: `ibus-address`, `ibus-cache`,
  `gnome-46-2404` and `desktop-legacy` all `gadget`.
- `ibus engine` reads `xkb:us::eng`; `ibus list-engine` works;
  `ibus-engine-simple` is the real 14712-byte binary
  (sha256 `d28c2bd4…`); zero `_setEngine` lines.
- `ibus-portal-service` is active; zero "Unable to locate the IBus
  address" lines.
- Shell has the session snap's private XDG dirs; no AppArmor
  denials for `.cache/fontconfig`, `.fontconfig`,
  `.local/share/gnome-shell` or `.local/share/gvfs-metadata`.
- `im-ibus.so` is 39016 bytes (sha256 `437adf4f…`); the 345-byte GTK
  cache registers it.

### Remaining anomalies

- ASR variance: the synthetic flite voice produced
  "fucks"/"dug" (round 1) and "dug" (round 2); the host
  whisper-cli/ggml-base.en reference is exact.
- Myna notifications are still AppArmor-denied between
  `snap.myna.myna` and
  `snap.ubuntu-desktop-session.gnome-shell-notifications`.
- `xdg-desktop-portal` Realtime/Properties are still denied in both
  directions; Myna falls back to non-realtime priority.
- `snap.myna.status` still cannot connect to `/run/user/1000/bus`
  (profile only allows the snap-private runtime dir).
- Stale IBus sockets still accumulate.
- The field app was not retested; the terminal fallback was used
  (the confined session-snap profile still cannot own
  `com.canonical.Myna.E2eField`).
- The old VM (SSH 2222, VNC 5909) was destroyed to free scratch: its
  overlay was deleted, while the small screenshots and the SSH host
  key were kept in `$SCRATCH/myna-vm`.

### State left

- New VM running: SSH `ssh -p 2223 root@127.0.0.1` (ucd/ubuntu
  autologin, root/ubuntu); VNC `127.0.0.1:5910`; serial
  `$SCRATCH/envd-vm/serial.sock`; QMP `$SCRATCH/envd-vm/qmp.sock`.
- Overlay `$SCRATCH/envd-vm/overlay.qcow2` (3.6 GB) over
  `$SCRATCH/envd-build/build/pc.img`
  (sha256 `1162440d…`).
- Myna 45 and myna-parakeet 30 with the int8 model are installed;
  the service cold-started with the system-wide `environment.d`
  value; the loopback and the `dd` terminal are open; the last
  transcript is in `/home/ucd/myna-out9.txt`.
- Evidence: `$SCRATCH/evidence/myna-e2e/final-image.txt`;
  screenshots `$SCRATCH/envd-vm/final-dictation.png`,
  `newvm-term.png`, `newvm-reboot-term.png`.

## Factory-seeded image cold-boot verification (2026-12-11, image 65e10736…, session snap 5ef25ed x1)

The image agent rebuilt the image with `/etc/environment.d/90-pipewire.conf`
in both the base rootfs and the factory writable tree. Myna was
installed on that image and cold-boot dictation works with **no
workaround**: both copies are present, no `~/.config/environment.d`,
no service drop-in. No PR was merged or pushed; no commit was
rewritten.

### Image and both copies

    pc.img sha256 65e107366144cdaf536d8aaba3e41f59f1a61fb9161ee7698b3d8578b9f4bad5
    ubuntu-desktop-session 20261211+git5ef25ed, revision x1

    /etc/environment.d/90-pipewire.conf:
    PIPEWIRE_RUNTIME_DIR=${XDG_RUNTIME_DIR}/snap.pipewire

    /usr/share/factory/writable/system-data/etc/environment.d/90-pipewire.conf:
    PIPEWIRE_RUNTIME_DIR=${XDG_RUNTIME_DIR}/snap.pipewire

    ~/.config/environment.d: absent
    Myna service DropInPaths: empty

### Cold-boot environment

    $ systemctl --user show-environment | grep -E 'PIPEWIRE|IBUS'
    PIPEWIRE_RUNTIME_DIR=/run/user/1000/snap.pipewire
    IBUS_ADDRESS_FILE=/home/ucd/.config/ibus/bus/ubuntu-desktop-session

A boot-time user service already saw it before Myna was involved:

    snap.ubuntu-desktop-session.ibus-portal-service.service (pid 4585):
    PIPEWIRE_RUNTIME_DIR=/run/user/1000/snap.pipewire

The Myna user service on cold boot:

    MainPID=2590
    PIPEWIRE_RUNTIME_DIR=/run/user/1000/snap.pipewire
    XDG_RUNTIME_DIR=/run/user/1000/snap.myna

Both cold boots (PID 2578 after the install, PID 2590 after the
reboot) had the value; no user file and no drop-in.

### Myna install

    snap set system experimental.user-daemons=true
    snap install --edge myna                       # 0.3.3, rev 45
    snap install --edge myna-parakeet+model-parakeet-int8
                                                   # 0.3.3, rev 30, component 1/3
    # myna:backend -> myna-parakeet:provider, myna:pipewire -> pipewire:pipewire,
    # myna:desktop-legacy -> :desktop-legacy (all already connected)
    snap run myna-parakeet.parakeet use-engine --auto --assume-yes --no-restart
    # cpu compatible, nvidia-gpu not compatible; selected cpu
    snap run myna-parakeet.parakeet use-model parakeet-tdt-0.6b-v3 --assume-yes
    snap restart myna-parakeet

The live install worked; no multi-user boot was needed. The Myna
user daemon started on the next reboot.

### Cold dictation (no restart, no workaround)

Round 1 (first boot, `dd` target `out10`):

    State: loading -> recording -> finalizing -> idle
    AudioPeak: 0.00186157, 0.343079, 0.177612, 0.753387
    /home/ucd/myna-out10.txt: "The quick brown fox jumps over the lazy dog."
    (44 bytes, exact including the period)

Round 2 (after `systemctl reboot`, `dd` target `out11`):

    State: loading -> recording -> finalizing -> idle
    AudioPeak: 0.00198364, 0.340363, 0.230438, 0.277924
    /home/ucd/myna-out11.txt: "The quick brown fox jumps over the lazy dug."
    (44 bytes)

Zero "Microphone unavailable" / "cannot connect to PipeWire" lines on
both boots. The factory-seeded image cold-boots with no workaround.

### Engine / portal / XDG / gadget

All previous fixes hold on the factory-seeded image:

- Gadget connections unchanged: `ibus-address`, `ibus-cache`,
  `gnome-46-2404` and `desktop-legacy` all `gadget`.
- `ibus engine` reads `xkb:us::eng`; `ibus list-engine` works;
  `ibus-engine-simple` is the real 14712-byte binary
  (sha256 `d28c2bd4…`); zero `_setEngine` lines.
- `ibus-portal-service` is active; zero "Unable to locate the IBus
  address" lines.
- Shell has the session snap's private XDG dirs; no AppArmor
  denials for `.cache/fontconfig`, `.fontconfig`,
  `.local/share/gnome-shell` or `.local/share/gvfs-metadata`.
- `im-ibus.so` is 39016 bytes (sha256 `437adf4f…`); the 345-byte GTK
  cache registers it.

### Remaining anomalies

- ASR variance: round 2 misheard "dog" as "dug"; round 1 was exact.
- Myna notifications are still AppArmor-denied between
  `snap.myna.myna` and
  `snap.ubuntu-desktop-session.gnome-shell-notifications`.
- `xdg-desktop-portal` Realtime/Properties are still denied in both
  directions; Myna falls back to non-realtime priority.
- `snap.myna.status` still cannot connect to `/run/user/1000/bus`
  (profile only allows the snap-private runtime dir).
- Stale IBus sockets still accumulate.
- The field app was not retested; the terminal fallback was used
  (the confined session-snap profile still cannot own
  `com.canonical.Myna.E2eField`).
- The superseded envd-vm (SSH 2223) and the old `envd-build` image
  were destroyed to free scratch; the new `envd-vm2` is running.

### State left

- New VM running: SSH `ssh -p 2224 root@127.0.0.1` (ucd/ubuntu
  autologin, root/ubuntu); VNC `127.0.0.1:5911`; serial
  `$SCRATCH/envd-vm2/serial.sock`; QMP `$SCRATCH/envd-vm2/qmp.sock`.
- Overlay `$SCRATCH/envd-vm2/overlay.qcow2` (3.6 GB) over
  `$SCRATCH/envd-build2/build/pc.img`
  (sha256 `65e10736…`).
- Myna 45 and myna-parakeet 30 with the int8 model are installed;
  the service cold-started with the factory-seeded value; the
  loopback and the `dd` terminal are open; the last transcript is in
  `/home/ucd/myna-out11.txt`.
- Evidence: `$SCRATCH/evidence/myna-e2e/final-image2.txt`;
  screenshots `$SCRATCH/envd-vm2/final-dictation.png`,
  `vm2-term.png`, `vm2-reboot-term.png`.

## Resolution

The IBus/Myna integration is fixed and verified end to end.

- Session snap PR #44 (merged as c417f43): one IBus daemon in the
  normal user session, real-home address file and socket, GTK
  module cache scoped to the snap's own apps, the default
  ibus-engine-simple exposed, the portal reading the published
  address, the PipeWire runtime dir published, and the arm64 and
  environment-scope fixes.
- Image PR #102 (merged as 92883db): the three gadget connections
  and /etc/environment.d/90-pipewire.conf in the base and factory
  trees.
- The factory-seeded image cold-booted Myna with no user-level
  environment.d file and no service drop-in; dictation produced
  "The quick brown fox jumps over the lazy dog." (round 1 exact;
  round 2 "dug" is synthetic-voice ASR variance).
- Remaining anomalies are tracked in
  20261211-myna-session-integration-anomalies.md; the pre-existing
  XDG environment leak is tracked in
  20261211-xdg-dirs-leak-to-external-snaps.md.

## Follow-up: snap run from the confined session (2026-12-11)

A later attempt to run `snap run myna.install-shortcut` in the
GNOME Terminal failed with a snapd system-key error. This was not
the IBus/Myna integration and not a gdev.38 regression: the
`desktop-launch` profile allowed executing `snap-seccomp` but not
mapping the snapd snap's non-multiarch `libseccomp`, so `snap run`
could not compute the system key and timed out. Fixed in
`ubuntu-core-desktop-snapd` commit `17900649ab`; see
`20261211-snap-run-confined-session-seccomp.md`.
