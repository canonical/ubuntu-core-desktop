#!/bin/bash
# Select the QEMU accelerator for the arm64 boot gate.
#
# Called by .github/workflows/boot-gate-arm64.yml after it has made an
# exposed /dev/kvm accessible (modprobe + udev rule). Prints GATE_*
# shell-assignment lines on stdout for $GITHUB_ENV, a short report on
# stderr, and appends a Markdown table to $GITHUB_STEP_SUMMARY when set.
#
# QEMU_ACCEL_MODE:
#   auto (default) - KVM when /dev/kvm is writable and a short preflight
#                    initializes it, TCG otherwise.
#   kvm            - KVM or fail; never silently fall back.
#   tcg            - TCG even when KVM is available (A/B comparisons).
#
# GATE_MAX_SMP caps the guest vCPUs (default 16). snapd sizes
# apparmor_parser as ncpu-2, so a larger guest shortens seeding; the
# standard 4-vCPU hosted runner keeps -smp 4.
#
# TCG uses -cpu cortex-a76, NOT -cpu max: under TCG, -cpu max hangs
# AAVMF 2025.11 before BDS (serial shows only the SEC banner, then
# silence forever; reproduced locally with a blank disk -- cortex-a76
# reaches BDS and prints to serial, with or without the virtio-gpu GOP
# present). Under KVM, -cpu host is used instead.

set -euo pipefail

mode=${QEMU_ACCEL_MODE:-auto}
case "$mode" in
  auto|kvm|tcg) ;;
  *)
    echo "error: QEMU_ACCEL_MODE must be auto, kvm or tcg (got '$mode')" >&2
    exit 2
    ;;
esac

arch=$(uname -m)
case "$arch" in
  aarch64|arm64) ;;
  *)
    echo "error: the arm64 gate needs an ARM64 runner (got '$arch')" >&2
    exit 2
    ;;
esac

host_cpus=$(nproc)
max_smp=${GATE_MAX_SMP:-16}
case "$max_smp" in
  ''|*[!0-9]*)
    echo "error: GATE_MAX_SMP must be a positive integer (got '$max_smp')" >&2
    exit 2
    ;;
esac
if [ "$max_smp" -lt 1 ]; then
  echo "error: GATE_MAX_SMP must be at least 1 (got '$max_smp')" >&2
  exit 2
fi
smp=$host_cpus
[ "$smp" -gt "$max_smp" ] && smp=$max_smp

kvm_writable=0
[ -w /dev/kvm ] && kvm_writable=1

accel=tcg
kvm=0
preflight=not-run
budget=14400
accel_args="-accel tcg,thread=multi -cpu cortex-a76"

# A writable /dev/kvm is not proof that the host exposes EL2: start a
# paused KVM machine long enough to initialize the accelerator. timeout
# returns 124 when QEMU is still running, which is the success case.
kvm_preflight() {
  local out err rc=0
  out=$(mktemp)
  err=$(mktemp)
  if timeout 10 qemu-system-aarch64 -M virt,gic-version=3 \
       -accel kvm -cpu host -m 128 -S \
       -display none -monitor none -serial none \
       >"$out" 2>"$err"; then
    rc=0
  else
    rc=$?
  fi
  if [ "$rc" -eq 0 ] || [ "$rc" -eq 124 ]; then
    rm -f "$out" "$err"
    return 0
  fi
  echo "KVM preflight failed (rc=$rc):" >&2
  cat "$err" >&2 || true
  rm -f "$out" "$err"
  return 1
}

case "$mode" in
  tcg)
    preflight=skipped
    ;;
  kvm)
    if [ "$kvm_writable" != 1 ]; then
      echo "error: qemu_accel=kvm requested but /dev/kvm is not writable" >&2
      exit 1
    fi
    if ! kvm_preflight; then
      preflight=fail
      echo "error: qemu_accel=kvm requested but KVM failed to initialize" >&2
      exit 1
    fi
    preflight=pass
    accel=kvm
    kvm=1
    budget=3600
    accel_args="-accel kvm -cpu host"
    ;;
  auto)
    if [ "$kvm_writable" = 1 ]; then
      if kvm_preflight; then
        preflight=pass
        accel=kvm
        kvm=1
        budget=3600
        accel_args="-accel kvm -cpu host"
      else
        preflight=fail
        echo "warning: /dev/kvm is writable but KVM failed to initialize; using TCG" >&2
      fi
    fi
    ;;
esac

echo "==> host arch=$arch cpus=$host_cpus /dev/kvm=$([ "$kvm_writable" = 1 ] && echo writable || echo unavailable)" >&2
echo "==> mode=$mode selected=$accel guest_smp=$smp boot_budget=${budget}s" >&2

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### arm64 QEMU accelerator"
    echo
    echo "| item | value |"
    echo "|---|---|"
    echo "| host arch | $arch |"
    echo "| host vCPUs | $host_cpus |"
    echo "| /dev/kvm writable | $([ "$kvm_writable" = 1 ] && echo yes || echo no) |"
    echo "| KVM preflight | $preflight |"
    echo "| mode | $mode |"
    echo "| selected accelerator | $accel |"
    echo "| guest vCPUs | $smp |"
    echo "| boot budget | ${budget}s |"
  } >> "$GITHUB_STEP_SUMMARY"
fi

cat <<EOF
GATE_ACCEL=$accel
GATE_ACCEL_MODE=$mode
GATE_KVM=$kvm
GATE_KVM_PREFLIGHT=$preflight
GATE_HOST_CPUS=$host_cpus
GATE_SMP=$smp
GATE_QEMU_ACCEL_ARGS=$accel_args
GATE_QEMU_SMP=-smp $smp
GATE_BOOT_BUDGET=$budget
EOF
