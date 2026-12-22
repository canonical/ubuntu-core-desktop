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
