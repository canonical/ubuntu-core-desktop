#!/bin/bash
#
# Build a preseed-capable ubuntu-image from pinned upstream sources.
#
# WHY THIS EXISTS
# ---------------
# Stock ubuntu-image matches every local snap passed with --snap against
# the Store by sha3-384 digest (snapd image.deriveInfoForLocalSnaps ->
# seedwriter.DeriveSideInfo). If a byte-identical revision has ever been
# uploaded, the seed silently carries that revision's snap-declaration
# and snapd applies DECLARATION POLICY: at first boot that can wedge
# seeding (see 20261201-store-assertions-deny-polkit-wedge-seeding.md),
# and with --preseed it fails the build instead.
#
# This script clones pinned ubuntu-image + snapd sources, applies the
# patches in tools/preseed-builder/patches (a --keep-local-snaps-unasserted
# flag that keeps local --snap inputs unasserted, and fstab writable bind
# mounts in the preseed chroot so interfaces like polkit accept their
# plugs), and builds the binary. Only builds that use build.sh --preseed
# need it; stock ubuntu-image keeps building normal images.
#
# Usage:
#   tools/preseed-builder/build.sh            # build into dev/preseed-builder
#   tools/preseed-builder/build.sh --install  # ... and install it (needs sudo)
#   tools/preseed-builder/build.sh --force    # rebuild even if the stamp matches
#
# The tree lives under dev/ (gitignored) so `rm -rf build` does not
# remove it. Go's caches are inherited from the environment; set
# GOCACHE/GOMODCACHE if the defaults are not where you want them.
#
# Deliberately NOT set here: any machine-local path or cache variable.
# Other developers and build hosts must get the same result from a plain
# checkout.
set -euo pipefail

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
self_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work="${repo_dir}/dev/preseed-builder"
ui_dir="${work}/ubuntu-image"
snapd_dir="${work}/snapd"
bin_dir="${work}/bin"
stamp_file="${work}/stamp"
install_path="${UCD_UBUNTU_IMAGE_INSTALL_PATH:-/usr/local/libexec/ubuntu-core-desktop/ubuntu-image}"

do_install=0
force=0
for arg in "$@"; do
    case "$arg" in
        --install) do_install=1 ;;
        --force) force=1 ;;
        -h|--help)
            sed -n '2,40p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "unknown argument: ${arg}" >&2
            echo "usage: $0 [--install] [--force]" >&2
            exit 2
            ;;
    esac
done

# shellcheck source=pinned
. "${self_dir}/pinned"
: "${UBUNTU_IMAGE_TAG:?pinned file must set UBUNTU_IMAGE_TAG}"
: "${SNAPD_COMMIT:?pinned file must set SNAPD_COMMIT}"

patch_digest=$(cat "${self_dir}"/patches/*.patch | sha256sum | cut -d' ' -f1)
stamp="${UBUNTU_IMAGE_TAG} ${SNAPD_COMMIT} ${patch_digest}"

need_build=1
if (( force == 0 )) && [[ -x "${bin_dir}/ubuntu-image" ]] && [[ -f ${stamp_file} ]]; then
    if [[ "$(cat "${stamp_file}")" == "${stamp}" ]]; then
        need_build=0
    fi
fi

if (( need_build == 1 )); then
    command -v go > /dev/null || {
        echo "ERROR: go is not installed; it is needed to build ubuntu-image." >&2
        exit 1
    }
    command -v git > /dev/null || {
        echo "ERROR: git is not installed." >&2
        exit 1
    }

    mkdir -p "${work}" "${bin_dir}"

    echo "==> ubuntu-image ${UBUNTU_IMAGE_TAG}"
    if [[ -d ${ui_dir}/.git ]]; then
        git -C "${ui_dir}" fetch --quiet --depth 1 origin \
            "refs/tags/${UBUNTU_IMAGE_TAG}:refs/tags/${UBUNTU_IMAGE_TAG}"
        git -C "${ui_dir}" checkout --quiet --force "${UBUNTU_IMAGE_TAG}"
        git -C "${ui_dir}" clean -qfd
    else
        git clone --quiet --depth 1 --branch "${UBUNTU_IMAGE_TAG}" \
            https://github.com/canonical/ubuntu-image "${ui_dir}"
    fi

    echo "==> snapd ${SNAPD_COMMIT}"
    if [[ -d ${snapd_dir}/.git ]]; then
        git -C "${snapd_dir}" checkout --quiet --force .
        git -C "${snapd_dir}" clean -qfd
        if ! git -C "${snapd_dir}" cat-file -e "${SNAPD_COMMIT}^{commit}" 2> /dev/null; then
            git -C "${snapd_dir}" fetch --quiet --filter=blob:none origin
        fi
        git -C "${snapd_dir}" checkout --quiet --force "${SNAPD_COMMIT}"
    else
        # ubuntu-image pins a snapd commit, not a tag: a shallow clone of
        # the default branch does not contain it, so clone without blobs
        # and check the commit out (blobs are fetched on demand).
        git clone --quiet --filter=blob:none --no-checkout \
            https://github.com/canonical/snapd "${snapd_dir}"
        git -C "${snapd_dir}" checkout --quiet --force "${SNAPD_COMMIT}"
    fi

    echo "==> applying patches"
    git -C "${snapd_dir}" apply \
        "${self_dir}/patches/0001-snapd-image-keep-local-snaps-unasserted.patch"
    git -C "${ui_dir}" apply \
        "${self_dir}/patches/0002-ubuntu-image-keep-local-snaps-unasserted-flag.patch"
    git -C "${snapd_dir}" apply \
        "${self_dir}/patches/0003-snapd-image-preseed-mount-writable-fstab.patch"

    echo "==> building"
    ( cd "${ui_dir}"
      go mod edit -replace "github.com/snapcore/snapd=../snapd"
      CGO_ENABLED=0 go build -o "${bin_dir}/ubuntu-image" ./cmd/ubuntu-image )

    if ! "${bin_dir}/ubuntu-image" snap --help 2>&1 \
        | grep -q -- '--keep-local-snaps-unasserted'; then
        echo "ERROR: built binary lacks --keep-local-snaps-unasserted" >&2
        exit 1
    fi
    printf '%s\n' "${stamp}" > "${stamp_file}"
    echo "==> built ${bin_dir}/ubuntu-image"
else
    echo "==> ${bin_dir}/ubuntu-image is up to date (${stamp})"
fi

if (( do_install == 1 )); then
    echo "==> installing ${install_path} (root-owned)"
    sudo install -D -o root -g root -m 0755 \
        "${bin_dir}/ubuntu-image" "${install_path}"
    if ! sudo "${install_path}" snap --help 2>&1 \
        | grep -q -- '--keep-local-snaps-unasserted'; then
        echo "ERROR: installed binary lacks --keep-local-snaps-unasserted" >&2
        exit 1
    fi
    echo "==> installed: build.sh --preseed will use it"
fi
