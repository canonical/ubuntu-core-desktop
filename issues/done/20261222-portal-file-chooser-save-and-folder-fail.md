# Portal file save and folder selection fail on Core Desktop

## Impact / Priority

High. In confined desktop applications on Ubuntu Core Desktop, choosing a
file to save through the xdg-desktop-portal file chooser does nothing:
the dialog closes and the application reports no file selected, so
documents cannot be saved through the normal portal path. Selecting a
folder through the portal chooser (for example Settings > Search >
Search Locations > Add Location) also closes the dialog without adding
the location. Open-file selection works, which makes the failure easy to
miss. Reproduced end to end through the Text Editor and Settings UIs
with waysem on a current Core Desktop test image.

## Observed

Through waysem with portals enabled (no `GDK_DEBUG=no-portals`):

- Text Editor > type text > Ctrl+S opens the portal "Save a File"
  chooser (the `nautilus` publisher in the session snap). Entering a file
  name and invoking Save closes the chooser, but no file is created and
  the editor remains on its draft. The editor log reports
  `No file selected`, and the journal reports:

      xdg-desktop-portal: Failed to register
      file:///home/<user>/portal-saved.txt:
      GDBus.Error:org.freedesktop.portal.Error.NotAllowed:
      Not enough permissions

- Settings > Search > Search Locations > Add Location opens the portal
  "Select Location" chooser. Selecting a writable folder and invoking
  Select closes the chooser, but the custom location is not added.
  Settings logs `Failed to add search location: No file selected`, and
  the journal reports:

      xdg-desktop-portal: Failed to register file:///home/<user>/folder:
      Failed to open file:///home/<user>/folder

- Settings > Appearance > Add Picture works through the portal chooser:
  the selected picture is copied into the recent backgrounds list.

## Reproduction

1. Build and boot a disposable Core Desktop test image with waysem
   following `docs/waysem-testing.md` and run `waysem-session-prep test`.
2. Launch Text Editor through `waysem-snap-launch` without overriding
   `GDK_DEBUG`.
3. Type text in the editor, press Ctrl+S, choose a file name in the
   portal save dialog, and invoke Save. Check the file in the chosen
   folder and the editor journal.
4. Open Settings > Search > Search Locations > Add Location, select a
   writable folder in the portal chooser, and invoke Select. Check the
   Custom Locations list and the journal.

Expected: the save creates the file and the editor opens it; the selected
folder is added to Search Locations. Actual: both choosers close with no
file selected, and the portal logs the errors above.

## Notes

The session snap's `xdg-desktop-portal` is the confined portal frontend.
`xdg-desktop-portal` registers selected files with
`xdg-document-portal`; the document portal was not rebuilt with the
session-frontend patch, and the patched frontend opens directory
selection paths with `O_RDWR` (EISDIR) while the document portal rejects
writable directory grants from a non-host caller. Both are in the
`gnome-desktop-runtime` xdg-desktop-portal patch/build recipe.

## Root cause

The portal frontend (`xdg-desktop-portal`) is confined in the session
snap and registers selected paths with `xdg-document-portal`:

1. `SaveFile` calls `Documents.AddNamedFull`. The `gnome-desktop-runtime`
   build recipe rebuilt and installed only the patched
   `xdg-desktop-portal` frontend; the document portal binary stayed the
   unpatched package copy, whose `AddNamedFull` rejects any non-host
   caller with `Not enough permissions`. The existing patch also matched
   `portal_add_named` instead of `portal_add_named_full` because its
   hunk context was stale, so even the rebuilt source patched the wrong
   function.
2. `SelectFolder` opens the selected directory with `O_RDWR` when the
   frontend requests a writable document (EISDIR). The document portal
   also rejected writable directory grants from the confined frontend
   because a directory descriptor cannot carry write access.

## Fix

- `gnome-desktop-runtime` f045455 / 581ecfb: install the rebuilt
  `xdg-document-portal` (and exclude the deb copy from `desktop-content`),
  open directories read-only in `xdp_register_document`, and let the
  trusted session portal frontend grant a writable directory document
  when the directory itself is writable.
- `gnome-desktop-runtime` 3fcaab8: apply the AddNamedFull host-check
  exception to `portal_add_named_full` (and `portal_add_named`) for the
  confined session frontend.

## Verification

Rebuilt the content snap and a fresh waysem test image and ran the
portal suite (`tests/portal` in the waysem repository) with portals
enabled:

- Text Editor saves a document through the portal save chooser; the
  file appears with the expected content and the editor title updates.
- Settings > Search > Search Locations > Add Location selects a folder
  through the portal chooser; the custom location row appears and
  `org.freedesktop.Tracker3.Miner.Files index-recursive-directories`
  includes the folder.
- Settings > Appearance > Add Picture and the document portal FUSE
  file/directory grant tests also pass.

## Resolution

Fixed locally on `desktop/26` in `gnome-desktop-runtime` (f045455,
581ecfb, 3fcaab8) and verified end to end on a rebuilt image with
portals enabled.
