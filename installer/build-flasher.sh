#!/bin/bash
# build-flasher.sh -- build the minimal installer's initramfs and ISO.
#
# See 20261209-minimal-installer-flasher.md; this is the default build.
# D1 builds a bootable initramfs out of a signed Ubuntu kernel,
# busybox-static, the static Go flasher and a trimmed storage/input
# module set, and proves it in QEMU by booting the kernel directly. D2
# wraps that initramfs in a UEFI ISO (Secure Boot via shim/GRUB, with a
# tiny Legacy BIOS refusal stub that prints "Please boot in EFI mode." and
# halts) carrying the cached pc.img.zst + bmap under /images/, and proves
# the ISO in QEMU under Secure Boot, plain UEFI and the BIOS refusal stub.
#
#   installer/build-flasher.sh              initramfs + ISO + QEMU tests
#   installer/build-flasher.sh --initrd-only  initramfs only, D1 test
#   installer/build-flasher.sh --iso-only     reuse the initramfs, build ISO
#   installer/build-flasher.sh --test-only    VM matrix against the built ISO
#   installer/build-flasher.sh --no-test      build only, no VMs
#   installer/build-flasher.sh --rebuild      re-extract the cached debs
#   installer/build-flasher.sh --allow-placeholder
#                                             dev only: placeholder payload
#
# Outputs, all under installer/build/flasher/ (UCD_FLASHER_OUT overrides):
#
#   vmlinuz           the archive's signed kernel
#   initrd.img        cpio newc + gzip initramfs
#   root/             the initramfs tree (inspectable)
#   modules.txt       module closure: requested name -> copied file
#   iso/              the ISO tree (boot/, EFI/, images/, efi.img)
#   bios-stub.img     the Legacy BIOS refusal stub (2048-byte El Torito image)
#   serial.log        serial console of the last normal QEMU boot
#   serial-rescue.log serial console of the last "rescue" QEMU boot
#   d2-*.png          QEMU screendumps of the ISO tests
#
# and, in installer/build/:
#
#   ucd-installer-flasher-amd64.iso            the flasher ISO
#   ucd-installer-flasher-amd64.iso.SHA256SUMS its checksum
#
# The checksum file carries the ISO name instead of being plain
# SHA256SUMS so it can sit next to any other artifact in that directory.
#
# There is no systemd, udev, casper, snapd or Python in here: /init is a
# busybox shell script that mounts proc/sysfs/devtmpfs, modprobes the
# module list, and execs /flasher. busybox --install provides the applet
# symlinks; devtmpfs provides the device nodes; the kernel provides the
# console (VGA via simpledrm/fbcon, or ttyS0).
#
# Ubuntu's busybox-static compiles in 276 applets, but not blkid or
# lsblk. Nothing needs them: the flasher reads /sys/block directly, and
# the rescue shell has fdisk -l, findfs, /proc/partitions and /sys/block.
# There is also no zstd binary: the Go payload embeds its own zstd
# decoder for /images/pc.img.zst, and the module files were decompressed
# at build time because busybox modprobe cannot read .ko.zst.
#
# Kernel and module trimming
# --------------------------
# The kernel version is pinned to the archive's linux-image-generic
# candidate and printed. Its debs are downloaded unprivileged with
# apt-get download into ~/.cache/ucd-installer/flasher/debs (shared,
# reused across builds; a deb already in the cache is not fetched again)
# and extracted with dpkg-deb -x.
#
# The module set is resolved, not guessed: for every requested name
# `modprobe --show-depends -d <extract> -S <ver>` yields the exact
# dependency closure (plus "builtin" for modules this kernel compiles
# in -- e.g. 7.0.0-48-generic has sd_mod, virtio_blk, isofs,
# simpledrm, fbcon and atkbd built in, so only a handful of modules are
# actually modular). Only that closure is copied, then `depmod -b root`
# generates modules.dep/modules.alias from what is really there.
#
# Ubuntu ships modules as .ko.zst. busybox modprobe cannot decompress
# zstd (and the initramfs has no zstd binary to feed it), so every
# copied module is decompressed to a plain .ko and depmod is run a
# second time: modules.dep then names .ko files, which busybox can read.
# depmod also writes modules.dep.bin/modules.alias.bin; those are
# removed so busybox cannot pick an index format it may not support.
#
# Payload: /flasher is the static Go binary built from
# installer/flasher/cmd/flasher in the same run. There is no silent
# fallback: any build that produces an ISO fails unless the initramfs
# carries that exact ELF (magic checked, sha256 compared with the binary
# just built), so a stale or placeholder payload cannot reach a medium.
# --allow-placeholder installs a script instead, for boot-path-only dev
# work; it warns loudly and the ISO gate still refuses unless the flag is
# also given there.
#
# The D1 gate boots the real payload: it waits for the TUI, aborts it
# with Ctrl-C over the console, and only then expects /init's shell. A
# log with "placeholder payload" fails that check.
#
# Payload image: /images/pc.img.zst + pc.img.bmap. The input is either
# an uncompressed pc.img with its bmap (the default is this repo's
# ./build.sh --minimal --bmap output, build/pc.img) or an already
# compressed pair via UCD_FLASHER_IMAGE. An uncompressed image is
# compressed with zstd -1 into installer/build/cache/, keyed on the file
# and its bmap so an unchanged image is not compressed twice; the cache
# is what a later --iso-only or a build without build/pc.img reuses.
#
# ISO layout and boot chain
# -------------------------
#   /boot/vmlinuz, /boot/initrd.img, /boot/grub/grub.cfg
#   /boot/bios-stub.img    Legacy BIOS refusal stub (prints a message)
#   /images/pc.img.zst, /images/pc.img.bmap, /images/SHA256SUMS
#   /efi.img               FAT: EFI/BOOT/{BOOTX64.EFI = shim,
#                          grubx64.efi, mmx64.efi} + EFI/ubuntu/grub.cfg
#
# UEFI: the El Torito catalog carries efi.img as its EFI boot image; the
# Microsoft-signed shim loads grubx64.efi from EFI/BOOT/, and that GRUB
# (prefix /EFI/ubuntu) loads EFI/ubuntu/grub.cfg, which finds the medium
# by its ISO label and configfile's the real menu on the ISO.
#
# Legacy BIOS: there is no BIOS boot path and no grub-pc-bin / i386-pc
# module set. The catalog's BIOS entry and the -isohybrid-mbr boot code
# are a tiny 16-bit refusal stub that prints "Please boot in EFI mode."
# and halts, so a BIOS/CSM boot of the optical medium or a dd'd stick
# explains the failure instead of showing only the firmware's message.
# -isohybrid-gpt-basdat keeps the dd'd stick's ESP bootable under UEFI.
#
# The image and bmap are hardlinked into the ISO tree (a copy if the
# filesystems differ): the ISO embeds its own copy either way, and a
# second 2.2 GB staging copy would write the same bytes twice.
#
# The image pair is verified with bmap_verify.py --verify before
# anything is assembled: it runs the exact bmap writer the installer
# uses (map checksum, every range checksum, stream length), so a stale
# or damaged cache fails the build instead of the user's install.

set -euo pipefail

HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
REPO=$(cd "$HERE/.." && pwd)
OUT=${UCD_FLASHER_OUT:-$HERE/build/flasher}
[[ $OUT == /* ]] || OUT=$PWD/$OUT
CACHE=${XDG_CACHE_HOME:-$HOME/.cache}/ucd-installer/flasher
DEBS=$CACHE/debs

KERNEL_OVERRIDE=${UCD_KERNEL_VERSION:-}
RUN_TEST=1
FORCE=0
MODE=all          # all | initrd | iso
ALLOW_PLACEHOLDER=0

say() { echo "==> $*"; }
note() { echo "    $*"; }
die() { echo "build-flasher: $*" >&2; exit 1; }

usage() {
    cat <<'EOF'
build-flasher.sh -- build the minimal installer's initramfs and ISO.

  build-flasher.sh                build initramfs + ISO, then run the QEMU
                                  tests (UEFI Secure Boot, plain UEFI, BIOS
                                  refusal stub)
  build-flasher.sh --initrd-only  build only the initramfs (D1 test)
  build-flasher.sh --iso-only     reuse the existing initramfs, build the ISO
  build-flasher.sh --test-only    run the VM matrix against the existing ISO
  build-flasher.sh --no-test      build only, run no VMs
  build-flasher.sh --rebuild      re-extract the cached debs
  build-flasher.sh --allow-placeholder
                                  dev only: install the placeholder payload
                                  instead of failing when cmd/flasher does
                                  not build (never for a shippable ISO)

The ISO build requires the real flasher: the initramfs' /flasher must be
an ELF byte-identical to the binary this run built, and shim/grubx64
signatures are checked with sbverify (package sbsigntool).

Outputs: installer/build/flasher/{vmlinuz,initrd.img,root,iso,modules.txt}
         installer/build/ucd-installer-flasher-amd64.iso (+ .SHA256SUMS)
Environment: UCD_FLASHER_OUT (build dir), UCD_FLASHER_IMAGE (image to
         embed: an uncompressed pc.img, compressed into the image cache
         here, or an already-compressed pc.img.zst plus its .bmap),
         UCD_KERNEL_VERSION (pin), SCRATCH (required for the VM disks),
         XDG_CACHE_HOME (deb cache root).
EOF
}

# Payload: the static Go flasher. There is no silent fallback: a build
# that produces a medium must carry the real binary (an ELF, byte-identical
# to the one built from this tree in this run). The placeholder exists only
# for --allow-placeholder, which is a boot-path dev aid and cannot ship.
build_payload() {  # build_payload: build cmd/flasher into $OUT/flasher
    local src=$REPO/installer/flasher
    if [[ ! -d $src/cmd/flasher ]]; then
        note "no Go package at installer/flasher/cmd/flasher"
        return 1
    fi
    say "payload: building installer/flasher/cmd/flasher"
    if ! ( cd "$src" && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
           go build -trimpath -ldflags '-s -w' -o "$OUT/flasher.tmp" ./cmd/flasher ); then
        rm -f "$OUT/flasher.tmp"
        note "go build ./cmd/flasher failed"
        return 1
    fi
    mv "$OUT/flasher.tmp" "$OUT/flasher"
    return 0
}

install_placeholder() {  # install_placeholder: dev-only boot-path payload
    note "WARNING: --allow-placeholder: installing the placeholder payload"
    note "WARNING: this medium cannot install anything; it only proves the boot path"
    cat > "$ROOT/flasher" <<'PLACEHOLDER_EOF'
#!/bin/sh
# Placeholder payload, installed only with --allow-placeholder. It
# exercises the boot path: /init runs it, and its failure status drops to
# a shell.
echo "flasher: placeholder payload -- the Go flasher is not in this build"
echo "flasher: this initramfs only proves the kernel, modules and console"
exit 1
PLACEHOLDER_EOF
    chmod 0755 "$ROOT/flasher"
}

while (($#)); do
    case "$1" in
        --test) RUN_TEST=1; shift ;;
        --no-test) RUN_TEST=0; shift ;;
        --rebuild) FORCE=1; shift ;;
        --initrd-only) MODE=initrd; shift ;;
        --iso-only) MODE=iso; shift ;;
        --test-only) MODE="test"; RUN_TEST=1; shift ;;
        --allow-placeholder) ALLOW_PLACEHOLDER=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1 (try --help)" ;;
    esac
done

if [[ $MODE == all || $MODE == initrd ]]; then
    for t in apt-get apt-cache dpkg-deb modprobe depmod zstd cpio gzip find sort; do
        command -v "$t" >/dev/null || die "missing tool: $t"
    done
fi
if [[ $MODE == all || $MODE == iso ]]; then
    # sbverify (sbsigntool) is required, not optional: an ISO whose
    # shim/GRUB signatures were not checked is not a Secure Boot medium.
    for t in xorriso mkfs.vfat mcopy mmd python3 sha256sum socat sbverify gcc ld; do
        command -v "$t" >/dev/null || die "missing tool: $t" \
            "(apt install xorriso dosfstools mtools socat sbsigntool gcc binutils)"
    done
fi
if [[ $MODE == test ]]; then
    for t in python3 socat; do
        command -v "$t" >/dev/null || die "missing tool: $t"
    done
fi
[[ $RUN_TEST == 0 ]] || command -v qemu-system-x86_64 >/dev/null \
    || die "missing qemu-system-x86_64 (or use --no-test)"

mkdir -p "$OUT" "$DEBS"
OUT=$(readlink -f "$OUT")
DEBS=$(readlink -f "$DEBS")
ROOT=$OUT/root
EXTRACT=$CACHE/extract
INITRD=$OUT/initrd.img
VMLINUZ=$OUT/vmlinuz
ISO_NAME=ucd-installer-flasher-amd64
ISO_OUT=$REPO/installer/build/$ISO_NAME.iso
ISO_TREE=$OUT/iso
IMG_IN=${UCD_FLASHER_IMAGE:-$REPO/build/pc.img}
IMG_CACHE=$REPO/installer/build/cache
if [[ $IMG_IN == *.zst ]]; then
    # Already compressed: the pair must exist as given.
    IMG_SRC=$IMG_IN
    BMAP_SRC=$IMG_IN.bmap
else
    # Uncompressed source: compress it into the shared image cache.
    IMG_SRC=$IMG_CACHE/pc.img.zst
    BMAP_SRC=$IMG_CACHE/pc.img.zst.bmap
fi
ISO_LABEL=UCD-INSTALL

# One build per output directory: the tree below is rewritten in place.
exec 9> "$OUT/.lock"
flock -n 9 || die "another build-flasher.sh is using $OUT"
# And one build per cache: the extract and the deb directory are shared.
exec 8> "$CACHE/.lock"
flock -n 8 || die "another build-flasher.sh is using $CACHE"

# ---------------------------------------------------------------------
# 1. pin the kernel and fill the deb cache

# --iso-only reuses the initramfs from an earlier run and --test-only
# reuses both the initramfs and the ISO: steps 1-5 are skipped there, and
# the kernel version is read back from kernel-version.
if [[ $MODE != iso && $MODE != test ]]; then

say "[1/7] kernel version and deb cache"

detect_kernel() {
    local cand abi
    # No `exit` in awk: it would close the pipe early and pipefail would
    # turn apt-cache's SIGPIPE into a build failure.
    cand=$(apt-cache policy linux-image-generic \
        | awk '/^  Candidate:/ { c = $2 } END { print c }')
    [[ -n $cand ]] || die "apt-cache has no candidate for linux-image-generic"
    # 7.0.0-48.48 is the metapackage version; the ABI is 7.0.0-48 and the
    # running-kernel name is 7.0.0-48-generic.
    abi=${cand%.*}
    [[ $abi =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+$ ]] \
        || die "unexpected linux-image-generic version: $cand"
    KDEBVER=$cand
    KABI=$abi
    KVER=$abi-generic
}

if [[ -n $KERNEL_OVERRIDE ]]; then
    # Accept either 7.0.0-48-generic or 7.0.0-48.48 (override the pin for
    # a kernel the archive no longer carries as candidate).
    if [[ $KERNEL_OVERRIDE =~ ^([0-9]+\.[0-9]+\.[0-9]+-[0-9]+)-generic$ ]]; then
        KABI=${BASH_REMATCH[1]}; KVER=$KERNEL_OVERRIDE; KDEBVER=""
    else
        KDEBVER=$KERNEL_OVERRIDE; KABI=${KERNEL_OVERRIDE%.*}; KVER=$KABI-generic
    fi
    note "kernel pinned by UCD_KERNEL_VERSION: $KVER"
else
    detect_kernel
    note "kernel: $KVER (linux-image-generic $KDEBVER from the current archive)"
fi

deb_for() {  # deb_for PKG [VERSION] -> path of a cached deb, or nothing
    local pkg=$1 ver=${2:-} f base
    for f in "$DEBS/${pkg}_"*.deb; do
        [[ -e $f ]] || continue
        if [[ -n $ver ]]; then
            base=$(basename "$f")
            # apt-get download escapes the epoch: 1:1.37 -> 1%3a1.37
            [[ $base == "${pkg}_${ver}_"*.deb ]] && { printf '%s\n' "$f"; return 0; }
        else
            printf '%s\n' "$f"; return 0
        fi
    done
    # The rest of ~/.cache/ucd-installer is shared with the ISO build: if
    # a matching deb is already anywhere in it, adopt it (hardlink) rather
    # than downloading it again.
    local pat root=${CACHE%/*}
    if [[ -n $ver ]]; then pat="${pkg}_${ver}_*.deb"; else pat="${pkg}_*.deb"; fi
    while IFS= read -r f; do
        base=$(basename "$f")
        # shellcheck disable=SC2053  # the pattern is intentional
        [[ $base == $pat ]] || continue
        [[ $f == "$DEBS/$base" ]] && continue
        ln -f "$f" "$DEBS/$base" 2>/dev/null || cp "$f" "$DEBS/$base" 2>/dev/null || continue
        printf '%s\n' "$DEBS/$base"; return 0
    done < <(find "$root" -maxdepth 3 -name "${pkg}_*.deb" 2>/dev/null)
    return 1
}

fetch_deb() {  # fetch_deb PKG [VERSION]
    local pkg=$1 ver=${2:-} spec=$1 f
    [[ -n $ver ]] && spec="$pkg=$ver"
    if f=$(deb_for "$pkg" "$ver"); then
        note "cached: $(basename "$f")"
        return 0
    fi
    note "download: $spec"
    ( cd "$DEBS" && apt-get download -q "$spec" ) \
        || die "apt-get download $spec failed"
    deb_for "$pkg" "$ver" >/dev/null || die "$spec did not land in $DEBS"
}

PKGS=(
    "linux-image-${KABI}-generic:${KDEBVER}"
    "linux-modules-${KABI}-generic:${KDEBVER}"
    busybox-static:
    shim-signed:
    grub-efi-amd64-signed:
)
for spec in "${PKGS[@]}"; do
    fetch_deb "${spec%:*}" "${spec##*:}"
done
note "deb cache: $(du -sh "$DEBS" | cut -f1) in $DEBS"

# ---------------------------------------------------------------------
# 2. extract the debs (cached: keyed on the deb files and the kernel)

say "[2/7] extracting debs into $EXTRACT"

DEB_KEY=$(
    for spec in "${PKGS[@]}"; do
        f=$(deb_for "${spec%:*}" "${spec##*:}")
        stat -c '%n %s %Y' "$f"
    done
    echo "kernel $KVER"
)
if [[ $FORCE == 0 && -f $EXTRACT/key && "$(cat "$EXTRACT/key")" == "$DEB_KEY" \
      && -d $EXTRACT/usr/lib/modules/$KVER ]]; then
    note "extract unchanged, reusing it"
else
    rm -rf "$EXTRACT" "$EXTRACT.tmp"
    mkdir -p "$EXTRACT.tmp"
    for spec in "${PKGS[@]}"; do
        f=$(deb_for "${spec%:*}" "${spec##*:}")
        dpkg-deb -x "$f" "$EXTRACT.tmp"
    done
    # Ubuntu is usr-merged: modules live in usr/lib/modules and modprobe
    # -d <root> looks for lib/modules. Give the extract the same /lib
    # symlink a real system has.
    [[ -e $EXTRACT.tmp/lib ]] || ln -s usr/lib "$EXTRACT.tmp/lib"
    # The deb ships no modules.dep (depmod runs in its postinst), so build
    # one here: it is what --show-depends below reads.
    depmod -b "$EXTRACT.tmp" "$KVER"
    printf '%s\n' "$DEB_KEY" > "$EXTRACT.tmp/key"
    mv "$EXTRACT.tmp" "$EXTRACT"
    note "extracted $(du -sh "$EXTRACT" | cut -f1)"
fi

[[ -f $EXTRACT/boot/vmlinuz-$KVER ]] || die "no boot/vmlinuz-$KVER in the kernel deb"
[[ -x $EXTRACT/usr/bin/busybox ]] || die "no usr/bin/busybox in busybox-static"
MODDIR=$EXTRACT/usr/lib/modules/$KVER
[[ -f $MODDIR/modules.dep ]] || die "no modules.dep in $MODDIR"

# ---------------------------------------------------------------------
# 3. resolve the module closure

say "[3/7] resolving the module closure"

# Requested modules. Storage first: the flasher must see VMD/NVMe, AHCI,
# USB (incl. UAS bridges) and virtio disks. Then the ISO9660 medium and
# the console/input stack. Names are kernel module names, not file names;
# modprobe resolves aliases and '-' vs '_' for us.
REQUESTED=(
    vmd nvme nvme_core ahci libata sd_mod scsi_mod
    usb-storage uas xhci_hcd ehci_hcd ohci_hcd usbcore
    virtio_blk virtio_scsi virtio_pci
    mmc_core sdhci sdhci_pci
    isofs sr_mod cdrom
    usbhid hid atkbd serio
    simpledrm efifb fbcon drm
)

AVAILABLE=()
while IFS= read -r f; do
    b=${f##*/}
    b=${b%.ko.zst}; b=${b%.ko}
    AVAILABLE+=("$b")
done < <(find "$MODDIR/kernel" -name '*.ko*' | sort)

declare -A SEEN=()
CLOSURE=()     # paths relative to the extract root
MODLIST=()     # module names for modprobe, in request order
BUILTINS=()    # compiled into this kernel: nothing to copy or load
ABSENT=()

resolve_one() {
    local name=$1 out kw path rel last="" base
    if ! out=$(modprobe --show-depends -d "$EXTRACT" -S "$KVER" "$name" 2>/dev/null); then
        ABSENT+=("$name"); return 0
    fi
    if [[ $out == builtin* ]]; then
        BUILTINS+=("$name"); return 0
    fi
    while read -r kw path _; do
        [[ $kw == insmod ]] || continue
        rel=${path#"$EXTRACT/"}
        if [[ -z ${SEEN[$rel]:-} ]]; then
            SEEN[$rel]=1
            CLOSURE+=("$rel")
        fi
        last=$rel
    done <<< "$out"
    [[ -n $last ]] || { ABSENT+=("$name"); return 0; }
    base=${last##*/}
    MODLIST+=("${base%.ko.zst}")
}

for req in "${REQUESTED[@]}"; do
    if [[ $req == *'*' ]]; then
        # A glob (nls_*): expand against the modules this kernel ships.
        matched=0
        for cand in "${AVAILABLE[@]}"; do
            # shellcheck disable=SC2053  # the pattern is intentional
            if [[ $cand == $req ]]; then
                resolve_one "$cand"; matched=1
            fi
        done
        ((matched)) || ABSENT+=("$req")
    else
        resolve_one "$req"
    fi
done

(( ${#CLOSURE[@]} > 0 )) || die "module closure is empty"
note "modular: ${#MODLIST[@]} modules, ${#CLOSURE[@]} files copied"
note "built in: ${BUILTINS[*]:-none}"
note "not in this kernel: ${ABSENT[*]:-none}"

# ---------------------------------------------------------------------
# 4. build the initramfs tree

say "[4/7] building the initramfs tree in $ROOT"

rm -rf "$ROOT"
mkdir -p "$ROOT"/{bin,dev,etc,images,lib,proc,root,run,sys,tmp}
# usr-merged layout: one /bin with every applet, reachable from the paths
# a shell script or the flasher may hardcode.
ln -s bin "$ROOT/sbin"
mkdir -p "$ROOT/usr"
ln -s ../bin "$ROOT/usr/bin"
ln -s ../bin "$ROOT/usr/sbin"

cp "$EXTRACT/boot/vmlinuz-$KVER" "$VMLINUZ"
chmod 0644 "$VMLINUZ"

# Only the closure, at the paths modprobe will look for.
for rel in "${CLOSURE[@]}"; do
    install -D -m 0644 "$EXTRACT/$rel" "$ROOT/$rel"
done
MODDIR_IN=$ROOT/lib/modules/$KVER
# modules.builtin lets modprobe/depmod tell "built in" from "missing".
install -m 0644 "$MODDIR/modules.builtin" "$MODDIR_IN/modules.builtin"
[[ -f $MODDIR/modules.builtin.modinfo ]] \
    && install -m 0644 "$MODDIR/modules.builtin.modinfo" "$MODDIR_IN/modules.builtin.modinfo"
# depmod warns about a missing modules.order; it only records link order,
# which does not matter for the subset (dependencies come from modules.dep).
: > "$MODDIR_IN/modules.order"
depmod -b "$ROOT" "$KVER"

# busybox modprobe has no zstd support, and there is no zstd in the
# initramfs: decompress every module, then depmod again so modules.dep
# names the .ko files that are actually there.
ZST=$(find "$MODDIR_IN" -name '*.ko.zst' | wc -l)
find "$MODDIR_IN" -name '*.ko.zst' -print0 | while IFS= read -r -d '' f; do
    zstd -d -q -f -o "${f%.zst}" "$f"
    rm -f "$f"
done
find "$MODDIR_IN" -name '*.ko.zst' | grep -q . && die "zstd modules left in the initramfs"
depmod -b "$ROOT" "$KVER"
# Text-only dependency files: busybox reads modules.dep/modules.alias and
# does not need (and may mis-handle) kmod's binary indexes.
rm -f "$MODDIR_IN"/*.bin
[[ -f $MODDIR_IN/modules.dep ]] || die "depmod did not write modules.dep"
grep -q '\.ko\.zst' "$MODDIR_IN/modules.dep" && die "modules.dep still names .ko.zst"

# busybox + applet symlinks (relative, so the initramfs is relocatable).
install -m 0755 "$EXTRACT/usr/bin/busybox" "$ROOT/bin/busybox"
"$ROOT/bin/busybox" --install -s "$ROOT/bin"
for l in "$ROOT"/bin/*; do
    [[ -L $l ]] && ln -sfn busybox "$l"
done
[[ -x $ROOT/bin/sh ]] || die "busybox --install did not create /bin/sh"
APPLETS=$("$ROOT/bin/busybox" --list | wc -l)

# Module lists for /init: what to load, and what the kernel already has.
printf '%s\n' "${MODLIST[@]}" > "$ROOT/etc/ucd-modules"
printf '%s\n' "${BUILTINS[@]}" > "$ROOT/etc/ucd-builtin"
printf 'kernel %s\nbuilt %s\n' "$KVER" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    > "$ROOT/etc/ucd-build"

cat > "$ROOT/init" <<'INIT_EOF'
#!/bin/sh
# /init -- minimal Ubuntu Core Desktop installer initramfs.
#
# No systemd, no udev: mount the pseudo filesystems, load the storage and
# input modules listed in /etc/ucd-modules with busybox modprobe, then run
# /flasher. A failing flasher, a missing payload, or the "rescue" kernel
# command line word drops to a busybox shell on the console.

PATH=/bin:/sbin:/usr/bin:/usr/sbin
export PATH
export TERM=linux
export HOME=/

# SERIAL_LOG is set below once /dev and /sys are up; say() checks it at
# call time so the first lines are still handled correctly.
say() { echo "init: $*"; if [ -n "${SERIAL_LOG:-}" ]; then echo "init: $*" >&3; fi; }
err() { echo "init: ERROR: $*"; if [ -n "${SERIAL_LOG:-}" ]; then echo "init: ERROR: $*" >&3; fi; }

mount -t proc     proc     /proc 2>/dev/null || err "cannot mount /proc"
mount -t sysfs    sysfs    /sys  2>/dev/null || err "cannot mount /sys"
if ! mount -t devtmpfs devtmpfs /dev 2>/dev/null; then
    err "devtmpfs unavailable; falling back to a static /dev"
    mount -t tmpfs dev /dev || err "cannot mount /dev"
    mdev -s 2>/dev/null || true
fi
mkdir -p /dev/pts /run /tmp
mount -t devpts devpts /dev/pts 2>/dev/null || true

# /dev/console is the LAST console= on the kernel command line, so the
# GRUB entries decide which screen owns it: tty0 for the VGA default
# entry, ttyS0 for the "Serial console" entry. Mirror this script's log
# to ttyS0 when it is not already the console, so a serial capture shows
# the boot either way.
SERIAL_LOG=""
if [ -c /dev/ttyS0 ]; then
    case "$(cat /sys/class/tty/console/active 2>/dev/null)" in
        *ttyS0) ;;
        *) exec 3>/dev/ttyS0 && SERIAL_LOG=1 ;;
    esac
fi

say "ucd flasher initramfs ($(tr '\n' ' ' < /etc/ucd-build 2>/dev/null | sed 's/ *$//'))"

# Secure Boot state for the log. Under UEFI the firmware exposes it as an
# efivar (4 attribute bytes, then the value); efivarfs is built into this
# kernel. Without UEFI firmware there is no /sys/firmware/efi, so nothing
# is printed.
if mount -t efivarfs efivarfs /sys/firmware/efi/efivars 2>/dev/null; then
    for v in /sys/firmware/efi/efivars/SecureBoot-*; do
        [ -e "$v" ] || continue
        # 4 bytes of attributes, then the value (busybox od has no -j).
        say "secure boot: $(dd if="$v" bs=1 skip=4 count=1 2>/dev/null | od -An -tu1 | tr -d ' ') (1 = on)"
    done
fi

CMDLINE=$(cat /proc/cmdline 2>/dev/null)
say "cmdline: ${CMDLINE:-<none>}"

MODULES=$(cat /etc/ucd-modules 2>/dev/null)
BUILTIN=$(cat /etc/ucd-builtin 2>/dev/null)

ok=0
bad=0
for m in $MODULES; do
    if modprobe "$m" 2>/dev/null; then
        say "  modprobe $m: ok"
        ok=$((ok + 1))
    else
        err "  modprobe $m: FAILED"
        bad=$((bad + 1))
    fi
done
say "modules: $ok loaded, $bad failed, $(echo $BUILTIN | wc -w) built in: $(echo $BUILTIN)"

sleep 1
say "block devices:"
for d in /dev/vd* /dev/sd* /dev/nvme*n1; do
    [ -e "$d" ] && say "  $d"
done

case " $CMDLINE " in
    *" rescue "*|*" single "*)
        say "rescue requested on the kernel command line" ;;
    *)
        if [ -x /flasher ]; then
            say "running /flasher"
            /flasher
            rc=$?
            say "/flasher exited with status $rc"
            [ "$rc" -eq 0 ] || err "the flasher failed; see its output above"
        else
            err "no /flasher payload in this initramfs"
        fi ;;
esac

echo "init: UCD-D1-SHELL"
say "dropping to a shell; 'poweroff -f' stops the machine"
while :; do
    # setsid + cttyhack give the shell a controlling terminal (no
    # "can't access tty; job control turned off"), and keep init off the
    # shell's process slot so a crash is not a kernel panic.
    setsid cttyhack /bin/sh -i
    say "shell exited with status $?; starting another"
    sleep 1
done
INIT_EOF
chmod 0755 "$ROOT/init"

if build_payload; then
    install -m 0755 "$OUT/flasher" "$ROOT/flasher"
    note "flasher: $(stat -c %s "$OUT/flasher") bytes, sha256 $(sha256sum < "$OUT/flasher" | cut -d' ' -f1)"
elif [[ $ALLOW_PLACEHOLDER == 1 ]]; then
    install_placeholder
else
    die "cannot build installer/flasher/cmd/flasher: refusing to build a medium" \
        "with a placeholder payload (use --allow-placeholder for a boot-path-only build)"
fi

# Module manifest for the build log / D2.
{
    printf '# requested -> copied (relative to the initramfs root)\n'
    for rel in "${CLOSURE[@]}"; do printf '%s\n' "$rel"; done
    printf '\n# modular, loaded by /init\n'
    printf '%s\n' "${MODLIST[@]}"
    printf '\n# built into %s\n' "$KVER"
    printf '%s\n' "${BUILTINS[@]}"
} > "$OUT/modules.txt"

# ---------------------------------------------------------------------
# 5. initramfs

say "[5/7] packing the initramfs"

(cd "$ROOT" && find . -print0 | sort -z \
    | cpio --null -o -H newc --owner=0:0 -R 0:0 2>/dev/null) \
    | gzip -9n > "$INITRD.tmp"
mv "$INITRD.tmp" "$INITRD"

# Prove the archive really carries the payload we just built (or the
# placeholder): read /flasher back out of the initramfs and compare it
# with the file in the tree. A stale initramfs would boot an old binary.
PAYLOAD_BYTES=$(stat -c %s "$ROOT/flasher")
PAYLOAD_SHA=$(sha256sum < "$ROOT/flasher" | cut -d' ' -f1)
PACKED_SHA=$(zcat "$INITRD" | cpio -i --to-stdout flasher 2>/dev/null \
    | sha256sum | cut -d' ' -f1)
[[ $PACKED_SHA == "$PAYLOAD_SHA" ]] \
    || die "the initramfs does not carry the payload in $ROOT (stale archive)"
if [[ $(head -c4 "$ROOT/flasher" | od -An -tx1 | tr -d ' \n') == 7f454c46 ]]; then
    PAYLOAD_KIND="ELF binary"
else
    PAYLOAD_KIND="placeholder"
    note "WARNING: the initramfs carries a placeholder payload (--allow-placeholder)"
fi
note "payload: /flasher $PAYLOAD_BYTES bytes, sha256 $PAYLOAD_SHA ($PAYLOAD_KIND)"

MOD_FILES=$(find "$MODDIR_IN" -name '*.ko' | wc -l)
say "size budget"
note "$(printf '%-10s %8s  %s' kernel "$(du -h "$VMLINUZ" | cut -f1)" "vmlinuz-$KVER")"
note "$(printf '%-10s %8s  %s' modules "$(du -sh "$MODDIR_IN" | cut -f1)" "$MOD_FILES modules, $ZST were .ko.zst")"
note "$(printf '%-10s %8s  %s' busybox "$(du -h "$ROOT/bin/busybox" | cut -f1)" "$APPLETS applets")"
note "$(printf '%-10s %8s  %s' rootfs "$(du -sh "$ROOT" | cut -f1)" "uncompressed tree")"
note "$(printf '%-10s %8s  %s' initramfs "$(du -h "$INITRD" | cut -f1)" "$(stat -c %s "$INITRD") bytes, cpio newc + gzip")"

printf '%s\n' "$KVER" > "$OUT/kernel-version"

fi   # MODE != iso && MODE != test

if [[ $MODE == test ]]; then
    [[ -f $ISO_OUT ]] || die "--test-only needs an ISO at $ISO_OUT"
    say "testing the existing ISO: $ISO_OUT"
    note "$(stat -c %s "$ISO_OUT") bytes, built $(date -r "$ISO_OUT" '+%Y-%m-%d %H:%M')"
fi

if [[ $MODE == iso ]]; then
    KVER=$(cat "$OUT/kernel-version" 2>/dev/null || true)
    [[ -n $KVER ]] || die "--iso-only needs $OUT/kernel-version (run without --iso-only first)"
    [[ -f $INITRD && -f $VMLINUZ ]] \
        || die "--iso-only needs $INITRD and $VMLINUZ (run without --iso-only first)"
    say "reusing the initramfs from $(date -r "$INITRD" '+%Y-%m-%d %H:%M')"
    note "$INITRD ($(stat -c %s "$INITRD") bytes), kernel $KVER"
    # The ISO gate compares the initramfs' /flasher with the binary this
    # run builds, so build it here too (a couple of seconds). A failure is
    # only tolerated with --allow-placeholder.
    if ! build_payload && [[ $ALLOW_PLACEHOLDER == 0 ]]; then
        die "cannot build installer/flasher/cmd/flasher: the ISO payload cannot be verified"
    fi
fi

# ---------------------------------------------------------------------
# 6. ISO assembly

pick() {  # pick FILE... -> first existing file
    local f
    for f in "$@"; do [[ -f $f ]] && { printf '%s\n' "$f"; return 0; }; done
    return 1
}

iso_stale() {  # rebuild the ISO when any input is newer than it
    [[ -f $ISO_OUT ]] || return 0
    [[ $VMLINUZ -nt $ISO_OUT ]] && return 0
    [[ $INITRD -nt $ISO_OUT ]] && return 0
    [[ $IMG_SRC -nt $ISO_OUT ]] && return 0
    [[ $BMAP_SRC -nt $ISO_OUT ]] && return 0
    [[ $IMG_IN -nt $ISO_OUT ]] && return 0
    [[ $HERE/build-flasher.sh -nt $ISO_OUT ]] && return 0
    [[ $REPO/installer/legacy-bios/mbr.s -nt $ISO_OUT ]] && return 0
    [[ $REPO/installer/legacy-bios/mbr.ld -nt $ISO_OUT ]] && return 0
    return 1
}

prepare_image() {  # prepare_image: uncompressed pc.img -> cached pc.img.zst
    if [[ $IMG_IN == *.zst ]]; then
        return 0      # an already compressed pair is used as given
    fi
    if [[ ! -f $IMG_IN && -f $IMG_SRC && -f $BMAP_SRC ]]; then
        # The uncompressed image was cleaned up after the cache was made.
        note "no $IMG_IN; reusing the cached $(basename "$IMG_SRC")"
        return 0
    fi
    [[ -f $IMG_IN ]] || die "no image at $IMG_IN" \
        "(build one with ./build.sh --minimal --bmap, or set UCD_FLASHER_IMAGE)"
    local bmap=$IMG_IN.bmap
    [[ -f $bmap ]] || die "no block map at $bmap" \
        "(build the image with ./build.sh --minimal --bmap)"
    [[ ! $bmap -ot $IMG_IN ]] \
        || die "$bmap is older than $IMG_IN: rebuild with --bmap or delete it"

    # The cache is only valid for the image (and bmap) it was made from.
    # Written to .tmp names and renamed, key last, so an interrupted run
    # cannot leave a truncated pair that a later run trusts.
    local key
    key="$(stat -L -c '%n %d:%i %s %y' "$IMG_IN") | $(sha256sum < "$bmap")"
    if [[ -f $IMG_CACHE/pc.img.key && "$(cat "$IMG_CACHE/pc.img.key")" == "$key" \
          && -f $IMG_SRC && -f $BMAP_SRC ]]; then
        note "image unchanged, reusing $(basename "$IMG_SRC")"
        return 0
    fi

    command -v zstd >/dev/null || die "missing tool: zstd (apt install zstd)"
    mkdir -p "$IMG_CACHE"
    # Every output dir shares this cache, so it gets its own lock.
    exec 7> "$IMG_CACHE/.lock"
    flock -n 7 || die "another build is writing $IMG_CACHE"
    say "[6/7] compressing $IMG_IN (zstd -1) into $IMG_CACHE"
    rm -f "$IMG_CACHE/pc.img.key" "$IMG_CACHE"/pc.img.zst.tmp \
        "$IMG_CACHE"/pc.img.zst.bmap.tmp
    cp "$bmap" "$IMG_CACHE/pc.img.zst.bmap.tmp"
    zstd -1 -q -f -c "$IMG_IN" > "$IMG_CACHE/pc.img.zst.tmp"
    mv "$IMG_CACHE/pc.img.zst.bmap.tmp" "$BMAP_SRC"
    mv "$IMG_CACHE/pc.img.zst.tmp" "$IMG_SRC"
    printf '%s\n' "$key" > "$IMG_CACHE/pc.img.key"
    note "$(basename "$IMG_SRC"): $(stat -c %s "$IMG_SRC") bytes, $(basename "$BMAP_SRC"): $(stat -c %s "$BMAP_SRC") bytes"
}

payload_gate() {  # payload_gate: refuse to ship anything but this run's ELF
    local packed=$OUT/flasher.packed magic built_sha packed_sha
    rm -f "$packed"
    zcat "$INITRD" | cpio -i --to-stdout flasher > "$packed" 2>/dev/null || true
    [[ -s $packed ]] || die "$INITRD has no /flasher payload"
    magic=$(head -c4 "$packed" | od -An -tx1 | tr -d ' \n')
    if [[ $magic != 7f454c46 ]]; then
        rm -f "$packed"
        if [[ $ALLOW_PLACEHOLDER == 1 ]]; then
            note "WARNING: --allow-placeholder: $INITRD carries a placeholder, not an ELF"
            return 0
        fi
        die "$INITRD carries a placeholder payload, not an ELF binary:" \
            "build the Go flasher, or pass --allow-placeholder for a dev build"
    fi
    [[ -f $OUT/flasher ]] || die "no freshly built flasher at $OUT/flasher"
    built_sha=$(sha256sum < "$OUT/flasher" | cut -d' ' -f1)
    packed_sha=$(sha256sum < "$packed" | cut -d' ' -f1)
    rm -f "$packed"
    [[ $packed_sha == "$built_sha" ]] \
        || die "the initramfs /flasher ($packed_sha) is not the binary built in" \
            "this run ($built_sha): rebuild the initramfs (drop --iso-only)"
    note "payload gate: initramfs /flasher is this run's ELF, sha256 $built_sha"
}

build_bios_stub() {  # build_bios_stub: assemble the Legacy BIOS refusal stub
    local src=$REPO/installer/legacy-bios
    local obj=$OUT/bios-stub.o code=$OUT/bios-stub.bin img=$OUT/bios-stub.img
    local code_size
    gcc -Wall -O0 -c -m16 "$src/mbr.s" -o "$obj" \
        || die "cannot assemble the BIOS refusal stub"
    ld -melf_i386 -T "$src/mbr.ld" "$obj" -o "$code" \
        || die "cannot link the BIOS refusal stub"
    code_size=$(stat -c %s "$code")
    # El Torito no-emulation loads -boot-load-size 4 sectors (2048 bytes)
    # at 0x7C00; pad the image so the load is fully defined.
    dd if=/dev/zero of="$img" bs=2048 count=1 status=none
    dd if="$code" of="$img" conv=notrunc status=none
    rm -f "$obj"
    note "BIOS refusal stub: $img (2048-byte El Torito image, $code_size bytes of MBR code)"
}

build_iso() {
    # The medium must not ship a placeholder or an older binary than the
    # tree this run built. This runs first: it is the cheapest check and
    # the one that must never be skipped.
    payload_gate

    prepare_image
    [[ -f $IMG_SRC ]] || die "no image at $IMG_SRC"
    [[ -f $BMAP_SRC ]] || die "no block map at $BMAP_SRC"

    say "[6/7] verifying the payload image against its block map"
    # Runs the exact writer the installer uses (map checksum, every range
    # checksum, stream length): a stale or damaged cache fails here rather
    # than on the user's disk.
    python3 "$REPO/installer/bmap_verify.py" --verify "$IMG_SRC" "$BMAP_SRC" dd-zst \
        || die "the cached image and bmap do not match; refusing to build an ISO"
    note "$(basename "$IMG_SRC"): $(stat -c %s "$IMG_SRC") bytes, verified"

    build_bios_stub

    say "[6/7] staging the ISO tree in $ISO_TREE"
    rm -rf "$ISO_TREE"
    mkdir -p "$ISO_TREE"/boot/grub "$ISO_TREE"/images
    cp "$VMLINUZ" "$ISO_TREE/boot/vmlinuz"
    cp "$INITRD" "$ISO_TREE/boot/initrd.img"
    # Legacy BIOS has no boot path: this is a refusal stub that prints a
    # message and halts (used as both the El Torito BIOS entry and the
    # isohybrid MBR code below).
    cp "$OUT/bios-stub.img" "$ISO_TREE/boot/bios-stub.img"

    # /dev/console is the LAST console= on the command line, which is the
    # opposite of what the order looks like: the default entry below lists
    # ttyS0 first and tty0 last, so /dev/console (and therefore the
    # flasher TUI, which writes to its stdout) is the VGA screen, while
    # the kernel still copies every message to the serial line. The
    # "Serial console" entry swaps the order for headless machines, where
    # /dev/console and the TUI must be ttyS0. /init mirrors its own log
    # lines to ttyS0 whenever ttyS0 is not the console, so a serial
    # capture shows the boot on either entry.
    cat > "$ISO_TREE/boot/grub/grub.cfg" <<'GRUB_EOF'
search --no-floppy --label UCD-INSTALL --set=root

set default=0
set timeout=5

menuentry --hotkey=i "Install Ubuntu Core Desktop" {
	linux /boot/vmlinuz console=ttyS0,115200 console=tty0
	initrd /boot/initrd.img
}

menuentry --hotkey=s "Serial console" {
	linux /boot/vmlinuz console=tty0 console=ttyS0,115200
	initrd /boot/initrd.img
}

menuentry --hotkey=r "Rescue shell" {
	linux /boot/vmlinuz console=ttyS0,115200 console=tty0 rescue
	initrd /boot/initrd.img
}
GRUB_EOF

    # The payload. A hardlink shares the cache's blocks (the ISO embeds its
    # own copy either way); a copy is only needed across filesystems.
    ln -f "$IMG_SRC" "$ISO_TREE/images/pc.img.zst" 2>/dev/null \
        || cp "$IMG_SRC" "$ISO_TREE/images/pc.img.zst"
    ln -f "$BMAP_SRC" "$ISO_TREE/images/pc.img.bmap" 2>/dev/null \
        || cp "$BMAP_SRC" "$ISO_TREE/images/pc.img.bmap"
    # Standard sha256sum format, names relative to /images: the flasher
    # verifies the compressed image before it touches a target.
    ( cd "$ISO_TREE/images" && sha256sum pc.img.zst pc.img.bmap > SHA256SUMS )
    note "images/SHA256SUMS: $(tr '\n' ' ' < "$ISO_TREE/images/SHA256SUMS")"

    say "[6/7] building the EFI system image"
    local shim grub_efi mmx efi_img stub
    # shim-signed 1.59 ships the Microsoft-signed shim under .signed.latest
    # (and no plain .signed name); plain shimx64.efi is the same binary.
    shim=$(pick "$EXTRACT/usr/lib/shim/shimx64.efi.signed" \
                "$EXTRACT/usr/lib/shim/shimx64.efi.signed.latest" \
                "$EXTRACT/usr/lib/shim/shimx64.efi") \
        || die "no shim binary in shim-signed"
    grub_efi=$(pick "$EXTRACT/usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed") \
        || die "no grubx64.efi.signed in grub-efi-amd64-signed"
    mmx=$(pick "$EXTRACT/usr/lib/shim/mmx64.efi") || true
    # An unsigned chain cannot boot with Secure Boot on. sbverify is a
    # required tool in ISO mode (checked at startup), so this always runs.
    sbverify --list "$shim" >/dev/null 2>&1 || die "$shim is not signed"
    sbverify --list "$grub_efi" >/dev/null 2>&1 || die "$grub_efi is not signed"
    note "shim and grubx64 signatures verified with sbverify"
    note "shim: $(basename "$shim") ($(stat -c %s "$shim") bytes)"

    # grubx64.efi.signed has prefix /EFI/ubuntu, so it loads the stub from
    # the ESP; the stub finds the ISO volume by label and hands over to the
    # real menu.
    stub=$OUT/efi-grub.cfg
    cat > "$stub" <<'STUB_EOF'
# Second stage of the UEFI chain: shim -> EFI/BOOT/grubx64.efi (prefix
# /EFI/ubuntu) -> this file. Find the medium by its ISO9660 label and load
# the menu on the ISO.
search --no-floppy --label UCD-INSTALL --set=root
configfile /boot/grub/grub.cfg
STUB_EOF

    efi_img=$ISO_TREE/efi.img
    # 8 MiB FAT16 with 512-byte clusters: FAT16 needs >= 4085 clusters, so
    # the default 4 KiB clusters would make an 8 MiB image "too small".
    mkfs.vfat -C -F 16 -s 1 -n UCD-EFI "$efi_img" 8192 >/dev/null
    mmd -i "$efi_img" ::/EFI ::/EFI/BOOT ::/EFI/ubuntu
    mcopy -i "$efi_img" -m "$shim" ::/EFI/BOOT/BOOTX64.EFI
    mcopy -i "$efi_img" -m "$grub_efi" ::/EFI/BOOT/grubx64.efi
    [[ -n $mmx ]] && mcopy -i "$efi_img" -m "$mmx" ::/EFI/BOOT/mmx64.efi
    mcopy -i "$efi_img" -m "$stub" ::/EFI/ubuntu/grub.cfg
    note "efi.img: $(stat -c %s "$efi_img") bytes, FAT16"

    # The same tree in the ISO filesystem as well: a Windows user who
    # extracts the ISO onto a FAT stick gets a bootable \EFI\BOOT, and
    # xorriso stops warning that /EFI/BOOT is missing from the image.
    # (The UEFI El Torito image above is what boots on this medium.)
    mkdir -p "$ISO_TREE/EFI/BOOT" "$ISO_TREE/EFI/ubuntu"
    cp "$shim" "$ISO_TREE/EFI/BOOT/BOOTX64.EFI"
    cp "$grub_efi" "$ISO_TREE/EFI/BOOT/grubx64.efi"
    [[ -n $mmx ]] && cp "$mmx" "$ISO_TREE/EFI/BOOT/mmx64.efi"
    cp "$stub" "$ISO_TREE/EFI/ubuntu/grub.cfg"

    say "[6/7] assembling $ISO_NAME.iso"
    # UEFI: efi.img is the EFI El Torito boot image and -isohybrid-gpt-basdat
    # makes a dd'd stick's ESP bootable. Legacy BIOS: the catalog's BIOS
    # entry and the isohybrid MBR code are the refusal stub (4-sector
    # no-emulation load), not a boot path.
    xorriso -as mkisofs \
        -volid "$ISO_LABEL" \
        -J -joliet-long -r \
        -isohybrid-mbr "$OUT/bios-stub.bin" \
        -b boot/bios-stub.img \
        -no-emul-boot -boot-load-size 4 \
        -eltorito-alt-boot -e efi.img -no-emul-boot \
        -isohybrid-gpt-basdat \
        -o "$ISO_OUT.tmp" "$ISO_TREE"
    mv "$ISO_OUT.tmp" "$ISO_OUT"
    ( cd "$(dirname "$ISO_OUT")" && sha256sum "$ISO_NAME.iso" > "$ISO_NAME.iso.SHA256SUMS" )

    say "ISO layout"
    LAYOUT=$(xorriso -indev "$ISO_OUT" -find / -type f -exec lsdl 2>/dev/null)
    printf '%s\n' "$LAYOUT" | sed 's/^/    /'

    say "El Torito report"
    xorriso -indev "$ISO_OUT" -report_el_torito plain 2>/dev/null | sed 's/^/    /'
    xorriso -indev "$ISO_OUT" -report_system_area plain 2>/dev/null \
        | grep -E 'MBR|GPT|Partition' | sed 's/^/    /' || true

    say "size budget"
    note "$(printf '%-10s %8s  %s' kernel "$(du -h "$VMLINUZ" | cut -f1)" "vmlinuz-$KVER")"
    note "$(printf '%-10s %8s  %s' initramfs "$(du -h "$INITRD" | cut -f1)" "$(stat -c %s "$INITRD") bytes")"
    note "$(printf '%-10s %8s  %s' image "$(du -h "$IMG_SRC" | cut -f1)" "$(basename "$IMG_SRC") + bmap")"
    note "$(printf '%-10s %8s  %s' ISO "$(du -h "$ISO_OUT" | cut -f1)" "$(stat -c %s "$ISO_OUT") bytes, label $ISO_LABEL")"
}

# ---------------------------------------------------------------------
# 7. QEMU tests

# D1: boot the kernel + initramfs directly (fast, no ISO).

qemu_d1() {  # qemu_d1 MODE "EXTRA-CMDLINE" LOGFILE EXPECT(real|placeholder)
    local mode=$1 extra=$2 logfile=$3 expect=$4
    python3 - "$VMLINUZ" "$INITRD" "$work" "$logfile" "$mode" "$extra" "$expect" <<'PYEOF'
import os, select, subprocess, sys, time

kernel, initrd, work, logpath, mode, extra, expect = sys.argv[1:8]
machine = "q35,accel=kvm" if os.access("/dev/kvm", os.W_OK) else "q35"
cmd = [
    "qemu-system-x86_64", "-machine", machine, "-m", "2G",
    "-display", "none", "-serial", "stdio",
    "-monitor", f"unix:{work}/monitor-{mode}.sock,server=on,wait=off",
    "-no-reboot", "-kernel", kernel, "-initrd", initrd,
    "-append", f"console=ttyS0,115200n8 panic=5 loglevel=7 {extra}".strip(),
    "-nic", "none",
    "-drive", f"if=none,id=vda,file={work}/vda.qcow2,format=qcow2,cache=unsafe",
    "-device", "virtio-blk-pci,drive=vda",
    "-drive", f"if=none,id=sda,file={work}/sda.qcow2,format=qcow2,cache=unsafe",
    "-device", "ide-hd,drive=sda,bus=ide.0",
]

log = open(logpath, "wb")
proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                        stderr=subprocess.STDOUT, bufsize=0)
fd = proc.stdout.fileno()
os.set_blocking(fd, False)
buf = bytearray()
state = {"keys": False, "cmds": False, "done": False}

TUI = (b"Select the disk to install Ubuntu Core Desktop on",
       b"Searching for the installation medium")

def pump(seconds):
    end = time.time() + seconds
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.2)
        if not r:
            if proc.poll() is not None:
                return False
            continue
        try:
            chunk = os.read(fd, 65536)
        except BlockingIOError:
            continue
        if not chunk:
            return False
        log.write(chunk); log.flush()
        buf.extend(chunk)
    return True

def send_raw(data):
    try:
        proc.stdin.write(data)
        proc.stdin.flush()
    except (BrokenPipeError, ValueError):
        pass

def send(line):
    send_raw((line + "\n").encode())

boot_deadline = time.time() + 120
while time.time() < boot_deadline:
    if not pump(1):
        break
    if not state["keys"]:
        # With the real payload the TUI owns the console and never returns
        # by itself: abort it with Ctrl-C (ActionAbort) so /init drops to a
        # shell. The rescue boot and a placeholder payload go straight to
        # the shell, so there is nothing to abort there.
        if mode == "normal" and expect == "real" and any(t in buf for t in TUI):
            time.sleep(0.5)
            send_raw(b"\x03")
            state["keys"] = True
        elif b"UCD-D1-SHELL" in buf:
            state["keys"] = True
    if state["keys"] and not state["cmds"] and b"UCD-D1-SHELL" in buf:
        time.sleep(0.5)
        for line in ("echo SHELL-OK",
                     "ls -l /dev/vda /dev/sda",
                     "cat /proc/partitions",
                     "cat /etc/ucd-modules",
                     "echo SELFTEST-DONE"):
            send(line)
        state["cmds"] = True
    if state["cmds"] and not state["done"] and buf.count(b"SELFTEST-DONE") >= 2:
        state["done"] = True
        send("poweroff -f")
        break

end = time.time() + 30
while time.time() < end and proc.poll() is None:
    if not pump(1):
        break
if proc.poll() is None:
    proc.terminate()
    try:
        proc.wait(10)
    except subprocess.TimeoutExpired:
        proc.kill(); proc.wait()
log.close()

text = bytes(buf)
if mode == "rescue":
    checks = [
        ("init ran", b"ucd flasher initramfs" in text),
        ("rescue honoured", b"init: rescue requested" in text),
        ("module list loaded", b"init: modules: " in text),
        ("/dev/vda present", b"/dev/vda" in text),
        ("/dev/sda present", b"/dev/sda" in text),
        ("shell works", b"SHELL-OK" in text),
        ("flasher not started", b"init: running /flasher" not in text),
    ]
else:
    checks = [
        ("init ran", b"ucd flasher initramfs" in text),
        ("module list loaded", b"init: modules: " in text),
        ("no module failed", b"0 failed" in text),
        ("/dev/vda present", b"/dev/vda" in text),
        ("/dev/sda present", b"/dev/sda" in text),
        ("flasher started", b"init: running /flasher" in text),
    ]
    if expect == "real":
        checks += [
            ("real payload, no placeholder", b"placeholder payload" not in text),
            ("TUI appeared", any(t in text for t in TUI)),
            ("TUI aborted", b"flasher: installation cancelled" in text),
        ]
    else:
        checks += [("placeholder payload ran", b"placeholder payload" in text)]
    checks += [
        ("reached the shell", b"UCD-D1-SHELL" in text),
        ("shell works", b"SHELL-OK" in text),
    ]
print(f"\n--- D1 checks ({mode}, {expect} payload) ---")
ok = True
for name, passed in checks:
    print(f"  {'ok  ' if passed else 'FAIL'} {name}")
    ok = ok and passed
sys.exit(0 if ok else 1)
PYEOF
}

run_qemu_test() {
    local scratch=${SCRATCH:-}
    if [[ -z $scratch || ! -d $scratch ]]; then
        die "SCRATCH is not set: the test VM's qcow2 disks must live in RAM"
    fi
    work=$scratch/flasher-d1
    rm -rf "$work"
    mkdir -p "$work"
    qemu-img create -q -f qcow2 "$work/vda.qcow2" 64M
    qemu-img create -q -f qcow2 "$work/sda.qcow2" 64M

    say "[7/7] QEMU D1 test: q35, virtio + AHCI disks, serial console, no NIC"
    note "serial logs: $OUT/serial.log, $OUT/serial-rescue.log"

    local expect=real
    if [[ $(head -c4 "$ROOT/flasher" | od -An -tx1 | tr -d ' \n') != 7f454c46 ]]; then
        expect=placeholder
        note "WARNING: the initramfs carries a placeholder payload (--allow-placeholder)"
    fi

    qemu_d1 normal "" "$OUT/serial.log" "$expect" \
        || { tail -n 20 "$OUT/serial.log"; die "QEMU D1 boot failed (serial log: $OUT/serial.log)"; }
    qemu_d1 rescue rescue "$OUT/serial-rescue.log" "$expect" \
        || { tail -n 20 "$OUT/serial-rescue.log"; die "QEMU D1 rescue boot failed (serial log: $OUT/serial-rescue.log)"; }

    say "serial log evidence (normal boot)"
    grep -E 'init: (cmdline|modules:|  modprobe |  /dev/|running /flasher|/flasher exited|UCD-D1-SHELL|dropping)|^SHELL-OK|^ *[0-9]+ +0 +[0-9]+ (vd|sd)|^brw' \
        "$OUT/serial.log" | sed -e 's/^/    /' -e '1,30!d'
    say "serial log evidence (rescue boot)"
    grep -E 'init: (cmdline|modules:|rescue|UCD-D1-SHELL|dropping)|^SHELL-OK' \
        "$OUT/serial-rescue.log" | sed 's/^/    /'
    rm -rf "$work"
}

# D2: boot the ISO itself.
#
# Every test starts a fresh VM, drives the GRUB menu with monitor
# "sendkey" (the firmware mirrors the EFI console to the serial line, so
# the menu is visible in serial.log), reads the guest console from the
# serial log or a screendump, and quits over the monitor. All VM state
# lives in $SCRATCH and is removed again.

mon() {  # mon SOCKET COMMAND  (HMP over the monitor unix socket)
    printf '%s\n' "$2" | socat - "UNIX-CONNECT:$1" >/dev/null 2>&1 || true
}

stop_vm() {  # stop_vm SOCKET PID: quit over the monitor, then wait/kill ours
    mon "$1" quit
    local i=0
    while kill -0 "$2" 2>/dev/null && ((i < 50)); do sleep 0.2; i=$((i + 1)); done
    kill -0 "$2" 2>/dev/null && kill "$2" 2>/dev/null
    wait "$2" 2>/dev/null || true
}

wait_socket() {  # wait_socket PATH [TIMEOUT_S]
    local s=$1 t=${2:-20} i=0
    while ((i < t * 10)); do
        [[ -S $s ]] && return 0
        sleep 0.1; i=$((i + 1))
    done
    return 1
}

wait_serial() {  # wait_serial FILE PATTERN TIMEOUT_S
    local f=$1 pat=$2 t=$3 i=0
    while ((i < t * 4)); do
        grep -qE "$pat" "$f" 2>/dev/null && return 0
        sleep 0.25; i=$((i + 1))
    done
    return 1
}

screendump() {  # screendump SOCKET PNG
    rm -f "$2"
    mon "$1" "screendump $2 -f png"
    local i=0
    while ((i < 20)); do
        [[ -s $2 ]] && return 0
        sleep 0.1; i=$((i + 1))
    done
    die "no screendump at $2"
}

screendump_tui() {  # screendump_tui SOCKET PNG: retry past the redraw's clear
    # The TUI redraws five times a second by clearing the screen and
    # writing the frame. On an emulated VGA console the writes can be slow
    # enough that a single screendump lands on the blank clear, so sample a
    # few times and keep the largest frame (a drawn frame compresses to
    # several KB, a blank one to under 1 KB).
    local sock=$1 out=$2 tmp=$2.tmp best=0 size i
    rm -f "$out" "$tmp"
    for ((i = 0; i < 12; i++)); do
        mon "$sock" "screendump $tmp -f png"
        local n=0
        while ((n < 20)) && [[ ! -s $tmp ]]; do sleep 0.1; n=$((n + 1)); done
        size=$(stat -c %s "$tmp" 2>/dev/null || echo 0)
        if ((size > best)); then
            best=$size
            mv -f "$tmp" "$out"
        fi
        rm -f "$tmp"
        ((best > 4000)) && break
        sleep 0.2
    done
    [[ -s $out ]] || die "no screendump at $out"
    note "screendump: $out ($best bytes)"
}

# Differing pixels between two screendumps, via PIL (empty if PIL is not
# installed, in which case the caller only warns). Used to prove the
# flasher actually took the VGA screen over instead of the kernel console
# still being frozen there.
png_diff() {
    python3 - "$1" "$2" <<'PYEOF'
import sys
import warnings
warnings.simplefilter("ignore")
try:
    from PIL import Image, ImageChops
except ImportError:
    print("")
    sys.exit(0)
try:
    a = Image.open(sys.argv[1]).convert("RGB")
    b = Image.open(sys.argv[2]).convert("RGB")
except Exception:
    print("unreadable")
    sys.exit(0)
if a.size != b.size:
    print("resized")
    sys.exit(0)
d = ImageChops.difference(a, b)
print(sum(1 for px in d.getdata() if px != (0, 0, 0)))
PYEOF
}

# The current VM, so the test bodies stay short.
VM_LABEL=""; VM_DIR=""; VM_PID=""; VM_SOCK=""; VM_SERIAL=""

vm_start_uefi() {  # vm_start_uefi LABEL SECURE_BOOT(0|1)
    VM_LABEL=$1
    VM_DIR=$SCRATCH/d2-vm-$1
    rm -rf "$VM_DIR"
    SECURE_BOOT=$2 QEMU_DISPLAY=none QEMU_DIR="$VM_DIR" \
        "$REPO/installer/test/qemu-boot.sh" "$ISO_OUT" 64G \
        > "$OUT/qemu-$1.log" 2>&1 &
    VM_PID=$!
    VM_SOCK=$VM_DIR/monitor.sock
    VM_SERIAL=$VM_DIR/serial.log
    wait_socket "$VM_SOCK" || { kill "$VM_PID" 2>/dev/null; die "$VM_LABEL: no monitor socket"; }
}

vm_start_usb() {  # vm_start_usb LABEL [bios]: the ISO attached as a USB hard disk
    local firmware=${2:-uefi} fw=(-bios /usr/share/ovmf/OVMF.fd)
    [[ $firmware == bios ]] && fw=()
    VM_LABEL=$1
    VM_DIR=$SCRATCH/d2-vm-$1
    rm -rf "$VM_DIR"
    mkdir -p "$VM_DIR"
    qemu-img create -q -f qcow2 "$VM_DIR/target.qcow2" 64G
    local accel=()
    [[ -w /dev/kvm ]] && accel=(-enable-kvm -cpu host)
    qemu-system-x86_64 "${accel[@]}" -machine q35 -m 2048 \
        "${fw[@]}" -display none -vga std \
        -device qemu-xhci,id=xhci \
        -drive file="$ISO_OUT",if=none,id=usbstick,format=raw,readonly=on \
        -device usb-storage,drive=usbstick,bus=xhci.0,bootindex=0 \
        -drive if=none,id=target,file="$VM_DIR/target.qcow2",format=qcow2,cache=unsafe \
        -device virtio-blk-pci,drive=target,bootindex=1 \
        -no-reboot \
        -serial file:"$VM_DIR/serial.log" \
        -monitor unix:"$VM_DIR/monitor.sock",server,nowait \
        > "$OUT/qemu-$1.log" 2>&1 &
    VM_PID=$!
    VM_SOCK=$VM_DIR/monitor.sock
    VM_SERIAL=$VM_DIR/serial.log
    wait_socket "$VM_SOCK" || { kill "$VM_PID" 2>/dev/null; die "$VM_LABEL: no monitor socket"; }
}

vm_start_bios() {  # vm_start_bios LABEL: SeaBIOS, optical, no UEFI
    VM_LABEL=$1
    VM_DIR=$SCRATCH/d2-vm-$1
    rm -rf "$VM_DIR"
    mkdir -p "$VM_DIR"
    qemu-img create -q -f qcow2 "$VM_DIR/target.qcow2" 64G
    local accel=()
    [[ -w /dev/kvm ]] && accel=(-enable-kvm -cpu host)
    qemu-system-x86_64 "${accel[@]}" -machine q35 -m 2048 \
        -display none -vga std \
        -drive file="$ISO_OUT",media=cdrom,format=raw,readonly=on \
        -drive if=none,id=target,file="$VM_DIR/target.qcow2",format=qcow2,cache=unsafe \
        -device virtio-blk-pci,drive=target \
        -boot order=d -no-reboot \
        -serial file:"$VM_DIR/serial.log" \
        -monitor unix:"$VM_DIR/monitor.sock",server,nowait \
        > "$OUT/qemu-$1.log" 2>&1 &
    VM_PID=$!
    VM_SOCK=$VM_DIR/monitor.sock
    VM_SERIAL=$VM_DIR/serial.log
    wait_socket "$VM_SOCK" || { kill "$VM_PID" 2>/dev/null; die "$VM_LABEL: no monitor socket"; }
}

vm_stop() {  # vm_stop: save the serial log, quit the VM, drop its state dir
    cp -f "$VM_SERIAL" "$OUT/serial-$VM_LABEL.log" 2>/dev/null || true
    stop_vm "$VM_SOCK" "$VM_PID"
    rm -rf "$VM_DIR"
    VM_SERIAL=$OUT/serial-$VM_LABEL.log
}

vm_fail() {  # vm_fail MESSAGE: keep the log, print its tail, give up
    vm_stop
    tail -n 15 "$VM_SERIAL" 2>/dev/null | sed 's/^/    /'
    die "$VM_LABEL: $*"
}

grub_boot() {  # grub_boot MENU_WAIT_S [HOTKEY]
    local t=$1 key=${2:-}
    if ((t > 0)) && wait_serial "$VM_SERIAL" 'GNU GRUB' "$t"; then
        sleep 1
    else
        sleep 4     # menu did not appear on serial; give the boot time to start
    fi
    screendump "$VM_SOCK" "$OUT/d2-$VM_LABEL-menu.png"
    if [[ -n $key ]]; then
        # The first key press only stops the countdown, so press the
        # hotkey twice: menuentry --hotkey jumps straight to that entry.
        mon "$VM_SOCK" "sendkey $key"
        sleep 0.3
        mon "$VM_SOCK" "sendkey $key"
        sleep 0.5
    fi
    mon "$VM_SOCK" "sendkey ret"
}

expect_cmdline() {  # expect_cmdline vga|serial: which GRUB entry booted
    local want
    if [[ $1 == vga ]]; then
        want='console=ttyS0,115200 console=tty0'
    else
        want='console=tty0 console=ttyS0,115200'
    fi
    # The serial-entry tests call this straight after the GRUB hotkey,
    # before the kernel has printed anything. Wait for the line instead
    # of racing it: a slow (nested-KVM) runner otherwise fails here even
    # though the right entry booted.
    wait_serial "$VM_SERIAL" 'init: cmdline: ' 90 \
        || die "$VM_LABEL: the kernel never reported its command line"
    grep -qF "init: cmdline: BOOT_IMAGE=/boot/vmlinuz $want" "$VM_SERIAL" \
        || die "$VM_LABEL: booted without the expected console order ($want)"
    note "cmdline: $want"
}

test_iso_vga() {  # test_iso_vga LABEL SECURE_BOOT: default entry, TUI on VGA
    local label=$1 sb=$2
    say "[7/7] QEMU ISO test: $label (UEFI, SECURE_BOOT=$sb, VGA console)"
    vm_start_uefi "$label" "$sb"
    grub_boot 60 i     # hotkey of the default (VGA) entry
    wait_serial "$VM_SERIAL" 'Run /init as init process' 90 \
        || vm_fail "the kernel never started /init"
    expect_cmdline vga
    sleep 1
    screendump "$VM_SOCK" "$OUT/d2-$label-kernel.png"

    # With tty0 last on the command line /dev/console is the VGA screen, so
    # the TUI must take the screen over; the serial log still shows the
    # mirrored init lines.
    wait_serial "$VM_SERIAL" 'init: running /flasher' 60 \
        || vm_fail "the flasher never started"
    sleep 5
    screendump_tui "$VM_SOCK" "$OUT/d2-$label-tui.png"
    vm_stop

    local diff
    diff=$(png_diff "$OUT/d2-$label-kernel.png" "$OUT/d2-$label-tui.png")
    if [[ -z $diff ]]; then
        note "WARNING: python3 PIL is missing, not comparing the screendumps"
    elif ! [[ $diff =~ ^[0-9]+$ ]] || ((diff < 20000)); then
        die "$label: the VGA screen did not change ($diff pixels): is the TUI on tty0?"
    fi
    note "VGA changed in ${diff:-?} pixels after /init (kernel console -> TUI)"

    if [[ $sb == 1 ]]; then
        grep -q 'init: secure boot: 1' "$VM_SERIAL" \
            || die "$label: Secure Boot was not enabled in the guest"
        grep -q 'Kernel is locked down from EFI Secure Boot mode' "$VM_SERIAL" \
            || note "WARNING: no kernel lockdown message, though the efivar says Secure Boot is on"
        note "Secure Boot: efivar 1, kernel locked down"
    else
        if grep -q 'init: secure boot: 1' "$VM_SERIAL"; then
            die "$label: the guest reports Secure Boot on, this was not a plain-UEFI boot"
        fi
        if grep -q 'Kernel is locked down from EFI Secure Boot mode' "$VM_SERIAL"; then
            die "$label: the kernel is locked down, this was not a plain-UEFI boot"
        fi
        note "guest: no Secure Boot (no efivar, no lockdown)"
    fi
    note "screendump: $OUT/d2-$label-kernel.png, $OUT/d2-$label-tui.png"
    note "serial:     $VM_SERIAL"
}

test_iso_serial() {  # the "Serial console" entry: TUI on ttyS0, interactive
    local label=serial
    say "[7/7] QEMU ISO test: $label (UEFI, Serial console entry, TUI on ttyS0)"
    vm_start_uefi "$label" 0
    grub_boot 60 s     # hotkey of the "Serial console" entry
    expect_cmdline serial

    wait_serial "$VM_SERIAL" 'Select the disk to install Ubuntu Core Desktop on' 90 \
        || vm_fail "the TUI never appeared on the serial console"
    grep -q 'installer medium: /dev/sr0 (not selectable)' "$VM_SERIAL" \
        || vm_fail "the CD-ROM was not marked as the installer medium"
    if grep -q 'could not be matched' "$VM_SERIAL"; then
        vm_fail "the flasher still reports the medium as unmatched"
    fi

    # Type Enter on the serial console: the disk list must turn into the
    # confirmation screen, which proves the TUI is interactive on ttyS0.
    local before after
    before=$(stat -c %s "$VM_SERIAL")
    ( printf '\r'; sleep 3 ) | socat - UNIX-CONNECT:"$VM_DIR/serial.sock" >/dev/null 2>&1 &
    wait_serial "$VM_SERIAL" 'Confirm the installation target' 30 \
        || vm_fail "a key on the serial console did not reach the TUI"
    after=$(stat -c %s "$VM_SERIAL")
    screendump "$VM_SOCK" "$OUT/d2-$label-confirm.png"
    vm_stop

    note "serial UI answered a key: ${before} -> ${after} bytes, confirmation screen reached"
    note "installer medium: /dev/sr0 (not selectable), no unmatched-medium warning"
    note "screendump: $OUT/d2-$label-confirm.png (VGA stays on the kernel console here)"
    note "serial:     $VM_SERIAL"
}

test_iso_usb() {  # the ISO as a USB hard disk: medium exclusion by disk
    local label=usb
    # First the default entry, so the TUI (and the medium line) lands on
    # the VGA screen for the screendump...
    say "[7/7] QEMU ISO test: $label (ISO as a USB hard disk, VGA console)"
    vm_start_usb "$label"
    grub_boot 60 i     # default (VGA) entry
    wait_serial "$VM_SERIAL" 'Run /init as init process' 90 \
        || vm_fail "the kernel never started /init"
    expect_cmdline vga
    sleep 1
    screendump "$VM_SOCK" "$OUT/d2-$label-kernel.png"
    wait_serial "$VM_SERIAL" 'init: running /flasher' 60 \
        || vm_fail "the flasher never started"
    sleep 10    # medium search, then the disk list on VGA
    screendump_tui "$VM_SOCK" "$OUT/d2-$label-tui.png"
    vm_stop

    local diff
    diff=$(png_diff "$OUT/d2-$label-kernel.png" "$OUT/d2-$label-tui.png")
    if [[ -z $diff ]]; then
        note "WARNING: python3 PIL is missing, not comparing the screendumps"
    elif ! [[ $diff =~ ^[0-9]+$ ]] || ((diff < 20000)); then
        die "$label: the VGA screen did not change ($diff pixels): is the TUI on tty0?"
    fi

    # ...then the same stick with the serial entry, where the TUI text is
    # in the serial log and can be checked exactly.
    label=usb-serial
    say "[7/7] QEMU ISO test: $label (ISO as a USB hard disk, serial entry)"
    vm_start_usb "$label"
    grub_boot 60 s     # "Serial console" entry
    expect_cmdline serial

    wait_serial "$VM_SERIAL" 'Select the disk to install Ubuntu Core Desktop on' 120 \
        || vm_fail "the TUI never listed the disks"
    wait_serial "$VM_SERIAL" 'installer medium: /dev/sda \(not selectable\)' 30 \
        || vm_fail "the USB medium was not marked as the installer medium"
    if grep -q 'could not be matched' "$VM_SERIAL"; then
        vm_fail "the flasher reports the USB medium as unmatched"
    fi
    # /dev/sda is the medium and must not be offered; /dev/vda is the only
    # selectable target.
    grep -qE '^ *> /dev/vda ' "$VM_SERIAL" \
        || vm_fail "the virtio target is not the selected disk in the list"
    if grep -qE '^ *> /dev/sda ' "$VM_SERIAL"; then
        vm_fail "the USB installer medium was offered as a target"
    fi
    vm_stop

    note "installer medium: /dev/sda (not selectable); target list offers /dev/vda only"
    note "screendump: $OUT/d2-usb-kernel.png, $OUT/d2-usb-tui.png (VGA, default entry)"
    note "serial:     $OUT/serial-usb-serial.log (TUI text, serial entry)"
}

test_bios_refusal() {  # test_bios_refusal LABEL: SeaBIOS must only see the stub
    local label=$1
    wait_serial "$VM_SERIAL" 'Please boot in EFI mode\.' 30 \
        || vm_fail "the BIOS refusal stub did not print its message"
    sleep 2
    if grep -qE 'Run /init as init process|init: (ucd flasher|cmdline|running /flasher)|BOOT_IMAGE=' "$VM_SERIAL"; then
        vm_fail "a BIOS boot reached the kernel; the BIOS boot path is not removed"
    fi
    screendump "$VM_SOCK" "$OUT/d2-$label-stub.png"
    vm_stop
    if grep -q 'init: secure boot:' "$VM_SERIAL"; then
        die "$label: the guest reports UEFI efivars, this was not a BIOS boot"
    fi
    note "SeaBIOS printed the refusal stub and halted; no kernel or flasher ran"
    note "screendump: $OUT/d2-$label-stub.png"
    note "serial:     $VM_SERIAL"
}

test_iso_bios() {  # SeaBIOS optical: the BIOS refusal stub prints and halts
    local label=bios
    say "[7/7] QEMU ISO test: $label (SeaBIOS, El Torito BIOS refusal stub)"
    vm_start_bios "$label"
    test_bios_refusal "$label"
}

test_iso_usb_bios() {  # SeaBIOS USB stick: the isohybrid MBR refusal stub
    local label=usb-bios
    say "[7/7] QEMU ISO test: $label (SeaBIOS, USB MBR refusal stub)"
    vm_start_usb "$label" bios
    test_bios_refusal "$label"
}

evidence() {  # evidence FILE MAXLINES: serial lines worth reading, ANSI-free
    sed -e 's/\x1b\[[0-9;]*[a-zA-Z]//g' -e 's/\r/\n/g' "$1" \
        | grep -E '^(init: (ucd flasher|cmdline|secure boot|modules:|running /flasher|/flasher exited|rescue)|\[ +[0-9]+\.[0-9]+\] (Linux version|Kernel is locked down)|  installer medium:|  > /dev/)' \
        | sed 's/^/    /' | sed -n "1,${2}p"
}

test_iso() {
    local scratch=${SCRATCH:-}
    [[ -n $scratch && -d $scratch ]] \
        || die "SCRATCH is not set: the test VMs need a directory for their qcow2 disks"
    test_iso_vga uefi 0
    test_iso_serial
    test_iso_vga secureboot 1
    test_iso_usb
    test_iso_bios
    test_iso_usb_bios

    say "serial evidence (default entry, VGA console)"
    evidence "$OUT/serial-uefi.log" 6
    say "serial evidence (serial console entry)"
    evidence "$OUT/serial-serial.log" 14
    say "serial evidence (Secure Boot)"
    evidence "$OUT/serial-secureboot.log" 6
    say "serial evidence (USB medium, serial entry)"
    evidence "$OUT/serial-usb-serial.log" 10
    say "serial evidence (BIOS refusal stub)"
    tr -d '\r' < "$OUT/serial-bios.log" | sed 's/^/    /'
}

# ---------------------------------------------------------------------

if [[ $MODE == all || $MODE == iso ]]; then
    if iso_stale; then
        build_iso
    else
        say "ISO is up to date: $ISO_OUT"
    fi
fi

if [[ $RUN_TEST == 1 ]]; then
    if [[ $MODE == initrd ]]; then
        run_qemu_test
    else
        test_iso
    fi
fi

say "done"
note "kernel:    $VMLINUZ"
note "initramfs: $INITRD ($(stat -c %s "$INITRD") bytes)"
if [[ $MODE != initrd ]]; then
    note "ISO:       $ISO_OUT ($(stat -c %s "$ISO_OUT") bytes)"
    note "checksum:  $ISO_OUT.SHA256SUMS"
fi
[[ $RUN_TEST == 1 ]] || note "QEMU test skipped (--no-test)"
