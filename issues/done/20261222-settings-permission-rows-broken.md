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
- Permission rows publish no checked/switch state through waysem, so the
  test tree does not show their current value (the UI switches do).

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
path; the root cause is below.

## Root cause

Two independent causes, not one.

1. Notifications, Run in Background and Autostart already work. Their
   state is not stored in dconf: Notifications and Run in Background are
   entries in the xdg-permission-store (`notifications`/`notification`
   and `background`/`background`), and Autostart is a .desktop file or
   symlink in the user autostart directory. The QA run used a dconf diff
   as its only oracle, so it saw no change. Rechecked on a fresh waysem
   image: invoking the Calculator rows writes
   `snap.gnome-calculator` = `no` then `yes` in the permission store and
   creates/removes the autostart symlink. No product bug.

2. The network and network-status rows do freeze Settings. snapd
   requires polkit authorization
   (`io.snapcraft.snapd.manage-interfaces`) for a snap interface change
   and does not answer the HTTP request until the GNOME Shell
   authentication dialog is answered. `cc-snap-row.c` used the
   synchronous libsoup API on the GTK main thread, so the main loop was
   blocked for as long as the dialog was open, and for libsoup's 60 s
   timeout when the dialog was dismissed. The 5 s waysem action timeout
   was a symptom, not the cause.

The `gsettings` row is a separate integration gap: the snap's
`gsettings` plug has no slot (the session snap exposes dconf through its
own `dbus-dconf` slot), so the row is an empty combo with nothing to
change. The missing slot may also mean the app's own GSettings access is
not granted; that needs a separate check. The row should probably be
hidden or disabled when no slot exists, or a slot should be provided;
that is a product/design decision, not part of the freeze fix.

At the time of the QA run, permission rows also published no
checked/switch state through waysem. `AdwSwitchRow` is an activatable
list row and the adapter published it as a leaf `list_item`, so its
internal `GtkSwitch` was not in the tree. The switches are visible and
work in the UI; this was a waysem coverage gap, fixed separately in
waysem commit dc44124 (see below).

## Fix

`gnome-desktop-runtime` commit 437b787 adds
`patches/gnome-control-center-snap-permissions-async.patch`. It moves
the snapd interface request and its change polling to a `GTask` worker
thread and updates the row from the task callback, so the GTK main loop
stays responsive while polkit authorization is pending. The row's
controls remain disabled until the change completes or fails. The patch
also fixes the connected-slot reference ownership: the old code unref'd
a slot borrowed from the slots array when a change completed.

## Verification

Fresh waysem image built from the worktree (`pc.img` sha256
5f3703e33b1e67e4c8cb6845ca55f72e3e08203ecf0a1ec1c702915801dee161,
`gnome-desktop-runtime.snap` sha256
0ff4746081b21e9461cae098c594349ff918269853b36fad0a100c059c4cd8aa),
booted in a disposable VM overlay. Semantic waysem actions only.

- Calculator Notifications: invoke -> permission store
  `snap.gnome-calculator` = `no`; invoke again -> `yes`; entry deleted
  afterwards.
- Calculator Run in Background: same, in the `background` table.
- Calculator Autostart: invoke -> user autostart symlink
  `gnome-calculator_gnome-calculator.desktop`; invoke again -> removed.
- Settings (the app) Search: dconf `search-providers disabled` gains
  `org.gnome.Settings.desktop`, then restores to an empty list.
- Settings Notifications: dconf
  `notifications/application/org-gnome-settings enable` false, then
  true.
- Settings Autostart: user autostart symlink created and removed.
- Network row: invoke returns in about 0.1 s; the polkit
  authentication dialog opens; the Settings main thread stays in its
  main loop (ppoll), and a Back action succeeds in about 0.4 s while
  authorization is still pending. The network connection is unchanged
  when the row is left. The unpatched image instead blocked Settings
  for 60 s and logged `Failed to disconnect plug: Socket I/O timed
  out`.
- Network change path: with a temporary test-only polkit allow rule for
  the disposable user, the network row disconnected and reconnected
  the interface and the network-status row disconnected it, with no
  errors in the Settings log. The rule was removed after the test. The
  real authentication dialog remains a `WAYSEM_GAP` because it is GNOME
  Shell chrome.
- Cancel path: killing the polkit agent helper produced `Failed to
  change snap interface: Socket I/O timed out` in the Settings log;
  Settings stayed responsive and Back worked.

## Remaining gaps

- Zero-slot rows such as Calculator's `gsettings` row are hidden; see
  the zero-slot row fix below.
- Permission-row switch state was not published by waysem; fixed in
  waysem dc44124 (see below).
- The polkit authentication dialog is now published as a Shell `dialog`
  node (waysem bc21deb); its password entry remains withheld, so record
  entering the password as `WAYSEM_GAP` and verify Cancel plus Settings
  responsiveness.
- The Settings QA checklist oracle for Notifications, Run in Background
  and Autostart should use the permission store and the user autostart
  directory, not a dconf diff.

## Zero-slot row fix

Decision: hide zero-slot rows in Settings rather than providing a
`gsettings` slot.

`gnome-desktop-runtime` commit c1b2b27 adds
`patches/gnome-control-center-hide-zero-slot-snap-rows.patch`. In
`add_snap_permissions()` (`panels/applications/cc-applications-panel.c`)
it skips a plug when the filtered `available_slots` array is empty,
before creating the row or incrementing `added`. This also keeps the
Permissions group visibility correct when every plug is zero-slot.
The change only hides unconnectable UI rows; `snap connections` still
shows `gnome-calculator:gsettings` with no slot.

## Zero-slot verification (2026-12-22)

Rebuilt the content snap and a fresh waysem image (`pc.img` sha256
69ceed64b7b0cc4f4ef655dad4ceaf9ad2fab0a7986fe1294c1a7d448461c67a,
`gnome-desktop-runtime.snap` sha256
05f8f45b2baa548e4b9a2597ab9b2e352fce7b60a9481f59799b045ccebfe199)
and booted a disposable VM overlay. Semantic waysem actions only:

- Calculator detail rows: Notifications, Run in Background, Autostart,
  network, network-status and opengl are present; the `gsettings` row
  is absent.
- Settings app detail rows: Search, Notifications and Autostart are
  present; no `gsettings` row.
- Calculator Notifications toggle still writes `snap.gnome-calculator`
  `no` then `yes` in the permission store and restores.
- `snap connections gnome-calculator` still lists
  `gnome-calculator:gsettings` with slot `-`.

## Waysem switch state fix (2026-12-22)

Waysem commit dc44124 publishes `AdwSwitchRow`'s boolean `active`
property as `checked` on the leaf `list_item` row (the plain leaf row
path now fills properties too). Verified on a rebuilt waysem image with
the waysem snap sha256
9530d60139b32594aa1d4016bd03e9e0b135d4e75aab657d846f23ce24065f03
and `pc.img` sha256
81a9a491ec41ca04a26802ac06d897922f532fc3c5f9bdf244c6f5475850f868:

- Calculator Notifications row publishes `checked: "true"` before the
  toggle, `"false"` after one invoke (permission store `no`), and
  `"true"` after the second invoke (permission store `yes`).
- Settings app Search and Notifications rows publish `checked: "true"`;
  Autostart publishes `"false"`.
- The waysem Settings QA checklist and adapter README now document the
  checked state.

## Resolution

Resolved locally on `desktop/26`: the freeze is fixed (437b787),
zero-slot permission rows are hidden (c1b2b27), and waysem publishes
AdwSwitchRow checked state (dc44124), all verified end to end on a
rebuilt image. The polkit authentication dialog is published (Cancel
verified); entering its password remains a waysem coverage gap
(`WAYSEM_GAP`).
