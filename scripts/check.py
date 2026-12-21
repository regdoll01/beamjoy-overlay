#!/usr/bin/env python3
"""Offline repository baseline: hygiene, syntax, JSON/links, and automated tests.

Passing this script checks source integrity and mocked/synthetic tests only.
It does NOT replace live BeamNG.drive / BeamMP gameplay acceptance.
"""
from __future__ import annotations

import argparse
import ast
import json
import os
import re
import shutil
import subprocess
import sys
import unittest
from pathlib import Path

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
FORBIDDEN_PARTS = {
    ".local",
    ".project-local",
    ".venv",
    "__pycache__",
    "node_modules",
    ".pytest_cache",
    ".mypy_cache",
    ".ruff_cache",
    "BeamJoyData",
}
FORBIDDEN_SUFFIXES = {".pyc", ".pyo", ".log", ".tmp", ".pem", ".key"}
FORBIDDEN_REL_PATHS = {".codex/config.toml", ".codex/auth.json"}
RUNTIME_ROOTS = {"BeamJoyClient", "BeamJoyServer"}
TEXT_SUFFIXES = {
    ".py",
    ".md",
    ".json",
    ".yml",
    ".yaml",
    ".toml",
    ".ps1",
    ".lua",
    ".js",
    ".cjs",
    ".html",
    ".css",
    ".txt",
    ".cfg",
    ".ini",
}
STRICT_LF_NAMES = {".editorconfig", ".gitattributes", ".gitignore", "CLAUDE.md", "AGENTS.md", "VERSION"}
HOME_PATH_RE = re.compile(
    r"(?:/" r"home/[^/\s`'\"),:;]+/|/" r"Users/[^/\s`'\"),:;]+/|[A-Za-z]:[/\\]" r"Users[/\\][^/\\\s`'\"),:;]+[/\\])"
)
MD_LINK_RE = re.compile(r"\[[^\]]*\]\(([^)]+)\)|href=\"([^\"]+)\"")
SHA1_RE = re.compile(r"^[0-9a-f]{40}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
SHA_ANY_RE = re.compile(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})$")


def source_paths(root: Path = ROOT) -> list[Path]:
    if (root / ".git").exists():
        result = subprocess.run(
            ["git", "-C", str(root), "ls-files", "--cached", "--others", "--exclude-standard", "-z"],
            capture_output=True,
            check=True,
            timeout=15,
        )
        return [root / p for p in result.stdout.decode("utf-8").split("\0") if p]
    return [
        p
        for p in sorted(root.rglob("*"))
        if p.is_file() and ".git" not in p.parts
    ]


def _is_env_secret(name: str) -> bool:
    return (name == ".env" or name.startswith(".env.")) and name != ".env.example"


def _strip_jsonc_line_comments(text: str) -> str:
    return re.sub(r"(?m)^\s*//.*$", "", text)


def _check_json_file(rel: str, raw: bytes) -> str | None:
    try:
        text = raw.decode("utf-8-sig")
    except UnicodeDecodeError as exc:
        return f"{rel}: invalid UTF-8 ({exc})"

    if rel.endswith(".prefab.json"):
        lines = [ln for ln in text.splitlines() if ln.strip()]
        for idx, line in enumerate(lines, 1):
            try:
                json.loads(line)
            except json.JSONDecodeError as exc:
                return f"{rel}:{idx}: invalid NDJSON ({exc.msg})"
        return None

    if rel.startswith("BeamJoyClient/beamjoy_locales/"):
        try:
            data = json.loads(_strip_jsonc_line_comments(text))
        except json.JSONDecodeError as exc:
            return f"{rel}:{exc.lineno}: invalid JSONC ({exc.msg})"
        if not isinstance(data, dict):
            return f"{rel}: locale JSON root must be an object"
        return None

    try:
        json.loads(text)
    except json.JSONDecodeError as exc:
        return f"{rel}:{exc.lineno}: invalid JSON ({exc.msg})"
    return None


def _check_compatibility_manifest(root: Path) -> list[str]:
    manifest_path = root / "scripts/upstream-compatibility.json"
    if not manifest_path.is_file():
        return []
    errors: list[str] = []
    try:
        data = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        return [f"scripts/upstream-compatibility.json: cannot parse ({exc})"]
    if not isinstance(data, dict):
        return ["scripts/upstream-compatibility.json: root must be a JSON object"]
    if data.get("schema_version") != 1:
        errors.append("scripts/upstream-compatibility.json: schema_version must be 1")
    if not SHA1_RE.fullmatch(str(data.get("upstream_commit", ""))):
        errors.append("scripts/upstream-compatibility.json: upstream_commit must be a 40-char hex SHA")
    if not SHA256_RE.fullmatch(str(data.get("archive_sha256", ""))):
        errors.append("scripts/upstream-compatibility.json: archive_sha256 must be a 64-char hex SHA-256")
    if not SHA_ANY_RE.fullmatch(str(data.get("compatible_overlay_commit", ""))):
        errors.append("scripts/upstream-compatibility.json: compatible_overlay_commit must be 40- or 64-char hex SHA")
    evidence = str(data.get("evidence_url", ""))
    if not evidence:
        errors.append("scripts/upstream-compatibility.json: evidence_url is required")
    elif "/blob/issue-" in evidence:
        errors.append("scripts/upstream-compatibility.json: evidence_url must not point to a temporary issue branch")
    return errors


def _check_markdown_links(root: Path, md_path: Path, text: str) -> list[str]:
    errors: list[str] = []
    rel_md = md_path.relative_to(root).as_posix()
    for match in MD_LINK_RE.finditer(text):
        target = (match.group(1) or match.group(2) or "").strip()
        if not target or target.startswith(("http://", "https://", "mailto:", "#")):
            continue
        path_part = target.split("#", 1)[0].strip()
        if not path_part:
            continue
        resolved = (md_path.parent / path_part).resolve()
        try:
            resolved.relative_to(root.resolve())
        except ValueError:
            errors.append(f"{rel_md}: link escapes repository root ({target})")
            continue
        if not resolved.exists():
            errors.append(f"{rel_md}: broken relative link ({target})")
    return errors


def check_sources(root: Path = ROOT) -> list[str]:
    failures: list[str] = []
    paths = source_paths(root)
    for path in paths:
        rel = path.relative_to(root).as_posix()
        parts = path.relative_to(root).parts

        if path.is_symlink():
            failures.append(f"{rel}: symlinks are forbidden in repository sources")
            continue
        if not path.is_file():
            continue

        bad_part = next((p for p in parts if p in FORBIDDEN_PARTS), None)
        if bad_part:
            failures.append(f"{rel}: forbidden directory segment {bad_part!r}")
            continue
        if path.suffix.lower() in FORBIDDEN_SUFFIXES:
            failures.append(f"{rel}: forbidden file suffix {path.suffix!r}")
            continue
        if rel in FORBIDDEN_REL_PATHS or _is_env_secret(path.name):
            failures.append(f"{rel}: local secret/config file must not be tracked")
            continue

        raw = path.read_bytes()
        in_runtime = bool(parts and parts[0] in RUNTIME_ROOTS)
        is_text = path.suffix.lower() in TEXT_SUFFIXES or path.name in STRICT_LF_NAMES

        if is_text and not in_runtime:
            if raw.startswith(b"\xef\xbb\xbf"):
                failures.append(f"{rel}: UTF-8 BOM is not allowed")
            if b"\r\n" in raw:
                failures.append(f"{rel}: CRLF line endings found (expected LF)")

        if is_text and b"\x00" not in raw:
            try:
                text = raw.decode("utf-8" if not in_runtime else "utf-8-sig")
            except UnicodeDecodeError as exc:
                failures.append(f"{rel}: invalid UTF-8 ({exc})")
                continue

            if not in_runtime:
                for m in HOME_PATH_RE.finditer(text):
                    line_no = text.count("\n", 0, m.start()) + 1
                    failures.append(f"{rel}:{line_no}: local machine home path found")

            if path.suffix == ".py":
                try:
                    ast.parse(text, filename=rel)
                except SyntaxError as exc:
                    failures.append(f"{rel}:{exc.lineno}: Python syntax error ({exc.msg})")
            elif path.suffix == ".json":
                err = _check_json_file(rel, raw)
                if err:
                    failures.append(err)
            elif path.suffix == ".md":
                failures.extend(_check_markdown_links(root, path, text))

    failures.extend(_check_compatibility_manifest(root))
    return failures


def _check_js_syntax(root: Path, node_bin: str) -> list[str]:
    failures: list[str] = []
    for path in source_paths(root):
        if path.suffix in {".js", ".cjs"} and path.is_file():
            rel = path.relative_to(root).as_posix()
            res = subprocess.run(
                [node_bin, "--check", str(path)],
                cwd=root,
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=30,
            )
            if res.returncode != 0:
                msg = (res.stderr or res.stdout).strip().splitlines()[:3]
                failures.append(f"{rel}: JS syntax error: {' | '.join(msg)}")
    return failures


def _check_lua_syntax(root: Path, luajit_bin: str) -> list[str]:
    failures: list[str] = []
    for path in source_paths(root):
        if path.suffix == ".lua" and path.is_file():
            rel = path.relative_to(root).as_posix()
            res = subprocess.run(
                [luajit_bin, "-bl", str(path), os.devnull],
                cwd=root,
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=30,
            )
            if res.returncode != 0:
                msg = (res.stderr or res.stdout).strip().splitlines()[:3]
                failures.append(f"{rel}: Lua syntax error: {' | '.join(msg)}")
    return failures


def _run_python_tests(root: Path) -> bool:
    tests_dir = root / "tests"
    if not tests_dir.is_dir():
        print("No tests/ directory found", file=sys.stderr)
        return False
    loader = unittest.TestLoader()
    suite = loader.discover(str(tests_dir), pattern="test_*.py")
    if suite.countTestCases() == 0:
        print("No Python tests discovered; refusing an empty pass", file=sys.stderr)
        return False
    result = unittest.TextTestRunner(verbosity=2, buffer=True).run(suite)
    return result.wasSuccessful()


def _run_external_tests(root: Path, binary: str, files: list[Path], label: str) -> bool:
    if not files:
        print(f"No {label} tests discovered; refusing an empty pass", file=sys.stderr)
        return False
    for test_file in files:
        rel = test_file.relative_to(root).as_posix()
        res = subprocess.run(
            [binary, str(test_file)],
            cwd=root,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=60,
        )
        if res.returncode != 0:
            print(f"FAIL [{label}] {rel}", file=sys.stderr)
            if res.stdout:
                print(res.stdout.rstrip(), file=sys.stderr)
            if res.stderr:
                print(res.stderr.rstrip(), file=sys.stderr)
            return False
    print(f"OK [{label}] {len(files)} test file(s)")
    return True


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Offline syntax, hygiene, and regression checks.")
    parser.add_argument("--require-node", action="store_true", help="Fail if node is unavailable")
    parser.add_argument("--require-luajit", action="store_true", help="Fail if luajit is unavailable")
    parser.add_argument("--skip-tests", action="store_true", help="Run static source/syntax checks only")
    args = parser.parse_args(argv)

    failures = check_sources(ROOT)

    node_bin = shutil.which("node")
    if node_bin:
        failures.extend(_check_js_syntax(ROOT, node_bin))
    elif args.require_node:
        failures.append("node executable not found in PATH (--require-node)")

    luajit_bin = shutil.which("luajit")
    if luajit_bin:
        failures.extend(_check_lua_syntax(ROOT, luajit_bin))
    elif args.require_luajit:
        failures.append("luajit executable not found in PATH (--require-luajit)")

    if failures:
        print("\n".join(failures), file=sys.stderr)
        return 1

    if not args.skip_tests:
        if not _run_python_tests(ROOT):
            return 1
        tests_dir = ROOT / "tests"
        if node_bin:
            node_tests = sorted(tests_dir.glob("*_test.cjs"))
            if not _run_external_tests(ROOT, node_bin, node_tests, "Node UI"):
                return 1
        else:
            print("SKIP [Node UI] node not found in PATH")
        if luajit_bin:
            lua_tests = sorted(tests_dir.glob("*.lua"))
            if not _run_external_tests(ROOT, luajit_bin, lua_tests, "LuaJIT"):
                return 1
        else:
            print("SKIP [LuaJIT] luajit not found in PATH (verified in GitHub Actions)")

    print("OFFLINE_CHECK_OK — static/mock checks only; live BeamNG/BeamMP gameplay NOT_RUN")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
