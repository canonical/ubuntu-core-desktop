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
