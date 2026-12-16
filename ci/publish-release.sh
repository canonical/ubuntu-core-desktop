#!/usr/bin/env bash
# Publish a set of rolling-release assets safely.
#
# Usage:
#   ci/publish-release.sh --repo OWNER/REPO --tag TAG \
#       [--verify-commit SHA] \
#       [--metadata NAME]... [--prune PATTERN]... \
#       [--] FILE...
#
# FILEs are uploaded under their basenames. --metadata names (which must
# also be in FILE) are removed before anything else changes and uploaded
# last, so a failed publish never leaves stale checksums next to new
# parts. --prune patterns are globs for assets owned by this publisher
# that are not part of the new set (for example an old qcow2 part03 when
# the image now has two parts); they are removed before uploads.
# --verify-commit checks that the release's manifest.txt records this
# commit before changing anything (used by the installer publisher).
#
# All GitHub calls retry transient errors via ci/gh-retry.sh. After
# upload, every asset is checked against the release's size and SHA-256
# digest and re-uploaded if needed.
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
retry="$script_dir/gh-retry.sh"

die() {
    echo "publish-release: $*" >&2
    exit 1
}

usage() {
    sed -n '3,21s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"
}

repo=""
tag=""
verify_commit=""
metadata=()
prune=()
files=()

while [ "$#" -gt 0 ]; do
    case "$1" in
        --repo)
            repo=${2:?--repo requires a value}
            shift 2
            ;;
        --tag)
            tag=${2:?--tag requires a value}
            shift 2
            ;;
        --verify-commit)
            verify_commit=${2:?--verify-commit requires a value}
            shift 2
            ;;
        --metadata)
            metadata+=("${2:?--metadata requires a value}")
            shift 2
            ;;
        --prune)
            prune+=("${2:?--prune requires a value}")
            shift 2
            ;;
        --)
            shift
            files+=("$@")
            break
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            die "unknown option: $1"
            ;;
        *)
            files+=("$1")
            shift
            ;;
    esac
done

[ -n "$repo" ] || die "--repo is required"
[ -n "$tag" ] || die "--tag is required"
[ "${#files[@]}" -gt 0 ] || die "no files to publish"
[ -x "$retry" ] || die "missing retry helper: $retry"

declare -A path_of=()
declare -A size_of=()
declare -A digest_of=()
declare -A is_meta=()
declare -A remote_id=()
declare -A remote_size=()
declare -A remote_digest=()
payload_names=()
metadata_names=()
all_names=()

for file in "${files[@]}"; do
    [ -f "$file" ] || die "not a regular file: $file"
    name=$(basename -- "$file")
    if [ -n "${path_of[$name]:-}" ]; then
        die "duplicate asset name: $name"
    fi
    path_of["$name"]=$file
done

for name_arg in "${metadata[@]}"; do
    name=$(basename -- "$name_arg")
    if [ -z "${path_of[$name]:-}" ]; then
        die "--metadata $name is not in the file list"
    fi
    if [ -n "${is_meta[$name]:-}" ]; then
        die "--metadata $name given more than once"
    fi
    is_meta["$name"]=1
    metadata_names+=("$name")
done

for file in "${files[@]}"; do
    name=$(basename -- "$file")
    if [ -n "${is_meta[$name]:-}" ]; then
        continue
    fi
    payload_names+=("$name")
done
all_names=("${payload_names[@]}" "${metadata_names[@]}")

load_remote_assets() {
    remote_id=()
    remote_size=()
    remote_digest=()
    local out name id size digest
    out=$("$retry" api \
        -H "Accept: application/vnd.github+json" \
        "repos/$repo/releases/tags/$tag" \
        --jq '.assets[] | [.name, (.id|tostring), (.size|tostring), (.digest // "")] | @tsv')
    while IFS=$'\t' read -r name id size digest; do
        [ -n "$name" ] || continue
        remote_id["$name"]=$id
        remote_size["$name"]=$size
        remote_digest["$name"]=$digest
    done <<<"$out"
}

delete_remote_asset() {
    local name=$1
    local id=${remote_id[$1]:-}
    [ -n "$id" ] || return 0
    echo "publish-release: removing stale asset $name"
    local out status=0
    out=$("$retry" api -X DELETE "repos/$repo/releases/assets/$id" 2>&1) || status=$?
    if [ "$status" -ne 0 ]; then
        # A retried delete can see 404 after the first attempt actually
        # succeeded server-side before the API returned an error.
        if [[ "$out" == *"HTTP 404"* ]]; then
            return 0
        fi
        printf '%s\n' "$out" >&2
        return "$status"
    fi
    unset 'remote_id[$name]' 'remote_size[$name]' 'remote_digest[$name]'
}

asset_matches() {
    local name=$1
    local want_size=${size_of[$name]:-}
    local want_digest="sha256:${digest_of[$name]:-}"
    [ -n "$want_size" ] || return 1
    [ "${remote_size[$name]:-}" = "$want_size" ] || return 1
    [ "${remote_digest[$name]:-}" = "$want_digest" ] || return 1
}

upload_asset() {
    local name=$1
    local file=${path_of[$1]}
    echo "publish-release: uploading $name (${size_of[$name]} bytes)"
    "$retry" release upload "$tag" "$file" -R "$repo" --clobber
}

verify_set() {
    load_remote_assets
    local bad=0 name got_size got_digest
    for name in "$@"; do
        if ! asset_matches "$name"; then
            got_size=${remote_size[$name]:-missing}
            got_digest=${remote_digest[$name]:-missing}
            echo "publish-release: mismatch for $name: remote size=$got_size digest=$got_digest, expected size=${size_of[$name]} digest=sha256:${digest_of[$name]}" >&2
            bad=1
        fi
    done
    return "$bad"
}

upload_mismatched() {
    local name
    for name in "$@"; do
        if ! asset_matches "$name"; then
            upload_asset "$name"
        fi
    done
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

load_remote_assets

if [ -n "$verify_commit" ]; then
    if [ -z "${remote_id[manifest.txt]:-}" ]; then
        die "release $tag has no manifest.txt; refusing to publish installer"
    fi
    "$retry" release download "$tag" -R "$repo" -p manifest.txt \
        -D "$work" --clobber
    manifest="$work/manifest.txt"
    [ -f "$manifest" ] || die "manifest.txt not downloaded from $tag"
    got_commit=$(sed -n 's/^commit: //p' "$manifest" | head -1)
    if [ "$got_commit" != "$verify_commit" ]; then
        die "release $tag manifest.txt is for commit ${got_commit:-unknown}, refusing to publish installer for $verify_commit"
    fi
    echo "publish-release: $tag manifest.txt belongs to commit $verify_commit"
fi

for name in "${all_names[@]}"; do
    file=${path_of[$name]}
    size_of["$name"]=$(stat -c %s -- "$file")
    digest_of["$name"]=$(sha256sum -- "$file" | awk '{print $1}')
done

# Remove old metadata first so clients never see old checksums next to
# newly replaced parts.
for name in "${metadata_names[@]}"; do
    delete_remote_asset "$name"
done

# Remove parts (or legacy assets) this publisher owns that are not in
# the new set, e.g. an old part03 after the image shrinks to two parts.
for name in "${!remote_id[@]}"; do
    if [ -n "${size_of[$name]:-}" ]; then
        continue
    fi
    for pattern in "${prune[@]}"; do
        # shellcheck disable=SC2053 # pattern is intentionally a glob
        if [[ "$name" == $pattern ]]; then
            delete_remote_asset "$name"
            break
        fi
    done
done

for name in "${payload_names[@]}"; do
    upload_asset "$name"
done

max_rounds=${PUBLISH_VERIFY_ROUNDS:-3}
case "$max_rounds" in
    ''|*[!0-9]*|0) die "PUBLISH_VERIFY_ROUNDS must be a positive integer" ;;
esac

round=1
while :; do
    if verify_set "${payload_names[@]}"; then
        break
    fi
    if [ "$round" -ge "$max_rounds" ]; then
        die "payload failed verification after $round round(s)"
    fi
    echo "publish-release: re-uploading mismatched payload assets (round $((round + 1))/$max_rounds)"
    upload_mismatched "${payload_names[@]}"
    round=$((round + 1))
done

for name in "${metadata_names[@]}"; do
    upload_asset "$name"
done

round=1
while :; do
    if verify_set "${all_names[@]}"; then
        break
    fi
    if [ "$round" -ge "$max_rounds" ]; then
        die "release verification failed after $round round(s)"
    fi
    echo "publish-release: re-uploading mismatched assets (round $((round + 1))/$max_rounds)"
    upload_mismatched "${all_names[@]}"
    round=$((round + 1))
done

load_remote_assets
unexpected=()
for name in "${!remote_id[@]}"; do
    if [ -n "${size_of[$name]:-}" ]; then
        continue
    fi
    for pattern in "${prune[@]}"; do
        # shellcheck disable=SC2053 # pattern is intentionally a glob
        if [[ "$name" == $pattern ]]; then
            unexpected+=("$name")
            break
        fi
    done
done
if [ "${#unexpected[@]}" -gt 0 ]; then
    die "stale assets still present on $tag: ${unexpected[*]}"
fi

echo "publish-release: published and verified ${#all_names[@]} asset(s) on $tag"
