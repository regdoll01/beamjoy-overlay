import hashlib
import json
import subprocess
import sys
import tempfile
import unittest
import zipfile
from unittest import mock
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import build_overlay


COMMIT = build_overlay.PINNED_UPSTREAM_COMMIT


class BuildOverlayTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="beamjoy-build-test-")
        self.root = Path(self.temp.name)
        self.source = self.root / "source" / "BeamJoy-Revived-test"
        self.client = self.source / "BeamJoyClient"
        self.server = self.source / "BeamJoyServer"
        self.hooks = self.source / "BeamJoyServerHooks"
        self.overlay = self.root / "overlay"
        self._seed(self.overlay / "VERSION", "0.1.0\n")
        self.archive = self.root / "upstream.zip"
        self.output = self.root / "dist"
        self._seed(self.client / "lua/ge/extensions/beamjoy/buildversion", "2785\n")
        self._seed(self.client / "lua/ge/extensions/beamjoy/unchanged.lua", "upstream-client\n")
        self._seed(self.client / "art/original.bin", "client-art\n")
        self._seed(self.server / "buildversion", "2497\n")
        self._seed(self.server / "BeamJoyServer.lua", "upstream entry\n")
        self._seed(self.server / "keep.lua", "keep-upstream\n")
        self._seed(self.hooks / "hook.lua", "hooks-original\n")
        self._seed(self.source / "LICENSE", "GPL-3.0 test license\n")
        self._seed(self.source / "NOTICE.md", "upstream authors\n")

        self._seed(self.overlay / "BeamJoyClient/lua/ge/extensions/beamjoy/buildversion", "2793\n")
        self._seed(self.overlay / "BeamJoyClient/lua/ge/extensions/beamjoy/unchanged.lua", "overlay-client\n")
        self._seed(self.overlay / "BeamJoyClient/lua/ge/extensions/beamjoy/footballRunner.lua", "football\n")
        self._seed(self.overlay / "BeamJoyClient/lua/ge/extensions/beamjoy/escortRunner.lua", "escort\n")
        self._seed(self.overlay / "BeamJoyClient/art/overlay.bin", "overlay-art\n")
        self._seed(self.overlay / "BeamJoyServer/buildversion", "2511\n")
        self._seed(self.overlay / "BeamJoyServer/BeamJoyServer.lua", "overlay entry\n")
        self._seed(self.overlay / "BeamJoyServer/services/newMode.lua", "new service\n")

        repo = Path(__file__).resolve().parents[1]
        self.avalanche_paths = []
        for component in ("BeamJoyClient", "BeamJoyServer"):
            for module in (repo / component).rglob("avalanche*.lua"):
                relative = module.relative_to(repo)
                target = self.overlay / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(module.read_bytes())
                self.avalanche_paths.append(relative)

        def git(*args):
            return subprocess.run(["git", "-C", str(self.overlay), *args], check=True, capture_output=True, text=True).stdout.strip()

        git("init", "-q")
        git("config", "user.name", "Overlay fixture")
        git("config", "user.email", "overlay-fixture@example.invalid")
        git("add", "BeamJoyClient", "BeamJoyServer", "VERSION")
        git("commit", "-q", "-m", "source fixture")
        self.overlay_commit = git("rev-parse", "HEAD")
        self.overlay_tree = git("rev-parse", "HEAD^{tree}")

        with zipfile.ZipFile(self.archive, "w", compression=zipfile.ZIP_DEFLATED) as archive:
            for path in sorted(self.source.rglob("*")):
                if path.is_file():
                    archive.write(path, path.relative_to(self.source.parent).as_posix())

        self.archive_sha = hashlib.sha256(self.archive.read_bytes()).hexdigest()
        self.compatibility = {
            "schema_version": 1,
            "repository": build_overlay.UPSTREAM_REPOSITORY,
            "upstream_commit": COMMIT,
            "archive_sha256": self.archive_sha,
            "archive_url": None,
            "compatible_overlay_commit": self.overlay_commit,
            "compatibility_status": "confirmed",
            "evidence_url": "https://example.invalid/fixture-evidence",
            "confirmed_by": "fixture only",
            "confirmed_at": "2026-12-03",
        }

    def tearDown(self):
        self.temp.cleanup()

    @staticmethod
    def _seed(path: Path, value: str):
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("w", encoding="utf-8", newline="\n") as output:
            output.write(value)

    def test_overlay_package_preserves_upstream_and_matches_layout(self):
        package, manifest_path = build_overlay.build_package(
            self.archive,
            self.archive_sha,
            None,
            self.compatibility,
            self.overlay,
            self.overlay_commit,
            self.output,
        )

        with zipfile.ZipFile(package) as bundle:
            names = set(bundle.namelist())
            self.assertIn("Client/BJ.zip", names)
            self.assertIn("Server/BeamJoyServer/keep.lua", names)
            self.assertIn("Server/BeamJoyServer/services/newMode.lua", names)
            self.assertIn("Server/BeamJoyServerHooks/hook.lua", names)
            self.assertIn("LICENSE", names)
            self.assertIn("NOTICE.md", names)
            self.assertNotIn("BeamJoy-Revived-test/Client/BJ.zip", names)
            self.assertNotIn("BeamJoyClient", "\n".join(names))
            server_marker = bundle.read("Server/BeamJoyServer/overlaybuild").decode().strip()
            self.assertEqual(bundle.read("Server/BeamJoyServer/overlayversion"), b"0.1.0\n")
            with zipfile.ZipFile(bundle.open("Client/BJ.zip")) as client_zip:
                client_names = set(client_zip.namelist())
                self.assertIn("lua/ge/extensions/beamjoy/avalanchePropPool.lua", client_names)
                self.assertIn("Server/BeamJoyServer/services/avalanchePropPool.lua", names)
                self.assertIn("lua/ge/extensions/beamjoy/buildversion", client_names)
                self.assertIn("lua/ge/extensions/beamjoy/unchanged.lua", client_names)
                self.assertNotIn("BeamJoyClient/lua/ge/extensions/beamjoy/buildversion", client_names)
                self.assertIn("art/original.bin", client_names)
                self.assertIn("art/overlay.bin", client_names)
                self.assertEqual(client_zip.read("lua/ge/extensions/beamjoy/unchanged.lua"), b"overlay-client\n")
                client_marker = client_zip.read("lua/ge/extensions/beamjoy/overlaybuild").decode().strip()
                self.assertEqual(client_zip.read("lua/ge/extensions/beamjoy/overlayversion"), b"0.1.0\n")
                for path in self.avalanche_paths:
                    component, *parts = path.parts
                    relative = Path(*parts).as_posix()
                    expected = (self.overlay / path).read_bytes()
                    if component == "BeamJoyClient":
                        self.assertEqual(client_zip.read(relative), expected)
                    else:
                        self.assertEqual(bundle.read(f"Server/BeamJoyServer/{relative}"), expected)
            self.assertRegex(server_marker, r"^[0-9a-f]{64}$")
            self.assertEqual(client_marker, server_marker)
            self.assertEqual(bundle.read("Server/BeamJoyServer/keep.lua"), b"keep-upstream\n")
            self.assertEqual(bundle.read("Server/BeamJoyServerHooks/hook.lua"), b"hooks-original\n")
            self.assertEqual(bundle.read("Server/BeamJoyServer/services/newMode.lua"), b"new service\n")

        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        self.assertEqual(manifest["package_sha256"], hashlib.sha256(package.read_bytes()).hexdigest())
        self.assertEqual(manifest["overlay_commit"], self.overlay_commit)
        self.assertEqual(manifest["overlay_tree"], self.overlay_tree)
        self.assertEqual(manifest["overlay_content_sha256"], server_marker)
        self.assertEqual(manifest["overlay_version"], "0.1.0")
        logical_files = []
        with zipfile.ZipFile(package) as bundle:
            for name in bundle.namelist():
                if name == "Client/BJ.zip":
                    with zipfile.ZipFile(bundle.open(name)) as client_zip:
                        for client_name in client_zip.namelist():
                            if client_name not in {"lua/ge/extensions/beamjoy/overlaybuild", "lua/ge/extensions/beamjoy/overlayversion"}:
                                logical_files.append([f"Client/BJ.zip/{client_name}", hashlib.sha256(client_zip.read(client_name)).hexdigest()])
                elif name in {"Server/BeamJoyServer/overlaybuild", "Server/BeamJoyServer/overlayversion"}:
                    continue
                else:
                    logical_files.append([name, hashlib.sha256(bundle.read(name)).hexdigest()])
        logical_files.sort(key=lambda item: item[0])
        canonical = json.dumps(logical_files, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        self.assertEqual(hashlib.sha256(canonical).hexdigest(), server_marker)
        self.assertEqual(manifest["buildversions"], {"client": "2793", "server": "2511"})
        self.assertEqual(manifest["upstream_file_count"], manifest["preserved_upstream_file_count"])
        changes = {item["path"]: item["status"] for item in manifest["overlay_changes"]}
        self.assertEqual(changes["BeamJoyServer/services/newMode.lua"], "added")
        self.assertEqual(changes["BeamJoyServer/keep.lua"] if "BeamJoyServer/keep.lua" in changes else "unchanged", "unchanged")
        self.assertEqual(manifest["package_files"]["Server/BeamJoyServer/keep.lua"], hashlib.sha256(b"keep-upstream\n").hexdigest())

    def test_unconfirmed_or_mismatched_source_is_rejected(self):
        manifest_path = self.root / "compatibility.json"
        manifest_path.write_text(json.dumps({**self.compatibility, "compatibility_status": "candidate"}), encoding="utf-8")
        with self.assertRaisesRegex(build_overlay.BuildError, "No compatible upstream base is confirmed"):
            build_overlay.validate_compatibility(manifest_path, self.archive_sha, self.overlay_commit, None)

        manifest_path.write_text(json.dumps(self.compatibility), encoding="utf-8")
        with self.assertRaisesRegex(build_overlay.BuildError, "SHA-256 does not match"):
            build_overlay.validate_compatibility(manifest_path, "0" * 64, self.overlay_commit, None)
        with self.assertRaisesRegex(build_overlay.BuildError, "exact overlay commit"):
            build_overlay.validate_compatibility(manifest_path, self.archive_sha, "c" * 40, None)

        with self.assertRaisesRegex(build_overlay.BuildError, "40- or 64-character"):
            build_overlay.validate_compatibility(manifest_path, self.archive_sha, "c" * 41, None)

        newer = {**self.compatibility, "upstream_commit": "c" * 40}
        manifest_path.write_text(json.dumps(newer), encoding="utf-8")
        with self.assertRaisesRegex(build_overlay.BuildError, "pinned to BeamJoy-Revived v2.0.1"):
            build_overlay.validate_compatibility(manifest_path, self.archive_sha, self.overlay_commit, None)

    def test_content_id_covers_all_packaged_bytes_and_excludes_only_generated_markers(self):
        original = build_overlay.overlay_content_sha256(
            self.overlay / "BeamJoyClient", self.overlay / "BeamJoyServer", self.hooks, self.source
        )
        self.assertEqual(original, build_overlay.overlay_content_sha256(
            self.overlay / "BeamJoyClient", self.overlay / "BeamJoyServer", self.hooks, self.source
        ))
        client_file = self.overlay / "BeamJoyClient/lua/ge/extensions/beamjoy/unchanged.lua"
        client_file.write_text("changed client bytes\n", encoding="utf-8")
        changed_client = build_overlay.overlay_content_sha256(
            self.overlay / "BeamJoyClient", self.overlay / "BeamJoyServer", self.hooks, self.source
        )
        self.assertNotEqual(original, changed_client)
        server_file = self.overlay / "BeamJoyServer/services/newMode.lua"
        server_file.write_text("changed server bytes\n", encoding="utf-8")
        changed_server = build_overlay.overlay_content_sha256(
            self.overlay / "BeamJoyClient", self.overlay / "BeamJoyServer", self.hooks, self.source
        )
        self.assertNotEqual(changed_client, changed_server)
        (self.hooks / "hook.lua").write_text("changed hook bytes\n", encoding="utf-8")
        changed_hook = build_overlay.overlay_content_sha256(
            self.overlay / "BeamJoyClient", self.overlay / "BeamJoyServer", self.hooks, self.source
        )
        self.assertNotEqual(changed_server, changed_hook)
        (self.source / "LICENSE").write_text("changed license bytes\n", encoding="utf-8")
        changed_license = build_overlay.overlay_content_sha256(
            self.overlay / "BeamJoyClient", self.overlay / "BeamJoyServer", self.hooks, self.source
        )
        self.assertNotEqual(changed_hook, changed_license)
        for path in (self.overlay / "BeamJoyClient/lua/ge/extensions/beamjoy/overlaybuild", self.overlay / "BeamJoyServer/overlaybuild", self.overlay / "BeamJoyClient/lua/ge/extensions/beamjoy/overlayversion", self.overlay / "BeamJoyServer/overlayversion"):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"generated marker content\n")
        self.assertEqual(changed_license, build_overlay.overlay_content_sha256(
            self.overlay / "BeamJoyClient", self.overlay / "BeamJoyServer", self.hooks, self.source
        ))

    def test_git_provenance_requires_source_bytes_to_match_commit(self):
        def git(*args):
            return subprocess.run(["git", "-C", str(self.overlay), *args], check=True, capture_output=True, text=True).stdout.strip()

        commit = self.overlay_commit
        tree = build_overlay.verify_git_provenance(self.overlay, commit)
        self.assertEqual(tree, self.overlay_tree)

        changed = self.overlay / "BeamJoyClient/lua/ge/extensions/beamjoy/unchanged.lua"
        changed.write_text("changed after source commit\n", encoding="utf-8")
        with self.assertRaisesRegex(build_overlay.BuildError, "does not match the packaged source"):
            build_overlay.verify_git_provenance(self.overlay, commit)

    def test_version_is_strict_and_matches_commit(self):
        version = self.overlay / "VERSION"
        for invalid in (b"0.1.0\r\n", b"\xef\xbb\xbf0.1.0\n", b"0.1\n"):
            version.write_bytes(invalid)
            with self.assertRaisesRegex(build_overlay.BuildError, "VERSION"):
                build_overlay.verify_git_provenance(self.overlay, self.overlay_commit)
        version.write_bytes(b"0.1.1\n")
        with self.assertRaisesRegex(build_overlay.BuildError, "VERSION does not match"):
            build_overlay.verify_git_provenance(self.overlay, self.overlay_commit)

    def test_git_provenance_and_package_bytes_are_stable_across_autocrlf_checkouts(self):
        text = "lua/ge/extensions/beamjoy/unchanged.lua"
        legacy = "art/legacy.json"
        asset = "art/asset.bin"
        crlf_bytes = b'{\r\n  "tracks": []\r\n}\r\n'
        binary_bytes = b"\x00\xff\r\n\x1a"

        def git(root, *args):
            return subprocess.check_output(["git", "-C", str(root), *args])

        attributes = self.overlay / ".gitattributes"
        attributes.write_bytes(b"* text=auto\nVERSION text eol=lf\n*.json -text\n*.bin binary\n")
        (self.overlay / "BeamJoyClient" / legacy).write_bytes(crlf_bytes)
        (self.overlay / "BeamJoyClient" / asset).write_bytes(binary_bytes)
        git(self.overlay, "add", ".gitattributes", "VERSION", f"BeamJoyClient/{legacy}", f"BeamJoyClient/{asset}")
        attributes.write_bytes(b"* text=auto\nVERSION text eol=lf\n*.bin binary\n")
        git(self.overlay, "add", ".gitattributes")
        git(self.overlay, "commit", "-qm", "fixture with existing CRLF and binary blobs")
        commit = git(self.overlay, "rev-parse", "HEAD").strip().decode("ascii")
        compatibility = dict(self.compatibility, compatible_overlay_commit=commit)
        packages = {}
        manifests = {}
        for setting in ("false", "true"):
            checkout = self.root / f"autocrlf-{setting}"
            subprocess.run(["git", "clone", "--quiet", "--no-checkout", str(self.overlay), str(checkout)], check=True)
            git(checkout, "config", "core.autocrlf", setting)
            git(checkout, "config", "core.eol", "lf")
            git(checkout, "checkout", "--quiet", commit)
            self.assertEqual(git(checkout, "status", "--porcelain"), b"")
            client = checkout / "BeamJoyClient"
            ending = b"\r\n" if setting == "true" else b"\n"
            self.assertEqual((client / text).read_bytes(), b"overlay-client" + ending)
            self.assertEqual((client / legacy).read_bytes(), crlf_bytes)
            self.assertEqual((client / asset).read_bytes(), binary_bytes)

            package, manifest = build_overlay.build_package(
                self.archive, self.archive_sha, None, compatibility, checkout,
                commit, self.root / f"dist-autocrlf-{setting}",
            )
            packages[setting] = package.read_bytes()
            manifests[setting] = manifest.read_bytes()
            with zipfile.ZipFile(package) as bundle, zipfile.ZipFile(bundle.open("Client/BJ.zip")) as client_zip:
                self.assertEqual(client_zip.read(text), b"overlay-client\n")
                self.assertEqual(client_zip.read(legacy), crlf_bytes)
                self.assertEqual(client_zip.read(asset), binary_bytes)

            for name in (text, legacy, asset):
                source = client / name
                original = source.read_bytes()
                source.write_bytes(original + b"changed" + ending)
                with self.assertRaisesRegex(build_overlay.BuildError, "does not match the packaged source"):
                    build_overlay.verify_git_provenance(checkout, commit)
                source.write_bytes(original)

        self.assertEqual(packages["false"], packages["true"])
        self.assertEqual(manifests["false"], manifests["true"])

    def test_package_uses_the_same_bytes_that_passed_provenance_check(self):
        source = self.overlay / "BeamJoyClient/lua/ge/extensions/beamjoy/unchanged.lua"
        original_capture = build_overlay.capture_verified_overlay

        def capture_then_mutate(root, commit):
            snapshot = original_capture(root, commit)
            source.write_bytes(b"changed after provenance check\n")
            return snapshot

        with mock.patch.object(build_overlay, "capture_verified_overlay", side_effect=capture_then_mutate):
            package, manifest_path = build_overlay.build_package(
                self.archive,
                self.archive_sha,
                None,
                self.compatibility,
                self.overlay,
                self.overlay_commit,
                self.output,
            )

        with zipfile.ZipFile(package) as bundle:
            with zipfile.ZipFile(bundle.open("Client/BJ.zip")) as client_zip:
                self.assertEqual(
                    client_zip.read("lua/ge/extensions/beamjoy/unchanged.lua"),
                    b"overlay-client\n",
                )
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        self.assertEqual(manifest["overlay_commit"], self.overlay_commit)
        self.assertEqual(manifest["overlay_tree"], self.overlay_tree)

    def test_archive_snapshot_is_the_hashed_and_unpacked_copy(self):
        snapshot = self.root / "verified-upstream.zip"
        digest = build_overlay.snapshot_archive(self.archive, snapshot)
        original = snapshot.read_bytes()
        self.archive.write_bytes(b"changed after snapshot")
        self.assertEqual(digest, hashlib.sha256(original).hexdigest())
        with zipfile.ZipFile(snapshot) as verified:
            self.assertIn("BeamJoy-Revived-test/BeamJoyServer/BeamJoyServer.lua", verified.namelist())

    def test_build_uses_archive_bytes_that_passed_hash_check(self):
        manifest = self.overlay / "compatibility.json"
        manifest.write_text(json.dumps(self.compatibility), encoding="utf-8")
        original_snapshot = build_overlay.snapshot_archive

        def snapshot_then_mutate(source, destination):
            digest = original_snapshot(source, destination)
            source.write_bytes(b"changed after archive verification")
            return digest

        with mock.patch.object(build_overlay, "snapshot_archive", side_effect=snapshot_then_mutate):
            result = build_overlay.main([
                "--archive", str(self.archive),
                "--archive-sha256", self.archive_sha,
                "--compatibility-manifest", "compatibility.json",
                "--overlay-root", str(self.overlay),
                "--overlay-commit", self.overlay_commit,
                "--output-dir", str(self.output),
            ])
        self.assertEqual(result, 0)
        package = self.output / "BeamJoy-Overlay.zip"
        with zipfile.ZipFile(package) as bundle:
            self.assertEqual(bundle.read("Server/BeamJoyServer/keep.lua"), b"keep-upstream\n")

    def test_lua_overlay_marker_readers_require_exact_lf_terminated_bytes(self):
        repo = Path(__file__).resolve().parents[1]
        server = (repo / "BeamJoyServer/BeamJoyServer.lua").read_text(encoding="utf-8")
        client = (repo / "BeamJoyClient/lua/ge/extensions/beamjoy/main.lua").read_text(encoding="utf-8")
        exact_rule = 'value and #value == 65 and value:sub(65) == "\\n" and'
        self.assertIn(exact_rule, server)
        self.assertIn(exact_rule, client)
        self.assertIn('io.open(BJSPluginPath .. "/overlaybuild", "rb")', server)
        self.assertIn('io.open("/lua/ge/extensions/beamjoy/overlaybuild", "rb")', client)
        self.assertIn('value:sub(1, 64):match("^[0-9a-f]+$")', server)
        self.assertIn('value:sub(1, 64):match("^[0-9a-f]+$")', client)


    def test_legacy_sha1_overlay_commit_is_supported(self):
        legacy_commit = "d" * 40
        compatibility = {**self.compatibility, "compatible_overlay_commit": legacy_commit}
        manifest_path = self.root / "compatibility-sha1.json"
        manifest_path.write_text(json.dumps(compatibility), encoding="utf-8")
        self.assertEqual(
            build_overlay.validate_compatibility(manifest_path, self.archive_sha, legacy_commit, None),
            compatibility,
        )

    def test_unsafe_zip_entry_is_rejected(self):
        malicious = self.root / "malicious.zip"
        with zipfile.ZipFile(malicious, "w") as archive:
            archive.writestr("../../outside.txt", "escape")
        target = self.root / "extracted"
        target.mkdir()
        with self.assertRaisesRegex(build_overlay.BuildError, "Unsafe ZIP path"):
            build_overlay.unzip_checked(malicious, target)
        self.assertFalse((self.root.parent / "outside.txt").exists())

    def test_windows_special_path_is_rejected(self):
        with self.assertRaisesRegex(build_overlay.BuildError, "not safe for Windows"):
            build_overlay.safe_zip_name("Server/BeamJoyServer/CON.txt")

    def test_corrupt_archive_is_rejected(self):
        corrupt = self.root / "bad.zip"
        corrupt.write_bytes(b"not a zip")
        with self.assertRaisesRegex(build_overlay.BuildError, "not a valid ZIP"):
            build_overlay.unzip_checked(corrupt, self.root / "bad-out")


if __name__ == "__main__":
    unittest.main(verbosity=2)
