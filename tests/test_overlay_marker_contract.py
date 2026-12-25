from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[1]


class OverlayMarkerContractTests(unittest.TestCase):
    def test_lua_parsers_use_the_same_exact_byte_rule(self):
        expected = '''value and #value == 65 and value:sub(65) == "\\n" and
            value:sub(1, 64):match("^[0-9a-f]+$") and value:sub(1, 64) or nil'''
        client = (ROOT / "BeamJoyClient/lua/ge/extensions/beamjoy/main.lua").read_text(encoding="utf-8")
        server = (ROOT / "BeamJoyServer/BeamJoyServer.lua").read_text(encoding="utf-8")
        self.assertIn(expected, client)
        self.assertIn(expected, server)
        self.assertNotIn("%s*", client)
        self.assertNotIn("%s*", server)
        self.assertNotIn("string.char(239, 187, 191)", client)
        self.assertNotIn("string.char(239, 187, 191)", server)

    def test_builder_writes_canonical_lf_terminated_markers(self):
        builder = (ROOT / "scripts/build_overlay.py").read_text(encoding="utf-8")
        self.assertIn('write_text(overlay_digest + "\\n", encoding="utf-8", newline="\\n")', builder)
        self.assertIn('write_text(overlay_version + "\\n", encoding="utf-8", newline="\\n")', builder)
        self.assertRegex((ROOT / "VERSION").read_bytes(), rb"^\d+\.\d+\.\d+\n\Z")

    def test_common_matrix_has_only_one_positive_encoding(self):
        rows = [line.split("|") for line in (ROOT / "tests/overlay_marker_vectors.tsv").read_text(encoding="utf-8").splitlines()]
        self.assertEqual(sum(row[2] == "true" for row in rows), 1)
        self.assertEqual(next(row[1] for row in rows if row[2] == "true"), "canonical")
        self.assertGreaterEqual(len(rows), 15)


if __name__ == "__main__":
    unittest.main()
