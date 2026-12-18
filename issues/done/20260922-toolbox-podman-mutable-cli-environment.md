# Mutable CLI environment: rootless Podman + Distrobox v2

## Impact / Priority

Low (explicitly deferred). No current user impact — this is
forward-looking design, not scheduled work.

The user-facing gap: Ubuntu Core Desktop is confined and immutable, so
the default terminal cannot install software or run traditional Linux
workflows. Users coming from classic Ubuntu expect to `apt install`
tools and run services in a mutable environment.

## Context

Ubuntu Core Desktop's user environment cannot be literally immutable in
the sense of preventing any modification — users will want a
containerised, mutable CLI environment for ad-hoc package installs and
dev work. This was originally a parking-lot note (from
`proposed-plan.md`'s "Stage 4 - Parking lot" and the project's "What we
want" principles).

The base/session split has since been completed
(`20260922-split-core26-desktop-base-snap.md`), and the container
options have been surveyed. Rejected alternatives:

- LXD snap: strictly confined, but plugs `lxd-support` (AppArmor
  unconfined) and runs a host-root daemon. Anyone with access to its
  control socket is effectively root; a broker in front narrows who
  can ask but keeps the root-daemon trust boundary.
- `pc-containerd` (LineageOS 24 PC): Apache-2.0, and its desktop
  integration ideas are useful, but it is Android-coupled, has no
  systemd, snapshots or network manager, and needs the same
  namespace/mount privileges.
- Toolbx: CLI-focused; no `.desktop` exporter or GUI integration.
- lilipod: experimental; no seccomp, cgroups or overlayfs.

## Decision

Rootless Podman (no host-root daemon; everything runs as the desktop
user in unprivileged user namespaces with `/etc/subuid` and
`/etc/subgid` ranges) orchestrated by Distrobox v2 (Go CLI, single
binary with subcommands and embedded container-side shell scripts).

## Proposed architecture

- **Single strict snap** (`distrobox`, `base: core26`) bundling
  Distrobox v2, `podman`, `crun`, `conmon`, `pasta`, `fuse-overlayfs`
  and `catatonit`. Wrapper scripts regenerate `containers.conf` and
  `storage.conf` under `$SNAP_USER_DATA` when `$SNAP_REVISION` changes,
  scrub `LD_LIBRARY_PATH`/`LD_PRELOAD`, and set `DISTROBOX_PATH` to
  `/snap/bin` so exported launchers survive refreshes.
- **Host `uidmap` exposure:** snaps mount with `nosuid` and strip file
  caps, so `snapd`'s `userns` interface should bind-mount host
  `/usr/bin/newuidmap`, `/usr/bin/newgidmap`, `/etc/subuid` and
  `/etc/subgid` from `/var/lib/snapd/hostfs` read-only into the snap's
  mount namespace (preserving `cap_setuid+ep`/`cap_setgid+ep`).
- **Pre-seeded offline base image:** the image build pre-populates
  `/var/lib/containers/storage` with a minimal CLI-only
  `localhost/ubuntu-toolbox:26.04` OCI image (~80 MB compressed,
  pre-generated `en_US.UTF-8` locales). The snap mounts it read-only
  via `system-files` and lists it in `additionalimagestores`. First
  container creation is offline and thin (upperdir in
  `~/.local/share/containers/storage`).
- **Cross-snap PTY bridge:** strictly confined terminal snaps cannot
  `execve` `/snap/bin/distrobox`. A `toolboxd` user service in the
  distrobox snap listens on `$XDG_RUNTIME_DIR/toolbox.sock`; a static
  `toolbox-shell` client (exposed via a `toolbox` snapd interface)
  passes stdio FDs with `SCM_RIGHTS` and forwards `SIGWINCH`.
  `toolboxd` auto-creates the default `ubuntu` container and runs
  `distrobox enter`.
- **Three terminal UI tiers:**
  1. Default Terminal icon: host Ptyxis (sharing the GNOME platform
     snap) configured to run `toolbox-shell`, with `OSC 777` container
     tracking for per-pane inheritance.
  2. Bring-your-own terminal snap: plugs `toolbox` and uses
     `toolbox-shell` as its shell command; containers stay CLI-only.
  3. In-container terminal: install any terminal in a container and
     `distrobox-export --app`; heavier (GUI/font packages in the
     container) but covers terminals not in the Snap Store.

## Base/session invariants

The completed base/session split should be audited against these; do
not foreclose them in later session changes:

1. Writable `/etc/subuid` and `/etc/subgid` on persistent storage
   (symlinked to `/var/lib/extrausers/` or `/etc/writable/`), never
   read-only in `core26`.
2. First-boot user provisioning allocates a contiguous 65,536-ID range
   per desktop user, disjoint from snapd's internal range.
3. Host `uidmap` package (`/usr/bin/newuidmap`, `/usr/bin/newgidmap`)
   in the Core 26 boot base with file capabilities intact.
4. `/home` mounted `rshared` at canonical `/home/<user>` paths (no
   snap-private home redirection for the toolbox snap).
5. Shared `/tmp/.X11-unix` across session (`Xwayland`) and toolbox
   snap namespaces via the `x11` interface.
6. Standard `$XDG_RUNTIME_DIR` layout (`wayland-0`, `pipewire-0`,
   `pulse/native`, `bus` under `/run/user/$UID`).
7. Cgroup v2 delegation (`Delegate=yes` on `user@.service`).
8. Kernel features: `CONFIG_USER_NS`, `CONFIG_FUSE_FS`,
   `CONFIG_OVERLAY_FS`, `CONFIG_TUN`, and
   `kernel.unprivileged_userns_clone=1` (optionally
   `net.ipv4.ip_unprivileged_port_start=80`).
9. Gadget/model auto-connections for `userns`, `toolbox`,
   `preseeded-images`, plus `home`, `wayland`, `x11`, `opengl`,
   `audio-playback`, `audio-record` and `network`.

## Audit findings (2026-12-17)

The base/session split was audited against the invariants above:

- `/etc/subuid` and `/etc/subgid` are empty read-only regular files in
  the core26 desktop base. Writable files exist under
  `/var/lib/extrausers/`, but nothing redirects `/etc/subuid` or
  `/etc/subgid` to them.
- `uidmap` is not in the base, so `/usr/bin/newuidmap` and
  `/usr/bin/newgidmap` are missing. Ubuntu's packaged binaries are
  setuid-root, not file-capped; the privilege mechanism must be
  confirmed under snap confinement.
- First-boot user creation probably writes subordinate IDs through
  the extrausers-aware `adduser`/`useradd`, but this is unverified.
  `SUB_UID_MAX` also allows later ranges to overlap snapd's
  524288-589823 range.
- `/home` is a plain bind mount under a private `/writable`, not
  `rshared`.
- `user@.service` uses `Delegate=pids memory cpu`, not `Delegate=yes`.
- The `x11` interface already shares the session socket when a plug
  is connected, but no toolbox snap consumes it yet.
- Strict snaps receive `XDG_RUNTIME_DIR=/run/user/<uid>/snap.<name>`,
  including user services. Cross-snap clients need an explicit socket
  path and interface rules. The session snap also has stale
  `PIPEWIRE_RUNTIME_DIR` overrides pointing at
  `snap.gnome-desktop-runtime`.
- Kernel features and live sysctls still need a booted-image check.
  The base sets AppArmor's unprivileged-userns restriction; the
  `userns` interface grants the per-profile exception.
- The `userns` interface exists, but only grants AppArmor `userns,`
  and seccomp `clone`/`unshare`. It has no uidmap host-file mounts.
  Its plug is blocked for asserted snaps; `--dangerous` local installs
  bypass that check. `toolbox` and `preseeded-images` do not exist.
- Rootless Podman needs more than uidmap: mount/umount/pivot_root
  syscalls, mount and capability policy, uid_map/gid_map/setgroups
  access, and a strategy for container process confinement. This
  needs a prototype before final policy is written.
- Distrobox v2 is still release-candidate; Ubuntu 26.04 ships only
  Distrobox 1.x. The seed partition has about 2.75 GB free; a
  full-duplicate remodel holding two 2.41 GB seeds plus two 80 MB
  image stores leaves roughly 180 MB.
- The current terminal is `gnome-terminal`. Ptyxis discovers
  containers through its agent's Podman provider, not OSC 777 alone;
  `gnome-core26` also lacks VTE GTK4.

## Work plan

Tasks are gated so each change can be verified before the next layer:

1. Base prerequisites: make `/etc/subuid` and `/etc/subgid` writable,
   add `uidmap`, fix first-boot range allocation and disjointness,
   add cgroup delegation and `/home` propagation. Verify all
   invariants in a fresh VM.
2. Risk-reduction spikes: rootless Podman confinement under strict
   snap policy; `toolboxd`/`toolbox-shell` protocol and PTY relay.
3. snapd: extend `userns` and add the `toolbox` interface.
4. Runtime: package the `distrobox` snap, build the offline image and
   store, add `toolboxd`, integrate with the image and CI.
5. Thin terminal MVP using existing `gnome-terminal`; Ptyxis snap and
   full container tracking follow after the runtime is proven.

Notes for implementers:

- The read-only image store may use `system-files` initially; a
  dedicated `preseeded-images` interface is deferred.
- Leave `audio-record` disconnected by default.
- OSC 777 belongs in the container shell environment, not emitted by
  `toolboxd`.
- Image-store layers need an upgrade-safe lifecycle so OS updates do
  not break existing containers.
- Avoid snap-update-ns symlink bind sources and writable mimics over
  `/usr`; watch for single-file bind mounts pinning an old inode.

## Progress

- B1: base `uidmap_bins` slice added; `/etc/subuid` and `/etc/subgid`
  now symlink to writable extrausers files; `newuidmap`/`newgidmap`
  carry file capabilities. Base built and inspected (commit in
  core-base-desktop, 2026-12-17). Confinement execution still needs
  C1.
- B2: automatic subordinate-ID allocation moved to `SUB_UID_MIN`/
  `SUB_GID_MIN` 589824, above snapd's 524288-589823 range; chroot
  tests confirm `--extrausers` writes are visible through the
  `/etc/subuid` symlink. Live wizard verification remains in V1.
- B3: `user@.service` now delegates all controllers via drop-in, and
  `home-rshared.service` makes `/home` recursively shared after its
  bind mount; static/hook tests and base build passed (commit in
  core-base-desktop, 2026-12-17). Live VM verification remains in V1.
- S0: snapd accountsservice interface now explicitly grants the
  shadow `useradd`/`groupadd` helpers and `/etc/skel` reads used by
  `adduser`; unit tests pass and the snapd snap was rebuilt with the
  updated embedded policy. Live wizard verification remains in V1.
- P1a: standalone `toolboxd`/`toolbox-shell` protocol PoC committed in
  local `distrobox-snap` repo. Independent review findings were fixed
  with regression tests; unit, PTY integration and race tests pass.
- P1b: strict-snap VM proof passed. User service and socket work at
  `/run/user/<uid>/snap.<slot>/toolbox.sock`; the daemon needs
  `network-bind` seccomp for bind/listen/accept. Server-side PTY
  allocation, resize/SIGWINCH, signals, EOF, exit status and raw-mode
  restore work under strict confinement. Minimal client plug rules
  found: `owner /run/user/[0-9]*/snap.<slot>/toolbox.sock rw,` and
  `/snap/<slot>/*/bin/toolbox-shell rix,`. Peers are visible across
  snap mount namespaces; `/dev/pts` is private per snap. The client
  must derive the slot socket path because its own `$XDG_RUNTIME_DIR`
  differs. Global user-service enablement also starts daemons for
  greeter/wizard/root managers unless filtered.
- P1a follow-up: `toolbox-shell` now derives the slot socket path from
  its executable path, enforces initial winsize bounds and uses
  `ppoll` without the fd-set size limit. Tests/race/static builds pass;
  strict VM test is part of V2.
- S1: `toolbox` snapd interface implemented (slot socket/client exec
  plus scoped stream peer rules, slot seccomp bind/listen/accept,
  manual/gadget connection only). Unit/policy tests pass; snapd snap
  rebuild and strict VM verification are V2.
- V1 live boot audit: cgroup delegation, `/home` rshared, kernel
  features, runtime sockets and connection policy passed. Wizard
  CreateUser allocated subids at 589824-655359 and wrote extrausers
  files, but two blockers appeared:
  - shadow `newuidmap`/`newgidmap` open `/etc/subuid`/`subgid` with
    `O_NOFOLLOW`, so the symlinks make them fail silently. B1b is
    replacing them with regular files bind-mounted from writable
    storage.
  - accountsservice adduser needs `dac_override` and
    `dac_read_search` capabilities under the confined profile; S0b
    added those plus scoped setuid/setgid and locale.conf access, and
    the snapd snap was rebuilt with S0b+S1. Live recheck remains.
  Other findings: stale session `PIPEWIRE_RUNTIME_DIR` overrides were
  fixed by O1 and the session snap rebuilt; global user daemons start
  for root/greeter/wizard managers; adduser rollback lacks
  `--extrausers` (accountsservice-snap); docs image-size example is
  stale.
- C1 rootless Podman spike: strict rootless Podman works with native
  overlayfs, pasta, cgroupfs cgroup manager, hostfs file-capped uidmap
  helpers, a parent AppArmor profile with a nested `//container` child
  profile, and a small seccomp relaxation/addition set. Real workloads
  passed (apt, gcc, gdb/strace, node/npm, sudo, systemd container,
  limits). Key constraints:
  - Do not use Podman's systemd cgroup manager or grant session D-Bus
    `StartTransientUnit`; it escaped to unconfined `/bin/sh`. Use
    `cgroup_manager = "cgroupfs"` with B3 delegation.
  - Snapd's template seccomp deny filter cannot be overridden by an
    interface snippet. Relaxing `~openat2` and setuid/setgid
    chmod/open denies requires a narrow backend/template mechanism for
    the dedicated container interface only; plain `userns` must stay
    unchanged.
  - Keep container policy separate from plain `userns`: add a
    super-privileged `rootless-container` interface (manual/gadget,
    core slot) carrying C1's AppArmor child profile and container
    seccomp additions. Extend `userns` with hostfs uidmap and
    `/etc/subuid`/`subgid` read/exec rules; C1 proved direct hostfs
    execution works without bind-mounting files. C2 implemented both
    plus the scoped seccomp deny-relaxation mechanism; unit/profile
    tests pass. Live Podman/workload verification remains V2b.
  - Container bind mounts can expose hidden home files to the
    container profile. This is accepted as the same-user container
    trust boundary for now; the interface is not auto-connected and
    terminal clients only get the narrower `toolbox` interface.
  - `fuse-overlayfs` was not needed; native overlayfs works. Do not
    grant `/dev/fuse` unless a fallback requires it.
- V1b/V2 live verification:
  - Confined AccountsService CreateUser now succeeds with S0b: no
    DAC/setuid/setgid/locale or adduser denials, correct home files,
    GECOS and 589824 range. Residual logger sys_admin and usermod
    `/etc/.pwd.lock` denials are harmless. SetLanguage is blocked by a
    separate accountsservice-snap missing `/usr/share/language-tools`
    layout binding (follow-up).
  - Real `toolbox` interface passed under strict confinement:
    unconnected client denied; manual connect gives socket + client
    exec + peer rules; socket mode 0600; server-side PTY, resize,
    EOF/signals/exit and raw restore all work; disconnect restores
    denial. Slot seccomp works without `network-bind`.
  - Session PIPEWIRE_RUNTIME_DIR fix verified live; pw-cli/pw-dump/
    pactl work and sockets listen.
  - Blocker found: single-file bind mounts for `/etc/subuid`/`subgid`
    stay pinned to the old inode when shadow atomically replaces the
    extrausers file, leaving `/etc/subuid` empty until reboot. B4
    restored symlinks and patched shadow newuidmap/newgidmap to follow
    symlinks only for SUBUID_FILE/SUBGID_FILE (all other databases keep
    O_NOFOLLOW); base rebuilt and chroot rename test passed. Live host
    and snap-namespace verification is V2b.
- C2 built snapd `2.76.3+gdev.53` with `userns` uidmap rules and
  `rootless-container`. C2b added resolved extrausers read rules and
  `/usr/bin/podman ixr`, and gdev.54 was built.
- B5 installed patched `libsubid` in the base and enabled `cpu`/`io`
  controllers under user `app.slice` via user service/scope drop-ins;
  base rebuilt. R1c bundles patched `libsubid` in the distrobox snap.
- R2 built the reproducible offline `localhost/ubuntu-toolbox:26.04`
  image (94 packages, pre-generated en_US.UTF-8, baked setup-done
  marker) and validated a root-owned read-only store through rootless
  Podman. Critical finding: with a root-owned read-only store,
  rootless native overlayfs fails; the working format is
  `fuse-overlayfs` with `force_mask = "shared"` and
  `user.containers.override_stat` xattrs. The store is ~140 MB
  unpacked / ~36 MB compressed and immutable; old layer stores must be
  retained per layer ID across OS updates until no container references
  them. Distrobox snap must stage `fuse-overlayfs`, configure it, and
  grant/verify the strict policy; V3 must verify xattr preservation in
  the base squashfs.
- V2b live verification: host B4 flow passed (CreateUser/rename visible
  immediately; newuidmap/newgidmap map real ranges). Strict Podman
  workloads passed after VM-local workarounds; four blockers found and
  assigned:
  - add `/var/lib/extrausers/{subuid,subgid} r` to shared userns
    AppArmor snippet (resolved symlink targets);
  - install patched libsubid in base and bundle it in the distrobox
    snap so Podman sees subordinate ranges;
  - add `/usr/bin/podman ixr` to rootless-container for rootless
    re-exec/pull;
  - enable `cpu`/`io` controllers under user `app.slice` on fresh boot
    for `--cpus` limits.
  Plain `userns` profile still retains original denies; child profile
  transition and workloads otherwise passed.

- C3: FUSE policy reverted (`0ab3badd57`); keep-id rules added
  (`5abbd5ffb5`: setfcap, kill, non-owner proc/cgroup paths, cgroup
  delegate read) and snapd rebuilt as 2.76.3+gdev.57.
- R2b: new `ubuntu-toolbox-seed` repo (`3f50ab4`) builds uncompressed
  OCI-dir seed (layer blob 132.6 MB uncompressed, payload 132.6 MB,
  SquashFS xz snap 38.9 MB), content slot `ubuntu-toolbox-seed` read
  `$SNAP/seed`; offline import with `podman pull
  oci:$SNAP/seed/oci:localhost/ubuntu-toolbox:26.04` took ~0.5 s and
  native overlay containers apt/sudo/locale tests passed; removing the
  seed after import did not affect containers.
- R1e: distrobox snap back to native overlay (`bb59c3d`), removed
  fuse-overlayfs/libfuse3 and FUSE config, added `ubuntu-toolbox-seed`
  content plug at `$SNAP/seed`, fixed Podman policy lookup via
  Podman-only HOME override.
- R4b: added locked offline seed import helper (`1b2a027`) with
  SHA256SUMS verification, image-exists skip, flock, interrupted-import
  cleanup and closed seed handles, wired into toolboxd auto-create;
  tests/race pass, snap rebuilt. Live strict test is V3.
- R3: removed raw-store tooling (`a3a233a`) and integrated distrobox
  and `ubuntu-toolbox-seed` snaps into build scripts, CI and gadget
  content connection (`cc1decc`). GNOME image builds with 196.70 MiB
  seed headroom; KDE full-duplicate case overshoots 5000M by
  677.13 MiB (gadget seed enlargement needed); arm64 remains
  distrobox-only until arm64 seed payload is built.
- V3 live run: content mount, offline import (~1.85 s first session),
  native overlay, checksum/locking, disconnected/removed seed with
  existing container, toolboxd filtering, strict client, keep-id
  mapping and apt/_apt worked. Blockers found and assigned:
  - distrobox snap missing opengl/wayland/x11/audio-playback plug
    declarations, so gadget connections for those did not resolve;
  - rootless-container lacked keep-id/crun AppArmor rules (rslave
    mounts, non-owner proc cgroup, sys_nice, child mount rules),
    NETLINK_AUDIT seccomp (sudo/su failure), and cross-app child
    profile transitions (distrobox vs toolboxd);
  - running toolboxd and rootless Podman pause namespace pinned the
    old seed mount across seed refresh; fresh import after refresh saw
    old seed until pause/daemon restart. R4c moves import to a
    short-lived socket-activated helper with fresh mount namespace and
    copies seed outside the mount before Podman import.
  Nonzero container exit status is flattened to 1 by upstream
  Distrobox v2 (minor); KDE seed sizing and arm64 remain open.
- C4: fixed V3 rootless-container blockers (`59622ce3f1`: rslave
  mount/propagation, proc cgroup read, sys_nice, child mount,
  NETLINK_AUDIT, cross-app //container profile transitions); snapd
  rebuilt as 2.76.3+gdev.58.
- R1f/R4c: added opengl/wayland/x11/audio-playback plugs; moved seed
  import to socket-activated short-lived `seed-import` user service
  (`b645b9fc54`) with fresh mount namespace per request, checksum
  verification, temp copy outside seed mount before podman import,
  one-request exit and socket activation. Content plug now only on
  seed-import. Snap artifact sha
  44f4033026da725a27b6bd42bca2f0c3ca0c5eb9d259ea10cc800a97b9b00217.
  Final live verification is V3b.
- V3b live run (final artifacts): core flows pass. Connections
  include rootless-container, home/network/network-bind/opengl/wayland/
  x11/audio-playback and seed content; audio-record disconnected.
  Seed-import socket activation works (0600, one-request process fresh
  each time); offline first run from no image reached PTY prompt in
  4.18 s, service wall 2.40 s, temp copy outside seed mount cleaned,
  no seed fd after exit. Strict shipped policy supports keep-id
  create/enter/exec/stop, distrobox-init mounts, sudo/su (NETLINK_AUDIT),
  offline apt/_apt, native overlay, cgroup limits and cross-app
  container start/exec. No FUSE binary/policy/denials. Seed refresh
  while toolboxd and Podman pause process stayed running: fresh import
  saw the refreshed seed (new image ID/marker, service 2.39 s, prompt
  3.72 s); existing container unaffected; disconnect/removal safe;
  interrupted marker/temp recovery works.
  Residual/minor findings:
  - content seed bind mount is snap-wide (snapd template allows own
    snap tree), so toolboxd/pause namespaces still see and pin the old
    seed mount, though seed-import uses a fresh namespace and temp copy
    so fresh imports are correct; full app-level isolation remains.
  - globally enabled user socket unit creates seed-import.sock in
    root/greeter managers; R4d (`b586e304c7`) now applies userfilter in
    seed-import before provisioning/import and exits cleanly for
    non-desktop users; the idle root/greeter socket file remains a
    documented snapd limitation. Distrobox snap artifact sha
    766f12ffc49439f6a4ee02143ade578d2936f53ef20d01a928642e768d2155e3.
  - upstream Distrobox v2 flattens nonzero container exit status to 1.
  - KDE seed full-duplicate exceeds 5000M by 677.13 MiB; arm64 seed
    payload/build pending; GUI terminal verified in T0/V4a/V4b.
- T0 thin terminal MVP (`ba1ea91` main, session `63f767e`/`a39f5fa`,
  gnome-desktop-runtime `3c965ce`): GSettings custom command and
  default terminal exec point to `/snap/distrobox/current/bin/
  toolbox-shell`; gnome-terminal-server plugs `toolbox` and
  `ssh-keys`; gadget connects `ubuntu-desktop-session:toolbox ->
  distrobox:toolbox` and ssh-keys; admin-console script/desktop
  override preserved for host escape. Rebuilt session
  (`5abd77c5...`), gnome-desktop-runtime (`1f031e0b...`), distrobox
  (`6c4b0e18...`) and image.
- V4a live GUI verification: PASS in confined session. Terminal icon
  launched gnome-terminal-server (confined) -> toolbox-shell ->
  toolboxd socket; auto-created `ubuntu`, showed container shell,
  PTY resize 24x80 -> 56x127, exit clean; Ctrl+Alt+T gsd-media-keys
  path also launched toolbox-shell; Console/admin-console launched ssh
  localhost host escape, no toolbox-shell; single Terminal entry; no
  T0 AppArmor denials. Minor defects: login shell cwd started at
  `/run/host/var/snap/distrobox/x1` instead of `/home/<user>`; bash
  printed `host-spawn: command not found` 4 times; Console window
  title cosmetic. R4e fixes cwd/host-spawn.
- R4e: distrobox-snap commit `1373ede1a2` fixes toolboxd workdir to
  the validated user home and guards `host-spawn` calls in
  distrobox-init profiles when the optional external helper is absent;
  rebuilt snap sha
  494a9d411e96f46ab916e9f2f64590d9ede5122a2ac58832652e0081b6aad939
  (33,484,800 bytes). Existing pre-R4e containers retain the old
  container profile until removed/recreated.
- V4b live GUI verification of R4e: PASS. Fresh boot/image launched
  Ctrl+Alt+T -> gnome-terminal-server -> toolbox-shell -> toolboxd;
  auto-created container showed prompt in `/home/v4b` (`pwd`
  `/home/v4b`), no `host-spawn: command not found` warnings; guarded
  profile present and invokes host-spawn only when supplied; exit clean;
  recreate via `distrobox rm --force --yes ubuntu` uses patched
  profile; no T0/R4e denials; admin-console precedence intact.

## Design revision: per-user import and seed content snap

Decision (2026-12-17): supersede the shared root-owned
`additionalimagestores` store and `fuse-overlayfs` path. The seeded
image is delivered as an uncompressed OCI payload inside a separate
`ubuntu-toolbox-seed` content snap, mounted read-only at `$SNAP/seed`
in `distrobox`. On first use, `toolboxd` verifies checksums and imports
the image offline into the user's writable graphroot under
`$SNAP_USER_COMMON/...` using native kernel overlayfs, then closes all
handles to the seed. Existing containers depend only on imported user
storage, so seed refresh/removal does not affect them.

This removes FUSE policy and `/dev/fuse`, avoids xattr preservation in
the image store, and decouples seed CVE rebuilds from the distrobox
snap. Tradeoff: roughly 140 MB disk use per user and a measured
first-run import time; graphroot stays under `$SNAP_USER_COMMON`
(no hidden-home/personal-files grants). Uncompressed OCI layers inside
SquashFS avoid double compression; actual payload/seed sizes and seed
partition headroom must be measured. Offline `podman pull oci:<dir>`
must be tested first, with uncompressed archive + `podman load` only as
fallback.

Superseded artifacts/commits:
- R2 `7bef2f1` (shared RO store + zstd tarball) is superseded by the
  seed content snap.
- R1d `67eac69` (fuse-overlayfs staging/config) is superseded by
  native overlayfs + content plug.
- C2c `ca895bb349` FUSE policy is reverted; C1/C2b native policy,
  R1c patched `libsubid` (`e309ee2`), and R4 service/filtering remain.
- R3's original uncommitted raw-store integration was replaced by
  content-snap integration (`a3a233a`, `cc1decc`).

## Final status (2026-12-17)

Implemented and live-verified:
- base: `core-base-desktop` commits through `8dea0a2d86`/`6e9c9947`/
  `b73cf2a0` include uidmap/subuid symlinks, patched shadow
  `newuidmap`/`newgidmap`/`libsubid`, range allocation above snapd,
  `Delegate=yes`, `/home` rshared, CPU/IO user-slice drop-ins; built
  base sha c1c953e1f6f3c94d77de41e5fb73b8c1384aa8f80bd68ae562cc4cdf5b9d8527.
- snapd fork: accountsservice fixes (`b30c4c61e8`, `339699830f`),
  userns/rootless-container/toolbox interfaces and keep-id/native
  overlay policy (`0da7968560`, `5a9a3fd0ac`, `b30c4c61e8`,
  `4001c0e4f5`, `ea4de8428a`, `59622ce3f1`, FUSE revert
  `0ab3badd57`), built snapd 2.76.3+gdev.58 sha
  2e4786620075597eac1e34b89c967b8f9a24c941f3b33941559d6cdd20f5ee68.
- distrobox snap: commits through `1373ede1a2` (Distrobox
  2.0.0-rc.5, Podman stack, patched libsubid, native overlay, seed
  content plug/import service, toolboxd user service/filtering/toolbox
  slot, workdir/host-spawn fixes), final snap sha
  494a9d411e96f46ab916e9f2f64590d9ede5122a2ac58832652e0081b6aad939,
  size 33,484,800 bytes.
- seed repo `ubuntu-toolbox-seed`: commit `3f50ab4`; uncompressed
  OCI-dir seed payload 132,606,532 bytes, layer blob 132,595,712
  bytes, SquashFS xz snap 38,928,384 bytes sha
  99d602f0ab77092e694c438352c91e04924c75133f12c94a2f7932021baa4603;
  import ~0.49 s host / ~0.59 s LXC; first-run prompt ~4.18 s
  (seed-import service ~2.4 s), refreshed-seed prompt ~3.72 s.
- session/runtime/T0: `ubuntu-desktop-session-snap` commits
  `f1324f5`, `63f767e`, `a39f5fa`; `gnome-desktop-runtime` `3c965ce`;
  main repo `ba1ea91` (plus integration `a3a233a`, `cc1decc`);
  patched session `5abd77c5...`, GNOME runtime `1f031e0b...`.
- Verification: V1/V1b host invariants, V2/V2b/V2c strict tool/socket/
  keep-id, V3/V3b content-seed end-to-end/refresh/lifecycle, V4a/V4b
  confined GUI Terminal/Ctrl+Alt+T/admin-console/workdir/host-spawn.
  All disposable VMs/LXC/scratch were cleaned up.

Known remaining/unverified:
- KDE full-duplicate seed headroom is still short by 677.13 MiB over
  the 5000M gadget declaration (gadget seed-size bump not made); KDE
  terminal/toolbox path is not wired (T0 is GNOME-only).
- arm64 seed payload/snap build and runtime verification are pending;
  build/CI currently omits the seed on arm64.
- Seed content bind mount is snap-wide (AppArmor template allows own
  snap tree); long-lived toolboxd/pause namespaces can see and pin the
  old seed mount, although seed-import always uses a fresh namespace
  and temp copy so fresh imports see refreshes correctly.
- The globally enabled user socket unit creates an idle
  seed-import.sock in root/greeter managers; activation is filtered
  and exits cleanly, but the socket file remains until snapd supports
  user-socket filtering.
- Upstream Distrobox v2 flattens nonzero container exit status to 1;
  Console window title cosmetic; `xvfb`/X11/audio GUI apps inside
  containers not exercised; multi-user concurrency not tested.
- Separate pre-existing follow-ups not fixed here:
  accountsservice-snap lacks `/usr/share/language-tools` layout binding
  (SetLanguage fails), and its staged adduser rollback lacks
  `--extrausers`; `audio-record` remains intentionally unconnected.

## Hardened isolated toolbox profile (2026-12-17)

Decision: make `isolated` the default container profile, with
`classic` (full host sharing) strictly opt-in. Keep the existing
ubuntu-toolbox-seed import, native overlayfs, `$SNAP_USER_COMMON`
graphroot, crun wrapper/`//container` profile, `toolboxd`/`toolbox-shell`
protocol, and `audio-record` disconnected. Do not add broad session-bus
rules or blanket permissions to `rootless-container`/snapd.

Runtime design:
- `toolboxd` creates/starts/execs isolated containers directly with
  `podman create/start/exec` through the snap wrappers, reusing
  `distrobox-init` as entrypoint (with isolated guard patch for host
  integration/host-exec/export). Classic keeps upstream
  `distrobox create/enter`.
- Profile config schema v1 lives at
  `$SNAP_USER_COMMON/config/toolbox-profile.json` (atomic 0600;
  per-container snapshot under `$SNAP_USER_COMMON/containers/<name>/`).
  Defaults: network `pasta`; home `isolated` at
  `$SNAP_USER_COMMON/homes/<slug>` mounted `/home/<user>`; Wayland and
  PipeWire/Pulse on; GPU `/dev/dri/renderD*`; X11 off (opt-in
  `x11:true`); controllers/hidraw/input off (`input:true` rejected;
  controllers only validated `/dev/input/js*`); explicit validated
  `shares`; full host home opt-in; no privileged; no raw `/dev/input`,
  `/dev`, `/sys`, `/tmp`, `/run/host`, host `/home`, or host
  `/run/user`. Labels keep `manager=distrobox`/`distrobox.version=2`
  plus `distrobox.snap.profile=isolated|classic`; legacy unlabeled
  containers are treated as classic and never auto-recreated.
- Isolated create drops `--privileged`, host PID/IPC/network,
  `label=disable`/`apparmor=unconfined`/`unmask=all`,
  distrobox-host-exec/export mounts. `--cap-add SYS_ADMIN` is the
  documented exception needed by `distrobox-init` devpts/rshared
  mounts. Isolated exec uses strict env allowlist/rewritten feature
  paths and preserves exact exit status.
- D-Bus isolation: no direct host session bus in the container child.
  `toolboxd` runs staged `xdg-dbus-proxy` in the parent namespace:
  `xdg-dbus-proxy --fd=<fd> unix:path=/run/user/<uid>/bus
  /run/user/<uid>/snap.distrobox/dbus-proxy/<container>/bus --filter
  --talk=...` (default no `--own`/`--see`; opt-in
  `dbus.proxy.own` supported for app single-instance names; readiness
  byte; per-container directory bind `/run/user/<uid>/toolbox-dbus`
  ro,rprivate; container
  `DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/<uid>/toolbox-dbus/bus`).
  Default talk allowlist: org.freedesktop.Notifications,
  org.gtk.Notifications, org.freedesktop.ScreenSaver,
  org.gnome.ScreenSaver, org.kde.StatusNotifierWatcher,
  org.mpris.MediaPlayer2.*. Forbidden/rejected: systemd1,
  UpdateActivationEnvironment, secrets/keyring, Flatpak, portals,
  host dconf, at-spi, shell/session manager, system bus. Opt-in own
  requires RequestName/ReleaseName/ListQueuedOwners plus a
  `dbus (bind) bus=session` service rule in the toolbox slot policy
  (toolboxd parent only); forbidden own names are rejected by config
  validation.
- snapd policy: `toolbox` permanent slot (toolboxd only) gets host
  `/run/user/<uid>/bus` + bus-daemon/allowed-service D-Bus rules and
  proxy-client accept; `rootless_container.go` child keeps zero D-Bus
  rules and adds denies for host/system bus paths plus
  `/run/user/<uid>/toolbox-dbus/bus` allow; session-side receiver
  rules added for notifications/screensaver/StatusNotifier.
- Portal/browser findings: container processes have empty portal app id
  (no snap cgroup marker, no `.flatpak-info`; host fallback) and
  `/run/user/<uid>/doc` is a FUSE mount with no `allow_other` (container
  root/mapped uids see `d?????????`). Portals/document portal stay off
  until xdg-desktop-portal gains a real validated container identity,
  path remapping, and document FUSE access. A private per-container
  dbus-daemon was rejected for MVP because it cannot bridge host
  notifications/MPRIS/StatusNotifier without a custom router; no-own
  proxy means container single-instance name ownership may fail, and
  StatusNotifier item prefix wildcard is unsupported (reported gap).
- Commits: distrobox-snap `4faa56f` (isolated runtime), `4680ddf`
  (xdg-dbus-proxy manager), `eda56f8` (podman HOME fix, opt-in own,
  GSETTINGS keyfile, CLI proxy scanner/cleanup/enter wait), `1054bbc`
  (preserve DEBIAN_FRONTEND/APT_LISTCHANGES_FRONTEND across sudo/doas and
  in isolated env; snap artifact sha
  2ea7b9c8a75772b326a59ac41576f8dc8361217b0afed59bc1d6bf970927cb9e);
  snapd
  `0ae8b51a5e` (proxy/child/session policy), `c70b7cb948` (ptmx and
  Introspect/action rules), `4c9f357d4b` (opt-in RequestName/ReleaseName
  ownership), `acf62562fe` (session-bus bind for proxy --own), built
  2.76.3+gdev.63 sha
  dcdedb768323f1cd35553a7ee7207b002b437f10e5e2a85de7eb33b328381890;
  ubuntu-desktop-session-snap `72d579d2` (scoped D-Bus service slots,
  built sha a006be6669f8a8618b036dddfb9cea4508d4c180e1f5904e378197fe666626c2);
  final distrobox snap artifact sha
  4dded26b823e50968127dff5d31e55e9aff24cfafcbd30d27d8a9a97de8e76e6.
  Unit/race/vet/snapcraft tests passed.
- V5/V5b live verification: isolated default auto-create works offline
  with no workarounds; exact graphroot
  `$SNAP_USER_COMMON/.local/share/containers/storage`; container shape
  has no privileged/host PID/IPC/net, no host mounts/bus/sockets,
  private home/runtime, Wayland/PipeWire/Pulse/renderD128 binds; PTY
  resize/exit status/sudo/apt/_apt/persistence/reboot/seed import work;
  filtered proxy allows Notifications/ScreenSaver calls with no
  Introspect denials and filters systemd1/secrets/portal/dconf/a11y/
  shell/system bus; direct host bus paths absent/denied; mousepad
  `--disable-server` uses Wayland and keyfile GSettings with no host
  dconf writes; X11 off default and opt-in x11 works via socket + private
  xauth; GPU (llvmpipe EGL/Vulkan), PipeWire/Pulse, CLI isolated
  container proxy start/enter/rm cleanup, legacy/classic opt-in and
  classic live create/enter verified. V5c/V5d verified opt-in
  `dbus.proxy.own`: proxy emits `--own=org.example.Test`, in-container
  RequestName succeeds (reply uint32 1, held name visible on host
  session bus, no dbus_bind/RequestName denials), non-allowed own name
  remains proxy-filtered, and isolated auto-create/PTY/D-Bus allowlist
  regressions pass.
  Remaining gaps:
  - Browser nested sandboxes fail: `userns_create` is intentionally not
    granted in the `//container` child profile; Firefox/Chromium packages
    are snap transitional; no `--no-sandbox` workaround used. Needs an
    explicit policy decision (nested userns for browser sandboxes).
  - Portals/document portal remain off: empty portal app identity and
    `/run/user/<uid>/doc` FUSE/allow_other visibility problem; future
    xdg-desktop-portal identity/path work required.
  - StatusNotifierWatcher receiver rules not live-verified (name not
    owned in test session); MPRIS wildcard not exercised; KDE not covered
    by session receiver rules; Docker/Flatpak behavior not in scope.
  - Mousepad `--disable-server` works; normal GApplication start
    requires opt-in `dbus.proxy.own` (RequestName verified via gdbus;
    mousepad normal start with own not separately retested). Default
    no-own avoids cross-container name collisions. StatusNotifier item
    prefix wildcard is unsupported by xdg-dbus-proxy 0.1.7.
  - Software GPU only tested (verification VM uses llvmpipe; GBM EGL failed);
    hardware GPU acceleration, live joystick/hidraw devices, and visible
    Wayland pixels (headless screendump) not verified.
  - CLI `distrobox enter` on isolated containers uses upstream Distrobox
    enter with patched env/workdir; toolboxd uses direct podman exec.
    CLI rm takes ~10s stop timeout before monitor cleanup; scanner emits
    benign podman cgroup/journal/GetSeat probe denials every 2s.
  - Existing legacy unlabeled containers stay classic and are never
    auto-recreated; users must recreate to adopt isolated defaults.
  - `snaps/core26-desktop-variant.snap` hash changed after a rebuild
    (`9e76ff...` vs earlier `c1c953...`) with same source commits;
    snapcraft build is not bit-reproducible.

## Next stage: default/strict/classic profiles and folder shares (2026-12-18)

Task 0 baseline dotfile audit (classic container `ubuntu` on the
pre-isolated `distrobox` snap `ade56eda...`, child process label
`snap.distrobox.toolboxd//container (enforce)`):
- `snap connections distrobox` shows `home distrobox:home :home`
  connected alongside `rootless-container`, `toolbox`, `wayland`,
  `x11`, `opengl`, `audio-playback` and the seed content slot.
- The generated parent `snap.distrobox.toolboxd` profile contains the
  `home` interface rules: read/write non-hidden files under `@{HOME}`,
  read-only traversal of `~/snap/`, and deny writes to `~/bin`.
- Inside the classic container, host `/home/<user>` is bind-mounted
  read-write and the child profile contains a broad `file,` rule
  (plus `network`, `capability`, `umount`, `mount`). Confirmed
  actual read/write access as uid 1000: read `.bashrc`, listed and
  read `.ssh/authorized_keys`, `.config`, `.local`, and
  `snap/distrobox/common`, created and removed files in `$HOME`,
  `.config` and `.ssh`, and created/removed a directory in `$HOME`.
  All host files were reached via their real `/home/chrb` paths.
- Conclusion: classic mode exposes host dotfiles and `~/snap` fully
  read/write inside the container despite the parent `home`
  interface policy, because mount visibility comes from the classic
  bind mount and the child profile's `file,` grants unrestricted
  access in that namespace. This is the documented reduced-isolation
  caveat for `classic`; non-classic profiles must use the private
  home.

Next-stage implementation: schema v2 with `default` (isolated
dotfiles + auto visible folders `Desktop`, `Documents`, `Downloads`,
`Music`, `Pictures`, `Public`, `Templates`, `Videos` with per-folder
`ro`/`rw`/remove and extra directory shares), `strict` (isolated
dotfiles, zero auto host folders), and `classic` (opt-in legacy full
host sharing, explicitly flagged reduced isolation). Old `isolated`
config/snapshot maps to `strict`; existing containers are not
auto-recreated. Shared directory validation, mountpoint stubs,
missing-directory handling, restart reconciliation, `shm_size`, and
the `ssh_agent` stub are implemented there.

Schema example (fresh config defaults; `default` lists the eight
visible folders as `home.shares` entries with relative `source` and
`mode: "rw"`; `strict` has `home.shares: []`; `classic` is
`{"preset":"classic","isolation":"reduced"}`). `home.shares` entries
accept a relative path under home or an absolute host directory under
the canonical real home, optional matching `target`, and
`mode` `ro`/`rw`. New fields: `shm_size: "512m"`, `ssh_agent:
{"enabled": false}` (true rejected until a mediated proxy exists).
Snapshots v2 store the effective profile kind under `profile`
(`default`/`strict`) with `sandbox` settings and `config_hash`; v1
snapshots (`profile: isolated`, `isolated` block) load for existing
containers. `--profile isolated` aliases `strict`. Non-classic
containers still use the existing rootless Podman direct create/exec,
private home, and filtered `xdg-dbus-proxy` flags/AppArmor rules
documented above (unchanged; child profile has zero dbus rules and no
host bus path).

Implementation commit: distrobox-snap `05fba68` (schema v2, share
validation/stubs/nested ordering, `shm_size` default `512m`,
`ssh_agent.enabled=false` stub with true rejected, v1 migration,
reconciliation). Snap artifact
`local-sources/distrobox-snap/distrobox_2.0.0-rc.5_amd64.snap` size
34,627,584 bytes sha256
`8981f174f79d9771628d901bd3baf679720607d9803bbad13d4e5987553028f0`.
Unit/race/vet/snapcraft passed. Reconciliation stores a config hash in
the v2 snapshot; any create-relevant config/share change recreates the
container from the same image on next start/enter, preserving the
private home but resetting the container rootfs (installed packages).
Legacy v1 snapshots, legacy `isolated` labels, classic, and unchanged
configs are never auto-recreated.

Independent live VM verification (fresh GNOME image, distrobox
`8981f174...`): default/strict/classic shape, auto visible folders and
matching paths, rw/rw-override/ro/remove/extra/nested/missing-dir
shares, stubs and warnings, schema validation rejections, v1 migration,
`shm_size` (512M/1G), `ssh_agent` rejection, host dotfile isolation,
sudo/apt without debconf Dialog warnings, export guard, seed import,
toolbox-shell/PTY/restart, filtered D-Bus allow/deny, no child bus
denials, Wayland mousepad with keyfile dconf isolation, renderD GPU,
PipeWire/Pulse playback, X11 off/opt-in, controllers/input absent,
nested-userns denial (`userns_create`), and portals off all passed.
Two defects were found:
- reconcile race: dbusproxy scanner could delete the proxy dir and
  per-container snapshot between `podman rm` and recreate, failing
  create with `statfs .../dbus-proxy/... ENOENT`;
- schema v2 serialized `"legacy": true` on a share bypassed
  path-preserving target validation (user config could mount Documents
  at `/work`).
Also minor latent `Creator.Create` profile mismatch and snapshot
normalization copy bug. Expected behavior noted: changing
`default_profile` between default/strict does not auto-recreate an
existing container (manual recreate needed); config/share
reconciliation resets container rootfs/packages while preserving
private home.

Follow-up fixes commit distrobox-snap `f3f0fe4`: per-container flock
at `$SNAP_USER_COMMON/locks/<container>.lock` held across create,
`podman rm -f`/recreate and snapshot write, with non-blocking scanner
skip and stale-lock recovery; `Share.Legacy` is unexported/internal
only so v2 config rejects `legacy`/non-path-preserving targets; v1
migration still preserved in memory; `Creator.Create` profile default
fixed; snapshot validation normalizes values; `create --help` works.
Rebuilt snap size 34,635,776 bytes sha256
`e1658248afc48103ed1f6d608ef4b658bb910b5b79e3d2c2efc790d3247cf207`.

Targeted live recheck (fresh GNOME image with `e1658248...`, MAC
52:54:00:a1:b2:e8) passed:
- Reconcile race fixed: share/shm changes via toolboxd and CLI
  recreated successfully with proxy dir/socket and lock inode intact,
  snapshot hash updated, private home preserved; six rapid toggles
  across scanner ticks had no errors. Manual `podman rm -f` cleaned
  snapshot/proxy after scanner tick; held lock skipped cleanup and
  recovered after `kill -9`; blocked create recovered after holder
  kill. Unchanged config did not recreate.
- v2 `legacy:true` rejected as unknown field; v2 `/opt/foo` target
  rejected; explicit matching target accepted. v1 path-preserving
  config creates; v1 non-path-preserving new v2 container refused;
  existing v1 snapshot with legacy target enters unchanged.
- `create --help`/`-h` works for default/strict/classic; switching
  `default_profile` default↔strict leaves existing container kind/ID
  unchanged.
- Smoke regression passed: auto visible folders, host dotfile
  isolation, strict zero-auto-mount, classic opt-in, sudo/apt without
  debconf Dialog warnings, filtered D-Bus allow/deny and child zero
  dbus denials.
Unverified: killing toolboxd mid-reconcile (stale-lock recovery tested
via external flock holder killed with -9); GUI/GPU/browser items were
not rerun in the follow-up but passed in the first live run. The GNOME
runtime snap used in verification is current `f568f428...` (previous
recorded `1f031e0b...` artifact was not present; unrelated to this
change). No source changes outside `distrobox-snap`; main issue file
only.

Remaining gaps/caveats:
- Reconciliation recreates the container from the same image on any
  create-relevant config/share change, preserving private home but
  resetting container rootfs and installed packages; experimental
  `crun mounts add/remove` left as future live-update option.
- Changing `default_profile` between `default`/`strict` does not
  auto-recreate an existing container; manual recreate needed.
- Legacy v1 configs with non-path-preserving share targets load but
  cannot create new v2 containers; update targets or use classic.
- Browser nested sandboxes still denied `userns_create`; no real
  browser package in Ubuntu 26.04 aside from snap transition stubs;
  portals/document portal stay off with known identity/FUSE blockers.
- Visible Wayland pixels not captured in headless VM (mousepad ran
  with Wayland env and keyfile GSettings); software GPU tested
  (virtio-gpu/virgl + llvmpipe Vulkan, GBM/surfaceless EGL failed);
  hardware GPU and live controllers unverified.
- Lock files remain in `$SNAP_USER_COMMON/locks/` after attempts
  (stable-inode by design, benign). `StatusNotifierWatcher`/MPRIS live
  receiver coverage and KDE session rules remain as above.

Follow-up fixes (2026-12-18):
- distrobox-snap `e4235b2` fixes the isolated prompt: the upstream
  Distrobox `/run/.toolboxenv` PS1 override (package emoji) is gated
  off when `/run/.distrobox.isolated` exists, and the existing
  whole-tree `/etc/skel` seeding loop now runs for isolated homes
  (`.bashrc`, `.profile`, `.bash_logout`, only-if-absent, ownership
  preserved). Isolated containers therefore use the standard Ubuntu
  prompt. Rebuilt snap size 34,635,776 bytes sha256
  `30a0bfe93dbb46077b9cd7d3fd2f983a950e8e6490d1c3ebf8a87101612951a3`.
  Existing containers need recreate to regenerate
  `/etc/profile.d/distrobox_profile.sh`.
- ubuntu-toolbox-seed `e1899a9` removes the stale `/home/ubuntu`
  directory inherited from the stock `docker.io/library/ubuntu:26.04`
  base image (keeping `/home` and ubuntu passwd/group entries), with
  build-time and `verify-seed.sh` assertions. New seed snap size
  38,924,288 bytes sha256
  `770138676a9d13882f557bb17d2be9dcca8fb234ae8a5e7a85e0153aeaa4ccb0`;
  new image ID `c40f4efd5c67...`, layer digest `a00075d0bfda...`.
  Existing containers/imports from the old seed keep `/home/ubuntu`
  until refreshed/recreated.
- Fresh-VM verification of both fixes passed: new seed image imported
  (ID `c40f4efd...`), container `/home` has only `/home/tester` and
  `/home/ubuntu` is absent; private home has seeded `.bashrc`,
  `.profile`, `.bash_logout` matching `/etc/skel`, owned by
  tester:ubuntu, without copying host `.bashrc`; PTY prompt is standard
  Ubuntu colored `tester@ubuntu:~$` with zero `📦` bytes and the
  isolated profile script PS1 block is gated off; private home/dotfiles
  persist across restart; visible folders, host isolation, filtered
  D-Bus, sudo env retention and apt with no Dialog warnings all
  regressed cleanly.
- ubuntu-toolbox-seed `5dbf5f0`/`b8893e3` add snap guards to new
  seed images. Ubuntu's `thunderbird` and `chromium-browser` packages
  are snap-transition stubs with `Pre-Depends: snapd`, and snapd
  cannot run in the rootless container. An APT protocol-v2
  `DPkg::Pre-Install-Pkgs` hook
  (`/usr/local/libexec/toolbox-apt-guard`, enabled by
  `/etc/apt/apt.conf.d/00toolbox-no-snap`) refuses transactions that
  install/upgrade `snapd` and points to App Center and Console (the
  host terminal). `/usr/local/bin/snap` is an executable explainer
  that exits 1 and never runs snapd; it shadows `/usr/bin/snap` in
  both `PATH` and sudo `secure_path`. Containerfile syntax checks,
  `verify-seed.sh` checks for the files/modes/contents, and README
  notes are included. New seed snap size 38,924,288 bytes sha256
  `a4c8cc9141390e2252456483be4af9f649f14f1d2a2fdd99484c4a13722446c4`;
  image ID `e1de3b0fa8d8...`, layer digest `72fd17e6741e...`.
  Verified in the built image: `command -v snap` resolves to
  `/usr/local/bin/snap` directly and via sudo; `snap install
  thunderbird` exits 1 with the message; apt install `hello` succeeds;
  apt install `thunderbird` or `snapd` exits 100 at the hook with the
  explanation and leaves snapd uninstalled. Extracted snap payload
  matches `seed/` and passes `verify-seed.sh`. Updated
  `snaps/ubuntu-toolbox-seed.snap` and its `.build-state` stamp.
  Caveats: direct `dpkg -i snapd` bypasses the APT hook (the snap
  explainer still catches `snap` invocations); existing containers
  keep the old rootfs until recreated; the message currently names
  the existing `Console` desktop entry (no UI rename in this change).
- ubuntu-toolbox-seed `9aa78d1`/`ffda406` move the snap gate before
  downloads and handle empty package lists. The earlier
  `DPkg::Pre-Install-Pkgs` hook runs only after APT has downloaded the
  whole transaction (`apt install firefox` fetched 82 snapd
  dependencies before refusing). Add a `snapd` priority `-1` pin
  (`/etc/apt/preferences.d/00toolbox-no-snap`) so resolution fails
  before downloads even outside the wrappers. Add
  `/usr/local/bin/apt` and `/usr/local/bin/apt-get` wrappers calling
  `/usr/local/libexec/toolbox-apt-preflight`: for install/upgrade-type
  commands they first report empty package lists (`Run 'sudo apt
  update' first...`) instead of APT's "Unable to locate package", then
  run the real binary with `--simulate` and the same arguments and
  print the App Center/Console explanation with exit 100 if the
  output mentions snapd, otherwise `exec` the real command. Explicit
  `-s`/`--simulate` and help/version flags pass through; ordinary
  `apt update`, `apt-cache`, and removals are untouched. The hook and
  `snap` explainer remain as fallbacks. Verified in the built image:
  direct and sudo PATH resolve to the wrappers; fresh
  `apt-get install hello` shows the friendly update message with no
  downloads; `apt-get install --help` works; after `apt-get update`,
  `hello` installs normally while `apt`/`apt-get install` of
  `firefox`, `thunderbird`, `chromium-browser`, or `snapd` exits 100
  with the snapd message and zero `.deb` files fetched; explicit
  simulation and absolute `/usr/bin/apt-get` bypass the wrapper and
  hit the pin's generic solver error with no downloads; snapd is not
  installed. Extracted snap payload matches `seed/` and passes
  `verify-seed.sh`. New seed snap size 38,936,576 bytes sha256
  `81470fc49031e884ac19687f9989f3d5b539bbb728b70d748e5f9ba89f504982`;
  image ID `41b8deea4e62...`, layer digest `2612e963618b...`. Updated
  `snaps/ubuntu-toolbox-seed.snap` and its `.build-state` stamp.
  Caveats: absolute `/usr/bin/apt-get` and other APT frontends get the
  pin's generic unmet-dependency error rather than the friendly text;
  explicit `-s` or `--help` passes through; direct `dpkg -i` bypasses
  the APT guards (the `snap` explainer still catches `snap`); existing
  containers keep the old rootfs until recreated from the refreshed
  seed. No full desktop VM rebuild was run for this increment.
- Ubuntu 26.04 archive survey for snap-transition packages: the only
  top-level packages with `Pre-Depends: snapd` are `chromium-browser`,
  `firefox`, `thunderbird`, and `fwupd-snap` (`fwupd` itself remains a
  real deb). Related stubs include `chromium-browser-l10n`,
  `chromium-chromedriver`, `chromium-codecs-ffmpeg*`, 93
  `firefox-locale-*`, and 82 `thunderbird-locale-*` packages;
  `lxd-installer` is a separate wrapper that installs the LXD snap on
  demand. ubuntu-toolbox-seed `183e175`/`b63c809` changes the APT and
  snap guidance to non-exhaustive examples ("Applications such as
  Chromium, Firefox, Thunderbird, and fwupd are distributed as snaps")
  and names Ubuntu Core Desktop at the end. New seed snap size
  38,940,672 bytes sha256
  `1077ae12690cef57a8eac5084e5d499d250b325817cfeed13f756b5e04402656`;
  image ID `b285d42b5d1e...`, layer digest `eeee93b30be5...`. Verified
  in the built image that both `apt install firefox` and `snap install
  thunderbird` print the new guidance ending in Ubuntu Core Desktop;
  extracted snap passes `verify-seed.sh`. Updated
  `snaps/ubuntu-toolbox-seed.snap` and `.build-state`. Note the
  dependency-free `chromium-codecs-ffmpeg*` stubs and `lxd-installer`
  are not blocked by the snapd guard.
- Ubuntu Core Shell naming and branding:
  - ubuntu-desktop-session-snap `3741b66`/`69c0ed3` renames the host
    entry to Ubuntu Core Shell, hides it with `NoDisplay=true`, adds a
    distinct SVG icon (`org.ubuntu.UbuntuCoreShell`), seeds a one-shot
    `Ctrl+Alt+Shift+T` custom media-keys binding via
    `seed-core-shell-keybinding.sh` (preserves existing bindings,
    read-back checked, user changes not overwritten), and sets
    `--class=UbuntuCoreShell` / `StartupWMClass=UbuntuCoreShell`
    (ineffective for GNOME Shell app grouping under Wayland, see
    below). `core-shell` launches the session GNOME Terminal with
    `/usr/bin/admin-console`.
    `admin-console` forwards arguments to SSH and prints its
    identity/device-impact reminder only for interactive shells (no
    args, tty stdin/stdout). Static/behavioral/seeder tests and CI lists
    updated; all session host tests, desktop-file-validate and
    shellcheck pass. Rebuilt snap sha256
    `67a3835ecf8324f5882eb3109194a728ae7403325d4f4567721270f74eb8287e`.
  - core-base-desktop `de8c9ef` overrides the desktop variant's
    `/usr/lib/motd.d/50-default`, `/etc/issue`, and `/etc/issue.net`
    with Ubuntu Core Desktop text (the MOTD welcome and docs link,
    without the generic pre-built/gemma4 example). Hook test 016
    accepts the desktop text and retains the stock check for
    non-desktop builds. Rebuilt variant sha256
    `519231e8c6bd537f2793e889ef5431ece3cfdcc4cddf8578380236a71b8bc2cf`.
  - ubuntu-toolbox-seed `c3bbb18`/`ba58934` updates the snap explainer
    and APT guard/preflight messages to say `open Ubuntu Core Shell
    (Ctrl+Alt+Shift+T) ... Ubuntu Core Desktop`; `verify-seed.sh` and
    README updated. Rebuilt seed snap size 38,940,672 bytes sha256
    `2fbe5419b1b30a35d57aab9ea7dddff5141cab518d764a8455211fde5f4384f5`;
    image ID `c1711bb8c09c...`, layer digest `7a986e120814...`.
    Updated `snaps/` cache and `.build-state`. Main repo `fff6083`
    removes the old build.sh fallback that seeded a stale host
    `/usr/bin/admin-console` and `Console` desktop entry into the
    rootfs.
  - Fresh-VM verification of the first pass passed: app grid/search
    hides Ubuntu Core Shell; Terminal/Ctrl+Alt+T still enters the
    container with no host banner; Ctrl+Alt+Shift+T launches the host
    shell with the exact reminder and password prompt; custom binding
    seeding preserves existing bindings and respects later user
    changes/removal; interactive host login shows the Ubuntu Core
    Desktop MOTD, non-interactive SSH/admin-console has no reminder;
    fresh-container snap/APT messages show Ubuntu Core Shell and the
    shortcut with no package downloads; no new AppArmor denials. The
    follow-up VM check confirmed the same behavior with commit
    `69c0ed3`, confirmed the host rootfs no longer has the stale
    admin-console/desktop files, and confirmed the remaining icon
    limitation: GNOME Shell Looking Glass reports the window as
    `wmclass: org.gnome.Terminal`, `app: org.gnome.Terminal.desktop`,
    so the dock groups it under Terminal's icon despite the distinct
    desktop-entry icon and SVG (Gtk.IconTheme finds the icon). A truly
    distinct running-window icon would need a separate GNOME Terminal
    server app ID and D-Bus service; that larger change is left as a
    known gap.
  - SSH production defaults remain in
    `20261218-production-image-build-and-ssh-defaults.md`; this
    increment leaves the developer SSH configuration unchanged.

## Shared-only default profile (2026-12-18)

Minimal follow-up after rejecting the large management/GUI proposal:
default containers share only host `~/Shared` read-write. No migration
logic, schema bump, per-container config model, Settings socket/panel,
or snapd changes. Existing developer containers/configs are disposable.

- distrobox-snap `1b82209` changes `DefaultHomeShares()` to only
  `Shared` rw at `/home/<user>/Shared`; strict stays `[]`; classic
  unchanged.
- Default-profile create ensures host `~/Shared` exists as a real
  directory (0755 if created; existing symlink or non-directory is
  rejected).
- Fresh private container homes seed `.config/user-dirs.conf`
  (`enabled=False`) and `.config/user-dirs.dirs` (all unused XDG dirs
  `"$HOME"`; `XDG_DOWNLOAD_DIR="$HOME/Shared"` when `Shared` is a
  configured share, otherwise `"$HOME"`). No XDG folders are created and
  existing homes' XDG files are not rewritten. Seeding rejects symlinked
  `.config` or target files and does not write through symlinks.
- On recreate/reconcile with changed shares, removed share stubs under
  `$SNAP_USER_COMMON/homes/<slug>` are removed with non-recursive `rmdir`
  only, deepest-first; non-empty directories and host paths are left
  untouched. Path traversal and symlink components are never followed.
- Rebuilt snap `snaps/distrobox.snap` size 34,648,064 bytes sha256
  `fc26eafd99630d50067bb77211f2e61fdc975b21019d6de7a7e1cb33d78b4629`
  (updated `.build-state`). `go test ./...` and `go vet ./...` pass.
- Fresh-VM verification (MAC `52:54:00:7e:5b:18`, disposable image)
  passed: guest snap sha matches; default container auto-created with
  host `~/Shared` created 0755; inside `ls -la ~` shows only `Shared`
  among non-hidden entries; `Shared` mount sourced from host and bytes
  written in-container appear on host; `mountinfo`/`podman inspect` show
  only private home + `Shared` host mounts (no Desktop/Documents/
  Downloads/Music/Pictures/Public/Templates/Videos); XDG files exact.
  The seed image has no `xdg-user-dirs-update`/`xdg-user-dir` binaries,
  so direct xdg tool execution was not possible; files and absence of
  XDG dirs were verified directly. Strict container has empty non-hidden
  home, no Shared stub/mount, and `XDG_DOWNLOAD_DIR="$HOME"`. Recreate
  test with default shares changed to host `~/Projects` removed the empty
  private `Shared` stub, did not remount Shared, preserved a private-home
  sentinel file, and left host `~/Shared` plus its files untouched.
  Terminal/toolbox, filtered D-Bus, seed import, and no-new-AppArmor-
  denial regressions passed (only known benign podman probe denials).
- Known gaps kept out of this increment: no migration from an old
  `toolbox-profile.json` with the eight stock shares (delete config /
  rebuild dev VM to reset); existing reconcile still auto-recreates on
  share config changes and resets the container rootfs/packages while
  preserving the private home.

## Alternative terminal snaps: Terminator and Ptyxis (2026-12-18)

Implemented and verified two strict terminal snaps against the existing
`ubuntu` container. They reuse the existing toolboxd/toolbox-shell/`toolbox`
interface; no new broker, daemon, protocol or container selection was added.

- `distrobox-snap` `07ff292` accepts numeric `VTE_VERSION` in the toolbox
  environment allowlist; `f20635f` passes it through the isolated
  `BuildExecEnv` allowlist. `a4a828d` fixes orphaned container shells: each
  sandbox session is tagged with a server-generated `TOOLBOX_SESSION_ID`,
  and after a session ends `toolboxd` runs a short `podman exec` cleanup
  that sends SIGTERM/SIGKILL to processes carrying that token. Killing the
  local `podman exec` client otherwise leaves the container-side bash and
  exec conmon alive. Final snap 34,652,160 bytes sha256
  `f95b67dfefdc5555ba451b2c46c30c8903e0189ca3b151bfe5aef3f4326181a8`;
  `go test ./...` and `go vet ./...` pass.
- `ubuntu-toolbox-seed` `009454c` installs `libvte-2.91-common` and adds
  `/etc/profile.d/vte-ubuntu-toolbox.sh`, which emits legacy OSC 777
  container push/pop termprops (`ubuntu`/`distrobox`) on interactive shells
  and pops on EXIT. The package supplies vte-2.91.sh (OSC 7 and VTE shell
  integration); it is not an OSC 777 implementation. Image has 95 packages
  (`57f07ebc3604...`, layer `5821e4e02de3...`); seed snap
  38,961,152 bytes sha256
  `b147a93382deba348f4de6b165ff9a6fc081c3ff0f3fc4964786cc9943b4ae58`.
  README updated in `f4eaadd`/`1d87ad1`.
- `desktop-snaps` `e043ded` adds `recipes/ptyxis` (upstream 50.1, strict
  core26, seeds first default profile with `use-custom-command` and
  `/snap/ptyxis/current/bin/ptyxis-shell` only when no profile exists; stages
  `libvte-2.91-gtk4-0`; patches ptyxis-agent to skip systemd-run scopes when
  `SNAP` is set and drops `-Werror=redundant-decls` for current glibc
  headers) and updates `recipes/terminator` with the `toolbox` plug, a
  snap-private default config seeded only when absent, a snap-local
  toolbox-shell fallback wrapper, and `--no-dbus` standalone startup because
  Terminator's dynamic session-bus name cannot be owned by a strict snap.
  `911cab3` sets `VTE_VERSION=8400` in the wrapper because Terminator's VTE
  child environment carries only its explicit envv list.
  `a1f1dc8` documents both recipes. Built snaps: terminator 1,142,784 bytes
  sha256 `a3753e949467a5ffdf289f73af4242189423269dbac440d70e4dc3743aa15f32`;
  ptyxis 70,836,224 bytes sha256
  `f9d28af669a77149b958c7210b2e262c53c36321a50d60854a8188c972f5053a`.
- Fresh disposable VM verification (MAC `52:54:00:7e:5b:19`, rebuilt image
  with the above cached snaps): manually installed both strict snaps and
  connected `toolbox`, `desktop`, `wayland`, `x11` to the session slots.
  Terminator opened the container shell (`hostname`=`ubuntu`), created
  split and tab shells (three `toolbox-shell` processes), handled Ctrl-C,
  Ctrl-Z, `jobs`, `fg`, and repainted after maximize (title size 65x24 ->
  64x51, `stty size` 51 64); `cd /tmp` updated the title. Ptyxis seeded its
  default profile and opened the container shell, created another tab and
  new window, handled Ctrl-C/Ctrl-Z/`jobs`/`fg`/`hostname`, and resized to
  `stty size` 53 64 after maximize.
  Disconnecting the `toolbox` plug made both launch a snap-local fallback
  shell with a clear message and no dead window. Killing Terminator/Ptyxis
  cleanly removed container bash processes (only the container init conmon
  remains). `toolboxd` podman exec args included
  `--env=VTE_VERSION=8400`; `podman exec --env=VTE_VERSION=8400 ubuntu
  /usr/bin/bash -l -c ...` confirmed the value reaches login shells.
- Known gaps/limits: X11 remains off by default (`display.x11=false`), so
  `xeyes` is not available without opting in and recreating (which resets
  installed packages); audio and installing vim/htop inside the minimal seed
  were not tested in this increment. Terminator runs without its dynamic
  D-Bus IPC (`--no-dbus`, so no `remotinator`/single-instance forwarding)
  and its default `custom_command` takes precedence over layout commands.
  Ptyxis runs without systemd scopes and without Podman container discovery;
  it has tabs/windows, not split panes. Neither snap is the default terminal
  and store publishing remains (a later commit wires optional inclusion and
  gadget connections into dev images; see Resolution). Existing dev
  VMs/containers need the old profile/container rebuilt; snap
  refresh of distrobox while its container runs still fails stopping
  toolboxd because the container init conmon stays in the service cgroup
  (pre-existing). Other containers remain deferred.

## Related issues

- `20260922-split-core26-desktop-base-snap.md` — base/session split
  whose outcome the invariants constrain.
- `20260918-bwrap-userns-create-denied.md` — user-namespace
  behaviour in the confined session.
- `20261120-snapd-per-user-private-tmpfs.md` — snap-private `/tmp`
  and shared X11 socket path issues.

## Resolution (2026-12-18)

The rootless Podman/Distrobox toolbox environment, offline seed content
snap, default container terminal and Ubuntu Core Shell host terminal are
implemented and verified. The dev image auto-includes and gadget-connects
the strict Terminator and Ptyxis snaps when present; they are not the
default terminal.

Final pieces beyond the progress logs above:

- Main repo `6b5bcd2` wires the terminal gadget connections (toolbox,
  desktop, wayland/x11, content providers) and adds `gnome-core26` and
  `mesa-2604` prerequisites to the dev model. `go-build` passes the
  newest arch-matching desktop-snaps builds unless an explicit `--snap`
  wins.
- desktop-snaps `ce6da7b` stages `fonts-ubuntu` in both terminal snaps
  because gnome-core26 omits it (upstream `ubuntu/gnome-sdk#401`), and
  `ad00bca` switches Terminator to upstream's scalable SVG snap icon.
- CI wiring moved the toolchain to `canonical/distrobox-snap` and
  `canonical/ubuntu-toolbox-seed`, both created with build-and-publish
  workflows for their `desktop-26-latest` assets. The snapd,
  core-base-desktop, gnome-desktop-runtime and
  ubuntu-desktop-session-snap `desktop/26` changes were pushed so image
  CI picks up the default terminal and Ubuntu Core Shell.
- Fresh-VM verification covered the auto-wired terminals; live VM tests
  confirmed the font and icon fixes and working container display
  (`gnome-calculator` and `wev`). The CI image boot gate continues to
  verify session startup.

Deferred/out of scope: additional containers and management UI,
in-container exported terminals, other terminal snaps and per-pane CWD
inheritance, audio/vim/htop checks, X11 default off, distrobox refresh
while its container runs, store publishing, arm64 seed support, bitmap
fonts and desktop icons for container GUI apps.
