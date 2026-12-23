# Factory reset fails on encrypted core26 installs (missing sealed key)

## Impact / Priority

Priority: High. On an encrypted core26 install, factory reset cannot
complete. The user sees the system enter factory-reset mode, fail
mid-reset, and then stay stuck there: ubuntu-boot and ubuntu-data have
already been recreated, the system no longer boots to the desktop or
first-boot wizard, and every subsequent reboot re-enters factory-reset
mode and fails again. Only serial root login remains, with no network or
SSH. This breaks a destructive recovery feature after it has already
erased the system partitions.

Reproduced end-to-end on a Secure Boot + swtpm encrypted core26 install
(`pc-kernel` 7.0.0-56.56, local snapd 2.76.3+gdev.81).

## Reproduction

1. Install a core26 desktop image with Secure Boot + swtpm and
   encryption enabled.
2. From run mode, run `snap reboot --factory-reset`.
3. The boot enters factory-reset mode, then snapd's "Perform factory
   reset of the system" change fails before writing its marker.

Error from `snap change`:

    cannot write the marker file: open /run/mnt/ubuntu-seed/device/fde/ubuntu-save.recovery.sealed-key.factory-reset: no such file or directory

## Root cause

core26 uses token-based FDE. `cryptsetup luksDump` shows `ubuntu-fde`
tokens on both `/dev/vda4` (`ubuntu-save-enc`) and `/dev/vda5`
(`ubuntu-data-enc`). With tokens, the legacy sealed-key file
`ubuntu-save.recovery.sealed-key.factory-reset` is not written.

snapd's `writeFactoryResetMarker` in
`overlord/devicestate/handlers_install.go` (in
`local-sources/ubuntu-core-desktop-snapd`, function at line 808 and
`fileDigest` call at line 811) unconditionally digests the legacy
sealed-key file via
`fileDigest(device.FactoryResetFallbackSaveSealedKeyUnder(...))` when
encryption is enabled, so it gets ENOENT and aborts before writing the
marker. The directory `/run/mnt/ubuntu-seed/device/fde` exists and is
writable from snapd's mount namespace; the sealed-key file is simply
never created for token-based FDE.

## Resulting state

- `ubuntu-boot` (`/dev/vda3`) is recreated ext4 with a new UUID.
- `ubuntu-data` (`/dev/vda5`) is recreated LUKS2 with a new UUID and a
  fresh ext4 containing `system-data/var/lib/snapd/modeenv` with
  `mode=run`, but the filesystem is not seeded (`_writable_defaults` and
  `var` only).
- `ubuntu-save` (`/dev/vda4`) is preserved LUKS2.
- `/run/mnt/ubuntu-seed/device/fde` is empty and the seed grubenv still
  has `snapd_recovery_mode=factory-reset`.
- The system stays in `mode=factory-reset`; there is no GDM or wizard.
- `snap reboot --run` fails with:

      error: cannot request system reboot: cannot get current system: internal error: cannot identify current system for unsupported mode "factory-reset"

- A plain `reboot` re-enters factory-reset mode and fails earlier with:

      cannot rename existing keys: slot name reprovision-default-fallback is already in use

  The device is stuck in a factory-reset loop. Serial root login still
  works on `ttyS0`; network and SSH are unavailable as in recovery mode.

## Notes

This failure is not caused by the `drm_log` kernel command-line change;
it occurs in the factory-reset task itself, although it was not retested
without `drm_log`. Found during the 4K recovery-mode and factory-reset
test tracked in `20261223-hidpi-4k-boot-and-recovery.md`.
