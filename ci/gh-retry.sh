#!/usr/bin/env bash
# Run a gh command, retrying transient GitHub API/network failures.
#
# Retries HTTP 5xx, 429/408, rate limits and connection/TLS errors with
# exponential backoff. Other failures (401/403 permissions, 404, 422,
# bad arguments) fail at once so real errors stay visible.
#
# Environment:
#   GH_RETRY_ATTEMPTS  total attempts (default 6)
#   GH_RETRY_DELAY     initial delay seconds (default 5)
#   GH_RETRY_MAX_DELAY maximum delay seconds (default 60)
set -euo pipefail

if [ "$#" -eq 0 ]; then
    echo "usage: $0 <gh args...>" >&2
    exit 2
fi

attempts=${GH_RETRY_ATTEMPTS:-6}
base_delay=${GH_RETRY_DELAY:-5}
max_delay=${GH_RETRY_MAX_DELAY:-60}
for value in "$attempts" "$base_delay" "$max_delay"; do
    case "$value" in
        ''|*[!0-9]*)
            echo "gh-retry: delay/attempt settings must be non-negative integers" >&2
            exit 2
            ;;
    esac
done
[ "$attempts" -ge 1 ] || attempts=1

is_transient() {
    local err=$1
    grep -Eiq \
        -e 'HTTP 5[0-9][0-9]' \
        -e 'HTTP 429' \
        -e 'HTTP 408' \
        -e 'rate limit' \
        -e 'too many requests' \
        -e 'timed out|timeout' \
        -e 'connection reset|connection refused|connection closed' \
        -e 'client connection lost' \
        -e 'unexpected EOF|EOF' \
        -e 'broken pipe|socket hang up' \
        -e 'TLS handshake' \
        -e 'temporary failure in name resolution|could not resolve host|no such host' \
        -e 'network is unreachable' \
        -e 'bad gateway|service unavailable|gateway timeout' \
        -e 'internal server error' \
        <<<"$err"
}

out=$(mktemp)
err=$(mktemp)
trap 'rm -f "$out" "$err"' EXIT

attempt=1
delay=$base_delay
while :; do
    : >"$out"
    : >"$err"
    status=0
    gh "$@" >"$out" 2>"$err" || status=$?

    if [ "$status" -eq 0 ]; then
        cat "$out"
        cat "$err" >&2
        exit 0
    fi

    error_text=$(cat "$err")
    if [ -s "$out" ]; then
        sed 's/^/gh-retry: stdout: /' "$out" >&2
    fi
    if [ -n "$error_text" ]; then
        printf '%s\n' "$error_text" >&2
    fi

    if [ "$attempt" -ge "$attempts" ] || ! is_transient "$error_text"; then
        echo "gh-retry: failing after $attempt attempt(s): gh $*" >&2
        exit "$status"
    fi

    echo "gh-retry: attempt $attempt/$attempts failed; retrying in ${delay}s: gh $*" >&2
    if [ "$delay" -gt 0 ]; then
        sleep "$delay"
    fi
    attempt=$((attempt + 1))
    delay=$((delay * 2))
    if [ "$delay" -gt "$max_delay" ]; then
        delay=$max_delay
    fi
done
