# Settings Keyboard Compose and Alternate Characters options disabled

## Impact / Priority

Medium. In Settings > Keyboard > Special Character Entry, opening
"Alternate Characters Key" or "Compose Key" shows the non-default options
disabled. A user cannot choose a compose key or alternate-characters key,
so these keyboard features cannot be configured through the UI. Reproduced
through the Settings UI on the 3368820 Core Desktop image.

Resolution note: the product turned out not to be broken. The options
are disabled until the subpage's enable switch is turned on (GNOME 50
design), and the QA procedure never toggled it. No real-user impact was
found; the options can be selected and applied once the switch is used.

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

The steps above omit the subpage's enable switch, so they reproduce the
gated state by design; see Root cause and Fix for the corrected
procedure.

Checklist items: `KEY-5` and `KEY-6` in the waysem repository
`tests/settings_qa/CHECKLIST.md`.

## Root cause

The image's gnome-control-center is 1:50.3-0ubuntu0.3, built by the
`gnome-control-center-patched` part of `gnome-desktop-runtime`. Both
subpages are `CcXkbModifierPage`
(`panels/keyboard/cc-xkb-modifier-page.c`). Its option group is an
`AdwPreferencesGroup` whose sensitivity comes from
`gtk_widget_set_sensitive (options_group, get_is_customized (self))`,
and `get_is_customized()` reads the subpage's `AdwSwitchRow`:

- Alternate Characters Key: the switch row is titled "Layout Default"
  and is inverted, so it is ON by default ("use the layout default") and
  the option group is insensitive. Turning the switch off enables the
  options.
- Compose Key: the switch row is titled "Compose Key" and is not
  inverted, so it is OFF by default ("Disabled") and the option group is
  insensitive. Turning it on enables the options.

The page therefore publishes every option with `enabled=false` until
the switch row is invoked. The KEY-5/KEY-6 procedure inspected the
options without invoking that switch, recorded the intended gated state
as a failure, and then invoked a disabled option, which waysem refuses
("disabled: ... is disabled"). The subpage tree did publish the switch
row, but as `list_item "Layout Default  Right Alt"` (title plus the
layout-default subtitle); the procedure only looked for a row exactly
named "Layout Default", so it never invoked the switch.

The switch row itself is enabled and actionable through waysem (role
`list_item`, actions `invoke`/`focus`/`key`). It publishes no
checked/switch state, so its state must be inferred from the option
group's sensitivity.

The `language-options` warning is unrelated: it comes from the
Region & Language code path and appears on other panels as well. No IBus
error was found in the Settings log.

## Verification

Rebuilt a waysem test image from the issue branch and booted it in a
fresh disposable VM overlay. A waysem probe (`probe_key56_switch.py`)
drove Settings > Keyboard without screenshots:

- Baseline reproduces the report exactly: on both subpages every option
  row is `enabled=false`, invoking Left Alt / Left Super returns
  `disabled: "<node> is disabled"`, and `xkb-options` stays `@as []`.
- Invoking the switch row (nothing else) makes every option sensitive,
  including Right Alt in the Compose Key list.
- Selecting Left Alt writes `['lv3:lalt_switch']`; the parent row label
  becomes "Alternate Characters Key  Left Alt".
- Selecting Left Super writes `['compose:lwin']`; the parent row label
  becomes "Compose Key  Left Super".
- Invoking the switch row again restores `@as []` and the "Default" /
  "Disabled" labels.

Image provenance: `build.sh --waysem` image, worktree commit 2ff2d4e,
waysem.snap sha256 2925ff52..., waysem-snapd.snap sha256 1671f5ec...,
gnome-desktop-runtime.snap sha256 248eaf6d..., ubuntu-desktop-session.snap
sha256 4013eaf7.... Raw trees, action log and `results.json` were
retained with the investigation evidence.

## Fix

No product change. The correction belongs to the Settings QA procedure:
KEY-5/KEY-6 in the waysem repository's
`tests/settings_qa/CHECKLIST.md` (not owned by this repo) must toggle
the subpage's enable switch before inspecting or selecting options, and
toggle it back to restore:

1. Invoke the subpage's switch row: "Layout Default  Right Alt" for
   Alternate Characters Key, "Compose Key" for Compose Key.
2. Verify the option rows are now enabled.
3. Select the target option and verify
   `org.gnome.desktop.input-sources xkb-options` and the parent row
   label.
4. Invoke the switch row again (back to "Layout Default" / "Disabled")
   and verify `xkb-options` is empty again.

`docs/waysem-testing.md` now documents the gate.

## Resolution

Not a Core Desktop bug. The disabled options are GNOME 50's intended
state until the subpage's enable switch is turned on; the full
select/restore path works and changes `xkb-options`. Closed as a false
positive from the Settings QA procedure; the checklist item text still
needs the switch step (owned by the waysem repository).
