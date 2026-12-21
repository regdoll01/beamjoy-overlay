#!/usr/bin/env python3
"""Stage a public release tree from a committed development revision."""

from __future__ import annotations

import argparse
import io
import subprocess
import zipfile
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parents[1]
EXCLUDED = {"docs", "AGENTS.md", "CLAUDE.md"}


def git(*args: str) -> bytes:
    result = subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True)
    if result.returncode:
        raise SystemExit(result.stderr.decode("utf-8", "replace").strip())
    return result.stdout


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
            (skipped if path.parts[0] in EXCLUDED else files).append(info)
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
