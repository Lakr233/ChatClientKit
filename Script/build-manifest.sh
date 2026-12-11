#!/bin/bash
# Usage: ./Script/build-manifest.sh <xcframework_zip> <download_url>
set -euo pipefail

cd "$(dirname "$0")/.."
[ -f Upstream.versions ] || { echo "[!] Repository root not found. Run this script from a full checkout of the repository." >&2; exit 1; }

XCFRAMEWORK_PATH_ZIP=${1:-} DOWNLOAD_URL=${2:-}
[ -n "$XCFRAMEWORK_PATH_ZIP" ] && [ -n "$DOWNLOAD_URL" ] || { echo "Usage: $0 <xcframework_zip> <download_url>" >&2; exit 1; }
[ -f "$XCFRAMEWORK_PATH_ZIP" ] || { echo "[!] Archive not found: $XCFRAMEWORK_PATH_ZIP" >&2; exit 1; }

SHA256SUM=$(shasum -a 256 "$XCFRAMEWORK_PATH_ZIP" | awk '{print $1}')
echo "[*] SHA256: $SHA256SUM"

PACKAGE_MANIFEST=$(cat Package.swift.template)
PACKAGE_MANIFEST=${PACKAGE_MANIFEST/__DOWNLOAD_URL__/$DOWNLOAD_URL}
PACKAGE_MANIFEST=${PACKAGE_MANIFEST/__CHECKSUM__/$SHA256SUM}
if echo "$PACKAGE_MANIFEST" | grep -q '__'; then
    echo "[!] Package.swift.template has an unexpanded placeholder:" >&2
    echo "$PACKAGE_MANIFEST" | grep -n '__' >&2
    exit 1
fi

printf '%s\n' "$PACKAGE_MANIFEST" >Package.swift
echo "[*] wrote Package.swift"
