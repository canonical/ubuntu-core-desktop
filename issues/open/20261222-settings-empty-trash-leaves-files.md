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
