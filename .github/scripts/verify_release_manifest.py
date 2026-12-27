#!/usr/bin/env python3
"""Verify Bistre OTA release manifests before and after Minisign signing.

Two explicit modes (stdlib only):
- `pre-sign`: validates `manifest.json` schema, strict SemVer match against the
  release tag, exact GitHub Release download URLs pinned to `<repo>`, `<tag>`,
  and the per-target asset filename table from `OtaTarget::asset_file_name`,
  plus SHA-256 digests and exact byte sizes against `dist/`.
- `post-sign`: extracts `OFFICIAL_RELEASE_PUBKEY_B64` from
  `crates/bistre-core/src/ota/updater.rs` and invokes the checksum-pinned
  `minisign` binary once to verify `manifest.json.minisig`.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import time
from typing import Dict, Optional, Sequence, Tuple

CHUNK_BYTES = 65536

# Must stay in parity with `OtaTarget::asset_file_name` in
# `crates/bistre-core/src/ota/ota_manifest.rs`.
TARGET_ASSET_PATTERNS: Dict[str, str] = {
    "windows-x64": "bistre-{tag}-windows-x64-setup.exe",
    "linux-x64": "bistre-{tag}-linux-x64.AppImage",
    "linux-x64-deb": "bistre-{tag}-linux-x64.deb",
    "linux-x64-rpm": "bistre-{tag}-linux-x64.rpm",
    "android-arm64": "bistre-{tag}-android-arm64.apk",
}

REQUIRED_TARGETS: Tuple[str, ...] = tuple(TARGET_ASSET_PATTERNS.keys())

# Must stay in parity with `.github/workflows/release.yml` (`sbom-cyclonedx`) and
# `.github/scripts/render_release_notes.py`.
REQUIRED_SBOM_PATTERNS: Tuple[str, ...] = (
    "bistre-{tag}-engine-ipc.cdx.json",
    "bistre-{tag}-engine-android.cdx.json",
    "bistre-{tag}-daemon.cdx.json",
)
SBOM_CHECKSUMS_FILENAME = "sha256sums-sbom.txt"
SBOM_SUM_LINE_RE = re.compile(r"^([0-9a-fA-F]{64})\s+\*?(.+?)\s*$")

ALLOWED_TOP_KEYS = frozenset(
    {
        "format",
        "semver",
        "track",
        "release_notes",
        "expires_at_unix_ms",
        "targets",
    }
)
ALLOWED_ASSET_KEYS = frozenset({"url", "sha256", "size_bytes"})

SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?$")
REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
PUBKEY_RE = re.compile(r'OFFICIAL_RELEASE_PUBKEY_B64[^"]*"([^"]+)"', re.S)


def expected_asset_filename(target: str, tag: str) -> str:
    return TARGET_ASSET_PATTERNS[target].format(tag=tag)


def expected_asset_url(repo: str, tag: str, target: str) -> str:
    fname = expected_asset_filename(target, tag)
    return f"https://github.com/{repo}/releases/download/{tag}/{fname}"


def sha256_and_size(path: pathlib.Path) -> Tuple[str, int]:
    digest = hashlib.sha256()
    total = 0
    with path.open("rb") as fh:
        while True:
            chunk = fh.read(CHUNK_BYTES)
            if not chunk:
                break
            digest.update(chunk)
            total += len(chunk)
    return digest.hexdigest(), total


def read_pinned_pubkey(updater_rs: pathlib.Path) -> str:
    if not updater_rs.is_file():
        raise SystemExit(f"ERROR: updater.rs not found at {updater_rs}")
    text = updater_rs.read_text(encoding="utf-8")
    match = PUBKEY_RE.search(text)
    if not match or not match.group(1).strip():
        raise SystemExit(f"ERROR: OFFICIAL_RELEASE_PUBKEY_B64 not found in {updater_rs}")
    return match.group(1).strip()


def expected_sbom_filenames(tag: str) -> Tuple[str, ...]:
    return tuple(pattern.format(tag=tag) for pattern in REQUIRED_SBOM_PATTERNS)


def verify_sbom_artifacts(dist_dir: pathlib.Path, tag: str) -> int:
    expected_sboms = expected_sbom_filenames(tag)
    actual_digests: Dict[str, str] = {}
    for fname in expected_sboms:
        fpath = dist_dir / fname
        if not fpath.is_file():
            raise SystemExit(f"ERROR: required CycloneDX SBOM missing from dist/: {fname}")
        try:
            parsed = json.loads(fpath.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            raise SystemExit(f"ERROR: invalid CycloneDX SBOM JSON at {fname}: {exc}") from exc
        if not isinstance(parsed, dict):
            raise SystemExit(f"ERROR: CycloneDX SBOM root must be a JSON object: {fname}")
        actual_sha, actual_size = sha256_and_size(fpath)
        if actual_size <= 0:
            raise SystemExit(f"ERROR: CycloneDX SBOM is empty: {fname}")
        actual_digests[fname] = actual_sha

    sums_path = dist_dir / SBOM_CHECKSUMS_FILENAME
    if not sums_path.is_file():
        raise SystemExit(f"ERROR: required SBOM checksum list missing from dist/: {SBOM_CHECKSUMS_FILENAME}")

    recorded: Dict[str, str] = {}
    for raw_line in sums_path.read_text(encoding="utf-8").splitlines():
        stripped = raw_line.strip()
        if not stripped:
            continue
        match = SBOM_SUM_LINE_RE.match(stripped)
        if not match:
            raise SystemExit(
                f"ERROR: malformed line in {SBOM_CHECKSUMS_FILENAME}: {stripped!r}"
            )
        recorded[pathlib.Path(match.group(2).strip()).name] = match.group(1).lower()

    for fname, actual_sha in actual_digests.items():
        if fname not in recorded:
            raise SystemExit(
                f"ERROR: {SBOM_CHECKSUMS_FILENAME} is missing SHA-256 entry for {fname}"
            )
        if recorded[fname] != actual_sha:
            raise SystemExit(
                f"ERROR: SBOM sha256 mismatch for {fname}: {actual_sha} != {recorded[fname]}"
            )
    return len(actual_digests)


def verify_pre_sign(
    manifest_path: pathlib.Path,
    dist_dir: pathlib.Path,
    tag: str,
    repo: str,
    *,
    now_ms: Optional[int] = None,
) -> int:
    clean_tag = tag.strip()
    if not clean_tag or clean_tag == "dry-run":
        raise SystemExit(f"ERROR: release tag must be a valid release tag, got {tag!r}")
    clean_repo = repo.strip()
    if not REPO_RE.fullmatch(clean_repo):
        raise SystemExit(f"ERROR: repository must match owner/repo, got {repo!r}")

    if not manifest_path.is_file():
        raise SystemExit(f"ERROR: manifest file not found: {manifest_path}")
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise SystemExit(f"ERROR: failed to parse manifest JSON at {manifest_path}: {exc}") from exc

    if not isinstance(manifest, dict):
        raise SystemExit("ERROR: manifest.json root must be a JSON object")

    unknown_top = sorted(set(manifest) - ALLOWED_TOP_KEYS)
    if unknown_top:
        raise SystemExit(f"ERROR: manifest.json contains unknown top-level field(s): {unknown_top}")

    fmt = manifest.get("format")
    if isinstance(fmt, bool) or not isinstance(fmt, int) or fmt != 2:
        raise SystemExit(f"ERROR: manifest.json format must be 2, got {fmt!r}")

    semver = manifest.get("semver")
    if not isinstance(semver, str) or not SEMVER_RE.fullmatch(semver):
        raise SystemExit(f"ERROR: manifest.json has invalid semver: {semver!r}")

    expected_semver = clean_tag[1:] if clean_tag.startswith("v") else clean_tag
    if semver != expected_semver:
        raise SystemExit(
            f"ERROR: manifest.json semver {semver!r} does not match RELEASE_TAG {clean_tag!r}"
        )

    track = manifest.get("track")
    if not isinstance(track, str) or not track.strip():
        raise SystemExit(f"ERROR: manifest.json missing non-empty track: {track!r}")

    notes = manifest.get("release_notes", "")
    if not isinstance(notes, str) or not notes.strip():
        raise SystemExit("ERROR: manifest.json missing non-empty release_notes")

    expires_at = manifest.get("expires_at_unix_ms")
    current_ms = int(time.time() * 1000) if now_ms is None else now_ms
    if isinstance(expires_at, bool) or not isinstance(expires_at, int) or expires_at <= current_ms:
        raise SystemExit(
            f"ERROR: manifest.json expires_at_unix_ms must be a future Unix ms timestamp, got {expires_at!r}"
        )

    targets = manifest.get("targets")
    if not isinstance(targets, dict) or not targets:
        raise SystemExit("ERROR: manifest.json missing targets map")

    missing_targets = [t for t in REQUIRED_TARGETS if t not in targets]
    if missing_targets:
        raise SystemExit(f"ERROR: manifest.json missing required target(s): {missing_targets}")

    unknown_targets = sorted(set(targets) - set(REQUIRED_TARGETS))
    if unknown_targets:
        raise SystemExit(f"ERROR: manifest.json contains unknown target(s): {unknown_targets}")

    for target, entry in targets.items():
        if not isinstance(entry, dict):
            raise SystemExit(f"ERROR: target {target!r} entry must be a JSON object")

        unknown_asset = sorted(set(entry) - ALLOWED_ASSET_KEYS)
        if unknown_asset:
            raise SystemExit(f"ERROR: target {target!r} has unknown field(s): {unknown_asset}")

        expected_file = expected_asset_filename(target, clean_tag)
        expected_url = expected_asset_url(clean_repo, clean_tag, target)
        url = entry.get("url")
        if not isinstance(url, str) or url != expected_url:
            raise SystemExit(
                f"ERROR: target {target!r} url {url!r} does not match pinned release URL {expected_url!r}"
            )

        expected_sha = entry.get("sha256")
        if not isinstance(expected_sha, str) or not SHA256_RE.fullmatch(expected_sha):
            raise SystemExit(f"ERROR: target {target!r} has invalid sha256: {expected_sha!r}")

        expected_size = entry.get("size_bytes")
        if isinstance(expected_size, bool) or not isinstance(expected_size, int) or expected_size <= 0:
            raise SystemExit(f"ERROR: target {target!r} has invalid size_bytes: {expected_size!r}")

        fpath = dist_dir / expected_file
        if not fpath.is_file():
            raise SystemExit(f"ERROR: manifest asset missing for {target}: {expected_file}")

        actual_sha, actual_size = sha256_and_size(fpath)
        if actual_sha != expected_sha:
            raise SystemExit(
                f"ERROR: sha256 mismatch for {expected_file}: {actual_sha} != {expected_sha}"
            )
        if actual_size != expected_size:
            raise SystemExit(
                f"ERROR: size mismatch for {expected_file}: {actual_size} != {expected_size}"
            )

    sbom_count = verify_sbom_artifacts(dist_dir, clean_tag)
    print(
        f"Pre-sign verified {manifest_path} ({len(targets)} target asset digest(s) and "
        f"{sbom_count} CycloneDX SBOM(s) pinned to {clean_repo}@{clean_tag})."
    )
    return 0


def verify_post_sign(
    manifest_path: pathlib.Path,
    signature_path: pathlib.Path,
    updater_rs: pathlib.Path,
    minisign_bin: pathlib.Path,
) -> int:
    pubkey = read_pinned_pubkey(updater_rs)

    if not minisign_bin.is_file() or not os.access(minisign_bin, os.X_OK):
        raise SystemExit(f"ERROR: minisign binary is missing or not executable: {minisign_bin}")
    if not manifest_path.is_file():
        raise SystemExit(f"ERROR: signed manifest not found: {manifest_path}")
    if not signature_path.is_file():
        raise SystemExit(f"ERROR: minisign signature not found: {signature_path}")

    proc = subprocess.run(
        [
            str(minisign_bin),
            "-V",
            "-P",
            pubkey,
            "-m",
            str(manifest_path),
            "-x",
            str(signature_path),
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout).strip()
        raise SystemExit(
            f"ERROR: minisign verification failed for {signature_path} (exit {proc.returncode})"
            + (f": {detail}" if detail else "")
        )

    print(f"Post-sign verified {signature_path} against OFFICIAL_RELEASE_PUBKEY_B64.")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Verify Bistre OTA release manifests before and after signing."
    )
    sub = parser.add_subparsers(dest="mode", required=True)

    pre = sub.add_parser(
        "pre-sign",
        help="Validate unsigned manifest schema, pinned GitHub Release URLs, and dist/ digests.",
    )
    pre.add_argument(
        "--manifest",
        type=pathlib.Path,
        default=pathlib.Path("unsigned-manifest/manifest.json"),
        help="Path to the unsigned manifest.json file.",
    )
    pre.add_argument(
        "--dist-dir",
        type=pathlib.Path,
        default=pathlib.Path("dist"),
        help="Directory containing release artifacts.",
    )
    pre.add_argument(
        "--tag",
        default=os.environ.get("RELEASE_TAG", ""),
        help="Release tag (e.g. v2.7.0). Defaults to RELEASE_TAG.",
    )
    pre.add_argument(
        "--repo",
        default=os.environ.get("GITHUB_REPOSITORY", ""),
        help="GitHub repository in owner/repo format. Defaults to GITHUB_REPOSITORY.",
    )

    post = sub.add_parser(
        "post-sign",
        help="Verify signed manifest.json.minisig once against OFFICIAL_RELEASE_PUBKEY_B64.",
    )
    post.add_argument(
        "--manifest",
        type=pathlib.Path,
        default=pathlib.Path("dist/manifest.json"),
        help="Path to the signed manifest.json file.",
    )
    post.add_argument(
        "--signature",
        type=pathlib.Path,
        default=pathlib.Path("dist/manifest.json.minisig"),
        help="Path to the manifest.json.minisig signature file.",
    )
    post.add_argument(
        "--updater-rs",
        type=pathlib.Path,
        default=pathlib.Path("crates/bistre-core/src/ota/updater.rs"),
        help="Path to updater.rs containing OFFICIAL_RELEASE_PUBKEY_B64.",
    )
    post.add_argument(
        "--minisign-bin",
        type=pathlib.Path,
        required=True,
        help="Path to the checksum-pinned minisign executable.",
    )
    return parser


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = build_parser().parse_args(argv)
    if args.mode == "pre-sign":
        return verify_pre_sign(
            manifest_path=args.manifest,
            dist_dir=args.dist_dir,
            tag=args.tag,
            repo=args.repo,
        )
    if args.mode == "post-sign":
        return verify_post_sign(
            manifest_path=args.manifest,
            signature_path=args.signature,
            updater_rs=args.updater_rs,
            minisign_bin=args.minisign_bin,
        )
    raise SystemExit(f"ERROR: unsupported mode: {args.mode!r}")


if __name__ == "__main__":
    sys.exit(main())
