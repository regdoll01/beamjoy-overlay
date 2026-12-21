"""Unit tests for guards and helpers in scripts/task.py."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import task  # noqa: E402


class TaskGuardsTests(unittest.TestCase):
    def test_valid_branch_patterns(self) -> None:
        self.assertTrue(task.valid_branch("feature/issue-42", 42))
        self.assertTrue(task.valid_branch("fix/issue-42-ball-reset", 42))
        self.assertTrue(task.valid_branch("chore/issue-42-ci", 42))
        self.assertTrue(task.valid_branch("docs/issue-42-readme", 42))
        self.assertFalse(task.valid_branch("feature/issue-43", 42))
        self.assertFalse(task.valid_branch("issue-42-legacy", 42))
        self.assertFalse(task.valid_branch("main", 42))
        self.assertFalse(task.valid_branch("development", 42))

    def test_sha_accepts_sha1_and_sha256(self) -> None:
        self.assertIsNotNone(task.SHA.fullmatch("a" * 40))
        self.assertIsNotNone(task.SHA.fullmatch("b" * 64))
        self.assertIsNone(task.SHA.fullmatch("c" * 39))
        self.assertIsNone(task.SHA.fullmatch("g" * 40))

    def test_accepted_gate_pattern(self) -> None:
        self.assertIsNotNone(task.ACCEPTED.search("## Status\nACCEPTED\n"))
        self.assertIsNotNone(task.ACCEPTED.search("Intro\n\n## Status\nACCEPTED — ok\n"))
        self.assertIsNone(task.ACCEPTED.search("## Status\nDRAFT\n"))

    def test_sanitize_home_paths(self) -> None:
        unix_sample = "err /" + "home/alice/repo/a.py"
        win_sample = "err C:\\" + "Users\\alice\\Dev\\a.py"
        self.assertEqual(task.sanitize_home_paths(unix_sample), "err ~/repo/a.py")
        self.assertEqual(task.sanitize_home_paths(win_sample), "err ~/Dev\\a.py")

    def test_worktree_path_validation(self) -> None:
        target, rel = task.worktree_path(".local/wt-issue-99-test-nonexistent")
        self.assertEqual(rel, ".local/wt-issue-99-test-nonexistent")
        self.assertEqual(target, task.ROOT / ".local/wt-issue-99-test-nonexistent")
        for bad in ("/tmp/wt", "wt-outside", ".local/../escape", ".local"):
            with self.assertRaises(task.Stop):
                task.worktree_path(bad)


if __name__ == "__main__":
    unittest.main()
