# Ubuntu Core Desktop

Ubuntu Core Desktop explores a new foundation for Ubuntu desktops: a modular, confined system built on Ubuntu Core's transactional, snap-based architecture. The goal is to make desktop systems easier to assemble, manage, and update reliably across a range of devices and use cases.

The current developer preview provides an **Ubuntu Core 26 image with a GNOME desktop session**. The image is assembled from independently maintained snaps, with the desktop session delivered as a confined component rather than through a traditional mutable installation.

Potential uses include kiosks and information displays, managed workstations, and other purpose-built desktop environments. The project also provides a testbed for developing and evaluating desktop confinement, image composition, and update workflows.

> **Developer preview — not for production use.** This is an experimental image, not a supported general-purpose Ubuntu Desktop release. See [Current limitations](#current-limitations) before trying it.

## Get started

You can download a prebuilt GNOME image and run it in QEMU, or write the installer to a USB stick and install it on a physical disk.

### 1. Install the prerequisites

On an Ubuntu host, install QEMU and UEFI firmware:

```bash
sudo apt update
sudo apt install qemu-system-x86 ovmf
```

For the configuration below, use a host with KVM acceleration available and enough resources to allocate **2 vCPUs and 4 GiB of RAM** to the guest.

### 2. Download and reassemble an image

Visit the [GitHub Releases page](https://github.com/canonical/ubuntu-core-desktop/releases), open the **Ubuntu Core Desktop 26 GNOME** release (`gnome-latest`), and download:

- `ubuntu-core-desktop-gnome.qcow2.part01`, `.part02`, ...
- The corresponding `SHA256SUMS` file
- Optionally `manifest.txt`: the source commit and the snap versions in this image

That release is replaced by every green build on `desktop/26`, so it is never more than a day or two old. The qcow2 is split into parts smaller than GitHub's 2 GiB asset limit; reassemble and verify it:

```bash
cat ubuntu-core-desktop-gnome.qcow2.part* > ubuntu-core-desktop-gnome.qcow2
sha256sum -c SHA256SUMS
```

### 3. Prepare UEFI firmware

Ubuntu Core Desktop is **UEFI-only**: it does not boot via Legacy BIOS or
CSM. On a machine or VM with CSM enabled, select UEFI boot or disable CSM.
The installed disk's MBR stub prints `Please boot in EFI mode.` and halts
if booted in Legacy mode; the installer ISO has no BIOS boot path.

Check the UEFI firmware files available on your host and create a writable copy of the variables file:

```bash
ls /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_VARS_4M.fd
cp /usr/share/OVMF/OVMF_VARS_4M.fd ./OVMF_VARS.fd
```

If your system provides only `OVMF_CODE.fd` and `OVMF_VARS.fd`, use that matching pair instead in the commands.

### 4. Boot the image

Run QEMU from the same directory as the qcow2 and `OVMF_VARS.fd`:

```bash
qemu-system-x86_64 \
  -machine accel=kvm -cpu host -smp 2 -m 4096 \
  -display gtk,gl=on \
  -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,unit=1,file=./OVMF_VARS.fd \
  -drive file=ubuntu-core-desktop-gnome.qcow2,format=qcow2,if=virtio,cache=none \
  -netdev user,id=net0 \
  -device virtio-net-pci,netdev=net0
```

This starts a graphical VM with KVM acceleration and QEMU user-mode networking.

If KVM is unavailable, replace `-machine accel=kvm -cpu host` with `-machine accel=tcg`. Software emulation will be significantly slower.

### 5. Complete first-boot setup

Allow the initial boot to complete; the system may restart once during initialization. The GNOME first-boot wizard (`ubuntu-desktop-init`) should then appear. Select your language and follow the prompts to create a user account.

The current image is tested with QEMU/KVM, UEFI, 2 vCPUs, and 4 GiB of RAM. CI also boots every assembled image headless before publishing it and requires `gnome-shell` to be running for an autologin session, so a published image is known to reach a working graphical session; completing the interactive wizard prompts is not covered by that automated check.

### 6. Install on a physical disk

The same release also carries the installer ISO for bare metal, split into parts:

- `ubuntu-core-desktop-installer-amd64.iso.part01`, `.part02`, ...
- `installer-SHA256SUMS`
- `INSTALLER-README.txt`

Reassemble and verify it, then write it to a USB stick (this erases the stick):

```bash
cat ubuntu-core-desktop-installer-amd64.iso.part* > ubuntu-core-desktop-installer-amd64.iso
sha256sum -c installer-SHA256SUMS
sudo dd if=ubuntu-core-desktop-installer-amd64.iso of=/dev/sdX bs=4M status=progress oflag=sync
```

Boot the stick in UEFI mode (Secure Boot is supported). Ubuntu Core Desktop is UEFI-only: on a PC with CSM/Legacy BIOS enabled, select the UEFI boot entry or disable CSM; a Legacy BIOS boot only prints `Please boot in EFI mode.` and halts. Choose the target disk, type its kernel name exactly, and wait for the write to finish. The target must be at least 20 GiB and use 512-byte logical sectors (512n or 512e); native 4Kn disks (4096-byte logical sectors) are refused because the image's GPT is 512-byte. All data on the target is erased.

## Current limitations

Published images use a **dangerous-grade model** and include locally built, unasserted snaps. They cannot rely on normal Snap Store refreshes and must not be used in production or security-sensitive environments.

The image does not include a preconfigured username or password; account creation takes place during first boot. This preview currently focuses on GNOME and should not be interpreted as a feature-complete or supported desktop distribution.

## Build and contribute

To build an image from source, test changes, or contribute to the project, see [`CONTRIBUTING.md`](CONTRIBUTING.md) for the documented GNOME build and QEMU test procedure.

For an isolated, reproducible image assembly environment, the repository also
includes a [Canonical Workshop definition](docs/workshop.md).
It installs the image tools, provides GNOME and KDE build actions, and can run
the resulting image in graphical QEMU without installing those dependencies on
the host.

## Repository layout

This repository is responsible for image assembly. Most snap payloads are maintained in separate repositories.

- [`build.sh`](build.sh) customizes the base and gadget snaps, includes requested local snaps, and invokes `ubuntu-image`.
- [`build-snaps.sh`](build-snaps.sh) fills the `snaps/` cache from the components' rolling GitHub releases, and [`build-snap.sh`](build-snap.sh) builds one component from a clone in `local-sources/` when you are working on it. `build.sh` calls both, so a plain `./build.sh` needs no snap arguments.
- [`.github/workflows/build-image.yaml`](.github/workflows/build-image.yaml) describes the CI image assembly inputs and release workflow.
- [`docs/models.md`](docs/models.md) explains the image model.

This README focuses on the GNOME developer preview; for the KDE image, see [`docs/building-kde.md`](docs/building-kde.md).
