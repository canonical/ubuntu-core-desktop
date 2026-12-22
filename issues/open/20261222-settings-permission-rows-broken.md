# Settings app permission rows have no effect and network rows hang

## Impact / Priority

Medium. In Settings > Apps, selecting an application shows a Permissions
list. For Calculator, toggling the permission rows produces no observable
state change, and invoking the network or network-status permission rows
times out and leaves Settings unresponsive to further navigation. A user
cannot tell or change what an app is allowed to do, and Settings must be
restarted. Reproduced through the Settings UI on the 3368820 Core Desktop
image.

## Observed

On the 3368820 Core Desktop Settings QA run (`APPS-3`, `APPS-4`):

- Calculator detail: the Open button launches Calculator and it publishes
  through waysem.
- Invoking Notifications, Run in Background, Autostart, and gsettings
  permission rows produced no observable state or dconf change.
- Invoking the network and network-status permission rows timed out at the
  5 second bus action deadline and left Settings unresponsive to the next
  sidebar action; a fresh Settings process was needed.
- Settings detail: Search and Notifications permission rows changed dconf
  and restored; the Autostart row produced no observable dconf/GSettings
  diff or oracle.
- Permission rows publish no checked/switch state, so the UI does not show
  their current value.

## Reproduction

1. Build and boot a disposable Core Desktop test image with waysem
   following `docs/waysem-testing.md`.
2. Open Settings > Apps > Calculator.
3. Invoke Open and verify Calculator launches.
4. Invoke the permission rows one at a time (Notifications, Run in
   Background, Autostart, gsettings, then network/network-status with a
   short timeout) and record UI state, dconf changes, logs, and whether
   Settings remains responsive.
5. Repeat the permission checks on Settings > Apps > Settings.

Expected: permission rows show their current state, changes persist and
are observable, and network permission actions complete without hanging
the Settings process. Actual: state is not published, most rows have no
observable effect, and network rows hang Settings.

Checklist items: `APPS-3` and `APPS-4` in the waysem repository
`tests/settings_qa/CHECKLIST.md`.

## Portal-path recheck (2026-12-22)

Re-tested with portals enabled (no `GDK_DEBUG=no-portals`) on a fresh
image. The issue still reproduces: Calculator opens from Settings, the
Notifications, Run in Background, Autostart and gsettings rows produce
no observable dconf/state change, and the network-status row times out
at 5 s and leaves Settings unresponsive to the next sidebar action.
Settings app Search/Notifications rows change dconf and restore;
Autostart has no observable oracle. No evidence points to the portal
path; keep open.
