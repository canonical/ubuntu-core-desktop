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

## Status

Local implementation is complete and verified end to end on an encrypted
Secure Boot + swtpm VM using rebuilt local `snapd`/`provd` snaps and a
repacked `pc-kernel` initrd. Commits are on the local branches only and
have not been pushed:

- snapd (`desktop/26`): `eb7b15fd09`, `9ed477a12e` (listener and Core
  Desktop release gate), `9ca33298d8`, `b99d165e8d` (full XKB encoding
  and initrd validation/fallback), `c23a836dfd`, `bb08c22432` (narrow
  sync API and force-repair fix).
- provd (`core26-provd`): `c23d3eae5e`, `67705e1a5f`.
- provd-snap (`main`): `61dcd2db05`.
- root (`desktop/26`): `170e271733` (`build.sh` gadget connection).

Still open before production:

- Ship the initrd change: upload `ubuntu-core-initramfs` and rebuild
  `pc-kernel` on Launchpad (local test used a snakeoil-signed repack).
- Recovery mode (`ubuntu-seed`) is tracked in
  `20261223-fde-recovery-mode-keyboard.md`.
- Prompt toggle hint and Plymouth last-layout indicator bug.
- Wizard UI display of sync errors; minor Phase 1/Phase 3 edge cases.
- Push/open upstream changes and decide on the upstream Ubuntu Core
  report using the notes below.

## Context

- The first-boot wizard backend (`provd`) calls
  `org.freedesktop.locale1.SetX11Keyboard(layout, model, variant,
  options, false, false)`. `convert=false` does not set the console
  keymap; on systemd-localed 259 it rewrites `/etc/writable/vconsole.conf`
  with the `XKB*` fields and drops `KEYMAP` (the factory file had
  `KEYMAP=us`).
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
- Before the local fixes, snapd's `ensureEarlyBootXKBConfigUpdated()` was
  gated on `model.HybridClassic()`. Core Desktop models are not hybrid,
  so snapd never wrote `snapd.xkb` after the wizard changed the layout.
  Fixed by `eb7b15fd09` and `9ed477a12e` (Core Desktop release info is
  `ID=ubuntu-core`, `VARIANT_ID=desktop`, `VERSION_ID=26`).
- Before the local fix, `keyboard.XKBConfigListener` watched `/etc` and
  `/etc/default`. On Core Desktop, `systemd-localed` is configured with
  `SYSTEMD_ETC_VCONSOLE_CONF=/etc/writable/vconsole.conf` and writes that
  file with temp-file plus rename in `/etc/writable`. The watched paths
  are symlinks to that file, so inotify on `/etc` did not see the change.
  Fixed by resolving symlink targets and watching their parent
  directories (`eb7b15fd09`).
- `update-gadget-cmdline` updates only the run-mode bootloader on
  `ubuntu-boot`. Recovery mode uses a separate bootloader config on
  `ubuntu-seed`; snapd does not currently update recovery command lines.
- The legacy `snapd.xkb` argument is a comma-separated single-layout
  encoding: `layout,model,variant,options`, and
  `KernelCommandLineFragment()` originally kept only the first layout and
  variant. XKB itself uses commas inside multi-layout lists, so the local
  fix keeps the legacy argument for older initrds and adds a companion
  `snapd.xkb.full="layouts|model|variants|options"` argument; the updated
  `set-plymouth-keymap` prefers it, validates names, appends a `us`
  fallback, and adds a group toggle when multiple layouts are present.
- Current FDE supports TPM auto-unlock and recovery-key fallback. A
  user-set passphrase unlock flow is not implemented; snapd and secboot
  can prompt for passphrases, but our installer does not create passphrase
  keyslots.

## Findings Already Verified

- `provd` writes through system-level localed, not only per-user GNOME
  settings. The missing listener event is a snapd/Core path bug.
- The originally shipped `snaps/snapd.snap` was `2.76.3+gdev.75` and
  contains the early-commit fix (`earlyCommitCommandLineAppendTransaction`).
  The local tree and rebuilt snap now include the early-boot XKB fixes
  (`2.76.3+gdev.81`).
- `pc-kernel` 4023 and 4051 `kernel.efi` contain `set-plymouth-keymap`
  and the `snapd.xkb` handling. The service is enabled in
  `sysinit.target.wants` and ordered before `plymouth-start.service`.
  Runtime behaviour with a real unlock prompt is now verified on both the
  stock legacy parser and the repacked updated script (Phase 4A/4B).
- The recovery key parser accepts ASCII digits and optional spaces or
  hyphens. It does not accept localized digits.

## Digit-entry failure modes

The recovery-key parser accepts only ASCII digits 0-9 (plus spaces and
hyphens). A user pressing a key expected to enter a digit can fail even
when the initrd is locked to US QWERTY, and the active layout can also
produce non-ASCII digits the parser rejects.

### Relocated digit scancodes

Physical keyboards send positions, not printed characters. Under a US
keymap, a keycap whose digit sits at a different position sends another
character:

- Hungarian (`hu`): `0` is on the key left of `1` (the US `` ` ~ ``
  position); the key right of `9` is `ö`. Pressing the key labelled `0`
  under a US keymap emits `` ` `` or `~`.
- Programmer Dvorak (`us/dvp`): digits are reordered on the Shift level
  (`7 5 3 1 9 0 2 4 6 8`); pressing the key labelled `7` under a US
  keymap emits `2` (or `@` unshifted). Classic Dvorak (`us/dvorak`)
  keeps unshifted US digit positions and is not affected.
- Thai Pattachote (`th/pat`): digit scancodes are relocated (`1` on
  AE11, `6` on AE12, then `2`-`5`, `7`-`0` elsewhere); pressing the key
  labelled `6` under a US keymap emits `-` or `_`.
- Programmable firmware (QMK/ZMK/VIA) or swapped keycaps can also send
  scancodes different from the printed legends.

### Shifted number rows

On layouts where digits are on the Shift level, holding Shift as the
keycaps indicate sends US shifted symbols instead:

- French/Belgian AZERTY (`fr`, `be`), French BÉPO (`fr/bepo`,
  `fr/bepo_afnor`), Czech/Slovak QWERTZ (`cz`, `sk`), and Programmer
  Dvorak (`us/dvp`). Under a US keymap Shift+top-row emits
  `!@#$%^&*()`, not digits.
- Lithuanian (`lt`) has ASCII digits on the AltGr level; unshifted and
  shifted top-row keys produce accented letters.
- Plain US, German, Russian, Ukrainian, Greek, Hebrew and most Latin
  layouts keep ASCII digits unshifted; those layouts are not affected
  by the Shift trap.

### Hardware toggle states

- A full-size numeric keypad with NumLock off sends navigation keys
  (`Home`, `End`, `PgUp`, arrows, etc.) from the keys labelled `0`-`9`.
  Plymouth starts with NumLock off and never enables it, so the keypad
  is not a reliable fallback.
- Embedded laptop Fn numpads output letters unless Fn/NumLock is active.

### Input-layer and layout traps

- Localized-digit layouts emit non-ASCII Unicode digits, which the
  parser rejects: Arabic variants (`ara/digits`, `ara/azerty_digits`,
  `ara/buckwalter`), Persian (`ir`), Devanagari (`in`/`in/deva`),
  Bengali (`in/ben`, `bd`), Thai (`th`), Kazakh (`kz`), Vietnamese
  (`vn/basic`), Armenian (`am`), Amharic (`et`), Lao (`la`). Some need
  AltGr for ASCII digits (`ara/digits`, `in/deva`, `lt`), some need
  Shift+AltGr (`ir`), and some have no main-block ASCII digits at all
  (`th`, `kz`, `vn/basic`, `am`, `et`, `la`, `in/ben`).
- Variants matter: base `ara`, `ara/qwerty`, `ir/winkeys`, `in/eng`,
  `kz/ruskaz`, `vn/us`, `vn/qderty` keep ASCII digits unshifted, while
  the variants above do not.
- An East Asian IME in full-width mode produces `０`-`９`
  (U+FF10-U+FF19), not ASCII digits. This is not expected at the initrd
  prompt, but any future text-entry path should normalize or reject it.
- The parser is text-based (systemd-ask-password input), so keypad
  digits work once NumLock is on; it is not filtering raw top-row
  keycodes. A raw keycode check would need both top-row and keypad
  codes.

### Layout matrix summary (xkb-data 2.46 / libxkbcommon 1.13.1)

The matrix from the Phase 3 investigation classifies 99 layouts:

- 68 layouts: unshifted ASCII digits at US positions (e.g. `us`, `gb`,
  `de`, `es`, `it`, `pt`, `br`, `nl`, `dk`, `no`, `se`, `fi`, `pl`,
  `ro`, `tr`, `ru`, `ua`, `gr`, `il`, base `ara`).
- 10 layouts: digits on Shift (`be`, `cd`, `cz`, `dz`, `fr`, `ma`,
  `ml`, `sk`, `sn`, `tg`; also `fr/bepo*`, `us/dvp`).
- 6 layouts: digits on AltGr (`bt`, `in`, `ir`, `lt`, `mm`, `my`).
- 1 layout: digits elsewhere (`hu`: `0` at TLDE).
- 13 layouts: no main-block ASCII digits, numpad-only (`af`, `am`,
  `bd`, `brai`, `et`, `gn`, `kh`, `kz`, `la`, `np`, `th`, `tz`, `vn`;
  also `ara/buckwalter`, `in/ben`).
- `custom` is not a real layout file and fails to compile.

## Progress

- 2026-12-23: Phase 0 reproduced end to end on an encrypted Secure Boot
  + swtpm image with the real wizard selecting French (`fr`). After the
  wizard, `/etc/writable/vconsole.conf` had `XKBLAYOUT=fr` and
  `XKBMODEL=pc105` (no `KEYMAP` line), both symlinks remained, snapd
  logged no `XKBConfigListener` event and created no
  `update-gadget-cmdline` change, and `ubuntu-boot` had no `snapd.xkb`.
  Appending `testpcr=1` at GRUB produced the real PCR policy failure and
  a recovery-key prompt that used the US layout; the recovery key
  unlocked and a normal reboot auto-unlocked again. The image had been
  built with `--user test` (`InitialSetupEnable = false`), so the wizard
  was enabled in the guest for the test rather than on literal first
  boot.
- 2026-12-23: Phase 1 implemented in the snapd fork as commit
  `eb7b15fd09` (`many: sync early boot XKB config on Core Desktop`).
  Independent verification found that the new release check rejected
  Core Desktop's `ID=ubuntu-core` os-release; fixed in follow-up commit
  `9ed477a12e` (`many: accept Core Desktop release in XKB check`) and
  re-verified as approved. The listener changes and tests were verified
  as sound, with stale-watch and first-write edge cases noted as
  follow-up risks.
- 2026-12-23: Phase 2 design drafted: a narrow
  `snap-early-boot-xkb-control` interface and a
  `/v2/system-early-boot-xkb` snap-socket endpoint, with `provd` posting
  `sync` and polling until the committed ubuntu-boot command line
  contains the expected fragment. Independent review approved the
  approach with corrections: the helper must synchronously create the
  change, readiness must check the quoted fragment in
  `snapd_full_cmdline_args` plus change/state/pending status, the
  access checker must reject the main snapd socket, and not-seeded,
  busy and unchanged-fragment cases need retryable handling.
- 2026-12-23: Phase 2 snapd side implemented in commit `c23a836dfd`
  (`many: add early boot XKB sync API for the wizard`): new
  `snap-early-boot-xkb-control` interface, snap-socket-only
  `/v2/system-early-boot-xkb` GET/POST endpoint, synchronous change
  creation helper, `BootCommandLineHasFragment`, and tests.
  Follow-up commit `bb08c22432` (`many: repair stale early boot XKB boot
  config`) fixes the force-repair path, undone-change handling, localed
  read ordering on unsupported systems, and Ensure error propagation;
  independently verified and approved.
- 2026-12-23: Phase 2 provd side implemented: provd commit
  `c23d3eae5e` adds the snapd HTTP-over-unix client and bounded wait
  after `SetX11Keyboard`; `provd-snap` commit `61dcd2db05` adds the
  app plug; root commit `170e271733` adds the gadget connection in
  `build.sh`. Follow-up provd commit `67705e1a5f` makes 4xx API errors
  fail fast and adds tests for `ready=false` and parent cancellation.
  Independently verified and approved; remaining low-severity follow-ups:
  the wizard UI does not display the sync error, stale snapd/provd snaps
  fail only at wizard time, and there is no fragment/layout cross-check.
- 2026-12-23: Phase 4A completed. Rebuilt local `snaps/snapd.snap`
  (`2.76.3+gdev.81`, HEAD `bb08c22432`) and `snaps/provd.snap`
  (provd `67705e1a5`), built a fresh encrypted Secure Boot + swtpm image
  (pc-kernel 4051), and completed the real French wizard. `snap
  connections provd` showed the gadget connection,
  `ubuntu-boot/grubenv` had `snapd.xkb="fr,,," snapd.xkb.full="fr|||"`
  (localed's `X11Model` was empty on this fresh image), `snap changes`
  showed the extra-fragment change Done, and a normal reboot
  auto-unlocked. Forced `testpcr=1` produced the recovery-key prompt
  with the French layout and AZERTY Shift+top-row digits unlocked;
  normal reboot auto-unlocked again. The stock 4051 initrd still has
  the legacy single-layout parser, so Phase 4B repacks it with the
  Phase 3 script to test `snapd.xkb.full`, fallback, and toggle.
  Build trap found: `build.sh` must get
  `PROVD_SOURCE_REPO=/home/chrb/git/ubuntu-desktop-provision` or it
  silently rebuilds provd from the older default GitHub branch.
- 2026-12-23: Phase 4B completed. Repacked the pc-kernel 4051 initrd
  with the Phase 3 `set-plymouth-keymap` and `get-arg`, preserving the
  early microcode cpio (binutils `objcopy --update-section` corrupted
  UKI headers, so a proper PE section replacement was used), signed it
  with the snakeoil key, and built a fresh image with local snaps and
  the repacked kernel. Verified: wizard `fr` wrote the expected
  grubenv fragment, change Done, forced `testpcr=1` gave the French
  prompt and AZERTY recovery-key unlock, `plymouth-set-keymap.service`
  ran, normal reboot auto-unlocked. Non-wizard `localectl
  set-x11-keymap ir` triggered the listener, updated grubenv and
  resealed; forced `testpcr=1` started the prompt in Persian, Alt+Shift
  toggled to US, and ASCII digits unlocked; normal reboot
  auto-unlocked. Findings: installed Plymouth 24.004.60 displays the
  last layout name (`English (US)`) in the prompt indicator while the
  active group is the first layout (upstream fix c5164794 is not in the
  installed version); Alt+Shift works with a ~0.25 s chord (a 10 ms
  synthetic chord did not toggle); OVMF's secvar updater added the
  Microsoft Option ROM UEFI CA 2023 to db on first boot after adding
  snakeoil, changing PCR 7 (pre-setting `FirmwareSecvarUpdaterVersion=1`
  or using pre-update vars avoids it); the TCG2 event log filled to
  ~64 KiB with snakeoil in db but PCR 12 still extended. Shipping the
  initrd change still needs the `ubuntu-core-initramfs` package and a
  pc-kernel rebuild.
- 2026-12-23: Phase 4 build/test path investigated. `build-snap.sh
  ubuntu-core-desktop-snapd` rebuilds and installs `snaps/snapd.snap`
  from the local snapd checkout. The initrd script lives inside the
  `pc-kernel` snap's `kernel.efi`; local testing needs repacking the
  initrd and signing the UKI with the snakeoil key, with that cert
  added to the OVMF `db` before first boot (changing trust after
  sealing forces a recovery-key unlock). Shipping the initrd change
  still needs the `ubuntu-core-initramfs` package uploaded and a
  `pc-kernel` rebuild on Launchpad.
- 2026-12-23: Phase 3 investigation completed. Chosen direction: keep
  the legacy `snapd.xkb` argument for compatibility and add a companion
  `snapd.xkb.full` argument using `|` as the field separator
  (`layouts|model|variants|options`), so commas remain available for
  XKB layout and variant lists. `set-plymouth-keymap` should prefer the
  full argument, validate layout names, append a `us` fallback if
  absent, add a group toggle option when there are multiple layouts,
  and fall back to `us` on invalid input. A prompt hint for the layout
  toggle may be added. Boot tests are still required to verify
  Plymouth's multi-layout and toggle behaviour.
- 2026-12-23: Phase 3 implemented in the snapd fork as commit
  `9ca33298d8` (`many: encode full XKB layout list for early boot`) and
  approved by independent verification. Follow-up commit `b99d165e8d`
  (`many: validate XKB variants and normalise localed lists`) addresses
  variant-name validation, whitespace around localed options,
  trailing-comma layouts, control characters, and the nested test's
  non-existent `uk` layout; independently verified and approved. Minor
  follow-ups: shorter raw variant lists with empty layouts are still
  rejected by Go validation, `variant_exists` can print grep stderr for
  a missing layout file, one `set -e` style latent issue, residual
  Go/shell charset differences, and an invalid `grp:` option suppresses
  the fallback toggle. The prompt layout-toggle hint was deferred
  because the chord depends on the preserved `grp:` option.
- 2026-12-23: Regular Ubuntu Core checked. Its terminal first-boot
  `console-conf` has no keyboard-layout step (verified on a fresh UC26
  image and source), so there is no "selected layout ignored" bug
  there. It uses the same initrd Plymouth recovery-key prompt and
  `plymouth-set-keymap.service`, but no `snapd.xkb` is written: snapd's
  early-boot XKB gate is hybrid/Core Desktop-only. Existing console-conf
  layout gaps are Launchpad #1621378 and #1943504; a new upstream snapd
  issue would be for non-hybrid Core early-boot XKB propagation, with
  recovery mode separate.

## Plan

### Phase 0: Reproduce and confirm the current failure

1. Boot a test image with Secure Boot, TPM 2.0/swtpm, and FDE. Confirm
   TPM auto-unlock works before changing anything.
2. Complete the wizard with a non-US layout, for example French
   (`fr`, AZERTY). On the running system verify:
   - `/etc/writable/vconsole.conf` contains the expected
     `XKBLAYOUT=fr`, `XKBMODEL`, `XKBVARIANT`, and `XKBOPTIONS` (on
     current images there is no `KEYMAP` line after the wizard).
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
   - `/etc/writable/vconsole.conf` has the expected `XKB*` fields
     (`XKBLAYOUT=fr`; no `KEYMAP` line on current images).
   - `ubuntu-boot` bootloader config contains the expected fragment; on
     current fresh images localed's `X11Model` is empty, so this is
     `snapd.xkb="fr,,," snapd.xkb.full="fr|||"` rather than a `pc105`
     model (or the new encoding).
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
  XKB sync, command-line encoding/parsing, variant/layout validation,
  and the wait API; 153-case shell harness for `set-plymouth-keymap`.
- Verified locally on an encrypted Secure Boot + swtpm VM with local
  snapd/provd and a repacked pc-kernel initrd: wizard French layout
  reaches grubenv, change/reseal succeeds, forced PCR 12 failure gives
  an AZERTY prompt and AZERTY recovery-key unlock, then normal reboot
  auto-unlocks. Non-wizard `localectl` Persian layout reaches the
  initrd; Alt+Shift toggles to US for ASCII digits.
- Not all matrix layouts were boot-tested: French and Persian were
  exercised on the real prompt; the rest are covered by libxkbcommon
  probes and the shell harness.
- No direct bootloader edits; all command-line changes go through snapd.
- Remaining follow-ups: prompt layout-toggle hint and Plymouth last-layout
  indicator bug; wizard UI display of sync errors; shipping the
  `ubuntu-core-initramfs`/pc-kernel rebuild; recovery-mode support
  (`20261223-fde-recovery-mode-keyboard.md`); minor Phase 1/Phase 3
  edge cases noted above.

## Upstream reporting notes

Core Desktop and regular Ubuntu Core have different problems and should
be reported separately.

### Core Desktop

- Clear defect: the wizard offers keyboard selection, the selected
  layout is written to localed, but the initrd FDE prompt ignores it.
- Impact today is recovery-key entry (no passphrase/PIN keyslots are
  created yet), but AZERTY/Czech/Slovak/Programmer Dvorak/BEPO users
  following keycaps get symbols; Hungarian users get the wrong
  character for `0`; localized-digit layouts need the US fallback
  toggle and a hint to discover it.
- Fix path tracked in this issue: snapd listener/Core gate, narrow
  snapd trigger/wait API, `snapd.xkb.full` encoding, initrd validation
  and US fallback/toggle, and run-mode first; recovery mode separately.

### Regular Ubuntu Core

- No "selected layout ignored" bug: `console-conf` has no keyboard
  layout step and stores no layout. On a fresh UC26 image
  `/etc/writable/vconsole.conf` only had `KEYMAP=us` and
  `/etc/default/keyboard` was absent.
- The same initrd recovery-key prompt and `plymouth-set-keymap.service`
  are present in UC26 kernel snaps, but nothing supplies `snapd.xkb`:
  run-mode and recovery-mode `grubenv` have no fragment, and snapd's
  early-boot XKB gate is hybrid/Core Desktop-only
  (`CheckHybridQuestingRelease`).
- Upstream report should cover:
  1. `console-conf`/subiquity: no keyboard layout selection; non-US
     users cannot type `@` etc. during first boot. Existing Launchpad
     #1621378 and #1943504; add UC26 evidence and FDE impact rather than
     opening a duplicate.
  2. snapd: non-hybrid Core early-boot XKB propagation; decide how a
     regular-Core layout is selected (`console-conf` or `localectl`) and
     update/reseal the run-mode command line. Recovery-mode command-line
     support is separate.
  3. core-initrd/pc-kernel: no change needed for 26.04+; the service is
     already in regular Core 26.04 kernel initrds; older kernels
     (24.04-25.10) lack it.
- The digit-entry failure modes above apply on regular Core too: a user
  pressing a key labelled 0-9 can get the wrong character under the US
  prompt. Severity today is limited to recovery-key entry (digits-only),
  not a passphrase/PIN lockout, because regular Core's passphrase/PIN
  APIs are hybrid-gated and not used by the current flow. Do not frame
  the upstream report as a passphrase lockout.
- Not yet verified live: an encrypted regular-Core boot with forced TPM
  unseal failure; `localectl` behavior on Core 26; practical failure
  rate for digits-only recovery keys.

## Related

- `20261223-fde-recovery-mode-keyboard.md`
- `20261221-plymouth-reload-drm-heads-race.md`
- `20261221-investigate-swtpm-fde-boot-failure.md`
- `20261218-production-image-build-and-ssh-defaults.md`
- `20261221-installer-preflight-encryption-check.md`
- `20261120-installer-test-keyboard-layout.md`
