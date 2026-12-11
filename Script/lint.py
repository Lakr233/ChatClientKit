#!/usr/bin/env python3
"""Enforce ChatClientKit repository, packaging, import-isolation, CI, and doc invariants."""

from __future__ import annotations

import argparse
import ast
import re
import sys
from pathlib import Path
from typing import Callable
from urllib.parse import urlparse

RELEASE_URL_RE = re.compile(
    r"^https://github\.com/Lakr233/ChatClientKit/releases/download/"
    r"xcframework\.[0-9a-f]+\.[0-9]+/ChatClientKit\.xcframework\.zip$"
)
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
SHA1_RE = re.compile(r"^[0-9a-f]{40}$")
SEMVER_RE = re.compile(r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$")

# Must stay in exact sync with FORBIDDEN_IMPORTS in Script/verify-xcframework.sh.
FORBIDDEN_PUBLIC_MODULES: frozenset[str] = frozenset({
    "Cmlx",
    "Jinja",
    "MLX",
    "MLXFast",
    "MLXFFT",
    "MLXLinalg",
    "MLXLLM",
    "MLXLMCommon",
    "MLXNN",
    "MLXOptimizers",
    "MLXRandom",
    "MLXVLM",
    "Numerics",
    "ServerEvent",
    "Tokenizers",
    "TokenizersCore",
    "TokenizersRust",
    "TokenizersSwiftBackend",
    "yyjson",
})

# Binary tests intentionally import ServerEvent to verify the shim, but must
# never import bundled third-party modules directly.
BINARY_TEST_FORBIDDEN_MODULES: frozenset[str] = FORBIDDEN_PUBLIC_MODULES - {"ServerEvent"}

FORBIDDEN_PUBLIC_SYMBOLS: frozenset[str] = frozenset({
    "ModelConfiguration",
    "ModelContainer",
    "ToolCallFormat",
    "GenerateParameters",
    "UserInput",
    "LMInput",
    "TokenizerLoader",
    "AutoTokenizer",
})

QUALIFIED_FORBIDDEN_MODULE_RE = re.compile(
    r"\b(" + "|".join(sorted(FORBIDDEN_PUBLIC_MODULES)) + r")\."
)
FORBIDDEN_SYMBOL_RE = re.compile(
    r"\b(" + "|".join(sorted(FORBIDDEN_PUBLIC_SYMBOLS)) + r")\b"
)

SWIFT_IMPORT_RE = re.compile(
    r"^\s*"
    r"(?P<prefix>(?:(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?|"
    r"\b(?:public|package|internal|fileprivate|private)\b)\s+)*)"
    r"import\s+"
    r"(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?"
    r"(?P<module>[A-Za-z_][A-Za-z0-9_]*)\b"
)
SWIFT_ATTR_RE = re.compile(r"@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?")
SWIFT_ACCESS_RE = re.compile(r"\b(public|package|internal|fileprivate|private)\b")

_SWIFT_DECL_AFTER_ACCESS = (
    r"(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?|"
    r"(?:static|class|final|nonisolated(?:\(unsafe\))?|override|convenience|required|"
    r"mutating|nonmutating|consuming|borrowing|indirect|async|distributed|"
    r"weak|unowned|lazy|private\(set\)|fileprivate\(set\)|internal\(set\)|"
    r"actor|struct|enum|protocol|extension|func|init|subscript|var|let|"
    r"typealias|associatedtype|operator|precedencegroup|prefix|infix|postfix)\b)"
)
PUBLIC_DECL_RE = re.compile(rf"(?<!\.)\b(?:public|open)\b\s+{_SWIFT_DECL_AFTER_ACCESS}")

MAX_SWIFT_TOKENIZERS_EXCLUSIVE = (0, 5, 0)

EXPECTED_PLATFORM_SWIFTPM = {
    "macOS": "v14",
    "iOS": "v17",
    "macCatalyst": "v17",
}
EXPECTED_SLICE_MINOS = {
    ("macos", None): "14.0",
    ("ios", None): "17.0",
    ("ios", "simulator"): "17.0",
    ("ios", "maccatalyst"): "17.0",
}

DOC_ROT_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("chatCompletion", re.compile(r"\bchatCompletion\b")),
    ("streamingChatCompletion", re.compile(r"\bstreamingChatCompletion\b")),
    ("ChatServiceErrorCollector", re.compile(r"\bChatServiceErrorCollector\b")),
    ("RemoteChatStreamProcessor", re.compile(r"\bRemoteChatStreamProcessor\b")),
    (".chatCompletionChunk", re.compile(r"\.chatCompletionChunk\b")),
    (".fileData", re.compile(r"\.fileData\b")),
    (".jsonSchema", re.compile(r"\.jsonSchema\b")),
)


def parse_semver(value: str) -> tuple[int, int, int] | None:
    match = SEMVER_RE.match(value.strip())
    if not match:
        return None
    return (int(match.group(1)), int(match.group(2)), int(match.group(3)))


def is_https_url(value: str) -> bool:
    parsed = urlparse(value.strip())
    return parsed.scheme == "https" and bool(parsed.netloc) and bool(parsed.path.strip("/"))


def is_bundled_module(module: str, forbidden: frozenset[str]) -> bool:
    return module in forbidden or module.startswith(("MLX", "Tokenizers"))


def strip_swift_comments(text: str, *, strip_strings: bool = False) -> str:
    """Strip Swift // and nested /* */ comments while preserving newlines and line numbers."""
    out: list[str] = []
    n = len(text)
    i = 0

    while i < n:
        ch = text[i]

        # Single-line comment
        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
            continue

        # Nested block comment
        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            depth = 1
            out.append("  ")
            i += 2
            while i < n and depth > 0:
                if text[i] == "/" and i + 1 < n and text[i + 1] == "*":
                    depth += 1
                    out.append("  ")
                    i += 2
                elif text[i] == "*" and i + 1 < n and text[i + 1] == "/":
                    depth -= 1
                    out.append("  ")
                    i += 2
                elif text[i] == "\n":
                    out.append("\n")
                    i += 1
                else:
                    out.append(" ")
                    i += 1
            continue

        # Extended or regular Swift string literal (#*"..."# or #*"""..."""#*)
        if ch == "#" or ch == '"':
            j = i
            while j < n and text[j] == "#":
                j += 1
            hashes = j - i
            if j < n and text[j] == '"':
                is_multiline = text[j : j + 3] == '"""'
                delim_quotes = '"""' if is_multiline else '"'
                close_seq = delim_quotes + ("#" * hashes)
                open_len = hashes + len(delim_quotes)
                out.append(text[i : i + open_len])
                i += open_len
                while i < n:
                    if text[i] == "\\" and text[i + 1 : i + 1 + hashes] == "#" * hashes:
                        esc_end = min(i + 2 + hashes, n)
                        seg = text[i:esc_end]
                        out.append("".join("\n" if c == "\n" else " " for c in seg) if strip_strings else seg)
                        i = esc_end
                        continue
                    if text.startswith(close_seq, i):
                        out.append(close_seq)
                        i += len(close_seq)
                        break
                    c = text[i]
                    if strip_strings and c != "\n":
                        out.append(" ")
                    else:
                        out.append(c)
                    i += 1
                continue

        out.append(ch)
        i += 1

    return "".join(out)


def extract_balanced_block(text: str, open_idx: int, open_ch: str, close_ch: str) -> tuple[str, int] | None:
    """Return (inner_text, close_idx) matching open_ch at open_idx, ignoring string literals."""
    if open_idx < 0 or open_idx >= len(text) or text[open_idx] != open_ch:
        return None
    depth = 0
    n = len(text)
    i = open_idx
    while i < n:
        ch = text[i]
        if ch == '"':
            i += 1
            while i < n:
                if text[i] == "\\":
                    i += 2
                    continue
                if text[i] == '"':
                    i += 1
                    break
                i += 1
            continue
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return text[open_idx + 1 : i], i
        i += 1
    return None


def split_top_level_commas(text: str) -> list[str]:
    """Split Swift argument/array text on top-level commas, respecting nesting and strings."""
    parts: list[str] = []
    buf: list[str] = []
    depth_paren = depth_brack = depth_brace = 0
    n = len(text)
    i = 0
    while i < n:
        ch = text[i]
        if ch == '"':
            start = i
            i += 1
            while i < n:
                if text[i] == "\\":
                    i += 2
                    continue
                if text[i] == '"':
                    i += 1
                    break
                i += 1
            buf.append(text[start:i])
            continue
        if ch == "(":
            depth_paren += 1
        elif ch == ")":
            depth_paren = max(depth_paren - 1, 0)
        elif ch == "[":
            depth_brack += 1
        elif ch == "]":
            depth_brack = max(depth_brack - 1, 0)
        elif ch == "{":
            depth_brace += 1
        elif ch == "}":
            depth_brace = max(depth_brace - 1, 0)
        elif ch == "," and depth_paren == 0 and depth_brack == 0 and depth_brace == 0:
            item = "".join(buf).strip()
            if item:
                parts.append(item)
            buf = []
            i += 1
            continue
        buf.append(ch)
        i += 1
    tail = "".join(buf).strip()
    if tail:
        parts.append(tail)
    return parts


def parse_named_args(call_body: str) -> dict[str, str]:
    args: dict[str, str] = {}
    for item in split_top_level_commas(call_body):
        match = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.*)$", item, re.DOTALL)
        if match:
            args[match.group(1)] = match.group(2).strip()
    return args


def find_call_bodies(text: str, pattern: re.Pattern[str]) -> list[str]:
    """Find all matches of pattern ending with '(' and return their balanced inner bodies."""
    bodies: list[str] = []
    pos = 0
    while True:
        match = pattern.search(text, pos)
        if not match:
            break
        open_idx = match.end() - 1
        extracted = extract_balanced_block(text, open_idx, "(", ")")
        if extracted is None:
            pos = match.end()
            continue
        inner, close_idx = extracted
        bodies.append(inner)
        pos = close_idx + 1
    return bodies


def split_manifest_branches(manifest_text: str) -> tuple[str | None, str | None]:
    """Extract (source_branch, binary_branch) from `if useSource { ... } else { ... }`."""
    clean = strip_swift_comments(manifest_text, strip_strings=False)
    match = re.search(r"\bif\s+useSource\s*\{", clean)
    if not match:
        return None, None
    source_block = extract_balanced_block(clean, match.end() - 1, "{", "}")
    if source_block is None:
        return None, None
    source_body, source_end = source_block
    else_match = re.match(r"\s*else\s*\{", clean[source_end + 1 :])
    if not else_match:
        return source_body, None
    binary_open = source_end + 1 + else_match.end() - 1
    binary_block = extract_balanced_block(clean, binary_open, "{", "}")
    if binary_block is None:
        return source_body, None
    return source_body, binary_block[0]


def parse_package_call(branch_text: str) -> dict[str, str] | None:
    bodies = find_call_bodies(branch_text, re.compile(r"\bPackage\s*\("))
    if not bodies:
        return None
    return parse_named_args(bodies[0])


def parse_swift_string_list(expr: str) -> list[str] | None:
    expr = expr.strip()
    if not (expr.startswith("[") and expr.endswith("]")):
        return None
    items = split_top_level_commas(expr[1:-1])
    values: list[str] = []
    for item in items:
        m = re.fullmatch(r'"([^"]*)"', item.strip())
        if not m:
            return None
        values.append(m.group(1))
    return values


def parse_upstream_versions(path: Path) -> dict[str, str]:
    result: dict[str, str] = {}
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        result[key.strip()] = value.strip()
    return result


def _eval_ast_node(node: ast.AST, env: dict[str, object]) -> object:
    if isinstance(node, ast.Constant):
        return node.value
    if isinstance(node, ast.Name):
        if node.id in env:
            return env[node.id]
        raise ValueError(f"unresolved name: {node.id}")
    if isinstance(node, ast.Dict):
        out: dict[object, object] = {}
        for k_node, v_node in zip(node.keys, node.values):
            if k_node is None:
                unpacked = _eval_ast_node(v_node, env)
                if not isinstance(unpacked, dict):
                    raise ValueError("non-dict unpack")
                out.update(unpacked)
            else:
                out[_eval_ast_node(k_node, env)] = _eval_ast_node(v_node, env)
        return out
    if isinstance(node, ast.List):
        return [_eval_ast_node(elt, env) for elt in node.elts]
    if isinstance(node, ast.Tuple):
        return tuple(_eval_ast_node(elt, env) for elt in node.elts)
    if isinstance(node, ast.Set):
        return {_eval_ast_node(elt, env) for elt in node.elts}
    raise ValueError(f"unsupported AST node: {type(node).__name__}")


def load_python_bindings(path: Path) -> tuple[dict[str, object], ast.Module]:
    tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
    env: dict[str, object] = {}

    def visit_block(stmts: list[ast.stmt]) -> None:
        for stmt in stmts:
            if isinstance(stmt, ast.Assign) and len(stmt.targets) == 1 and isinstance(stmt.targets[0], ast.Name):
                try:
                    env[stmt.targets[0].id] = _eval_ast_node(stmt.value, env)
                except ValueError:
                    pass
            elif isinstance(stmt, ast.AnnAssign) and isinstance(stmt.target, ast.Name) and stmt.value is not None:
                try:
                    env[stmt.target.id] = _eval_ast_node(stmt.value, env)
                except ValueError:
                    pass
            elif isinstance(stmt, ast.FunctionDef):
                visit_block(stmt.body)

    visit_block(tree.body)
    return env, tree


def strip_shell_comments(text: str) -> str:
    """Remove shell comments outside quotes while preserving $#, quoted strings, and line numbers."""
    cleaned_lines: list[str] = []
    for line in text.splitlines():
        in_single = False
        in_double = False
        escaped = False
        cut = len(line)
        for idx, ch in enumerate(line):
            if escaped:
                escaped = False
                continue
            if ch == "\\" and not in_single:
                escaped = True
                continue
            if ch == "'" and not in_double:
                in_single = not in_single
                continue
            if ch == '"' and not in_single:
                in_double = not in_double
                continue
            if ch == "#" and not in_single and not in_double:
                if idx == 0 or line[idx - 1] in " \t;|&(":
                    cut = idx
                    break
        cleaned_lines.append(line[:cut])
    return "\n".join(cleaned_lines)


def lookup_binding(bindings: dict[str, object], *names: str) -> object | None:
    for name in names:
        if name in bindings:
            return bindings[name]
    return None


# ---------------------------------------------------------------------------
# Check 1: Package.swift <-> Package.swift.template parity
# ---------------------------------------------------------------------------
def check_manifest_template_parity(root: Path) -> list[str]:
    errors: list[str] = []
    pkg_path = root / "Package.swift"
    tpl_path = root / "Package.swift.template"

    for path in (pkg_path, tpl_path):
        if not path.is_file():
            errors.append(
                f"[Check 1] Missing {path.name}: Package.swift is rendered from Package.swift.template "
                "during release publishing via ./Script/build-manifest.sh."
            )
    if errors:
        return errors

    pkg_bytes = pkg_path.read_bytes()
    tpl_bytes = tpl_path.read_bytes()
    pkg_text = pkg_bytes.decode("utf-8")
    tpl_text = tpl_bytes.decode("utf-8")

    for placeholder in ("__DOWNLOAD_URL__", "__CHECKSUM__"):
        if placeholder not in tpl_text:
            errors.append(
                f"[Check 1] Package.swift.template is missing placeholder {placeholder}: "
                "./Script/build-manifest.sh substitutes __DOWNLOAD_URL__ and __CHECKSUM__ when publishing releases."
            )

    _, binary_branch = split_manifest_branches(pkg_text)
    if binary_branch is None:
        errors.append(
            "[Check 1] Could not locate `if useSource { ... } else { ... }` binary branch in Package.swift "
            "to extract the release URL and checksum."
        )
        return errors

    binary_calls = find_call_bodies(binary_branch, re.compile(r"\.binaryTarget\s*\("))
    url_val: str | None = None
    checksum_val: str | None = None
    for body in binary_calls:
        args = parse_named_args(body)
        if "url" in args and "checksum" in args:
            u_match = re.fullmatch(r'"([^"]*)"', args["url"])
            c_match = re.fullmatch(r'"([^"]*)"', args["checksum"])
            url_val = u_match.group(1) if u_match else args["url"]
            checksum_val = c_match.group(1) if c_match else args["checksum"]
            break

    if not url_val or not checksum_val:
        errors.append(
            "[Check 1] Package.swift binary branch must declare a remote .binaryTarget with url and checksum "
            "so release consumers can download ChatClientKit.xcframework.zip without external dependencies."
        )
        return errors

    if not RELEASE_URL_RE.match(url_val):
        errors.append(
            f"[Check 1] Invalid binaryTarget release URL in Package.swift: {url_val!r}. "
            "Expected https://github.com/Lakr233/ChatClientKit/releases/download/xcframework.<hex>.<rev>/ChatClientKit.xcframework.zip "
            "so releases remain tied to verifiable xcframework binary tags."
        )

    if not SHA256_RE.match(checksum_val):
        errors.append(
            f"[Check 1] Invalid binaryTarget checksum in Package.swift: {checksum_val!r}. "
            "Expected a 64-character lowercase hex SHA-256 digest matching `shasum -a 256 ChatClientKit.xcframework.zip`."
        )

    rendered = tpl_text.replace("__DOWNLOAD_URL__", url_val).replace("__CHECKSUM__", checksum_val)
    if re.search(r"__[A-Z0-9_]+__", rendered):
        errors.append("[Check 1] Unexpanded template placeholder remained after substituting Package.swift.template.")

    if rendered.encode("utf-8") != pkg_bytes:
        errors.append(
            "[Check 1] Package.swift diverges from Package.swift.template after substituting __DOWNLOAD_URL__ and __CHECKSUM__: "
            "./Script/build-manifest.sh regenerates Package.swift from Package.swift.template on release, so any out-of-sync edits "
            "will be silently overwritten or break release manifest generation."
        )

    return errors


# ---------------------------------------------------------------------------
# Check 2: Binary-mode manifest isolation & ServerEvent shim integrity
# ---------------------------------------------------------------------------
def check_binary_isolation_and_server_event_shim(root: Path) -> list[str]:
    errors: list[str] = []

    for filename in ("Package.swift", "Package.swift.template"):
        path = root / filename
        if not path.is_file():
            errors.append(f"[Check 2] Missing {filename}.")
            continue
        source_branch, binary_branch = split_manifest_branches(path.read_text(encoding="utf-8"))
        if source_branch is None or binary_branch is None:
            errors.append(
                f"[Check 2] {filename} must have both `if useSource` (source) and `else` (binary) branches "
                "so source development and zero-dependency binary consumption stay cleanly separated."
            )
            continue

        binary_pkg = parse_package_call(binary_branch)
        if binary_pkg is None:
            errors.append(f"[Check 2] {filename} binary branch is missing a `Package(...)` declaration.")
        else:
            deps_expr = binary_pkg.get("dependencies")
            if deps_expr is not None:
                inner = deps_expr.strip()
                if not re.fullmatch(r"\[\s*\]", inner):
                    errors.append(
                        f"[Check 2] {filename} binary (`else`) branch declares external `dependencies:` ({inner}): "
                        "binary consumers link the self-contained ChatClientKit.xcframework and must require zero external SwiftPM dependencies."
                    )
            if re.search(r"\.package\s*\(", binary_branch):
                errors.append(
                    f"[Check 2] {filename} binary (`else`) branch references `.package(...)`: "
                    "binary mode must declare zero external dependencies so consuming apps do not fetch MLX or swift-tokenizers."
                )

        for branch_name, branch_text in (("source", source_branch), ("binary", binary_branch)):
            pkg = parse_package_call(branch_text)
            if pkg is None:
                errors.append(f"[Check 2] {filename} {branch_name} branch is missing a `Package(...)` declaration.")
                continue

            products_expr = pkg.get("products", "")
            library_targets: dict[str, list[str]] = {}
            for lib_body in find_call_bodies(products_expr, re.compile(r"\.library\s*\(")):
                lib_args = parse_named_args(lib_body)
                name_match = re.fullmatch(r'"([^"]*)"', lib_args.get("name", ""))
                targets = parse_swift_string_list(lib_args.get("targets", ""))
                if name_match and targets is not None:
                    library_targets[name_match.group(1)] = targets

            for required_lib in ("ChatClientKit", "ServerEvent"):
                if library_targets.get(required_lib) != [required_lib]:
                    errors.append(
                        f"[Check 2] {filename} {branch_name} branch must declare library product "
                        f"`{required_lib}` targeting `[\"{required_lib}\"]` (found {library_targets.get(required_lib)!r}): "
                        "downstream apps rely on both `ChatClientKit` and `ServerEvent` products for `import ServerEvent` compatibility."
                    )

            targets_expr = pkg.get("targets", "")
            server_event_deps: list[str] | None = None
            for target_body in find_call_bodies(targets_expr, re.compile(r"\.target\s*\(")):
                t_args = parse_named_args(target_body)
                name_match = re.fullmatch(r'"([^"]*)"', t_args.get("name", ""))
                if name_match and name_match.group(1) == "ServerEvent":
                    server_event_deps = parse_swift_string_list(t_args.get("dependencies", ""))
                    break

            if server_event_deps != ["ChatClientKit"]:
                errors.append(
                    f"[Check 2] {filename} {branch_name} branch target `ServerEvent` must depend strictly on `[\"ChatClientKit\"]` "
                    f"(found {server_event_deps!r}): `ServerEvent` is a thin re-export shim preserving downstream `import ServerEvent` compatibility."
                )

    shim_dir = root / "Sources" / "ServerEvent"
    if not shim_dir.is_dir():
        errors.append(
            "[Check 2] Missing Sources/ServerEvent/ directory: a thin shim (`@_exported import ChatClientKit`) "
            "is required for downstream `import ServerEvent` compatibility."
        )
        return errors

    files = sorted(p for p in shim_dir.rglob("*") if p.is_file())
    if len(files) != 1 or files[0].suffix != ".swift":
        rel_files = [p.relative_to(root).as_posix() for p in files]
        errors.append(
            f"[Check 2] Sources/ServerEvent/ must contain only the single thin shim Swift file (found {rel_files}): "
            "SSE implementation sources live under Sources/ChatClientKit/ServerEvent/ to avoid duplicate symbols in the dynamic "
            "ChatClientKit.xcframework while keeping downstream `import ServerEvent` compatibility."
        )
        return errors

    shim_file = files[0]
    cleaned = strip_swift_comments(shim_file.read_text(encoding="utf-8"), strip_strings=False)
    meaningful_lines = [line.strip() for line in cleaned.splitlines() if line.strip()]
    if meaningful_lines != ["@_exported import ChatClientKit"]:
        errors.append(
            f"[Check 2] {shim_file.relative_to(root).as_posix()} must contain only `@_exported import ChatClientKit` "
            f"(found {meaningful_lines!r}): keeping Sources/ServerEvent/ as a pure re-export shim preserves downstream "
            "`import ServerEvent` compatibility without duplicating SSE implementation code."
        )

    return errors


# ---------------------------------------------------------------------------
# Check 3: Source-level .swiftinterface / bundled-module import isolation
# ---------------------------------------------------------------------------
def _scan_public_declaration_leaks(rel_path: str, cleaned_lines: list[str]) -> list[str]:
    errors: list[str] = []
    i = 0
    total = len(cleaned_lines)
    while i < total:
        line = cleaned_lines[i]
        if not PUBLIC_DECL_RE.search(line):
            i += 1
            continue

        # Collect the public/open declaration signature across continuation lines up to
        # the first body-opening '{' at paren/bracket depth 0 (or statement end if none).
        sig_parts: list[tuple[int, str]] = []
        paren_depth = 0
        bracket_depth = 0
        j = i
        while j < total:
            cur = cleaned_lines[j]
            brace_pos: int | None = None
            for idx, ch in enumerate(cur):
                if ch == "(":
                    paren_depth += 1
                elif ch == ")":
                    paren_depth = max(paren_depth - 1, 0)
                elif ch == "[":
                    bracket_depth += 1
                elif ch == "]":
                    bracket_depth = max(bracket_depth - 1, 0)
                elif ch == "{" and paren_depth == 0 and bracket_depth == 0:
                    brace_pos = idx
                    break

            segment = cur[:brace_pos] if brace_pos is not None else cur
            sig_parts.append((j + 1, segment))

            if brace_pos is not None:
                break

            stripped = cur.strip()
            next_stripped = ""
            k = j + 1
            while k < total:
                cand = cleaned_lines[k].strip()
                if cand:
                    next_stripped = cand
                    break
                k += 1
            # Stop at end of single-line stored property / typealias / protocol req once balanced
            # unless the signature clearly continues on the next line.
            continues = (
                paren_depth > 0
                or bracket_depth > 0
                or stripped.endswith((",", "->", ":", "where", "throws", "async"))
                or next_stripped.startswith(("->", "where ", "throws", "rethrows", "async"))
            )
            if not continues:
                break
            j += 1

        for lineno, segment in sig_parts:
            for m in QUALIFIED_FORBIDDEN_MODULE_RE.finditer(segment):
                errors.append(
                    f"[Check 3] {rel_path}:{lineno} exposes bundled module prefix `{m.group(1)}.` in a public/open declaration: "
                    "public APIs are emitted into ChatClientKit.swiftinterface and must never expose bundled MLX/Tokenizer modules "
                    "so binary XCFramework consumers compile with zero external dependencies."
                )
            for m in FORBIDDEN_SYMBOL_RE.finditer(segment):
                errors.append(
                    f"[Check 3] {rel_path}:{lineno} exposes internal MLX/Tokenizer symbol `{m.group(1)}` in a public/open declaration: "
                    "referencing internal dependency types in public signatures leaks them into ChatClientKit.swiftinterface "
                    "and breaks zero-dependency binary XCFramework consumers."
                )

        i = j + 1
    return errors


def check_source_import_isolation(root: Path) -> list[str]:
    errors: list[str] = []

    verify_script = root / "Script" / "verify-xcframework.sh"
    if not verify_script.is_file():
        errors.append("[Check 3] Missing Script/verify-xcframework.sh to cross-check FORBIDDEN_PUBLIC_MODULES.")
    else:
        bindings, _ = load_python_bindings(verify_script)
        verify_forbidden = lookup_binding(bindings, "FORBIDDEN_IMPORTS", "forbidden_imports")
        if not isinstance(verify_forbidden, set):
            errors.append(
                "[Check 3] Could not parse FORBIDDEN_IMPORTS set in Script/verify-xcframework.sh: "
                "PR source-level import gating and post-build .swiftinterface verification must share the same forbidden module list."
            )
        elif frozenset(verify_forbidden) != FORBIDDEN_PUBLIC_MODULES:
            missing_in_verify = sorted(FORBIDDEN_PUBLIC_MODULES - verify_forbidden)
            extra_in_verify = sorted(verify_forbidden - FORBIDDEN_PUBLIC_MODULES)
            errors.append(
                "[Check 3] FORBIDDEN_PUBLIC_MODULES in Script/lint.py does not match FORBIDDEN_IMPORTS in Script/verify-xcframework.sh "
                f"(missing_in_verify={missing_in_verify}, extra_in_verify={extra_in_verify}): "
                "source-level PR checks and .swiftinterface verification must enforce the exact same bundled-module boundary."
            )

    sources_dir = root / "Sources" / "ChatClientKit"
    if not sources_dir.is_dir():
        errors.append("[Check 3] Missing Sources/ChatClientKit/ directory.")
        return errors

    swift_files = sorted(sources_dir.rglob("*.swift"))
    if not swift_files:
        errors.append("[Check 3] No Swift source files found under Sources/ChatClientKit/.")
        return errors

    for swift_file in swift_files:
        rel_path = swift_file.relative_to(root).as_posix()
        raw = swift_file.read_text(encoding="utf-8")
        cleaned = strip_swift_comments(raw, strip_strings=True)
        lines = cleaned.splitlines()

        for lineno, line in enumerate(lines, start=1):
            for stmt in line.split(";"):
                match = SWIFT_IMPORT_RE.match(stmt)
                if not match:
                    continue
                module = match.group("module")
                if not is_bundled_module(module, FORBIDDEN_PUBLIC_MODULES):
                    continue
                prefix = match.group("prefix") or ""
                attrs = set(SWIFT_ATTR_RE.findall(prefix))
                access_matches = SWIFT_ACCESS_RE.findall(prefix)
                access = access_matches[-1] if access_matches else None

                if "@_exported" in attrs:
                    errors.append(
                        f"[Check 3] {rel_path}:{lineno} uses `@_exported import {module}`: "
                        "re-exporting bundled modules leaks them into ChatClientKit.swiftinterface and breaks zero-dependency binary XCFramework consumers."
                    )
                elif access not in {"internal", "private", "fileprivate"}:
                    kind = f"`{access} import`" if access else "bare `import`"
                    errors.append(
                        f"[Check 3] {rel_path}:{lineno} uses {kind} of bundled module `{module}`: "
                        "require `internal`, `private`, or `fileprivate import` (e.g. `@preconcurrency internal import ...`) "
                        "so ChatClientKit.swiftinterface never leaks bundled dependencies to binary XCFramework consumers."
                    )

        errors.extend(_scan_public_declaration_leaks(rel_path, lines))

    return errors


# ---------------------------------------------------------------------------
# Check 4: Upstream.versions validation & cross-file dependency/Catalyst sync
# ---------------------------------------------------------------------------
def _extract_source_target_products(manifest_text: str) -> list[tuple[str, str]] | None:
    source_branch, _ = split_manifest_branches(manifest_text)
    if source_branch is None:
        return None
    pkg = parse_package_call(source_branch)
    if pkg is None or "targets" not in pkg:
        return None
    for target_body in find_call_bodies(pkg["targets"], re.compile(r"\.target\s*\(")):
        t_args = parse_named_args(target_body)
        if t_args.get("name") == '"ChatClientKit"' and "dependencies" in t_args:
            deps: list[tuple[str, str]] = []
            for prod_body in find_call_bodies(t_args["dependencies"], re.compile(r"\.product\s*\(")):
                p_args = parse_named_args(prod_body)
                n_m = re.fullmatch(r'"([^"]*)"', p_args.get("name", ""))
                p_m = re.fullmatch(r'"([^"]*)"', p_args.get("package", ""))
                if n_m and p_m:
                    deps.append((n_m.group(1), p_m.group(1)))
            return deps
    return None


def check_upstream_versions_and_dependency_sync(root: Path) -> list[str]:
    errors: list[str] = []
    versions_path = root / "Upstream.versions"
    if not versions_path.is_file():
        return ["[Check 4] Missing Upstream.versions: XCFramework builds require pinned upstream versions."]

    versions = parse_upstream_versions(versions_path)
    required_keys = (
        "MLX_SWIFT_LM_REPO",
        "MLX_SWIFT_LM_REF",
        "MLX_SWIFT_REPO",
        "MLX_SWIFT_VERSION",
        "SWIFT_TOKENIZERS_REPO",
        "SWIFT_TOKENIZERS_VERSION",
    )
    for key in required_keys:
        if not versions.get(key):
            errors.append(f"[Check 4] Upstream.versions is missing required key `{key}`.")

    for repo_key in ("MLX_SWIFT_LM_REPO", "MLX_SWIFT_REPO", "SWIFT_TOKENIZERS_REPO"):
        url = versions.get(repo_key, "")
        if url and not is_https_url(url):
            errors.append(
                f"[Check 4] Upstream.versions `{repo_key}` must be an HTTPS URL (got {url!r}) "
                "so CI and local XCFramework builds fetch dependencies over authenticated TLS without SSH key requirements."
            )

    lm_ref = versions.get("MLX_SWIFT_LM_REF", "")
    if lm_ref and not SHA1_RE.match(lm_ref):
        errors.append(
            f"[Check 4] Upstream.versions `MLX_SWIFT_LM_REF` must be a 40-character lowercase hex SHA (got {lm_ref!r}): "
            "pinning an immutable commit hash guarantees reproducible XCFramework builds."
        )

    mlx_swift_ver = versions.get("MLX_SWIFT_VERSION", "")
    if mlx_swift_ver and parse_semver(mlx_swift_ver) is None:
        errors.append(
            f"[Check 4] Upstream.versions `MLX_SWIFT_VERSION` must be valid X.Y.Z semver (got {mlx_swift_ver!r})."
        )

    tok_ver = versions.get("SWIFT_TOKENIZERS_VERSION", "")
    tok_tuple = parse_semver(tok_ver) if tok_ver else None
    if tok_ver and tok_tuple is None:
        errors.append(
            f"[Check 4] Upstream.versions `SWIFT_TOKENIZERS_VERSION` must be valid X.Y.Z semver (got {tok_ver!r})."
        )
    elif tok_tuple is not None and not (tok_tuple < MAX_SWIFT_TOKENIZERS_EXCLUSIVE):
        errors.append(
            f"[Check 4] Upstream.versions `SWIFT_TOKENIZERS_VERSION` ({tok_ver}) must be < 0.5.0: "
            "swift-tokenizers 0.5.0+ replaces the pure-Swift backend with a Rust artifactbundle that lacks a Mac Catalyst slice, breaking Catalyst builds."
        )

    # Validate assemble.py PRODUCTS
    assemble_path = root / "Script" / "assemble.py"
    assemble_products: list[tuple[str, str]] | None = None
    if not assemble_path.is_file():
        errors.append("[Check 4] Missing Script/assemble.py.")
    else:
        bindings, _ = load_python_bindings(assemble_path)
        raw_products = lookup_binding(bindings, "PRODUCTS", "products")
        if not isinstance(raw_products, list) or not all(
            isinstance(item, tuple) and len(item) == 2 and all(isinstance(s, str) for s in item)
            for item in raw_products
        ):
            errors.append("[Check 4] Could not parse PRODUCTS list in Script/assemble.py.")
        else:
            assemble_products = [(name, pkg_key.removeprefix("pkg-")) for name, pkg_key in raw_products]

    for filename in ("Package.swift", "Package.swift.template"):
        path = root / filename
        if not path.is_file():
            errors.append(f"[Check 4] Missing {filename}.")
            continue
        manifest_text = path.read_text(encoding="utf-8")
        source_branch, _ = split_manifest_branches(manifest_text)
        if source_branch is None:
            errors.append(f"[Check 4] Could not find source branch in {filename}.")
            continue
        pkg = parse_package_call(source_branch)
        if pkg is None:
            errors.append(f"[Check 4] Could not parse source Package(...) in {filename}.")
            continue

        deps_text = pkg.get("dependencies", "")
        pkg_calls = find_call_bodies(deps_text, re.compile(r"\.package\s*\("))

        found_mlx_swift = False
        found_tokenizers = False
        for call_body in pkg_calls:
            parts = split_top_level_commas(call_body)
            if not parts:
                continue
            url_m = re.match(r'^url\s*:\s*"([^"]+)"$', parts[0])
            if not url_m:
                continue
            dep_url = url_m.group(1)
            requirement = ", ".join(parts[1:])

            if re.search(r"/mlx-swift(?:\.git)?/?$", dep_url):
                found_mlx_swift = True
                minor_m = re.search(r'\.upToNextMinor\s*\(\s*from\s*:\s*"([^"]+)"\s*\)', requirement)
                if not minor_m:
                    errors.append(
                        f"[Check 4] {filename} must pin mlx-swift with `.upToNextMinor(from: \"{mlx_swift_ver}\")` "
                        f"(found `{requirement}`): source builds must stay aligned with Upstream.versions MLX_SWIFT_VERSION."
                    )
                elif mlx_swift_ver and minor_m.group(1) != mlx_swift_ver:
                    errors.append(
                        f"[Check 4] {filename} mlx-swift `.upToNextMinor(from: \"{minor_m.group(1)}\")` does not match "
                        f"Upstream.versions `MLX_SWIFT_VERSION={mlx_swift_ver}`: source tests and XCFramework builds must target the same mlx-swift minor version."
                    )

            if re.search(r"/swift-tokenizers(?:\.git)?/?$", dep_url):
                found_tokenizers = True
                range_m = re.search(r'"([^"]+)"\s*\.\.<\s*"([^"]+)"', requirement)
                if not range_m:
                    errors.append(
                        f"[Check 4] {filename} swift-tokenizers dependency must cap the upper bound with `..< \"0.5.0\"` "
                        f"(found `{requirement}`): swift-tokenizers 0.5.0+ uses a Rust artifactbundle that lacks a Mac Catalyst slice, breaking Catalyst builds."
                    )
                else:
                    lower_str, upper_str = range_m.group(1), range_m.group(2)
                    lower_v = parse_semver(lower_str)
                    upper_v = parse_semver(upper_str)
                    if lower_v is None or upper_v is None:
                        errors.append(
                            f"[Check 4] {filename} swift-tokenizers version range `{lower_str} ..< {upper_str}` is not valid X.Y.Z semver."
                        )
                    else:
                        if upper_v > MAX_SWIFT_TOKENIZERS_EXCLUSIVE:
                            errors.append(
                                f"[Check 4] {filename} swift-tokenizers upper bound `{upper_str}` exceeds `< \"0.5.0\"`: "
                                "swift-tokenizers 0.5.0+ ships a Rust artifactbundle that lacks a Mac Catalyst slice, breaking Catalyst builds."
                            )
                        if tok_tuple is not None and not (lower_v <= tok_tuple < upper_v):
                            errors.append(
                                f"[Check 4] Upstream.versions `SWIFT_TOKENIZERS_VERSION={tok_ver}` falls outside {filename} "
                                f"range `\"{lower_str}\" ..< \"{upper_str}\"`: source builds and XCFramework packaging must resolve compatible versions."
                            )

        if not found_mlx_swift:
            errors.append(f"[Check 4] {filename} source branch is missing the `mlx-swift` package dependency.")
        if not found_tokenizers:
            errors.append(f"[Check 4] {filename} source branch is missing the `swift-tokenizers` package dependency.")

        source_products = _extract_source_target_products(manifest_text)
        if source_products is None:
            errors.append(f"[Check 4] Could not extract source-mode `ChatClientKit` target products in {filename}.")
        elif assemble_products is not None and set(source_products) != set(assemble_products):
            errors.append(
                f"[Check 4] {filename} source-mode ChatClientKit target products {source_products} do not match "
                f"Script/assemble.py PRODUCTS {assemble_products}: SwiftPM source builds and the assembled XCFramework Xcode project must link the exact same products."
            )

    return errors


# ---------------------------------------------------------------------------
# Check 5: Cross-file platform & deployment target parity
# ---------------------------------------------------------------------------
def _parse_swiftpm_platforms(platforms_expr: str) -> dict[str, str]:
    found: dict[str, str] = {}
    for m in re.finditer(r"\.(macOS|iOS|macCatalyst)\s*\(\s*\.(v[0-9]+)\s*\)", platforms_expr):
        found[m.group(1)] = m.group(2)
    return found


def check_platform_and_slice_parity(root: Path) -> list[str]:
    errors: list[str] = []

    # 1. Package.swift & Package.swift.template (both branches)
    for filename in ("Package.swift", "Package.swift.template"):
        path = root / filename
        if not path.is_file():
            errors.append(f"[Check 5] Missing {filename}.")
            continue
        source_branch, binary_branch = split_manifest_branches(path.read_text(encoding="utf-8"))
        for branch_name, branch_text in (("source", source_branch), ("binary", binary_branch)):
            if branch_text is None:
                errors.append(f"[Check 5] Missing {branch_name} branch in {filename}.")
                continue
            pkg = parse_package_call(branch_text)
            found = _parse_swiftpm_platforms(pkg.get("platforms", "")) if pkg else {}
            if found != EXPECTED_PLATFORM_SWIFTPM:
                errors.append(
                    f"[Check 5] {filename} {branch_name} branch platforms {found} do not match expected "
                    f"{EXPECTED_PLATFORM_SWIFTPM} (macOS 14.0, iOS 17.0, Mac Catalyst 17.0): "
                    "mismatched deployment targets cause linker warnings or runtime crashes for downstream consumers."
                )

    # 2. Script/assemble.py
    assemble_path = root / "Script" / "assemble.py"
    if not assemble_path.is_file():
        errors.append("[Check 5] Missing Script/assemble.py.")
    else:
        bindings, _ = load_python_bindings(assemble_path)
        for label, names in (("PROJECT_COMMON", ("PROJECT_COMMON", "project_common")), ("TARGET_COMMON", ("TARGET_COMMON", "target_common"))):
            cfg = lookup_binding(bindings, *names)
            if not isinstance(cfg, dict):
                errors.append(f"[Check 5] Could not parse {label} in Script/assemble.py.")
                continue
            if cfg.get("MACOSX_DEPLOYMENT_TARGET") != "14.0":
                errors.append(
                    f"[Check 5] Script/assemble.py {label} MACOSX_DEPLOYMENT_TARGET={cfg.get('MACOSX_DEPLOYMENT_TARGET')!r} "
                    "(expected '14.0'): must match Package.swift `.macOS(.v14)` and Script/verify-xcframework.sh."
                )
            if cfg.get("IPHONEOS_DEPLOYMENT_TARGET") != "17.0":
                errors.append(
                    f"[Check 5] Script/assemble.py {label} IPHONEOS_DEPLOYMENT_TARGET={cfg.get('IPHONEOS_DEPLOYMENT_TARGET')!r} "
                    "(expected '17.0'): must match Package.swift `.iOS(.v17)` / `.macCatalyst(.v17)` and Script/verify-xcframework.sh."
                )
            if cfg.get("SUPPORTS_MACCATALYST") != "YES":
                errors.append(
                    f"[Check 5] Script/assemble.py {label} must set SUPPORTS_MACCATALYST='YES' "
                    "so the Mac Catalyst XCFramework slice can be archived."
                )
            supported = set(str(cfg.get("SUPPORTED_PLATFORMS", "")).split())
            if not {"macosx", "iphoneos", "iphonesimulator"}.issubset(supported):
                errors.append(
                    f"[Check 5] Script/assemble.py {label} SUPPORTED_PLATFORMS={cfg.get('SUPPORTED_PLATFORMS')!r} "
                    "must include macosx, iphoneos, and iphonesimulator to cover all 4 XCFramework slices."
                )

    # 3. Script/verify-xcframework.sh
    verify_path = root / "Script" / "verify-xcframework.sh"
    if not verify_path.is_file():
        errors.append("[Check 5] Missing Script/verify-xcframework.sh.")
    else:
        bindings, _ = load_python_bindings(verify_path)
        expected = lookup_binding(bindings, "EXPECTED", "expected")
        if not isinstance(expected, dict):
            errors.append("[Check 5] Could not parse EXPECTED slice map in Script/verify-xcframework.sh.")
        else:
            for slice_key, want_minos in EXPECTED_SLICE_MINOS.items():
                entry = expected.get(slice_key)
                if not (isinstance(entry, tuple) and len(entry) == 2):
                    errors.append(
                        f"[Check 5] Script/verify-xcframework.sh EXPECTED is missing slice {slice_key!r}: "
                        "all 4 slices (macos, ios, ios-simulator, maccatalyst) must be verified before release."
                    )
                    continue
                _, actual_minos = entry
                if actual_minos != want_minos:
                    errors.append(
                        f"[Check 5] Script/verify-xcframework.sh EXPECTED[{slice_key!r}] minos={actual_minos!r} "
                        f"(expected {want_minos!r}): deployment targets must match Package.swift and Script/assemble.py."
                    )

    # 4. Script/test-xcframework-consumer.sh
    consumer_path = root / "Script" / "test-xcframework-consumer.sh"
    if not consumer_path.is_file():
        errors.append("[Check 5] Missing Script/test-xcframework-consumer.sh.")
    else:
        consumer_text = consumer_path.read_text(encoding="utf-8")
        plat_match = re.search(r"platforms\s*:\s*\[([^\]]+)\]", consumer_text)
        found_consumer = _parse_swiftpm_platforms(plat_match.group(1)) if plat_match else {}
        if found_consumer != EXPECTED_PLATFORM_SWIFTPM:
            errors.append(
                f"[Check 5] Script/test-xcframework-consumer.sh embedded Consumer Package.swift platforms {found_consumer} "
                f"do not match expected {EXPECTED_PLATFORM_SWIFTPM} (macOS 14.0, iOS 17.0, Mac Catalyst 17.0): "
                "consumer verification must test against the exact declared minimum deployment targets."
            )

    # 5. Script/build.sh 4-slice wiring
    build_path = root / "Script" / "build.sh"
    if not build_path.is_file():
        errors.append("[Check 5] Missing Script/build.sh.")
    else:
        build_clean = strip_shell_comments(build_path.read_text(encoding="utf-8"))
        plat_default = re.search(r'^PLATFORMS="([^"]+)"', build_clean, re.MULTILINE)
        default_slices = set(plat_default.group(1).split(",")) if plat_default else set()
        required_default = {"macos", "ios", "iossimulator", "maccatalyst"}
        if not required_default.issubset(default_slices):
            errors.append(
                f"[Check 5] Script/build.sh default PLATFORMS={sorted(default_slices)} must include all 4 slices "
                f"{sorted(required_default)} so release builds never silently drop a platform."
            )

        required_archives = (
            ("macos", "generic/platform=macOS"),
            ("ios", "generic/platform=iOS"),
            ("ios-simulator", "generic/platform=iOS Simulator"),
            ("maccatalyst", "generic/platform=macOS,variant=Mac Catalyst"),
        )
        for slice_name, destination in required_archives:
            pattern = re.compile(
                rf'archive_platform\s+"{re.escape(slice_name)}"\s+"{re.escape(destination)}"'
            )
            if not pattern.search(build_clean):
                errors.append(
                    f"[Check 5] Script/build.sh is missing `archive_platform \"{slice_name}\" \"{destination}\"` wiring: "
                    "all 4 slices (macos, ios, ios-simulator, maccatalyst) must remain wired in the XCFramework build."
                )

    return errors


# ---------------------------------------------------------------------------
# Check 6: XCFramework packaging guardrails in Script/assemble.py & build.sh
# ---------------------------------------------------------------------------
def _check_project_level_dict_for_target_only_keys(
    label: str,
    settings: dict[object, object],
    errors: list[str],
) -> None:
    if "MACH_O_TYPE" in settings:
        errors.append(
            f"[Check 6] Script/assemble.py sets MACH_O_TYPE in {label}: "
            "MACH_O_TYPE=mh_dylib must be target-only so static SwiftPM dependencies are not turned into dynamic frameworks."
        )
    if "BUILD_LIBRARY_FOR_DISTRIBUTION" in settings:
        errors.append(
            f"[Check 6] Script/assemble.py sets BUILD_LIBRARY_FOR_DISTRIBUTION in {label}: "
            "BUILD_LIBRARY_FOR_DISTRIBUTION=YES must be target-only because static SwiftPM dependencies do not support library evolution."
        )
    if "-no-clang-module-breadcrumbs" in str(settings.get("OTHER_SWIFT_FLAGS", "")):
        errors.append(
            f"[Check 6] Script/assemble.py sets -no-clang-module-breadcrumbs in {label}: "
            "it must be scoped strictly to TARGET_COMMON (target-only) and not PROJECT_COMMON."
        )
    if "SWIFT_SERIALIZE_DEBUGGING_OPTIONS" in settings:
        errors.append(
            f"[Check 6] Script/assemble.py sets SWIFT_SERIALIZE_DEBUGGING_OPTIONS in {label}: "
            "it must be scoped strictly to TARGET_COMMON (target-only) and not PROJECT_COMMON."
        )


def check_xcframework_packaging_guardrails(root: Path) -> list[str]:
    errors: list[str] = []

    assemble_path = root / "Script" / "assemble.py"
    if not assemble_path.is_file():
        errors.append("[Check 6] Missing Script/assemble.py.")
    else:
        bindings, tree = load_python_bindings(assemble_path)
        common_platform = lookup_binding(bindings, "COMMON_PLATFORM", "common_platform")
        project_common = lookup_binding(bindings, "PROJECT_COMMON", "project_common")
        target_common = lookup_binding(bindings, "TARGET_COMMON", "target_common")

        if isinstance(common_platform, dict):
            _check_project_level_dict_for_target_only_keys("COMMON_PLATFORM", common_platform, errors)

        if not isinstance(project_common, dict):
            errors.append("[Check 6] Could not parse PROJECT_COMMON in Script/assemble.py.")
        else:
            _check_project_level_dict_for_target_only_keys("PROJECT_COMMON", project_common, errors)

        # Also catch target-only settings sneaked into project-debug / project-release cfg() calls.
        for node in ast.walk(tree):
            if (
                isinstance(node, ast.Dict)
                and node.keys
                and any(isinstance(v, ast.Call) for v in node.values)
            ):
                for k_node, v_node in zip(node.keys, node.values):
                    if (
                        isinstance(k_node, ast.Call)
                        and k_node.args
                        and isinstance(k_node.args[0], ast.Constant)
                        and k_node.args[0].value in ("project-debug", "project-release")
                        and isinstance(v_node, ast.Call)
                        and len(v_node.args) >= 2
                    ):
                        try:
                            cfg_dict = _eval_ast_node(v_node.args[1], bindings)
                        except ValueError:
                            cfg_dict = None
                        if isinstance(cfg_dict, dict):
                            _check_project_level_dict_for_target_only_keys(
                                str(k_node.args[0].value), cfg_dict, errors
                            )

        if not isinstance(target_common, dict):
            errors.append("[Check 6] Could not parse TARGET_COMMON in Script/assemble.py.")
        else:
            if target_common.get("MACH_O_TYPE") != "mh_dylib":
                errors.append(
                    f"[Check 6] Script/assemble.py TARGET_COMMON must set MACH_O_TYPE='mh_dylib' "
                    f"(got {target_common.get('MACH_O_TYPE')!r}): ChatClientKit.framework must be a dynamic library so host apps and extensions share MLX/C++ code and colocated Metal shaders."
                )
            if target_common.get("BUILD_LIBRARY_FOR_DISTRIBUTION") != "YES":
                errors.append(
                    f"[Check 6] Script/assemble.py TARGET_COMMON must set BUILD_LIBRARY_FOR_DISTRIBUTION='YES' "
                    f"(got {target_common.get('BUILD_LIBRARY_FOR_DISTRIBUTION')!r}): library evolution is required to emit stable .swiftinterface files for binary XCFramework distribution."
                )
            if "-no-clang-module-breadcrumbs" not in str(target_common.get("OTHER_SWIFT_FLAGS", "")):
                errors.append(
                    "[Check 6] Script/assemble.py TARGET_COMMON OTHER_SWIFT_FLAGS must include `-no-clang-module-breadcrumbs`: "
                    "omitting it leaks build-host filesystem paths into serialized module breadcrumbs."
                )
            if target_common.get("SWIFT_SERIALIZE_DEBUGGING_OPTIONS") != "NO":
                errors.append(
                    f"[Check 6] Script/assemble.py TARGET_COMMON must set SWIFT_SERIALIZE_DEBUGGING_OPTIONS='NO' "
                    f"(got {target_common.get('SWIFT_SERIALIZE_DEBUGGING_OPTIONS')!r}): prevents host build paths from leaking into distributed .swiftmodule files."
                )

    build_path = root / "Script" / "build.sh"
    if not build_path.is_file():
        errors.append("[Check 6] Missing Script/build.sh.")
    else:
        build_clean = strip_shell_comments(build_path.read_text(encoding="utf-8"))

        if re.search(r"\bBUILD_LIBRARY_FOR_DISTRIBUTION\s*=", build_clean):
            errors.append(
                "[Check 6] Script/build.sh must NOT pass BUILD_LIBRARY_FOR_DISTRIBUTION=YES on the xcodebuild CLI: "
                "CLI build settings override project settings across all static SwiftPM dependencies, which do not support library evolution."
            )

        if "-fmacro-prefix-map=" not in build_clean:
            errors.append(
                "[Check 6] Script/build.sh must retain `-fmacro-prefix-map=` host-path stripping: "
                "without it, C/C++/ObjC __FILE__ macros embed developer/CI machine paths into the distributed XCFramework binaries."
            )

        if "Versions/A/Resources/default.metallib" not in build_clean:
            errors.append(
                "[Check 6] Script/build.sh must stage deep-framework metallib to `Versions/A/Resources/default.metallib` "
                "for macOS/Mac Catalyst so MLX's load_colocated_library locates compiled Metal shaders at runtime."
            )
        if "mlx.metallib" not in build_clean:
            errors.append(
                "[Check 6] Script/build.sh must stage flat-framework metallib to `mlx.metallib` "
                "for iOS/iOS Simulator so MLX's load_colocated_library locates compiled Metal shaders at runtime."
            )
        if not re.search(r'mlx-swift_Cmlx\.bundle[^\n]*rm\s+-rf', build_clean):
            errors.append(
                "[Check 6] Script/build.sh must strip nested `mlx-swift_Cmlx.bundle` directories after staging metallib: "
                "leaving nested bundles duplicates shaders and causes app-signing and bundle-layout failures."
            )

        ditto_re = re.compile(r"\bditto\s+-c\s+-k\s+--sequesterRsrc\s+--keepParent\b")
        if not ditto_re.search(build_clean):
            errors.append(
                "[Check 6] Script/build.sh must pack ChatClientKit.xcframework.zip with `ditto -c -k --sequesterRsrc --keepParent`: "
                "deep macOS/Mac Catalyst frameworks rely on symlinks that plain `zip` corrupts unless preserved."
            )

        if re.search(r"(?:^|[;&|(]\s*)zip\s+", build_clean, re.MULTILINE):
            errors.append(
                "[Check 6] Script/build.sh invokes `zip` instead of `ditto -c -k --sequesterRsrc --keepParent`: "
                "plain `zip` breaks deep framework symlinks on macOS and Mac Catalyst."
            )

    return errors


# ---------------------------------------------------------------------------
# Check 7: CI & doc-rot hygiene
# ---------------------------------------------------------------------------
def _parse_workflow_jobs(yml_text: str) -> dict[str, str]:
    """Extract top-level job blocks under `jobs:` in a GitHub Actions workflow."""
    lines = yml_text.splitlines()
    jobs: dict[str, list[str]] = {}
    in_jobs = False
    current_job: str | None = None
    for raw in lines:
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        indent = len(raw) - len(raw.lstrip(" "))
        if indent == 0:
            in_jobs = stripped == "jobs:"
            current_job = None
            continue
        if not in_jobs:
            continue
        if indent == 2 and stripped.endswith(":"):
            current_job = stripped[:-1].strip()
            jobs[current_job] = []
        elif current_job is not None:
            jobs[current_job].append(raw)
    return {name: "\n".join(body) for name, body in jobs.items()}


def check_ci_and_doc_rot_hygiene(root: Path, *, skip_doc_rot: bool = False) -> list[str]:
    errors: list[str] = []

    workflow_path = root / ".github" / "workflows" / "tests.yml"
    if not workflow_path.is_file():
        errors.append(
            "[Check 7] Missing .github/workflows/tests.yml: CI must run source-mode unit tests and Script/lint.py."
        )
    else:
        wf_text = workflow_path.read_text(encoding="utf-8")
        wf_clean = strip_shell_comments(wf_text)

        if not re.search(r'CHATCLIENTKIT_USE_SOURCE\s*:\s*"1"', wf_clean):
            errors.append(
                '[Check 7] .github/workflows/tests.yml must set `CHATCLIENTKIT_USE_SOURCE: "1"`: '
                "without it, Package.swift resolves the prebuilt binary XCFramework instead of compiling Sources/ and skips ChatClientKitTests."
            )
        else:
            workflow_header = wf_clean.split("\njobs:", 1)[0]
            has_workflow_use_source = bool(re.search(r'CHATCLIENTKIT_USE_SOURCE\s*:\s*"1"', workflow_header))
            jobs = _parse_workflow_jobs(wf_clean)
            for job_name, job_body in jobs.items():
                if (
                    re.search(r"\bswift\s+test\b", job_body)
                    and not has_workflow_use_source
                    and not re.search(r'CHATCLIENTKIT_USE_SOURCE\s*:\s*"1"', job_body)
                ):
                    errors.append(
                        f'[Check 7] .github/workflows/tests.yml job `{job_name}` runs `swift test` without `CHATCLIENTKIT_USE_SOURCE: "1"`: '
                        "source-mode testing requires CHATCLIENTKIT_USE_SOURCE=\"1\" so internal ChatClientKitTests compile and run."
                    )

        lint_cmd_match = re.search(r"python3\s+\./Script/lint\.py([^\n]*)", wf_clean)
        if not lint_cmd_match:
            errors.append(
                "[Check 7] .github/workflows/tests.yml must execute `python3 ./Script/lint.py`: "
                "repository invariants must be gated automatically on every pull request."
            )
        elif "--skip-doc-rot" in lint_cmd_match.group(1):
            errors.append(
                "[Check 7] .github/workflows/tests.yml must run `python3 ./Script/lint.py` without `--skip-doc-rot`: "
                "CI must enforce README doc-rot hygiene on every PR."
            )

    if skip_doc_rot:
        return errors

    readme_path = root / "README.md"
    if not readme_path.is_file():
        errors.append("[Check 7] Missing README.md.")
        return errors

    readme_lines = readme_path.read_text(encoding="utf-8").splitlines()
    in_code_fence = False
    fence_exported_use_source = False

    for lineno, line in enumerate(readme_lines, start=1):
        for symbol_name, pattern in DOC_ROT_PATTERNS:
            if pattern.search(line):
                errors.append(
                    f"[Check 7] README.md:{lineno} references removed/non-existent symbol `{symbol_name}`: "
                    "stale API examples mislead users and agents into writing code that fails to compile against current ChatClientKit."
                )

        stripped = line.strip()
        if stripped.startswith("```"):
            in_code_fence = not in_code_fence
            fence_exported_use_source = False
            continue

        if in_code_fence and re.search(r"\bexport\s+CHATCLIENTKIT_USE_SOURCE=1\b", line):
            fence_exported_use_source = True

        for match in re.finditer(r"\bswift\s+test\b", line):
            before = line[: match.start()]
            has_inline_env = bool(re.search(r"\bCHATCLIENTKIT_USE_SOURCE=1\b", before))
            if not has_inline_env and not (in_code_fence and fence_exported_use_source):
                errors.append(
                    f"[Check 7] README.md:{lineno} invokes bare `swift test` without `CHATCLIENTKIT_USE_SOURCE=1`: "
                    "by default Package.swift links the prebuilt binary XCFramework and skips internal ChatClientKitTests; "
                    "document `CHATCLIENTKIT_USE_SOURCE=1 swift test` instead."
                )

    return errors


# ---------------------------------------------------------------------------
# Check 8: Tests/ChatClientKitBinaryTests/ isolation
# ---------------------------------------------------------------------------
def check_binary_tests_isolation(root: Path) -> list[str]:
    errors: list[str] = []
    binary_tests_dir = root / "Tests" / "ChatClientKitBinaryTests"
    if not binary_tests_dir.is_dir():
        return [
            "[Check 8] Missing Tests/ChatClientKitBinaryTests/ directory: "
            "binary-mode public API verification tests must exist to validate the distributed XCFramework."
        ]

    swift_files = sorted(binary_tests_dir.rglob("*.swift"))
    if not swift_files:
        return ["[Check 8] No Swift test files found under Tests/ChatClientKitBinaryTests/."]

    for swift_file in swift_files:
        rel_path = swift_file.relative_to(root).as_posix()
        cleaned = strip_swift_comments(swift_file.read_text(encoding="utf-8"), strip_strings=True)
        for lineno, line in enumerate(cleaned.splitlines(), start=1):
            for stmt in line.split(";"):
                match = SWIFT_IMPORT_RE.match(stmt)
                if not match:
                    continue
                prefix = match.group("prefix") or ""
                module = match.group("module")
                attrs = set(SWIFT_ATTR_RE.findall(prefix))

                if "@testable" in attrs:
                    errors.append(
                        f"[Check 8] {rel_path}:{lineno} uses `@testable import {module}`: "
                        "ChatClientKitBinaryTests runs against the prebuilt Release XCFramework (built without testability), "
                        "so it must exercise only public APIs with zero `@testable import`."
                    )

                if is_bundled_module(module, BINARY_TEST_FORBIDDEN_MODULES):
                    errors.append(
                        f"[Check 8] {rel_path}:{lineno} directly imports bundled module `{module}`: "
                        "ChatClientKitBinaryTests validates zero-dependency binary consumption where MLX, Tokenizers, Cmlx, Jinja, Numerics, and yyjson are private to ChatClientKit.xcframework."
                    )

    return errors


def run_all_checks(root: Path, *, skip_doc_rot: bool = False) -> list[str]:
    checks: list[tuple[str, Callable[[], list[str]]]] = [
        ("1. Package.swift <-> Package.swift.template parity", lambda: check_manifest_template_parity(root)),
        ("2. Binary-mode manifest isolation & ServerEvent shim", lambda: check_binary_isolation_and_server_event_shim(root)),
        ("3. Source-level .swiftinterface / import isolation", lambda: check_source_import_isolation(root)),
        ("4. Upstream.versions & Catalyst dependency sync", lambda: check_upstream_versions_and_dependency_sync(root)),
        ("5. Cross-file platform & deployment target parity", lambda: check_platform_and_slice_parity(root)),
        ("6. XCFramework packaging guardrails", lambda: check_xcframework_packaging_guardrails(root)),
        ("7. CI & doc-rot hygiene", lambda: check_ci_and_doc_rot_hygiene(root, skip_doc_rot=skip_doc_rot)),
        ("8. ChatClientKitBinaryTests isolation", lambda: check_binary_tests_isolation(root)),
    ]
    all_errors: list[str] = []
    for _, fn in checks:
        all_errors.extend(fn())
    return all_errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Path to ChatClientKit repository root (default: parent of Script/).",
    )
    parser.add_argument(
        "--skip-doc-rot",
        action="store_true",
        help="Skip README.md doc-rot hygiene checks in Check 7 (CI checks still run).",
    )
    args = parser.parse_args(argv)
    root = args.root.resolve()

    errors = run_all_checks(root, skip_doc_rot=args.skip_doc_rot)
    if errors:
        for err in errors:
            print(f"[!] {err}", file=sys.stderr)
        print(f"[!] lint failed with {len(errors)} violation(s)", file=sys.stderr)
        return 1

    mode = " (doc-rot skipped)" if args.skip_doc_rot else ""
    print(f"[*] all 8 ChatClientKit invariant checks passed{mode}: {root}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
