---
upstream: https://bugs.launchpad.net/bugs/2193672
waiting_since: 2026-12-21
---

# Track Ubuntu kernel switch from simpledrm to efidrm

## Impact / Priority

Priority: Low now; becomes required on the next kernel rebase.

No user-visible problem is observed today. Current Ubuntu kernels still
provide the console through `simpledrm`/`fbcon`. The switch is a kernel
configuration change owned by the Ubuntu kernel team, not by this repo.
Upstream is removing `CONFIG_SYSFB_SIMPLEFB`, so Ubuntu kernels based on
the removal will need `efidrm` and `vesadrm` to keep a firmware
framebuffer. `efidrm` also provides correct EFI memory caching, EDID and
color LUT support, which `simpledrm` lacks.

## Context

Ubuntu Core Desktop uses Ubuntu's signed kernels and has no kernel
configuration of its own:

- installed images use the store `pc-kernel` snap (7.0.0-48);
- `installer/build-flasher.sh` downloads `linux-image-generic` and
  `linux-modules` from the Ubuntu archive for Secure Boot.

Ubuntu's current kernel annotations (resolute and questing) set
`CONFIG_SYSFB_SIMPLEFB=y` and `CONFIG_DRM_SIMPLEDRM=y`, and do not enable
`CONFIG_DRM_EFIDRM`. `DRM_EFIDRM` depends on `!SYSFB_SIMPLEFB`, so it
cannot be enabled alongside the current config. `DRM_VESADRM` is the
matching replacement for VESA framebuffers. Device-tree
`simple-framebuffer` is unaffected and still uses `DRM_SIMPLEDRM`.

Upstream marked `CONFIG_SYSFB_SIMPLEFB` deprecated in June 2026 and
posted a patch in November 2026 to remove the option and its code:

https://lists.freedesktop.org/archives/dri-devel/2026-November/615900.html

The removal was reviewed by Red Hat:

https://lists.freedesktop.org/archives/dri-devel/2026-November/615904.html

The only local references are the flasher's requested module list
(`simpledrm efifb fbcon drm`) and comments. Missing module names are
only logged, so nothing breaks until the kernel changes.
`20261221-switch-ubuntu-core-desktop-to-uefi-only.md` listed replacing
`simpledrm` with `efidrm` as out of scope.

## Plan

1. File a Launchpad bug against the Ubuntu `linux` package for the
   development release, asking the kernel team to enable
   `CONFIG_DRM_EFIDRM` on amd64 and arm64, enable `CONFIG_DRM_VESADRM`
   on x86, and disable `CONFIG_SYSFB_SIMPLEFB`. Reference the upstream
   removal and note that Core Desktop is UEFI-only and can test early.
2. Once an Ubuntu kernel ships with `efidrm` and `vesadrm`, update
   `installer/build-flasher.sh` comments and the requested module list
   as needed.
3. Propose the upstream core-initrd change: drop `i915` and
   `linux-firmware-intel-graphics` from the initrd and rely on
   `efidrm`/`vesadrm` for the early Plymouth splash and FDE passphrase
   prompt on any UEFI GOP or VESA machine; add them to the module list
   if they are modular. Keep `simpledrm` for device-tree systems and
   keep `bochs`/`virtio_gpu` where non-UEFI QEMU needs them. First
   verify Plymouth and the FDE prompt on `efidrm`/`vesadrm`, including
   firmware GOP low-resolution and rotation quirks and closed-lid docks.
4. Verify with OVMF, plain and Secure Boot: flasher console, DRM driver
   binding, and handoff to the native GPU driver. Repeat for an installed
   image once a matching `pc-kernel` snap is published. GDM must skip
   the `efidrm`/`vesadrm` firmware framebuffer cards and wait for the
   native driver when `i915` is no longer loaded from the initrd
   (Launchpad bug 2193680).

## Progress (2026-12-21)

Filed Launchpad bug 2193672 against `linux` (Ubuntu Tenacious) with the
config change request:

https://bugs.launchpad.net/bugs/2193672

Waiting for the Ubuntu kernel team to enable `efidrm`/`vesadrm` and
disable `CONFIG_SYSFB_SIMPLEFB`.

The GDM firmware framebuffer skip fix is tracked in Launchpad bug
2193680 and upstream GDM issue 1121 / merge request 442:

https://bugs.launchpad.net/bugs/2193680
https://gitlab.gnome.org/GNOME/gdm/-/merge_requests/442

## References

- https://lists.freedesktop.org/archives/dri-devel/2026-November/615900.html
- https://lists.freedesktop.org/archives/dri-devel/2026-November/615904.html
- `20261221-switch-ubuntu-core-desktop-to-uefi-only.md`
