# Settings file choosers cannot read user home for wallpaper/locations

## Impact / Priority

Medium. In Settings, choosing a custom wallpaper (Appearance > Add
Picture…) or a custom search location (Search > Search Locations > Add
Location) fails to browse the user's home directory: the chooser reports
"Permission denied" and the file or folder cannot be selected. Reproduced
through the Settings UI on the 3368820 Core Desktop image. Note that the
waysem test launcher sets `GDK_DEBUG=no-portals` so Settings uses its
in-process chooser; verify whether the normal desktop portal chooser path
also fails before choosing the fix.

## Observed

On the 3368820 Core Desktop Settings QA run (`APP-4`, `SEARCH-4`):

- Add Picture… opened the in-process "Select Picture" chooser, listed a
  disposable PNG in the user's Pictures directory, and closed after the row
  was invoked, but the background `picture-uri` did not change.
- The Settings log reported:

      bg-recent-source: CRITICAL: Failed to copy file ... Permission
      denied

- The journal showed an AppArmor denial for
  `snap.ubuntu-desktop-session.gnome-control-center` opening
  `/home/<user>/Pictures/...`.
- Add Location opened "Select Location"; Home showed "Could not read the
  contents of ... Error opening directory '/home/<user>': Permission
  denied", so the disposable folder row was not selectable.

## Reproduction

1. Build and boot a disposable Core Desktop test image with waysem
   following `docs/waysem-testing.md`.
2. Create a disposable PNG in the test user's Pictures directory and a
   disposable folder in the test user's home.
3. Open Settings > Appearance > Add Picture… and try to select the PNG;
   check `org.gnome.desktop.background picture-uri` and the journal.
4. Open Settings > Search > Search Locations > Add Location and try to
   select the folder; check the visible error and the journal.
5. Repeat with the normal desktop launch path (without the waysem
   launcher's `GDK_DEBUG=no-portals` override) to determine whether the
   portal chooser is affected too.

Expected: the chooser can read the user's selected file/folder and the
setting applies. Actual: the in-process chooser path is denied access to
the user's home.

Checklist items: `APP-4` and `SEARCH-4` in the waysem repository
`tests/settings_qa/CHECKLIST.md`.

## Notes

The session snap's `gnome-control-center` app currently has no `home` plug;
its VPN file chooser comment says the normal chooser is the document
portal's. Confirm whether the fix belongs in the session snap plugs, the
portal/chooser path, or the test launcher override.

## Resolution

Retracted: not a Core Desktop bug. The failure was observed only under
the waysem test launcher's test-only `GDK_DEBUG=no-portals` override,
which forces GTK's in-process file chooser inside the confined Settings
snap. The Settings snap intentionally has no `home` access; confined
applications are expected to use the xdg-desktop-portal file chooser,
which runs outside the application's sandbox and grants access through
the document portal.

The waysem gap is being fixed by making the portal path the default and
adding portal chooser coverage (`APP-4`, `SEARCH-4` rechecked through the
portal path).
