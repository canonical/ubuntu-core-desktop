#!/usr/bin/env bash
# shellcheck disable=SC2016  # container-side scripts are intentionally single-quoted
# Validate a built toolbox image store with rootless Podman on the host.
# This does not test strict snap confinement (see README.md).
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

store="${REPO_ROOT}/build/toolbox-image/storage"
work_dir=""
image_ref="localhost/ubuntu-toolbox:26.04"

die() {
    printf 'validate.sh: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<EOF
Usage: $0 [--store DIR] [--work-dir DIR]

Validate a built toolbox image store with rootless Podman:
  - localhost/ubuntu-toolbox:26.04 is visible as a read-only image
  - image contents, locale, apt, sudo and non-root writes work offline
  - container upper layers are created in the user's own storage
  - the additional image store is not modified and cannot be removed from
  - the image store stays usable for a second container run

Options:
  --store DIR     containers/storage image store (default: build/toolbox-image/storage)
  --work-dir DIR  Scratch directory for test storage/config; default: mktemp -d
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --store)
            [ "$#" -ge 2 ] || die "--store needs a value"
            store="$2"
            shift 2
            ;;
        --work-dir)
            [ "$#" -ge 2 ] || die "--work-dir needs a value"
            work_dir="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "unknown argument: $1 (try --help)"
            ;;
    esac
done

if [ -n "${FAKEROOTKEY:-}" ] ||
    printf '%s\n' "${LD_PRELOAD:-}" | grep -q 'libfakeroot'; then
    die "refusing to run under fakeroot"
fi
for tool in podman fuse-overlayfs jq sha256sum sort find awk; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done
[ -d "$store" ] || die "store directory not found: $store"
[ -f "$store/overlay-images/images.json" ] || die "not an image store: $store"
store="$(cd -- "$store" && pwd -P)"

owned_work=0
if [ -z "$work_dir" ]; then
    work_dir="$(mktemp -d "${TMPDIR:-/tmp}/toolbox-validate.XXXXXX")"
    owned_work=1
else
    mkdir -p "$work_dir"
    work_dir="$(cd -- "$work_dir" && pwd -P)"
fi
cleanup() {
    if [ "$owned_work" -eq 1 ]; then
        rm -rf -- "$work_dir"
    fi
}
trap cleanup EXIT

mkdir -p "$work_dir/graphroot" "$work_dir/runroot"
chmod g-s "$work_dir" "$work_dir/graphroot" "$work_dir/runroot" 2>/dev/null || true

cat > "$work_dir/storage.conf" <<EOF
[storage]
driver = "overlay"
graphroot = "$work_dir/graphroot"
runroot = "$work_dir/runroot"

[storage.options]
additionalimagestores = ["$store"]

[storage.options.overlay]
skip_mount_home = "true"
mount_program = "$(command -v fuse-overlayfs)"
force_mask = "shared"
EOF
cat > "$work_dir/containers.conf" <<EOF
[containers]
keyring = false

[engine]
cgroup_manager = "cgroupfs"
events_logger = "file"
lock_type = "file"
EOF

export CONTAINERS_STORAGE_CONF="$work_dir/storage.conf"
export CONTAINERS_CONF="$work_dir/containers.conf"
unset CONTAINERS_GRAPHROOT CONTAINERS_RUNROOT CONTAINERS_STORAGE_DRIVER || true
podman_cmd=(podman --cgroup-manager=cgroupfs)

store_meta() {
    find "$store" -printf '%y %m %s %T@ %p\n' | LC_ALL=C sort
    find "$store" -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum
}
store_meta > "$work_dir/store-before"

printf '==> images\n'
"${podman_cmd[@]}" images --all
image_id="$("${podman_cmd[@]}" image inspect "$image_ref" --format '{{.Id}}')"
ro_flag="$("${podman_cmd[@]}" images --format '{{.ReadOnly}}' "$image_ref")"
[ "$ro_flag" = "true" ] || die "$image_ref is not listed read-only"
image_layer="$(jq -r --arg id "$image_id" \
    '.[] | select(.id == $id) | .layer' "$store/overlay-images/images.json")"
[ -n "$image_layer" ] || die "cannot resolve layer for $image_ref"

printf '==> offline image checks\n'
"${podman_cmd[@]}" run --rm --network=none "$image_ref" /bin/sh -c '
set -eu
grep -qx "VERSION_ID=\"26.04\"" /etc/os-release
test "$LANG" = "en_US.UTF-8"
/bin/true
stat -c "%a:%u:%g" /usr/bin/sudo.ws | grep -qx "4755:0:0"
stat -c "%a:%u:%g" /usr/bin/passwd | grep -qx "4755:0:0"
stat -c "%a:%u:%g" /etc/shadow | grep -qx "640:0:42"
stat -c "%a:%u:%g" /etc/sudoers | grep -qx "440:0:0"
test -f /.containersetupdone
locale -a | grep -qi "^en_US\.utf8$"
test "$(locale charmap)" = "UTF-8"
dpkg -s sudo locales >/dev/null
apt-get install -y sudo | grep -q "already the newest version"
printf "ubuntu ALL=(ALL) NOPASSWD:ALL\n" > /etc/sudoers.d/90-validate
chmod 440 /etc/sudoers.d/90-validate
su -s /bin/sh ubuntu -c "
  test \"\$(id -u)\" = 1000
  echo user-ok > /tmp/userfile
  test \"\$(stat -c %a:%u:%g /tmp/userfile)\" = 664:1000:1000
  echo home-ok > /home/ubuntu/f
  test \"\$(stat -c %a:%u:%g /home/ubuntu/f)\" = 664:1000:1000
  test \"\$(sudo -n id -u)\" = 0
"
'

printf '==> non-root direct run and keep-id userns\n'
"${podman_cmd[@]}" run --rm --network=none --user 1000:1000 "$image_ref" \
    /bin/sh -c '
set -eu
test "$(stat -c %a:%u:%g /usr/bin/sudo.ws)" = 4755:0:0
echo direct > /tmp/direct
test "$(stat -c %a:%u:%g /tmp/direct)" = 644:1000:1000
'
"${podman_cmd[@]}" run --rm --network=none --userns keep-id:size=65536 "$image_ref" \
    /bin/sh -c 'test "$(stat -c %a:%u:%g /usr/bin/sudo.ws)" = 4755:0:0'

printf '==> container upper layer is written to user storage\n'
"${podman_cmd[@]}" create --name toolbox-validate-write "$image_ref" \
    /bin/sh -c 'echo offline-write > /tmp/upper-file' >/dev/null
"${podman_cmd[@]}" start -a toolbox-validate-write >/dev/null
upper_dir="$("${podman_cmd[@]}" inspect toolbox-validate-write --format '{{.GraphDriver.Data.UpperDir}}')"
[ -f "$upper_dir/tmp/upper-file" ] || die "upper layer file missing under $upper_dir"
grep -qx 'offline-write' "$upper_dir/tmp/upper-file"
"${podman_cmd[@]}" rm -f toolbox-validate-write >/dev/null
"${podman_cmd[@]}" info --format '{{.Store.GraphRoot}}' | grep -qx "$work_dir/graphroot"

printf '==> read-only image cannot be removed\n'
if "${podman_cmd[@]}" rmi "$image_ref" >/dev/null 2>&1; then
    die "rmi of read-only image unexpectedly succeeded"
fi

printf '==> store unchanged\n'
store_meta > "$work_dir/store-after"
diff -u "$work_dir/store-before" "$work_dir/store-after" ||
    die "additional image store was modified"

printf 'OK: %s (%s) validated; store unchanged\n' "$image_ref" "$image_id ($image_layer)"
