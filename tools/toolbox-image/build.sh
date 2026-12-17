#!/usr/bin/env bash
# Build localhost/ubuntu-toolbox:26.04 and a relocatable, read-only
# containers/storage image store for use via additionalimagestores.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

readonly IMAGE_REF="localhost/ubuntu-toolbox:26.04"
readonly BASE_REF="docker.io/library/ubuntu:26.04@sha256:065aa8626841f16057b78b027b464cd59c4fac36c204c72dcbf48d66f5fa8a96"
readonly UBUNTU_SNAPSHOT="20261106T000000Z"
# Fixed timestamp used for reproducible layer contents and tar archives:
# 2026-11-06T00:00:00Z (the base image's OCI creation date).
readonly SOURCE_DATE_EPOCH=1793923200
readonly ARCH="amd64"
readonly NORMALIZED_CREATED="1970-01-01T00:00:00Z"

cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/ubuntu-toolbox-image"
output_dir="$REPO_ROOT/build/toolbox-image"
use_build_cache=1

die() {
    printf 'build.sh: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<EOF
Usage: $0 [--cache-dir DIR] [--output-dir DIR] [--no-cache]

Build $IMAGE_REF and write:
  DIR/storage/                                  relocatable containers/storage image store
  DIR/ubuntu-toolbox-26.04-amd64-store.tar.zst  deterministic tar+zstd of that store
  DIR/ubuntu-toolbox-26.04-amd64-store.tar.zst.sha256
  DIR/package-manifest.txt                      exact installed package versions
  DIR/manifest.txt                              image/layer IDs and input pins

Options:
  --cache-dir DIR   Build cache (base image, podman build layer cache).
                    Default: \$XDG_CACHE_HOME/ubuntu-toolbox-image
  --output-dir DIR  Where to write the store and tarball.
                    Default: <repo>/build/toolbox-image
  --no-cache        Do not use the podman build layer cache.
                    The base image in the cache store is still reused.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --cache-dir)
            [ "$#" -ge 2 ] || die "--cache-dir needs a value"
            cache_dir="$2"
            shift 2
            ;;
        --output-dir)
            [ "$#" -ge 2 ] || die "--output-dir needs a value"
            output_dir="$2"
            shift 2
            ;;
        --no-cache)
            use_build_cache=0
            shift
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

# Never run podman/buildah inside fakeroot: its LD_PRELOAD cannot interpose
# static Go binaries and faked stat data goes stale.
if [ -n "${FAKEROOTKEY:-}" ] ||
    printf '%s\n' "${LD_PRELOAD:-}" | grep -q 'libfakeroot'; then
    die "refusing to run under fakeroot; run this script without fakeroot"
fi

[ "$(uname -m)" = "x86_64" ] || die "only amd64 is built and validated by this script"
umask 022

for tool in podman jq tar zstd sha256sum xargs find; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done
fuse_overlayfs="$(command -v fuse-overlayfs || true)"
[ -n "$fuse_overlayfs" ] || die "fuse-overlayfs is required to build force_mask=shared layers"
[ -c /dev/fuse ] || die "/dev/fuse is required (fuse-overlayfs build store and force_mask)"
[ -r /etc/ssl/certs/ca-certificates.crt ] ||
    die "host CA bundle /etc/ssl/certs/ca-certificates.crt is required for the snapshot HTTPS mirror"

for path in "$cache_dir" "$output_dir"; do
    case "$path" in
        *\"*|*$'\n'*)
            die "unsupported character in path: $path"
            ;;
    esac
done

mkdir -p "$cache_dir" "$output_dir"
cache_dir="$(cd -- "$cache_dir" && pwd -P)"
output_dir="$(cd -- "$output_dir" && pwd -P)"
# Do not let a setgid scratch/cache parent leak mode 2755 into the store.
chmod g-s "$cache_dir" "$output_dir" 2>/dev/null || true

build_store="$cache_dir/podman-build-store"
build_runroot="$cache_dir/podman-build-runroot"
cfg_dir="$cache_dir/config"
mkdir -p "$build_store" "$build_runroot" "$cfg_dir"
chmod g-s "$build_store" "$build_runroot" 2>/dev/null || true

cat > "$cfg_dir/storage.conf" <<EOF
[storage]
driver = "overlay"
graphroot = "$build_store"
runroot = "$build_runroot"

[storage.options.overlay]
skip_mount_home = "true"
mount_program = "$fuse_overlayfs"
force_mask = "shared"
EOF

cat > "$cfg_dir/containers.conf" <<EOF
[containers]
keyring = false

[engine]
cgroup_manager = "cgroupfs"
events_logger = "file"
lock_type = "file"
EOF

# Isolate podman completely from the invoking user's containers config/storage.
export CONTAINERS_STORAGE_CONF="$cfg_dir/storage.conf"
export CONTAINERS_CONF="$cfg_dir/containers.conf"
unset CONTAINERS_GRAPHROOT CONTAINERS_RUNROOT CONTAINERS_STORAGE_DRIVER || true

podman_cmd=(podman --cgroup-manager=cgroupfs)

if ! "${podman_cmd[@]}" image exists "$BASE_REF" >/dev/null 2>&1; then
    printf '==> pulling pinned base image %s\n' "$BASE_REF"
    "${podman_cmd[@]}" pull --platform "linux/$ARCH" "$BASE_REF" ||
        die "failed to pull base image $BASE_REF"
fi

build_flags=(
    build
    --pull=never
    --network=host
    --format=oci
    --timestamp "$SOURCE_DATE_EPOCH"
    --squash-all
    --build-arg "UBUNTU_SNAPSHOT=$UBUNTU_SNAPSHOT"
    -v /etc/ssl/certs/ca-certificates.crt:/run/host-ca.crt:ro
    -t "$IMAGE_REF"
)
if [ "$use_build_cache" -eq 0 ]; then
    build_flags+=(--no-cache)
fi

printf '==> building %s\n' "$IMAGE_REF"
"${podman_cmd[@]}" "${build_flags[@]}" "$SCRIPT_DIR"

tmp_dir="$(mktemp -d "$output_dir/.tmp.XXXXXX")"
trap 'rm -rf -- "$tmp_dir"' EXIT
chmod g-s "$tmp_dir" 2>/dev/null || true
mkdir -p "$tmp_dir/store" "$tmp_dir/runroot"
chmod g-s "$tmp_dir/store" "$tmp_dir/runroot" 2>/dev/null || true

printf '==> exporting image into fresh image store\n'
"${podman_cmd[@]}" save --format=oci-archive \
    -o "$tmp_dir/image.oci.tar" "$IMAGE_REF"

cat > "$tmp_dir/storage.conf" <<EOF
[storage]
driver = "overlay"
graphroot = "$tmp_dir/store"
runroot = "$tmp_dir/runroot"

[storage.options.overlay]
skip_mount_home = "true"
mount_program = "$fuse_overlayfs"
force_mask = "shared"
EOF
export CONTAINERS_STORAGE_CONF="$tmp_dir/storage.conf"
"${podman_cmd[@]}" load -i "$tmp_dir/image.oci.tar" >/dev/null

store="$tmp_dir/store"
loaded_refs="$("${podman_cmd[@]}" images --format '{{.Repository}}:{{.Tag}}')"
[ "$loaded_refs" = "$IMAGE_REF" ] ||
    die "unexpected images in output store: $loaded_refs"

# Keep only the containers/storage image/layer store data needed by a
# read-only additionalimagestores consumer.
rm -rf -- \
    "$store/db.sql" \
    "$store/defaultNetworkBackend" \
    "$store/libpod" \
    "$store/networks" \
    "$store/overlay-containers" \
    "$store/volumes" \
    "$store/storage.lock" \
    "$store/userns.lock"
rm -rf -- "$store/overlay/tempdirs"

layer_id="$(jq -r '.[0].layer' "$store/overlay-images/images.json")"

# containers/storage generates a random 26-character overlay link ID for each
# layer. Derive it deterministically from the layer ID so the store and tar
# archive are reproducible.
link_id="$(printf '%s' "$layer_id" | cut -c1-26 | tr '[:lower:]' '[:upper:]')"
[ "${#link_id}" -eq 26 ] || die "unexpected layer ID length: $layer_id"
link_file="$store/overlay/$layer_id/link"
[ -f "$link_file" ] || die "missing layer link file: $link_file"
old_link="$(cat "$link_file")"
if [ "$old_link" != "$link_id" ]; then
    [ -L "$store/overlay/l/$old_link" ] ||
        die "missing overlay link symlink for $old_link"
    rm -f -- "$store/overlay/l/$old_link" "$store/overlay/l/$link_id"
    ln -s "../$layer_id/diff" "$store/overlay/l/$link_id"
    printf '%s' "$link_id" > "$link_file"
fi

# Normalize metadata timestamps so metadata files are reproducible.
for json in "$store/overlay-images/images.json" "$store/overlay-layers/layers.json"; do
    jq --arg ts "$NORMALIZED_CREATED" 'map(.created = $ts)' "$json" \
        > "$json.tmp"
    mv -- "$json.tmp" "$json"
done

# Read-only lock files contain random last-writer IDs; an empty file is the
# documented valid initial state and keeps the artifact deterministic.
for lock in "$store"/overlay-images/*.lock "$store"/overlay-layers/*.lock; do
    [ -e "$lock" ] && : > "$lock"
done

# World-readable a+rX (including the layer files extracted with force_mask,
# which are already 0755 on disk but owned through subuid mappings). Do this
# inside the rootless user namespace so subuid-owned files can be chmod-ed;
# chmod does not disturb the user.containers.override_stat xattrs.
if [ "$(id -u)" -eq 0 ]; then
    chmod -R a+rX "$store"
    find "$store" -name '*.lock' -exec chmod a+r {} +
    chmod g-s "$store"
else
    unshare_cmd=(
        env -u CONTAINERS_STORAGE_CONF CONTAINERS_CONF="$cfg_dir/containers.conf"
        podman --cgroup-manager=cgroupfs unshare
    )
    "${unshare_cmd[@]}" chmod -R a+rX "$store"
    "${unshare_cmd[@]}" find "$store" -name '*.lock' -exec chmod a+r {} +
    chmod g-s "$store"
fi

# Sanity-check the store layout and readability before publishing it.
[ -f "$store/overlay-images/images.json" ] || die "missing images.json"
[ -f "$store/overlay-images/images.lock" ] || die "missing images.lock"
[ -f "$store/overlay-layers/layers.json" ] || die "missing layers.json"
[ -f "$store/overlay-layers/layers.lock" ] || die "missing layers.lock"
unreadable="$(find "$store" \( -type d -o -type f \) ! -perm -o=r -print -quit)"
[ -z "$unreadable" ] || die "store entry not world-readable: $unreadable"
dir_no_x="$(find "$store" -type d ! -perm -o=x -print -quit)"
[ -z "$dir_no_x" ] || die "store directory not world-traversable: $dir_no_x"

image_id="$(jq -r '.[0].id' "$store/overlay-images/images.json")"
diff_path="$store/overlay/$layer_id/diff"
[ -f "$diff_path/var/lib/dpkg/status" ] || die "missing dpkg status in image layer"
[ -f "$diff_path/.containersetupdone" ] || die "missing /.containersetupdone in image"
[ -f "$diff_path/usr/lib/locale/locale-archive" ] || die "missing locale archive in image"

final_store="$output_dir/storage"
if [ -e "$final_store" ]; then
    chmod -R u+w "$final_store" 2>/dev/null || true
    rm -rf -- "$final_store"
fi
mv -- "$store" "$final_store"

# Exact installed package list. dpkg status fields occur as a stanza; print
# installed packages sorted by name.
awk '
    /^Package: / { pkg = $2 }
    /^Version: / { ver = $2 }
    /^Status: / { status = $0 }
    /^$/ {
        if (pkg != "" && status == "Status: install ok installed")
            printf "%s=%s\n", pkg, ver
        pkg = ""; ver = ""; status = ""
    }
    END {
        if (pkg != "" && status == "Status: install ok installed")
            printf "%s=%s\n", pkg, ver
    }
' "$final_store/overlay/$layer_id/diff/var/lib/dpkg/status" |
    LC_ALL=C sort > "$output_dir/package-manifest.txt"

tarball_name="ubuntu-toolbox-26.04-$ARCH-store.tar.zst"
tarball="$output_dir/$tarball_name"
printf '==> writing %s\n' "$tarball_name"
tar --sort=name \
    --mtime="@$SOURCE_DATE_EPOCH" \
    --owner=0 --group=0 --numeric-owner \
    --format=posix \
    --pax-option='exthdr.name=%d/PaxHeaders/%f,delete=atime,delete=ctime' \
    --xattrs --xattrs-include='*' \
    -C "$final_store" -cf - . |
    zstd -q -19 -T1 -f -o "$tmp_dir/store.tar.zst"
mv -- "$tmp_dir/store.tar.zst" "$tarball"
(
    cd -- "$output_dir"
    sha256sum "$tarball_name" > "$tarball_name.sha256"
)

store_bytes="$(du -sb "$final_store" | awk '{print $1}')"
tar_bytes="$(stat -c %s "$tarball")"
cat > "$output_dir/manifest.txt" <<EOF
image=$IMAGE_REF
image_id=$image_id
layer_id=$layer_id
base_image=$BASE_REF
ubuntu_snapshot=$UBUNTU_SNAPSHOT
source_date_epoch=$SOURCE_DATE_EPOCH
arch=$ARCH
store_bytes=$store_bytes
tarball=$tarball_name
tarball_bytes=$tar_bytes
tarball_sha256=$(awk '{print $1}' "$output_dir/$tarball_name.sha256")
EOF

printf '==> done\n'
printf '    store:   %s\n' "$final_store"
printf '    tarball: %s (%s bytes)\n' "$tarball" "$tar_bytes"
printf '    sha256:  %s\n' "$(awk '{print $1}' "$output_dir/$tarball_name.sha256")"
