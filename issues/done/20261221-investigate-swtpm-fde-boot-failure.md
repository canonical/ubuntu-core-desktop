# Investigate TPM-backed FDE boot failure under swtpm

## Impact / Priority

Priority: High as a roadmap gate; no current production user impact.
Current images are `grade: dangerous` with
`storage-safety: prefer-encrypted`, so a machine without a usable TPM
falls back to unencrypted storage. On a UEFI machine with TPM 2.0 and
Secure Boot, the expected feature is TPM-backed full disk encryption.
In the only recorded QEMU/swtpm test the encrypted boot died silently
after TPM measurement, before further kernel serial output or partition
creation, so the encrypted path has never been verified. A production
`grade: secured` image requires encryption and would fail installation
until this is fixed.

## Context

- `storage-safety: prefer-encrypted` is set in the models.
- Without a TPM the build falls back to the unencrypted flow and boots
  fine (verified).
- With swtpm in QEMU the boot died silently after TPM measurement:
  systemd-stub used the TPM, TPM state was written, no further kernel
  serial output, and no partitions were created
  (`docs/boot-diagnostics.md`; `20261112-investigate-smaller-image-size.md`).
- snapd's secboot check requires Secure Boot enabled and a TPM 2.0
  device (`secboot/secboot_tpm.go`). Check whether the recorded test
  had OVMF Secure Boot enabled with the Microsoft keys, and whether the
  kernel and initramfs contain the required TPM drivers and measurement
  chain.
- Production model and `grade: secured` are tracked in
  `20261218-production-image-build-and-ssh-defaults.md`.

## Investigation

1. Reproduce in QEMU with swtpm, OVMF, a 64G target and the current
   image/model. Record the exact QEMU/swtpm arguments, firmware, kernel
   revision, model and serial log from power-on.
2. Run the matrix:
   - plain OVMF + swtpm (Secure Boot off);
   - OVMF with Microsoft keys + swtpm (Secure Boot on);
   - OVMF Secure Boot without swtpm (expect fallback/unencrypted);
   - real TPM 2.0 hardware if available.
3. Determine where boot stops: shim/GRUB/systemd-stub, kernel entry,
   initramfs/install mode, or snapd encryption setup. Capture TPM PCRs
   and the event log if possible; check whether serial output is lost
   rather than the kernel never starting.
4. Check the Ubuntu 26.04 hardware-backed FDE spec and snapd's secboot
   checks; confirm whether Secure Boot User Mode is accepted.
5. Fix the test setup or product code as appropriate, then verify clean
   install, first boot, unlock and reboot on the encrypted path, and
   verify the no-TPM fallback still works.
6. Update `docs/boot-diagnostics.md` and record results here.

## Definition of done

An encrypted install and boot under OVMF+swtpm with Secure Boot completes
end to end (install, partition creation, unlock, reboot to desktop), or
the root cause is identified and tracked with a concrete fix. The no-TPM
unencrypted fallback remains verified.

## Findings (2026-12-21)

Environment: QEMU 10.2.1 (`1:10.2.1+ds-1ubuntu3.3`), swtpm 0.10.1
(`0.10.1+ds-1ubuntu3`), OVMF 2025.11 (`2025.11-3ubuntu7.4`), kernel snap
`pc-kernel` 7.0.0-48.48, snapd 2.76.3+gdev.75, dangerous model revision
2 with `storage-safety: prefer-encrypted`.

The image and snapd FDE path are fine. With the documented Ubuntu Core
QEMU setup the encrypted path completes end to end:

- QEMU: `-machine q35 -global ICH9-LPC.disable_s3=1`, KVM, 64G target;
  pflash `OVMF_CODE_4M.secboot.fd` (read-only) plus a writable copy of
  `OVMF_VARS_4M.ms.fd`; swtpm started with `--tpm2`, state directory,
  unix socket, `--terminate`; `-chardev socket,id=chrtpm,... -tpmdev
  emulator,id=tpm0,chardev=chrtpm -device tpm-tis,tpmdev=tpm0`.
- Guest: `SecureBoot=1`, `SetupMode=0`, `/dev/tpm0` and `/dev/tpmrm0`
  present, `tpm_tis ... 2.0 TPM`; snapd's secboot path accepts Secure
  Boot user mode (`secboot` uses `WithAllowSecureBootUserMode()`).
- First boot creates `ubuntu-boot` (750M ext4), `ubuntu-save` (32M
  `crypto_LUKS`, label `ubuntu-save-enc`) and `ubuntu-data` (58.4G
  `crypto_LUKS`, label `ubuntu-data-enc`), with `dm-crypt` mappings
  `ubuntu-save` and `ubuntu-data`; `ubuntu-data` extends to fill the
  64G disk.
- Soft reboot and a cold QEMU stop/restart with the same disk, OVMF
  variable store and swtpm state unlock automatically with no recovery
  key prompt. A build with `--user ucd --autologin` reaches
  `graphical.target`, GDM and a running `gnome-shell --mode=ubuntu`
  session both on first boot and after reboot.

Root cause of the recorded silent failure: the default QEMU `pc`
(i440fx) machine cannot boot this OVMF Secure Boot pflash pair. It
hangs in firmware at 100% CPU with an empty serial log; with swtpm
attached, the TPM sees a few commands/state writes and then nothing, so
it looks like "died after TPM measurement". Reproduced with and without
swtpm (`-machine pc` + `OVMF_CODE_4M.secboot.fd`), so it is a
firmware/machine mismatch, not FDE. Use `-machine q35`.

A second known confounder is the QEMU 10.2.x io_uring TPM regression
(QEMU work item 4581): TPM emulator commands can be lost in the main
loop and firmware measurement stalls. It did not reproduce in 20 cold
boots here, but `enosys -s io_uring_setup --` forces the epoll loop if
seen.

Fallbacks verified on fresh 64G targets:

- plain OVMF + swtpm (Secure Boot off): unencrypted ext4
  `ubuntu-save`/`ubuntu-data`, boots;
- OVMF Secure Boot without swtpm: unencrypted, boots to
  `graphical.target`/GDM;
- plain OVMF without swtpm: unencrypted, boots to
  `graphical.target`/GDM.

Real TPM 2.0 hardware was not available; that row remains unverified.

## Resolution

No product code change was needed. Added `run-qemu.sh --secure-boot`
(q35 + OVMF Microsoft keys, persistent variable store),
`--tpm` (q35 + swtpm 2.0, persistent state) and `--no-io-uring`
(`enosys` workaround), and updated `docs/boot-diagnostics.md` and
`docs/build-tools.md` with the working recipe and failure modes.
