#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
[ -f Upstream.versions ] || { echo "[!] Repository root not found. Run this script from a full checkout of the repository." >&2; exit 1; }

# Package.swift builds from source by default; these tests exercise the binary target, so opt in explicitly.
# CHATCLIENTKIT_USE_SOURCE=1 would win over the opt-in, so drop it.
export CHATCLIENTKIT_USE_BINARY=1
unset CHATCLIENTKIT_USE_SOURCE
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/chatclientkit-clang-module-cache}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-/tmp/chatclientkit-swiftpm-module-cache}"
DERIVED_DATA="${DERIVED_DATA:-$PWD/build/TestDerivedData}"

format_output() { if command -v xcbeautify >/dev/null 2>&1; then xcbeautify --disable-colored-output --disable-logging; else cat; fi; }

run_xcb() {
    local action="$1" destination="$2"
    local cmd=(xcodebuild -scheme ChatClientKit-Package -destination "$destination" -derivedDataPath "$DERIVED_DATA" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" "$action")
    echo "[*] ${cmd[*]}"
    "${cmd[@]}" 2>&1 | format_output || { echo "[!] Step failed." >&2; exit 1; }
}

for destination in \
    "generic/platform=macOS" "generic/platform=iOS" \
    "generic/platform=iOS Simulator" "generic/platform=macOS,variant=Mac Catalyst"; do
    run_xcb build "$destination"
done

for destination in "platform=macOS" "platform=macOS,variant=Mac Catalyst"; do
    run_xcb test "$destination"
done

echo "[*] all package binary tests passed"
