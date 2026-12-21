"""Unit tests for offline source and hygiene checks in scripts/check.py."""
from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import check  # noqa: E402


class CheckSourcesTests(unittest.TestCase):
    def _seed(self, root: Path, rel: str, content: bytes | str) -> Path:
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(content, bytes):
            path.write_bytes(content)
        else:
            path.write_text(content, encoding="utf-8", newline="\n")
        return path

    def test_clean_tree_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._seed(root, "README.md", "See [guide](docs/guide.md).\n")
            self._seed(root, "docs/guide.md", "# Guide\n")
            self._seed(root, "scripts/sample.py", "x = 1 + 1\n")
            self._seed(
                root,
                "scripts/upstream-compatibility.json",
                json.dumps(
                    {
                        "schema_version": 1,
                        "upstream_commit": "a" * 40,
                        "archive_sha256": "b" * 64,
                        "compatible_overlay_commit": "c" * 64,
                        "evidence_url": "https://github.com/regdoll01/beamjoy-overlay/blob/main/docs/COMPATIBILITY.md",
                    }
                )
                + "\n",
            )
            self._seed(
                root,
                "BeamJoyClient/beamjoy_locales/en-US.json",
                '{\n  // comment\n  "k": "v"\n}\n',
            )
            self._seed(
                root,
                "BeamJoyClient/art/track.prefab.json",
                '{"a":1}\n{"b":2}\n',
            )
            self.assertEqual(check.check_sources(root), [])

    def test_crlf_and_bom_rejected_outside_runtime(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._seed(root, "docs/crlf.md", b"# Hi\r\n")
            self._seed(root, "tests/bom.lua", b"\xef\xbb\xbfreturn true\n")
            errors = check.check_sources(root)
            self.assertTrue(any("CRLF" in e for e in errors), errors)
            self.assertTrue(any("UTF-8 BOM" in e for e in errors), errors)

    def test_public_tree_without_agent_docs_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in ("README.md", "README.en.md", "CHANGELOG.md", "VERSION"):
                self._seed(root, name, (Path(__file__).resolve().parents[1] / name).read_bytes())
            self._seed(root, "LICENSE", "GPL-3.0\n")
            self.assertEqual(check.check_sources(root), [])

    def test_broken_markdown_link_and_secret_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._seed(root, "README.md", "[missing](docs/nope.md)\n")
            self._seed(root, ".env", "SECRET=1\n")
            self._seed(root, ".codex/auth.json", "{}\n")
            errors = check.check_sources(root)
            self.assertTrue(any("broken relative link" in e for e in errors), errors)
            self.assertTrue(any(".env" in e for e in errors), errors)
            self.assertTrue(any(".codex/auth.json" in e for e in errors), errors)

    def test_temp_branch_evidence_url_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._seed(
                root,
                "scripts/upstream-compatibility.json",
                json.dumps(
                    {
                        "schema_version": 1,
                        "upstream_commit": "a" * 40,
                        "archive_sha256": "b" * 64,
                        "compatible_overlay_commit": "c" * 64,
                        "evidence_url": "https://github.com/regdoll01/beamjoy-overlay/blob/issue-25-tmp/docs/COMPATIBILITY.md",
                    }
                )
                + "\n",
            )
            errors = check.check_sources(root)
            self.assertTrue(any("temporary issue branch" in e for e in errors), errors)

    def test_home_path_leak_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._seed(root, "docs/leak.md", "Path: C:\\" + "Users\\someone\\secret\n")
            errors = check.check_sources(root)
            self.assertTrue(any("local machine home path" in e for e in errors), errors)


if __name__ == "__main__":
    unittest.main()
