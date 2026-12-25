#!/usr/bin/env python3
"""Parse, shard, and validate `.github/mutants-targets.txt`."""

from __future__ import annotations

import argparse
import pathlib
import re
import sys

VALID_PLATFORMS = ("linux", "windows")
SECTION_RE = re.compile(r"^#\s*\[([a-z0-9_-]+)\]\s*$")
GLOB_CHARS = set("*?[")


def parse_manifest(manifest_path: pathlib.Path) -> dict[str, list[str]]:
    """Return platform -> target list parsed from `# [linux]` / `# [windows]` sections."""
    sections: dict[str, list[str]] = {p: [] for p in VALID_PLATFORMS}
    current: str | None = None
    seen: set[str] = set()

    for lineno, raw in enumerate(
        manifest_path.read_text(encoding="utf-8").splitlines(), 1
    ):
        entry = raw.strip()
        if not entry:
            continue
        sec_match = SECTION_RE.match(entry)
        if sec_match:
            section = sec_match.group(1)
            if section not in sections:
                raise ValueError(
                    f"Unknown platform section [{section}] in {manifest_path}:{lineno}"
                )
            current = section
            continue
        if entry.startswith("#"):
            continue
        if current is None:
            raise ValueError(
                f"Target outside platform section in {manifest_path}:{lineno}: {entry}"
            )
        if entry in seen:
            raise ValueError(
                f"Duplicate target in {manifest_path}:{lineno}: {entry}"
            )
        seen.add(entry)
        if not entry.startswith("crates/"):
            raise ValueError(
                f"Manifest entry must start with crates/ in {manifest_path}:{lineno}: {entry}"
            )
        sections[current].append(entry)

    for platform, entries in sections.items():
        if not entries:
            raise ValueError(
                f"Manifest {manifest_path} contains no targets in [{platform}] section"
            )
    return sections


def extract_workflow_pr_paths(workflow_path: pathlib.Path) -> set[str]:
    """Extract `on.pull_request.paths` entries from `.github/workflows/mutants.yml`."""
    pr_paths: set[str] = set()
    in_pr = False
    in_paths = False
    for line in workflow_path.read_text(encoding="utf-8").splitlines():
        if re.match(r"^  pull_request:\s*$", line):
            in_pr = True
            continue
        if in_pr and re.match(r"^  [a-zA-Z0-9_-]+:", line):
            break
        if in_pr and re.match(r"^    paths:\s*$", line):
            in_paths = True
            continue
        if in_paths:
            m = re.match(r'^      -\s+["\']?([^"\'#]+?)["\']?\s*(?:#.*)?$', line)
            if m:
                pr_paths.add(m.group(1).strip())
            elif line.strip() and not line.strip().startswith("#"):
                break
    return pr_paths


def validate_manifest(
    repo_root: pathlib.Path,
    manifest_rel: str = ".github/mutants-targets.txt",
    workflow_rel: str = ".github/workflows/mutants.yml",
) -> dict[str, list[str]]:
    """Validate disk existence (including globs) and `on.pull_request.paths` parity."""
    manifest_path = repo_root / manifest_rel
    workflow_path = repo_root / workflow_rel
    sections = parse_manifest(manifest_path)

    all_targets: list[str] = []
    for platform in VALID_PLATFORMS:
        for entry in sections[platform]:
            if any(ch in entry for ch in GLOB_CHARS):
                matches = [p for p in repo_root.glob(entry) if p.is_file()]
                if not matches:
                    raise ValueError(
                        f"Manifest glob matches no files on disk ({platform}): {entry}"
                    )
            else:
                if not (repo_root / entry).is_file():
                    raise ValueError(
                        f"Manifest entry missing on disk ({platform}): {entry}"
                    )
            all_targets.append(entry)

    workflow_text = workflow_path.read_text(encoding="utf-8")
    if re.search(r"^  pull_request:\s*(?:#.*)?$", workflow_text, re.MULTILINE):
        pr_paths = extract_workflow_pr_paths(workflow_path)
        required = set(all_targets) | {manifest_rel, workflow_rel}
        missing = sorted(required - pr_paths)
        if missing:
            raise ValueError(
                "Paths missing from mutants.yml on.pull_request.paths:\n"
                + "\n".join(missing)
            )
    return sections


def shard_targets(targets: list[str], index: int, total: int) -> list[str]:
    """Return a balanced contiguous shard slice for `index` of `total`."""
    if total <= 0:
        raise ValueError(f"Shard total must be positive, got {total}")
    if index < 0 or index >= total:
        raise ValueError(f"Shard index {index} out of range 0..{total - 1}")
    count_all = len(targets)
    base, rem = divmod(count_all, total)
    if index < rem:
        start = index * (base + 1)
        size = base + 1
    else:
        start = rem * (base + 1) + (index - rem) * base
        size = base
    return targets[start : start + size]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--repo-root",
        default=".",
        help="Repository root directory (default: current working directory)",
    )
    parser.add_argument(
        "--manifest",
        default=".github/mutants-targets.txt",
        help="Repo-relative path to mutants-targets.txt",
    )
    parser.add_argument(
        "--workflow",
        default=".github/workflows/mutants.yml",
        help="Repo-relative path to mutants.yml",
    )
    sub = parser.add_subparsers(dest="cmd", required=True)

    sub.add_parser("validate", help="Validate manifest entries and PR trigger paths")

    list_p = sub.add_parser("list", help="Print targets for one platform")
    list_p.add_argument("--platform", choices=VALID_PLATFORMS, required=True)

    shard_p = sub.add_parser("shard", help="Print balanced contiguous shard slice")
    shard_p.add_argument("--platform", choices=VALID_PLATFORMS, required=True)
    shard_p.add_argument("--index", type=int, required=True)
    shard_p.add_argument("--total", type=int, required=True)

    args = parser.parse_args(argv)
    repo_root = pathlib.Path(args.repo_root).resolve()

    try:
        if args.cmd == "validate":
            sections = validate_manifest(repo_root, args.manifest, args.workflow)
            print(
                f"OK: {len(sections['linux'])} linux and {len(sections['windows'])} windows "
                "manifest targets verified on disk and in PR trigger paths."
            )
            return 0
        sections = parse_manifest(repo_root / args.manifest)
        entries = sections[args.platform]
        if args.cmd == "shard":
            entries = shard_targets(entries, args.index, args.total)
        if entries:
            sys.stdout.write("\n".join(entries) + "\n")
        return 0
    except ValueError as err:
        sys.stderr.write(f"ERROR: {err}\n")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
