#!/bin/bash
# Release tag helpers (origin): binary [short-sha] | exists <tag> | package
set -euo pipefail

cd "$(dirname "$0")/.."
[ -f Upstream.versions ] || { echo "[!] Repository root not found. Run this script from a full checkout of the repository." >&2; exit 1; }

remote_tags() { git ls-remote --tags --refs origin | sed 's|.*refs/tags/||'; }

case "${1:-}" in
    binary)
        ref=${2:-$(git rev-parse --short=12 HEAD)}
        prefix="xcframework.$ref."
        last=$(remote_tags | { grep -E "^${prefix//./\\.}[0-9]+$" || true; } | sed "s|^$prefix||" | sort -n | tail -1)
        echo "$prefix$((${last:-0} + 1))" ;;
    exists)
        tag=${2:-}
        [ -n "$tag" ] || { echo "Usage: $0 exists <tag>" >&2; exit 1; }
        rc=0
        git ls-remote --exit-code --tags origin "refs/tags/$tag" >/dev/null || rc=$?
        case "$rc" in
            0) exit 0 ;;
            2) exit 1 ;;
            *) echo "[!] Could not list tags on origin (git exited $rc)." >&2; exit "$rc" ;;
        esac ;;
    package)
        last=$(remote_tags | { grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' || true; } | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)
        if [ -z "$last" ]; then
            echo "0.1.0"
        else
            IFS=. read -r major minor patch <<<"$last"
            echo "$major.$minor.$((patch + 1))"
        fi ;;
    *)
        echo "Usage: $0 binary [short-sha] | exists <tag> | package" >&2; exit 1 ;;
esac
