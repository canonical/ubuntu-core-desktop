# Diagnosing Ubuntu Core boot loops / failed run-mode transition

## UEFI-only boot

Ubuntu Core Desktop (amd64 and arm64) is UEFI-only. The image and the
installer ISO have no Legacy BIOS boot path; QEMU's default SeaBIOS
firmware will not boot either. Use OVMF (or AAVMF on arm64) for VMs and
select UEFI boot / disable CSM on physical machines. The installed disk's
440-byte MBR refusal stub prints `Please boot in EFI mode.` and halts if
it is booted in Legacy BIOS/CSM mode. The installer ISO's El Torito BIOS
entry and isohybrid MBR are the same refusal stub (no GRUB, kernel or
flasher runs), so a BIOS boot of the medium shows that message rather
than installing a system that cannot boot.

A VM that cleanly reboots every ~12-15s (not a kernel panic) is normally
the recovery/initramfs environment failing to hand off to the installed
system. Symptoms to look for in the boot log:

- `error: no such device: ubuntu-boot.` in GRUB output. On a fresh
  install's FIRST boot this is expected (the partition is created by
  that boot); repeated on every boot it is a boot loop.
- Repeated `Expecting device dev-disk-snapd-disk.device` with no
  subsequent successful switch-root.
- `snapd_recovery_mode` cycling between `install` and `run` without ever
  reaching a booted run-mode system.
- Task failure `cannot load assertions for label "": no seed assertions`
  (i.e. "Setup system for run mode" failed) — this means the seed's
  assertion set doesn't validate, not a disk/partition problem per se.

Checks:

- GPT layout: a run-mode-capable image needs `ubuntu-seed`, `ubuntu-boot`,
  `ubuntu-save`, `ubuntu-data`. An install-only image only has
  `ubuntu-seed` — that alone isn't a bug, but check it's expected for the
  boot stage you're looking at.
- Seed assertions: `auto-import.assert` and any system-user assertions
  must target the image's actual model name (e.g.
  `ubuntu-core-desktop-24-amd64-dangerous`, not a 26-series model). If a
  Makefile/build shares one `auto-import.assert` between multiple build
  targets (e.g. 24 and 26), each target must regenerate/validate it rather
  than reuse a stale copy from a different model.
- If a build "used to work" and now doesn't, diff the base snap and snapd
  versions actually baked into the seed, not just the build script — a
  base or snapd swap changes seed assertion requirements as a side
  effect.

## UC26+ boots DIRECTLY into run mode — don't gate on the install label

On these images (ubuntu-image 3.10.10+, seeded gadget volumes), there is
NO separate install-mode-then-reboot-into-run-mode cycle to wait
through: the initramfs installer creates ubuntu-boot/save/data, writes
`modeenv mode=run`, updates the seed grubenv, and CONTINUES the SAME
boot. A fresh build's image file itself only has the ubuntu-seed
partition (ubuntu-image deliberately skips boot/save/data for seeded
images per `ShouldSkipStructure`/`IsSeeded` — this is correct UC20+
behaviour, don't "fix" the gadget yaml over a 1-partition GPT).

GATE TRAP: boot-1's `/proc/cmdline` carries a STALE `snapd_recovery_mode`
label from the fresh seed grubenv (it only updates once the initramfs
runs) — reading the cmdline label as mode evidence produces a false
"stuck in install mode" conclusion. Always read the MODEENV (what snapd
itself reads), not `/proc/cmdline`, to determine the actual boot mode.
More generally: any gate/check that runs immediately after boot must
confirm it's looking at the RIGHT system — the install/recovery
environment also runs sshd and accepts baked root credentials within a
few minutes, so an SSH check right after boot can silently measure the
wrong system (`snap list` showing only recovery snaps,
`is-system-running=starting`, no graphical session) while the gate
script itself still exits 0. Gate on run-mode evidence: modeenv says
`run` AND `snap list` contains the full seeded set (not just
`/proc/cmdline` no longer saying `install`).

A device-serial registration failure (store has no serial policy for an
unregistered dangerous brand/model) does NOT block the install→run
transition or the wizard — it costs only a background
"Initialize device" retry loop (journal noise, ~5 min cadence) and a
delayed first auto-refresh (snapd's `canAutoRefresh` needs a few
`ensureOperational` attempts first; manual refresh always works
immediately). Setting the gadget's `device-service.access=offline` (only
settable via the gadget's own configure hook for unasserted gadgets, not
via gadget.yaml defaults) suppresses the retry noise but PERMANENTLY
blocks auto-refresh instead (worse trade) — don't reach for it as a fix.

## Minimal image layout and sizing (ubuntu-image 3.10.10, build.sh)

- A fresh build writes ONLY ubuntu-seed (the gadget's declared size);
  `--image-size` just pads with unwritten holes beyond that and is
  ignored below ubuntu-image's own computed minimum (roughly the
  declared structures sized to the actual seed content + EFI).
  First boot's initramfs creates ubuntu-boot/save/data from the gadget
  layout and extends ubuntu-data to fill the disk — no growpart/
  resize2fs steps are needed for the normal path. A 4-partition image
  already on disk is just a 1-partition build that got booted at some
  point (first boot wrote the rest INTO that file) — never test
  installer/minimal-image flows against an image that has ever been
  booted (it also rewrites the seed vfat's FSInfo/grubenv on every
  boot, so even re-copying it afterwards isn't byte-identical to the
  build output).
- Seed content for a GNOME amd64 image: ~2.34 GiB (1.6G shared `/snaps`
  + 649M per-system-label snaps + 4.7M EFI); a second recovery system
  with shared root snaps costs only ~+0.65G more (worst-case double-seed
  ~4.68 GiB). `build.sh --minimal` (post-build truncate to the last GPT
  partition's end + 1MiB, `sgdisk -e` relocates the backup header) gets
  a seed-only artifact down near that real content size regardless of
  `--image-size`; the allocated/compressed size (sparse `du`, bmap
  `MappedBlocksCount`) is payload-bound and doesn't change with image
  padding — only the apparent size and bmap block count shrink.
- Seed partition smaller than the gadget's declared size does NOT boot
  (initramfs can't create the remaining partitions — emergency-reboot
  loop, GRUB prints "error: no such device: ubuntu-boot." once per
  cycle) — seed size must be changed via the gadget.yaml, never via
  post-processing a built image.
- A minimal (seed-only, truncated) RAW image is NOT directly bootable
  as a fixed-size VM disk (no room for the first-boot partitions);
  resize it first, or convert to qcow2 (`qemu-img convert` then
  `qemu-img resize`), which works directly.
- Installing a minimal image with the installer ISO (the flasher) and
  rebooting once is verified end to end: the write covers only the
  mapped ranges (2.28 GiB of a 4.9G image) and first boot creates boot
  750M / save 32M / data to the end of the disk (ext4 resized too) and
  seeds in the SAME boot. The first boot's GRUB prints "error: no such
  device: ubuntu-boot." once, before that boot creates the partition —
  expected, not a failure. If a post-install reboot run does wedge, the
  installed disk is still fine: boot it in a fresh QEMU (convert the
  qcow2 and resize it if it was written to a smaller target).
- FDE (`storage-safety: prefer-encrypted`) works on the dangerous model
  when the hardware path is present (UEFI Secure Boot + TPM 2.0):
  first boot creates LUKS containers for `ubuntu-save` and
  `ubuntu-data`, extends `ubuntu-data` to fill the disk, and later
  boots unlock automatically. Without a TPM, or with Secure Boot off,
  it falls back to unencrypted partitions. The required QEMU setup:
  - `-machine q35` (plus `-global ICH9-LPC.disable_s3=1`);
  - OVMF Secure Boot pflash pair: read-only
    `/usr/share/OVMF/OVMF_CODE_4M.secboot.fd` and a writable copy of
    `/usr/share/OVMF/OVMF_VARS_4M.ms.fd`;
  - swtpm started with `--tpm2` and `-device tpm-tis,tpmdev=tpm0`;
  - keep the disk, OVMF variable store and swtpm state together across
    runs: TPM-sealed keys only unseal with the same trio.
  `run-qemu.sh --secure-boot --tpm` sets all of this up (state under
  the build dir), and `--no-io-uring` adds the QEMU workaround below.
  Two failure modes look like "silent death after TPM measurement":
  - OVMF Secure Boot pflash on the default `pc`/i440fx machine (no
    `-machine q35`) hangs in firmware at 100% CPU with no kernel serial
    output; the TPM may show a few commands/state writes first. Use
    q35.
  - QEMU 10.2.x can lose TPM emulator commands through its io_uring
    main loop, stalling firmware measurements (see QEMU work item
    4581). Run QEMU under `enosys -s io_uring_setup --` to force the
    epoll loop if a TPM measurement stall is seen.
- "GPT: Primary header thinks Alt. header is not at the end of the disk
  ... Use GNU Parted to correct GPT errors" on the first boot after an
  install is EXPECTED, not a failure: the image (and its GPT) ends at
  ~5.25G while the disk is larger, so the backup header sits at the
  image's end. The kernel uses the primary and the same boot's install
  mode rewrites the table and relocates the backup to the disk end
  (verified 2026-12-07; the final disk passes `sgdisk -v`). The same
  message appears when reinstalling over a used disk: curtin wipes
  previous storage before the dd/bmap write (wipefs -a and 1 MiB at
  each end of the disk and of every pre-existing partition), so the old
  backup GPT is removed, then first boot repairs the new one. The old
  filesystems' bulk data is NOT erased (only their first/last 1 MiB),
  so don't describe a reinstall as a secure erase.
- Verification tools: `sfdisk -d`/`sgdisk -p` (read-only, work on image
  files), `du -h --apparent-size` vs `du -h` (holes vs content),
  `bmaptool create` (`MappedBlocksCount` = actual install-time bytes).
