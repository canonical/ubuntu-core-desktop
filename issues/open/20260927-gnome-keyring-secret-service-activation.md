# GNOME Keyring Secret Service is not available in the desktop session

## Impact / Priority

Medium. The user-visible impact has not yet been confirmed with a real
application. Apps that rely on the Secret Service may be unable to save
or retrieve credentials; reproduce this with an actual credential-using
app before estimating the impact more precisely.

## Context

On the Core Desktop GNOME VM, the systemd user
`gnome-keyring-daemon.socket` and `.service` units were disabled and
inactive even though they are wanted by `graphical-session-pre.target`.
The PAM-launched `gnome-keyring-daemon` logged that it unlocked the login
keyring, but this was a separate process from the systemd-managed daemon.

As a diagnostic, `systemctl --user enable --now
gnome-keyring-daemon.socket` was run. Afterwards, `org.freedesktop.secrets`
and `org.freedesktop.impl.portal.Secret` were still activatable with no
owner. Enabling the socket did not change the separate xdg-desktop-portal
startup delay tracked in
`20260926-portal-realtimekit-pipewire-startup-delay.md`.

## Next steps

1. On a fresh boot, determine why the user socket/service are not
   started by `graphical-session-pre.target` and whether the PAM-launched
   and systemd-managed daemons are configured to conflict.
2. Use an actual application that saves or retrieves a credential to
   verify the end-user failure, then check D-Bus ownership for
   `org.freedesktop.secrets` and test recovery after correcting unit
   activation.

## Update (2026-11-27): the activation path now exists; one live check left

This file's diagnosis (units disabled, `org.freedesktop.secrets`
"activatable with no owner") predates the keyring wiring that landed in
the desktop base on 2026-11-08. The base now ships, and the built
squashfs contains:

- `/usr/share/dbus-1/services/org.freedesktop.secrets.service` with
  `Exec=/snap/bin/ubuntu-desktop-session.gnome-keyring-daemon --start
  --foreground --components=secrets` and
  `AssumedAppArmorLabel=snap.ubuntu-desktop-session.gnome-keyring-daemon`
  - so a Secret Service client now D-Bus-activates the confined, snap-
  routed daemon instead of a unit that is merely "activatable".
- `gnome-keyring-daemon.service` plus `.socket` and a
  `core-override.conf` that swaps `ExecStart=` to the same snap app
  (`ConditionGroup=!gdm` keeps it out of the greeter session), next to
  the private/system prompter service files.

That addresses the defect as stated. What is NOT done is step 2's
end-to-end check (a real credential-using app, then confirm
`org.freedesktop.secrets` gains an owner) - but that is exactly the
functional verification `20261108-check-gnome-keyring-pam-handoff.md`
exists to do, together with the unlock-prompt behaviour. This file
stays open only until that check runs; if the handoff item passes,
close this one with it. If activation still fails with the files
present, the useful evidence is which Exec= the session bus actually
tried and whether the `desktop`-plug-connected app can reach the snap's
`dbus-freedesktop-secrets` slot.

## Update (2026-12-19): activation works, Secret Service still unreachable

Live test on a freshly built preseeded GNOME image with a password-login
account (see `20261108-check-gnome-keyring-pam-handoff.md`):

- The D-Bus service now activates the snap daemon and
  `org.freedesktop.secrets` gains an owner (pid of
  `gnome-keyring-daemon --start --foreground --components=secrets`), so
  the "activatable with no owner" symptom is gone.
- The daemon is still not usable end to end. It runs with snap-privatized
  `XDG_RUNTIME_DIR=/run/user/1000/snap.ubuntu-desktop-session` and
  `XDG_DATA_HOME=.../snap/ubuntu-desktop-session/common/.local/share`, so
  it misses the PAM daemon's `/run/user/1000/keyring/control`, starts a
  second daemon with an empty keyring store, and exposes no default
  collection (`ReadAlias("default")` returns `/`).
- Its AppArmor profile denies client calls: the
  `dbus-freedesktop-secrets` slot has no connected plug, so no receive
  rules are generated, and an unconfined Secret Service client gets
  `org.freedesktop.DBus.Error.AccessDenied` (daemon-side
  `mask="receive"` denial).
- `snap connections` shows
  `ubuntu-desktop-session:dbus-freedesktop-secrets` unconnected.
  `password-manager-service` has no slot at all on this image (`snap
  connect chromium:password-manager-service` fails with `snap "snapd"
  has no "password-manager-service" interface slots`), so a
  store-installed Chromium cannot reach the service either.
- The portal Secret slot (`dbus-portal-secret` ->
  `dbus-freedesktop-impl-portal-secret`) is the only connected D-Bus
  slot; the direct `org.freedesktop.secrets` API used by libsecret apps
  has no working path.

The daemon's own code works: started manually with the real
`XDG_RUNTIME_DIR` and `XDG_DATA_HOME` after a `--daemonize --login`
daemon unlocked the login keyring, it creates `login.keyring`, owns
`org.freedesktop.secrets`, and a Secret Service client creates, reads
and deletes an item with no unlock prompt.

Keep open: the activation files exist but Secret Service is still
unavailable to apps. The remaining work is the daemon environment and
reachability: use the real runtime/data dirs (or the PAM daemon's
control socket), and allow clients on the `org.freedesktop.secrets`
slot (including a `password-manager-service` slot for confined snaps).
