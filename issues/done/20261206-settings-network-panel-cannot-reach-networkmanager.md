# Settings Network panel cannot reach NetworkManager

## Impact / Priority

High. On a freshly built GNOME image, opening Settings -> Network shows
"Network Unavailable / An error has occurred and network cannot be used.
Error details: NetworkManager not running." The whole panel is dead, so
a user cannot view or change any network setting from the GUI: no Wi-Fi
selection, no wired configuration, no proxy, no VPN. The shell's
quick-settings menu still works, which makes the failure look like a
Settings bug rather than a missing network stack.

Verified end to end on a built image (screenshots of the panel and of
the shell menu, plus the journal denials below), not inferred from logs
alone.

## Root cause

The `gnome-control-center` app in the `ubuntu-desktop-session` snap does
not use the snap's `network-manager` plug, so its AppArmor profile has
no rule for the NetworkManager D-Bus name and every call is denied:

    apparmor="DENIED" operation="dbus_method_call" bus="system"
      path="/org/freedesktop/NetworkManager"
      interface="org.freedesktop.NetworkManager" member="GetPermissions"
      pid=... label="snap.ubuntu-desktop-session.gnome-control-center"
      peer_label="snap.network-manager.networkmanager"

and likewise `org.freedesktop.DBus.ObjectManager.GetManagedObjects` on
`/org/freedesktop`. libnm reports the connection failure as
"NetworkManager not running", which is what the panel displays.

The snap-level plug exists and is connected by the gadget:

    network-manager  ubuntu-desktop-session:network-manager  network-manager:service  gadget

but per-app plugs are what generate the policy, and in
`meta/snap.yaml` the apps that list `network-manager` are `gnome-shell`,
`goa-daemon`, `gsd-rfkill`, `gsd-sharing` and `xdg-desktop-portal`.
`gnome-control-center`'s list is:

    account-control, accountsservice, fprintd, bolt, locale-control,
    time-control, timeserver-control, timezone-control,
    systemd-user-control, gsettings, wayland-client, desktop-legacy

That is why the shell's VPN tile and network menu work while Settings
does not: the shell app has the plug.

The grep of the live profile confirms the absence: the
`snap.ubuntu-desktop-session.gnome-control-center` profile contains no
`NetworkManager` rule at all.

## Fix

Add `network-manager` (and `network`, for the panel's own connectivity
checks) to the `gnome-control-center` app's plugs in the
`ubuntu-desktop-session` snap, then rebuild the session snap and the
image.

This is the same class of bug, in the same file, as
`20261127-printing-support-cups-settings-printers.md`, which found
`gnome-control-center`'s plug list missing `cups-control`, `polkit-agent`
and `network`. Fix both in one pass rather than one plug at a time.

`network` turned out not to be needed for the panel: with
`network-manager` alone the panel works (it talks to NM over D-Bus and
NM does the connectivity checks), so it was left out.

## Status (2026-12-06)

Fixed and verified locally in canonical/ubuntu-desktop-session-snap
(branch `desktop/26`), as two commits:

- `2ad177a` gnome-control-center: add the network-manager plug
- `7167a39` gnome-control-center: add the cups-control and polkit-agent
  plugs

Verified on an image rebuilt with the local session snap
(`20261206+git7167a39`): Settings -> Network lists both wired
connections with their addresses, default route and DNS, and shows the
VPN and Proxy sections; the journal has zero `dbus_method_call` denials
between `gnome-control-center` and `networkmanager` (previously every
call was denied).

Of the second commit, `polkit-agent` is connected by the gadget and its
rules are in the app's profile. `cups-control` has no slot in this image
(the cups snap exists in the store, but it is in neither model, so no
cupsd is installed), so the plug stays unconnected and its rules are
absent. That half only takes effect once the cups snap is in the image
and connected; the GNOME gadget has no such connection yet (the KDE one
does).

The commits are in the local clone under `local-sources/` (gitignored),
not pushed. They still need to be pushed and released to `26/stable`
before an image built from the store picks the fix up; until then a
local build with `local-sources/ubuntu-desktop-session-snap` present
carries it.

The VPN page is now reachable but cannot create a connection: that is
tracked in `20261206-vpn-connections-cannot-be-created-from-settings.md`.

## Verification

1. Rebuild with the plug added; open Settings -> Network from the app
   grid.
2. The panel must list the wired device and allow editing, and must not
   show "NetworkManager not running".
3. `journalctl -b` must show no `dbus_method_call` denials with
   `label="snap.ubuntu-desktop-session.gnome-control-center"` and
   `peer_label="snap.network-manager.networkmanager"`.
4. The VPN page becomes reachable, which unblocks the VPN test in
   `20261206-investigate-vpn-support.md`.

## Notes

- The NetworkManager snap itself is healthy: `nmcli general status` via
  `snap run network-manager.nmcli` reports `connected`/`full`, and
  connections imported through it activate and carry traffic.
- No polkit prompt is involved: the NM snap is built with
  `-Dpolkit=false`, so authorization is not the blocker here.

## Resolution (2026-12-19)

The two commits recorded above (`2ad177a` network-manager plug,
`7167a39` cups-control/polkit-agent plugs) are on
`canonical/ubuntu-desktop-session-snap` `desktop/26`; the image CI
consumes that repo's `desktop-26-latest` release artifact. Verified on
the rebuilt image as recorded above (Settings -> Network lists the
wired connections; zero NetworkManager denials). The store `26/stable`
release remains tracked by
`20261103-publish-core-desktop-snaps-to-the-store.md`; the
`cups-control` half takes effect with the cups snap tracked in
`20261127-printing-support-cups-settings-printers.md`.
