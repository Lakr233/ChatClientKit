#!/usr/bin/env python3
"""Verify built ChatClientKit.xcframework (directory or zip) before release."""

from __future__ import annotations

import contextlib
import os
import plistlib
import re
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

EXPECTED = {
    ("macos", None): ({"arm64", "x86_64"}, "14.0"),
    ("ios", None): ({"arm64"}, "17.0"),
    ("ios", "simulator"): ({"arm64", "x86_64"}, "17.0"),
    ("ios", "maccatalyst"): ({"arm64", "x86_64"}, "17.0"),
}

FORBIDDEN_IMPORTS = {
    "Cmlx", "Jinja", "MLX", "MLXFast", "MLXFFT", "MLXLinalg", "MLXLLM",
    "MLXLMCommon", "MLXNN", "MLXOptimizers", "MLXRandom", "MLXVLM",
    "Numerics", "ServerEvent", "Tokenizers", "TokenizersCore",
    "TokenizersRust", "TokenizersSwiftBackend", "yyjson",
}

IMPORT_RE = re.compile(r"^\s*(?:@_exported\s+)?import\s+([A-Za-z0-9_]+)\b", re.MULTILINE)


def check(cond: object, message: str) -> None:
    if not cond:
        raise SystemExit(f"[!] {message}")


def cmd_out(*args: str, errors: str = "strict") -> str:
    return subprocess.check_output(list(args), text=True, errors=errors)


def verify_zip(zip_path: str) -> None:
    with zipfile.ZipFile(zip_path) as zf:
        names = zf.namelist()
    check(names, f"Empty zip archive: {zip_path}")
    for name in names:
        check(
            not (name.startswith("__MACOSX/") or "/.DS_Store" in name or name.endswith(".DS_Store") or "_CodeSignature" in name),
            f"Unwanted entry in zip archive: {name}",
        )
        check(name.startswith("ChatClientKit.xcframework/"), f"Unexpected top-level entry in zip archive: {name}")
    print(f"[*] verified zip cleanliness ({len(names)} entries): {zip_path}")


def verify_slice(xcframework: Path, lib: dict[str, object], forbidden_prefixes: list[str]) -> None:
    identifier, library_path = lib.get("LibraryIdentifier"), lib.get("LibraryPath")
    platform, variant = lib.get("SupportedPlatform"), lib.get("SupportedPlatformVariant")
    declared = set(lib.get("SupportedArchitectures", []))  # type: ignore[arg-type]
    check(identifier and library_path == "ChatClientKit.framework", f"Malformed library metadata: {lib}")
    check((platform, variant) in EXPECTED, f"Unsupported slice ({platform}, {variant}) in {identifier}")

    framework = xcframework / str(identifier) / str(library_path)
    binary = framework / "ChatClientKit"
    check(framework.is_dir(), f"Missing framework directory: {framework}")
    check(binary.is_file(), f"Missing framework binary: {binary}")

    is_deep = platform == "macos" or variant == "maccatalyst"
    if is_deep:
        for link in ("ChatClientKit", "Modules", "Resources", "Versions/Current"):
            check((framework / link).is_symlink(), f"Expected symlink in deep framework layout: {framework / link}")
        fw_info_path, metallib_path = framework / "Versions/A/Resources/Info.plist", framework / "Versions/A/Resources/default.metallib"
    else:
        fw_info_path, metallib_path = framework / "Info.plist", framework / "mlx.metallib"

    check(fw_info_path.is_file(), f"Missing framework Info.plist: {fw_info_path}")
    with fw_info_path.open("rb") as fh:
        fw_info = plistlib.load(fh)
    min_key = "LSMinimumSystemVersion" if is_deep else "MinimumOSVersion"
    check(fw_info.get(min_key), f"{identifier} Info.plist is missing {min_key}")

    kind = cmd_out("file", "-b", str(binary))
    check("dynamically linked shared library" in kind, f"{identifier} is not a dynamic library ({kind.strip()}).")

    actual = set(cmd_out("lipo", "-archs", str(binary)).split())
    check(actual == declared, f"{identifier} arch mismatch: Info.plist={sorted(declared)} binary={sorted(actual)}")
    wanted, expected_minos = EXPECTED[(platform, variant)]  # type: ignore[index]
    if actual != wanted:
        print(f"[*] note: {identifier} architectures {sorted(actual)} (expected {sorted(wanted)})", file=sys.stderr)

    expected_id = "@rpath/ChatClientKit.framework/Versions/A/ChatClientKit" if is_deep else "@rpath/ChatClientKit.framework/ChatClientKit"
    install_names = [s for ln in cmd_out("otool", "-D", str(binary)).splitlines() if (s := ln.strip()) and not s.endswith(":")]
    check(install_names and all(n == expected_id for n in install_names), f"{identifier} unexpected LC_ID_DYLIB: {install_names} (expected {expected_id})")

    for ln in cmd_out("otool", "-L", str(binary)).splitlines():
        s = ln.strip()
        if s and not s.endswith(":"):
            dep = s.split(" (", 1)[0]
            check(dep == expected_id or dep.startswith(("/usr/lib/", "/System/Library/", "@rpath/libswift")), f"{identifier} links non-system dylib: {dep}")

    minos_values: list[str] = []
    in_build_ver = False
    for ln in cmd_out("otool", "-l", str(binary)).splitlines():
        s = ln.strip()
        if s == "cmd LC_BUILD_VERSION":
            in_build_ver = True
        elif in_build_ver and s.startswith("minos "):
            minos_values.append(s.split()[1])
            in_build_ver = False
    check(minos_values and all(v == expected_minos for v in minos_values), f"{identifier} unexpected LC_BUILD_VERSION minos={minos_values} (expected {expected_minos})")

    real_binary = Path(os.path.realpath(binary))
    raw_binary = real_binary.read_bytes()
    for prefix in forbidden_prefixes:
        if prefix.encode("utf-8") in raw_binary:
            samples = [ln for ln in cmd_out("strings", str(binary), errors="ignore").splitlines() if prefix in ln][:5]
            check(False, f"{identifier} binary contains leaked host path prefix: {prefix} (samples: {samples})")

    swiftmodule = framework / "Modules" / "ChatClientKit.swiftmodule"
    check(swiftmodule.is_dir(), f"{identifier} is missing ChatClientKit.swiftmodule")
    interfaces = sorted(p for p in swiftmodule.iterdir() if p.name.endswith(".swiftinterface") and not p.name.endswith(".private.swiftinterface"))
    check(interfaces, f"{identifier} is missing .swiftinterface files (BUILD_LIBRARY_FOR_DISTRIBUTION=YES)")

    for iface in interfaces:
        content = iface.read_text(encoding="utf-8")
        leaked = sorted(set(IMPORT_RE.findall(content)) & FORBIDDEN_IMPORTS)
        check(not leaked, f"{identifier}/{iface.name} leaked internal imports: {leaked}")
        for prefix in forbidden_prefixes:
            check(prefix not in content, f"{identifier}/{iface.name} leaked host path prefix: {prefix}")

    check(metallib_path.is_file() and metallib_path.stat().st_size > 0, f"{identifier} is missing non-empty MLX metallib at {metallib_path}")

    for dirpath, dirnames, filenames in os.walk(framework):
        check("mlx-swift_Cmlx.bundle" not in dirnames, f"{identifier} still contains nested mlx-swift_Cmlx.bundle in {dirpath}")
        check("_CodeSignature" not in dirnames, f"{identifier} contains unexpected _CodeSignature in {dirpath}")
        check(".DS_Store" not in filenames, f"{identifier} contains .DS_Store in {dirpath}")

    size_mb, metal_mb = real_binary.stat().st_size / (1024 * 1024), metallib_path.stat().st_size / (1024 * 1024)
    print(f"[*] slice {identifier}: archs={','.join(sorted(actual))} minos={expected_minos} dylib={size_mb:.1f}MB metallib={metal_mb:.1f}MB interfaces={len(interfaces)}")


def main() -> None:
    os.chdir(Path(__file__).resolve().parent.parent)
    check(Path("Upstream.versions").is_file(), "Repository root not found. Run this script from a full checkout of the repository.")
    if len(sys.argv) < 2 or not sys.argv[1]:
        raise SystemExit(f"Usage: {sys.argv[0]} <xcframework_or_zip>")
    input_path = sys.argv[1]
    check(os.path.exists(input_path), f"Path not found: {input_path}")

    with contextlib.ExitStack() as stack:
        if input_path.endswith(".zip"):
            verify_zip(input_path)
            tmp = Path(stack.enter_context(tempfile.TemporaryDirectory()))
            subprocess.run(["ditto", "-x", "-k", input_path, str(tmp)], check=True)
            xcframework = next((p for p in sorted(tmp.glob("*.xcframework")) if p.is_dir()), None)
        else:
            xcframework = Path(input_path)
        check(xcframework and xcframework.is_dir(), f"No xcframework found in {input_path}")
        assert xcframework is not None

        info_path = xcframework / "Info.plist"
        check(info_path.is_file(), f"Missing Info.plist: {info_path}")
        with info_path.open("rb") as fh:
            libraries = plistlib.load(fh).get("AvailableLibraries")
        check(isinstance(libraries, list) and libraries, "XCFramework lists no libraries.")

        forbidden_prefixes = [p for p in (os.path.expanduser("~"), "/Users/") if p and p != "/"]
        for lib in libraries:
            verify_slice(xcframework, lib, forbidden_prefixes)
        print(f"[*] verified xcframework: {xcframework}")


if __name__ == "__main__":
    main()
