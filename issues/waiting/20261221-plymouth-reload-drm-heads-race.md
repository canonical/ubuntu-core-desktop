---
upstream:
  - https://gitlab.freedesktop.org/plymouth/plymouth/-/issues/368
  - https://gitlab.freedesktop.org/plymouth/plymouth/-/merge_requests/536
waiting_since: 2026-12-22
---

# Plymouth reload fails with "Could not initialize heads"

## Impact / Priority

Priority: Medium. On a normal (run-mode) boot after install, the Ubuntu
Core graphical splash does not appear; the boot shows the fallback
`details` text theme (systemd/boot text) until GDM starts. First-boot
install mode and shutdown still show the splash. No functionality is
lost, but the appliance boot experience is visibly inconsistent.

## Context

- With `quiet splash`, the Plymouth font fix (`Plymouth-monospace.ttf`)
  and the GDM AppArmor Plymouth socket rule, the first boot shows the
  BGRT/firmware splash and the Ubuntu Core splash with seeding messages.
- A subsequent run-mode boot and another reboot show no graphical
  splash; the shutdown splash still appears.
- `plymouth.debug=file:/run/plymouth-debug.log` on a run-mode boot
  showed:
  - `plymouth-start.service` starts at ~1.19s.
  - At 1.276s udev reports `/dev/dri/card1` (`virtio_gpu`); Plymouth
    opens it and fails with `query_device: Could not initialize heads`
    at 1.277s and again at 1.279s.
  - At 1.279s the change event is the connector hotplug event emitted
    by `drm_connector_register()` inside `drm_dev_register()`, still
    before `drm_client_setup()` runs.
  - At 1.283s `/dev/fb0` appears: `drm_client_setup()` has run the
    fbdev client, which probed connector 39 (preferred mode 1050x1050).
    No new card1 uevent is emitted after that probe.
  - At 1.760s `plymouth-reload.service` runs `plymouth reload`; with
    zero pixel displays, the `ubuntu-core` theme fails with
    `no pixel displays`, `bgrt` also fails, and Plymouth falls back to
    the built-in `details` theme.
  - At 4.100s a late udev add event for card1 (consistent with rootfs
    `systemd-udev-trigger.service` running `udevadm trigger
    --action=add`) makes Plymouth reopen card1. Connector 39 now
    exposes the probed mode, so the DRM renderer succeeds and attaches
    the pixel display to the already-loaded `details` splash.
  - GDM starts at ~6.8s and quits Plymouth, so the graphical theme
    never appears.
- The 4.1s time is not DRM initialization; the renderer is usable by
  ~1.283s. The 4.100s event is only the next card1 add event.
- First-boot install mode masks the race because
  `snap-initramfs-mounts` delays `plymouth-reload` until ~4.44s, after
  the renderer is already available. Shutdown works because
  `plymouth-reboot.service` starts after connectors are probed.

## Root Cause

Two Plymouth bugs compound:

1. Early `drmDropMaster()` before connector probing:
   - `virtio_gpu_probe()` calls `drm_dev_register()` and then
     `drm_client_setup()`, the standard DRM ordering. Card and connector
     uevents therefore fire before the in-kernel fbdev client calls
     `fill_modes()` to probe connectors.
   - Plymouth's DRM `load_driver()` calls `drmDropMaster()` immediately
     after opening the card (commit `3cb0ac59`, to avoid blocking fbdev
     palette updates). Its `drmModeGetConnector()` then runs as a
     non-master client.
   - Kernel `drm_mode_getconnector()` skips `fill_modes()` for
     non-master clients (commit `8f86c82aba8b`). The connector still
     has `status == unknown` and zero modes, so
     `create_heads_for_active_connectors()` returns false and logs
     `Could not initialize heads`.
   - After the fbdev client probes at ~1.283s, no card1 uevent is sent,
     so Plymouth does not retry the discarded renderer until the 4.100s
     rootfs udev trigger.
2. Permanent `details` fallback:
   - `plymouth reload` at 1.760s runs with zero pixel displays and
     `plymouthd_show_default_splash()` falls through to the built-in
     `details` plugin without recording that the fallback was
     involuntary.
   - When the pixel display arrives at 4.100s,
     `plymouthd_handle_pixel_display_added()` sees a non-NULL splash and
     attaches the display to `details`; it never retries the configured
     graphical theme.

## Existing Reports

No exact upstream duplicate was found. Closest reports:

- Plymouth #310: black screen when a monitor powers on late; proposes
  periodic DRM re-enumeration, not the early probe race or details
  fallback.
- Plymouth #264 and #326: slow DRM probe / `DeviceTimeout` fallback to
  text, not reload with zero pixel displays.
- Plymouth #34: old closed race producing text instead of graphical;
  different mechanism, fixed by increasing timeout.
- Plymouth #343, #344, #349, #366: multi-card probing, master handling,
  and simpledrm replacement/hotplug issues; different symptoms.
- Launchpad #2191100: KMS driver replaces simpledrm after
  `DeviceTimeout`, causing terminal ownership loss; mentions
  `Could not initialize heads` for a terminal-less secondary card, but
  a different root cause.

## Fix

Upstream Plymouth main:

1. Hold DRM master across the initial connector probe: remove the
   unconditional `drmDropMaster()` from `load_driver()` and drop master
   at the end of `query_device()` on all paths, before activation or
   fbdev palette work. This lets the first `drmModeGetConnector()` run
   `fill_modes()` as master and populate connector state immediately.
2. Track involuntary non-graphical fallback in `plymouthd_splash_t`.
   When `plymouthd_show_default_splash()` loads a splash without pixel
   displays while none are available, mark it as a display fallback.
   When `plymouthd_handle_pixel_display_added()` sees that state, hide
   and clear the fallback splash and retry
   `plymouthd_show_default_splash()` with the new pixel display.
   Explicit `details` selections (`splash=verbose`, serial console,
   user toggle) must not be overridden.

The boot-time splash comes from Plymouth inside the initrd embedded in
`pc-kernel`'s `kernel.efi`; local verification can rebuild Plymouth and
replace it in a test initrd/kernel.efi without waiting for a new signed
kernel snap. A permanent release still needs the fixed Plymouth package
in `pc-kernel`'s initrd (and the base snap rootfs package for
consistency).

## Upstream

- Issue:
  https://gitlab.freedesktop.org/plymouth/plymouth/-/issues/368
- Merge request:
  https://gitlab.freedesktop.org/plymouth/plymouth/-/merge_requests/536
- Branch: `chris-bainbridge/plymouth` `fix/drm-probe-master-details-fallback`,
  targeting `main`
- Commits: `a87b6760` and `40364c7e`
- Independent review: passed. Coverage caveat: the unit test covers the
  display-fallback flag and reset, not the full
  `plymouthd_handle_pixel_display_added()` retry path; that path was
  also not hit in the QEMU boot with Fix 1 active.

## Verification

Tested upstream Plymouth `origin/main` (`3d8a3934`, version 26.349.632)
with two commits:

- `a87b6760` drm: probe connectors before dropping master
- `40364c7e` plymouthd: retry default splash when a display appears

Results:

- `meson test`: 61 passed, 1 skipped, 0 failed.
- Rebuilt Plymouth and replaced `plymouthd`, libs and plugins in the
  test image's `pc-kernel` initrd/UKI (no new signed snap yet).
- Second and third run-mode boots under OVMF + `virtio-vga` show the
  Ubuntu Core graphical splash (logo, spinner, "Starting system...")
  and then the GDM greeter. No details text or console leakage appears.
- Debug boot with the patched initrd shows:
  - `1.323s`: card1 add event creates the 1050x1050 renderer head;
    renderer opens at `1.327s`.
  - `1.826s`: reload loads `ubuntu-core`; no `no pixel displays`
    fallback and no `Could not initialize heads`.
  - The full log contains zero occurrences of
    `Could not initialize heads`.
- First boot in the same test still used the original seed kernel
  (install mode already worked); shutdown uses the rootfs Plymouth,
  which was not changed.
- The early-probe fix means the involuntary details fallback is not
  hit in this boot; the new fallback state is covered by the
  `test-boot-splash` unit test. The fallback retry path still needs a
  boot where reload runs with no pixel display (for example on another
  driver with a longer probe race).

A permanent release still needs the fixed Plymouth package in
`pc-kernel`'s initrd (and the base snap rootfs package for
consistency).

## References

- `20261221-track-efidrm-kernel-switch.md`
- core-base PR: https://github.com/canonical/core-base/pull/509
