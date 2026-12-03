#!/usr/bin/env python3
"""Issue lifecycle helper for regdoll01/beamjoy-overlay.

Creates exact task branches (or isolated worktrees under .local/), runs
scripts/check.py before committing explicitly named --path files, pushes
without force, opens/updates a PR into development, and verifies merge
before optional fast-forward closeout.

Requires installed and authenticated git + gh. Never merges, deletes
branches, touches live BeamMP/BeamJoyData, or modifies system state.
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path
from typing import Any

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
REPO = "regdoll01/beamjoy-overlay"
BASE = "development"
BRANCH_PATTERN = re.compile(
    r"^(?:feature|fix|chore|docs)/issue-(\d+)(?:-[a-z0-9][a-z0-9-]{0,60})?$"
)
ACCEPTED = re.compile(r"(?m)^## Status\s*\nACCEPTED(?:\s|$|[—-])")
SHA = re.compile(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})$")
HOME_PATH_RE = re.compile(
    r"(?:/" r"home/[^/\s`'\"),:;]+(/)?|/" r"Users/[^/\s`'\"),:;]+(/)?|[A-Za-z]:[/\\]" r"Users[/\\][^/\\\s`'\"),:;]+([/\\])?)"
)


class Stop(Exception):
    """Refuse to continue on an ambiguous or unsafe repository/Issue state."""


def sanitize_home_paths(text: str) -> str:
    def _repl(match: re.Match[str]) -> str:
        slash = match.group(1) or match.group(2) or match.group(3) or ""
        return "~/" if slash else "~"

    return HOME_PATH_RE.sub(_repl, text)


def command(*argv: str, ok: tuple[int, ...] = (0,), timeout: int = 45) -> str:
    try:
        result = subprocess.run(
            argv,
            cwd=ROOT,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise Stop(f"command unavailable/timeout: {argv[0]}") from exc
    if result.returncode not in ok:
        if len(argv) >= 3 and argv[0] == sys.executable and Path(argv[2]).name == "check.py":
            raw = (result.stderr or result.stdout or "").strip()
            sanitized = sanitize_home_paths(raw)
            if len(sanitized) > 4000:
                sanitized = "... (truncated)\n" + sanitized[-4000:]
            if sanitized:
                print(sanitized, file=sys.stderr)
            raise Stop(f"scripts/check.py failed (exit {result.returncode})")
        raise Stop(f"{argv[0]} failed (exit {result.returncode}): {argv[1] if len(argv) > 1 else ''}")
    return result.stdout.strip()


def git(*args: str, ok: tuple[int, ...] = (0,)) -> str:
    return command("git", *args, ok=ok)


def gh(*args: str) -> Any:
    output = command("gh", *args)
    try:
        return json.loads(output)
    except (ValueError, TypeError) as exc:
        raise Stop("gh returned invalid JSON") from exc


def check_origin() -> None:
    root = git("rev-parse", "--show-toplevel")
    if Path(root).resolve() != ROOT.resolve():
        raise Stop("run from the canonical beamjoy-overlay Git checkout")
    if git("rev-parse", "--is-inside-work-tree") != "true":
        raise Stop("not a working tree")
    allowed = {
        f"https://github.com/{REPO}",
        f"https://github.com/{REPO}.git",
        f"git@github.com:{REPO}",
        f"git@github.com:{REPO}.git",
        f"ssh://git@github.com/{REPO}",
        f"ssh://git@github.com/{REPO}.git",
    }
    fetch = git("remote", "get-url", "--all", "origin").splitlines()
    push = git("remote", "get-url", "--push", "--all", "origin").splitlines()
    if len(fetch) != 1 or len(push) != 1 or fetch[0] not in allowed or push[0] not in allowed:
        raise Stop(f"origin must point only to {REPO}")


def active_branch() -> str:
    ref = git("symbolic-ref", "--quiet", "HEAD", ok=(0, 1))
    if not ref:
        raise Stop("detached HEAD is not supported")
    if not ref.startswith("refs/heads/"):
        raise Stop("HEAD must name a local branch")
    return ref.removeprefix("refs/heads/")


def clean_checkout() -> None:
    if command("git", "status", "--porcelain=v1", "--untracked-files=all", "-z"):
        raise Stop("dirty tracked/untracked worktree: preserve WIP; no switch or cleanup")


def issue_data(number: int, *, must_be_open: bool) -> dict[str, Any]:
    issue = gh("issue", "view", str(number), "-R", REPO, "--json", "number,state,title,body,url")
    if not isinstance(issue, dict) or issue.get("number") != number:
        raise Stop("GitHub Issue identity mismatch")
    if must_be_open and issue.get("state") != "OPEN":
        raise Stop("Issue must be OPEN before start/checkpoint")
    if not isinstance(issue.get("body"), str) or not ACCEPTED.search(issue["body"]):
        raise Stop("Issue lacks explicit '## Status / ACCEPTED' owner gate")
    if not isinstance(issue.get("title"), str) or not issue["title"].strip():
        raise Stop("Issue has no title")
    return issue


def valid_branch(name: str, issue_number: int) -> bool:
    match = BRANCH_PATTERN.fullmatch(name)
    return match is not None and int(match.group(1)) == issue_number


def all_issue_branches(number: int) -> set[str]:
    output = git("for-each-ref", "--format=%(refname)", "refs/heads", "refs/remotes/origin")
    names: set[str] = set()
    for ref in output.splitlines():
        if ref.startswith("refs/heads/"):
            name = ref.removeprefix("refs/heads/")
        elif ref.startswith("refs/remotes/origin/"):
            name = ref.removeprefix("refs/remotes/origin/")
        else:
            continue
        if valid_branch(name, number):
            names.add(name)
    return names


def choose_branch(number: int, kind: str, explicit: str | None = None) -> str:
    if explicit:
        if not valid_branch(explicit, number):
            raise Stop("branch must match feature|fix|chore|docs/issue-<N>[-slug]")
        return explicit
    matches = all_issue_branches(number)
    if len(matches) > 1:
        raise Stop(f"multiple branches for Issue #{number}; pass an explicit --branch")
    return next(iter(matches), f"{kind}/issue-{number}")


def fast_forward_base() -> None:
    if active_branch() != BASE:
        raise Stop(f"fast-forward is only allowed while on local {BASE}")
    local = git("rev-parse", "HEAD")
    remote = git("rev-parse", f"refs/remotes/origin/{BASE}")
    ancestor = subprocess.run(
        ["git", "merge-base", "--is-ancestor", local, remote],
        cwd=ROOT,
        capture_output=True,
        timeout=15,
    ).returncode
    if ancestor != 0:
        raise Stop(f"local {BASE} contains divergent commits; no reset")
    git("merge", "--ff-only", f"refs/remotes/origin/{BASE}")


def worktrees() -> list[dict[str, str]]:
    records: list[dict[str, str]] = []
    for field in git("worktree", "list", "--porcelain", "-z").split("\0"):
        key, _, value = field.partition(" ")
        if key == "worktree":
            records.append({key: value})
        elif key and records:
            records[-1][key] = value
    if not records:
        raise Stop("cannot inspect git worktrees")
    return records


def git_path(*args: str) -> Path:
    return (ROOT / git("rev-parse", *args)).resolve()


def worktree_path(raw: str) -> tuple[Path, str]:
    p = Path(raw.replace("\\", "/"))
    if p.is_absolute() or len(p.parts) < 2 or p.parts[0] != ".local" or ".." in p.parts:
        raise Stop("--worktree must be a relative path under .local/ (e.g. .local/wt-issue-42)")
    target = ROOT / p
    cur = ROOT
    for part in p.parts:
        cur = cur / part
        if cur.is_symlink():
            raise Stop(f"worktree path must not traverse symlinks: {raw}")
    if target.exists():
        raise Stop(f"worktree destination already exists: {raw}")
    return target, p.as_posix()


def start_worktree(number: int, kind: str, explicit_branch: str | None, raw_worktree: str) -> None:
    if git_path("--git-dir") != git_path("--git-common-dir"):
        raise Stop("start --worktree must run from the primary checkout, not a linked worktree")
    wt_target, wt_rel = worktree_path(raw_worktree)
    git("fetch", "--no-prune", "origin")
    branch = choose_branch(number, kind, explicit_branch)
    if any(w.get("branch") == f"refs/heads/{branch}" for w in worktrees()):
        raise Stop(f"branch {branch} is already checked out in another worktree")
    local_ref, remote_ref = f"refs/heads/{branch}", f"refs/remotes/origin/{branch}"
    local_branches = git("for-each-ref", "--format=%(refname)", local_ref).splitlines()
    remote_branches = git("for-each-ref", "--format=%(refname)", remote_ref).splitlines()
    wt_target.parent.mkdir(parents=True, exist_ok=True)
    if local_ref in local_branches:
        git("worktree", "add", str(wt_target), branch)
        base_label = f"local:{branch}"
    elif remote_ref in remote_branches:
        git("worktree", "add", "--track", "-b", branch, str(wt_target), remote_ref)
        base_label = f"origin/{branch}"
    else:
        git("worktree", "add", "--no-track", "-b", branch, str(wt_target), f"refs/remotes/origin/{BASE}")
        base_label = f"origin/{BASE}"
    print(f"START_WORKTREE_READY: issue=#{number} branch={branch} worktree={wt_rel} base={base_label}")


def cmd_start(args: argparse.Namespace) -> None:
    check_origin()
    issue_data(args.issue, must_be_open=True)
    if args.worktree:
        start_worktree(args.issue, args.kind, args.branch, args.worktree)
        return
    current = active_branch()
    if valid_branch(current, args.issue):
        if args.branch and args.branch != current:
            raise Stop("explicit --branch conflicts with current Issue branch")
        print(f"RESUME_ISSUE: #{args.issue} branch={current}; existing changes preserved")
        return
    if current != BASE:
        raise Stop(f"start from {BASE}, not {current}; no implicit switch across tasks")
    clean_checkout()
    git("fetch", "--no-prune", "origin")
    branch = choose_branch(args.issue, args.kind, args.branch)
    fast_forward_base()
    local_ref, remote_ref = f"refs/heads/{branch}", f"refs/remotes/origin/{branch}"
    local_branches = git("for-each-ref", "--format=%(refname)", local_ref).splitlines()
    remote_branches = git("for-each-ref", "--format=%(refname)", remote_ref).splitlines()
    if local_ref in local_branches:
        git("switch", "--no-guess", branch)
    elif remote_ref in remote_branches:
        git("switch", "--track", "-c", branch, remote_ref)
    else:
        git("switch", "-c", branch)
    print(f"START_READY: issue=#{args.issue} branch={branch} base={BASE}")


def head_regular_file(path: str) -> bool:
    entry = git("ls-tree", "HEAD", "--", path)
    return bool(entry and entry.split()[0] in {"100644", "100755"} and entry.split("\t", 1)[-1] == path)


def source_path(raw: str) -> str:
    norm = raw.replace("\\", "/")
    p = Path(norm)
    if p.is_absolute() or not p.parts or norm in (".", "..") or ".." in p.parts:
        raise Stop(f"source path must be an explicit relative file: {raw}")
    if any(x in {".git", ".local", ".project-local", "BeamJoyData"} for x in p.parts):
        raise Stop(f"runtime/private path cannot be committed: {raw}")
    target = ROOT / p
    cur = ROOT
    for part in p.parts:
        cur = cur / part
        if cur.is_symlink():
            raise Stop(f"source symlink refused: {raw}")
    if not target.is_file() and (target.exists() or not head_regular_file(p.as_posix())):
        raise Stop(f"source file missing/not regular: {raw}")
    return p.as_posix()


def staged_paths() -> set[str]:
    value = command("git", "diff", "--cached", "--name-only", "-z")
    return set(filter(None, value.split("\0")))


def one_pr(branch: str) -> dict[str, Any] | None:
    data = gh(
        "pr",
        "list",
        "-R",
        REPO,
        "--head",
        branch,
        "--state",
        "all",
        "--limit",
        "100",
        "--json",
        "number,state,baseRefName,headRefName,headRefOid,isDraft,mergedAt,mergeCommit,body,url",
    )
    if not isinstance(data, list):
        raise Stop("gh returned invalid PR list")
    matches = [p for p in data if isinstance(p, dict) and p.get("headRefName") == branch]
    if len(matches) > 1:
        raise Stop("multiple PRs exist for one Issue branch")
    return matches[0] if matches else None


def checked_pr(pr: dict[str, Any], issue_number: int, branch: str) -> None:
    if pr.get("baseRefName") != BASE or pr.get("headRefName") != branch:
        raise Stop(f"PR head/base mismatch; expected {branch} -> {BASE}")
    if not re.search(rf"(?<!\d)#\s*{issue_number}\b", str(pr.get("body", ""))):
        raise Stop("PR body is not linked to the owning Issue")


def open_checkpoint_pr(branch: str, issue_number: int) -> dict[str, Any] | None:
    pr = one_pr(branch)
    if pr is not None:
        checked_pr(pr, issue_number, branch)
        if pr.get("state") != "OPEN" or pr.get("mergedAt") is not None:
            raise Stop("PR already closed/merged; no checkpoint or push allowed")
    return pr


def remote_head(branch: str) -> str:
    out = git("ls-remote", "--heads", "origin", f"refs/heads/{branch}")
    rows = out.splitlines()
    if len(rows) != 1:
        raise Stop("remote branch absent/ambiguous")
    parts = rows[0].split()
    if len(parts) != 2 or parts[1] != f"refs/heads/{branch}" or not SHA.fullmatch(parts[0]):
        raise Stop("remote branch readback invalid")
    return parts[0]


def resolve_pr_body(args: argparse.Namespace, issue: dict[str, Any]) -> tuple[str, bool]:
    if args.body is not None and args.body_file is not None:
        raise Stop("use either --body or --body-file, not both")
    issue_url = str(issue.get("url", "")).strip()
    issue_ref = f"#{args.issue} ({issue_url})" if issue_url else f"#{args.issue}"
    if args.body is None and args.body_file is None:
        return f"Задача: {issue_ref}\n\nЧто сделано:\n\nКак проверить / увидеть:\n", False
    if args.body_file is not None:
        p = Path(args.body_file)
        if ".." in p.parts:
            raise Stop("--body-file must not contain '..'")
        if not p.is_absolute():
            p = ROOT / p
        if p.is_symlink() or not p.is_file():
            raise Stop("--body-file must point to an existing regular file")
        raw_bytes = p.read_bytes()
        if len(raw_bytes) > 65536:
            raise Stop("--body-file exceeds 64 KiB limit")
        text = raw_bytes.decode("utf-8").strip()
    else:
        text = str(args.body).strip()
    if not text:
        raise Stop("PR body must not be empty")
    if HOME_PATH_RE.search(text):
        raise Stop("PR body must not contain local home paths")
    if not re.search(rf"(?<!\d)#\s*{args.issue}\b", text):
        text = f"Задача: {issue_ref}\n\n{text}"
    return text + "\n", True


def cmd_checkpoint(args: argparse.Namespace) -> None:
    check_origin()
    issue = issue_data(args.issue, must_be_open=True)
    pr_body, has_custom_body = resolve_pr_body(args, issue)
    branch = active_branch()
    if not valid_branch(branch, args.issue):
        raise Stop("checkpoint must run on the matching Issue branch")
    open_checkpoint_pr(branch, args.issue)
    paths = [source_path(x) for x in args.path]
    if len(paths) != len(set(paths)):
        raise Stop("duplicate --path")
    existing_stage = staged_paths()
    if existing_stage - set(paths):
        raise Stop("foreign staged files detected; nothing has been committed")
    to_add = [x for x in paths if (ROOT / x).exists() or git("ls-files", "--", x)]
    if to_add:
        git("add", "--", *to_add)
    staged = staged_paths()
    if staged - set(paths):
        raise Stop("staging changed files outside explicit --path scope")
    if staged:
        if not args.message or "\n" in args.message or len(args.message) > 140:
            raise Stop("--message (single line, max 140 characters) required for new commit")
        git("diff", "--cached", "--check")
        command(sys.executable, "-B", str(ROOT / "scripts/check.py"), timeout=180)
        open_checkpoint_pr(branch, args.issue)
        git("commit", "-m", f"issue #{args.issue}: {args.message}")
    else:
        command(sys.executable, "-B", str(ROOT / "scripts/check.py"), timeout=180)
    git("fetch", "--no-prune", "origin")
    head = git("rev-parse", "HEAD")
    ahead = git("rev-list", "--count", f"refs/remotes/origin/{BASE}..HEAD")
    if not ahead.isdecimal() or int(ahead) < 1:
        raise Stop(f"Issue branch has no commits beyond {BASE}")
    open_checkpoint_pr(branch, args.issue)
    git("push", "origin", f"HEAD:refs/heads/{branch}")
    if remote_head(branch) != head:
        raise Stop("remote HEAD differs from local checked-out HEAD")
    git("branch", "--set-upstream-to", f"refs/remotes/origin/{branch}", branch)
    existing = open_checkpoint_pr(branch, args.issue)
    if existing is not None:
        if has_custom_body and existing.get("number") is not None:
            command("gh", "pr", "edit", str(existing["number"]), "-R", REPO, "--body", pr_body)
        print(f"CHECKPOINT_PASS: issue=#{args.issue} sha={head} pr={existing.get('url')}")
        return
    title = re.sub(r"\s+", " ", issue["title"]).strip()[:120]
    draft = ("--draft",) if args.draft else ()
    command(
        "gh",
        "pr",
        "create",
        "-R",
        REPO,
        *draft,
        "--base",
        BASE,
        "--head",
        branch,
        "--title",
        title,
        "--body",
        pr_body,
    )
    pr = one_pr(branch)
    if pr is None:
        raise Stop("PR created but not yet readable; rerun checkpoint without --path")
    checked_pr(pr, args.issue, branch)
    print(f"CHECKPOINT_PASS: issue=#{args.issue} sha={head} pr={pr.get('url')}")


def cmd_closeout(args: argparse.Namespace) -> None:
    check_origin()
    issue_data(args.issue, must_be_open=False)
    clean_checkout()
    current = active_branch()
    git("fetch", "--no-prune", "origin")
    branch = current if valid_branch(current, args.issue) else choose_branch(args.issue, "chore", args.branch)
    if not valid_branch(branch, args.issue):
        raise Stop("cannot identify Issue branch")
    pr = one_pr(branch)
    if pr is None:
        raise Stop("PR not found; cannot closeout without GitHub merge evidence")
    checked_pr(pr, args.issue, branch)
    if pr.get("state") != "MERGED" or not pr.get("mergedAt"):
        raise Stop("PR not merged; closeout is unavailable")
    merge_sha = (pr.get("mergeCommit") or {}).get("oid")
    if not isinstance(merge_sha, str) or not SHA.fullmatch(merge_sha):
        raise Stop("PR has no confirmed merge commit SHA")
    code = subprocess.run(
        ["git", "merge-base", "--is-ancestor", merge_sha, f"refs/remotes/origin/{BASE}"],
        cwd=ROOT,
        capture_output=True,
        timeout=15,
    ).returncode
    if code != 0:
        raise Stop(f"merged PR commit not contained in remote {BASE}")
    if args.apply:
        if git_path("--git-dir") != git_path("--git-common-dir"):
            raise Stop(f"linked worktree retained; run closeout --apply from primary {BASE} checkout")
        if current not in {branch, BASE}:
            raise Stop(f"closeout --apply must start on Issue branch or {BASE}")
        if current == branch:
            git("switch", BASE)
        fast_forward_base()
        print(f"CLOSEOUT_UPDATED: {BASE}={git('rev-parse', 'HEAD')} merge={merge_sha}")
    else:
        print(f"CLOSEOUT_READY: issue=#{args.issue} merge={merge_sha}; workspace retained")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="verb", required=True)

    start = sub.add_parser("start", help="admit accepted Issue and create/reuse branch")
    start.add_argument("issue", type=int)
    start.add_argument("--kind", choices=("feature", "fix", "chore", "docs"), default="feature")
    start.add_argument("--branch", help="exact existing or new issue-scoped branch")
    start.add_argument("--worktree", help="create an isolated worktree under .local/")

    cp = sub.add_parser("checkpoint", help="check, commit explicit --path files, push and open/update PR")
    cp.add_argument("issue", type=int)
    cp.add_argument("--draft", action="store_true", help="open a draft PR (pause only)")
    cp.add_argument("--path", action="append", default=[], help="one explicit relative source file")
    cp.add_argument("--message", help="single-line commit message after issue prefix")
    cp.add_argument("--body", help="custom PR description (auto-links Задача: #<N>)")
    cp.add_argument("--body-file", help="UTF-8 file with custom PR description")

    close = sub.add_parser("closeout", help=f"verify merged PR and optionally fast-forward {BASE}")
    close.add_argument("issue", type=int)
    close.add_argument("--branch", help="exact Issue branch when no longer checked out")
    close.add_argument("--apply", action="store_true", help=f"safe fast-forward {BASE}; no branch deletion")

    args = parser.parse_args(argv)
    if args.issue < 1:
        parser.error("issue number must be positive")
    try:
        {"start": cmd_start, "checkpoint": cmd_checkpoint, "closeout": cmd_closeout}[args.verb](args)
    except Stop as exc:
        print(f"STOP: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
