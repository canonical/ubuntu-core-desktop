---
upstream: https://github.com/canonical/pc-amd64-gadget-desktop/pull/19
waiting_since: 2026-12-21
---

# Switch Ubuntu Core Desktop to UEFI-only (drop Legacy BIOS)

## Impact / Priority

Priority: High as a product decision for the 2028 target; current
user-facing impact is limited because the installed image is already
UEFI-only in practice.

What a real user observes today:

- The installed image cannot boot via Legacy BIOS. The gadget's
  440-byte MBR stub prints `Please boot in EFI mode.` and halts (not yet
  recorded end to end in a VM).
- The installer ISO is still hybrid BIOS+UEFI. Under SeaBIOS/CSM it
  boots, installs, and only after reboot does the installed disk print
  `Please boot in EFI mode.` This is the actual Legacy failure today: a
  BIOS user can complete an install that cannot boot.
- Users on Legacy-only hardware, CSM-enabled PCs or VMs left on
  SeaBIOS cannot start Ubuntu Core Desktop. Pre-UEFI hardware remains
  served by classic Ubuntu Desktop.

End-to-end impact is not yet measured. No SeaBIOS/CSM or physical
UEFI/CSM boot test is recorded here. To pin down real behavior:

- Boot the current image and installer ISO under SeaBIOS (QEMU without
  OVMF) and record exactly what appears on screen and on serial.
- Boot under plain OVMF and OVMF Secure Boot, and on a physical UEFI PC
  with and without TPM 2.0 / Secure Boot and with CSM enabled if
  available.

## Context

Status: Done. Target: Ubuntu Core Desktop (2028).

Ubuntu Core Desktop is positioned as an immutable, attestable desktop
OS alongside classic Ubuntu Desktop, which remains available for older
hardware. Mainstream Intel and AMD PCs have shipped with UEFI since
roughly 2012, and Legacy BIOS/CSM was largely phased out on new PCs by
2020. SUSE Linux 16 defaults to UEFI for fresh installs and deprecates
Legacy BIOS, keeping it only for narrow migration, cloud and upgrade
paths while noting that TPM full disk encryption is unavailable on
Legacy BIOS.

Current repository state (before this change, verified 2026-12-21):

- Core Desktop builds `canonical/pc-amd64-gadget-desktop` (branch
  `desktop/26`), not `canonical/pc-gadget`. Its amd64 gadget
  (`gadget/gadget-amd64.yaml`) is already `schema: gpt` only. It has a
  440-byte `mbr` structure with `mbr.img` (built from
  `legacy-bios/mbr.s`, which prints `Please boot in EFI mode.`) and an
  empty 1 MiB `BIOS Boot` partition. `snapcraft.yaml` stages only
  `grub-efi-$arch-signed` and `shim-signed`; there is no `grub-pc`.
  The arm64 gadget is GPT-only with no `mbr` or `BIOS Boot` structure.
- `canonical/pc-gadget` branch 26 has the same stub and layout. Current
  branches (22, 24, 26, classic-26.04) are `schema: gpt` only.
  `grub-pc-bin` appears only in old Core 16/18/20 branches. There are
  no `schema: mbr` or `mbr,gpt` branches in the repository branches
  checked.
- The real Legacy boot path is the installer ISO:
  `installer/build-flasher.sh` stages `grub-pc-bin`, copies `i386-pc`
  modules, builds a hybrid BIOS El Torito + UEFI ISO with xorriso
  (`-isohybrid-mbr`, `-b .../eltorito.img`, `-eltorito-alt-boot -e`
  followed by `efi.img`), and tests SeaBIOS via `vm_start_bios` and
  `test_iso_bios`. `installer/README.md` documents BIOS boot and the
  BIOS matrix; CI runs `build-flasher.sh --test-only`.
- Image CI, `run-qemu.sh`, the installer QEMU harness
  (`installer/test/qemu-boot.sh`) and developer docs already use
  OVMF/UEFI; arm64 uses AAVMF. The only SeaBIOS test is the installer's
  BIOS case.
- Dev preview images are explicitly not upgradable to production.
  Existing devices using upstream `pc-gadget` cannot move to a gadget
  with structures removed: snapd rejects changing the number of volume
  structures (`gadget/layout.go:546`, `gadget/update.go:1655`). The
  Core Desktop gadget can change before the first production image;
  upstream `pc-gadget` needs snapd update-compatibility work or a new
  gadget/volume.
- snapd `ModelSecured` implies mandatory FDE and Secure Boot
  (`asserts/model.go`), and `secboot.CheckTPMKeySealingSupported`
  requires the EFI `SecureBoot` variable to be 1
  (`secboot/secboot_tpm.go`). Current images are `grade: dangerous`
  with `storage-safety: prefer-encrypted`; without a TPM they fall back
  unencrypted, and with swtpm the encrypted boot currently fails
  (`20261221-investigate-swtpm-fde-boot-failure.md`). UEFI is required
  for FDE, not sufficient by itself.

## Rationale / Gains

1. Hardware-backed FDE and measured boot (necessary precondition):
   TPM-backed FDE, the `secured` model grade and measured boot require
   UEFI Secure Boot, TPM 2.0 and measured boot; Legacy BIOS cannot
   provide this chain. Mandatory UEFI is a prerequisite, not a
   substitute for fixing the FDE path.
2. Consistent early-boot graphics: without Legacy VGA text mode and
   VBE fallbacks there is one GOP-based early display path. Upstream
   `efidrm` merged in Linux 6.16, and `CONFIG_SYSFB_SIMPLEFB` is
   deprecated in current kernels (7.3.x/7.4-rc). Known quirks remain
   (firmware booting GOP at 800x600 or 1024x768, docked closed-lid
   laptops, missing panel rotation metadata); switching kernel config
   to `efidrm` is out of scope.
3. Automated system firmware updates: motherboard/system firmware
   updates need UEFI Capsules and the ESRT table at
   `/sys/firmware/efi/esrt/`. Not every UEFI machine supports capsule
   updates, but Legacy BIOS cannot.
4. Simpler installer build and QA: removes `grub-pc-bin`, `i386-pc`
   modules, BIOS El Torito, `isohybrid-mbr`, the SeaBIOS test and BIOS
   documentation. It does not remove MBR/2 TiB boot-disk limits (the
   gadget is already GPT) or a `grub-pc` vs `grub-efi` duality (the
   image and gadget have no `grub-pc`; only the installer ISO does).
5. Unified amd64/arm64 boot model: arm64 is already UEFI-only. Dropping
   the amd64-only BIOS stub/layout gives both architectures one boot
   model and unlocks follow-on work such as `kmscon`, `drm_log`,
   diagnostic QR codes (`systemd-bsod` / `drm_panic`) and evaluating
   locked-cmdline UKIs or `systemd-boot` later.

## Edge Cases and Mitigations

- SeaBIOS VM defaults: QEMU, virt-manager, Proxmox and VirtualBox users
  often leave SeaBIOS as the default. Document OVMF/UEFI explicitly;
  CI and developer harnesses should default to UEFI (image CI,
  `run-qemu.sh` and `installer/test/qemu-boot.sh` already do).
- Mid-2010s PCs left in CSM mode: users must disable CSM or choose UEFI
  boot. The observed symptom depends on the firmware.
- Legacy failure message: the current installed disk prints
  `Please boot in EFI mode.` from the MBR stub. If the stub is removed,
  BIOS/CSM boot shows only the firmware's `no bootable device` or
  fall-through message; the OS cannot print a message because no OS
  code runs. Choose one:
  - keep a minimal BIOS refusal stub (in the ISO El Torito and/or the
    installed-disk MBR) that prints a message and halts. This is still
    Legacy code and needs a small test; or
  - drop all BIOS code and document the firmware-level symptoms.
  Do not promise an installer message without keeping some
  BIOS-executed stub.
- Pre-UEFI PCs and coreboot/Libreboot: pre-UEFI machines stay served by
  classic Ubuntu Desktop; coreboot/Libreboot can use a UEFI payload
  such as Tianocore where supported.
- Non-TPM or unmeasured UEFI setups: mandatory UEFI does not guarantee
  automatic TPM-only unlock. Devices still need TPM 2.0, Secure Boot
  and measured firmware for full hardware-backed FDE.

## Scope and Follow-on Work

In scope:

- Declare UEFI mandatory for Ubuntu Core Desktop (2028) and drop Legacy
  BIOS (non-EFI / CSM) boot support.
- Installer ISO: make it UEFI-only. Remove `grub-pc-bin`, `i386-pc`
  modules, BIOS El Torito, `isohybrid-mbr`, `vm_start_bios`,
  `test_iso_bios`, and update installer docs and CI expectations.
  Verify UEFI optical, UEFI USB and Secure Boot still boot. Keep
  ISO9660 and UEFI El Torito for now; replacing the medium with a
  single FAT32 ESP image (dropping ISO9660/El Torito) is a separate
  decision.
- Core Desktop gadget: remove `BIOS Boot` and decide whether to keep
  the `mbr` refusal stub in `pc-amd64-gadget-desktop` before
  production. Test that snapd and ubuntu-image accept the layout;
  update partition-number assumptions, `build.sh` help and comments,
  and docs (`docs/boot-diagnostics.md`, `docs/build-tools.md`).
- Document OVMF/UEFI defaults and the expected Legacy failure behavior.

Out of scope / separate:

- Upstream `canonical/pc-gadget` structure removal for existing Ubuntu
  Core devices: needs snapd update-compatibility work or a new
  gadget/volume.
- Fixing the swtpm/TPM FDE boot failure
  (`20261221-investigate-swtpm-fde-boot-failure.md`).
- Replacing `simpledrm` / `CONFIG_SYSFB_SIMPLEFB` with `efidrm`.
- Slimming `core-initrd`, native DRM awaiter, BGRT silent boot,
  `kmscon`, `drm_log`, `systemd-bsod` / `drm_panic`, locked-cmdline
  UKIs and a `systemd-boot` backend. None of these have issue files
  yet.
- Installer medium redesign (FAT32 ESP image instead of ISO9660).

## Next Steps

1. Boot the current `build/pc.img` and current installer ISO under
   SeaBIOS and record the observed screen and serial output; boot under
   plain OVMF and OVMF Secure Boot; test physical UEFI/CSM hardware if
   available.
2. Confirm with stakeholders that classic Ubuntu Desktop covers
   pre-UEFI hardware for the 2028 target and approve UEFI-only.
3. Decide the Legacy failure UX: minimal refusal stub or firmware
   message plus documentation.
4. Implement the installer UEFI-only change and verify UEFI optical,
   UEFI USB and Secure Boot; remove the BIOS test and QA path.
5. Change the Core Desktop gadget layout (pre-production only), verify
   snapd/ubuntu-image and image build/boot, and update docs.
6. Track upstream `pc-gadget` cleanup and installer medium
   simplification separately.

## Progress (2026-12-21)

Decisions:

- UEFI-only is approved for the 2028 target; classic Ubuntu Desktop
  covers pre-UEFI hardware.
- Installer ISO: no BIOS boot path (no `grub-pc-bin`, `i386-pc`
  modules, BIOS GRUB/kernel). A tiny 16-bit refusal stub prints
  `Please boot in EFI mode.` and halts from both the El Torito BIOS
  entry and the isohybrid MBR, so optical and dd'd USB Legacy boots
  explain the failure.
- Gadget: the `BIOS Boot` partition is removed; the 440-byte MBR
  refusal stub stays and prints the same message.

Implemented in ubuntu-core-desktop (`desktop/26`):

- `installer/build-flasher.sh` builds the UEFI-only ISO with the
  refusal stub; `installer/legacy-bios/{mbr.s,mbr.ld}` hold the stub
  source. The SeaBIOS optical and USB tests assert the stub message
  and that no kernel or flasher runs.
- `installer/README.md`, the CI `INSTALLER-README.txt` text,
  `README.md` and the build docs describe UEFI-only boot and the
  expected Legacy behavior.
- `build.sh` help/comments and the docs describe the single
  ubuntu-seed build-time partition.

Gadget change submitted upstream:

- canonical/pc-amd64-gadget-desktop#19 removes the `BIOS Boot`
  structure from `gadget/gadget-amd64.yaml` and keeps the MBR refusal
  stub.

Verification (2026-12-21, QEMU):

- Installer matrix passed: plain UEFI VGA, UEFI serial, Secure Boot,
  ISO as USB stick, SeaBIOS optical refusal stub, SeaBIOS USB refusal
  stub. `shellcheck -S warning installer/build-flasher.sh` is clean.
- Gadget snap built from the PR branch; image built with
  `--minimal --bmap`: GPT has only `ubuntu-seed` as p1 (no `BIOS Boot`),
  a valid backup GPT, and the MBR refusal stub is present.
- End-to-end UEFI Secure Boot install of the new ISO to a 64G qcow2:
  the write completed; first boot created `ubuntu-boot` (p2),
  `ubuntu-save` (p3) and `ubuntu-data` (p4, extended to disk end),
  finished seeding and reached the serial login prompt.
- Installed disk booted under SeaBIOS: the MBR stub ran and printed
  the message (VGA screendump non-blank; the stub writes VGA only).

Not verified:

- Physical UEFI/CSM hardware.
- Preseeded build path (`--preseed` needs root locally; CI covers it).

## References

- `20261210-installer-followups.md`
- `20261218-production-image-build-and-ssh-defaults.md`
- `20261111-installer-bmap-write-optimization.md`
- `20261112-investigate-smaller-image-size.md`
- `20261221-migrate-core-desktop-snaps-to-squashfs-zstd.md`
- `20261207-installer-build-from-archive.md`
- `20261209-minimal-installer-flasher.md`
- `20261004-installer.md`
- `20261221-investigate-swtpm-fde-boot-failure.md`

## Resolution (2026-12-21)

Landed the UEFI-only installer changes (`fed2438`, `bd3bc38`) and the
gadget layout change (canonical/pc-amd64-gadget-desktop#19, merged as
`0498efa`). Verified with the QEMU installer matrix, a minimal image
build, and an end-to-end Secure Boot install and first boot. Physical
UEFI/CSM hardware and the preseeded build path remain unverified
locally; CI covers the preseeded build path.
