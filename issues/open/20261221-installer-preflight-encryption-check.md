# Installer: refuse encrypted images before wiping disk without TPM/Secure Boot

## Impact / Priority

Priority: High as a production release gate; no current user impact
because current images are dangerous development previews with
`storage-safety: prefer-encrypted`, which intentionally falls back
unencrypted.

With a production `storage-safety: encrypted` image, the current flow
would let a user boot the installer on a laptop without Secure Boot or
a usable TPM 2.0, write the image over the internal disk, reboot, and
only then have snapd refuse the first-boot install. The user has lost
the previous disk contents and has no working system. The installer
must detect this before its destructive write and leave the disk
untouched with a clear error.

## Context

- The flasher installer (`installer/build-flasher.sh` and the Go
  `flasher` binary) writes a prebuilt image through its bmap. It does
  not check TPM or Secure Boot and does not decide encryption.
- Encryption is evaluated on first boot by snapd's initramfs
  (`snap-bootstrap`) from the model's `storage-safety` and the Secure
  Boot/TPM state. With `storage-safety: encrypted`, snapd refuses the
  install if Secure Boot is off or no usable TPM 2.0 is available.
- Production models are planned to use `storage-safety: encrypted`
  with `grade: secured` (`20261218-production-image-build-and-ssh-defaults.md`).
- Direct qcow2/raw image boots bypass the flasher; that path needs a
  separate production policy or notice.

## Requirements

- Make the image's encryption requirement available to the flasher
  without duplicating the model policy in the installer (for example,
  embed the model's storage-safety/grade metadata in the ISO when
  `build-flasher.sh` builds it).
- Only enforce the check when the image requires encryption
  (`storage-safety: encrypted` or `grade: secured`). Development
  `prefer-encrypted` images must still allow the unencrypted fallback.
- Before wiping the target, check that Secure Boot is enabled
  (`SecureBoot=1`) and a usable TPM 2.0 device is present/enabled,
  matching snapd's secboot conditions as closely as the initramfs
  allows.
- On failure, print a clear blocking error, explain the missing
  requirement, and exit without writing the target. Keep snapd's
  first-boot refusal as the backstop.
- Add the required TPM modules to the flasher initramfs if the check
  reads the TPM device directly.

## Verification

- Encrypted-required image, no TPM: refused before any write; target
  first/last 1 MiB unchanged.
- Encrypted-required image, Secure Boot off with TPM present: refused
  before any write.
- Encrypted-required image, Secure Boot on and swtpm TPM 2.0: install
  proceeds and first boot creates encrypted `ubuntu-save`/`ubuntu-data`.
- Development `prefer-encrypted` image, no TPM: install still proceeds
  and boots unencrypted.

## Related

- `20261218-production-image-build-and-ssh-defaults.md`
- `20261221-investigate-swtpm-fde-boot-failure.md`
- `20261004-installer.md`
