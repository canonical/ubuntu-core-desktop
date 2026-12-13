# Myna/session D-Bus integration anomalies

## Impact / Priority

Medium. Myna dictation works end to end, but several secondary
paths are denied or fall back: notification toasts, the
xdg-desktop-portal Realtime/Properties calls, the snap.myna.status
bus connection, and the GTK4 field-app target. Dictation itself is
unaffected; the user loses toast feedback and some portal features.

## Context

The end-to-end verification in
`20261211-verify-myna-dictation-in-vm.md` found:

- Myna notification toasts are AppArmor-denied between
  `snap.myna.myna` and `gnome-shell-notifications`.
- `xdg-desktop-portal` Realtime/Properties calls are denied both
  ways; Myna falls back to non-realtime.
- `snap.myna.status` cannot connect to `/run/user/<uid>/bus` (the
  profile only allows the snap-private runtime dir).
- The GTK4 field app cannot own `com.canonical.Myna.E2eField`
  under the confined session profile; the terminal target was
  used.
- Stale IBus sockets accumulate across reboots (the daemon uses a
  fresh UUID each start and does not clean old sockets).
- `myna.install-shortcut` cannot read the session's dconf
  database: it looks for `/home/<user>/.config/dconf/user`, but the
  confined session keeps dconf in its private
  `$SNAP_USER_COMMON/.config`. It prints "not touching keybindings"
  and suggests binding the shortcut by hand.
- When it does create the shortcut (as it did in the test VM), it
  writes `/snap/bin/myna.toggle` as the command. That invokes
  `snap run` from the confined session and fails with
  "cannot join mount namespace of pid 1: Operation not permitted"
  because the session's seccomp filter is inherited by
  `snap-confine`. The shortcut must use the privileged desktop
  launcher instead:
  `/usr/bin/snap routine desktop-launch --desktop
  /var/lib/snapd/desktop/applications/myna_toggle.desktop`.
- Synthetic-voice ASR variance (`flite`) is not a delivery bug.

## Recommended fixes

- Notifications: add the notification client plug to the Myna
  snap's store declaration or widen the session's D-Bus slot
  policy for `org.freedesktop.Notifications` (security review).
- Portal Realtime/Properties: review the portal interface
  policy/plugs; the non-realtime fallback is acceptable but the
  denial should be understood.
- `snap.myna.status`: the Myna snap's profile needs the user bus
  or a status interface; an upstream Myna change.
- Field app: the test target needs a D-Bus slot/name grant or a
  different app; not a product issue.
- Stale sockets: have the session daemon remove old `dbus-*`
  sockets on start, or add a tmpfiles cleanup.
- `install-shortcut`: use the session's dconf database (the
  `gsettings` plug/service) instead of reading the real home's
  `dconf/user` directly, or document the manual binding; the snap
  ships no desktop file, so the app grid is not the intended entry
  point.

## References

- `20261211-verify-myna-dictation-in-vm.md`
- `20261211-xdg-dirs-leak-to-external-snaps.md`
- `20261211-snap-run-confined-session-seccomp.md` (fixed in the
  snapd fork: `desktop-launch` now allows `snap-seccomp` to map the
  snapd snap's libseccomp)

## Update (2026-12-13)

The host-runtime audio series (snapd#47, pipewire#14, core-base#96,
session#43 + the host PIPEWIRE_RUNTIME_DIR fix, a11y#2) is merged into
local desktop/26 branches and verified on a local image: real sockets
in /run/user/1000, the session's gsd-media-keys and gnome-shell
connected to them, dictation and the HUD working. The notification
policy gap in snapd's `desktop.go` peers remains, as do the portal
Realtime/Properties and `snap.myna.status` items above.
