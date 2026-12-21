#!/bin/bash
#
# print-test.sh - emulated-printer printing gate for Ubuntu Core Desktop
#
# Implements work item 7 of
# issues/open/20261127-printing-support-cups-settings-printers.md:
# start CUPS's ippeveprinter from the cups snap, print a known PDF through
# the image's CUPS (driverless/IPP Everywhere queue), assert the spooled
# document, check failure signatures, and tear everything down.
#
# Usage:
#   sudo tools/print-test.sh [options]              # inside the guest
#   tools/print-test.sh --ssh <user@host>[:port] [options]
#                                                   # from a host/CI runner
#
# The --ssh form pipes this script over SSH (with
# StrictHostKeyChecking=accept-new) and runs it there as root (or via
# "sudo -n" if the remote user has passwordless sudo).
#
# Options:
#   --ssh <user@host>[:port]  Run the checks on the remote guest over SSH.
#   --port <port>             ippeveprinter port (default: 8631).
#   --skip-raw                Skip the raw socket: backend sanity check
#                             (verification section G.3).
#   --keep-spool              Keep /var/snap/cups/common/ucd-print-test
#                             (input PDF, spool file, emulator log) after
#                             exit instead of removing it.
#   -h, --help                Show this help.
#
# What it does (all checks print PASS/FAIL; any failure exits non-zero):
#   1. Preflight: cupsd reachable via snap run cups.lpstat, pdftotext
#      available (from PATH, or from the cups snap's poppler-utils at
#      /snap/cups/current/usr/bin/pdftotext with the snap library dirs
#      in LD_LIBRARY_PATH), pdfinfo optional (same PATH/cups-snap
#      fallback; if absent, page count is derived from pdftotext form
#      feeds and reported, never silently skipped), journalctl works,
#      port is free.
#   2. Records TEST_START and starts cups.ippeveprinter on
#      127.0.0.1:<port> with a spool dir under /var/snap/cups/common
#      and waits for it to listen.
#   3. Adds a driverless queue (lpadmin -m everywhere) pointing at
#      ipp://127.0.0.1:<port>/ipp/print and verifies it with lpstat.
#   4. Generates a known 2-page PDF in pure shell, prints it with
#      snap run cups.lp, waits for the job to complete and the spool
#      file to appear.
#   5. Asserts exactly one spool file exists, is a 2-page PDF readable
#      by pdftotext, and contains the expected text on both pages.
#   6. Asserts no apparmor="DENIED" entries since TEST_START for the
#      printing-related profiles, excluding only the documented benign
#      denials, and no active/stuck jobs in lpstat -o.
#   7. Unless --skip-raw, runs the raw socket: backend sanity check
#      (section G.3) as a separate step and removes its queue. The cups
#      snap ships no file backend (file: queues complete with no
#      output), so this starts a local nc listener on 127.0.0.1:8633
#      capturing bytes to RAW_OUT, adds a raw queue with
#      -v socket://127.0.0.1:8633, prints "hello", checks the captured
#      bytes with cmp, and removes the queue; the listener is killed in
#      teardown (also on failure). This still skips IPP/driverless.
#   8. Removes all test queues and kills ippeveprinter and the raw
#      listener (also on failure and on INT/TERM via an exit trap). The
#      final lpstat -t check accepts exit 1 with "No destinations added."
#      (no queues left).
#
# Guest requirements:
#   - root (or sudo), snapd, and the cups snap installed with
#     cups.cupsd running.
#   - snap run cups.lpstat/lpadmin/lp must reach the snap's cupsd
#     (cups:cups-host connected).
#   - pdftotext (pdfinfo optional) either on PATH or inside the cups
#     snap (poppler-utils at /snap/cups/current/usr/bin/), journalctl.
#   - OpenBSD nc (netcat) for the raw socket listener.
#   - bash with /dev/tcp support (standard bash).
#
# Notes:
#   - The emulator is started with single-word values
#     (-m UCD-Test-Duplex, -l Lab, -M OpenPrinting, name
#     UCD-Test-Duplex): the cups snap's scripts/run-util ends in
#     unquoted `exec $SNAP/$*`, which splits any argument containing
#     spaces (e.g. "UCD Test Duplex" becomes two arguments and
#     ippeveprinter rejects "Duplex"). The PDF text itself is unchanged.
#   - ippeveprinter is started with "-f application/pdf" so it advertises
#     PDF and the spooled job stays a PDF that pdftotext can assert on.
#     Without -f, ippeveprinter advertises PWG raster/URF only and CUPS
#     rasterizes the job, leaving a non-PDF spool file.
#   - If pdftotext/pdfinfo are not on PATH (they are absent from the
#     default guest PATH), the script runs the cups snap's poppler-utils
#     binaries directly with LD_LIBRARY_PATH set to
#     /snap/cups/current/lib:/snap/cups/current/usr/lib:/snap/cups/current/usr/lib/x86_64-linux-gnu.
#     Assertions are never skipped.
#   - The raw socket: queue is only a sanity check of the local print
#     chain; the IPP/driverless step is the real regression gate (G.1).
#     It uses the socket: backend instead of file: because the cups
#     snap's backend directory has no file backend, so file: queues
#     complete with no output.
#   - The AppArmor denial gate only inspects journalctl -b since
#     TEST_START (recorded just before the emulator starts) and only
#     printing-related profiles: snap.cups.{cupsd,cups-browsed,
#     ippeveprinter,lp,lpstat,lpadmin,cancel},
#     snap.ubuntu-desktop-session.{gnome-control-center,
#     gsd-print-notifications,system-config-printer}, and
#     snap.gnome-desktop-runtime.cups-pk-helper. Known benign denials
#     excluded (commented in the check): cups snap CLI apps'
#     org.freedesktop.DBus.Peer Ping to org.freedesktop.Avahi (store
#     snap apps have no avahi plug), cups-browsed's
#     org.freedesktop.NetworkManager Properties.GetAll (no
#     network-manager-observe connection), and snap.cups.cupsd's usb
#     backend net_admin capability. Other denials for those profiles
#     (cups socket, Notifier, CupsPkHelper, PackageKit, helper, session
#     printing apps) fail the gate.
#   - This script uses a manual ipp:// URI. DNS-SD discovery and the
#     Settings > Printers UI are separate manual checks (sections B/E).

set -euo pipefail

PORT=8631
RUN_RAW=1
KEEP_SPOOL=0
SSH_TARGET=""

QUEUE="ucd-test-ipp"
RAW_QUEUE="ucd-test-raw"
TEST_ROOT="/var/snap/cups/common/ucd-print-test"
SPOOL_DIR="$TEST_ROOT/spool"
PDF_FILE="$TEST_ROOT/input.pdf"
EMU_LOG="$TEST_ROOT/ippeveprinter.log"
RAW_OUT="$TEST_ROOT/raw.out"
RAW_PORT=8633
CUPS_SNAP_ROOT="/snap/cups/current"
CUPS_SNAP_LIBDIRS="$CUPS_SNAP_ROOT/lib:$CUPS_SNAP_ROOT/usr/lib:$CUPS_SNAP_ROOT/usr/lib/x86_64-linux-gnu"
EXPECTED_PAGES=2
JOB_TIMEOUT=60

EMU_PID=""
RAW_LISTENER_PID=""
QUEUE_CREATED=0
RAW_CREATED=0
TEST_ROOT_OWNED=0
WORKDIR=""
HAVE_PDFINFO=0
PDFTOTEXT=()
PDFINFO=()
TEST_START=""

usage() {
  cat <<'EOF'
Usage: sudo tools/print-test.sh [options]
       tools/print-test.sh --ssh <user@host>[:port] [options]

Options:
  --ssh <user@host>[:port]  Run the checks on the remote guest over SSH
                            (root, or a user with passwordless sudo).
  --port <port>             ippeveprinter port (default: 8631).
  --skip-raw                Skip the raw socket: backend sanity check.
  --keep-spool              Keep test artifacts in
                            /var/snap/cups/common/ucd-print-test.
  -h, --help                Show this help.
EOF
}

info() { printf '==> %s\n' "$*"; }
pass() { printf 'PASS: %s\n' "$*"; }
note() { printf 'NOTE: %s\n' "$*"; }
fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --ssh)
        [[ $# -ge 2 ]] || { echo "--ssh requires an argument" >&2; exit 2; }
        SSH_TARGET=$2
        shift 2
        ;;
      --ssh=*)
        SSH_TARGET=${1#*=}
        shift
        ;;
      --port)
        [[ $# -ge 2 ]] || { echo "--port requires an argument" >&2; exit 2; }
        PORT=$2
        shift 2
        ;;
      --port=*)
        PORT=${1#*=}
        shift
        ;;
      --skip-raw)
        RUN_RAW=0
        shift
        ;;
      --keep-spool)
        KEEP_SPOOL=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        echo "Unknown argument: $1" >&2
        usage >&2
        exit 2
        ;;
    esac
  done

  if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1 || PORT > 65535 )); then
    echo "Invalid port: $PORT" >&2
    exit 2
  fi
}

run_over_ssh() {
  local target=$1 ssh_host ssh_port="" remote_args remote_cmd
  local -a ssh_cmd

  ssh_host=$target
  if [[ "$target" == *:* ]]; then
    ssh_port=${target##*:}
    ssh_host=${target%:*}
    if ! [[ "$ssh_port" =~ ^[0-9]+$ ]] || (( ssh_port < 1 || ssh_port > 65535 )); then
      echo "Invalid SSH port in target: $target" >&2
      exit 2
    fi
  fi
  if [[ -z "$ssh_host" ]]; then
    echo "Invalid --ssh target: $target" >&2
    exit 2
  fi

  # Only canonical, validated options are forwarded; no user strings are
  # interpolated unquoted into the remote shell command.
  remote_args="--port $PORT"
  if (( RUN_RAW == 0 )); then
    remote_args+=" --skip-raw"
  fi
  if (( KEEP_SPOOL == 1 )); then
    remote_args+=" --keep-spool"
  fi
  remote_cmd="if [ \"\$(id -u)\" -eq 0 ]; then exec bash -s -- $remote_args; else exec sudo -n bash -s -- $remote_args; fi"

  ssh_cmd=(ssh -o StrictHostKeyChecking=accept-new)
  if [[ -n "$ssh_port" ]]; then
    ssh_cmd+=(-p "$ssh_port")
  fi
  ssh_cmd+=("$ssh_host" "$remote_cmd")
  exec "${ssh_cmd[@]}" < "$0"
}

require_tool() {
  local tool=$1
  if ! command -v "$tool" >/dev/null 2>&1; then
    fail "required tool not found: $tool"
  fi
}

stop_pid() {
  local pid=$1 i

  if [[ -z "$pid" ]]; then
    return 0
  fi
  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    for (( i = 0; i < 50; i++ )); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.1
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -9 "$pid" 2>/dev/null || true
    fi
  fi
  wait "$pid" 2>/dev/null || true
}

teardown() {
  if (( QUEUE_CREATED )); then
    snap run cups.cancel -a "$QUEUE" >/dev/null 2>&1 || true
    snap run cups.lpadmin -x "$QUEUE" >/dev/null 2>&1 || true
    QUEUE_CREATED=0
  fi
  if (( RAW_CREATED )); then
    snap run cups.cancel -a "$RAW_QUEUE" >/dev/null 2>&1 || true
    snap run cups.lpadmin -x "$RAW_QUEUE" >/dev/null 2>&1 || true
    RAW_CREATED=0
  fi
  if [[ -n "${EMU_PID:-}" ]]; then
    stop_pid "$EMU_PID"
    EMU_PID=""
  fi
  if [[ -n "${RAW_LISTENER_PID:-}" ]]; then
    stop_pid "$RAW_LISTENER_PID"
    RAW_LISTENER_PID=""
  fi
}

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  set +e
  teardown
  if [[ -n "${WORKDIR:-}" && -d "$WORKDIR" ]]; then
    rm -rf "$WORKDIR"
  fi
  if (( TEST_ROOT_OWNED == 1 )); then
    if (( KEEP_SPOOL == 1 )); then
      if [[ -e "$TEST_ROOT" ]]; then
        echo "NOTE: kept test artifacts in $TEST_ROOT"
      fi
    else
      rm -rf "$TEST_ROOT"
    fi
  fi
  exit "$rc"
}

make_test_pdf() {
  local out=$1 tmp=$1.tmp
  local c1 c2 l1 l2 xref i
  local -a off=()

  : > "$tmp"
  printf '%%PDF-1.4\n' >> "$tmp"

  c1='BT /F1 24 Tf 72 720 Td (UCD PRINT TEST PAGE ONE) Tj ET'
  c2='BT /F1 24 Tf 72 720 Td (UCD PRINT TEST PAGE TWO) Tj ET'
  l1=$(printf '%s' "$c1" | wc -c | tr -d ' ')
  l2=$(printf '%s' "$c2" | wc -c | tr -d ' ')

  off[1]=$(wc -c < "$tmp" | tr -d ' ')
  printf '%s\n' '1 0 obj' '<< /Type /Catalog /Pages 2 0 R >>' 'endobj' >> "$tmp"

  off[2]=$(wc -c < "$tmp" | tr -d ' ')
  printf '%s\n' '2 0 obj' '<< /Type /Pages /Kids [3 0 R 5 0 R] /Count 2 >>' 'endobj' >> "$tmp"

  off[3]=$(wc -c < "$tmp" | tr -d ' ')
  printf '%s\n' '3 0 obj' \
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 7 0 R >> >> /Contents 4 0 R >>' \
    'endobj' >> "$tmp"

  off[4]=$(wc -c < "$tmp" | tr -d ' ')
  printf '4 0 obj\n<< /Length %s >>\nstream\n%s\nendstream\nendobj\n' \
    "$l1" "$c1" >> "$tmp"

  off[5]=$(wc -c < "$tmp" | tr -d ' ')
  printf '%s\n' '5 0 obj' \
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 7 0 R >> >> /Contents 6 0 R >>' \
    'endobj' >> "$tmp"

  off[6]=$(wc -c < "$tmp" | tr -d ' ')
  printf '6 0 obj\n<< /Length %s >>\nstream\n%s\nendstream\nendobj\n' \
    "$l2" "$c2" >> "$tmp"

  off[7]=$(wc -c < "$tmp" | tr -d ' ')
  printf '%s\n' '7 0 obj' \
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>' \
    'endobj' >> "$tmp"

  xref=$(wc -c < "$tmp" | tr -d ' ')
  {
    printf 'xref\n0 8\n'
    printf '0000000000 65535 f \n'
    for i in 1 2 3 4 5 6 7; do
      printf '%010d 00000 n \n' "${off[$i]}"
    done
    printf 'trailer\n<< /Size 8 /Root 1 0 R >>\nstartxref\n%s\n%%%%EOF\n' "$xref"
  } >> "$tmp"
  mv "$tmp" "$out"
}

wait_for_port() {
  local port=$1 timeout=${2:-20}
  local deadline=$((SECONDS + timeout))

  while (( SECONDS < deadline )); do
    if ! kill -0 "$EMU_PID" 2>/dev/null; then
      echo "ippeveprinter exited before listening:" >&2
      cat "$EMU_LOG" >&2 || true
      return 1
    fi
    if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
      return 0
    fi
    sleep 0.2
  done
  echo "Timed out waiting for 127.0.0.1:$port to listen" >&2
  cat "$EMU_LOG" >&2 || true
  return 1
}

wait_for_job() {
  local queue=$1 spool=$2 timeout=${3:-$JOB_TIMEOUT}
  local deadline=$((SECONDS + timeout))
  local files="" out=""

  while (( SECONDS < deadline )); do
    if ! kill -0 "$EMU_PID" 2>/dev/null; then
      echo "ippeveprinter exited while job was pending:" >&2
      cat "$EMU_LOG" >&2 || true
      return 1
    fi
    files=$(find "$spool" -maxdepth 1 -type f ! -name '.*' -size +0c 2>/dev/null | sort)
    out=$(snap run cups.lpstat -o "$queue" 2>&1 || true)
    if [[ -n "$files" && -z "$out" ]]; then
      return 0
    fi
    sleep 0.5
  done
  echo "Timed out after ${timeout}s waiting for spool file and empty queue $queue" >&2
  echo "lpstat -o $queue: ${out:-<empty>}" >&2
  echo "spool files: ${files:-<none>}" >&2
  return 1
}

parse_args "$@"

if [[ -n "$SSH_TARGET" ]]; then
  run_over_ssh "$SSH_TARGET"
fi

if [[ $(id -u) -ne 0 ]]; then
  echo "FAIL: must run as root (use sudo, or --ssh <user@host> from outside)" >&2
  exit 1
fi

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

info "Preflight checks"
require_tool snap
require_tool journalctl
if (( RUN_RAW == 1 )); then
  require_tool nc
fi

if command -v pdftotext >/dev/null 2>&1; then
  PDFTOTEXT=(pdftotext)
elif [[ -x "$CUPS_SNAP_ROOT/usr/bin/pdftotext" ]]; then
  PDFTOTEXT=(env "LD_LIBRARY_PATH=$CUPS_SNAP_LIBDIRS" \
    "$CUPS_SNAP_ROOT/usr/bin/pdftotext")
  note "pdftotext not on PATH; using cups snap binary $CUPS_SNAP_ROOT/usr/bin/pdftotext"
else
  fail "required tool not found: pdftotext (not on PATH and not at $CUPS_SNAP_ROOT/usr/bin/pdftotext)"
fi

if command -v pdfinfo >/dev/null 2>&1; then
  PDFINFO=(pdfinfo)
  HAVE_PDFINFO=1
elif [[ -x "$CUPS_SNAP_ROOT/usr/bin/pdfinfo" ]]; then
  PDFINFO=(env "LD_LIBRARY_PATH=$CUPS_SNAP_LIBDIRS" \
    "$CUPS_SNAP_ROOT/usr/bin/pdfinfo")
  HAVE_PDFINFO=1
  note "pdfinfo not on PATH; using cups snap binary $CUPS_SNAP_ROOT/usr/bin/pdfinfo"
else
  note "pdfinfo not found; page count will be derived from pdftotext form feeds"
fi
if ! journalctl -b --no-pager -n 1 >/dev/null 2>&1; then
  fail "journalctl -b is not usable"
fi

if ! lpstat_r=$(snap run cups.lpstat -r 2>&1); then
  fail "snap run cups.lpstat -r failed (cups snap missing or not connected?): $lpstat_r"
fi
if [[ "$lpstat_r" != *"scheduler is running"* ]]; then
  fail "CUPS scheduler is not running: $lpstat_r"
fi
pass "cupsd scheduler is running"

if (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; then
  fail "port 127.0.0.1:$PORT is already in use"
fi

WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/ucd-print-test.XXXXXX")

# Remove stale test state from an interrupted previous run.
snap run cups.cancel -a "$QUEUE" >/dev/null 2>&1 || true
snap run cups.lpadmin -x "$QUEUE" >/dev/null 2>&1 || true
snap run cups.cancel -a "$RAW_QUEUE" >/dev/null 2>&1 || true
snap run cups.lpadmin -x "$RAW_QUEUE" >/dev/null 2>&1 || true
rm -rf "$TEST_ROOT"
TEST_ROOT_OWNED=1
mkdir -p "$SPOOL_DIR"
# cups filters/backends run as snap_daemon; keep TEST_ROOT writable for
# spool files and the raw socket capture.
chmod 0777 "$TEST_ROOT"
make_test_pdf "$PDF_FILE"
pass "generated known 2-page PDF at $PDF_FILE"

TEST_START=$(date '+%Y-%m-%d %H:%M:%S')
note "test start timestamp: $TEST_START"

info "Starting ippeveprinter on 127.0.0.1:$PORT"
# The cups snap's scripts/run-util ends in unquoted `exec $SNAP/$*`,
# which splits arguments containing spaces; use single-word values.
snap run cups.ippeveprinter -p "$PORT" -k -2 \
  -d "$SPOOL_DIR" -f application/pdf \
  -m UCD-Test-Duplex -l Lab -M OpenPrinting \
  UCD-Test-Duplex >"$EMU_LOG" 2>&1 &
EMU_PID=$!
if ! wait_for_port "$PORT" 30; then
  fail "ippeveprinter did not start on port $PORT"
fi
pass "ippeveprinter is listening on 127.0.0.1:$PORT"

info "Adding driverless IPP queue $QUEUE"
QUEUE_CREATED=1
if ! out=$(snap run cups.lpadmin -p "$QUEUE" -E \
    -v "ipp://127.0.0.1:$PORT/ipp/print" -m everywhere 2>&1); then
  fail "cups.lpadmin failed: $out"
fi
if ! lpstat_p=$(snap run cups.lpstat -p "$QUEUE" 2>&1); then
  fail "cups.lpstat -p failed: $lpstat_p"
fi
if [[ "$lpstat_p" != *"$QUEUE"* ]]; then
  fail "queue $QUEUE not listed by lpstat -p: $lpstat_p"
fi
if ! lpstat_a=$(snap run cups.lpstat -a "$QUEUE" 2>&1); then
  fail "cups.lpstat -a failed: $lpstat_a"
fi
if [[ "$lpstat_a" != *"accepting requests"* ]]; then
  fail "queue $QUEUE is not accepting requests: $lpstat_a"
fi
if ! lpstat_v=$(snap run cups.lpstat -v "$QUEUE" 2>&1); then
  fail "cups.lpstat -v failed: $lpstat_v"
fi
if [[ "$lpstat_v" != *"ipp://127.0.0.1:$PORT/ipp/print"* ]]; then
  fail "queue $QUEUE has unexpected device URI: $lpstat_v"
fi
pass "queue $QUEUE exists, accepts requests, and uses the IPP Everywhere URI"

info "Printing $PDF_FILE to $QUEUE"
if ! lp_out=$(snap run cups.lp -d "$QUEUE" "$PDF_FILE" 2>&1); then
  fail "cups.lp failed: $lp_out"
fi
printf '  %s\n' "$lp_out"

if ! wait_for_job "$QUEUE" "$SPOOL_DIR" "$JOB_TIMEOUT"; then
  fail "IPP job did not complete cleanly"
fi

mapfile -t spool_files < <(find "$SPOOL_DIR" -maxdepth 1 -type f ! -name '.*' -size +0c | sort)
if (( ${#spool_files[@]} != 1 )); then
  echo "spool directory contents:" >&2
  ls -la "$SPOOL_DIR" >&2 || true
  fail "expected exactly 1 spool file, found ${#spool_files[@]}"
fi
SPOOL_FILE=${spool_files[0]}
pass "spool file exists: $SPOOL_FILE ($(wc -c < "$SPOOL_FILE" | tr -d ' ') bytes)"

TEXT_OUT="$WORKDIR/spool.txt"
if ! "${PDFTOTEXT[@]}" "$SPOOL_FILE" "$TEXT_OUT" 2>"$WORKDIR/pdftotext.err"; then
  cat "$WORKDIR/pdftotext.err" >&2 || true
  fail "pdftotext failed on spool file (not a readable PDF?)"
fi

if (( HAVE_PDFINFO )); then
  pages=$("${PDFINFO[@]}" "$SPOOL_FILE" 2>/dev/null | awk '/^Pages:/ {print $2; exit}')
  if [[ -z "$pages" ]]; then
    fail "pdfinfo did not report a page count"
  fi
else
  note "pdfinfo not found; counting pages from pdftotext form feeds"
  pages=$(tr -cd '\f' < "$TEXT_OUT" | wc -c | tr -d ' ')
fi
if [[ "$pages" != "$EXPECTED_PAGES" ]]; then
  fail "expected $EXPECTED_PAGES pages in spool PDF, got ${pages:-<empty>}"
fi
pass "spool PDF has $EXPECTED_PAGES pages"

for needle in "UCD PRINT TEST PAGE ONE" "UCD PRINT TEST PAGE TWO"; do
  if ! grep -Fq "$needle" "$TEXT_OUT"; then
    fail "spool PDF text does not contain: $needle"
  fi
done
pass "spool PDF contains expected text on both pages"

info "Checking failure signatures"
# Only inspect denials since TEST_START and only printing-related
# profiles (AppArmor file/kernel denials use profile=, D-Bus denials
# use label=). The cups CLI apps used by this rig are included so their
# denials are visible unless explicitly listed as benign below.
printing_profiles='snap\.cups\.(cupsd|cups-browsed|ippeveprinter|lp|lpstat|lpadmin|cancel)'
printing_profiles+='|snap\.ubuntu-desktop-session\.(gnome-control-center|gsd-print-notifications|system-config-printer)'
printing_profiles+='|snap\.gnome-desktop-runtime\.cups-pk-helper'
printing_re="(^|[[:space:]])(profile|label)=\"($printing_profiles)\""
# Known benign denials (excluded):
#   - org.freedesktop.DBus.Peer Ping to org.freedesktop.Avahi from the
#     cups snap's CLI apps (lp/lpstat/lpadmin/cancel): the store cups
#     snap apps have no avahi plug, and the probe does not affect
#     printing.
#   - cups-browsed org.freedesktop.NetworkManager Properties.GetAll:
#     cups-browsed has no network-manager-observe connection.
#   - snap.cups.cupsd usb backend capability net_admin: the usb backend
#     probes the network interface while enumerating USB printers.
benign_re='interface="org\.freedesktop\.DBus\.Peer".*member="Ping".*name="org\.freedesktop\.Avahi".*label="snap\.cups\.(lp|lpstat|lpadmin|cancel)"'
benign_re+='|path="/org/freedesktop/NetworkManager".*interface="org\.freedesktop\.DBus\.Properties".*member="GetAll".*label="snap\.cups\.cups-browsed"'
benign_re+='|operation="capable".*profile="snap\.cups\.cupsd".*comm="usb".*capname="net_admin"'
denials=$(journalctl -b --no-pager --since "$TEST_START" 2>/dev/null \
  | grep 'apparmor="DENIED"' \
  | grep -E "$printing_re" \
  | grep -Ev "$benign_re" \
  || true)
if [[ -n "$denials" ]]; then
  printf '%s\n' "$denials" >&2
  fail "AppArmor denials for printing profiles found since $TEST_START"
fi
pass "no AppArmor denials for printing profiles since $TEST_START"

stuck=$(snap run cups.lpstat -o 2>&1 || true)
if [[ -n "$stuck" ]]; then
  printf '%s\n' "$stuck" >&2
  fail "lpstat -o still lists active/stuck jobs"
fi
pass "lpstat -o has no active/stuck jobs"

if (( RUN_RAW == 1 )); then
  info "Raw socket: backend sanity check (section G.3)"
  # The cups snap ships no file backend (its backend directory has beh
  # dnssd driverless driverless-fax http https implicitclass ipp ipps
  # lpd parallel proxy serial snmp socket usb), so file: queues complete
  # with no output. Use the raw socket: backend instead, still skipping
  # IPP/driverless.
  if (exec 3<>"/dev/tcp/127.0.0.1/$RAW_PORT") 2>/dev/null; then
    fail "raw listener port 127.0.0.1:$RAW_PORT is already in use"
  fi
  rm -f "$RAW_OUT"
  # -k keeps the listener alive across the readiness probe and until
  # teardown kills it; stdin is /dev/null so nc does not try to send
  # script input to the printer connection.
  nc -l -k -s 127.0.0.1 -p "$RAW_PORT" </dev/null \
    >"$RAW_OUT" 2>"$WORKDIR/nc.err" &
  RAW_LISTENER_PID=$!
  listener_ready=0
  for (( i = 0; i < 50; i++ )); do
    if ! kill -0 "$RAW_LISTENER_PID" 2>/dev/null; then
      break
    fi
    if nc -z -w 1 127.0.0.1 "$RAW_PORT" >/dev/null 2>&1; then
      listener_ready=1
      break
    fi
    sleep 0.1
  done
  if (( listener_ready == 0 )); then
    cat "$WORKDIR/nc.err" >&2 || true
    fail "raw socket listener did not start on 127.0.0.1:$RAW_PORT"
  fi
  pass "raw socket listener is listening on 127.0.0.1:$RAW_PORT"

  RAW_CREATED=1
  if ! out=$(snap run cups.lpadmin -p "$RAW_QUEUE" -E \
      -v "socket://127.0.0.1:$RAW_PORT" -m raw 2>&1); then
    fail "cups.lpadmin (raw) failed: $out"
  fi
  if ! lpstat_raw=$(snap run cups.lpstat -p "$RAW_QUEUE" 2>&1); then
    fail "cups.lpstat -p (raw) failed: $lpstat_raw"
  fi
  if [[ "$lpstat_raw" != *"$RAW_QUEUE"* ]]; then
    fail "raw queue $RAW_QUEUE not listed by lpstat -p: $lpstat_raw"
  fi
  if ! lp_out=$(printf 'hello\n' | snap run cups.lp -d "$RAW_QUEUE" 2>&1); then
    fail "cups.lp (raw) failed: $lp_out"
  fi
  printf '  %s\n' "$lp_out"

  deadline=$((SECONDS + JOB_TIMEOUT))
  raw_done=0
  raw_stuck=""
  while (( SECONDS < deadline )); do
    raw_stuck=$(snap run cups.lpstat -o "$RAW_QUEUE" 2>&1 || true)
    if [[ -s "$RAW_OUT" && -z "$raw_stuck" ]]; then
      raw_done=1
      break
    fi
    sleep 0.5
  done
  if (( raw_done == 0 )); then
    echo "lpstat -o $RAW_QUEUE: ${raw_stuck:-<empty>}" >&2
    if [[ -e "$RAW_OUT" ]]; then
      echo "raw output exists: yes ($(wc -c < "$RAW_OUT" | tr -d ' ') bytes)" >&2
    else
      echo "raw output exists: no" >&2
    fi
    cat "$WORKDIR/nc.err" >&2 || true
    fail "raw socket: job did not produce $RAW_OUT (check socket backend and cupsd error log)"
  fi
  if ! printf 'hello\n' | cmp -s - "$RAW_OUT"; then
    echo "raw output content:" >&2
    cat "$RAW_OUT" >&2 || true
    fail "raw socket: output content did not match 'hello'"
  fi
  pass "raw socket queue produced $RAW_OUT with expected content"

  snap run cups.cancel -a "$RAW_QUEUE" >/dev/null 2>&1 || true
  snap run cups.lpadmin -x "$RAW_QUEUE" >/dev/null 2>&1 || true
  RAW_CREATED=0
fi

info "Tearing down test queues and emulator"
teardown
lpstat_t=""
lpstat_rc=0
lpstat_t=$(snap run cups.lpstat -t 2>&1) || lpstat_rc=$?
# lpstat -t exits 1 when no destinations exist ("No destinations added.")
# even though the scheduler is healthy; only fail on real errors.
if [[ -z "$lpstat_t" ]]; then
  fail "cups.lpstat -t produced no output after teardown (rc=$lpstat_rc)"
fi
if [[ "$lpstat_t" == *"scheduler is not running"* || "$lpstat_t" == *"Unable to connect to server"* ]]; then
  printf '%s\n' "$lpstat_t" >&2
  fail "cups scheduler is not reachable after teardown"
fi
if (( lpstat_rc != 0 )) && [[ "$lpstat_t" != *"No destinations added"* ]]; then
  printf '%s\n' "$lpstat_t" >&2
  fail "cups.lpstat -t failed after teardown (rc=$lpstat_rc)"
fi
if [[ "$lpstat_t" != *"scheduler is running"* && "$lpstat_t" != *"No destinations added"* ]]; then
  printf '%s\n' "$lpstat_t" >&2
  fail "cups.lpstat -t did not report a running scheduler after teardown"
fi
if grep -Eq "(^|[[:space:]])($QUEUE|$RAW_QUEUE)([[:space:]]|$)" <<< "$lpstat_t"; then
  printf '%s\n' "$lpstat_t" >&2
  fail "test queues still present after teardown"
fi
pass "test queues removed and ippeveprinter stopped"

echo "ALL PRINT CHECKS PASSED"
