# Plymouth label-freetype HiDPI use-after-free

## Impact / Priority

Priority: Low. On Core Desktop images using a scale-2 display (for
example 4K), the boot and shutdown splash can mis-size or lose text
labels. The splash otherwise still works, and there is no security
impact. The exact end-user symptom has not yet been reproduced
end-to-end on a Core Desktop image; upstream reported labels
disappearing on a HiDPI monitor. A boot test at scale 2 with the Core
Desktop theme is needed to pin down whether the visible effect is wrong
sizing, missing labels, or a plymouthd fallback.

## Context

Core Desktop uses Plymouth's `label-freetype` plugin. Classic Ubuntu
desktop prefers `label-pango` and copies it into the initramfs, so the
same bug does not affect the normal desktop splash.

- The Core Desktop initrd ships Plymouth
  `24.004.60+git20250831.4a3c171d-0ubuntu8`, based on an upstream
  snapshot from 2025-08-31.
- The upstream fix `dcf23c0a` was authored on 2025-10-07 and merged on
  2025-12-01, after that snapshot.
- The Resolute package patch series does not backport `dcf23c0a`, and
  neither does `24.004.60+git20250831.4a3c171d-0ubuntu8.2` in
  `resolute-proposed`.
- Upstream release `26.134.222` contains the fix; Tenacious ships it,
  while Resolute, Stonking, and Noble still have the vulnerable code.

## Root Cause

`ply_label_load_plugin()` tries `label-pango.so` first and falls back
to `label-freetype.so` when Pango is absent.

In `src/plugins/controls/label-freetype/plugin.c`,
`update_scale_factor_from_pixel_buffer()` calls
`set_font_for_control(label, label->font)` when the pixel buffer's
device scale changes from the initial value of 1 to 2. That function
does:

    new_font = strdup (font);
    free (label->font);
    label->font = new_font;

    if (strstr (font, "Mono") || strstr (font, "mono")) {
            ...
    }
    size_str = strrchr (font, ' ');

When the caller passes the control's own `label->font`, `font` points
to the freed buffer. The following `strstr()` and `strrchr()` calls are
a read-only use-after-free. They affect font selection and size parsing
only; upstream assessed the bug as having no security impact.

Resolute also carries `force-scale-guessing.patch`, which makes scale 2
apply to any display at least 2880x1620 (or 3:2 at 1800x1200). Common
4K displays therefore reach scale 2 even when their physical DPI would
previously have selected scale 1.

## Fix

Backport upstream `dcf23c0a` to the Plymouth source used by Core
Desktop, or update to Plymouth `26.134.222` or later. The backport is a
two-line change:

    -        if (strstr (font, "Mono") || strstr (font, "mono")) {
    +        if (strstr (new_font, "Mono") || strstr (new_font, "mono")) {
    ...
    -        size_str = strrchr (font, ' ');
    +        size_str = strrchr (new_font, ' ');

Both the initrd Plymouth embedded in `pc-kernel`'s `kernel.efi` and the
core-base rootfs Plymouth used for shutdown need the fix so the two
paths stay consistent. If the fix reaches Core Desktop through the
Resolute archive instead of a local backport, confirm the updated
package is in both builds.

## Verification

1. Rebuild or replace Plymouth in a test initrd/rootfs with the fix.
2. Boot Core Desktop with a scale-2 display, or force scale 2 with
   `plymouth.force-scale=2`, and inspect the boot and shutdown splash.
   Confirm labels use the configured font sizes and do not disappear.
3. Repeat at scale 1 and confirm rendering is unchanged.
4. Check `plymouthd` logs and coredumps for crashes or label errors.
5. Confirm the normal `label-pango` desktop path is unaffected.

## Existing Reports

No existing issue in this repository covers this bug, and no matching
Launchpad bug was found. Upstream report and fix:

- Merge request:
  https://gitlab.freedesktop.org/plymouth/plymouth/-/merge_requests/366
- Commit:
  https://gitlab.freedesktop.org/plymouth/plymouth/-/commit/dcf23c0adcb33cd3483cc952ad7d0ef083c2d80e

## Related Issues

- `20261221-plymouth-reload-drm-heads-race.md`
- `20261221-track-efidrm-kernel-switch.md`
- local-issues: `20261221-plymouth-missing-monospace-font.md`
