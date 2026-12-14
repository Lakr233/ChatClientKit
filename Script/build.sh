#!/bin/bash
set -euo pipefail

die() { echo "[!] $*" >&2; exit 1; }
cd "$(dirname "$0")/.."
[ -f Upstream.versions ] || die "Repository root not found. Run this script from a full checkout of the repository."

usage() {
    cat <<'EOF'
Usage: ./Script/build.sh [options]
Options:
  --platforms <csv>        Platform slices (default: macos,ios,iossimulator,maccatalyst)
  --mlx-swift-lm <path>    Reuse existing mlx-swift-lm checkout instead of fetching ./References/mlx-swift-lm
  --package-cache <path>   Reuse existing SwiftPM clonedSourcePackagesDirPath
  --skip-fetch             Reuse existing ./References/mlx-swift-lm checkout
  --skip-tests             Skip consumer verification
  -h, --help               Show this help
Output: BinaryTarget/ChatClientKit.xcframework and build/ChatClientKit.xcframework.zip
(Package.swift builds from source by default. Set CHATCLIENTKIT_USE_BINARY=1 to make it use this
 local xcframework; ./Script/test.sh does that.)
EOF
}

PLATFORMS="macos,ios,iossimulator,maccatalyst"
MLX_SWIFT_LM_PATH="" PACKAGE_CACHE_PATH="" SKIP_FETCH=0 SKIP_TESTS=0
while [ $# -gt 0 ]; do
    case "$1" in
        --platforms)     PLATFORMS="$2"; shift 2 ;;
        --mlx-swift-lm)  MLX_SWIFT_LM_PATH="$2"; SKIP_FETCH=1; shift 2 ;;
        --package-cache) PACKAGE_CACHE_PATH="$2"; shift 2 ;;
        --skip-fetch)    SKIP_FETCH=1; shift ;;
        --skip-tests)    SKIP_TESTS=1; shift ;;
        -h | --help)     usage; exit 0 ;;
        *)               echo "[!] Unknown argument: $1" >&2; usage >&2; exit 1 ;;
    esac
done

ROOT_DIR=$PWD
ARCHIVE_DIR="$ROOT_DIR/build/archives"
DERIVED_DATA="$ROOT_DIR/build/DerivedData"
XCFRAMEWORK="$ROOT_DIR/BinaryTarget/ChatClientKit.xcframework"
ZIP_PATH="$ROOT_DIR/build/ChatClientKit.xcframework.zip"
MLX_SWIFT_LM_PATH="${MLX_SWIFT_LM_PATH:-$ROOT_DIR/References/mlx-swift-lm}"

fetch_upstream() (
    # shellcheck disable=SC1091
    source ./Upstream.versions
    local dest="$MLX_SWIFT_LM_PATH" resolved
    mkdir -p "$(dirname "$dest")"
    if [ ! -d "$dest/.git" ]; then
        rm -rf "$dest"
        git init -q "$dest"
        git -C "$dest" remote add origin "$MLX_SWIFT_LM_REPO"
    elif [ "$(git -C "$dest" remote get-url origin)" != "$MLX_SWIFT_LM_REPO" ]; then
        git -C "$dest" remote set-url origin "$MLX_SWIFT_LM_REPO"
    fi
    echo "[*] fetching mlx-swift-lm ($MLX_SWIFT_LM_REPO @ $MLX_SWIFT_LM_REF)"
    if ! git -C "$dest" cat-file -e "$MLX_SWIFT_LM_REF^{commit}" 2>/dev/null; then
        git -C "$dest" fetch --depth 1 origin "$MLX_SWIFT_LM_REF" 2>/dev/null || git -C "$dest" fetch origin "$MLX_SWIFT_LM_REF"
    fi
    git -C "$dest" checkout --detach --force "$MLX_SWIFT_LM_REF"
    resolved=$(git -C "$dest" rev-parse HEAD)
    [ "$resolved" = "$MLX_SWIFT_LM_REF" ] || die "mlx-swift-lm resolved to $resolved, but the pin is $MLX_SWIFT_LM_REF. Update Upstream.versions or check the remote."
)

if [ "$SKIP_FETCH" -eq 0 ]; then fetch_upstream; fi
python3 ./Script/assemble.py --root "$ROOT_DIR" --mlx-swift-lm "$MLX_SWIFT_LM_PATH"

rm -rf "$ARCHIVE_DIR" "$DERIVED_DATA" "$XCFRAMEWORK" "$ZIP_PATH"
mkdir -p "$ARCHIVE_DIR" "$(dirname "$XCFRAMEWORK")"

format_output() { if command -v xcbeautify >/dev/null 2>&1; then xcbeautify --disable-colored-output --disable-logging; else cat; fi; }

COMMON_XCB_ARGS=(-project "$ROOT_DIR/build/ChatClientKit.xcodeproj" -scheme ChatClientKit -derivedDataPath "$DERIVED_DATA" -skipMacroValidation -skipPackagePluginValidation)
if [ -n "$PACKAGE_CACHE_PATH" ]; then COMMON_XCB_ARGS+=(-clonedSourcePackagesDirPath "$PACKAGE_CACHE_PATH"); fi

echo "[*] resolving SwiftPM packages for ChatClientKit.xcodeproj"
xcodebuild "${COMMON_XCB_ARGS[@]}" -resolvePackageDependencies 2>&1 | format_output || die "Package resolution failed."

# Strip host checkout and DerivedData prefixes from C/C++/ObjC __FILE__ macros without breaking dsymutil.
PREFIX_MAP_XCCONFIG="$ROOT_DIR/build/prefix-map.xcconfig"
PREFIX_MAP_FLAGS=""
append_prefix_map() {
    local raw_from="$1" to="$2" resolved_from
    [ -n "$raw_from" ] || return 0
    PREFIX_MAP_FLAGS="$PREFIX_MAP_FLAGS -fmacro-prefix-map=$raw_from=$to"
    if [ -d "$raw_from" ]; then
        resolved_from=$(cd "$raw_from" && pwd -P)
        if [ "$resolved_from" != "$raw_from" ]; then
            PREFIX_MAP_FLAGS="$PREFIX_MAP_FLAGS -fmacro-prefix-map=$resolved_from=$to"
        fi
    fi
}
append_prefix_map "${PACKAGE_CACHE_PATH:-$DERIVED_DATA/SourcePackages}" "SourcePackages"
append_prefix_map "$DERIVED_DATA" "DerivedData"
append_prefix_map "$ROOT_DIR" "ChatClientKit"
if [ -n "${HOME:-}" ] && [ "$HOME" != "/" ]; then append_prefix_map "$HOME" "Home"; fi
cat >"$PREFIX_MAP_XCCONFIG" <<EOF
OTHER_CFLAGS = \$(inherited)$PREFIX_MAP_FLAGS
OTHER_CPLUSPLUSFLAGS = \$(inherited)$PREFIX_MAP_FLAGS
EOF

stage_metallib() {
    local slice_name="$1" products_subdir="$2" uninstalled_subdir="$3" framework="$4"
    local intermediates="$DERIVED_DATA/Build/Intermediates.noindex/ArchiveIntermediates/ChatClientKit"
    local metallib="" search_root rel
    for search_root in \
        "$framework" \
        "$intermediates/IntermediateBuildFilesPath/UninstalledProducts/$uninstalled_subdir" \
        "$intermediates/BuildProductsPath/$products_subdir" \
        "$DERIVED_DATA/Build/Products/$products_subdir"; do
        [ -d "$search_root" ] || continue
        metallib=$(find "$search_root" -path "*mlx-swift_Cmlx.bundle*" -name "default.metallib" -type f | head -1 || true)
        [ -n "$metallib" ] && break
    done
    if [ -z "$metallib" ] || [ ! -f "$metallib" ]; then
        find "$DERIVED_DATA/Build" -name "*.metallib" -print >&2 || true
        die "Missing compiled MLX default.metallib for $slice_name"
    fi
    find "$framework" -name "mlx-swift_Cmlx.bundle" -type d -prune -exec rm -rf {} +
    case "$slice_name" in
        macos | maccatalyst) rel="Versions/A/Resources/default.metallib" ;;
        ios | ios-simulator) rel="mlx.metallib" ;;
        *) die "Unhandled slice for metallib staging: $slice_name" ;;
    esac
    mkdir -p "$(dirname "$framework/$rel")"
    cp "$metallib" "$framework/$rel"
    echo "[*] staged $slice_name metallib -> $rel ($(du -h "$metallib" | awk '{print $1}'))"
}

archive_platform() {
    local name="$1" destination="$2" products_subdir="$3" uninstalled_subdir="$4" extra_archs="${5:-}"
    local archive_path="$ARCHIVE_DIR/$name.xcarchive"
    echo "[*] archiving $name ($destination)"
    # Do NOT pass BUILD_LIBRARY_FOR_DISTRIBUTION=YES here; it is target-only in project.pbxproj.
    local cmd=(
        xcodebuild archive "${COMMON_XCB_ARGS[@]}"
        -destination "$destination" -archivePath "$archive_path"
        -configuration Release -xcconfig "$PREFIX_MAP_XCCONFIG"
        SKIP_INSTALL=NO ONLY_ACTIVE_ARCH=NO COMPILER_INDEX_STORE_ENABLE=NO
        CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""
    )
    if [ -n "$extra_archs" ]; then cmd+=(ARCHS="$extra_archs"); fi
    "${cmd[@]}" 2>&1 | format_output || die "The $name archive failed. Check the build output above."

    local framework="$archive_path/Products/Library/Frameworks/ChatClientKit.framework"
    if [ ! -d "$framework" ]; then
        find "$archive_path/Products" -maxdepth 5 -print >&2
        die "The $name build did not produce ChatClientKit.framework."
    fi
    stage_metallib "$name" "$products_subdir" "$uninstalled_subdir" "$framework"
    XCFRAMEWORK_ARGS+=("-framework" "$framework")
}

XCFRAMEWORK_ARGS=()
IFS=',' read -r -a PLATFORM_LIST <<<"$PLATFORMS"
for platform in "${PLATFORM_LIST[@]}"; do
    case "$platform" in
        macos)        archive_platform "macos" "generic/platform=macOS" "Release" "macosx" "arm64 x86_64" ;;
        ios)          archive_platform "ios" "generic/platform=iOS" "Release-iphoneos" "iphoneos" "arm64" ;;
        iossimulator) archive_platform "ios-simulator" "generic/platform=iOS Simulator" "Release-iphonesimulator" "iphonesimulator" "arm64 x86_64" ;;
        maccatalyst)  archive_platform "maccatalyst" "generic/platform=macOS,variant=Mac Catalyst" "Release-maccatalyst" "macosx" "arm64 x86_64" ;;
        *)            die "Unknown platform: $platform. Run ./Script/build.sh --help for the supported platforms." ;;
    esac
done

echo "[*] creating xcframework"
xcodebuild -create-xcframework "${XCFRAMEWORK_ARGS[@]}" -output "$XCFRAMEWORK"
cp LICENSE Upstream.versions "$XCFRAMEWORK/"
./Script/verify-xcframework.sh "$XCFRAMEWORK"

echo "[*] packing $ZIP_PATH (preserving symlinks)"
(cd "$(dirname "$XCFRAMEWORK")" && ditto -c -k --sequesterRsrc --keepParent "$(basename "$XCFRAMEWORK")" "$(basename "$ZIP_PATH")")
mv "$(dirname "$XCFRAMEWORK")/$(basename "$ZIP_PATH")" "$ZIP_PATH"
./Script/verify-xcframework.sh "$ZIP_PATH"
if [ "$SKIP_TESTS" -eq 0 ]; then ./Script/test-xcframework-consumer.sh "$XCFRAMEWORK"; fi

echo "[*] build complete"
echo "    $XCFRAMEWORK ($(du -sh "$XCFRAMEWORK" | awk '{print $1}'))"
echo "    $ZIP_PATH ($(du -h "$ZIP_PATH" | awk '{print $1}'))"
