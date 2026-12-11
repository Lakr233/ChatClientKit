#!/usr/bin/env python3
"""Generate a standalone Xcode project that builds ChatClientKit.framework for distribution."""

from __future__ import annotations

import argparse
import hashlib
import os
import re
import shutil
from pathlib import Path

_BARE_RE = re.compile(r"^[A-Za-z0-9_.]+$")

COMMON_PLATFORM = {
    "CODE_SIGN_STYLE": "Automatic", "COMPILER_INDEX_STORE_ENABLE": "NO",
    "IPHONEOS_DEPLOYMENT_TARGET": "17.0", "MACOSX_DEPLOYMENT_TARGET": "14.0",
    "SDKROOT": "auto", "SUPPORTED_PLATFORMS": "macosx iphoneos iphonesimulator",
    "SUPPORTS_MACCATALYST": "YES",
    "SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD": "NO",
    "SUPPORTS_XR_DESIGNED_FOR_IPHONE_IPAD": "NO",
}

PROJECT_COMMON = {**COMMON_PLATFORM, "ALWAYS_SEARCH_USER_PATHS": "NO", "CLANG_ENABLE_MODULES": "YES"}

# Target-only settings: keep BUILD_LIBRARY_FOR_DISTRIBUTION and SWIFT_VERSION 6.0 off
# the project level so static SwiftPM dependencies do not inherit library evolution.
TARGET_COMMON = {
    **COMMON_PLATFORM,
    "ALLOW_TARGET_PLATFORM_SPECIALIZATION": "YES", "APPLICATION_EXTENSION_API_ONLY": "NO",
    "BUILD_LIBRARY_FOR_DISTRIBUTION": "YES", "COPY_PHASE_STRIP": "NO",
    "CURRENT_PROJECT_VERSION": "1", "DEFINES_MODULE": "YES",
    "DYLIB_COMPATIBILITY_VERSION": "1", "DYLIB_CURRENT_VERSION": "1",
    "DYLIB_INSTALL_NAME_BASE": "@rpath", "ENABLE_MODULE_VERIFIER": "NO",
    "GENERATE_INFOPLIST_FILE": "YES", "INFOPLIST_KEY_CFBundleDisplayName": "ChatClientKit",
    "INSTALL_PATH": "$(LOCAL_LIBRARY_DIR)/Frameworks",
    "LD_RUNPATH_SEARCH_PATHS": "$(inherited) @executable_path/Frameworks @loader_path/Frameworks",
    "LD_RUNPATH_SEARCH_PATHS[sdk=macosx*]": "$(inherited) @executable_path/../Frameworks @loader_path/Frameworks",
    "MACH_O_TYPE": "mh_dylib", "MARKETING_VERSION": "1.0.0",
    "OTHER_SWIFT_FLAGS": "$(inherited) -Xfrontend -no-clang-module-breadcrumbs",
    "PRODUCT_BUNDLE_IDENTIFIER": "wiki.qaq.ChatClientKit",
    "PRODUCT_MODULE_NAME": "ChatClientKit", "PRODUCT_NAME": "ChatClientKit",
    "SKIP_INSTALL": "NO", "STRIP_INSTALLED_PRODUCT": "YES", "STRIP_STYLE": "non-global",
    "SWIFT_EMIT_LOC_STRINGS": "NO", "SWIFT_INSTALL_OBJC_HEADER": "NO",
    "SWIFT_SERIALIZE_DEBUGGING_OPTIONS": "NO", "SWIFT_VERSION": "6.0",
    "TARGETED_DEVICE_FAMILY": "1,2",
}

PRODUCTS = [
    ("MLX", "pkg-mlx-swift"), ("MLXLLM", "pkg-mlx-swift-lm"), ("MLXVLM", "pkg-mlx-swift-lm"),
    ("MLXLMCommon", "pkg-mlx-swift-lm"), ("Tokenizers", "pkg-swift-tokenizers"),
]

SCHEME_TEMPLATE = """<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2630" version="1.7">
   <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES" buildArchitectures="Automatic">
      <BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">
         <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target_id}" BuildableName="ChatClientKit.framework" BlueprintName="ChatClientKit" ReferencedContainer="container:ChatClientKit.xcodeproj"/>
      </BuildActionEntry></BuildActionEntries>
   </BuildAction>
   <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES" shouldAutocreateTestPlan="YES"/>
   <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES"/>
   <ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"/>
   <AnalyzeAction buildConfiguration="Debug"/>
   <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
"""


def write_text(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")


def xid(*parts: str) -> str:
    return hashlib.md5("|".join(parts).encode()).hexdigest()[:24].upper()


def plist_atom(value: object) -> str:
    text = str(value)
    if _BARE_RE.match(text):
        return text
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n") + '"'


def dump_pbxproj(value: object, level: int = 0) -> str:
    indent, inner = "\t" * level, "\t" * (level + 1)
    if isinstance(value, dict):
        if not value:
            return "{}"
        body = "\n".join(f"{inner}{plist_atom(k)} = {dump_pbxproj(v, level + 1)};" for k, v in value.items())
        return f"{{\n{body}\n{indent}}}"
    if isinstance(value, list):
        if not value:
            return "()"
        body = "\n".join(f"{inner}{dump_pbxproj(item, level + 1)}," for item in value)
        return f"(\n{body}\n{indent})"
    return plist_atom(value)


def parse_upstream_versions(path: Path) -> dict[str, str]:
    pairs = (line.strip().split("=", 1) for line in path.read_text(encoding="utf-8").splitlines() if "=" in line and not line.lstrip().startswith("#"))
    return {k.strip(): v.strip() for k, v in pairs}


def write_xcode_project(root: Path, mlx_swift_lm_dir: Path, versions: dict[str, str]) -> None:
    project_dir = root / "build" / "ChatClientKit.xcodeproj"
    mlx_lm_rel = Path(os.path.relpath(mlx_swift_lm_dir, project_dir.parent)).as_posix()
    phase = lambda isa, files=None: {"isa": isa, "buildActionMask": 2147483647, "files": files or [], "runOnlyForDeploymentPostprocessing": 0}
    cfg = lambda name, settings: {"isa": "XCBuildConfiguration", "buildSettings": settings, "name": name}
    cfg_list = lambda *ids: {"isa": "XCConfigurationList", "buildConfigurations": list(ids), "defaultConfigurationIsVisible": 0, "defaultConfigurationName": "Release"}
    remote_pkg = lambda url, ver: {"isa": "XCRemoteSwiftPackageReference", "repositoryURL": url, "requirement": {"kind": "exactVersion", "version": ver}}

    objects: dict[str, object] = {
        xid("product"): {"isa": "PBXFileReference", "explicitFileType": "wrapper.framework", "includeInIndex": 0, "path": "ChatClientKit.framework", "sourceTree": "BUILT_PRODUCTS_DIR"},
        xid("sync-sources"): {"isa": "PBXFileSystemSynchronizedRootGroup", "path": "src/ChatClientKit", "sourceTree": "<group>"},
        xid("main-group"): {"isa": "PBXGroup", "children": [xid("sync-sources"), xid("products-group")], "sourceTree": "<group>"},
        xid("products-group"): {"isa": "PBXGroup", "children": [xid("product")], "name": "Products", "sourceTree": "<group>"},
        xid("headers-phase"): phase("PBXHeadersBuildPhase"),
        xid("sources-phase"): phase("PBXSourcesBuildPhase"),
        xid("frameworks-phase"): phase("PBXFrameworksBuildPhase", [xid("build-file", name) for name, _ in PRODUCTS]),
        xid("resources-phase"): phase("PBXResourcesBuildPhase"),
        xid("target"): {
            "isa": "PBXNativeTarget", "name": "ChatClientKit", "productName": "ChatClientKit",
            "buildConfigurationList": xid("target-config-list"),
            "buildPhases": [xid("headers-phase"), xid("sources-phase"), xid("frameworks-phase"), xid("resources-phase")],
            "buildRules": [], "dependencies": [],
            "fileSystemSynchronizedGroups": [xid("sync-sources")],
            "packageProductDependencies": [xid("dep", name) for name, _ in PRODUCTS],
            "productReference": xid("product"), "productType": "com.apple.product-type.framework",
        },
        xid("project"): {
            "isa": "PBXProject", "developmentRegion": "en", "hasScannedForEncodings": 0,
            "attributes": {"BuildIndependentTargetsInParallel": 1, "LastUpgradeCheck": 2630},
            "buildConfigurationList": xid("project-config-list"),
            "knownRegions": ["en", "Base"], "mainGroup": xid("main-group"),
            "minimizedProjectReferenceProxies": 1, "preferredProjectObjectVersion": 77,
            "packageReferences": [xid("pkg-mlx-swift-lm"), xid("pkg-mlx-swift"), xid("pkg-swift-tokenizers")],
            "productRefGroup": xid("products-group"), "projectDirPath": "", "projectRoot": "",
            "targets": [xid("target")],
        },
        xid("project-debug"): cfg("Debug", {**PROJECT_COMMON, "DEBUG_INFORMATION_FORMAT": "dwarf", "ENABLE_TESTABILITY": "YES", "GCC_OPTIMIZATION_LEVEL": "0", "MTL_ENABLE_DEBUG_INFO": "INCLUDE_SOURCE", "ONLY_ACTIVE_ARCH": "YES", "SWIFT_OPTIMIZATION_LEVEL": "-Onone"}),
        xid("project-release"): cfg("Release", {**PROJECT_COMMON, "DEBUG_INFORMATION_FORMAT": "dwarf-with-dsym", "MTL_ENABLE_DEBUG_INFO": "NO", "VALIDATE_PRODUCT": "YES"}),
        xid("target-debug"): cfg("Debug", {**TARGET_COMMON, "DEBUG_INFORMATION_FORMAT": "dwarf", "ENABLE_TESTABILITY": "YES", "ONLY_ACTIVE_ARCH": "YES", "STRIP_INSTALLED_PRODUCT": "NO", "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG $(inherited)", "SWIFT_OPTIMIZATION_LEVEL": "-Onone"}),
        xid("target-release"): cfg("Release", {**TARGET_COMMON, "DEBUG_INFORMATION_FORMAT": "dwarf-with-dsym", "DEPLOYMENT_POSTPROCESSING": "YES", "SWIFT_COMPILATION_MODE": "wholemodule", "SWIFT_OPTIMIZATION_LEVEL": "-O", "VALIDATE_PRODUCT": "YES"}),
        xid("project-config-list"): cfg_list(xid("project-debug"), xid("project-release")),
        xid("target-config-list"): cfg_list(xid("target-debug"), xid("target-release")),
        xid("pkg-mlx-swift-lm"): {"isa": "XCLocalSwiftPackageReference", "relativePath": mlx_lm_rel},
        xid("pkg-mlx-swift"): remote_pkg(versions["MLX_SWIFT_REPO"], versions["MLX_SWIFT_VERSION"]),
        xid("pkg-swift-tokenizers"): remote_pkg(versions["SWIFT_TOKENIZERS_REPO"], versions["SWIFT_TOKENIZERS_VERSION"]),
    }
    for name, pkg_key in PRODUCTS:
        objects[xid("build-file", name)] = {"isa": "PBXBuildFile", "productRef": xid("dep", name)}
        objects[xid("dep", name)] = {"isa": "XCSwiftPackageProductDependency", "package": xid(pkg_key), "productName": name}

    pbx = {"archiveVersion": 1, "classes": {}, "objectVersion": 77, "objects": objects, "rootObject": xid("project")}
    write_text(project_dir / "project.pbxproj", f"// !$*UTF8*$!\n{dump_pbxproj(pbx)}\n")
    write_text(project_dir / "project.xcworkspace" / "contents.xcworkspacedata", '<?xml version="1.0" encoding="UTF-8"?>\n<Workspace version="1.0"><FileRef location="self:"/></Workspace>\n')
    write_text(project_dir / "xcshareddata" / "xcschemes" / "ChatClientKit.xcscheme", SCHEME_TEMPLATE.format(target_id=xid("target")))
    print(f"[*] wrote {project_dir}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", required=True, type=Path)
    parser.add_argument("--mlx-swift-lm", required=True, type=Path)
    args = parser.parse_args()

    root, mlx_dir = args.root.resolve(), args.mlx_swift_lm.resolve()
    sources_dir, versions_file = root / "Sources" / "ChatClientKit", root / "Upstream.versions"
    for ok, msg in (
        (sources_dir.is_dir(), f"ChatClientKit sources missing: {sources_dir}"),
        ((mlx_dir / "Package.swift").is_file(), f"mlx-swift-lm checkout missing Package.swift: {mlx_dir}"),
        (versions_file.is_file(), f"Upstream.versions missing: {versions_file}"),
    ):
        if not ok:
            raise SystemExit(f"[!] {msg}")

    src_dest = root / "build" / "src" / "ChatClientKit"
    if src_dest.exists():
        shutil.rmtree(src_dest)
    shutil.copytree(sources_dir, src_dest)
    write_xcode_project(root, mlx_dir, parse_upstream_versions(versions_file))
    print(f"[*] assembled ChatClientKit sources into {src_dest}")


if __name__ == "__main__":
    main()
