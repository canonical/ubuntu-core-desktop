#!/usr/bin/env bash
#
# waysem-build-inputs.sh - build/cache the two snap inputs needed by
# "build.sh --waysem" (docs/waysem-testing.md):
#
#   snaps/waysem.snap         the waysem snap (bus daemon, shim, adapters,
#                             shell publisher) built from the sibling waysem
#                             checkout (../waysem by default, or
#                             $WAYSEM_REPO / --waysem-repo)
#   snaps/waysem-snapd.snap   the snapd snap built from the
#                             ubuntu-core-desktop-snapd fork's
#                             waysem-instrumentation branch
#
# Existing files are reused unless --force is given (or the cached file is
# missing/invalid). --waysem-snap and --snapd-snap copy prebuilt snaps
# instead of building. This script never boots a VM.
#
# Usage:
#   ./tools/waysem-build-inputs.sh [options]
#
# Options:
#   --snaps-dir DIR       cache directory (default: snaps)
#   --waysem-repo DIR     waysem checkout (default: $WAYSEM_REPO or
#                         ../waysem relative to this repository)
#   --waysem-snap FILE    use this prebuilt waysem snap
#   --snapd-source DIR    ubuntu-core-desktop-snapd checkout (default:
#                         local-sources/ubuntu-core-desktop-snapd)
#   --snapd-branch NAME   fork branch to build (default:
#                         waysem-instrumentation)
#   --snapd-snap FILE     use this prebuilt instrumented snapd snap
#   --force               rebuild even when a valid cached snap exists
#   -h, --help            show this help

set -euo pipefail

prog=${0##*/}
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$here/.." && pwd)

snaps_dir=snaps
waysem_repo=${WAYSEM_REPO:-$repo/../waysem}
waysem_snap=""
snapd_source=$repo/local-sources/ubuntu-core-desktop-snapd
snapd_branch=waysem-instrumentation
snapd_snap=""
force=0
worktree=""
tmp_snaps=""

log() { printf '%s: %s\n' "$prog" "$*" >&2; }
die() {
    log "$*"
    exit 1
}

usage() {
    sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while (($#)); do
    case $1 in
        --snaps-dir) snaps_dir=$2; shift 2 ;;
        --waysem-repo) waysem_repo=$2; shift 2 ;;
        --waysem-snap) waysem_snap=$2; shift 2 ;;
        --snapd-source) snapd_source=$2; shift 2 ;;
        --snapd-branch) snapd_branch=$2; shift 2 ;;
        --snapd-snap) snapd_snap=$2; shift 2 ;;
        --force) force=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown argument: $1 (try --help)" ;;
    esac
done

[[ ${snaps_dir} = /* ]] || snaps_dir="${repo}/${snaps_dir}"
[[ ${waysem_repo} = /* ]] || waysem_repo="${repo}/${waysem_repo}"
[[ ${snapd_source} = /* ]] || snapd_source="${repo}/${snapd_source}"
mkdir -p "${snaps_dir}/.build-state"

cleanup() {
    local rc=$?
    if [[ -n ${worktree} ]]; then
        git -C "${snapd_source}" worktree remove --force "${worktree}" >/dev/null 2>&1 || true
    fi
    if [[ -n ${tmp_snaps} ]]; then
        rm -rf "${tmp_snaps}"
    fi
    exit "${rc}"
}
trap cleanup EXIT

check_waysem_snap() {
    local snap=$1 hits
    [[ -f ${snap} ]] || return 1
    hits=$(unsquashfs -cat "${snap}" meta/snap.yaml 2>/dev/null |
        grep -cx 'name: waysem' || true)
    ((hits > 0)) || return 1
    hits=$(unsquashfs -l "${snap}" 2>/dev/null |
        grep -c 'bin/waysem-bus$' || true)
    ((hits > 0))
}

check_snapd_snap() {
    local snap=$1 hits
    [[ -f ${snap} ]] || return 1
    hits=$(unsquashfs -cat "${snap}" usr/lib/snapd/snap-exec 2>/dev/null |
        grep -c 'WAYSEM' || true)
    ((hits > 0))
}

# --- waysem snap ------------------------------------------------------
waysem_target="${snaps_dir}/waysem.snap"
if [[ -n ${waysem_snap} ]]; then
    check_waysem_snap "${waysem_snap}" ||
        die "--waysem-snap ${waysem_snap} is not a valid waysem snap"
    cp -f "${waysem_snap}" "${waysem_target}"
    log "using prebuilt waysem snap ${waysem_snap}"
elif ((force)) || ! check_waysem_snap "${waysem_target}"; then
    if [[ -x ${waysem_repo}/snap/build.sh ]]; then
        log "building the waysem snap from ${waysem_repo}"
        "${waysem_repo}/snap/build.sh"
        built=""
        for f in "${waysem_repo}/snap/build"/waysem_*_amd64.snap; do
            [[ -f ${f} ]] || continue
            if [[ -z ${built} || ${f} -nt ${built} ]]; then
                built="${f}"
            fi
        done
        [[ -n ${built} ]] || die "waysem snap build produced no snap under ${waysem_repo}/snap/build"
        check_waysem_snap "${built}" || die "built waysem snap is invalid: ${built}"
        cp -f "${built}" "${waysem_target}"
        log "cached ${waysem_target} from ${built}"
    elif [[ -f ${waysem_repo}/snap/build/waysem_0.1.0_amd64.snap ]]; then
        cp -f "${waysem_repo}/snap/build/waysem_0.1.0_amd64.snap" "${waysem_target}"
        log "cached ${waysem_target} from ${waysem_repo}"
    else
        die "waysem snap not found: ${waysem_target} (and ${waysem_repo}/snap/build.sh is unavailable)"
    fi
else
    log "using cached ${waysem_target}"
fi

# --- instrumented snapd snap -----------------------------------------
snapd_target="${snaps_dir}/waysem-snapd.snap"
if [[ -n ${snapd_snap} ]]; then
    check_snapd_snap "${snapd_snap}" ||
        die "--snapd-snap ${snapd_snap} does not carry the waysem switch"
    cp -f "${snapd_snap}" "${snapd_target}"
    log "using prebuilt instrumented snapd snap ${snapd_snap}"
elif ((force)) || ! check_snapd_snap "${snapd_target}"; then
    [[ -d ${snapd_source} ]] || die "snapd source checkout not found: ${snapd_source}"
    git -C "${snapd_source}" rev-parse --git-dir >/dev/null 2>&1 ||
        die "snapd source is not a git repository: ${snapd_source}"
    commit=$(git -C "${snapd_source}" rev-parse --verify --quiet \
        "refs/heads/${snapd_branch}^{commit}") ||
        die "branch ${snapd_branch} not found in ${snapd_source}; check it out/fetch it or pass --snapd-snap"
    if git -C "${snapd_source}" rev-parse --verify --quiet \
        "refs/heads/desktop/26^{commit}" >/dev/null &&
        ! git -C "${snapd_source}" merge-base --is-ancestor desktop/26 "${commit}"; then
        die "branch ${snapd_branch} is not based on desktop/26; rebase it before building (a stale snapd can fail seeding newer snaps)"
    fi
    worktree="${snaps_dir}/.build-state/waysem-snapd-src"
    git -C "${snapd_source}" worktree remove --force "${worktree}" >/dev/null 2>&1 || true
    rm -rf "${worktree}"
    git -C "${snapd_source}" worktree add --detach "${worktree}" "${commit}"
    tmp_snaps="${snaps_dir}/.build-state/waysem-snapd-build"
    rm -rf "${tmp_snaps}"
    mkdir -p "${tmp_snaps}"
    log "building instrumented snapd from ${snapd_source} ${snapd_branch} (${commit:0:12})"
    "${repo}/build-snap.sh" ubuntu-core-desktop-snapd \
        --source-dir "${worktree}" --snaps-dir "${tmp_snaps}" --force
    check_snapd_snap "${tmp_snaps}/snapd.snap" ||
        die "built snapd snap does not carry the waysem switch"
    cp -f "${tmp_snaps}/snapd.snap" "${snapd_target}"
    log "cached ${snapd_target} from ${snapd_branch} ${commit:0:12}"
else
    log "using cached ${snapd_target}"
fi

{
    printf 'waysem_snap %s sha256 %s\n' "${waysem_target}" \
        "$(sha256sum "${waysem_target}" | cut -d' ' -f1)"
    printf 'waysem_repo %s commit %s\n' "${waysem_repo}" \
        "$(git -C "${waysem_repo}" rev-parse HEAD 2>/dev/null || echo unknown)"
    printf 'snapd_snap %s sha256 %s\n' "${snapd_target}" \
        "$(sha256sum "${snapd_target}" | cut -d' ' -f1)"
    if [[ -n ${snapd_snap} ]]; then
        printf 'snapd_source prebuilt %s\n' "${snapd_snap}"
    else
        printf 'snapd_source %s branch %s commit %s\n' "${snapd_source}" \
            "${snapd_branch}" \
            "$(git -C "${snapd_source}" rev-parse "refs/heads/${snapd_branch}^{commit}" 2>/dev/null || echo unknown)"
    fi
} > "${snaps_dir}/.build-state/waysem-inputs.txt"

log "ready: ${waysem_target} ${snapd_target}"
