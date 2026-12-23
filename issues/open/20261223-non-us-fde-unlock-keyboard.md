# Non-US keyboard layout at the FDE unlock prompt

## Impact / Priority

Priority: High for production encrypted images; no current end-user impact
on development images. Current images are dangerous previews with
`storage-safety: prefer-encrypted`, TPM auto-unlock, and no passphrase
unlock flow. When TPM unsealing fails, or a recovery key is needed, the
initrd falls back to the US layout regardless of the layout selected in
the first-boot wizard.

That can lock out non-US users at the exact moment they are recovering a
device. It is not limited to passphrases: the recovery key is 40 decimal
digits in eight groups of five, but AZERTY, Czech/Slovak QWERTZ, and
localized-digit layouts can remap top-row digits. Laptops often have no
numeric keypad. A production image must not require a US keyboard to
unlock encrypted storage.

## Context

- The first-boot wizard backend (`provd`) calls
  `org.freedesktop.locale1.SetX11Keyboard(layout, model, variant,
  options, false, false)`. `convert=false` leaves `KEYMAP=us` in
  `/etc/vconsole.conf` and updates the `XKB*` fields.
- `/etc/writable/vconsole.conf` is on the encrypted `ubuntu-data`
  partition. The initrd cannot read it before unlock.
- The initrd contains `plymouth-set-keymap.service`, which runs before
  `plymouth-start.service`. It reads `snapd.xkb` from the kernel command
  line and writes `/etc/default/keyboard` in the runtime initramfs.
  Plymouth uses those XKB settings for the unlock prompt.
- The signed `kernel.efi`/initrd is immutable on disk. The service writes
  to the writable tmpfs rootfs created by the kernel when the initrd is
  unpacked.
- `snapd.xkb` lives in the mutable bootloader config on `ubuntu-boot`.
  Snapd seals the kernel command line through the systemd-stub
  measurement in PCR 12 (`initramfsPCR = 12`). Direct edits to `grubenv`
  pass Secure Boot but break TPM unsealing.
- Snapd's `update-gadget-cmdline` path calls `observeCommandLineUpdate()`,
  records the old and candidate command lines in the modeenv, and
  reseals the TPM policy before writing the boot variables.
- Current snapd has `ensureEarlyBootXKBConfigUpdated()` gated on
  `model.HybridClassic()`. Core Desktop models are not hybrid, so snapd
  never writes `snapd.xkb` after the wizard changes the layout.
- Even without that gate, `keyboard.XKBConfigListener` watches `/etc`
  and `/etc/default`. On Core Desktop, `systemd-localed` is configured
  with `SYSTEMD_ETC_VCONSOLE_CONF=/etc/writable/vconsole.conf` and writes
  that file with temp-file plus rename in `/etc/writable`. The watched
  paths are symlinks to that file, so inotify on `/etc` does not see the
  change.
- `update-gadget-cmdline` updates only the run-mode bootloader on
  `ubuntu-boot`. Recovery mode uses a separate bootloader config on
  `ubuntu-seed`; snapd does not currently update recovery command lines.
- `snapd.xkb` is a comma-separated single-layout encoding:
  `layout,model,variant,options`. `KernelCommandLineFragment()` keeps
  only the first layout and variant. XKB itself uses commas inside
  multi-layout lists, so preserving multiple layouts needs a new encoding
  or escaping scheme in both snapd and the initrd parser.
- Current FDE supports TPM auto-unlock and recovery-key fallback. A
  user-set passphrase unlock flow is not implemented; snapd and secboot
  can prompt for passphrases, but our installer does not create passphrase
  keyslots.

## Findings Already Verified

- `provd` writes through system-level localed, not only per-user GNOME
  settings. The missing listener event is a snapd/Core path bug.
- The shipped `snaps/snapd.snap` is `2.76.3+gdev.75` and contains the
  early-commit fix (`earlyCommitCommandLineAppendTransaction`). The
  current local snapd tree also has it.
- The current `pc-kernel_4023` `kernel.efi` contains
  `set-plymouth-keymap` and the `snapd.xkb` handling. The service is
  enabled in `sysinit.target.wants` and ordered before
  `plymouth-start.service`. Runtime behaviour with a real unlock prompt
  is not yet verified.
- The recovery key parser accepts ASCII digits and optional spaces or
  hyphens. It does not accept localized digits.

## Plan

### Phase 0: Reproduce and confirm the current failure

1. Boot a test image with Secure Boot, TPM 2.0/swtpm, and FDE. Confirm
   TPM auto-unlock works before changing anything.
2. Complete the wizard with a non-US layout, for example French
   (`fr`, AZERTY). On the running system verify:
   - `/etc/writable/vconsole.conf` contains `KEYMAP=us` and the expected
     `XKBLAYOUT=fr`, `XKBMODEL`, `XKBVARIANT`, and `XKBOPTIONS`.
   - `/etc/vconsole.conf` and `/etc/default/keyboard` are still symlinks
     to the writable file.
   - `snapd` debug logs show no `XKBConfigListener` event and no
     `update-gadget-cmdline` change.
3. Force a real TPM unseal failure without wiping TPM state: at the GRUB
   menu press `e`, append a harmless dummy argument such as `testpcr=1`,
   leave the rest of the command line untouched, and boot. Confirm the
   recovery-key prompt appears with the US layout.
4. Check the supported-layout matrix for ASCII top-row digits:
   - US, UK, German, and most Latin layouts: digits unshifted.
   - French AZERTY and some Czech/Slovak variants: digits need Shift.
   - Russian, Ukrainian, Greek, Hebrew: top row still emits ASCII digits.
   - Arabic, Persian, Thai, Devanagari, and similar: top row may emit
     localized digits or symbols.
   Record which layouts can fail recovery-key entry without a numeric
   keypad or US fallback.

### Phase 1: Make snapd see layout changes on Core Desktop

1. Fix `keyboard.XKBConfigListener` so it detects localed updates on Core
   Desktop. Prefer one of:
   - Subscribe to `org.freedesktop.locale1` `PropertiesChanged` on the
     system bus and handle localed idle-exit/reactivation.
   - Or resolve symlink targets with `filepath.EvalSymlinks` and watch
     the resolved parent directories (`/etc/writable` as well as
     `/etc` and `/etc/default`), matching resolved event paths.
   Do not hardcode `/etc/writable` without resolving symlinks.
2. Add listener tests for:
   - A symlink in `/etc` pointing to a file in another directory.
   - Atomic temp-file plus rename in the target directory.
   - Missing files and localed restart.
3. Remove the `HybridClassic` gate in
   `ensureEarlyBootXKBConfigUpdated()` so Core Desktop models sync the
   early-boot XKB fragment after seeding. Keep the existing checks for
   run mode, seeded state, and valid device context.
4. Add a unit test proving a non-hybrid Core model creates and updates
   `snapd.xkb`.
5. Confirm the initial post-seeding sync writes the current localed
   layout, and that a later GNOME Settings keyboard change triggers the
   listener and a new `update-gadget-cmdline` change.

### Phase 2: Add a race-free wait path for the wizard

1. Do not have `provd` edit bootloader files directly. Route the update
   through snapd so `observeCommandLineUpdate()` reseals the TPM policy.
2. Add a narrow snapd trigger/API (REST endpoint, D-Bus method, or small
   root helper) that:
   - Asks snapd to sync the current localed XKB configuration now.
   - Synchronously creates the `update-gadget-cmdline` change and returns
     its change ID, or blocks until the change finishes.
   - Is usable by the confined wizard without granting broad
     `snapd-control`.
3. Have `provd` call this trigger after `SetX11Keyboard()` and wait for
   completion with a bounded timeout before allowing the wizard to finish
   or a reboot. Surface a clear error on timeout; never report success
   when the boot command line was not updated.
4. If an explicit trigger is not used, expose a converged-state check:
   committed `snapd.xkb` equals the expected value, with the active change
   included. A simple "no active change" poll is racy because the
   listener may not have created the change yet.
5. Verify the wizard wait does not hang and that `update-gadget-cmdline`
   completes resealing. Confirm an immediate reboot after wizard
   completion uses the new layout.

### Phase 3: Make recovery-key entry safe for all layouts

1. Decide how to represent multiple layouts and Latin fallbacks without
   the comma collision:
   - Extend the `snapd.xkb` encoding and `set-plymouth-keymap` parser, or
   - Keep a single layout but guarantee a safe ASCII-digit fallback.
2. Check Plymouth's behaviour with multiple layouts. Current Ubuntu
   Plymouth versions have had bugs selecting the wrong layout when
   `XKBLAYOUT` contains multiple entries; do not assume multi-layout
   support without a boot test.
3. Ensure the recovery-key prompt always accepts ASCII `0`-`9` without a
   numeric keypad. A secondary `us` layout must not be stripped when it
   is needed as a fallback.
4. Test at least:
   - `fr` (AZERTY): Shift plus top-row digits.
   - `de` and a Czech/Slovak QWERTZ variant.
   - `ru`, `uk`, `el`, `he` (non-Latin layouts with ASCII top-row digits).
   - `ar`, `fa`, `th`, `hi` (localized-digit layouts).
5. Keep future passphrase unlock in mind: it needs the selected layout
   plus a usable Latin fallback or layout toggle.

### Phase 4: Verify the initrd prompt end to end

1. Build a fresh encrypted test image with the listener and wait fixes.
2. Run the wizard and select French (`fr`). Verify:
   - `/etc/writable/vconsole.conf` has `KEYMAP=us` and `XKBLAYOUT=fr`.
   - `ubuntu-boot` bootloader config contains `snapd.xkb="fr,pc105,,"`
     (or the new encoding).
   - `snap changes` shows `update-gadget-cmdline` completed and resealing
     succeeded.
3. Reboot, stop at GRUB, press `e`, append `testpcr=1`, and boot. This
   changes the PCR 12 command-line measurement and forces a real TPM
   unseal failure into the recovery-key prompt without wiping TPM state.
4. At the Plymouth prompt, enter the recovery key using AZERTY
   Shift+top-row digits. Confirm it unlocks. Reboot normally without
   editing GRUB and confirm TPM auto-unlock still works.
5. Repeat with German, Czech, Russian, and an Arabic/Persian/Thai/Indic
   layout. Confirm recovery-key entry works or that the chosen fallback
   is available.
6. Change the layout later in GNOME Settings and repeat the forced
   unseal-failure test to confirm non-wizard changes also reach the
   initrd.
7. Inspect initrd journal or Plymouth debug output for
   `plymouth-set-keymap.service` failures, missing XKB data, or
   read-only path errors.

### Phase 5: Recovery mode follow-up

1. Ship the run-mode fix first; it covers normal boots and the common
   TPM unseal-failure path.
2. Track recovery mode separately. It boots from `ubuntu-seed` with its
   own command line and needs:
   - A supported way to update the recovery system command line.
   - Resealing of the recovery boot chains.
   - End-to-end testing of an explicit recovery-mode unlock.
3. If recovery mode remains US for now, consider showing the active
   keyboard layout on the Plymouth prompt so users know they are typing
   with US mappings.

## Out of Scope

- Making the kernel text console follow the selected layout. That needs
  `systemd-vconsole-setup` and `kbd` data, separate from the FDE prompt.
- Implementing user passphrase unlock keyslots. The encoding and fallback
  work should not make that harder.
- Removing Plymouth.

## Verification Summary

- Unit tests for symlink-aware `XKBConfigListener`, Core-model early-boot
  XKB sync, command-line encoding/parsing, and the wait API.
- Encrypted VM boot with Secure Boot and swtpm: wizard layout change,
  `snapd.xkb` in `ubuntu-boot`, successful reseal, forced PCR 12 unseal
  failure, recovery-key unlock with AZERTY and other layouts, then clean
  TPM auto-unlock on a normal reboot.
- Non-wizard GNOME Settings layout change reaches the initrd.
- No direct bootloader edits; all command-line changes go through snapd.

## Related

- `20261221-plymouth-reload-drm-heads-race.md`
- `20261218-production-image-build-and-ssh-defaults.md`
- `20261221-installer-preflight-encryption-check.md`
- `20261120-installer-test-keyboard-layout.md`
