# First initial-setup session times out and provd keeps the old session path

## Impact / Priority

High on arm64 first boot: the machine can end with **no usable wizard**.
The first `gnome-initial-setup` session (c1) fails after ~3 minutes
(`GdmDisplay: Session never registered, failing`), GDM starts c2 with a
new dynamic user (`gnome-initial-setup-2`), but `provd` still binds its
socket under the c1 user's home
(`/run/gdm3/home/gnome-initial-setup/desktop-provision/init.socket`),
fails with ENOENT, and the real `ubuntu_init` never starts. The launcher
wrapper waits forever for `init.socket`, so the provisioning UI is
absent even though the shell session is alive.

This is separate from the gjs GC crash
(`20261211-arm64-wizard-shell-gc-crash.md`) and the networkd/NM race
(`20261211-first-boot-networkd-networkmanager-race.md`). It was masked
by the old gate assertion: `pgrep -f ubuntu_init` matched the `sh`
launcher wrapper, so runs 2/3 "passed" with `ubuntu_init` procs = 0.

## Evidence (run 48719547038, strict gate)

- c1 `gnome-initial-setup` opened 05:45:18; at 05:48:19 GDM logged
  `GdmDisplay: Session never registered, failing` twice; c2 opened
  05:48:25 and survived to the gate timeout.
- Serial: `Failed to start org.gnome.Shell@initial-setup.service -
  GNOME Shell.` at kernel 1542.1, then a burst of `Failed to start
  dbus.service - D-Bus User Message Bus.`
- No SIGSEGV/`status=11`/`terminated abnormally` line; `coredumpctl
  list` empty; no core. So this is not the gjs crash.
- `provd` repeatedly: `can't create daemon: listen unix
  /run/gdm3/home/gnome-initial-setup/desktop-provision/init.socket:
  bind: no such file or directory`, while the active session user is
  `gnome-initial-setup-2`.
- Gate: `pgrep -xc ubuntu_init` = 0 every iteration; only the launcher
  wrapper (`sh -c ... until [ -S ...init.socket ] ...`) is alive.
  Assertions: wizard seat0, `gnome-initial-setup` procs 3,
  `ubuntu_init` procs 0.

Run 1 (`48702676625`) had a clean c1 and the real `ubuntu_init`, so the
c1 timeout is intermittent; runs 2-4 reproduced it.

## Two problems

1. **Why does c1 fail to register within GDM's ~3 minute timeout?**
   The shell is alive (no crash); the session manager/registration path
   is slow or stuck. The amd64 crash reproduction had the shell's main
   thread in `g_dbus_connection_send_message_with_reply_sync` ->
   `org.gnome.SessionManager.Setenv` inside `meta_context_start`, i.e.
   waiting on the session manager.
2. **provd's socket path is not re-derived for the new session user**
   (or the stale `desktop-provision` dir blocks the bind). Related:
   `20260916-provd-stale-desktop-provision-dir-blocks-gdm-restart.md`
   (known; workaround `rm -rf`; fix direction uid-namespaced path or
   cleanup on session end).

## Fix direction

- `provd`: use the current session's home (or a uid-namespaced path)
  and recreate the directory on start; never keep the previous
  session's path. Likely in `ubuntu-desktop-provision`.
- Session registration: find why the session manager does not answer
  `Setenv`/registration within 3 minutes under TCG; either start and
  register earlier or repair/extend the timeout. Capture the user-unit
  journal on failure (the gate now has the commands in the pass diag;
  add them to the failure diag too).
- Gate: `pgrep -xc ubuntu_init` (fixed on `arm64-first-boot-fixes`,
  commit `ccdc3d8`) so the wrapper cannot satisfy the assertion.

## Fixes (merged 2026-12-11)

1. **Session registration timeout.** The `@initial-setup` shell unit is
   `Type=notify` with systemd's default 90 s `TimeoutStartSec`. On a
   cold arm64 TCG boot the shell reaches
   `LoginManager.registerSessionWithGDM()` (late in `_initializeUI`,
   after the app system and extensions) after 90 s; systemd fails the
   unit, `OnFailure=gnome-session-shutdown.target` ends the session,
   and GDM logs "Session never registered" and starts c2. Fix:
   `TimeoutStartSec=300` on the `@initial-setup` instance only
   (`core-base-desktop` PR #99, merged `8f668d3`). Verified on amd64
   with a 150 s artificial delay: stock fails at 90 s, patched
   registers and survives; a finite value keeps the hung-shell
   fallback.
2. **provd socket path.** provd's compiled-in default names the first
   dynamic wizard account; the snap's `provd-run` system-files grant
   was one literal account directory; and the UI hardcoded the same
   path. Fixes:
   - `core-base-desktop` PR #98 (merged `487b05c`):
     `Environment=PROVD_PATHS_SOCKET=%h/desktop-provision/init.socket`
     in the provd user-unit drop-in, so the session manager supplies
     the current session's path.
   - `canonical/provd-snap` PR #2 (merged `e6355cc`): grant
     `/run/gdm3/home` instead of one account directory (system-files
     cannot express a per-session name).
   - `ubuntu-desktop-provision` PR #1 (merged `9383f87`): the UI
     derives the socket from `$HOME`, with the old path as fallback.
   Verified on amd64: before, after a GDM restart provd bound the dead
   c1 path and `pgrep -xc ubuntu_init` was 0; after, provd serves
   `/run/gdm3/home/gnome-initial-setup-2/desktop-provision/init.socket`,
   `pgrep -xc ubuntu_init` is 1, and the UI window exists and connects.

## Final verification (run 48768049797, 2026-12-11)

Production `desktop-26-latest` assets, no snap overrides, tier B
**PASS**:

- c1 registered at 11:22:47 and survived to the verdict; no c2, no
  `Session never registered`, no `maximum number of display failures`.
  The shell start took 97 s (`Started` 11:25:51), under the new 300 s
  timeout - the old 90 s default would have killed it.
- `pgrep -xc ubuntu_init` = 1, real
  `/snap/ubuntu-desktop-init/current/bin/ubuntu_init` (PID 11685), and
  the UI's D-Bus objects `/com/canonical/ubuntu_init` and `/window/1`
  exist.
- provd logged `Serving GRPC requests on
  /run/gdm3/home/gnome-initial-setup/desktop-provision/init.socket`;
  the active user matches the socket path.
- No coredumps/SIGSEGV; NM owns `enp0s4` (`netplan-all-en`),
  `10.0.2.15/24`, default via `10.0.2.2`; all gate assertions pass.

Residual: one TCG run, no real arm64 hardware or reboot; the c2
fallback path is not exercised by this run (the provd `PROVD_PATHS_SOCKET`
fix covers it, but a GDM-restart gate leg would be needed to prove it
end to end); full user creation/provisioning is not exercised.

## Status

FIXED 2026-12-11. Both sub-problems are merged, published, and verified
by the strict arm64 gate on the production asset set. The gate now
asserts the real `ubuntu_init` comm, so the launcher wrapper can no
longer satisfy it.
