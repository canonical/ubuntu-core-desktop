# Settings Online Accounts is offline: OnlineAccounts service unavailable

## Impact / Priority

Medium. Opening Settings > Online Accounts shows an offline, disabled page
with no account list and a disabled "Connect an Account" action. A user
cannot connect a Google/Microsoft/Nextcloud account or use applications that
depend on GNOME Online Accounts. Reproduced through the Settings UI on the
3368820 Core Desktop image.

## Observed

On the 3368820 Core Desktop Settings QA run (`OA-1`):

- The panel shows `Offline — unable to connect accounts` and
  `Connect an Account` with no controls enabled.
- The accounts list is empty and disabled.
- Activating `org.gnome.OnlineAccounts` fails with "No such file or
  directory"; no `goa-daemon` process is running.
- The xdg-desktop-portal call to the accounts service is denied
  (`NotAllowed`).

## Reproduction

1. Build and boot a disposable Core Desktop test image with waysem
   following `docs/waysem-testing.md`.
2. Open Settings > Online Accounts.
3. Record the page labels and control state; check the session bus service
   activation for `org.gnome.OnlineAccounts` and whether `goa-daemon` runs.

Expected: the panel lists accounts and offers a working "Connect an
Account" flow (or a clearly explained disabled state if online accounts are
intentionally unsupported). Actual: the page is offline and the service
cannot activate.

Checklist item: `OA-1` in the waysem repository
`tests/settings_qa/CHECKLIST.md`.

## Notes

Related historical work: `20260928-route-remaining-stage2.2-dbus-services.md`
and `20260922-core-desktop-manager-snap.md` mention goa-daemon routing.

## Root cause

Two independent problems stacked:

1. The core base vendored
   `usr/share/dbus-1/services/org.gnome.OnlineAccounts.service` and
   `org.gnome.Identity.service` with
   `Exec=/snap/bin/ubuntu-desktop-session.goa-daemon` (and
   `goa-identity-service`). Both apps are `daemon: dbus` in
   `ubuntu-desktop-session`, and snapd does not create `/snap/bin`
   wrappers for service apps (`EnsureSnapBinaries` skips `IsService()`).
   Those `/usr/share` files are scanned before snapd's generated
   `/var/lib/snapd/dbus-1/services` files (which have the correct
   `SystemdService=` and `Exec=/usr/bin/snap run ...`), so D-Bus
   activation picked the broken entry and failed with "No such file or
   directory".

2. xdg-desktop-portal's NetworkMonitor and ProxyResolver portals reject
   callers whose snap has no connected `network-status` plug
   (`xdp_app_info_has_network` / `HasNetworkStatus` from
   `snap routine portal-info`) with
   `org.freedesktop.portal.Error.NotAllowed: This call is not available
   inside the sandbox`. `gnome-control-center` and `goa-daemon` had no
   `network-status` plug, so GNetworkMonitor reported the network
   unavailable. Even with goa-daemon running, Settings showed the
   "Offline — unable to connect accounts" banner and disabled all
   provider rows. The `NotAllowed` line in the QA log was this
   NetworkMonitor portal call, not a call to the accounts service.

## Fix

- `core-base-desktop` 678be3c: remove the stale vendored
  `org.gnome.OnlineAccounts.service` and `org.gnome.Identity.service`;
  let snapd's generated activation files handle both daemon apps.
- `ubuntu-desktop-session-snap` 757f565: add the `network-status` plug
  to `gnome-control-center` and `goa-daemon`. The interface
  auto-connects to the implicit core slot.

## Verification

Rebuilt both snaps and a waysem test image with the updated
`core26-desktop-variant` and `ubuntu-desktop-session` snaps, booted a
fresh overlay, and ran the OA-1 flow through waysem:

- `snap connections ubuntu-desktop-session` shows
  `network-status -> :network-status`; no vendored goa/identity service
  files exist under `/usr/share/dbus-1/services`, and the snapd-generated
  files are present under `/var/lib/snapd/dbus-1/services`.
- The Online Accounts panel has no offline banner; all seven provider
  rows are enabled and actionable. Invoking Nextcloud opens the "Add a
  Nextcloud account by providing your server address" dialog with the
  Server Address text box and Sign In/Copy Link controls.
- The journal shows dbus-daemon activating `org.gnome.OnlineAccounts`
  via the systemd unit `snap.ubuntu-desktop-session.goa-daemon.service`
  (requested by `gnome-control-center`) and goa-daemon activating
  `org.gnome.Identity` via `goa-identity-service`. Both processes run
  under their enforce profiles and own their bus names.
- `settings.log` and the journal contain no `StartServiceByName` error
  and no portal `NotAllowed` warning.
- `snap routine portal-info <gnome-control-center pid>` reports
  `HasNetworkStatus=true`.

## Resolution

Fixed locally on `desktop/26` in `core-base-desktop` (678be3c) and
`ubuntu-desktop-session-snap` (757f565), and verified end to end on a
rebuilt image as above.

## Portal-path re-verification (2026-12-22)

Re-verified with portals enabled on a fresh image: the Online Accounts
panel has no offline banner, all seven provider rows are present, and
`goa-daemon` and `goa-identity-service` are running. The fix holds on
the default portal path.
