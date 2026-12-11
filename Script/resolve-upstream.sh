#!/bin/bash
# Usage: ./Script/resolve-upstream.sh [latest|<sha|tag>] [--write]
# stdout is eval-able: MLX_SWIFT_LM_REF=<sha>. Everything else goes to stderr.
set -euo pipefail

cd "$(dirname "$0")/.."
[ -f Upstream.versions ] || { echo "[!] Repository root not found. Run this script from a full checkout of the repository." >&2; exit 1; }

# shellcheck disable=SC1091
source ./Upstream.versions

REQUESTED="" WRITE=0
for arg in "$@"; do
    case "$arg" in
        --write) WRITE=1 ;;
        *) REQUESTED="$arg" ;;
    esac
done

if [ -z "$REQUESTED" ]; then
    REF="$MLX_SWIFT_LM_REF"
elif [ "$REQUESTED" = "latest" ]; then
    REF=$(git ls-remote "$MLX_SWIFT_LM_REPO" refs/heads/main | awk '{print $1}')
elif [[ "$REQUESTED" =~ ^[0-9a-f]{40}$ ]]; then
    REF="$REQUESTED"
else
    TAGS=$(git ls-remote --tags "$MLX_SWIFT_LM_REPO")
    REF=$(awk -v t="refs/tags/$REQUESTED^{}" '$2 == t { print $1 }' <<<"$TAGS")
    [ -n "$REF" ] || REF=$(awk -v t="refs/tags/$REQUESTED" '$2 == t { print $1 }' <<<"$TAGS")
fi

[[ "${REF:-}" =~ ^[0-9a-f]{40}$ ]] || { echo "[!] Failed to resolve mlx-swift-lm ref for '${REQUESTED:-pinned}': got '${REF:-empty}'" >&2; exit 1; }
echo "MLX_SWIFT_LM_REF=$REF"

if [ "$WRITE" -eq 1 ]; then
    sed -e "s|^MLX_SWIFT_LM_REF=.*|MLX_SWIFT_LM_REF=$REF|" Upstream.versions >Upstream.versions.tmp
    mv Upstream.versions.tmp Upstream.versions
    echo "[*] Upstream.versions pinned to mlx-swift-lm $REF" >&2
fi
