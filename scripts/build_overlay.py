#!/usr/bin/env python3
"""Build the distributable package from an explicitly approved upstream snapshot."""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.error
import urllib.request
import zipfile
from pathlib import Path, PurePosixPath


UPSTREAM_REPOSITORY = "foodcache3/BeamJoy-Revived"
PINNED_UPSTREAM_COMMIT = "e4dee2d90e65fca9e7c30addc1709fcc6f3c5397"
MAX_ARCHIVE_BYTES = 1024 * 1024 * 1024
MAX_COMPRESSED_BYTES = 256 * 1024 * 1024
MAX_FILE_BYTES = 256 * 1024 * 1024
MAX_ARCHIVE_ENTRIES = 100_000
FIXED_ZIP_TIME = (1980, 1, 1, 0, 0, 0)
CLIENT_MARKER = "BeamJoyClient/lua/ge/extensions/beamjoy/overlaybuild"
SERVER_MARKER = "BeamJoyServer/overlaybuild"
OVERLAY_MARKER = "overlaybuild"
OVERLAY_VERSION = "VERSION"
LICENSE_NAMES = {"license", "license.md", "license.txt", "copying", "copying.md", "notice", "notice.md", "authors", "credits"}


class BuildError(RuntimeError):
    pass


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def overlay_content_sha256(client_root: Path, server_root: Path, hooks_root: Path, source_root: Path) -> str:
    """Hash every distributable file except generated markers."""
    entries = []
    roots = (
        ("Client/BJ.zip/", client_root),
        ("Server/BeamJoyServer/", server_root),
        ("Server/BeamJoyServerHooks/", hooks_root),
    )
    generated_markers = {
        "Client/BJ.zip/lua/ge/extensions/beamjoy/overlaybuild",
        "Server/BeamJoyServer/overlaybuild",
        "Client/BJ.zip/lua/ge/extensions/beamjoy/overlayversion",
        "Server/BeamJoyServer/overlayversion",
    }
    for package_prefix, root in roots:
        for rel, path in sorted(collect_files(root).items()):
            package_path = f"{package_prefix}{rel}"
            if package_path in generated_markers:
                continue
            entries.append([package_path, sha256_file(path)])
    for name, path in collect_files(source_root).items():
        if "/" not in name and Path(name).name.casefold() in LICENSE_NAMES:
            entries.append([name, sha256_file(path)])
    entries.sort(key=lambda item: item[0])
    canonical = json.dumps(entries, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    return sha256_bytes(canonical)


def capture_verified_overlay(overlay_root: Path, overlay_commit: str) -> tuple[str, dict[str, bytes]]:
    """Read and verify the exact component bytes that a package must contain."""
    def git(*args: str, binary: bool = False, input_bytes: bytes | None = None):
        result = subprocess.run(
            ["git", "-C", str(overlay_root), *args],
            check=False,
            capture_output=True,
            text=not binary,
            input=input_bytes,
        )
        if result.returncode != 0:
            detail = result.stderr.strip() if not binary else "git command failed"
            raise BuildError(f"Could not verify overlay Git provenance: {detail}")
        return result.stdout

    repo_root = Path(git("rev-parse", "--show-toplevel").strip()).resolve()
    if repo_root != overlay_root.resolve():
        raise BuildError("Overlay root must be the root of its Git repository for provenance verification")
    resolved_commit = git("rev-parse", "--verify", f"{overlay_commit}^{{commit}}").strip()
    if resolved_commit != overlay_commit:
        raise BuildError("Overlay provenance must use a canonical full commit SHA")
    records = git("ls-tree", "-r", "-z", "--full-tree", overlay_commit, "--", "BeamJoyClient", "BeamJoyServer", binary=True)
    tracked: dict[str, str] = {}
    for record in records.split(b"\0"):
        if not record:
            continue
        header, raw_path = record.split(b"\t", 1)
        mode, kind, object_id = header.decode("ascii").split()
        if kind != "blob" or mode == "120000":
            raise BuildError("Overlay Git source may contain only regular files")
        tracked[raw_path.decode("utf-8")] = object_id
    actual: dict[str, Path] = {}
    for component in ("BeamJoyClient", "BeamJoyServer"):
        actual.update({f"{component}/{name}": path for name, path in collect_files(overlay_root / component).items()})
    if set(actual) != set(tracked):
        raise BuildError("Overlay Git commit file list does not match the files that would be packaged")
    committed_version = git("show", f"{overlay_commit}:VERSION", binary=True)
    if (overlay_root / "VERSION").read_bytes() != committed_version:
        raise BuildError("Overlay VERSION does not match the packaged source commit")
    read_overlay_version(overlay_root / "VERSION")
    contents: dict[str, bytes] = {}
    for name, path in actual.items():
        object_id = tracked[name]
        committed = git("cat-file", "blob", object_id, binary=True)
        try:
            checkout = path.read_bytes()
        except OSError as exc:
            raise BuildError(f"Cannot read overlay source: {name}") from exc
        if checkout != committed:
            # Git may expand LF in a checkout. Filter only nonidentical bytes:
            # an existing CRLF blob can already match the checkout byte for byte.
            filtered = git("hash-object", f"--path={name}", "--stdin", binary=True, input_bytes=checkout)
            if filtered.strip().decode("ascii") != object_id:
                raise BuildError(f"Overlay Git commit content does not match the packaged source: {name}")
        contents[name] = committed
    return git("rev-parse", f"{overlay_commit}^{{tree}}").strip(), contents


def verify_git_provenance(overlay_root: Path, overlay_commit: str) -> str:
    """Require packaged component bytes to match a canonical Git commit; return its tree SHA."""
    tree, _ = capture_verified_overlay(overlay_root, overlay_commit)
    return tree


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def snapshot_archive(source: Path, destination: Path) -> str:
    """Copy one stable read of an input archive and return the digest of those bytes."""
    digest = hashlib.sha256()
    with source.open("rb") as input_stream, destination.open("xb") as output_stream:
        for chunk in iter(lambda: input_stream.read(1024 * 1024), b""):
            digest.update(chunk)
            output_stream.write(chunk)
    return digest.hexdigest()


def safe_zip_name(name: str) -> str:
    if not name or "\\" in name or name.startswith("/") or re.match(r"^[A-Za-z]:", name):
        raise BuildError(f"Unsafe ZIP path: {name!r}")
    path = PurePosixPath(name)
    if any(part in {"", ".", ".."} for part in path.parts):
        raise BuildError(f"Unsafe ZIP path: {name!r}")
    reserved = {"CON", "PRN", "AUX", "NUL", *(f"COM{i}" for i in range(1, 10)), *(f"LPT{i}" for i in range(1, 10))}
    for part in path.parts:
        if any(ord(char) < 32 for char in part) or ":" in part or part.endswith((".", " ")) or part.split(".", 1)[0].upper() in reserved:
            raise BuildError(f"ZIP path is not safe for Windows: {name!r}")
    return path.as_posix()


def unzip_checked(archive: Path, destination: Path) -> None:
    try:
        with zipfile.ZipFile(archive) as source:
            infos = source.infolist()
            if len(infos) > MAX_ARCHIVE_ENTRIES:
                raise BuildError("Upstream archive contains too many entries")
            seen: set[str] = set()
            total = 0
            files: list[tuple[zipfile.ZipInfo, str]] = []
            for info in infos:
                if info.is_dir():
                    raw_name = info.filename.rstrip("/")
                    safe_zip_name(raw_name)
                    continue
                name = safe_zip_name(info.filename)
                folded = name.casefold()
                if folded in seen:
                    raise BuildError(f"Duplicate ZIP path: {name}")
                seen.add(folded)
                mode = (info.external_attr >> 16) & 0xFFFF
                if mode & 0xF000 == 0xA000:
                    raise BuildError(f"Symbolic links are not allowed in ZIPs: {name}")
                if info.file_size > MAX_FILE_BYTES:
                    raise BuildError(f"ZIP entry is too large: {name}")
                total += info.file_size
                if total > MAX_ARCHIVE_BYTES:
                    raise BuildError("Upstream archive expands beyond the size limit")
                files.append((info, name))

            for info, name in files:
                output = destination.joinpath(*PurePosixPath(name).parts)
                output.parent.mkdir(parents=True, exist_ok=True)
                with source.open(info) as input_stream, output.open("xb") as output_stream:
                    shutil.copyfileobj(input_stream, output_stream)
    except zipfile.BadZipFile as exc:
        raise BuildError("The upstream archive is not a valid ZIP") from exc


def collect_files(root: Path) -> dict[str, Path]:
    files: dict[str, Path] = {}
    for path in root.rglob("*"):
        if path.is_symlink():
            raise BuildError(f"Symbolic links are not allowed in source trees: {path}")
        if path.is_file():
            files[path.relative_to(root).as_posix()] = path
    return files


def locate_source_root(extracted: Path) -> tuple[Path, Path]:
    candidates = [extracted, *(p for p in extracted.iterdir() if p.is_dir())]
    for candidate in candidates:
        client = candidate / "BeamJoyClient"
        server = candidate / "BeamJoyServer"
        hooks_options = [candidate / "BeamJoyServerHooks", server / "BeamJoyServerHooks"]
        hooks = next((p for p in hooks_options if p.is_dir()), None)
        if client.is_dir() and server.is_dir() and hooks is not None:
            return candidate, hooks
    raise BuildError("The source archive must contain BeamJoyClient, BeamJoyServer, and BeamJoyServerHooks")


def validate_compatibility(
    manifest_path: Path,
    archive_sha: str,
    overlay_commit: str,
    archive_url: str | None,
) -> dict:
    try:
        data = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise BuildError(f"Cannot read compatibility manifest: {manifest_path}") from exc
    commit = data.get("upstream_commit", "")
    if data.get("schema_version") != 1 or data.get("repository") != UPSTREAM_REPOSITORY:
        raise BuildError("Compatibility manifest must identify schema v1 and the official upstream repository")
    if data.get("compatibility_status") != "confirmed":
        raise BuildError("No compatible upstream base is confirmed; refusing to produce a working package")
    if not re.fullmatch(r"[0-9a-f]{40}", str(commit)):
        raise BuildError("The compatibility manifest must pin a full upstream commit SHA")
    if commit != PINNED_UPSTREAM_COMMIT:
        raise BuildError(f"This task is pinned to BeamJoy-Revived v2.0.1 ({PINNED_UPSTREAM_COMMIT}); other upstream revisions are not accepted")
    if not re.fullmatch(r"(?:[0-9a-f]{40}|[0-9a-f]{64})", str(overlay_commit)):
        raise BuildError("The overlay commit must be a full 40- or 64-character SHA")
    if data.get("compatible_overlay_commit") != overlay_commit:
        raise BuildError("Compatibility evidence is not for this exact overlay commit")
    if data.get("archive_sha256") != archive_sha:
        raise BuildError("The upstream archive SHA-256 does not match the compatibility manifest")
    if data.get("archive_url") != archive_url:
        raise BuildError("The upstream archive URL does not match the compatibility manifest")
    if not data.get("evidence_url") or not data.get("confirmed_by") or not data.get("confirmed_at"):
        raise BuildError("Compatibility evidence must include evidence_url, confirmed_by, and confirmed_at")
    if archive_url:
        parsed = urllib.parse.urlparse(archive_url)
        expected_path = f"/{UPSTREAM_REPOSITORY}/archive/{commit}.zip"
        if parsed.scheme != "https" or parsed.hostname != "github.com" or parsed.path != expected_path or parsed.query or parsed.fragment:
            raise BuildError("Only the exact GitHub source archive for the pinned upstream commit is accepted")
    return data


def add_file_to_zip(archive: zipfile.ZipFile, name: str, path: Path) -> None:
    info = zipfile.ZipInfo(name, FIXED_ZIP_TIME)
    info.compress_type = zipfile.ZIP_DEFLATED
    info.external_attr = 0o100644 << 16
    with path.open("rb") as stream:
        archive.writestr(info, stream.read())


def write_client_zip(client_root: Path, destination: Path) -> dict[str, str]:
    files = collect_files(client_root)
    if not files:
        raise BuildError("BeamJoyClient is empty")
    if "lua/ge/extensions/beamjoy/buildversion" not in files:
        raise BuildError("BeamJoyClient buildversion is missing")
    hashes = {name: sha256_file(path) for name, path in sorted(files.items())}
    with zipfile.ZipFile(destination, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as output:
        for name, path in sorted(files.items()):
            add_file_to_zip(output, name, path)
    return hashes


def read_buildversion(path: Path) -> str:
    try:
        value = path.read_text(encoding="utf-8-sig").strip().splitlines()[0].strip()
    except (OSError, IndexError) as exc:
        raise BuildError(f"Cannot read buildversion: {path}") from exc
    if not re.fullmatch(r"\d+", value):
        raise BuildError(f"Invalid buildversion value in {path}: {value!r}")
    return value


def read_overlay_version(path: Path) -> str:
    try:
        raw = path.read_bytes()
    except OSError as exc:
        raise BuildError(f"Cannot read overlay VERSION: {path}") from exc
    if not re.fullmatch(rb"[0-9]+\.[0-9]+\.[0-9]+\n", raw):
        raise BuildError(f"Invalid overlay VERSION: {path}")
    return raw[:-1].decode("ascii")


def build_package(
    archive_path: Path,
    archive_sha: str,
    archive_url: str | None,
    compatibility: dict,
    overlay_root: Path,
    overlay_commit: str,
    output_dir: Path,
    overlay_tree: str | None = None,
    verified_overlay: tuple[str, dict[str, bytes]] | None = None,
) -> tuple[Path, Path]:
    verified_tree, verified_files = verified_overlay or capture_verified_overlay(overlay_root, overlay_commit)
    if overlay_tree is not None and overlay_tree != verified_tree:
        raise BuildError("Supplied overlay Git tree does not match the verified commit")
    overlay_tree = verified_tree
    overlay_version = read_overlay_version(overlay_root / OVERLAY_VERSION)
    output_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="beamjoy-overlay-build-") as temp_name:
        work = Path(temp_name)
        extracted = work / "upstream"
        extracted.mkdir()
        unzip_checked(archive_path, extracted)
        source_root, hooks_root = locate_source_root(extracted)
        merged = work / "merged"
        shutil.copytree(source_root, merged, symlinks=False)

        overlay_changes: list[dict[str, str]] = []
        overlay_paths: list[str] = []
        overlay_client_paths: list[str] = []
        for component in ("BeamJoyClient", "BeamJoyServer"):
            overlay_component = overlay_root / component
            if not overlay_component.is_dir():
                raise BuildError(f"Overlay component is missing: {overlay_component}")
            destination = merged / component
            component_files = {
                name.removeprefix(f"{component}/"): content
                for name, content in verified_files.items()
                if name.startswith(f"{component}/")
            }
            for rel, content in sorted(component_files.items()):
                overlay_paths.append(f"{component}/{rel}")
                if component == "BeamJoyClient":
                    overlay_client_paths.append(rel)
                target = destination.joinpath(*PurePosixPath(rel).parts)
                status = "added" if not target.exists() else ("unchanged" if sha256_file(target) == sha256_bytes(content) else "replaced")
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(content)
                if status != "unchanged":
                    overlay_changes.append({"path": f"{component}/{rel}", "status": status, "sha256": sha256_bytes(content)})

        client_root = merged / "BeamJoyClient"
        server_root = merged / "BeamJoyServer"
        for required in (
            client_root / "lua/ge/extensions/beamjoy/buildversion",
            server_root / "buildversion",
            server_root / "BeamJoyServer.lua",
        ):
            if not required.is_file():
                raise BuildError(f"Required BeamJoy file is missing: {required.relative_to(merged).as_posix()}")
        hook_files = collect_files(hooks_root)
        if not hook_files:
            raise BuildError("BeamJoyServerHooks must contain at least one file")

        # Derive provenance from actual merged bytes; never trust a marker supplied by source trees.
        client_root = merged / "BeamJoyClient"
        server_root = merged / "BeamJoyServer"
        overlay_digest = overlay_content_sha256(client_root, server_root, hooks_root, source_root)
        (client_root / "lua/ge/extensions/beamjoy/overlaybuild").write_text(overlay_digest + "\n", encoding="utf-8", newline="\n")
        (server_root / "overlaybuild").write_text(overlay_digest + "\n", encoding="utf-8", newline="\n")
        (client_root / "lua/ge/extensions/beamjoy/overlayversion").write_text(overlay_version + "\n", encoding="utf-8", newline="\n")
        (server_root / "overlayversion").write_text(overlay_version + "\n", encoding="utf-8", newline="\n")

        overlay_paths_text = "\n".join(path.casefold() for path in overlay_paths)
        for mode in ("football", "escort", "avalanche"):
            if mode not in overlay_paths_text:
                raise BuildError(f"Overlay does not include files for the {mode} mode")
        if not any(path.startswith("art/") for path in overlay_client_paths):
            raise BuildError("Overlay has no client art assets")

        upstream_files = collect_files(source_root)
        merged_files = collect_files(merged)
        missing = sorted(set(upstream_files) - set(merged_files))
        if missing:
            raise BuildError(f"Overlay unexpectedly removed upstream files: {missing[:5]}")
        for rel, base_path in upstream_files.items():
            if not rel.startswith(("BeamJoyClient/", "BeamJoyServer/")):
                if sha256_file(base_path) != sha256_file(merged_files[rel]):
                    raise BuildError(f"A file outside the overlay components changed: {rel}")

        staging = work / "package"
        (staging / "Client").mkdir(parents=True)
        (staging / "Server").mkdir(parents=True)
        write_client_zip(client_root, staging / "Client/BJ.zip")
        shutil.copytree(server_root, staging / "Server/BeamJoyServer")
        shutil.copytree(hooks_root, staging / "Server/BeamJoyServerHooks")
        license_files: list[str] = []
        for name, path in collect_files(source_root).items():
            if "/" not in name and Path(name).name.casefold() in LICENSE_NAMES:
                shutil.copy2(path, staging / name)
                license_files.append(name)

        package_files = collect_files(staging)
        package_hashes = {name: sha256_file(path) for name, path in sorted(package_files.items())}
        package_path = output_dir / "BeamJoy-Overlay.zip"
        with zipfile.ZipFile(package_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as output:
            for name, path in sorted(package_files.items()):
                add_file_to_zip(output, name, path)

        manifest = {
            "schema_version": 1,
            "artifact": package_path.name,
            "package_sha256": sha256_file(package_path),
            "compatibility_status": "confirmed",
            "upstream": {
                "repository": UPSTREAM_REPOSITORY,
                "commit": compatibility["upstream_commit"],
                "archive_url": archive_url,
                "archive_sha256": archive_sha,
                "compatibility_evidence": compatibility["evidence_url"],
                "confirmed_by": compatibility["confirmed_by"],
                "confirmed_at": compatibility["confirmed_at"],
            },
            "overlay_commit": overlay_commit,
            **({"overlay_tree": overlay_tree} if overlay_tree else {}),
            "overlay_content_sha256": overlay_digest,
            "overlay_version": overlay_version,
            "buildversions": {
                "client": read_buildversion(client_root / "lua/ge/extensions/beamjoy/buildversion"),
                "server": read_buildversion(server_root / "buildversion"),
            },
            "upstream_file_count": len(upstream_files),
            "preserved_upstream_file_count": len(upstream_files),
            "overlay_changes": overlay_changes,
            "license_files": sorted(license_files),
            "package_files": package_hashes,
        }
        manifest_path = output_dir / "BeamJoy-Overlay.manifest.json"
        manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return package_path, manifest_path


def get_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--archive", type=Path, help="Local upstream ZIP archive")
    source.add_argument("--archive-url", help="Official GitHub source archive URL for the pinned commit")
    parser.add_argument("--archive-sha256", required=True, help="Expected SHA-256 for the source archive")
    parser.add_argument("--compatibility-manifest", type=Path, required=True)
    parser.add_argument("--overlay-root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--overlay-commit", required=True)
    parser.add_argument("--output-dir", type=Path, required=True)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = get_args(argv or sys.argv[1:])
    if not re.fullmatch(r"[0-9a-fA-F]{64}", args.archive_sha256):
        raise BuildError("--archive-sha256 must be a 64-character hexadecimal digest")
    try:
        overlay_root = args.overlay_root.resolve(strict=True)
    except OSError as exc:
        raise BuildError(f"Overlay repository root does not exist: {args.overlay_root}") from exc
    if args.compatibility_manifest.is_absolute() or ".." in args.compatibility_manifest.parts:
        raise BuildError("Compatibility manifest must be a relative file inside the overlay repository")
    manifest_candidate = overlay_root / args.compatibility_manifest
    cursor = manifest_candidate
    while cursor != overlay_root:
        if cursor.is_symlink():
            raise BuildError("Compatibility manifest path must not contain symlinks")
        cursor = cursor.parent
    try:
        manifest_path = manifest_candidate.resolve(strict=True)
    except OSError as exc:
        raise BuildError("No owner-confirmed compatibility manifest exists; production package is blocked") from exc
    if not manifest_path.is_relative_to(overlay_root):
        raise BuildError("Compatibility manifest must not escape the overlay repository or use a symlink")
    archive_url = args.archive_url
    if archive_url:
        try:
            manifest_draft = json.loads(manifest_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            raise BuildError(f"Cannot read compatibility manifest: {manifest_path}") from exc
        upstream_commit = str(manifest_draft.get("upstream_commit", ""))
        parsed_url = urllib.parse.urlparse(archive_url)
        expected_path = f"/{UPSTREAM_REPOSITORY}/archive/{upstream_commit}.zip"
        if parsed_url.scheme != "https" or parsed_url.hostname != "github.com" or parsed_url.path != expected_path or parsed_url.query or parsed_url.fragment:
            raise BuildError("Only the exact GitHub source archive for the commit in the compatibility manifest is accepted")
    with tempfile.TemporaryDirectory(prefix="beamjoy-overlay-input-") as temp_name:
        if args.archive_url:
            parsed = urllib.parse.urlparse(args.archive_url)
            if parsed.scheme != "https" or parsed.hostname != "github.com":
                raise BuildError("Archive downloads must come from github.com over HTTPS")
            archive_path = Path(temp_name) / "upstream.zip"
            request = urllib.request.Request(args.archive_url, headers={"User-Agent": "beamjoy-overlay-builder"})
            try:
                with urllib.request.urlopen(request, timeout=60) as response, archive_path.open("wb") as output:
                    final_host = urllib.parse.urlparse(response.geturl()).hostname
                    if final_host not in {"github.com", "codeload.github.com"}:
                        raise BuildError("GitHub archive redirected to an unapproved host")
                    downloaded = 0
                    for chunk in iter(lambda: response.read(1024 * 1024), b""):
                        downloaded += len(chunk)
                        if downloaded > MAX_COMPRESSED_BYTES:
                            raise BuildError("Upstream archive download exceeds the 256 MiB limit")
                        output.write(chunk)
            except (urllib.error.URLError, TimeoutError, OSError) as exc:
                raise BuildError(f"Could not download the pinned upstream archive: {exc}") from exc
        else:
            try:
                archive_path = args.archive.resolve(strict=True)
            except OSError as exc:
                raise BuildError(f"Upstream archive does not exist: {args.archive}") from exc
            if archive_path.stat().st_size > MAX_COMPRESSED_BYTES:
                raise BuildError("Upstream archive exceeds the 256 MiB limit")
        # Hash and unpack the same private snapshot so a local archive cannot
        # change between verification and extraction.
        verified_archive = Path(temp_name) / "verified-upstream.zip"
        actual_sha = snapshot_archive(archive_path, verified_archive)
        expected_sha = args.archive_sha256.lower()
        if actual_sha != expected_sha:
            raise BuildError(f"Upstream archive SHA-256 mismatch: expected {expected_sha}, got {actual_sha}")
        overlay_tree = verify_git_provenance(overlay_root, args.overlay_commit)
        compatibility = validate_compatibility(manifest_path, actual_sha, args.overlay_commit, archive_url)
        package, manifest = build_package(verified_archive, actual_sha, archive_url, compatibility, overlay_root, args.overlay_commit, args.output_dir.resolve(), overlay_tree)
        print(f"Built {package}")
        print(f"Manifest {manifest}")
        print(f"SHA-256 {sha256_file(package)}")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except BuildError as exc:
        print(f"BUILD BLOCKED: {exc}", file=sys.stderr)
        raise SystemExit(2)
