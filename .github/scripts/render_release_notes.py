#!/usr/bin/env python3
"""Render structured GitHub Release notes for Bistre from staged `dist/` artifacts.

Reads staged binaries, SHA-256 checksum manifests, the pinned Ed25519 Minisign
public key from `crates/bistre-core/src/ota/updater.rs`, and GitHub's generated
changelog, producing a clean, deterministic Markdown release body (stdlib only).
"""

from __future__ import annotations

import argparse
import dataclasses
import hashlib
import pathlib
import re
import sys
from typing import Dict, List, Optional, Sequence, Tuple

EM_DASH = "\u2014"
CHUNK_BYTES = 65536


@dataclasses.dataclass(frozen=True)
class ArtifactEntry:
    platform: str
    arch: str
    fmt: str
    filename: str
    size_bytes: Optional[int]
    sha256: str
    category: str  # primary | supply_chain


def fmt_size(size_bytes: Optional[int]) -> str:
    if size_bytes is None:
        return "Signed at publish"
    if size_bytes < 1024:
        return f"{size_bytes} B"
    if size_bytes < 1024 * 1024:
        return f"{size_bytes / 1024:.1f} KiB"
    return f"{size_bytes / (1024 * 1024):.2f} MiB"


def read_pinned_pubkey(updater_rs: pathlib.Path) -> str:
    if not updater_rs.is_file():
        return ""
    text = updater_rs.read_text(encoding="utf-8", errors="replace")
    m = re.search(r'OFFICIAL_RELEASE_PUBKEY_B64[^"]*"([^"]+)"', text, re.S)
    return m.group(1).strip() if m else ""


def parse_checksum_files(dist_dir: pathlib.Path) -> Dict[str, str]:
    digests: Dict[str, str] = {}
    if not dist_dir.is_dir():
        return digests
    line_re = re.compile(r"^([0-9a-fA-F]{64})\s+\*?(.+?)\s*$")
    for path in sorted(dist_dir.glob("sha256sums-*.txt")):
        for raw in path.read_text(encoding="utf-8", errors="replace").splitlines():
            m = line_re.match(raw.strip())
            if m:
                digests[pathlib.Path(m.group(2).strip()).name] = m.group(1).lower()
    return digests


def compute_sha256(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        while True:
            chunk = fh.read(CHUNK_BYTES)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def classify_artifact(name: str) -> Optional[Tuple[int, str, str, str, str]]:
    """Returns (sort_order, platform, arch, format, category) for known release files."""
    if name.endswith("-windows-x64-setup.exe"):
        return (10, "Windows", "x64", "Installer (`.exe`, OTA)", "primary")
    if name.endswith("-windows-x64.zip"):
        return (11, "Windows", "x64", "Portable (`.zip`)", "primary")
    if name.endswith("-linux-x64.deb"):
        return (20, "Linux", "x64", "Debian / Ubuntu (`.deb`, OTA)", "primary")
    if name.endswith("-linux-x64.rpm"):
        return (21, "Linux", "x64", "Fedora / RHEL (`.rpm`, OTA)", "primary")
    if name.endswith("-linux-x64.AppImage"):
        return (22, "Linux", "x64", "Universal AppImage (OTA)", "primary")
    if name.endswith("-linux-x64.tar.gz"):
        return (23, "Linux", "x64", "Portable (`.tar.gz`)", "primary")
    if name.endswith("-android-arm64.apk"):
        return (30, "Android", "arm64-v8a", "Direct APK (16 KiB, OTA)", "primary")
    if name == "manifest.json":
        return (40, "OTA Feed", "all", "Signed OTA Manifest v2", "supply_chain")
    if name == "manifest.json.minisig":
        return (41, "OTA Feed", "all", "Ed25519 Minisign Signature", "supply_chain")
    if name.endswith("-engine-ipc.cdx.json"):
        return (50, "Supply Chain", "desktop", "CycloneDX SBOM (IPC FFI)", "supply_chain")
    if name.endswith("-engine-android.cdx.json"):
        return (51, "Supply Chain", "android", "CycloneDX SBOM (In-Process FFI)", "supply_chain")
    if name.endswith("-daemon.cdx.json"):
        return (52, "Supply Chain", "desktop", "CycloneDX SBOM (Daemon)", "supply_chain")
    if name.startswith("sha256sums-") and name.endswith(".txt"):
        target = name[len("sha256sums-") : -len(".txt")]
        return (60, "Checksums", target, "SHA-256 Digest List", "supply_chain")
    return None


def collect_artifacts(dist_dir: pathlib.Path) -> Tuple[List[ArtifactEntry], List[ArtifactEntry]]:
    known_digests = parse_checksum_files(dist_dir)
    found_names: set[str] = set()
    sortable: List[Tuple[int, str, ArtifactEntry]] = []

    if dist_dir.is_dir():
        for item in sorted(dist_dir.iterdir()):
            if not item.is_file():
                continue
            found_names.add(item.name)
            meta = classify_artifact(item.name)
            if meta is None:
                continue
            order, platform, arch, fmt, category = meta
            digest = known_digests.get(item.name, "")
            if not digest and category == "primary":
                digest = compute_sha256(item)
            sortable.append(
                (
                    order,
                    item.name,
                    ArtifactEntry(
                        platform=platform,
                        arch=arch,
                        fmt=fmt,
                        filename=item.name,
                        size_bytes=item.stat().st_size,
                        sha256=digest,
                        category=category,
                    ),
                )
            )

    # OTA manifest and its signature are assembled/signed right after notes rendering.
    for ota_name in ("manifest.json", "manifest.json.minisig"):
        if ota_name not in found_names:
            meta = classify_artifact(ota_name)
            if meta is not None:
                order, platform, arch, fmt, category = meta
                sortable.append(
                    (
                        order,
                        ota_name,
                        ArtifactEntry(
                            platform=platform,
                            arch=arch,
                            fmt=fmt,
                            filename=ota_name,
                            size_bytes=None,
                            sha256="",
                            category=category,
                        ),
                    )
                )

    sortable.sort(key=lambda t: (t[0], t[1]))
    primary = [entry for _, _, entry in sortable if entry.category == "primary"]
    supply = [entry for _, _, entry in sortable if entry.category == "supply_chain"]
    return primary, supply


def extract_changelog_section(changelog_path: pathlib.Path, tag: str) -> str:
    """Extracts the curated `## vX.Y.Z` (or `## X.Y.Z`) section from `CHANGELOG.md`."""
    if not changelog_path.is_file():
        return ""
    bare = tag.lstrip("vV")
    wanted = {f"v{bare}".lower(), bare.lower(), tag.strip().lower()}
    lines = changelog_path.read_text(encoding="utf-8", errors="replace").splitlines()
    start_idx: Optional[int] = None
    for idx, line in enumerate(lines):
        m = re.match(r"^##\s+([^\s#]+)\s*$", line.strip())
        if m and m.group(1).strip().lower() in wanted:
            start_idx = idx + 1
            break
    if start_idx is None:
        return ""
    end_idx = len(lines)
    for idx in range(start_idx, len(lines)):
        if re.match(r"^##\s+", lines[idx]):
            end_idx = idx
            break
    return "\n".join(lines[start_idx:end_idx]).strip()


def extract_full_changelog_line(raw_text: str) -> str:
    for line in raw_text.splitlines():
        stripped = line.strip()
        if re.match(r"^\*\*full\s+changelog\*\*:", stripped, re.I) or re.match(
            r"^full\s+changelog:", stripped, re.I
        ):
            return stripped
    return ""


def normalize_changelog(raw_text: str, tag: str, curated_section: str = "") -> str:
    curated = curated_section.strip()
    if curated:
        compare_line = extract_full_changelog_line(raw_text)
        if compare_line and compare_line not in curated:
            return f"{curated}\n\n{compare_line}"
        return curated
    cleaned = raw_text.strip()
    if not cleaned:
        return f"Bistre {tag} release."
    lines = cleaned.splitlines()
    if lines and re.match(r"^##\s+what(?:'|\u2019)?s\s+changed\s*$", lines[0].strip(), re.I):
        body = "\n".join(lines[1:]).strip()
        return body if body else f"Bistre {tag} release."
    return cleaned


def download_link(repo: str, tag: str, filename: str) -> str:
    if repo and tag:
        return f"[`{filename}`](https://github.com/{repo}/releases/download/{tag}/{filename})"
    return f"`{filename}`"


def render_release_notes(
    dist_dir: pathlib.Path,
    tag: str,
    repo: str,
    raw_notes: str,
    pubkey: str,
    curated_section: str = "",
) -> str:
    primary, supply = collect_artifacts(dist_dir)
    channel = "Prerelease" if "-" in tag else "Stable"
    changelog = normalize_changelog(raw_notes, tag, curated_section=curated_section)

    win_setup = next((a.filename for a in primary if a.filename.endswith("-windows-x64-setup.exe")), f"bistre-{tag}-windows-x64-setup.exe")
    linux_sums = next((a.filename for a in supply if a.filename == "sha256sums-linux-x64.txt"), "sha256sums-linux-x64.txt")
    sample_asset = primary[0].filename if primary else f"bistre-{tag}-linux-x64.AppImage"
    pubkey_display = pubkey or "<OFFICIAL_RELEASE_PUBKEY_B64>"

    lines: List[str] = [
        f"# Bistre {tag}",
        "",
        f"Local-first, zero-telemetry AI workspace {EM_DASH} **{channel}** release "
        f"(`{len(primary)}` platform packages, signed OTA manifest v2, CycloneDX SBOMs, "
        "and Sigstore build-provenance attestations).",
        "",
        "## Downloads by Platform",
        "",
    ]

    if primary:
        lines.extend(
            [
                "| Platform | Architecture | Format | File | Size |",
                "| :--- | :--- | :--- | :--- | ---: |",
            ]
        )
        for entry in primary:
            lines.append(
                f"| {entry.platform} | `{entry.arch}` | {entry.fmt} | "
                f"{download_link(repo, tag, entry.filename)} | `{fmt_size(entry.size_bytes)}` |"
            )
    else:
        lines.append(f"Release packages for `{tag}` are attached to this GitHub Release.")

    if supply:
        lines.extend(
            [
                "",
                "### Supply-Chain & Verification Artifacts",
                "",
                "| Category | Scope | Artifact | File | Size |",
                "| :--- | :--- | :--- | :--- | ---: |",
            ]
        )
        for entry in supply:
            lines.append(
                f"| {entry.platform} | `{entry.arch}` | {entry.fmt} | "
                f"{download_link(repo, tag, entry.filename)} | `{fmt_size(entry.size_bytes)}` |"
            )

    lines.extend(
        [
            "",
            "## Offline Integrity & Signature Verification",
            "",
            "> [!TIP]",
            "> Every desktop and Android release binary carries a GitHub Sigstore build-provenance",
            "> attestation, and `manifest.json` is signed offline with Ed25519 Minisign using the",
            "> public key embedded in `crates/bistre-core/src/ota/updater.rs`.",
            "",
            "**1. Verify SHA-256 Checksums**",
            "",
            "```bash",
            f"sha256sum -c {linux_sums}",
            "```",
            "",
            "```powershell",
            f"Get-FileHash .\\{win_setup} -Algorithm SHA256",
            "```",
            "",
            "**2. Verify Offline Ed25519 Minisign OTA Manifest**",
            "",
            "```bash",
            f"minisign -V -P {pubkey_display} -m manifest.json -x manifest.json.minisig",
            "```",
            "",
            "**3. Verify Sigstore Build-Provenance Attestation**",
            "",
            "```bash",
            f"gh attestation verify {sample_asset} --repo {repo}",
            "```",
        ]
    )

    hashed = [entry for entry in primary if entry.sha256]
    if hashed:
        lines.extend(
            [
                "",
                "<details><summary>SHA-256 Checksums</summary>",
                "",
                "```text",
            ]
        )
        for entry in hashed:
            lines.append(f"{entry.sha256}  {entry.filename}")
        lines.extend(["```", "", "</details>"])

    lines.extend(
        [
            "",
            "## What Changed",
            "",
            changelog,
            "",
        ]
    )
    return "\n".join(lines)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Render Bistre GitHub Release notes.")
    parser.add_argument("--dist-dir", required=True, help="Directory containing staged release artifacts.")
    parser.add_argument("--tag", required=True, help="Release tag (e.g. v2.6.0).")
    parser.add_argument("--repo", required=True, help="GitHub repository slug (owner/name).")
    parser.add_argument("--raw-notes", default="", help="Optional path to GitHub auto-generated notes file.")
    parser.add_argument(
        "--changelog",
        default="CHANGELOG.md",
        help="Path to curated CHANGELOG.md (matching `## <tag>` section takes precedence over raw notes).",
    )
    parser.add_argument(
        "--updater-rs",
        default="crates/bistre-core/src/ota/updater.rs",
        help="Path to updater.rs containing OFFICIAL_RELEASE_PUBKEY_B64.",
    )
    parser.add_argument("--output", default="", help="Write rendered Markdown to this path (stdout if omitted).")
    return parser


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = build_parser().parse_args(argv)
    raw_notes = ""
    if args.raw_notes:
        p = pathlib.Path(args.raw_notes)
        if p.is_file():
            raw_notes = p.read_text(encoding="utf-8", errors="replace")
    curated_section = ""
    if args.changelog:
        curated_section = extract_changelog_section(pathlib.Path(args.changelog), args.tag.strip())
    pubkey = read_pinned_pubkey(pathlib.Path(args.updater_rs))
    rendered = render_release_notes(
        dist_dir=pathlib.Path(args.dist_dir),
        tag=args.tag.strip(),
        repo=args.repo.strip(),
        raw_notes=raw_notes,
        pubkey=pubkey,
        curated_section=curated_section,
    )
    if args.output:
        out_path = pathlib.Path(args.output)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(rendered, encoding="utf-8", newline="\n")
    else:
        sys.stdout.write(rendered)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
