#!/usr/bin/env python3
"""Unit tests for Script/lint.py covering all 8 ChatClientKit repository invariants."""

from __future__ import annotations

import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import lint  # noqa: E402

CLEAN_README = """\
# ChatClientKit

Use `CHATCLIENTKIT_USE_SOURCE=1 swift test` for source-mode testing.

```swift
import ChatClientKit
let response = try await client.chat {
    ChatRequest.user("Hello")
}
```

```bash
export CHATCLIENTKIT_USE_SOURCE=1
swift test --filter ServerEventTests
```
"""


def make_clean_fixture(dest: Path) -> Path:
    """Copy the minimal repository layout needed by Script/lint.py into dest with a clean README."""
    for rel in (
        "Package.swift",
        "Package.swift.template",
        "Upstream.versions",
        ".github/workflows/tests.yml",
    ):
        target = dest / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(REPO_ROOT / rel, target)

    for rel_dir in (
        "Script",
        "Sources",
        "Tests/ChatClientKitBinaryTests",
    ):
        shutil.copytree(
            REPO_ROOT / rel_dir,
            dest / rel_dir,
            ignore=shutil.ignore_patterns("__pycache__", "*.pyc"),
        )

    (dest / "README.md").write_text(CLEAN_README, encoding="utf-8")
    return dest


class LintRepoAndCLITests(unittest.TestCase):
    def test_real_repo_passes_with_skip_doc_rot(self) -> None:
        errors = lint.run_all_checks(REPO_ROOT, skip_doc_rot=True)
        self.assertEqual(errors, [])

        proc = subprocess.run(
            [sys.executable, str(SCRIPT_DIR / "lint.py"), "--root", str(REPO_ROOT), "--skip-doc-rot"],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn("all 8 ChatClientKit invariant checks passed", proc.stdout)

    def test_clean_synthetic_fixture_passes_all_checks_including_doc_rot(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = make_clean_fixture(Path(tmp))
            self.assertEqual(lint.run_all_checks(root, skip_doc_rot=False), [])

            proc = subprocess.run(
                [sys.executable, str(SCRIPT_DIR / "lint.py"), "--root", str(root)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, msg=proc.stderr)

    def test_cli_exits_nonzero_on_violation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = make_clean_fixture(Path(tmp))
            (root / "README.md").write_text("Run `swift test`\n", encoding="utf-8")
            proc = subprocess.run(
                [sys.executable, str(SCRIPT_DIR / "lint.py"), "--root", str(root)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 1)
            self.assertIn("Check 7", proc.stderr)


class LintInvariantTestBase(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = make_clean_fixture(Path(self._tmp.name))

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def replace_text(self, rel_path: str, old: str, new: str) -> None:
        path = self.root / rel_path
        content = path.read_text(encoding="utf-8")
        self.assertIn(old, content, msg=f"Expected {old!r} in {rel_path}")
        path.write_text(content.replace(old, new, 1), encoding="utf-8")


class Check1ManifestTemplateParityTests(LintInvariantTestBase):
    def test_catches_manifest_drift_from_template(self) -> None:
        pkg = self.root / "Package.swift"
        pkg.write_text(pkg.read_text(encoding="utf-8") + "\n// drifted\n", encoding="utf-8")
        errors = lint.check_manifest_template_parity(self.root)
        self.assertTrue(any("diverges from Package.swift.template" in e for e in errors), errors)

    def test_catches_invalid_release_url_format(self) -> None:
        bad_url = "https://example.com/releases/ChatClientKit.xcframework.zip"
        self.replace_text(
            "Package.swift",
            "https://github.com/Lakr233/ChatClientKit/releases/download/xcframework.577eb77a4110.1/ChatClientKit.xcframework.zip",
            bad_url,
        )
        errors = lint.check_manifest_template_parity(self.root)
        self.assertTrue(any("Invalid binaryTarget release URL" in e for e in errors), errors)

    def test_catches_invalid_sha256_checksum(self) -> None:
        self.replace_text(
            "Package.swift",
            "34a612ea2262090c3f01f3d1382d2932353404490b7990b3a3e7173ba0b4487c",
            "34A612EA2262090C3F01F3D1382D2932353404490B7990B3A3E7173BA0B4487C",
        )
        errors = lint.check_manifest_template_parity(self.root)
        self.assertTrue(any("Invalid binaryTarget checksum" in e for e in errors), errors)

    def test_catches_missing_template_placeholder(self) -> None:
        self.replace_text("Package.swift.template", "__CHECKSUM__", "0" * 64)
        errors = lint.check_manifest_template_parity(self.root)
        self.assertTrue(any("missing placeholder __CHECKSUM__" in e for e in errors), errors)


class Check2BinaryIsolationAndServerEventShimTests(LintInvariantTestBase):
    def test_catches_external_dependencies_in_binary_branch(self) -> None:
        self.replace_text(
            "Package.swift",
            '        targets: [\n            binaryTarget,',
            '        dependencies: [\n            .package(url: "https://github.com/ml-explore/mlx-swift", from: "0.33.0"),\n        ],\n        targets: [\n            binaryTarget,',
        )
        self.replace_text(
            "Package.swift.template",
            '        targets: [\n            binaryTarget,',
            '        dependencies: [\n            .package(url: "https://github.com/ml-explore/mlx-swift", from: "0.33.0"),\n        ],\n        targets: [\n            binaryTarget,',
        )
        errors = lint.check_binary_isolation_and_server_event_shim(self.root)
        self.assertTrue(any("Package.swift binary (`else`) branch declares external `dependencies:`" in e for e in errors), errors)
        self.assertTrue(any("Package.swift.template binary (`else`) branch declares external `dependencies:`" in e for e in errors), errors)

    def test_catches_missing_server_event_product_or_bad_target_dep(self) -> None:
        self.replace_text(
            "Package.swift.template",
            '            .library(name: "ServerEvent", targets: ["ServerEvent"]),\n',
            "",
        )
        self.replace_text(
            "Package.swift",
            '            .target(\n                name: "ServerEvent",\n                dependencies: ["ChatClientKit"]\n            ),',
            '            .target(\n                name: "ServerEvent",\n                dependencies: []\n            ),',
        )
        errors = lint.check_binary_isolation_and_server_event_shim(self.root)
        self.assertTrue(any("`ServerEvent` targeting" in e and "import ServerEvent" in e for e in errors), errors)
        self.assertTrue(any('depend strictly on `["ChatClientKit"]`' in e and "import ServerEvent" in e for e in errors), errors)

    def test_catches_duplicated_sse_implementation_in_server_event_dir(self) -> None:
        (self.root / "Sources" / "ServerEvent" / "EventSource.swift").write_text(
            "public struct DuplicateEventSource {}\n", encoding="utf-8"
        )
        errors = lint.check_binary_isolation_and_server_event_shim(self.root)
        self.assertTrue(any("single thin shim" in e and "import ServerEvent" in e for e in errors), errors)

    def test_catches_non_shim_declarations_in_server_event_shim(self) -> None:
        (self.root / "Sources" / "ServerEvent" / "ServerEventShim.swift").write_text(
            "@_exported import ChatClientKit\npublic struct ExtraSSE {}\n",
            encoding="utf-8",
        )
        errors = lint.check_binary_isolation_and_server_event_shim(self.root)
        self.assertTrue(any("only `@_exported import ChatClientKit`" in e and "import ServerEvent" in e for e in errors), errors)


class Check3SourceImportIsolationTests(LintInvariantTestBase):
    def test_allows_access_controlled_bundled_imports(self) -> None:
        probe = self.root / "Sources" / "ChatClientKit" / "MLXClient" / "ProbeOK.swift"
        probe.write_text(
            "\n".join([
                "@preconcurrency internal import MLXLMCommon",
                "internal import Tokenizers",
                "private import MLX",
                "fileprivate import Cmlx",
                "// bare import MLX and ModelConfiguration in a comment must be ignored",
                'public let docNote = "MLX.Memory ModelConfiguration"',
                "public struct MLXSafeWrapper {",
                "    let internalConfig: ModelConfiguration",
                "    public func ok() {",
                "        _ = MLX.Memory.cacheLimit",
                "    }",
                "}",
            ]) + "\n",
            encoding="utf-8",
        )
        self.assertEqual(lint.check_source_import_isolation(self.root), [])

    def test_catches_bare_public_package_and_exported_bundled_imports(self) -> None:
        bad_imports = [
            "import MLXLMCommon",
            "public import MLX",
            "package import Tokenizers",
            "@_exported import MLXLLM",
            "@preconcurrency import MLXVLM",
            "@_exported internal import Cmlx",
        ]
        for stmt in bad_imports:
            with self.subTest(stmt=stmt):
                probe = self.root / "Sources" / "ChatClientKit" / "BadImport.swift"
                probe.write_text(f"{stmt}\n", encoding="utf-8")
                try:
                    errors = lint.check_source_import_isolation(self.root)
                    self.assertTrue(
                        any("BadImport.swift:1" in e and ".swiftinterface" in e for e in errors),
                        f"Expected Check 3 failure for {stmt!r}, got {errors}",
                    )
                finally:
                    probe.unlink()

    def test_catches_public_and_open_qualified_module_prefixes(self) -> None:
        cases = [
            "public func leaked() -> MLXLMCommon.ToolCall { fatalError() }",
            "open class Sub: Tokenizers.Tokenizer {}",
            "public typealias Arr = MLX.MLXArray",
        ]
        for decl in cases:
            with self.subTest(decl=decl):
                probe = self.root / "Sources" / "ChatClientKit" / "BadPrefix.swift"
                probe.write_text(f"{decl}\n", encoding="utf-8")
                try:
                    errors = lint.check_source_import_isolation(self.root)
                    self.assertTrue(
                        any("BadPrefix.swift" in e and "bundled module prefix" in e for e in errors),
                        f"Expected qualified prefix failure for {decl!r}, got {errors}",
                    )
                finally:
                    probe.unlink()

    def test_catches_all_internal_mlx_tokenizer_symbols_in_public_and_open_decls(self) -> None:
        symbols = (
            "ModelConfiguration",
            "ModelContainer",
            "ToolCallFormat",
            "GenerateParameters",
            "UserInput",
            "LMInput",
            "TokenizerLoader",
            "AutoTokenizer",
        )
        for sym in symbols:
            with self.subTest(symbol=sym):
                probe = self.root / "Sources" / "ChatClientKit" / "BadSym.swift"
                probe.write_text(
                    f"public func leak(\n    value: {sym}\n) async throws {{\n}}\n",
                    encoding="utf-8",
                )
                try:
                    errors = lint.check_source_import_isolation(self.root)
                    self.assertTrue(
                        any("BadSym.swift:2" in e and sym in e for e in errors),
                        f"Expected symbol leak failure for {sym!r}, got {errors}",
                    )
                finally:
                    probe.unlink()

    def test_catches_forbidden_imports_set_drift_with_verify_script(self) -> None:
        self.replace_text("Script/verify-xcframework.sh", '"yyjson",', "")
        errors = lint.check_source_import_isolation(self.root)
        self.assertTrue(any("does not match FORBIDDEN_IMPORTS" in e for e in errors), errors)


class Check4UpstreamVersionsAndDependencySyncTests(LintInvariantTestBase):
    def test_catches_invalid_sha_semver_and_non_https_urls(self) -> None:
        self.replace_text("Upstream.versions", "026d599e52f3a2cebbecbd5b3f318b800a73ff02", "main")
        self.replace_text("Upstream.versions", "MLX_SWIFT_VERSION=0.33.0", "MLX_SWIFT_VERSION=0.33")
        self.replace_text("Upstream.versions", "https://github.com/ml-explore/mlx-swift.git", "http://github.com/ml-explore/mlx-swift.git")
        errors = lint.check_upstream_versions_and_dependency_sync(self.root)
        self.assertTrue(any("40-character lowercase hex SHA" in e for e in errors), errors)
        self.assertTrue(any("MLX_SWIFT_VERSION" in e and "semver" in e for e in errors), errors)
        self.assertTrue(any("MLX_SWIFT_REPO" in e and "HTTPS" in e for e in errors), errors)

    def test_catches_swift_tokenizers_0_5_0_in_upstream_versions(self) -> None:
        self.replace_text("Upstream.versions", "SWIFT_TOKENIZERS_VERSION=0.4.3", "SWIFT_TOKENIZERS_VERSION=0.5.0")
        errors = lint.check_upstream_versions_and_dependency_sync(self.root)
        self.assertTrue(
            any("0.5.0" in e and "Catalyst" in e and "artifactbundle" in e for e in errors),
            errors,
        )

    def test_catches_swift_tokenizers_upper_bound_violation_in_manifest(self) -> None:
        for bad_req in ('"0.3.2" ..< "0.6.0"', '"0.3.2" ... "0.5.0"', 'from: "0.4.3"'):
            with self.subTest(bad_req=bad_req):
                tmp_root = Path(tempfile.mkdtemp())
                try:
                    make_clean_fixture(tmp_root)
                    pkg = tmp_root / "Package.swift"
                    pkg.write_text(
                        pkg.read_text(encoding="utf-8").replace('"0.3.2" ..< "0.5.0"', bad_req, 1),
                        encoding="utf-8",
                    )
                    errors = lint.check_upstream_versions_and_dependency_sync(tmp_root)
                    self.assertTrue(
                        any("Catalyst" in e and "artifactbundle" in e for e in errors),
                        f"Expected Catalyst bound error for {bad_req!r}, got {errors}",
                    )
                finally:
                    shutil.rmtree(tmp_root)

    def test_catches_mlx_swift_version_drift_between_upstream_and_manifest(self) -> None:
        self.replace_text("Package.swift", '.upToNextMinor(from: "0.33.0")', '.upToNextMinor(from: "0.34.0")')
        errors = lint.check_upstream_versions_and_dependency_sync(self.root)
        self.assertTrue(any("does not match Upstream.versions `MLX_SWIFT_VERSION=0.33.0`" in e for e in errors), errors)

    def test_catches_source_products_drift_with_assemble_py(self) -> None:
        self.replace_text("Script/assemble.py", '("Tokenizers", "pkg-swift-tokenizers"),', "")
        errors = lint.check_upstream_versions_and_dependency_sync(self.root)
        self.assertTrue(any("do not match Script/assemble.py PRODUCTS" in e for e in errors), errors)


class Check5PlatformAndSliceParityTests(LintInvariantTestBase):
    def test_catches_package_platform_mismatch(self) -> None:
        self.replace_text("Package.swift", ".macOS(.v14),", ".macOS(.v15),")
        errors = lint.check_platform_and_slice_parity(self.root)
        self.assertTrue(any("Package.swift source branch platforms" in e for e in errors), errors)

    def test_catches_assemble_deployment_target_mismatch(self) -> None:
        self.replace_text("Script/assemble.py", '"IPHONEOS_DEPLOYMENT_TARGET": "17.0"', '"IPHONEOS_DEPLOYMENT_TARGET": "18.0"')
        errors = lint.check_platform_and_slice_parity(self.root)
        self.assertTrue(any("IPHONEOS_DEPLOYMENT_TARGET='18.0'" in e for e in errors), errors)

    def test_catches_verify_expected_minos_and_missing_slice(self) -> None:
        self.replace_text("Script/verify-xcframework.sh", '("ios", "maccatalyst"): ({"arm64", "x86_64"}, "17.0"),', "")
        self.replace_text("Script/verify-xcframework.sh", '("macos", None): ({"arm64", "x86_64"}, "14.0"),', '("macos", None): ({"arm64", "x86_64"}, "15.0"),')
        errors = lint.check_platform_and_slice_parity(self.root)
        self.assertTrue(any("missing slice ('ios', 'maccatalyst')" in e for e in errors), errors)
        self.assertTrue(any("minos='15.0'" in e for e in errors), errors)

    def test_catches_consumer_platform_mismatch(self) -> None:
        self.replace_text("Script/test-xcframework-consumer.sh", ".macCatalyst(.v17)", ".macCatalyst(.v18)")
        errors = lint.check_platform_and_slice_parity(self.root)
        self.assertTrue(any("test-xcframework-consumer.sh" in e for e in errors), errors)

    def test_catches_missing_slice_wiring_in_build_sh(self) -> None:
        self.replace_text("Script/build.sh", 'PLATFORMS="macos,ios,iossimulator,maccatalyst"', 'PLATFORMS="macos,ios,iossimulator"')
        self.replace_text(
            "Script/build.sh",
            '        maccatalyst)  archive_platform "maccatalyst" "generic/platform=macOS,variant=Mac Catalyst" "Release-maccatalyst" "macosx" "arm64 x86_64" ;;',
            "",
        )
        errors = lint.check_platform_and_slice_parity(self.root)
        self.assertTrue(any("default PLATFORMS=" in e for e in errors), errors)
        self.assertTrue(any('missing `archive_platform "maccatalyst"' in e for e in errors), errors)


class Check6XCFrameworkPackagingGuardrailsTests(LintInvariantTestBase):
    def test_catches_target_only_settings_in_project_common(self) -> None:
        self.replace_text(
            "Script/assemble.py",
            'PROJECT_COMMON = {**COMMON_PLATFORM, "ALWAYS_SEARCH_USER_PATHS": "NO", "CLANG_ENABLE_MODULES": "YES"}',
            'PROJECT_COMMON = {**COMMON_PLATFORM, "BUILD_LIBRARY_FOR_DISTRIBUTION": "YES", "MACH_O_TYPE": "mh_dylib", "OTHER_SWIFT_FLAGS": "-no-clang-module-breadcrumbs", "SWIFT_SERIALIZE_DEBUGGING_OPTIONS": "NO"}',
        )
        errors = lint.check_xcframework_packaging_guardrails(self.root)
        self.assertTrue(any("BUILD_LIBRARY_FOR_DISTRIBUTION in PROJECT_COMMON" in e for e in errors), errors)
        self.assertTrue(any("MACH_O_TYPE in PROJECT_COMMON" in e for e in errors), errors)
        self.assertTrue(any("-no-clang-module-breadcrumbs in PROJECT_COMMON" in e for e in errors), errors)
        self.assertTrue(any("SWIFT_SERIALIZE_DEBUGGING_OPTIONS in PROJECT_COMMON" in e for e in errors), errors)

    def test_catches_missing_target_common_guardrails(self) -> None:
        self.replace_text("Script/assemble.py", '"MACH_O_TYPE": "mh_dylib",', '"MACH_O_TYPE": "staticlib",')
        self.replace_text("Script/assemble.py", '"BUILD_LIBRARY_FOR_DISTRIBUTION": "YES",', '"BUILD_LIBRARY_FOR_DISTRIBUTION": "NO",')
        self.replace_text("Script/assemble.py", "-no-clang-module-breadcrumbs", "")
        self.replace_text("Script/assemble.py", '"SWIFT_SERIALIZE_DEBUGGING_OPTIONS": "NO",', '"SWIFT_SERIALIZE_DEBUGGING_OPTIONS": "YES",')
        errors = lint.check_xcframework_packaging_guardrails(self.root)
        self.assertTrue(any("MACH_O_TYPE='mh_dylib'" in e for e in errors), errors)
        self.assertTrue(any("BUILD_LIBRARY_FOR_DISTRIBUTION='YES'" in e for e in errors), errors)
        self.assertTrue(any("-no-clang-module-breadcrumbs" in e for e in errors), errors)
        self.assertTrue(any("SWIFT_SERIALIZE_DEBUGGING_OPTIONS='NO'" in e for e in errors), errors)

    def test_catches_cli_build_library_for_distribution_in_build_sh(self) -> None:
        self.replace_text(
            "Script/build.sh",
            "SKIP_INSTALL=NO ONLY_ACTIVE_ARCH=NO",
            "SKIP_INSTALL=NO BUILD_LIBRARY_FOR_DISTRIBUTION=YES ONLY_ACTIVE_ARCH=NO",
        )
        errors = lint.check_xcframework_packaging_guardrails(self.root)
        self.assertTrue(any("must NOT pass BUILD_LIBRARY_FOR_DISTRIBUTION=YES" in e for e in errors), errors)

    def test_catches_missing_prefix_map_metallib_and_cmlx_strip(self) -> None:
        self.replace_text("Script/build.sh", "-fmacro-prefix-map=$raw_from=$to", "-DNO_PREFIX_MAP")
        self.replace_text("Script/build.sh", "-fmacro-prefix-map=$resolved_from=$to", "-DNO_PREFIX_MAP")
        self.replace_text("Script/build.sh", "Versions/A/Resources/default.metallib", "Versions/A/Resources/other.bin")
        self.replace_text("Script/build.sh", 'rel="mlx.metallib"', 'rel="other.metallib"')
        self.replace_text("Script/build.sh", 'find "$framework" -name "mlx-swift_Cmlx.bundle" -type d -prune -exec rm -rf {} +', "true")
        errors = lint.check_xcframework_packaging_guardrails(self.root)
        self.assertTrue(any("-fmacro-prefix-map=" in e for e in errors), errors)
        self.assertTrue(any("Versions/A/Resources/default.metallib" in e for e in errors), errors)
        self.assertTrue(any("mlx.metallib" in e for e in errors), errors)
        self.assertTrue(any("mlx-swift_Cmlx.bundle" in e for e in errors), errors)

    def test_catches_zip_instead_of_ditto_in_build_sh(self) -> None:
        self.replace_text(
            "Script/build.sh",
            'ditto -c -k --sequesterRsrc --keepParent "$(basename "$XCFRAMEWORK")" "$(basename "$ZIP_PATH")"',
            'zip -r "$(basename "$ZIP_PATH")" "$(basename "$XCFRAMEWORK")"',
        )
        errors = lint.check_xcframework_packaging_guardrails(self.root)
        self.assertTrue(any("ditto -c -k --sequesterRsrc --keepParent" in e for e in errors), errors)
        self.assertTrue(any("invokes `zip`" in e for e in errors), errors)


class Check7CIAndDocRotHygieneTests(LintInvariantTestBase):
    def test_catches_missing_ci_use_source_or_lint_step(self) -> None:
        self.replace_text(".github/workflows/tests.yml", '      CHATCLIENTKIT_USE_SOURCE: "1"\n', "")
        self.replace_text(".github/workflows/tests.yml", "python3 ./Script/lint.py", "echo noop")
        errors = lint.check_ci_and_doc_rot_hygiene(self.root, skip_doc_rot=True)
        self.assertTrue(any('`unit-tests` runs `swift test` without `CHATCLIENTKIT_USE_SOURCE: "1"`' in e for e in errors), errors)
        self.assertTrue(any("must execute `python3 ./Script/lint.py`" in e for e in errors), errors)

    def test_catches_ci_passing_skip_doc_rot(self) -> None:
        self.replace_text(".github/workflows/tests.yml", "python3 ./Script/lint.py", "python3 ./Script/lint.py --skip-doc-rot")
        errors = lint.check_ci_and_doc_rot_hygiene(self.root, skip_doc_rot=True)
        self.assertTrue(any("without `--skip-doc-rot`" in e for e in errors), errors)

    def test_catches_every_doc_rot_symbol_and_bare_swift_test(self) -> None:
        cases = [
            ("chatCompletion", "let r = try await client.chatCompletion {}"),
            ("streamingChatCompletion", "let s = try await client.streamingChatCompletion {}"),
            ("ChatServiceErrorCollector", "Uses `ChatServiceErrorCollector`."),
            ("RemoteChatStreamProcessor", "Uses `RemoteChatStreamProcessor`."),
            (".chatCompletionChunk", "case let .chatCompletionChunk(chunk):"),
            (".fileData", ".fileData(payload)"),
            (".jsonSchema", ".jsonSchema(name: \"t\")"),
            ("bare swift test", "- Test: `swift test`"),
        ]
        for label, snippet in cases:
            with self.subTest(case=label):
                (self.root / "README.md").write_text(f"# Readme\n\n{snippet}\n", encoding="utf-8")
                errors = lint.check_ci_and_doc_rot_hygiene(self.root, skip_doc_rot=False)
                self.assertTrue(errors, f"Expected Check 7 doc-rot failure for {label!r}")

    def test_skip_doc_rot_skips_only_readme_and_still_enforces_ci(self) -> None:
        (self.root / "README.md").write_text("Uses ChatServiceErrorCollector and `swift test`.\n", encoding="utf-8")
        self.assertTrue(lint.check_ci_and_doc_rot_hygiene(self.root, skip_doc_rot=False))
        self.assertEqual(lint.check_ci_and_doc_rot_hygiene(self.root, skip_doc_rot=True), [])

        self.replace_text(".github/workflows/tests.yml", "python3 ./Script/lint.py", "echo skip")
        errors = lint.check_ci_and_doc_rot_hygiene(self.root, skip_doc_rot=True)
        self.assertTrue(any("must execute `python3 ./Script/lint.py`" in e for e in errors), errors)


class Check8BinaryTestsIsolationTests(LintInvariantTestBase):
    def test_catches_testable_import_in_binary_tests(self) -> None:
        self.replace_text(
            "Tests/ChatClientKitBinaryTests/ChatClientKitBinaryTests.swift",
            "import ChatClientKit",
            "@testable import ChatClientKit",
        )
        errors = lint.check_binary_tests_isolation(self.root)
        self.assertTrue(any("@testable import ChatClientKit" in e for e in errors), errors)

    def test_catches_every_bundled_module_import_in_binary_tests(self) -> None:
        modules = ("MLX", "MLXLLM", "MLXVLM", "MLXLMCommon", "Tokenizers", "Cmlx", "Jinja", "Numerics", "yyjson")
        for mod in modules:
            with self.subTest(module=mod):
                probe = self.root / "Tests" / "ChatClientKitBinaryTests" / "BadBinaryTest.swift"
                probe.write_text(f"@preconcurrency internal import {mod}\n", encoding="utf-8")
                try:
                    errors = lint.check_binary_tests_isolation(self.root)
                    self.assertTrue(
                        any("BadBinaryTest.swift:1" in e and f"`{mod}`" in e for e in errors),
                        f"Expected Check 8 failure for bundled import {mod!r}, got {errors}",
                    )
                finally:
                    probe.unlink()


if __name__ == "__main__":
    unittest.main()
