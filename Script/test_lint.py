#!/usr/bin/env python3
"""Unit tests for Script/lint.py covering all 10 ChatClientKit repository invariants."""

from __future__ import annotations

import re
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


def make_clean_fixture(dest: Path) -> Path:
    for rel in ("Package.swift", "Package.swift.template", "Upstream.versions", "README.md", ".github/workflows/tests.yml"):
        target = dest / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(REPO_ROOT / rel, target)
    for rel_dir in ("Script", "Sources", "Tests/ChatClientKitBinaryTests"):
        shutil.copytree(REPO_ROOT / rel_dir, dest / rel_dir, ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))
    return dest


class LintRepoAndCLITests(unittest.TestCase):
    def test_real_repo_passes_all_10_checks_by_default(self) -> None:
        self.assertEqual(lint.run_all_checks(REPO_ROOT), [])
        proc = subprocess.run([sys.executable, str(SCRIPT_DIR / "lint.py"), "--root", str(REPO_ROOT)], capture_output=True, text=True, check=False)
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn("all 10 ChatClientKit invariant checks passed", proc.stdout)

    def test_skip_doc_rot_flag_remains_supported(self) -> None:
        proc = subprocess.run([sys.executable, str(SCRIPT_DIR / "lint.py"), "--root", str(REPO_ROOT), "--skip-doc-rot"], capture_output=True, text=True, check=False)
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn("(doc-rot skipped)", proc.stdout)

    def test_cli_exits_nonzero_on_violation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = make_clean_fixture(Path(tmp))
            (root / "README.md").write_text("Run `CHATCLIENTKIT_USE_BINARY=1 swift test`\n", encoding="utf-8")
            proc = subprocess.run([sys.executable, str(SCRIPT_DIR / "lint.py"), "--root", str(root)], capture_output=True, text=True, check=False)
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

    def assertHasError(self, errors: list[str], *needles: str) -> None:
        self.assertTrue(any(all(n in e for n in needles) for e in errors), f"Missing {needles!r} in {errors}")


class Check1ManifestTemplateParityTests(LintInvariantTestBase):
    def test_catches_drift_invalid_url_checksum_and_missing_placeholder(self) -> None:
        pkg = self.root / "Package.swift"
        pkg.write_text(pkg.read_text(encoding="utf-8") + "\n// drifted\n", encoding="utf-8")
        self.assertHasError(lint.check_manifest_template_parity(self.root), "diverges from Package.swift.template")

        # The release flow re-renders the pinned URL/checksum, so read them instead of hard-coding them.
        pinned = re.search(r'url: "([^"]+)",\s*checksum: "([0-9a-f]{64})"', pkg.read_text(encoding="utf-8"))
        self.assertIsNotNone(pinned)
        assert pinned is not None
        url, checksum = pinned.groups()
        self.replace_text("Package.swift", url, "https://example.com/bad.zip")
        self.replace_text("Package.swift", checksum, checksum.upper())
        self.replace_text("Package.swift.template", "__CHECKSUM__", "0" * 64)
        errors = lint.check_manifest_template_parity(self.root)
        self.assertHasError(errors, "Invalid binaryTarget release URL")
        self.assertHasError(errors, "Invalid binaryTarget checksum")
        self.assertHasError(errors, "missing placeholder __CHECKSUM__")


class Check2BinaryIsolationAndServerEventShimTests(LintInvariantTestBase):
    def test_catches_external_deps_in_binary_branch(self) -> None:
        for mf in ("Package.swift", "Package.swift.template"):
            self.replace_text(mf, "        targets: [\n            binaryTarget,", '        dependencies: [\n            .package(url: "https://github.com/ml-explore/mlx-swift", from: "0.33.0"),\n        ],\n        targets: [\n            binaryTarget,')
        errors = lint.check_binary_isolation_and_server_event_shim(self.root)
        self.assertHasError(errors, "Package.swift", "external `dependencies:`")
        self.assertHasError(errors, "Package.swift.template", "external `dependencies:`")

    def test_catches_server_event_product_dep_extra_file_and_non_shim(self) -> None:
        self.replace_text("Package.swift.template", '            .library(name: "ServerEvent", targets: ["ServerEvent"]),\n', "")
        self.replace_text("Package.swift", '            .target(\n                name: "ServerEvent",\n                dependencies: ["ChatClientKit"]\n            ),', '            .target(\n                name: "ServerEvent",\n                dependencies: []\n            ),')
        errors = lint.check_binary_isolation_and_server_event_shim(self.root)
        self.assertHasError(errors, "`ServerEvent` targeting", "import ServerEvent")
        self.assertHasError(errors, 'depend strictly on `["ChatClientKit"]`')

        extra = self.root / "Sources" / "ServerEvent" / "EventSource.swift"
        extra.write_text("public struct Duplicate {}\n", encoding="utf-8")
        self.assertHasError(lint.check_binary_isolation_and_server_event_shim(self.root), "single thin shim")
        extra.unlink()

        (self.root / "Sources" / "ServerEvent" / "ServerEventShim.swift").write_text("@_exported import ChatClientKit\npublic struct Extra {}\n", encoding="utf-8")
        self.assertHasError(lint.check_binary_isolation_and_server_event_shim(self.root), "only `@_exported import ChatClientKit`")


class Check3SourceImportIsolationTests(LintInvariantTestBase):
    def test_allows_access_controlled_bundled_imports_and_ignores_comments_strings(self) -> None:
        probe = self.root / "Sources" / "ChatClientKit" / "MLXClient" / "ProbeOK.swift"
        probe.write_text(
            '@preconcurrency internal import MLXLMCommon\ninternal import Tokenizers\nprivate import MLX\nfileprivate import Cmlx\n'
            '// bare import MLX and ModelConfiguration in a comment\npublic let note = "MLX.Memory ModelConfiguration \\(MLX.Memory.cacheLimit)"\n'
            "public struct Safe {\n    let cfg: ModelConfiguration\n    public func ok() { _ = MLX.Memory.cacheLimit }\n}\n",
            encoding="utf-8",
        )
        self.assertEqual(lint.check_source_import_isolation(self.root), [])

    def test_catches_bad_imports_public_prefixes_symbols_and_verify_drift(self) -> None:
        probe = self.root / "Sources" / "ChatClientKit" / "BadProbe.swift"
        for stmt in ("import MLXLMCommon", "public import MLX", "package import Tokenizers", "@_exported import MLXLLM", "@preconcurrency import MLXVLM", "@_exported internal import Cmlx"):
            with self.subTest(stmt=stmt):
                probe.write_text(f"{stmt}\n", encoding="utf-8")
                self.assertHasError(lint.check_source_import_isolation(self.root), "BadProbe.swift:1", ".swiftinterface")
        for decl in ("public func f() -> MLXLMCommon.ToolCall { fatalError() }", "open class S: Tokenizers.Tokenizer {}", "public typealias A = MLX.MLXArray"):
            with self.subTest(decl=decl):
                probe.write_text(f"{decl}\n", encoding="utf-8")
                self.assertHasError(lint.check_source_import_isolation(self.root), "BadProbe.swift", "bundled module prefix")
        for sym in lint.FORBIDDEN_PUBLIC_SYMBOLS:
            with self.subTest(symbol=sym):
                probe.write_text(f"public func leak(\n    value: {sym}\n) async throws {{\n}}\n", encoding="utf-8")
                self.assertHasError(lint.check_source_import_isolation(self.root), "BadProbe.swift:2", sym)
        probe.unlink()
        self.replace_text("Script/verify-xcframework.sh", '"yyjson",', "")
        self.assertHasError(lint.check_source_import_isolation(self.root), "does not match FORBIDDEN_IMPORTS")


class Check4UpstreamVersionsAndDependencySyncTests(LintInvariantTestBase):
    def test_catches_upstream_format_and_catalyst_tokenizers_violations(self) -> None:
        self.replace_text("Upstream.versions", "026d599e52f3a2cebbecbd5b3f318b800a73ff02", "main")
        self.replace_text("Upstream.versions", "MLX_SWIFT_VERSION=0.33.0", "MLX_SWIFT_VERSION=0.33")
        self.replace_text("Upstream.versions", "https://github.com/ml-explore/mlx-swift.git", "http://github.com/ml-explore/mlx-swift.git")
        self.replace_text("Upstream.versions", "SWIFT_TOKENIZERS_VERSION=0.4.3", "SWIFT_TOKENIZERS_VERSION=0.5.0")
        errors = lint.check_upstream_versions_and_dependency_sync(self.root)
        self.assertHasError(errors, "40-character lowercase hex SHA")
        self.assertHasError(errors, "MLX_SWIFT_VERSION", "semver")
        self.assertHasError(errors, "MLX_SWIFT_REPO", "HTTPS")
        self.assertHasError(errors, "0.5.0", "Catalyst", "artifactbundle")

    def test_catches_manifest_version_bounds_and_products_drift(self) -> None:
        for bad_req in ('"0.3.2" ..< "0.6.0"', '"0.3.2" ... "0.5.0"', 'from: "0.4.3"'):
            with self.subTest(bad_req=bad_req), tempfile.TemporaryDirectory() as tmp:
                r = make_clean_fixture(Path(tmp))
                pkg = r / "Package.swift"
                pkg.write_text(pkg.read_text(encoding="utf-8").replace('"0.3.2" ..< "0.5.0"', bad_req, 1), encoding="utf-8")
                self.assertHasError(lint.check_upstream_versions_and_dependency_sync(r), "Catalyst", "artifactbundle")

        self.replace_text("Package.swift", '.upToNextMinor(from: "0.33.0")', '.upToNextMinor(from: "0.34.0")')
        self.replace_text("Script/assemble.py", '("Tokenizers", "pkg-swift-tokenizers"),', "")
        errors = lint.check_upstream_versions_and_dependency_sync(self.root)
        self.assertHasError(errors, "does not match Upstream.versions `MLX_SWIFT_VERSION=0.33.0`")
        self.assertHasError(errors, "do not match Script/assemble.py PRODUCTS")


class Check5PlatformAndSliceParityTests(LintInvariantTestBase):
    def test_catches_platform_and_slice_mismatches_across_all_files(self) -> None:
        self.replace_text("Package.swift", ".macOS(.v14),", ".macOS(.v15),")
        self.replace_text("Script/assemble.py", '"IPHONEOS_DEPLOYMENT_TARGET": "17.0"', '"IPHONEOS_DEPLOYMENT_TARGET": "18.0"')
        self.replace_text("Script/verify-xcframework.sh", '("ios", "maccatalyst"): ({"arm64", "x86_64"}, "17.0"),', "")
        self.replace_text("Script/verify-xcframework.sh", '("macos", None): ({"arm64", "x86_64"}, "14.0"),', '("macos", None): ({"arm64", "x86_64"}, "15.0"),')
        self.replace_text("Script/test-xcframework-consumer.sh", ".macCatalyst(.v17)", ".macCatalyst(.v18)")
        self.replace_text("Script/build.sh", 'PLATFORMS="macos,ios,iossimulator,maccatalyst"', 'PLATFORMS="macos,ios,iossimulator"')
        self.replace_text("Script/build.sh", '        maccatalyst)  archive_platform "maccatalyst" "generic/platform=macOS,variant=Mac Catalyst" "Release-maccatalyst" "macosx" "arm64 x86_64" ;;', "")
        errors = lint.check_platform_and_slice_parity(self.root)
        for needle in ("Package.swift source branch platforms", "IPHONEOS_DEPLOYMENT_TARGET='18.0'", "missing slice ('ios', 'maccatalyst')", "minos='15.0'", "test-xcframework-consumer.sh", "default PLATFORMS=", 'missing `archive_platform "maccatalyst"'):
            self.assertHasError(errors, needle)


class Check6XCFrameworkPackagingGuardrailsTests(LintInvariantTestBase):
    def test_catches_project_leak_missing_target_guardrails_and_build_sh_regressions(self) -> None:
        self.replace_text("Script/assemble.py", 'PROJECT_COMMON = {**COMMON_PLATFORM, "ALWAYS_SEARCH_USER_PATHS": "NO", "CLANG_ENABLE_MODULES": "YES"}', 'PROJECT_COMMON = {**COMMON_PLATFORM, "OTHER_SWIFT_FLAGS": "-no-clang-module-breadcrumbs", "SWIFT_SERIALIZE_DEBUGGING_OPTIONS": "NO"}')
        self.replace_text("Script/assemble.py", '"MACH_O_TYPE": "mh_dylib",', '"MACH_O_TYPE": "staticlib",')
        self.replace_text("Script/assemble.py", '"BUILD_LIBRARY_FOR_DISTRIBUTION": "YES",', '"BUILD_LIBRARY_FOR_DISTRIBUTION": "NO",')
        self.replace_text("Script/assemble.py", '"OTHER_SWIFT_FLAGS": "$(inherited) -Xfrontend -no-clang-module-breadcrumbs",', '"OTHER_SWIFT_FLAGS": "$(inherited)",')
        self.replace_text("Script/assemble.py", '"SWIFT_SERIALIZE_DEBUGGING_OPTIONS": "NO",', '"SWIFT_SERIALIZE_DEBUGGING_OPTIONS": "YES",')
        self.replace_text("Script/build.sh", "SKIP_INSTALL=NO ONLY_ACTIVE_ARCH=NO", "SKIP_INSTALL=NO BUILD_LIBRARY_FOR_DISTRIBUTION=YES ONLY_ACTIVE_ARCH=NO")
        self.replace_text("Script/build.sh", "-fmacro-prefix-map=$raw_from=$to", "-DNO_PREFIX_MAP")
        self.replace_text("Script/build.sh", "-fmacro-prefix-map=$resolved_from=$to", "-DNO_PREFIX_MAP")
        self.replace_text("Script/build.sh", "Versions/A/Resources/default.metallib", "Versions/A/Resources/other.bin")
        self.replace_text("Script/build.sh", 'rel="mlx.metallib"', 'rel="other.metallib"')
        self.replace_text("Script/build.sh", 'find "$framework" -name "mlx-swift_Cmlx.bundle" -type d -prune -exec rm -rf {} +', "true")
        self.replace_text("Script/build.sh", 'ditto -c -k --sequesterRsrc --keepParent "$(basename "$XCFRAMEWORK")" "$(basename "$ZIP_PATH")"', 'zip -r "$(basename "$ZIP_PATH")" "$(basename "$XCFRAMEWORK")"')
        errors = lint.check_xcframework_packaging_guardrails(self.root)
        for needle in (
            "-no-clang-module-breadcrumbs in PROJECT_COMMON", "SWIFT_SERIALIZE_DEBUGGING_OPTIONS in PROJECT_COMMON",
            "MACH_O_TYPE='mh_dylib'", "BUILD_LIBRARY_FOR_DISTRIBUTION='YES'", "OTHER_SWIFT_FLAGS must include `-no-clang-module-breadcrumbs`", "SWIFT_SERIALIZE_DEBUGGING_OPTIONS='NO'",
            "must NOT pass BUILD_LIBRARY_FOR_DISTRIBUTION=YES", "-fmacro-prefix-map=", "Versions/A/Resources/default.metallib", "mlx.metallib", "mlx-swift_Cmlx.bundle", "ditto -c -k --sequesterRsrc --keepParent", "invokes `zip`",
        ):
            self.assertHasError(errors, needle)


class Check7SourceDefaultCIAndDocRotHygieneTests(LintInvariantTestBase):
    LEGACY_SOURCE_DEFAULT = 'let useSource = ProcessInfo.processInfo.environment["CHATCLIENTKIT_USE_SOURCE"] == "1"\n'
    SOURCE_DEFAULT = 'let useSource = environment["CHATCLIENTKIT_USE_SOURCE"] == "1" || environment["CHATCLIENTKIT_USE_BINARY"] != "1"\n'

    def test_catches_binary_default_and_dropped_legacy_source_flag(self) -> None:
        self.replace_text("Package.swift.template", self.SOURCE_DEFAULT, self.LEGACY_SOURCE_DEFAULT)
        self.replace_text("Package.swift", self.SOURCE_DEFAULT, 'let useSource = environment["CHATCLIENTKIT_USE_BINARY"] != "1"\n')
        errors = lint.check_ci_and_doc_rot_hygiene(self.root, skip_doc_rot=True)
        self.assertHasError(errors, "Package.swift.template `useSource` must default to source")
        self.assertHasError(errors, "Package.swift `useSource` must still honor legacy `CHATCLIENTKIT_USE_SOURCE=1`")
        self.assertFalse(any("Package.swift `useSource` must default to source" in e for e in errors), errors)

    def test_catches_ci_misconfigurations(self) -> None:
        self.replace_text(".github/workflows/tests.yml", "    timeout-minutes: 30\n", '    timeout-minutes: 30\n    env:\n      CHATCLIENTKIT_USE_BINARY: "1"\n')
        self.replace_text(".github/workflows/tests.yml", "      OPENROUTER_API_KEY:", '      CHATCLIENTKIT_USE_SOURCE: "1"\n      OPENROUTER_API_KEY:')
        self.replace_text(".github/workflows/tests.yml", "\njobs:", '\nenv:\n  CHATCLIENTKIT_USE_BINARY: "1"\n\njobs:')
        self.replace_text(".github/workflows/tests.yml", "python3 ./Script/lint.py", "echo noop")
        errors = lint.check_ci_and_doc_rot_hygiene(self.root, skip_doc_rot=True)
        self.assertHasError(errors, "job `unit-tests` runs `swift test` with `CHATCLIENTKIT_USE_BINARY`")
        self.assertHasError(errors, "job `integration-tests` runs `swift test` with `CHATCLIENTKIT_USE_SOURCE`")
        self.assertHasError(errors, "sets `CHATCLIENTKIT_USE_BINARY` at workflow level")
        self.assertHasError(errors, "must execute `python3 ./Script/lint.py`")

        self.replace_text(".github/workflows/tests.yml", "echo noop", "python3 ./Script/lint.py --skip-doc-rot")
        self.assertHasError(lint.check_ci_and_doc_rot_hygiene(self.root, skip_doc_rot=True), "without `--skip-doc-rot`")

        (self.root / ".github" / "workflows" / "tests.yml").write_text("on: push\njobs:\n  lint:\n    steps:\n      - run: python3 ./Script/lint.py\n", encoding="utf-8")
        self.assertHasError(lint.check_ci_and_doc_rot_hygiene(self.root, skip_doc_rot=True), "must run `swift test`")

    def test_catches_test_sh_without_binary_opt_in(self) -> None:
        self.replace_text("Script/test.sh", "export CHATCLIENTKIT_USE_BINARY=1\n", "")
        self.replace_text("Script/test.sh", "unset CHATCLIENTKIT_USE_SOURCE\n", "")
        errors = lint.check_ci_and_doc_rot_hygiene(self.root, skip_doc_rot=True)
        self.assertHasError(errors, "Script/test.sh must `export CHATCLIENTKIT_USE_BINARY=1`")
        self.assertHasError(errors, "Script/test.sh must `unset CHATCLIENTKIT_USE_SOURCE`")

    def test_catches_doc_rot_symbols_binary_swift_test_and_honors_skip_doc_rot(self) -> None:
        cases = (
            ("chatCompletion", "let r = try await client.chatCompletion {}"),
            ("streamingChatCompletion", "let s = try await client.streamingChatCompletion {}"),
            ("ChatServiceErrorCollector", "Uses `ChatServiceErrorCollector`."),
            ("RemoteChatStreamProcessor", "Uses `RemoteChatStreamProcessor`."),
            (".chatCompletionChunk", "case let .chatCompletionChunk(chunk):"),
            (".fileData", ".fileData(payload)"),
            (".jsonSchema", '.jsonSchema(name: "t")'),
            ("binary swift test", "- Test: `CHATCLIENTKIT_USE_BINARY=1 swift test`"),
            ("exported binary swift test", "```sh\nexport CHATCLIENTKIT_USE_BINARY=1\nswift test\n```"),
        )
        for label, snippet in cases:
            with self.subTest(case=label):
                (self.root / "README.md").write_text(f"# Readme\n\n{snippet}\n", encoding="utf-8")
                self.assertTrue(lint.check_ci_and_doc_rot_hygiene(self.root, skip_doc_rot=False), f"Expected Check 7 failure for {label!r}")
        self.assertEqual(lint.check_ci_and_doc_rot_hygiene(self.root, skip_doc_rot=True), [])
        (self.root / "README.md").write_text("# Readme\n\n- Test: `swift test`\n\n```sh\nCHATCLIENTKIT_USE_BINARY=1 swift build\nswift test\n```\n", encoding="utf-8")
        self.assertEqual(lint.check_ci_and_doc_rot_hygiene(self.root, skip_doc_rot=False), [])


class Check8BinaryTestsIsolationTests(LintInvariantTestBase):
    def test_catches_testable_and_bundled_module_imports(self) -> None:
        self.replace_text("Tests/ChatClientKitBinaryTests/ChatClientKitBinaryTests.swift", "import ChatClientKit", "@testable import ChatClientKit")
        self.assertHasError(lint.check_binary_tests_isolation(self.root), "@testable import ChatClientKit")

        probe = self.root / "Tests" / "ChatClientKitBinaryTests" / "BadBinaryTest.swift"
        for mod in ("MLX", "MLXLLM", "MLXVLM", "MLXLMCommon", "Tokenizers", "Cmlx", "Jinja", "Numerics", "yyjson"):
            with self.subTest(module=mod):
                probe.write_text(f"@preconcurrency internal import {mod}\n", encoding="utf-8")
                self.assertHasError(lint.check_binary_tests_isolation(self.root), "BadBinaryTest.swift:1", f"`{mod}`")
        probe.unlink()


class Check9TargetScopedSwiftFlagsTests(LintInvariantTestBase):
    def test_forbids_swift_compiler_and_linkage_flags_in_project_common(self) -> None:
        self.replace_text(
            "Script/assemble.py",
            'PROJECT_COMMON = {**COMMON_PLATFORM, "ALWAYS_SEARCH_USER_PATHS": "NO", "CLANG_ENABLE_MODULES": "YES"}',
            'PROJECT_COMMON = {**COMMON_PLATFORM, "SWIFT_VERSION": "6.0", "SWIFT_STRICT_CONCURRENCY": "complete", "BUILD_LIBRARY_FOR_DISTRIBUTION": "YES", "MACH_O_TYPE": "mh_dylib"}',
        )
        errors = lint.check_target_scoped_swift_flags(self.root)
        for flag in ("SWIFT_VERSION", "SWIFT_STRICT_CONCURRENCY", "BUILD_LIBRARY_FOR_DISTRIBUTION", "MACH_O_TYPE"):
            self.assertHasError(errors, "[Check 9]", f"`{flag}`", "PROJECT_COMMON")

    def test_forbids_flags_in_lowercase_project_common_and_project_release(self) -> None:
        self.replace_text("Script/assemble.py", 'PROJECT_COMMON = {**COMMON_PLATFORM, "ALWAYS_SEARCH_USER_PATHS": "NO", "CLANG_ENABLE_MODULES": "YES"}', 'project_common = {**COMMON_PLATFORM, "SWIFT_VERSION": "6.0"}')
        self.replace_text("Script/assemble.py", "{**PROJECT_COMMON,", "{**project_common,")
        self.replace_text("Script/assemble.py", "{**PROJECT_COMMON,", '{**project_common, "SWIFT_STRICT_CONCURRENCY": "complete",')
        errors = lint.check_target_scoped_swift_flags(self.root)
        self.assertHasError(errors, "[Check 9]", "`SWIFT_VERSION`", "project_common")
        self.assertHasError(errors, "[Check 9]", "`SWIFT_STRICT_CONCURRENCY`", "project-release")


class Check10BinaryTestsAssertionsTests(LintInvariantTestBase):
    def test_catches_smoke_only_tests_and_comment_or_string_decoys(self) -> None:
        probe = self.root / "Tests" / "ChatClientKitBinaryTests" / "SmokeTests.swift"
        probe.write_text(
            'import ChatClientKit\nimport Testing\nstruct SmokeTests {\n'
            '    @Test func smokeWithoutAssertion() { _ = ChatRequestBody(messages: []) }\n'
            '    @Test("decoy") @MainActor func decoyCommentAndString() {\n'
            '        // #expect(true)\n        let s = "#require(true) #expect(1 == 1)"\n        _ = s\n    }\n'
            '    @Test(.tags(.fast)) func `valid require test`(cb: () -> Void = {}) throws {\n'
            '        _ = try #require(Optional(1))\n    }\n'
            "}\n",
            encoding="utf-8",
        )
        errors = lint.check_binary_tests_assertions(self.root)
        self.assertHasError(errors, "[Check 10]", "smokeWithoutAssertion")
        self.assertHasError(errors, "[Check 10]", "decoyCommentAndString")
        self.assertFalse(any("valid require test" in e for e in errors), errors)

    def test_catches_binary_test_target_with_zero_tests(self) -> None:
        (self.root / "Tests" / "ChatClientKitBinaryTests" / "ChatClientKitBinaryTests.swift").write_text("import ChatClientKit\nstruct Empty {}\n", encoding="utf-8")
        self.assertHasError(lint.check_binary_tests_assertions(self.root), "[Check 10]", "No `@Test` functions")


if __name__ == "__main__":
    unittest.main()
