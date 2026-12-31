#!/usr/bin/env python3
"""Lean GitHub Actions cache pruner for Bistre CI (stdlib only)."""

from __future__ import annotations

import json
import os
import re
import sys
from pathlib import Path
from typing import Any, Sequence

TARGET_BYTES = int(8.6 * 1024**3)
HARD_CAP_BYTES = int(9.5 * 1024**3)
MAIN_REF = "refs/heads/main"
HASH_SUFFIX_RE = re.compile(
    r"(?:-\d+\.\d+\.\d+)?(?:(?:-[0-9a-f]{8}){2,}|-[0-9a-f]{16,})$",
    re.IGNORECASE,
)
SDK_PREFIXES = ("flutter-v2-", "flutter-pub-", "gradle-v4-", "android-sdk-")
TOOL_PREFIXES = (
    "mold-valgrind-debs-v1-",
    "mold-debs-v1-",
    "linux-desktop-debs-v1-",
    "release-linux-glibc231-debs-v1-",
    "demo-ffmpeg-debs-v1-",
    "bistre-tool-bin-v1-",
    "bistre-tool-win-bin-v1-",
    "bistre-lints-bin-v1-",
    "mingw-debs-v1-",
    "ci-security-tools-v1-",
)
PROTECTED_PREFIXES = SDK_PREFIXES + TOOL_PREFIXES
DEFAULT_WORKFLOWS_DIR = Path(__file__).resolve().parent.parent / "workflows"
_KEY_LINE_RE = re.compile(r"^\s*(?:cache-)?key:\s*(.+?)\s*$")
_RUST_KEY_LINE_RE = re.compile(r"^\s*(?:cache-)?shared-key:\s*(.+?)\s*$")
_FLUTTER_ACTION_RE = re.compile(r"(?:subosito/flutter-action|\./\.github/actions/setup-flutter)\b")


def _static_key_prefix(raw_value: str) -> str:
    cleaned = re.sub(r"\s+#.*$", "", raw_value).strip().strip("'\"")
    cleaned = cleaned.split("${{", 1)[0].split(":", 1)[0].strip().lower()
    return cleaned


def load_active_prefixes(workflows_dir: Path = DEFAULT_WORKFLOWS_DIR) -> tuple[str, ...]:
    if not workflows_dir.is_dir():
        return ()
    prefixes: set[str] = set()
    workflow_files = sorted(
        p for p in workflows_dir.iterdir() if p.is_file() and p.suffix in (".yml", ".yaml")
    )
    for wf in workflow_files:
        text = wf.read_text(encoding="utf-8")
        if _FLUTTER_ACTION_RE.search(text):
            prefixes.add("flutter-v2-")
            prefixes.add("flutter-pub-")
        for line in text.splitlines():
            if line.lstrip().startswith("#"):
                continue
            key_match = _KEY_LINE_RE.match(line)
            if key_match:
                prefix = _static_key_prefix(key_match.group(1))
                if prefix:
                    prefixes.add(prefix)
                continue
            rust_match = _RUST_KEY_LINE_RE.match(line)
            if rust_match:
                prefix = _static_key_prefix(rust_match.group(1))
                if prefix:
                    prefixes.add(f"v0-rust-{prefix}")
    return tuple(sorted(prefixes))


def is_active_key(key: str, active_prefixes: Sequence[str]) -> bool:
    key_lower = key.lower()
    for prefix in active_prefixes:
        if prefix.endswith("-"):
            if key_lower.startswith(prefix):
                return True
        elif key_lower == prefix or key_lower.startswith(f"{prefix}-"):
            return True
    return False


def parse_caches_json(raw: str) -> list[dict[str, Any]]:
    caches: list[dict[str, Any]] = []
    for line in (s.strip() for s in raw.splitlines() if s.strip()):
        chunk = json.loads(line)
        if isinstance(chunk, list):
            caches.extend(chunk)
        elif isinstance(chunk, dict) and isinstance(chunk.get("actions_caches"), list):
            caches.extend(chunk["actions_caches"])
    return caches


def key_prefix(key: str) -> str:
    return HASH_SUFFIX_RE.sub("", key)


def is_protected_sdk(key: str) -> bool:
    return key.lower().startswith(SDK_PREFIXES)


def is_protected_cache(key: str) -> bool:
    return key.lower().startswith(PROTECTED_PREFIXES)


def _evict(candidates: Sequence[dict[str, Any]], drop: set[int], total: int, limit: int) -> int:
    key_fn = lambda c: (str(c.get("last_accessed_at") or c.get("created_at") or ""), int(c["id"]))
    for entry in sorted(candidates, key=key_fn):
        if total <= limit:
            break
        drop.add(int(entry["id"]))
        total -= int(entry.get("size_in_bytes") or 0)
    return total


def plan_prune(
    caches: Sequence[dict[str, Any]],
    *,
    target_bytes: int = TARGET_BYTES,
    hard_cap_bytes: int = HARD_CAP_BYTES,
    active_prefixes: Sequence[str] | None = None,
) -> dict[str, Any]:
    valid = [c for c in caches if c.get("id") is not None]
    total_before = sum(int(c.get("size_in_bytes") or 0) for c in valid)
    allowlist = load_active_prefixes() if active_prefixes is None else tuple(p.lower() for p in active_prefixes if p)
    drop: set[int] = set()
    groups: dict[tuple[str, str], list[dict[str, Any]]] = {}
    for c in valid:
        cid = int(c["id"])
        key = str(c.get("key") or "")
        ref = str(c.get("ref") or "")
        if allowlist and not is_active_key(key, allowlist):
            drop.add(cid)
            continue
        if ref != MAIN_REF:
            drop.add(cid)
            continue
        prefix = key_prefix(key)
        if prefix:
            groups.setdefault((ref, prefix), []).append(c)
    for group in groups.values():
        group.sort(key=lambda c: (str(c.get("created_at") or ""), int(c["id"])), reverse=True)
        drop.update(int(stale["id"]) for stale in group[1:])
    kept = [c for c in valid if int(c["id"]) not in drop]
    total_after = sum(int(c.get("size_in_bytes") or 0) for c in kept)
    if total_after > target_bytes:
        evictable = [c for c in kept if not is_protected_cache(str(c.get("key") or ""))]
        total_after = _evict(evictable, drop, total_after, target_bytes)
    if total_after > hard_cap_bytes:
        protected = [c for c in kept if int(c["id"]) not in drop]
        total_after = _evict(protected, drop, total_after, hard_cap_bytes)
    return {"delete_ids": sorted(drop), "total_before": total_before, "total_after": total_after, "deleted_count": len(drop)}


def main() -> int:
    raw = os.environ.get("CACHES_JSON") or ("" if sys.stdin.isatty() else sys.stdin.read())
    print(json.dumps(plan_prune(parse_caches_json(raw or "[]"))))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
