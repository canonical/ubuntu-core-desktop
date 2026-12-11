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

## References

- `20261211-verify-myna-dictation-in-vm.md`
- `20261211-xdg-dirs-leak-to-external-snaps.md`
- `20261211-snap-run-confined-session-seccomp.md` (fixed in the
  snapd fork: `desktop-launch` now allows `snap-seccomp` to map the
  snapd snap's libseccomp)
