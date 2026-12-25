#!/usr/bin/env python3
"""Stage a public release tree from a committed development revision."""

from __future__ import annotations

import argparse
import io
import json
import re
import subprocess
import zipfile
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parents[1]
SHA_ANY_RE = re.compile(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})$")
EXCLUDED_TOP = {".agents", "docs", "AGENTS.md", "CLAUDE.md"}
EXCLUDED_PATHS = {
    ".github/ISSUE_TEMPLATE/task.md",
    ".github/pull_request_template.md",
    "scripts/Session-Control.ps1",
    "scripts/prepare_main_tree.py",
    "scripts/task.py",
    "tests/manual/escort-leaderboard-layout-harness.html",
    "tests/manual/football-activity-harness.html",
    "tests/manual/football-leaderboard-harness.html",
    "tests/manual/football-ui-test.html",
    "tests/manual/leaderboards-layout-harness.html",
    "tests/manual/leaderboards-layout-test.html",
    "tests/session_control_regression.ps1",
    "tests/test_task.py",
}


def is_excluded(path: PurePosixPath) -> bool:
    return path.parts[0] in EXCLUDED_TOP or path.as_posix() in EXCLUDED_PATHS


def git(*args: str) -> bytes:
    result = subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True)
    if result.returncode:
        raise SystemExit(result.stderr.decode("utf-8", "replace").strip())
    return result.stdout


def verify_compatibility_manifest(commit: str) -> None:
    raw = git("show", f"{commit}:scripts/upstream-compatibility.json")
    try:
        data = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise SystemExit(f"Invalid scripts/upstream-compatibility.json at {commit}: {exc}")
    overlay_commit = str(data.get("compatible_overlay_commit", ""))
    if not SHA_ANY_RE.fullmatch(overlay_commit):
        raise SystemExit(
            f"scripts/upstream-compatibility.json at {commit}: "
            "compatible_overlay_commit must be a 40- or 64-char hex SHA"
        )
    diff = subprocess.run(
        ["git", "-C", str(ROOT), "diff", "--quiet", overlay_commit, commit, "--", "BeamJoyClient", "BeamJoyServer"],
        capture_output=True,
    )
    if diff.returncode == 1:
        raise SystemExit(
            f"BeamJoyClient/ or BeamJoyServer/ at {commit} differs from compatible_overlay_commit "
            f"{overlay_commit} in scripts/upstream-compatibility.json. "
            "Update scripts/upstream-compatibility.json before staging main."
        )
    if diff.returncode != 0:
        raise SystemExit(diff.stderr.decode("utf-8", "replace").strip() or "git diff check failed")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ref", default="development", help="Committed source ref (default: development)")
    parser.add_argument("--output", type=Path, default=ROOT / ".local/main-release-tree")
    parser.add_argument("--apply", action="store_true", help="Write the tree; default is dry-run")
    args = parser.parse_args()

    output = args.output.resolve()
    staging_root = (ROOT / ".local").resolve()
    if output == staging_root or staging_root not in output.parents:
        parser.error("output must be a new directory inside this worktree's .local")
    if output.exists():
        parser.error("output already exists; choose a new path")
    commit = git("rev-parse", "--verify", f"{args.ref}^{{commit}}").decode().strip()
    verify_compatibility_manifest(commit)
    archive = git("archive", "--format=zip", commit)
    with zipfile.ZipFile(io.BytesIO(archive)) as source:
        files = []
        skipped = []
        for info in source.infolist():
            if info.is_dir():
                continue
            path = PurePosixPath(info.filename)
            if path.is_absolute() or ".." in path.parts or "\\" in info.filename:
                raise SystemExit(f"Unsafe archive path: {info.filename}")
            (skipped if is_excluded(path) else files).append(info)
        print(f"source={commit} files={len(files)} excluded={len(skipped)} output={output}")
        for info in skipped:
            print(f"exclude {info.filename}")
        if not args.apply:
            print("DRY_RUN: nothing written")
            return
        output.mkdir(parents=True)
        for info in files:
            target = output.joinpath(*PurePosixPath(info.filename).parts)
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(source.read(info))
        print("STAGED: verify this tree before preparing the main PR")


if __name__ == "__main__":
    main()
