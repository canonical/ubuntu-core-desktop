# Recovery-mode FDE unlock ignores the selected keyboard layout

## Impact / Priority

Priority: Medium now; High once production encrypted images ship.
Current images are dangerous previews with
`storage-safety: prefer-encrypted`, TPM auto-unlock, and no passphrase
unlock flow, so the immediate impact is limited to explicit
recovery-mode boots that fall back to the recovery key. In that path a
non-US user must enter the 40-digit recovery key with US mappings.
AZERTY and some Czech/Slovak variants need Shift for top-row digits,
and localized-digit layouts (Arabic, Persian, Thai, Indic) can emit
non-ASCII digits; laptops often have no numeric keypad.

Recovery mode is the path a user chooses when run mode is broken, so a
lockout there removes the fallback they went there for. The run-mode
fix in `20261223-non-us-fde-unlock-keyboard.md` covers normal boots and
the common TPM unseal failure first; this issue tracks the remaining
path. Factory reset uses the same recovery command line and the same
unlock prompt.

## Context

- Run mode and recovery mode use separate bootloader configurations.
  Run mode boots `kernel.efi` from `ubuntu-boot` with the command line
  from the `ubuntu-boot` grubenv. The install, recover and
  factory-reset entries in `bootloader/assets/data/grub-recovery.cfg`
  chainload `(loop)/kernel.efi` from `ubuntu-seed` with
  `snapd_recovery_mode=... snapd_recovery_system=...` plus
  `snapd_extra_cmdline_args` or `snapd_full_cmdline_args`, both loaded
  from `/systems/<label>/grubenv` on `ubuntu-seed`.
- `bootloader/grub.go` `SetRecoverySystemEnv()` writes that per-system
  env. At install time `boot/makebootable.go`
  `MakeRecoverySystemBootable()` fills it through
  `bootVarsForTrustedCommandLineFromGadget()` using the bootloader
  default command line plus gadget defaults from
  `buildOptionalKernelCommandLine()` (`system.kernel.cmdline-append`
  and `system.kernel.dangerous-cmdline-append`).
  `RecoverySystemBootableSet` has no field for extra snapd fragments.
  By contrast, `BootableSet.ExtraSnapdKernelCommandLineAppend` is
  documented as "only applied to runnable systems".
- At install time `overlord/devicestate/handlers_install.go` converts
  the install task's `keyboard-config` into
  `extraSnapdKernelCommandLineFragments`, persists
  `kcmdline-extra-snapd-fragments.json` under `/var/lib/snapd/save/`,
  and passes the rendered fragment to `BootableSet` for run mode. The
  `bootMakeRecoverySystemBootable()` call in the same function does not
  pass it. `boot/makebootable_test.go`
  `TestMakeSystemRunnable20WithExtraSnapdKernelCommandLineAppend`
  asserts a `run` command line with `snapd.xkb`; the recover and
  factory-reset command lines are absent from the expected map.
- Post-install, `overlord/devicestate/handlers_gadget.go`
  `doUpdateGadgetCommandLine()` calls `updateGadgetCommandLine()`,
  which calls `boot.UpdateCommandLineForGadgetComponent()`. That
  function and `boot.UpdateManagedBootConfigs()` /
  `updateManagedBootConfigForBootloader()` use
  `bootloader.RoleRunMode` only; the latter returns "updating boot
  config of recovery bootloader is not supported yet" for any other
  mode. A runtime `system.kernel.cmdline-append` change therefore never
  reaches recovery mode either.
- `boot/cmdline.go` `observeCommandLineUpdate()` still carries
  `// TODO:UC20: consider updating a recovery system command line`. It
  composes only run-mode command lines, records the candidate in
  `modeenv.CurrentKernelCommandLines`, and reseals before the boot
  variables are written. `observeSuccessfulCommandLine()` returns
  early unless the mode is `run`, so recovery boots never record the
  command line they booted with. `boot/modeenv.go` documents
  `CurrentKernelCommandLines` as run-mode only and has
  `// TODO:UC20 add a per recovery system list of kernel command lines`.
- The recovery boot chains are resealed by `boot/seal.go`.
  `sealKeyToModeenvForMethod()` builds `RecoveryBootChains` for the
  install system; `bootChains()` builds `RecoveryBootChainsForRunKey`
  for current recovery systems and `RecoveryBootChains` for good ones.
  `recoveryBootChainsForSystemsWithTrustedAssets()` composes each
  recovery command line with `composeCommandLine(currentEdition, mode,
  system, seedGadget.Path, model)`, which uses the bootloader default
  command line plus gadget defaults, with no runtime fragments, and
  does not read the seed grubenv. The sealed policy and the seed env
  agree today only because both are default-plus-gadget only.
- `resealKeyToModeenvImpl()` documents that resealing takes the
  modeenv and only the modeenv as input. Any recovery command-line
  fragment used for resealing must therefore be represented in the
  modeenv, not read from `ubuntu-seed`.
- `boot/cmdline.go` `composeCommandLine()` already handles
  `ModeRecover` and `ModeFactoryReset` and switches to
  `bootloader.RoleRecovery` plus `InitramfsUbuntuSeedDir`, but it takes
  no extra fragment argument. `ComposeRecoveryCommandLine()` and
  `ComposeCandidateRecoveryCommandLine()` are exported but have no
  callers outside tests.
- Recovery mode does reach the recovery-key prompt:
  `cmd/snap-bootstrap/cmd_initramfs_mounts.go`
  `generateMountsModeRecover()` runs `recoverModeStateMachine`;
  `unlockData()` and `unlockEncryptedSaveFallbackKey()` pass
  `AllowRecoveryKey: true`. Factory reset unlocks `ubuntu-save` the
  same way. `secboot/secboot_sb.go` sets `sbWithRecoveryKeyTries(3)`;
  `secboot/auth_requestor.go` builds the prompt in
  `getAskPasswordMessage()` and runs `systemd-ask-password`, which the
  initrd's Plymouth displays.
- The prompt's keyboard mapping comes from `/etc/default/keyboard`,
  written by
  `core-initrd/26.04/factory/usr/lib/core/set-plymouth-keymap` and run
  by `plymouth-set-keymap.service` before `plymouth-start.service`. The
  unit has `ConditionKernelCommandLine=snapd.xkb`; without `snapd.xkb`
  on the command line it is skipped and Plymouth keeps its default US
  layout. Recovery mode boots the recovery system's own `kernel.efi`
  from `ubuntu-seed`, so it runs that kernel snap's initrd with the
  seed command line, which has no `snapd.xkb`. This is the exact gap.
- The service exists only in the 26.04 core-initrd in the current snapd
  tree; it is absent from 24.04, 24.10, 25.04 and 25.10. A recovery
  system whose kernel snap predates that initrd may ignore `snapd.xkb`
  even if the fragment is added. Check the recovery system's kernel
  revision and initrd, not only the run-mode kernel.
- `ubuntu-seed` is mounted writable in run mode
  (`cmd/snap-bootstrap/cmd_initramfs_mounts.go` notes the fsck and a
  TODO to mount it read-only), so a post-install update of the seed env
  is possible. `bootloader/grubenv` `Env.Save()` writes in place in a
  fixed 1024-byte block, so an interrupted write can corrupt the env;
  the run-mode path has the same property.
- `boot/boot.go` `ReconfigureRecoveryBootConfig()` rebuilds recovery
  boot assets only; it does not update the command line.

## Plan

### Phase 0: Reproduce the recovery-mode failure

1. Build an encrypted image with Secure Boot and TPM 2.0/swtpm using
   the recipe in `20261221-investigate-swtpm-fde-boot-failure.md` and
   `docs/boot-diagnostics.md`. Complete the wizard with `fr`.
2. Confirm the run-mode fix wrote `snapd.xkb="fr,pc105,,"` to the
   `ubuntu-boot` grubenv and that a forced run-mode unseal failure
   accepts an AZERTY recovery key.
3. Inspect `/systems/<label>/grubenv` on `ubuntu-seed`. It should hold
   `snapd_full_cmdline_args` or `snapd_extra_cmdline_args` with gadget
   defaults only and no `snapd.xkb`.
4. Enter recovery mode (`snap reboot --recover`, or the GRUB "Recover"
   entry) and force a TPM unseal failure without wiping TPM state: boot
   with fresh or empty swtpm state, or edit the GRUB entry and append a
   harmless dummy argument such as `testpcr=1`. Confirm the
   recovery-key prompt appears.
5. Confirm the prompt uses US mappings for the `fr` layout and that
   `plymouth-set-keymap.service` was skipped because
   `ConditionKernelCommandLine=snapd.xkb` failed. Capture the initrd
   journal or serial console.
6. Check that the recovery system's kernel revision contains the 26.04
   `set-plymouth-keymap` initrd. If it does not, record that a new
   recovery system is required before further testing.

### Phase 1: Decide the scope

1. Option A: support the recovery command line in snapd: install-time
   fragments, post-install updates, resealing of recovery boot chains,
   and tests. This is the only option that makes recovery mode use the
   selected layout.
2. Option B: keep recovery mode on the US layout for now, document the
   limitation, and add the active-layout display from Phase 4 so users
   know which mapping to type.
3. Choose A for production images unless upstream snapd cannot take the
   reseal work in time; choose B only as an interim, with a follow-up
   date. Record the decision here before coding.
4. Do not ship a recovery command-line change without the matching
   reseal. A fragment in the seed env that is not in the sealed policy
   makes every recovery-mode boot fall back to the recovery-key prompt.

### Phase 2: Install-time path (Option A)

1. Add an extra-fragments field to `RecoverySystemBootableSet` and pass
   it through `MakeRecoverySystemBootable()` into
   `bootVarsForTrustedCommandLineFromGadget()` for the recovery env,
   mirroring `BootableSet.ExtraSnapdKernelCommandLineAppend` for run
   mode.
2. Pass `extraSnapdKernelCommandLineFragments` to
   `bootMakeRecoverySystemBootable()` in
   `overlord/devicestate/handlers_install.go`, and to the runtime
   recovery-system creation in `overlord/devicestate/systems.go`.
3. Make `composeCommandLine()` accept extra fragments for
   `ModeRecover` and `ModeFactoryReset`, so
   `ComposeRecoveryCommandLine()` and the seal code use the same
   composition as the seed env.
4. Extend `recoveryBootChainsForSystemsWithTrustedAssets()` to include
   the fragments from the modeenv, not from the seed grubenv, so the
   sealed chains match what is written.
5. Extend
   `TestMakeSystemRunnable20WithExtraSnapdKernelCommandLineAppend` to
   assert the recover and factory-reset command lines include the
   fragment; add seal tests for both `RecoveryBootChains` and
   `RecoveryBootChainsForRunKey`.
6. Handle existing recovery systems: on a snapd update, a recovery
   system whose seed env lacks the fragment must be updated and
   resealed in the same change, or its recovery boot will fail to
   unseal. Never reseal with a fragment the seed env does not have.

### Phase 3: Post-install update and reseal (Option A)

1. Extend the command-line update task: either make
   `update-gadget-cmdline` update both roles, or add a separate task or
   change. `boot.UpdateManagedBootConfigs()` and
   `updateManagedBootConfigForBootloader()` currently reject non-run
   mode; change that deliberately, with tests.
2. Add a modeenv field for recovery command-line fragments, per
   recovery system or with an explicit compatibility rule, plus
   candidate tracking. Follow the two-entry candidate pattern in
   `observeCommandLineUpdate()` and
   `observeSuccessfulCommandLineUpdate()`.
3. Teach `observeSuccessfulCommandLine()` to track recovery boots (it
   currently returns early for non-run), or add an equivalent path, so
   a candidate recovery command line is promoted only after a
   successful recovery boot.
4. In the update task, reseal first with the candidate recovery chains,
   then write `SetRecoverySystemEnv()` on `ubuntu-seed`, mirroring the
   run-mode order. On failure keep the old env and ensure the old
   command line stays authorized by the seal.
   `bootloader/grubenv` writes in place, so verify the write and log a
   clear error.
5. Add unit tests for candidate/current promotion, rollback, reseal
   called with the new recovery chains, undo, and the
   `ensureExtraSnapdKernelCommandLineFragmentsApplied()` path.
6. Add a spread test modeled on
   `tests/nested/manual/hybrid-xkb-kcmdline/task.yaml` with TPM and
   Secure Boot; assert the seed `/systems/<label>/grubenv`, the
   recovery command line, and a successful recovery boot after a
   layout change.

### Phase 4: Show the active layout on the prompt

1. Read the layout Plymouth actually uses from `/etc/default/keyboard`,
   written by `plymouth-set-keymap.service`, and include it in the
   prompt text built by `getAskPasswordMessage()` in
   `secboot/auth_requestor.go`, for example
   `Enter recovery key for data (keyboard: us):`. Read the file rather
   than only `snapd.xkb`, so the display reflects what Plymouth loaded.
   If the file is absent, show `keyboard: us`, because that is the
   default Plymouth uses.
2. Verify ordering: `plymouth-set-keymap.service` must run before the
   prompt. If the prompt can happen first, fall back to the `snapd.xkb`
   value from `/proc/cmdline`, or omit the suffix.
3. Keep the prompt short enough for the Plymouth screen at 1080p and
   4K; check the 4K case with
   `20261223-hidpi-4k-boot-and-recovery.md`.
4. Unit-test the prompt strings for passphrase, recovery key and the
   combined case. Add a visual boot check with a `fr` layout and with
   no `snapd.xkb`.

### Phase 5: End-to-end verification

1. Fresh encrypted image, wizard `fr`. Run mode: forced unseal failure
   accepts an AZERTY recovery key (run-mode fix).
2. Recovery mode: `snap reboot --recover`, forced unseal failure. With
   Option A, the AZERTY recovery key works. With Option B, the prompt
   shows `keyboard: us` and the key is entered with US mappings.
3. Reboot normally and confirm TPM auto-unlock still works in run mode
   and recovery mode, and that the recovery boot chains were resealed
   (no prompt without a forced failure).
4. Change the layout in GNOME Settings after install; confirm the
   run-mode fragment and, under Option A, the recovery fragment both
   update and reseal.
5. Create a second recovery system and confirm its seed env and sealed
   chains include the fragment.
6. Repeat with `de`, a Czech/Slovak QWERTZ variant, `ru`, and an
   Arabic/Persian/Thai layout for the recovery-key digit problem.
7. Verify factory reset reaches the same prompt and behaves
   consistently.
8. Record the exact commands, journal lines and screenshots in this
   file.

## Risks and open questions

- A failed reseal can leave recovery mode unable to auto-unlock. The
  old seed env must stay valid until the new policy is sealed.
- A new modeenv field must be ignored safely by older snapd on
  rollback, and older recovery systems without the fragment must not be
  resealed with it.
- Recovery systems whose kernel snap predates the 26.04 initrd cannot
  use `snapd.xkb`. This may require creating a new recovery system (for
  example during a remodel) before the feature works on upgraded
  devices.
- Does snapd upstream accept recovery command-line updates and recovery
  resealing, or should this stay a documented limitation? This is the
  Phase 1 decision.
- The `snapd.xkb` comma encoding and the multi-layout limits from
  `20261223-non-us-fde-unlock-keyboard.md` apply here too.
- `grubenv` is a fixed 1024-byte in-place block; adding the fragment
  reduces headroom for other variables and is not atomic on vfat.

## Out of Scope

- The run-mode fix and the recovery-key layout matrix, tracked in
  `20261223-non-us-fde-unlock-keyboard.md`.
- Passphrase unlock keyslots.
- Kernel text console layout.
- Plymouth rendering or theme changes other than the prompt text.

## Related

- `20261223-non-us-fde-unlock-keyboard.md`
- `20261223-hidpi-4k-boot-and-recovery.md`
- `20261221-plymouth-reload-drm-heads-race.md`
- `20261221-investigate-swtpm-fde-boot-failure.md`
- `20261220-rolling-upstream-kernel-and-hwe-tracks.md`
- `20261218-production-image-build-and-ssh-defaults.md`
