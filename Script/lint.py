#!/usr/bin/env python3
"""Enforce ChatClientKit repository, packaging, import-isolation, CI, doc, and binary-test invariants."""

from __future__ import annotations

import argparse, ast, re, sys
from pathlib import Path
from urllib.parse import urlparse

RELEASE_URL_RE = re.compile(r"^https://github\.com/Lakr233/ChatClientKit/releases/download/xcframework\.[0-9a-f]+\.[0-9]+/ChatClientKit\.xcframework\.zip$")
SHA256_RE, SHA1_RE, SEMVER_RE = re.compile(r"^[0-9a-f]{64}$"), re.compile(r"^[0-9a-f]{40}$"), re.compile(r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$")

# Must stay in exact sync with FORBIDDEN_IMPORTS in Script/verify-xcframework.sh.
FORBIDDEN_PUBLIC_MODULES: frozenset[str] = frozenset({
    "Cmlx", "Jinja", "MLX", "MLXFast", "MLXFFT", "MLXLinalg", "MLXLLM", "MLXLMCommon",
    "MLXNN", "MLXOptimizers", "MLXRandom", "MLXVLM", "Numerics", "ServerEvent",
    "Tokenizers", "TokenizersCore", "TokenizersRust", "TokenizersSwiftBackend", "yyjson",
})
BINARY_TEST_FORBIDDEN_MODULES: frozenset[str] = FORBIDDEN_PUBLIC_MODULES - {"ServerEvent"}
FORBIDDEN_PUBLIC_SYMBOLS: frozenset[str] = frozenset({
    "ModelConfiguration", "ModelContainer", "ToolCallFormat", "GenerateParameters",
    "UserInput", "LMInput", "TokenizerLoader", "AutoTokenizer",
})

QUALIFIED_FORBIDDEN_MODULE_RE = re.compile(r"\b(" + "|".join(sorted(FORBIDDEN_PUBLIC_MODULES)) + r")\.")
FORBIDDEN_SYMBOL_RE = re.compile(r"\b(" + "|".join(sorted(FORBIDDEN_PUBLIC_SYMBOLS)) + r")\b")
SWIFT_IMPORT_RE = re.compile(r"^\s*(?P<prefix>(?:(?:@[A-Za-z_]\w*(?:\([^)]*\))?|\b(?:public|package|internal|fileprivate|private)\b)\s+)*)import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?(?P<module>[A-Za-z_]\w*)\b")
SWIFT_ATTR_RE, SWIFT_ACCESS_RE = re.compile(r"@[A-Za-z_]\w*(?:\([^)]*\))?"), re.compile(r"\b(public|package|internal|fileprivate|private)\b")
PUBLIC_DECL_RE = re.compile(
    r"(?<!\.)\b(?:public|open)\b\s+(?:@[A-Za-z_]\w*(?:\([^)]*\))?|(?:static|class|final|nonisolated(?:\(unsafe\))?|override|convenience|required|mutating|nonmutating|"
    r"consuming|borrowing|indirect|async|distributed|weak|unowned|lazy|private\(set\)|fileprivate\(set\)|internal\(set\)|actor|struct|enum|protocol|extension|func|init|subscript|var|let|typealias|associatedtype|operator|precedencegroup|prefix|infix|postfix)\b)"
)
MAX_SWIFT_TOKENIZERS_EXCLUSIVE = (0, 5, 0)
EXPECTED_PLATFORM_SWIFTPM = {"macOS": "v14", "iOS": "v17", "macCatalyst": "v17"}
EXPECTED_SLICE_MINOS = {("macos", None): "14.0", ("ios", None): "17.0", ("ios", "simulator"): "17.0", ("ios", "maccatalyst"): "17.0"}
TARGET_ONLY_SWIFT_FLAGS = ("SWIFT_VERSION", "SWIFT_STRICT_CONCURRENCY", "BUILD_LIBRARY_FOR_DISTRIBUTION", "MACH_O_TYPE")
DOC_ROT_PATTERNS = tuple(
    (s, re.compile((re.escape(s) if s.startswith(".") else r"\b" + re.escape(s)) + r"\b"))
    for s in ("chatCompletion", "streamingChatCompletion", "ChatServiceErrorCollector", "RemoteChatStreamProcessor", ".chatCompletionChunk", ".fileData", ".jsonSchema")
)
TEST_ATTR_RE, ASSERTION_RE = re.compile(r"(?<![A-Za-z0-9_])@Test\b"), re.compile(r"#(?:expect|require)\s*\(")
_PRE_FUNC_RE = re.compile(r"(?:\s+|@[A-Za-z_]\w*|(?:private|fileprivate|internal|public|static|nonisolated|final|override|mutating)\b)+")
_DQ_RE = re.compile(r'"(?:\\.|[^"\\])*"')
_SH_TOK_RE = re.compile(r"""'[^']*'|"[^"\\]*(?:\\.[^"\\]*)*"|(?:^|(?<=[\s;|&(]))#[^\n]*""", re.MULTILINE)
_SWIFT_TOK_RE = re.compile(r'//[^\n]*|/\*|(#*)("""|")')


def _check(errors: list[str], cond: object, msg: str) -> None:
    if not cond: errors.append(msg)
def parse_semver(value: str) -> tuple[int, int, int] | None:
    return tuple(int(g) for g in m.groups()) if (m := SEMVER_RE.match(value.strip())) else None  # type: ignore[return-value]
def is_bundled_module(module: str, forbidden: frozenset[str]) -> bool:
    return module in forbidden or module.startswith(("MLX", "Tokenizers"))
def lookup_binding(bindings: dict[str, object], *names: str) -> tuple[str | None, object]:
    return next(((n, bindings[n]) for n in names if n in bindings), (None, None))
def strip_shell_comments(text: str) -> str:
    return _SH_TOK_RE.sub(lambda m: "" if m.group(0).startswith("#") else m.group(0), text)
def unquote(expr: str) -> str | None:
    return m.group(1) if (m := re.fullmatch(r'"([^"]*)"', expr.strip())) else None

def strip_swift_comments(text: str, *, strip_strings: bool = False) -> str:
    """Strip Swift // and nested /* */ comments (and optionally string literals), preserving line numbers."""
    out, i, n = [], 0, len(text)
    blank = lambda s: re.sub(r"[^\n]", " ", s)
    def scan_str(start: int, hashes: int, quotes: str) -> int:
        close_seq, esc, k = quotes + "#" * hashes, "\\" + "#" * hashes, start + hashes + len(quotes)
        while k < n:
            if text.startswith(esc + "(", k):
                k, depth = k + len(esc) + 1, 1
                while k < n and depth > 0:
                    if text[k] == '"': k = scan_str(k, 0, '"""' if text[k : k + 3] == '"""' else '"')
                    else: depth += (text[k] == "(") - (text[k] == ")"); k += 1
            elif text.startswith(esc, k) and k + len(esc) < n: k += len(esc) + 1
            elif text.startswith(close_seq, k): return k + len(close_seq)
            else: k += 1
        return k
    while m := _SWIFT_TOK_RE.search(text, i):
        out.append(text[i : m.start()])
        if m.group(0).startswith("//"): out.append(" " * len(m.group(0))); i = m.end()
        elif m.group(0) == "/*":
            depth, j = 1, m.end()
            while j < n and depth > 0:
                if text[j : j + 2] in ("/*", "*/"): depth += 1 if text[j] == "/" else -1; j += 2
                else: j += 1
            out.append(blank(text[m.start() : j])); i = j
        else:
            j = scan_str(m.start(), len(m.group(1)), m.group(2))
            seg = text[m.start() : j]; out.append(blank(seg) if strip_strings else seg); i = j
    return "".join(out) + text[i:]

def extract_balanced(text: str, i: int, op: str, cl: str) -> tuple[str, int] | None:
    if i < 0 or i >= len(text) or text[i] != op: return None
    depth, start = 0, i
    while i < len(text):
        if text[i] == '"' and (m := _DQ_RE.match(text, i)): i = m.end(); continue
        depth += (text[i] == op) - (text[i] == cl)
        if depth == 0: return text[start + 1 : i], i
        i += 1
    return None
def split_commas(text: str) -> list[str]:
    parts, cur, depth, i = [], [], 0, 0
    while i < len(text):
        if text[i] == '"' and (m := _DQ_RE.match(text, i)): cur.append(m.group(0)); i = m.end(); continue
        ch = text[i]
        if ch == "," and depth == 0:
            if s := "".join(cur).strip(): parts.append(s)
            cur, i = [], i + 1; continue
        depth += (ch in "([{") - (ch in ")]}") if ch in "([{}])" else 0
        cur.append(ch); i += 1
    return parts + ([s] if (s := "".join(cur).strip()) else [])

def parse_named_args(body: str) -> dict[str, str]:
    return {m.group(1): m.group(2).strip() for item in split_commas(body) if (m := re.match(r"^([A-Za-z_]\w*)\s*:\s*(.*)$", item, re.DOTALL))}
def find_calls(text: str, pattern: str) -> list[str]:
    bodies, pos, rx = [], 0, re.compile(pattern)
    while m := rx.search(text, pos):
        if res := extract_balanced(text, m.end() - 1, "(", ")"): bodies.append(res[0]); pos = res[1] + 1
        else: pos = m.end()
    return bodies
def parse_string_list(expr: str) -> list[str] | None:
    if not ((s := expr.strip()).startswith("[") and s.endswith("]")): return None
    vals = [unquote(x) for x in split_commas(s[1:-1])]
    return None if any(v is None for v in vals) else vals  # type: ignore[return-value]
def split_manifest_branches(text: str) -> tuple[str | None, str | None]:
    clean = strip_swift_comments(text)
    m = re.search(r"\bif\s+useSource\s*\{", clean)
    if not (src := extract_balanced(clean, m.end() - 1, "{", "}") if m else None): return None, None
    em = re.match(r"\s*else\s*\{", clean[src[1] + 1 :])
    bin_blk = extract_balanced(clean, src[1] + 1 + em.end() - 1, "{", "}") if em else None
    return src[0], (bin_blk[0] if bin_blk else None)
def parse_package_call(branch_text: str) -> dict[str, str] | None:
    return parse_named_args(bodies[0]) if (bodies := find_calls(branch_text, r"\bPackage\s*\(")) else None

def _eval_ast(node: ast.AST, env: dict[str, object]) -> object:
    if isinstance(node, ast.Constant): return node.value
    if isinstance(node, ast.Name) and node.id in env: return env[node.id]
    if isinstance(node, ast.Dict):
        out: dict[object, object] = {}
        for k, v in zip(node.keys, node.values):
            if k is None:
                if not isinstance(u := _eval_ast(v, env), dict): raise ValueError
                out.update(u)
            else: out[_eval_ast(k, env)] = _eval_ast(v, env)
        return out
    if isinstance(node, (ast.List, ast.Tuple, ast.Set)):
        return {ast.List: list, ast.Tuple: tuple, ast.Set: set}[type(node)](_eval_ast(e, env) for e in node.elts)
    raise ValueError

def _read_text(root: Path, rel: str, tag: str, errors: list[str]) -> str | None:
    if not (p := root / rel).is_file(): errors.append(f"[{tag}] Missing {rel}."); return None
    return p.read_text(encoding="utf-8")
def _read_py(root: Path, rel: str, tag: str, errors: list[str]) -> tuple[dict[str, object], ast.Module] | None:
    if (text := _read_text(root, rel, tag, errors)) is None: return None
    tree, env = ast.parse(text, filename=rel), {}
    def visit(stmts: list[ast.stmt]) -> None:
        for s in stmts:
            target = s.targets[0] if isinstance(s, ast.Assign) and len(s.targets) == 1 else (s.target if isinstance(s, ast.AnnAssign) else None)
            if isinstance(target, ast.Name) and getattr(s, "value", None) is not None:
                try: env[target.id] = _eval_ast(s.value, env)  # type: ignore[attr-defined]
                except ValueError: pass
            elif isinstance(s, ast.FunctionDef): visit(s.body)
    visit(tree.body)
    return env, tree
def project_level_configs(bindings: dict[str, object], tree: ast.Module) -> list[tuple[str, dict[object, object]]]:
    configs = [(lbl, val) for names in (("COMMON_PLATFORM", "common_platform"), ("PROJECT_COMMON", "project_common")) for lbl, val in [lookup_binding(bindings, *names)] if lbl and isinstance(val, dict)]
    for node in ast.walk(tree):
        if isinstance(node, ast.Dict):
            for k, v in zip(node.keys, node.values):
                if isinstance(k, ast.Call) and k.args and isinstance(k.args[0], ast.Constant) and k.args[0].value in ("project-debug", "project-release") and isinstance(v, ast.Call) and len(v.args) >= 2:
                    try:
                        if isinstance(cfg := _eval_ast(v.args[1], bindings), dict): configs.append((str(k.args[0].value), cfg))
                    except ValueError: pass
    return configs
def _swift_files(root: Path, rel_dir: str, tag: str, errors: list[str]) -> list[Path]:
    if not (d := root / rel_dir).is_dir(): errors.append(f"[{tag}] Missing {rel_dir}/ directory."); return []
    files = sorted(d.rglob("*.swift"))
    _check(errors, files, f"[{tag}] No Swift files found under {rel_dir}/.")
    return files
def _iter_manifests(root: Path, tag: str, errors: list[str]) -> list[tuple[str, str | None, str | None]]:
    return [(n, *split_manifest_branches(txt)) for n in ("Package.swift", "Package.swift.template") if (txt := _read_text(root, n, tag, errors)) is not None]


# Check 1: Package.swift <-> Package.swift.template parity
def check_manifest_template_parity(root: Path) -> list[str]:
    errors: list[str] = []
    pkg_text, tpl_text = _read_text(root, "Package.swift", "Check 1", errors), _read_text(root, "Package.swift.template", "Check 1", errors)
    if pkg_text is None or tpl_text is None: return errors
    for ph in ("__DOWNLOAD_URL__", "__CHECKSUM__"): _check(errors, ph in tpl_text, f"[Check 1] Package.swift.template is missing placeholder {ph}.")
    _, binary = split_manifest_branches(pkg_text)
    if binary is None: return errors + ["[Check 1] Could not locate binary branch in Package.swift."]
    pair = next(((unquote(a["url"]) or a["url"], unquote(a["checksum"]) or a["checksum"]) for b in find_calls(binary, r"\.binaryTarget\s*\(") if "url" in (a := parse_named_args(b)) and "checksum" in a), None)
    if not pair or not all(pair): return errors + ["[Check 1] Package.swift binary branch must declare remote .binaryTarget(url:checksum:)."]
    url, checksum = pair
    _check(errors, RELEASE_URL_RE.match(url), f"[Check 1] Invalid binaryTarget release URL: {url!r}.")
    _check(errors, SHA256_RE.match(checksum), f"[Check 1] Invalid binaryTarget checksum: {checksum!r} (expected 64-char lowercase hex SHA-256).")
    rendered = tpl_text.replace("__DOWNLOAD_URL__", url).replace("__CHECKSUM__", checksum)
    _check(errors, not re.search(r"__[A-Z0-9_]+__", rendered), "[Check 1] Unexpanded template placeholder remained after rendering Package.swift.template.")
    _check(errors, rendered.encode("utf-8") == (root / "Package.swift").read_bytes(), "[Check 1] Package.swift diverges from Package.swift.template after substituting __DOWNLOAD_URL__ and __CHECKSUM__.")
    return errors


# Check 2: Binary-mode manifest isolation & ServerEvent shim integrity
def check_binary_isolation_and_server_event_shim(root: Path) -> list[str]:
    errors: list[str] = []
    for name, src, binary in _iter_manifests(root, "Check 2", errors):
        if src is None or binary is None: errors.append(f"[Check 2] {name} must have both `if useSource` and `else` (binary) branches."); continue
        if b_pkg := parse_package_call(binary):
            deps = b_pkg.get("dependencies")
            _check(errors, deps is None or re.fullmatch(r"\[\s*\]", deps.strip()), f"[Check 2] {name} binary (`else`) branch declares external `dependencies:` ({deps}).")
            _check(errors, not re.search(r"\.package\s*\(", binary), f"[Check 2] {name} binary (`else`) branch references `.package(...)`.")
        else: errors.append(f"[Check 2] {name} binary branch is missing `Package(...)`.")
        for bname, btext in (("source", src), ("binary", binary)):
            if not (pkg := parse_package_call(btext)): errors.append(f"[Check 2] {name} {bname} branch is missing `Package(...)`."); continue
            libs = {n: t for b in find_calls(pkg.get("products", ""), r"\.library\s*\(") if (a := parse_named_args(b)) and (n := unquote(a.get("name", ""))) and (t := parse_string_list(a.get("targets", ""))) is not None}
            for req in ("ChatClientKit", "ServerEvent"): _check(errors, libs.get(req) == [req], f'[Check 2] {name} {bname} branch must declare `{req}` targeting `["{req}"]` for `import ServerEvent` compatibility.')
            se_deps = next((parse_string_list(a.get("dependencies", "")) for b in find_calls(pkg.get("targets", ""), r"\.target\s*\(") if unquote((a := parse_named_args(b)).get("name", "")) == "ServerEvent"), None)
            _check(errors, se_deps == ["ChatClientKit"], f'[Check 2] {name} {bname} target `ServerEvent` must depend strictly on `["ChatClientKit"]` (found {se_deps!r}) for `import ServerEvent` compatibility.')
    if not (shim_dir := root / "Sources" / "ServerEvent").is_dir(): return errors + ["[Check 2] Missing Sources/ServerEvent/ directory for `import ServerEvent` compatibility."]
    files = sorted(p for p in shim_dir.rglob("*") if p.is_file())
    if len(files) != 1 or files[0].suffix != ".swift": return errors + [f"[Check 2] Sources/ServerEvent/ must contain only a single thin shim Swift file for `import ServerEvent` compatibility (found {[p.relative_to(root).as_posix() for p in files]})."]
    lines = [ln.strip() for ln in strip_swift_comments(files[0].read_text(encoding="utf-8")).splitlines() if ln.strip()]
    _check(errors, lines == ["@_exported import ChatClientKit"], f"[Check 2] {files[0].relative_to(root).as_posix()} must contain only `@_exported import ChatClientKit` for `import ServerEvent` compatibility (found {lines!r}).")
    return errors


# Check 3: Source-level .swiftinterface / bundled-module import isolation
def check_source_import_isolation(root: Path) -> list[str]:
    errors: list[str] = []
    if py := _read_py(root, "Script/verify-xcframework.sh", "Check 3", errors):
        _, vf = lookup_binding(py[0], "FORBIDDEN_IMPORTS", "forbidden_imports")
        if not isinstance(vf, set): errors.append("[Check 3] Could not parse FORBIDDEN_IMPORTS in Script/verify-xcframework.sh.")
        else: _check(errors, frozenset(vf) == FORBIDDEN_PUBLIC_MODULES, f"[Check 3] FORBIDDEN_PUBLIC_MODULES does not match FORBIDDEN_IMPORTS in Script/verify-xcframework.sh (missing={sorted(FORBIDDEN_PUBLIC_MODULES - vf)}, extra={sorted(vf - FORBIDDEN_PUBLIC_MODULES)}).")
    for sf in _swift_files(root, "Sources/ChatClientKit", "Check 3", errors):
        rel, lines = sf.relative_to(root).as_posix(), strip_swift_comments(sf.read_text(encoding="utf-8"), strip_strings=True).splitlines()
        for lineno, line in enumerate(lines, 1):
            for stmt in line.split(";"):
                if not (m := SWIFT_IMPORT_RE.match(stmt)) or not is_bundled_module(m.group("module"), FORBIDDEN_PUBLIC_MODULES): continue
                mod, prefix = m.group("module"), m.group("prefix") or ""
                acc = (SWIFT_ACCESS_RE.findall(prefix) or [None])[-1]
                if "@_exported" in SWIFT_ATTR_RE.findall(prefix): errors.append(f"[Check 3] {rel}:{lineno} uses `@_exported import {mod}` (leaks into .swiftinterface).")
                elif acc not in {"internal", "private", "fileprivate"}:
                    errors.append(f"[Check 3] {rel}:{lineno} uses {f'`{acc} import`' if acc else 'bare `import`'} of bundled module `{mod}` (require internal/private/fileprivate import for .swiftinterface isolation).")
        i, total = 0, len(lines)
        while i < total:
            if not PUBLIC_DECL_RE.search(lines[i]): i += 1; continue
            sig_parts, depth, j = [], 0, i
            while j < total:
                cur = lines[j]
                brace = next((idx for idx, ch in enumerate(cur) if (depth := max(depth + (ch in "([") - (ch in ")]"), 0)) == 0 and ch == "{"), None)
                sig_parts.append((j + 1, cur[:brace] if brace is not None else cur))
                if brace is not None: break
                nxt = next((lines[k].strip() for k in range(j + 1, total) if lines[k].strip()), "")
                if not (depth or cur.strip().endswith((",", "->", ":", "where", "throws", "async")) or nxt.startswith(("->", "where ", "throws", "rethrows", "async"))): break
                j += 1
            for lineno, seg in sig_parts:
                for rx, kind in ((QUALIFIED_FORBIDDEN_MODULE_RE, "bundled module prefix"), (FORBIDDEN_SYMBOL_RE, "internal MLX/Tokenizer symbol")):
                    for m in rx.finditer(seg): errors.append(f"[Check 3] {rel}:{lineno} exposes {kind} `{m.group(0).rstrip('.')}` in public/open declaration (leaks into .swiftinterface).")
            i = j + 1
    return errors


# Check 4: Upstream.versions validation & cross-file dependency/Catalyst sync
def check_upstream_versions_and_dependency_sync(root: Path) -> list[str]:
    errors: list[str] = []
    if (vtxt := _read_text(root, "Upstream.versions", "Check 4", errors)) is None: return errors
    v = {k.strip(): val.strip() for ln in vtxt.splitlines() if (s := ln.strip()) and not s.startswith("#") and "=" in s for k, val in [s.split("=", 1)]}
    for k in ("MLX_SWIFT_LM_REPO", "MLX_SWIFT_LM_REF", "MLX_SWIFT_REPO", "MLX_SWIFT_VERSION", "SWIFT_TOKENIZERS_REPO", "SWIFT_TOKENIZERS_VERSION"):
        _check(errors, v.get(k), f"[Check 4] Upstream.versions is missing required key `{k}`.")
    for k in ("MLX_SWIFT_LM_REPO", "MLX_SWIFT_REPO", "SWIFT_TOKENIZERS_REPO"):
        if u := v.get(k, ""): p = urlparse(u); _check(errors, p.scheme == "https" and p.netloc and p.path.strip("/"), f"[Check 4] Upstream.versions `{k}` must be an HTTPS URL (got {u!r}).")
    if ref := v.get("MLX_SWIFT_LM_REF", ""): _check(errors, SHA1_RE.match(ref), f"[Check 4] Upstream.versions `MLX_SWIFT_LM_REF` must be a 40-character lowercase hex SHA (got {ref!r}).")
    mlx_ver, tok_ver = v.get("MLX_SWIFT_VERSION", ""), v.get("SWIFT_TOKENIZERS_VERSION", "")
    tok_tup = parse_semver(tok_ver) if tok_ver else None
    for k, val in (("MLX_SWIFT_VERSION", mlx_ver), ("SWIFT_TOKENIZERS_VERSION", tok_ver)):
        if val: _check(errors, parse_semver(val) is not None, f"[Check 4] Upstream.versions `{k}` must be valid semver (got {val!r}).")
    if tok_tup is not None: _check(errors, tok_tup < MAX_SWIFT_TOKENIZERS_EXCLUSIVE, f"[Check 4] Upstream.versions `SWIFT_TOKENIZERS_VERSION` ({tok_ver}) must be < 0.5.0: 0.5.0+ uses a Rust artifactbundle lacking a Mac Catalyst slice.")

    assemble_products = None
    if py := _read_py(root, "Script/assemble.py", "Check 4", errors):
        _, rp = lookup_binding(py[0], "PRODUCTS", "products")
        if isinstance(rp, list) and all(isinstance(x, tuple) and len(x) == 2 and all(isinstance(s, str) for s in x) for x in rp): assemble_products = [(n, k.removeprefix("pkg-")) for n, k in rp]
        else: errors.append("[Check 4] Could not parse PRODUCTS in Script/assemble.py.")

    for name, src, _ in _iter_manifests(root, "Check 4", errors):
        if not (pkg := parse_package_call(src) if src else None): errors.append(f"[Check 4] Could not parse source Package(...) in {name}."); continue
        found_mlx = found_tok = False
        for body in find_calls(pkg.get("dependencies", ""), r"\.package\s*\("):
            parts = split_commas(body)
            if not (parts and (um := re.match(r'^url\s*:\s*"([^"]+)"$', parts[0]))): continue
            dep_url, req = um.group(1), ", ".join(parts[1:])
            if re.search(r"/mlx-swift(?:\.git)?/?$", dep_url):
                found_mlx = True
                if mm := re.search(r'\.upToNextMinor\s*\(\s*from\s*:\s*"([^"]+)"\s*\)', req):
                    if mlx_ver: _check(errors, mm.group(1) == mlx_ver, f'[Check 4] {name} mlx-swift `.upToNextMinor(from: "{mm.group(1)}")` does not match Upstream.versions `MLX_SWIFT_VERSION={mlx_ver}`.')
                else: errors.append(f'[Check 4] {name} must pin mlx-swift with `.upToNextMinor(from: "{mlx_ver}")` (found `{req}`).')
            if re.search(r"/swift-tokenizers(?:\.git)?/?$", dep_url):
                found_tok = True
                if rm := re.search(r'"([^"]+)"\s*\.\.<\s*"([^"]+)"', req):
                    lo, hi = parse_semver(rm.group(1)), parse_semver(rm.group(2))
                    if lo is None or hi is None: errors.append(f"[Check 4] {name} swift-tokenizers range `{rm.group(1)} ..< {rm.group(2)}` is not valid semver.")
                    else:
                        _check(errors, hi <= MAX_SWIFT_TOKENIZERS_EXCLUSIVE, f'[Check 4] {name} swift-tokenizers upper bound `{rm.group(2)}` exceeds `< "0.5.0"`: 0.5.0+ uses a Rust artifactbundle lacking a Mac Catalyst slice.')
                        if tok_tup is not None: _check(errors, lo <= tok_tup < hi, f'[Check 4] Upstream.versions `SWIFT_TOKENIZERS_VERSION={tok_ver}` falls outside {name} range `"{rm.group(1)}" ..< "{rm.group(2)}"`.')
                else: errors.append(f'[Check 4] {name} swift-tokenizers must cap `< "0.5.0"` (found `{req}`): 0.5.0+ uses a Rust artifactbundle lacking a Mac Catalyst slice.')
        _check(errors, found_mlx, f"[Check 4] {name} source branch is missing `mlx-swift` dependency.")
        _check(errors, found_tok, f"[Check 4] {name} source branch is missing `swift-tokenizers` dependency.")
        src_prods = next(([(n, p) for pb in find_calls(a["dependencies"], r"\.product\s*\(") if (pa := parse_named_args(pb)) and (n := unquote(pa.get("name", ""))) and (p := unquote(pa.get("package", "")))] for tb in find_calls(pkg.get("targets", ""), r"\.target\s*\(") if (a := parse_named_args(tb)).get("name") == '"ChatClientKit"' and "dependencies" in a), None)
        if src_prods is None: errors.append(f"[Check 4] Could not extract source `ChatClientKit` products in {name}.")
        elif assemble_products is not None: _check(errors, set(src_prods) == set(assemble_products), f"[Check 4] {name} source products {src_prods} do not match Script/assemble.py PRODUCTS {assemble_products}.")
    return errors


# Check 5: Cross-file platform & deployment target parity
def check_platform_and_slice_parity(root: Path) -> list[str]:
    errors: list[str] = []
    parse_plat = lambda expr: {m.group(1): m.group(2) for m in re.finditer(r"\.(macOS|iOS|macCatalyst)\s*\(\s*\.(v[0-9]+)\s*\)", expr)}
    for name, src, binary in _iter_manifests(root, "Check 5", errors):
        for bname, btext in (("source", src), ("binary", binary)):
            if btext is None: errors.append(f"[Check 5] Missing {bname} branch in {name}."); continue
            found = parse_plat((parse_package_call(btext) or {}).get("platforms", ""))
            _check(errors, found == EXPECTED_PLATFORM_SWIFTPM, f"[Check 5] {name} {bname} branch platforms {found} != {EXPECTED_PLATFORM_SWIFTPM}.")
    if py := _read_py(root, "Script/assemble.py", "Check 5", errors):
        for label, names in (("PROJECT_COMMON", ("PROJECT_COMMON", "project_common")), ("TARGET_COMMON", ("TARGET_COMMON", "target_common"))):
            _, cfg = lookup_binding(py[0], *names)
            if not isinstance(cfg, dict): errors.append(f"[Check 5] Could not parse {label} in Script/assemble.py."); continue
            for k, want in (("MACOSX_DEPLOYMENT_TARGET", "14.0"), ("IPHONEOS_DEPLOYMENT_TARGET", "17.0"), ("SUPPORTS_MACCATALYST", "YES")):
                _check(errors, cfg.get(k) == want, f"[Check 5] Script/assemble.py {label} {k}={cfg.get(k)!r} (expected {want!r}).")
            _check(errors, {"macosx", "iphoneos", "iphonesimulator"}.issubset(set(str(cfg.get("SUPPORTED_PLATFORMS", "")).split())), f"[Check 5] Script/assemble.py {label} SUPPORTED_PLATFORMS={cfg.get('SUPPORTED_PLATFORMS')!r} missing required platforms.")
    if py := _read_py(root, "Script/verify-xcframework.sh", "Check 5", errors):
        _, exp = lookup_binding(py[0], "EXPECTED", "expected")
        if not isinstance(exp, dict): errors.append("[Check 5] Could not parse EXPECTED in Script/verify-xcframework.sh.")
        else:
            for key, want in EXPECTED_SLICE_MINOS.items():
                entry = exp.get(key)
                if not (isinstance(entry, tuple) and len(entry) == 2): errors.append(f"[Check 5] Script/verify-xcframework.sh EXPECTED missing slice {key!r}.")
                else: _check(errors, entry[1] == want, f"[Check 5] Script/verify-xcframework.sh EXPECTED[{key!r}] minos={entry[1]!r} (expected {want!r}).")
    if (ct := _read_text(root, "Script/test-xcframework-consumer.sh", "Check 5", errors)) is not None:
        pm = re.search(r"platforms\s*:\s*\[([^\]]+)\]", ct)
        _check(errors, (parse_plat(pm.group(1)) if pm else {}) == EXPECTED_PLATFORM_SWIFTPM, "[Check 5] Script/test-xcframework-consumer.sh platforms mismatch.")
    if (bt := _read_text(root, "Script/build.sh", "Check 5", errors)) is not None:
        bc = strip_shell_comments(bt)
        slices = set(m.group(1).split(",")) if (m := re.search(r'^PLATFORMS="([^"]+)"', bc, re.MULTILINE)) else set()
        _check(errors, {"macos", "ios", "iossimulator", "maccatalyst"}.issubset(slices), f"[Check 5] Script/build.sh default PLATFORMS={sorted(slices)} must include all 4 slices.")
        for sname, dest in (("macos", "generic/platform=macOS"), ("ios", "generic/platform=iOS"), ("ios-simulator", "generic/platform=iOS Simulator"), ("maccatalyst", "generic/platform=macOS,variant=Mac Catalyst")):
            _check(errors, re.search(rf'archive_platform\s+"{re.escape(sname)}"\s+"{re.escape(dest)}"', bc), f'[Check 5] Script/build.sh missing `archive_platform "{sname}" "{dest}"` wiring.')
    return errors


# Check 6: XCFramework packaging guardrails in Script/assemble.py & Script/build.sh
def check_xcframework_packaging_guardrails(root: Path) -> list[str]:
    errors: list[str] = []
    if py := _read_py(root, "Script/assemble.py", "Check 6", errors):
        seen: set[str] = set()
        for label, cfg in project_level_configs(*py):
            for tag, hit, desc in (("bc", "-no-clang-module-breadcrumbs" in str(cfg.get("OTHER_SWIFT_FLAGS", "")), "-no-clang-module-breadcrumbs"), ("sdo", "SWIFT_SERIALIZE_DEBUGGING_OPTIONS" in cfg, "SWIFT_SERIALIZE_DEBUGGING_OPTIONS")):
                if hit and tag not in seen: errors.append(f"[Check 6] Script/assemble.py sets {desc} in {label}: must stay target-only."); seen.add(tag)
        _, tc = lookup_binding(py[0], "TARGET_COMMON", "target_common")
        if not isinstance(tc, dict): errors.append("[Check 6] Could not parse TARGET_COMMON in Script/assemble.py.")
        else:
            for k, want in (("MACH_O_TYPE", "mh_dylib"), ("BUILD_LIBRARY_FOR_DISTRIBUTION", "YES"), ("SWIFT_SERIALIZE_DEBUGGING_OPTIONS", "NO")):
                _check(errors, tc.get(k) == want, f"[Check 6] Script/assemble.py TARGET_COMMON must set {k}={want!r} (got {tc.get(k)!r}).")
            _check(errors, "-no-clang-module-breadcrumbs" in str(tc.get("OTHER_SWIFT_FLAGS", "")), "[Check 6] Script/assemble.py TARGET_COMMON OTHER_SWIFT_FLAGS must include `-no-clang-module-breadcrumbs`.")
    if (bt := _read_text(root, "Script/build.sh", "Check 6", errors)) is not None:
        bc = strip_shell_comments(bt)
        for ok, msg in (
            (not re.search(r"\bBUILD_LIBRARY_FOR_DISTRIBUTION\s*=", bc), "must NOT pass BUILD_LIBRARY_FOR_DISTRIBUTION=YES on xcodebuild CLI"),
            ("-fmacro-prefix-map=" in bc, "must retain `-fmacro-prefix-map=`"),
            ("Versions/A/Resources/default.metallib" in bc, "must stage `Versions/A/Resources/default.metallib`"),
            ("mlx.metallib" in bc, "must stage `mlx.metallib`"),
            (re.search(r"mlx-swift_Cmlx\.bundle[^\n]*rm\s+-rf", bc), "must strip nested `mlx-swift_Cmlx.bundle`"),
            (re.search(r"\bditto\s+-c\s+-k\s+--sequesterRsrc\s+--keepParent\b", bc), "must pack zip with `ditto -c -k --sequesterRsrc --keepParent`"),
            (not re.search(r"(?:^|[;&|(]\s*)zip\s+", bc, re.MULTILINE), "invokes `zip` instead of `ditto`"),
        ): _check(errors, ok, f"[Check 6] Script/build.sh {msg}.")
    return errors


# Check 7: Source-by-default manifest, CI & doc-rot hygiene
def check_ci_and_doc_rot_hygiene(root: Path, *, skip_doc_rot: bool = False) -> list[str]:
    errors: list[str] = []
    for name in ("Package.swift", "Package.swift.template"):
        if (mt := _read_text(root, name, "Check 7", errors)) is None: continue
        expr = um.group(1) if (um := re.search(r"^\s*let\s+useSource\s*=\s*([^\n]+)$", strip_swift_comments(mt), re.MULTILINE)) else ""
        _check(errors, re.search(r'\[\s*"CHATCLIENTKIT_USE_BINARY"\s*\]\s*!=\s*"1"', expr), f'[Check 7] {name} `useSource` must default to source and select the binary only when `CHATCLIENTKIT_USE_BINARY` is "1".')
        _check(errors, re.search(r'\[\s*"CHATCLIENTKIT_USE_SOURCE"\s*\]\s*==\s*"1"', expr) and "||" in expr, f'[Check 7] {name} `useSource` must still honor legacy `CHATCLIENTKIT_USE_SOURCE=1` and let it win over `CHATCLIENTKIT_USE_BINARY`.')
    if (wt := _read_text(root, ".github/workflows/tests.yml", "Check 7", errors)) is not None:
        wc, mode_re = strip_shell_comments(wt), re.compile(r"\bCHATCLIENTKIT_USE_(?:BINARY|SOURCE)\b")
        head, _, tail = wc.partition("\njobs:")
        jobs = [(jm.group(1), jm.group(2)) for jm in re.finditer(r"^  ([A-Za-z0-9_-]+):\n((?:(?:    [^\n]*|\s*)\n)*)", tail + "\n", re.MULTILINE)]
        swift_jobs = [(n, body) for n, body in jobs if re.search(r"\bswift\s+test\b", body)]
        _check(errors, swift_jobs, "[Check 7] .github/workflows/tests.yml must run `swift test` (source-mode unit tests).")
        if hm := mode_re.search(head): errors.append(f"[Check 7] .github/workflows/tests.yml sets `{hm.group(0)}` at workflow level: `swift test` must run the default source mode without an override.")
        for n, body in swift_jobs:
            if jm := mode_re.search(body): errors.append(f"[Check 7] .github/workflows/tests.yml job `{n}` runs `swift test` with `{jm.group(0)}`: it must run the default source mode without an override.")
        if lm := re.search(r"python3\s+\./Script/lint\.py([^\n]*)", wc):
            _check(errors, "--skip-doc-rot" not in lm.group(1), "[Check 7] .github/workflows/tests.yml must run `python3 ./Script/lint.py` without `--skip-doc-rot`.")
        else: errors.append("[Check 7] .github/workflows/tests.yml must execute `python3 ./Script/lint.py`.")
    if (tt := _read_text(root, "Script/test.sh", "Check 7", errors)) is not None:
        tc = strip_shell_comments(tt)
        _check(errors, re.search(r'^[ \t]*export[ \t]+CHATCLIENTKIT_USE_BINARY=(?:1|"1")[ \t]*$', tc, re.MULTILINE), "[Check 7] Script/test.sh must `export CHATCLIENTKIT_USE_BINARY=1`: the package binary tests must opt into binary mode explicitly.")
        _check(errors, re.search(r"^[ \t]*unset[ \t]+CHATCLIENTKIT_USE_SOURCE[ \t]*$", tc, re.MULTILINE), "[Check 7] Script/test.sh must `unset CHATCLIENTKIT_USE_SOURCE`: it wins over `CHATCLIENTKIT_USE_BINARY`.")
    if skip_doc_rot or (rtxt := _read_text(root, "README.md", "Check 7", errors)) is None: return errors
    in_fence = fence_exported = False
    for lineno, line in enumerate(rtxt.splitlines(), 1):
        for sym, pat in DOC_ROT_PATTERNS: _check(errors, not pat.search(line), f"[Check 7] README.md:{lineno} references removed symbol `{sym}`.")
        if line.strip().startswith("```"): in_fence, fence_exported = not in_fence, False; continue
        if in_fence and re.search(r"\bexport\s+CHATCLIENTKIT_USE_BINARY=1\b", line): fence_exported = True
        for m in re.finditer(r"\bswift\s+test\b", line):
            _check(errors, not (re.search(r"\bCHATCLIENTKIT_USE_BINARY=1\b", line[: m.start()]) or (in_fence and fence_exported)), f"[Check 7] README.md:{lineno} runs `swift test` with `CHATCLIENTKIT_USE_BINARY=1`: documented `swift test` must use the default source mode (package binary tests: `./Script/test.sh`).")
    return errors


# Check 8: Tests/ChatClientKitBinaryTests/ isolation
def check_binary_tests_isolation(root: Path) -> list[str]:
    errors: list[str] = []
    for sf in _swift_files(root, "Tests/ChatClientKitBinaryTests", "Check 8", errors):
        rel = sf.relative_to(root).as_posix()
        for lineno, line in enumerate(strip_swift_comments(sf.read_text(encoding="utf-8"), strip_strings=True).splitlines(), 1):
            for stmt in line.split(";"):
                if not (m := SWIFT_IMPORT_RE.match(stmt)): continue
                mod, attrs = m.group("module"), set(SWIFT_ATTR_RE.findall(m.group("prefix") or ""))
                _check(errors, "@testable" not in attrs, f"[Check 8] {rel}:{lineno} uses `@testable import {mod}` in binary tests.")
                _check(errors, not is_bundled_module(mod, BINARY_TEST_FORBIDDEN_MODULES), f"[Check 8] {rel}:{lineno} directly imports bundled module `{mod}` in binary tests.")
    return errors


# Check 9: Target-scoped Swift compiler & linkage flags in Script/assemble.py
def check_target_scoped_swift_flags(root: Path) -> list[str]:
    errors: list[str] = []
    if not (py := _read_py(root, "Script/assemble.py", "Check 9", errors)): return errors
    proj_label, proj_cfg = lookup_binding(py[0], "PROJECT_COMMON", "project_common")
    if not proj_label or not isinstance(proj_cfg, dict): return ["[Check 9] Could not parse PROJECT_COMMON/project_common in Script/assemble.py."]
    seen: set[str] = set()
    for label, cfg in project_level_configs(*py):
        for flag in TARGET_ONLY_SWIFT_FLAGS:
            if flag in cfg and flag not in seen:
                errors.append(f"[Check 9] Script/assemble.py sets `{flag}` in {label}: must stay strictly target-scoped so static SwiftPM dependencies do not break."); seen.add(flag)
    return errors


# Check 10: ChatClientKitBinaryTests non-trivial assertion guard
def check_binary_tests_assertions(root: Path) -> list[str]:
    errors, test_count = [], 0
    for sf in _swift_files(root, "Tests/ChatClientKitBinaryTests", "Check 10", errors):
        rel, cleaned = sf.relative_to(root).as_posix(), strip_swift_comments(sf.read_text(encoding="utf-8"), strip_strings=True)
        n = len(cleaned)
        for m in TEST_ATTR_RE.finditer(cleaned):
            pos = m.end()
            while pos < n:
                if pm := _PRE_FUNC_RE.match(cleaned, pos): pos = pm.end()
                elif cleaned[pos] == "(" and (blk := extract_balanced(cleaned, pos, "(", ")")): pos = blk[1] + 1
                else: break
            if not (fm := re.match(r"func\s+(`[^`\n]+`|[A-Za-z_]\w*)", cleaned[pos:])): continue
            test_count += 1
            depth = 0
            brace = next((idx for idx in range(pos + fm.end(), n) if (depth := max(depth + (cleaned[idx] in "([") - (cleaned[idx] in ")]"), 0)) == 0 and cleaned[idx] == "{"), None)
            blk = extract_balanced(cleaned, brace, "{", "}") if brace is not None else None
            if blk is None or not ASSERTION_RE.search(blk[0]):
                errors.append(f"[Check 10] {rel}:{cleaned.count(chr(10), 0, m.start()) + 1} `@Test` function {fm.group(1)} lacks `#expect(` or `#require(` assertion.")
    _check(errors, errors or test_count > 0, "[Check 10] No `@Test` functions found under Tests/ChatClientKitBinaryTests/.")
    return errors


def run_all_checks(root: Path, *, skip_doc_rot: bool = False) -> list[str]:
    return [e for fn in (
        check_manifest_template_parity, check_binary_isolation_and_server_event_shim,
        check_source_import_isolation, check_upstream_versions_and_dependency_sync,
        check_platform_and_slice_parity, check_xcframework_packaging_guardrails,
        lambda r: check_ci_and_doc_rot_hygiene(r, skip_doc_rot=skip_doc_rot),
        check_binary_tests_isolation, check_target_scoped_swift_flags, check_binary_tests_assertions,
    ) for e in fn(root)]

def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--root", type=Path, default=Path(__file__).resolve().parent.parent)
    p.add_argument("--skip-doc-rot", action="store_true", help="Skip README.md doc-rot hygiene checks in Check 7.")
    args = p.parse_args(argv)
    if errors := run_all_checks(args.root.resolve(), skip_doc_rot=args.skip_doc_rot):
        print("\n".join(f"[!] {e}" for e in errors), f"\n[!] lint failed with {len(errors)} violation(s)", sep="", file=sys.stderr)
        return 1
    print(f"[*] all 10 ChatClientKit invariant checks passed{' (doc-rot skipped)' if args.skip_doc_rot else ''}: {args.root.resolve()}")
    return 0

if __name__ == "__main__":
    raise SystemExit(main())
