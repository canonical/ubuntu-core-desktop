# Settings Telemetry panel hidden in rebuilt control center

## Impact / Priority

Medium. On a current Core Desktop test image, Settings > Privacy &
Security has no Telemetry row at all. The stock Ubuntu control center
provides the Telemetry page for error and system reporting, so users
cannot reach those controls; the panel disappears because the rebuilt
`gnome-control-center` is configured without Whoopsie and Ubuntu
Insights support. Reproduced through the Settings UI with waysem.

## Observed

On a test image built from current `desktop/26`:

- Settings > Privacy & Security lists only Screen Lock, Location, File
  History & Trash, Connectivity and Cameras. There is no Telemetry row.
- `gnome-control-center` is rebuilt from source by the
  `gnome-desktop-runtime` snap; its meson configuration reports
  `Whoopsie: NO` and `Insights: NO`. The telemetry page is hidden when
  both are disabled.

## Reproduction

1. Build a Core Desktop test image with `docs/waysem-testing.md`.
2. Open Settings > Privacy & Security through waysem.
3. List the page rows and check the `gnome-desktop-runtime` build log
   for the gnome-control-center meson summary.

Expected: the Telemetry row is present as in stock Ubuntu Settings.
Actual: the row is absent because the rebuild disables both backends.

## Notes

The `gnome-control-center-patched` part already installs
`libinsights-dev` and `libwhoopsie-preferences-dev` but does not pass
`-Dwhoopsie=true -Dinsights=true` to meson. This is separate from the
missing crash-reporting backend itself (see
`20261222-investigate-core-desktop-crash-reporting.md`).

## Root cause

The `gnome-desktop-runtime` `gnome-control-center-patched` part rebuilt
the control center from source but did not pass `-Dwhoopsie=true` or
`-Dinsights=true` to meson; both default to false, so the Ubuntu
telemetry page and its Privacy & Security row stayed hidden.

## Fix

`gnome-desktop-runtime` b9df935: pass `-Dwhoopsie=true -Dinsights=true`
to the gnome-control-center meson setup, matching the already installed
`libwhoopsie-preferences-dev` and `libinsights-dev` build dependencies.

## Verification

Rebuilt the content snap and a fresh waysem test image. Settings >
Privacy & Security shows the Telemetry row again, and opening it shows
the error-report selector and system-report controls. The controls
still fail against the absent `com.ubuntu.WhoopsiePreferences` backend,
which is tracked separately in
`20261222-investigate-core-desktop-crash-reporting.md`.

## Resolution

Fixed locally on `desktop/26` in `gnome-desktop-runtime` (b9df935) and
verified on a rebuilt image through the Settings UI with waysem.
