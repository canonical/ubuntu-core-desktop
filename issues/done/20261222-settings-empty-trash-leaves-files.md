# Settings Empty Trash confirmation leaves files in Trash

## Impact / Priority

Medium. Settings > Privacy & Security > File History & Trash offers
"Empty Trash…". Confirming the dialog closes it, but the files remain in the
user's Trash. A user believes sensitive files were deleted when they were
not. Reproduced end to end through the Settings UI on the 3368820 Core
Desktop image.

## Observed

On the 3368820 Core Desktop Settings QA run (`PRIV-3`):

- File History, File History Duration, Clear History, Automatically Empty
  Trash, Automatically Delete Temporary Files, and Automatic Deletion
  Period all changed and restored their settings.
- A disposable file was placed in the user's Trash, then `Empty Trash…` was
  invoked and confirmed.
- The confirmation dialog closed, but the fixture was still present under
  `~/.local/share/Trash/files` after 5 seconds.
- No error was shown in the UI; the action behaved like a silent no-op.

## Reproduction

1. Build and boot a disposable Core Desktop test image with waysem
   following `docs/waysem-testing.md`.
2. Create a disposable file in the test user's Trash (for example under
   `~/.local/share/Trash/files`).
3. Open Settings > Privacy & Security > File History & Trash, invoke
   `Empty Trash…`, and confirm the dialog.
4. Poll the Trash directory for up to about 10 seconds and check the
   Settings log/journal for errors.

Expected: the confirmed action removes the files from Trash. Actual: the
fixture remains and no error is surfaced.

Checklist item: `PRIV-3` in the waysem repository
`tests/settings_qa/CHECKLIST.md`.

## Root cause

The Settings Empty Trash button calls
`org.gnome.SettingsDaemon.Housekeeping.EmptyTrash`, which deletes
`trash:` through GVfs (`gvfsd` spawning `gvfsd-trash`). Three stacked
problems in `ubuntu-desktop-session` broke the chain:

1. The thin base has neither the compiled-in `/usr/share/gvfs/mounts`
   table nor `/usr/libexec/gvfsd-trash`. Without the mount table
   `gvfsd` registers no mount types and every `trash:///` operation
   fails with `The specified location is not supported` (also logged
   by gnome-shell's Trash monitor: `Impossible to monitor trash`).
   `gsd-housekeeping` ignores the failed query, so the Settings dialog
   closes with no error and nothing is deleted.
2. The session snap sets a private
   `XDG_DATA_HOME=$SNAP_USER_COMMON/.local/share`. `gvfsd-trash` uses
   `g_get_user_data_dir()/Trash`, so even with the mount table it would
   empty a snap-private Trash, not the user's `~/.local/share/Trash`.
3. GLib routes `g_file_trash()` through the xdg-desktop-portal Trash
   portal for snap apps, and that portal also uses
   `g_get_user_data_dir()/Trash`; without fixing it too, files trashed
   in Files would land in the private Trash while gvfsd empties the
   real one.

A symlink from the private Trash to the real one does not work:
`gvfsd-trash`'s `dir_exists()` uses `lstat()` and requires a real
directory (not a symlink).

## Fix

- `ubuntu-desktop-session-snap` 8a89d42:
  - bind `/usr/share/gvfs/mounts` and `/usr/libexec/gvfsd-trash` from
    the gnome-desktop-runtime content snap;
  - set `XDG_DATA_HOME=$SNAP_REAL_HOME/.local/share` on `gvfsd`,
    `xdg-desktop-portal` and `xdg-desktop-portal-rewrite-launchers`;
  - add personal-files plugs `dot-local-share-trash`,
    `dot-local-share-applications` and
    `dot-local-share-xdg-desktop-portal` for the paths those apps use.
- `ubuntu-core-desktop` build.sh: connect the three new personal-files
  plugs gadget-side.

## Verification

Rebuilt `ubuntu-desktop-session` (8a89d42) and a waysem test image
(sha256 `8542dd3a443e8de64e433e74b7ed15e7488593824dcf6b2f6611f7050e836431`),
booted a fresh overlay, and verified end to end:

- `snap connections ubuntu-desktop-session` shows the three new
  personal-files plugs connected; `gvfsd` and `xdg-desktop-portal` run
  with `XDG_DATA_HOME=/home/test/.local/share`, and their profiles
  contain the layout paths and `.local/share` write rules.
- `gio list trash:///` lists a fixture in `~/.local/share/Trash/files`
  (it previously failed with "The specified location is not supported").
- Through the Settings UI via waysem (Privacy & Security > File History
  & Trash > Empty Trash… > Empty Trash): the dialog closes and the
  fixture in `/home/test/.local/share/Trash/files` is gone within 5 s;
  `settings.log` has no Trash error and the journal has no new AppArmor
  denials for gvfsd or the portal.
- Trashing a file through `gio trash` (as the Nautilus service, i.e.
  the portal Trash path) puts it in `~/.local/share/Trash` with its
  `.trashinfo`; no snap-private Trash is created; `gio list trash:///`
  sees it and `EmptyTrash` removes both the file and the `.trashinfo`.

## Resolution

Fixed locally on `desktop/26` in `ubuntu-desktop-session-snap` (8a89d42)
and the `ubuntu-core-desktop` gadget connections, and verified end to
end on a rebuilt image as above.

## Portal-path re-verification (2026-12-22)

Re-verified with portals enabled on a fresh image: after creating a
fixture in `~/.local/share/Trash/files` (with its `.trashinfo`) and
confirming Settings > Privacy & Security > File History & Trash >
Empty Trash, both files were removed. The fix holds on the default
portal path.
