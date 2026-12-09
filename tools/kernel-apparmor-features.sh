#!/bin/bash
#
# Capture the AppArmor kernel feature ABI from a target kernel snap.
#
# WHY THIS EXISTS
# ---------------
# Preseeding compiles AppArmor profiles inside the image. Without an
# explicit features directory, snapd reads
# /sys/kernel/security/apparmor/features from the BUILD HOST, so the
# profiles are generated for the host kernel instead of the kernel the
# image ships. The sets are not interchangeable: in 2026-12,
# pc-kernel 7.0.0 exposed 67 feature files including network_v9_skb,
# while a 7.4-rc2 Ubuntu host exposed 50 and lacked the "network"
# marker, which is exactly the preseed warning
# "some kernel features are missing: network".
#
# HOW IT WORKS
# ------------
# The kernel snap carries kernel.efi, a UKI. Extract its .linux section
# (a compressed bzImage) with objcopy, boot it under QEMU with a tiny
# initramfs, mount securityfs, copy the features tree to tmpfs, and
# send it back over the serial console as a base64 tar.
#
# securityfs files report st_size=0, so tar reading them directly
# stores empty files. The initramfs therefore copies the tree to tmpfs
# first; the host also validates that the ABI files are non-empty.
#
# Raw QEMU, not virtme-ng: the target kernel's modules and rootfs are
# not the host's, and all this needs is securityfs. The boot takes
# ~2 seconds with KVM and a few seconds with TCG.
#
# USAGE
# -----
#   tools/kernel-apparmor-features.sh \
#       --kernel-snap pc-kernel_3935.snap \
#       --output /path/to/apparmor-features
#
# The output directory is what ubuntu-image wants for
# --apparmor-features-dir (build.sh --preseed requires it).
#
# This currently supports amd64 only. It is intentionally unprivileged:
# QEMU runs as the caller, using KVM when /dev/kvm is writable and TCG
# otherwise.
#
# OPTIONS
# -------
#   --kernel-snap PATH  Kernel snap to boot (required).
#   --output DIR        Directory to write the features tree to (required).
#   --force             Replace an existing output directory.
#   --keep-work         Keep the temporary extraction/initramfs/log dir.
#   --timeout SECONDS   Boot timeout (default: 180).
#   --qemu PATH         qemu-system-x86_64 binary to use.
#   --busybox PATH      Static busybox binary to use.
#   -h, --help          Show this help.
#
set -euo pipefail

die() {
    echo "ERROR: $*" >&2
    exit 1
}

kernel_snap=""
output=""
force=0
keep_work=0
timeout=180
qemu=${QEMU_SYSTEM_X86_64:-qemu-system-x86_64}
busybox=${BUSYBOX:-busybox}

while (($# > 0)); do
    case "$1" in
        --kernel-snap) kernel_snap=${2:?--kernel-snap needs a path}; shift 2 ;;
        --output) output=${2:?--output needs a directory}; shift 2 ;;
        --force) force=1; shift ;;
        --keep-work) keep_work=1; shift ;;
        --timeout) timeout=${2:?--timeout needs seconds}; shift 2 ;;
        --qemu) qemu=${2:?--qemu needs a path}; shift 2 ;;
        --busybox) busybox=${2:?--busybox needs a path}; shift 2 ;;
        -h|--help)
            sed -n '2,/^set -euo pipefail$/p' "$0" \
                | sed '$d' \
                | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) die "unknown argument: $1" ;;
    esac
done

[[ -n ${kernel_snap} ]] || die "--kernel-snap is required"
[[ -n ${output} ]] || die "--output is required"
[[ -f ${kernel_snap} ]] || die "${kernel_snap}: not a file"
[[ ${timeout} =~ ^[1-9][0-9]*$ ]] || die "--timeout must be a positive integer"

host_arch=$(dpkg --print-architecture 2>/dev/null || uname -m)
case "${host_arch}" in
    amd64|x86_64) ;;
    *) die "this tool currently supports amd64 only (host is ${host_arch})" ;;
esac

if [[ -e ${output} ]] && ((force == 0)); then
    die "${output} already exists; pass --force to replace it"
fi

require() {
    command -v "$1" > /dev/null || die "$1 is required ($2)"
}
require unsquashfs "apt install squashfs-tools"
require objcopy "apt install binutils"
require cpio "apt install cpio"
require gzip "gzip"
require timeout "coreutils"
require file "file"

qemu=$(command -v "${qemu}") \
    || die "${qemu} is not executable (apt install qemu-system-x86)"
busybox=$(command -v "${busybox}") \
    || die "${busybox} is not executable (apt install busybox-static)"
[[ $(file -L "${busybox}") == *"statically linked"* ]] \
    || die "${busybox} must be a static busybox (apt install busybox-static)"

work=$(mktemp -d "${TMPDIR:-/tmp}/ucd-aa-features.XXXXXX")
cleanup() {
    if ((keep_work == 1)); then
        echo "WORKDIR: ${work}" >&2
    else
        rm -rf "${work}"
    fi
}
trap cleanup EXIT

# The kernel snap must match the host architecture: the initramfs
# carries the host's busybox, and QEMU is the native system emulator.
snap_yaml="${work}/meta-snap.yaml"
unsquashfs -cat "${kernel_snap}" meta/snap.yaml > "${snap_yaml}" 2> /dev/null \
    || die "cannot read meta/snap.yaml from ${kernel_snap}"
snap_arch=$(awk '
    /^architectures:/ { getline; sub(/^- /, ""); print; exit }
' "${snap_yaml}")
[[ ${snap_arch} == amd64 ]] \
    || die "${kernel_snap} is ${snap_arch:-unknown}, expected amd64"

# Extract the bootable kernel. kernel.efi is the UC26 layout; the raw
# names keep the tool usable if the packaging changes.
kernel_kind=""
for candidate in kernel.efi vmlinuz Image; do
    rm -f "${work}/kernel.raw"
    if unsquashfs -cat "${kernel_snap}" "${candidate}" \
        > "${work}/kernel.raw" 2> /dev/null \
        && [[ -s ${work}/kernel.raw ]]; then
        kernel_kind=${candidate}
        break
    fi
done
[[ -n ${kernel_kind} ]] \
    || die "no kernel.efi, vmlinuz or Image found in ${kernel_snap}"

vmlinuz="${work}/vmlinuz"
if [[ ${kernel_kind} == kernel.efi ]]; then
    objcopy --dump-section ".linux=${vmlinuz}" \
        "${work}/kernel.raw" 2> "${work}/objcopy.err" \
        || die "cannot extract .linux from kernel.efi:" \
            "$(cat "${work}/objcopy.err")"
    rm -f "${work}/kernel.raw"
else
    mv "${work}/kernel.raw" "${vmlinuz}"
fi
[[ -s ${vmlinuz} ]] || die "extracted kernel is empty"
file -b "${vmlinuz}" | grep -q 'Linux kernel' \
    || die "extracted image is not a Linux kernel: $(file -b "${vmlinuz}")"

# Tiny initramfs: the only job is to make the kernel expose its
# AppArmor ABI, then ship /sys/kernel/security/apparmor/features out
# over the serial console. The copy to tmpfs is essential (see above).
initrd_dir="${work}/initramfs"
mkdir -p "${initrd_dir}/bin"
cp "${busybox}" "${initrd_dir}/bin/busybox"
ln -s busybox "${initrd_dir}/bin/sh"
cat > "${initrd_dir}/init" <<'INIT'
#!/bin/busybox sh
/bin/busybox --install -s /bin
export PATH=/bin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mkdir -p /sys/kernel/security /tmp/features
mount -t securityfs securityfs /sys/kernel/security
if [ ! -d /sys/kernel/security/apparmor/features ]; then
    echo "APPARMOR_FEATURES_MISSING"
    sync
    reboot -f
    sleep 5
    exit 1
fi
cp -a /sys/kernel/security/apparmor/features/. /tmp/features/
echo "APPARMOR_FEATURES_BEGIN"
tar -C /tmp/features -cf - . | base64
echo "APPARMOR_FEATURES_END"
sync
sleep 1
reboot -f
sleep 5
INIT
chmod 0755 "${initrd_dir}/init"
(
    cd "${initrd_dir}"
    find . -print | cpio -o -H newc 2> /dev/null | gzip -1
) > "${work}/initramfs.cpio.gz"
[[ -s ${work}/initramfs.cpio.gz ]] || die "initramfs build failed"

serial_log="${work}/serial.log"
serial_clean="${work}/serial.clean"
qemu_err="${work}/qemu.err"
common_args=(
    -nodefaults -machine q35 -m 1024 -smp 2
    -kernel "${vmlinuz}"
    -initrd "${work}/initramfs.cpio.gz"
    -append "console=ttyS0 loglevel=0 security=apparmor panic=1"
    -display none
    -serial "file:${serial_log}"
    -no-reboot
)
run_qemu() {
    rm -f "${serial_log}" "${serial_clean}" "${qemu_err}"
    timeout --foreground "${timeout}" "${qemu}" "${common_args[@]}" "$@" \
        > /dev/null 2> "${qemu_err}" || true
    # QEMU's file backend writes CRLF; strip CR before matching markers.
    if [[ -f ${serial_log} ]]; then
        tr -d '\r' < "${serial_log}" > "${serial_clean}" || true
    else
        : > "${serial_clean}"
    fi
    grep -q '^APPARMOR_FEATURES_BEGIN$' "${serial_clean}"
}

if [[ -w /dev/kvm ]]; then
    if ! run_qemu -accel kvm -cpu host; then
        echo "KVM boot did not produce features; retrying with TCG" >&2
        run_qemu -accel tcg -cpu max || true
    fi
else
    run_qemu -accel tcg -cpu max || true
fi

if ! grep -q '^APPARMOR_FEATURES_BEGIN$' "${serial_clean}" 2> /dev/null \
    || ! grep -q '^APPARMOR_FEATURES_END$' "${serial_clean}" 2> /dev/null; then
    echo "--- serial tail ---" >&2
    tail -40 "${serial_clean}" >&2 2> /dev/null || true
    echo "--- qemu stderr ---" >&2
    tail -20 "${qemu_err}" >&2 2> /dev/null || true
    die "target kernel did not report AppArmor features"
fi

if ! sed -n '/^APPARMOR_FEATURES_BEGIN$/,/^APPARMOR_FEATURES_END$/p' \
    "${serial_clean}" \
    | sed '1d;$d' \
    | base64 -d > "${work}/features.tar"; then
    die "cannot decode the AppArmor features payload from the serial log"
fi
[[ -s ${work}/features.tar ]] || die "decoded features tar is empty"

mkdir -p "${work}/out"
tar -C "${work}/out" --no-same-owner --no-same-permissions \
    -xf "${work}/features.tar" \
    || die "cannot extract the AppArmor features tar"

# A wrong or empty tree must fail here, not inside preseed. In
# particular, an empty domain/version catches the securityfs st_size=0
# trap if the initramfs copy is ever removed.
for dir in caps domain file policy; do
    [[ -d ${work}/out/${dir} ]] || die "target features are missing ${dir}/"
done
[[ -s ${work}/out/domain/version ]] \
    || die "target features have an empty domain/version"
[[ -s ${work}/out/caps/mask ]] \
    || die "target features have an empty caps/mask"
[[ -d ${work}/out/policy/versions ]] \
    || die "target features are missing policy/versions/"

mkdir -p "$(dirname "${output}")"
if [[ -e ${output} ]]; then
    rm -rf "${output}"
fi
mv "${work}/out" "${output}"
chmod -R a+rX "${output}"

files=$(find "${output}" -type f | wc -l)
domain_abi=$(cat "${output}/domain/version")
policy_versions=$(ls "${output}/policy/versions" | sort -V | tr '\n' ' ')
echo "==> wrote ${output}"
echo "    domain ABI: ${domain_abi}"
echo "    policy versions: ${policy_versions}"
echo "    ${files} feature files"
