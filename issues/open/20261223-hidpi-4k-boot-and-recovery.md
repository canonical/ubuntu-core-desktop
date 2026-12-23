# HiDPI 4K text is unreadable in boot and recovery

## Impact / Priority

Priority: Medium. On a 4K display, regular-sized bitmap text in
early boot and recovery is unreadable. Normal desktop sessions scale
through Wayland, but the text before GDM (GRUB, kernel messages and
some recovery paths) can be extremely small.

This becomes a higher-risk change if `drm_log` is enabled without
checking Plymouth. A failure there could hide the FDE unlock prompt
or the factory-reset message. No 4K VM test has been run yet, so the
actual readability of the Plymouth prompt is still unverified.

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
  `drm_client_lib.o`; the running 7.4 host exposes `scale` and
  `active` under `/sys/module/drm_client_lib/parameters/`. Confirm
  the same names on the 7.0 `pc-kernel` at boot.
- The gadget `cmdline.extra` is shared by run, recover and
  factory-reset boots. Enabling the arguments in `build.sh` therefore
  enables `drm_log` in core recovery as well.
- Changing `cmdline.extra` changes the kernel command line measured
  for TPM FDE. Existing encrypted installs may need snapd to reseal,
  or may fall back to the recovery-key prompt after an update.

### 4K scaling in `drm_log`

- Linux 7.0 uses `get_default_font()`. At 3840x2160 this selects
  `TER16x32`, giving 240x67 characters at scale 1. That is still small
  on a 4K monitor.
- Linux 7.5 adds automatic integer scaling aimed at about 120x50
  characters. The posted patch uses
  `min(round(cols/120), round(rows/50))`; with 4K and `TER16x32` that
  evaluates to scale 1. This needs a screenshot test rather than
  assuming 7.5 solves 4K.
- Do not hardcode `scale=2` in the image cmdline. It makes text too
  large on smaller displays. Use it only for the temporary visibility
  test.

### Plymouth, FDE and the initrd

- The FDE prompt is Plymouth, not `drm_log`. The `pc-kernel` initrd
  contains Plymouth `24.004.60+git20250831.4a3c171d-0ubuntu8`, DRM
  rendering, HiDPI device-scale detection, libxkbcommon and the
  xkeyboard-config data under `/usr/share/X11/xkb`.
- That Plymouth version predates the upstream `label-freetype` HiDPI
  use-after-free fix `dcf23c0a`. Scale 2 triggers the affected font
  path. The 4K FDE prompt must be checked for crashes or bad text.
- Core currently has no user-passphrase unlock keyslot flow; the
  fallback prompt is the recovery-key prompt. It uses the same
  Plymouth display path as a future passphrase prompt.
- `drm_log` probes connectors lazily on its first console write. That
  may make the existing Plymouth “Could not initialize heads” race
  worse, especially before the initrd FDE prompt. Compare baseline
  and changed boots, and check the relationship to
  `20261221-plymouth-reload-drm-heads-race.md`.

### Recovery and text consoles

- `drm_log` prints only kernel `kmsg`. It is output-only and does not
  provide a TTY or virtual console. Userspace text written to
  `/dev/tty0` or a VT is invisible without fbcon or kmscon.
- Core Desktop currently masks `console-conf@.service`,
  `getty@tty1.service` and `serial-console-conf@ttyS0.service`.
  There is no local text recovery chooser today. The factory-reset
  path is automated and shows a Plymouth message. If a local recovery
  chooser is required, it needs a graphical UI or kmscon, not
  `drm_log`.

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
  `cmdline_extra` in `build.sh` now have
  `drm_client_lib.active=log console=drm_log` before the serial
  `console=`. No scale argument. `bash -n build.sh` passes.
- [x] Changed image built at commit `e3ed9b0` with a disk-backed
  `UCD_BUILD_DIR`. `pc-kernel 7.0.0-56.56` (store rev 4051), local
  snapd `2.76.3+gdev.81`, preseeded.
- [x] Normal 4K boot tested and compared with the pre-change baseline.
- [x] 4K FDE encrypted install and recovery-key prompt tested. The
  prompt is invisible when `drm_log` replaces fbcon, so the shipped
  change is blocked until that is fixed.
- [x] 4K `drm_log` visibility and scaling tested with
  `plymouth.enable=0`, no `quiet` and GDM masked.
- [ ] Recovery/factory-reset 4K test still running.
- Existing `/home/chrb/git/ubuntu-core-desktop/build/pc.img` is a
  pre-change baseline image (no `drm_log`) paired with the Phase 4B
  overlay and OVMF vars. Do not overwrite it.
- `run-qemu.sh` hardcodes `xres=1050,yres=1050`; the 4K test needs a
  temporary QEMU invocation or copy with `xres=3840,yres=2160`.
- `docs/build-tools.md` still shows the old `cmdline_extra`; update it
  when the change is confirmed.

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
  The same race and details fallback occur on the baseline.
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
- Forced recovery-key prompt with fresh TPM state: FAIL. TPM unseal
  fails as expected and the system waits for the recovery key, but
  the prompt is invisible. Plymouth logs `Could not initialize heads`
  at 1.227s and 9.112s, then creates a non-graphical text display on
  `/dev/tty1`; that 80x25 text display is not rendered because
  `drm_log` has no fbcon. The display stays on the 1280x800 TianoCore
  firmware screen until after unlock, when `drm_log` makes its first
  console write and the desktop appears at 3840x2160.
- No `label-freetype` HiDPI crash/use-after-free was seen, because the
  pixel prompt path never rendered. `DeviceScale` was unset in the
  initrd.
- Keyboard input works: typing the 40-digit recovery key and Enter
  unlocks and reaches GDM/desktop at 4K. Evidence: serial/journal logs
  and PNG screenshots retained in local test scratch.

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
  re-enabled ~1.42-1.46s. No flicker/blank after mode switch; text
  draws progressively over ~1.2-2s.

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
   factory reset all pass.

## Open questions

- Should Ubuntu request a backport of the 7.5 `drm_log` scaling
  changes, or a different fix for 4K with `TER16x32`?
- Does the `pc-kernel` initrd need a newer Plymouth for the
  `label-freetype` HiDPI fix?
- Does the existing Plymouth connector-probe race need to be fixed
  in the initrd before enabling `drm_log`?
- Is a local recovery UI required, or is serial/SSH recovery enough
  for Core Desktop?
- Should GRUB get a scaled font/theme, or is the hidden menu enough?

## References

- `20261221-plymouth-reload-drm-heads-race.md`
- `20261221-track-efidrm-kernel-switch.md`
- `20261221-switch-ubuntu-core-desktop-to-uefi-only.md`
- `20261218-production-image-build-and-ssh-defaults.md`
- https://lists.freedesktop.org/archives/dri-devel/2026-November/618840.html
- https://phoronix.com/news/Linux-7.5-Better-DRM-Log
