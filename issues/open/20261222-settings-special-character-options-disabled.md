# Settings Keyboard Compose and Alternate Characters options disabled

## Impact / Priority

Medium. In Settings > Keyboard > Special Character Entry, opening
"Alternate Characters Key" or "Compose Key" shows the non-default options
disabled. A user cannot choose a compose key or alternate-characters key,
so these keyboard features cannot be configured through the UI. Reproduced
through the Settings UI on the 3368820 Core Desktop image.

## Observed

On the 3368820 Core Desktop Settings QA run (`KEY-5`, `KEY-6`):

- Alternate Characters Key opens a subpage; all non-default options are
  published with `enabled=false`. Invoking Left Alt returned disabled; the
  row label stayed "Default" and `xkb-options` remained empty.
- Compose Key opens a subpage; Right Alt is disabled (conflicts with the
  layout default); selecting Left Super left the row label "Disabled" and
  `xkb-options` remained empty.
- The Settings log contains warnings about missing `language-options`/IBus
  support.

## Reproduction

1. Build and boot a disposable Core Desktop test image with waysem
   following `docs/waysem-testing.md`.
2. Open Settings > Keyboard > Special Character Entry.
3. Open Alternate Characters Key and inspect the enabled state of the
   options; attempt to choose a non-default option.
4. Open Compose Key, inspect the options, attempt to choose an option, and
   read `org.gnome.desktop.input-sources xkb-options` before and after.

Expected: enabled options can be selected and change `xkb-options`, with
the row label reflecting the selection. Actual: all non-default options are
disabled and no selection can be made.

Checklist items: `KEY-5` and `KEY-6` in the waysem repository
`tests/settings_qa/CHECKLIST.md`.

## Notes

Related locale/language work is tracked in
`20261108-locale-language-implementation.md`, which explicitly leaves input
methods and keyboard layouts out of scope. This issue is specifically about
the disabled Special Character Entry options.

## Portal-path recheck (2026-12-22)

Re-tested with portals enabled (no `GDK_DEBUG=no-portals`) on a fresh
image. The issue still reproduces: every non-default option in
Alternate Characters Key and Compose Key is published disabled;
invoking Left Alt or Left Super returns `disabled`, the row labels stay
Default/Disabled, and `org.gnome.desktop.input-sources xkb-options`
remains empty. No evidence points to the portal path; keep open.
