# HiDPI 4K text is unreadable in boot and recovery

## Impact / Priority

Priority: Medium. On a 4K display, regular-sized bitmap text in
early boot and recovery is unreadable. Normal desktop sessions scale
through Wayland, but the text before GDM (GRUB, kernel messages and
some recovery paths) can be extremely small.

4K VM tests found that enabling `drm_log` hides the Plymouth FDE
recovery-key prompt and the recovery and factory-reset messages. With
fbcon gone, Plymouth falls back to a text display on `/dev/tty1` that
is not rendered; the fallback was confirmed with Plymouth debug for
the FDE prompt and inferred from the unchanged 1280x800 firmware
scanout for recovery and factory reset. The cmdline change was
therefore reverted; enabling `drm_log` is blocked until that path is
fixed.

## Motivation

A 4K monitor is now common desktop hardware. Text that looks normal
on a 1080p display is roughly half the physical size on a 4K display
at the same resolution. The boot path should not depend on users
reading tiny bitmap text, and recovery must stay usable on a 4K
screen.

## Current findings

### Kernel support and command line

- The store `pc-kernel` 7.0.0-48 config already has
  `CONFIG_DRM_CLIENT_LOG=y`, `CONFIG_DRM_CLIENT_DEFAULT_FBDEV=y`,
  `CONFIG_DRM_FBDEV_EMULATION=y`, `CONFIG_FONT_TER16x32=y`,
  `CONFIG_DRM_PANIC=y` and `CONFIG_DRM_SIMPLEDRM=y`.
- Selecting `drm_log` needs both `drm_client_lib.active=log` and
  `console=drm_log`. `console=drm_log` must come before the serial
  `console=` argument so `/dev/console` stays on the serial port.
- On 7.0, the manual scale parameter is `drm_client_lib.scale=N`,
  not `drm_log.scale=N`. The 7.0 Makefile links `drm_log.o` into
  `drm_client_lib.o`. Confirmed on the 7.0 `pc-kernel` at boot:
  `/sys/module/drm_client_lib/parameters/` has `active` and `scale`;
  `active=log`, `scale=1` by default, and `scale=2` when passed.
- The gadget `cmdline.extra` is shared by run, recover and
  factory-reset boots. Enabling the arguments in `build.sh` therefore
  enables `drm_log` in core recovery as well.
- Changing `cmdline.extra` changes the kernel command line measured
  for TPM FDE. Existing encrypted installs may need snapd to reseal,
  or may fall back to the recovery-key prompt after an update. A
  fresh encrypted install with the new cmdline auto-unlocked; updating
  an existing encrypted install was not tested because the change was
  reverted.

### 4K scaling in `drm_log`

- Linux 7.0 uses `get_default_font()`. At 3840x2160 this selects
  `TER16x32`, giving 240x67 characters at scale 1 (16x32 px cell).
  Tested: legible at native size but small. At 1080p it selects
  `VGA8x16`, giving the same 240x67 grid at 8x16 px; the 4K cell is
  twice as large in pixels, not half the relative grid. With
  `drm_client_lib.scale=2` at 4K the grid is 120x33 with 32x64 px
  cells and is clearly readable, but has only 33 rows.
- Linux 7.5 adds automatic integer scaling aimed at about 120x50
  characters. The posted patch uses
  `min(round(cols/120), round(rows/50))`; with 4K and `TER16x32` that
  evaluates to scale 1. That may still be small at 4K.
- Do not hardcode `scale=2` in the image cmdline. It makes text too
  large on smaller displays. Use it only for the temporary visibility
  test.
- 7.0 `drm_log` also has no scrolling: it wraps `scanout->line` and
  clears lines ahead, so new lines overwrite top rows with a moving
  two-row gap and boot replay rotates out of order. Early info
  messages are also missing on screen (see Test results).

### Plymouth, FDE and the initrd

- The FDE prompt is Plymouth, not `drm_log`. The `pc-kernel` initrd
  contains Plymouth `24.004.60+git20250831.4a3c171d-0ubuntu8`, DRM
  rendering, HiDPI device-scale detection, libxkbcommon and the
  xkeyboard-config data under `/usr/share/X11/xkb`.
- That Plymouth version predates the upstream `label-freetype` HiDPI
  use-after-free fix `dcf23c0a`. Scale 2 triggers the affected font
  path. The 4K FDE prompt test never reached the pixel/HiDPI path
  because Plymouth fell back to an invisible text display, so the
  HiDPI font path remains unexercised at 4K.
- Core currently has no user-passphrase unlock keyslot flow; the
  fallback prompt is the recovery-key prompt. It uses the same
  Plymouth display path as a future passphrase prompt.
- `drm_log` probes connectors lazily on its first console write.
  Normal boot: first write about 5.4-5.9s, after Plymouth's 4.029s
  retry. FDE recovery-key prompt: no console write until after unlock,
  so connectors stay unprobed; Plymouth logs `Could not initialize
  heads` at 1.227s and 9.112s and falls back to a non-graphical 80x25
  text display on `/dev/tty1`, invisible with no fbcon. This is the
  existing race in `20261221-plymouth-reload-drm-heads-race.md` made
  fatal for prompt visibility.

### Recovery and text consoles

- `drm_log` prints only kernel `kmsg`. It is output-only and does not
  provide a TTY or virtual console. Userspace text written to
  `/dev/tty0` or a VT is invisible without fbcon or kmscon.
- Core Desktop masks `console-conf@.service` and `getty@tty1.service`.
  In recovery, `serial-console-conf@ttyS0.service` runs briefly and
  then starts `serial-getty@ttyS0`; serial root login works, but there
  is no network/SSH and `/run/snapd-recovery-chooser-triggered` is
  absent. There is no local text recovery chooser today. If a local
  recovery chooser is required, it needs a graphical UI or kmscon, not
  `drm_log`.
- `plymouth-show-recover.service` and
  `plymouth-show-factory-reset.service` run `plymouth display-message`
  (`Starting recovery system...` and `Resetting to factory
  defaults...`). With `drm_log` and no fbcon, both messages are
  invisible; the display stays on the 1280x800 firmware screen (and
  manual `plymouth display-message` also produces no visible change).
  Recovery `snap reboot --run` returns to run mode.
- Factory reset also fails from a cause unrelated to `drm_log`: snapd
  errors with `cannot write the marker file: open
  /run/mnt/ubuntu-seed/device/fde/ubuntu-save.recovery.sealed-key.factory-reset:
  no such file or directory`. Core26 uses `ubuntu-fde` LUKS tokens,
  while snapd `writeFactoryResetMarker` expects a legacy sealed-key
  file. The system stays stuck in factory-reset mode. Tracked in
  `20261223-factory-reset-missing-legacy-sealed-key.md`. The failure
  was not retested without `drm_log`, but its root cause is in snapd's
  marker handling.

### GRUB

- GRUB normally runs two hidden stages with a 3-second timeout:
  `ubuntu-seed` uses `grub-recovery.cfg` (Continue to run mode,
  Recover, Install, Factory reset, UEFI Firmware Settings), then
  `ubuntu-boot` uses `grub.cfg` (Run, Fallback).
- The menu can be shown at the first stage by holding Shift or
  pressing Esc/F4 during the hidden timeout. This needs no GRUB
  setting edit.
- Persistent visibility is not a supported setting. `timeout_style`
  is baked into snapd's managed boot assets, and `grubenv` does not
  load it. Editing `/EFI/ubuntu/grub.cfg` is unsupported and affects
  the measured boot chain.
- The recovery menu assigns hotkey `i` to both Install and Factory
  reset; GRUB uses the first match, so `i` is ambiguous. GRUB text is
  also unscaled on a 4K display.

## Progress

- [x] Source change committed as `d9af826`: both default and debug
  `cmdline_extra` in `build.sh` added
  `drm_client_lib.active=log console=drm_log` before the serial
  `console=`. No scale argument. `bash -n build.sh` passed.
- [x] Changed image built at commit `e3ed9b0` with a disk-backed
  `UCD_BUILD_DIR`. `pc-kernel 7.0.0-56.56` (store rev 4051), local
  snapd `2.76.3+gdev.81`, preseeded.
- [x] Normal 4K boot tested and compared with the pre-change baseline.
- [x] 4K FDE encrypted install and recovery-key prompt tested. The
  prompt is invisible when `drm_log` replaces fbcon.
- [x] 4K `drm_log` visibility and scaling tested with
  `plymouth.enable=0`, no `quiet` and GDM masked.
- [x] Recovery and factory-reset 4K tests completed. Both Plymouth
  messages are invisible with `drm_log`; factory reset also fails on a
  separate core26 sealed-key bug.
- [x] Source change reverted in `29d0b29` because normal boot, FDE and
  factory reset did not all pass. `build.sh` is back to the old
  cmdline; `docs/build-tools.md` matches it again.
- `run-qemu.sh` hardcodes `xres=1050,yres=1050`; the 4K tests needed a
  temporary QEMU invocation or copy with `xres=3840,yres=2160`.
- Existing-install TPM resealing after a cmdline change was not tested
  because the change was reverted.

## Test results

### Normal 4K boot (changed vs pre-change baseline)

- Boot reaches GDM/desktop at 3840x2160: PASS. GDM active, GNOME shell
  running, CRTC mode 3840x2160.
- `/proc/cmdline`: `drm_client_lib.active=log console=drm_log` appears
  before the final serial `console=ttyS0,115200n8`.
- `/sys/module/drm_client_lib/parameters/active` = `log`, `scale` = `1`.
  `/proc/consoles` contains `drm_log0`.
- No `/dev/fb*`, `/proc/fb` empty, vtconsole only `(S) dummy device`,
  debugfs shows `drm_log` as internal client and no fbdev client.
- Serial console and `systemd.journald.forward_to_console=1` output work.
- Plymouth handoff: FAIL, existing race unchanged. Plymouth debug on
  the changed image shows `Could not initialize heads` at 1.284s,
  1.285s and 4.029s, `no pixel displays`, and the details fallback.
  The baseline also shows the details fallback instead of a graphical
  splash; no 4K Plymouth debug log was captured on the baseline, and
  the existing 1050x1050 record in
  `20261221-plymouth-reload-drm-heads-race.md` shows the same race.
- Regression in the visible fallback: baseline shows scrolling
  systemd details text through fbcon at 4K; changed shows only one
  tiny `drm_log` kernel line on black because fbcon/fbdev is gone.
  Both are 240x67 characters and unreadable at 4K. `drm_log` probes
  connectors lazily at its first console write (about 5.4-5.9s),
  after Plymouth's retry at 4.029s.
- Consistent over two normal changed boots, one changed debug boot,
  two baseline run-mode boots and one baseline fresh non-secure boot.

### FDE encrypted install and recovery-key prompt

- Fresh Secure Boot + swtpm encrypted install at 4K: PASS.
  `SECUREBOOT=1`, `/dev/tpm0`, `ubuntu-save-enc` and
  `ubuntu-data-enc` LUKS containers, run-mode auto-unlock to
  GDM/desktop at 3840x2160, `drm_log` active and no `/dev/fb*`.
- Forcing the recovery-key prompt with fresh TPM state: PASS. TPM
  unseal fails (`TPM_CC_Load: TPM_RC_INTEGRITY + TPM_RC_P +
  TPM_RC_1` for `default` and `default-fallback`) and the system waits
  for the recovery key.
- Recovery-key prompt visibility: FAIL. Plymouth logs `Could not
  initialize heads` at 1.227s and 9.112s, then creates a non-graphical
  text display on `/dev/tty1`; that 80x25 text display is not rendered
  because `drm_log` has no fbcon. The display stays on the 1280x800
  TianoCore firmware screen until after unlock, when `drm_log` makes
  its first console write and the desktop appears at 3840x2160. The
  Plymouth debug log came from a second disposable run with
  `plymouth.debug=file:...` added to grubenv.
- No `label-freetype` HiDPI crash/use-after-free was seen, because the
  pixel prompt path never rendered. `DeviceScale` was unset in the
  initrd.
- Keyboard input works: QMP `send-key` of the 40-digit recovery key and
  Enter unlocks and reaches GDM/desktop at 4K. The journal records
  auth success and `Cannot notify user of auth success: the auth
  requestor is not available`. Physical keyboard input was not tested.

### 4K drm_log visibility and scaling

Test cmdline: `plymouth.enable=0`, no `quiet`, GDM masked/stopped,
`drm_client_lib.active=log console=drm_log` before serial `console=`.

| Case | Result | Grid / cell |
| --- | --- | --- |
| 1080p, default scale | PASS | 240x67, 8x16 px |
| 4K, default scale 1 | PASS | 240x67, 16x32 px |
| 4K, `drm_client_lib.scale=2` | PASS | 120x33, 32x64 px |

- `drm_log` renders kernel text in all three cases; no blank screen,
  Plymouth or GDM overlay. `drm_log0` is in `/proc/consoles`,
  `/proc/fb` is empty, no `/dev/fb*`, vtconsole is dummy.
- 4K scale 1 is legible at native size but small; scale 2 is clearly
  readable (~2x linear size) with only 33 rows. Scale 2 is test-only,
  not in the shipped cmdline.
- `drm_log` issues found: no scrolling/circular wrap (Linux 7.0 wraps
  `scanout->line` and clears lines ahead, so new lines overwrite top
  rows with a moving 2-row gap; boot replay exceeds rows and rotates
  order, worse at scale 2); early info messages are missing on screen
  (only the first ~63 console records through `ACPI: FACS` at 1080p,
  then jump to later `KERN_ERR`; cause not verified, possibly
  `CON_PRINTBUFFER`/nbcon drain across simpledrm to virtio_gpu).
- Console handover: enabled ~0.22-0.24s, disabled ~1.40-1.44s,
  re-enabled ~1.42-1.46s. Early text is drawn at 1280x800 before the
  mode switch; one 4K scale-2 frame was fully black at the switch.
  After the first 4K frame, text draws progressively over ~1.2-2s and
  is stable, with no flicker.

### Recovery and factory reset

- Normal 4K boot of the preserved encrypted state: PASS. `drm_log`
  active, LUKS mapped, GDM/desktop at 3840x2160, SSH and serial root
  login work.
- `snap reboot --recover`: enters recovery mode with
  `snapd_recovery_mode=recover`, `drm_log` active and no `/dev/fb*`.
  LUKS auto-unlocks without a recovery-key prompt. The display stays
  on the 1280x800 firmware screen while
  `plymouth-show-recover.service` runs `plymouth display-message
  --text='Starting recovery system...'`; after the first `drm_log`
  write the 4K screen shows only one tiny kernel line. The recovery
  message is invisible.
- Recovery has no local chooser: `console-conf@` and `getty@tty1` are
  masked, `serial-console-conf@ttyS0` runs briefly then starts
  `serial-getty@ttyS0`, `/run/snapd-recovery-chooser-triggered` is
  absent, network/SSH is down and serial root login works.
  `snap reboot --run` returns to run mode.
- `snap reboot --factory-reset`: enters factory-reset mode with
  `snapd_recovery_mode=factory-reset`, `drm_log` active and no
  `/dev/fb*`. `plymouth-show-factory-reset.service` runs
  `plymouth display-message --text='Resetting to factory
  defaults...'`, but the display stays on the 1280x800 firmware screen
  and the message is invisible. Manual `plymouth display-message` also
  produces no visible change.
- Factory reset completion: FAIL from a cause unrelated to `drm_log`.
  snapd task fails with `cannot write the marker file: open
  /run/mnt/ubuntu-seed/device/fde/ubuntu-save.recovery.sealed-key.factory-reset:
  no such file or directory`; core26 uses `ubuntu-fde` LUKS tokens,
  while `writeFactoryResetMarker` expects a legacy sealed-key file.
  The system stays in factory-reset mode and re-enters it on reboot;
  `snap reboot --run` fails with unsupported mode `factory-reset`.
  Tracked in `20261223-factory-reset-missing-legacy-sealed-key.md`.
  This was not retested without `drm_log`, but the failing code path is
  in snapd's marker handling.
- Recovery/factory-reset boots were not re-run with `plymouth.debug`;
  the same DRM head-init race as the FDE prompt is inferred from the
  unchanged 1280x800 firmware scanout. Recovery later switched to 4K
  on the first `drm_log` write; factory-reset mode showed no later 4K
  switch or `drm_log` write.

## Plan

1. Add `drm_client_lib.active=log console=drm_log` before the serial
   `console=` argument in the default and debug `cmdline_extra` in
   `build.sh`. Do not add a scale argument.
2. Build a changed image and a baseline image with `./go-build gnome`
   and boot with `./go-run-gnome`, using a disk-backed build directory
   and a 4K QEMU display.
3. Normal boot check: verify the cmdline order, `drm_client_lib`
   parameters, `drm_log` in `/proc/consoles`, no `/dev/fb0` or fbcon
   attachment, working serial console, and Plymouth to GDM handoff.
   Compare against the baseline for the existing Plymouth race.
4. Visibility test: boot with `plymouth.enable=0`, without `quiet`
   and with GDM masked. Capture PNG screenshots at 1080p and 4K with
   default scale and with `drm_client_lib.scale=2`.
5. FDE test: install an encrypted image with Secure Boot and swtpm,
   verify automatic unlock, then force the recovery-key prompt by
   booting with no or fresh TPM state. Check the 4K prompt, keyboard
   input and unlock.
6. Recovery test: from a disposable encrypted overlay, run
   `snap reboot --recover` and `snap reboot --factory-reset`. Check
   `drm_log` in `/proc/cmdline`, readable Plymouth messages at 4K,
   and that factory reset completes. Record that no local text
   recovery menu is expected.
7. If practical, test an existing encrypted install updated to the
   new cmdline to check TPM resealing.
8. Update this issue with the exact diff, test results, screenshots
   and gaps. Keep the `build.sh` change only if normal boot, FDE and
   factory reset all pass. Result: the change was reverted in `29d0b29`
   because the FDE and recovery/factory-reset messages are invisible.

## Open questions

- Should Ubuntu request a backport of the 7.5 `drm_log` scaling
  changes, or a different fix for 4K with `TER16x32`?
- Does the `pc-kernel` initrd need a newer Plymouth for the
  `label-freetype` HiDPI fix?
- The existing Plymouth connector-probe race must be fixed before
  enabling `drm_log`: with no fbcon, Plymouth's text fallback is
  invisible. Should the fix make Plymouth probe/initialize DRM heads
  reliably, or keep a framebuffer console available for fallback?
- Is a local recovery UI required, or is serial/SSH recovery enough
  for Core Desktop?
- Should GRUB get a scaled font/theme, or is the hidden menu enough?

## References

- `20261221-plymouth-reload-drm-heads-race.md`
- `20261223-factory-reset-missing-legacy-sealed-key.md`
- `20261221-track-efidrm-kernel-switch.md`
- `20261221-switch-ubuntu-core-desktop-to-uefi-only.md`
- `20261218-production-image-build-and-ssh-defaults.md`
- https://lists.freedesktop.org/archives/dri-devel/2026-November/618840.html
- https://phoronix.com/news/Linux-7.5-Better-DRM-Log
