#!/usr/bin/env python3
"""Sync Rust workspace source mtimes against the cached Cargo target manifest.

Git checkout sets every file's mtime to "now", which invalidates Cargo's
workspace-crate fingerprints even when Swatinem/rust-cache restored `target/`
with `cache-workspace-crates: true`. This script stores `{rel_path: [sha256,
mtime_ns]}` inside `target/.bistre-crate-mtime.json`. On subsequent runs,
files whose SHA-256 matches the cached entry have their `mtime_ns` restored so
Cargo skips recompiling unchanged crates; modified or new files keep their
fresh checkout mtime so Cargo recompiles only affected crates.
"""

from __future__ import annotations

import hashlib
import json
import os
import pathlib
import sys

STATE_REL = pathlib.Path("target/.bistre-crate-mtime.json")
ROOT_FILES = ("Cargo.toml", "Cargo.lock", ".cargo/config.toml")
SCAN_DIRS = ("crates", "l10n/catalog")
SKIP_DIRS = {"target", ".git", "node_modules"}


def iter_tracked_files(root: pathlib.Path) -> list[pathlib.Path]:
    files: list[pathlib.Path] = []
    for rel in ROOT_FILES:
        candidate = root / rel
        if candidate.is_file():
            files.append(candidate)
    for rel_dir in SCAN_DIRS:
        base = root / rel_dir
        if not base.is_dir():
            continue
        for dirpath, dirnames, filenames in os.walk(base):
            dirnames[:] = sorted(
                d for d in dirnames if d not in SKIP_DIRS and not d.startswith(".")
            )
            for name in sorted(filenames):
                files.append(pathlib.Path(dirpath) / name)
    files.sort()
    return files


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def load_state(state_path: pathlib.Path) -> dict[str, list[object]]:
    if not state_path.is_file():
        return {}
    try:
        raw = json.loads(state_path.read_text(encoding="utf-8"))
        if isinstance(raw, dict):
            return raw
        print(
            f"sync-crate-mtime: ignoring non-object manifest at {state_path}",
            file=sys.stderr,
        )
    except (OSError, ValueError) as exc:
        print(
            f"sync-crate-mtime: rebuilding unreadable manifest ({exc})",
            file=sys.stderr,
        )
    return {}


def main() -> int:
    root = pathlib.Path.cwd()
    state_path = root / STATE_REL
    prev = load_state(state_path)
    next_state: dict[str, list[object]] = {}
    restored = 0
    updated = 0

    for path in iter_tracked_files(root):
        rel = path.relative_to(root).as_posix()
        digest = sha256_file(path)
        entry = prev.get(rel)
        if (
            isinstance(entry, list)
            and len(entry) == 2
            and entry[0] == digest
            and isinstance(entry[1], int)
        ):
            saved_ns = entry[1]
            os.utime(path, ns=(saved_ns, saved_ns))
            next_state[rel] = [digest, saved_ns]
            restored += 1
        else:
            cur_ns = path.stat().st_mtime_ns
            next_state[rel] = [digest, cur_ns]
            updated += 1

    state_path.parent.mkdir(parents=True, exist_ok=True)
    state_path.write_text(
        json.dumps(next_state, separators=(",", ":"), sort_keys=True),
        encoding="utf-8",
    )
    print(
        f"sync-crate-mtime: restored={restored} updated={updated} total={len(next_state)}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
