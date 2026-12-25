#!/usr/bin/env python3
"""Lean GitHub Actions cache pruner for Bistre CI (stdlib only)."""

from __future__ import annotations

import json
import os
import re
import sys
from typing import Any, Sequence

TARGET_BYTES = int(9.0 * 1024**3)
HARD_CAP_BYTES = int(9.5 * 1024**3)
HASH_SUFFIX_RE = re.compile(r"(?:-[0-9a-f]{8}){2,}$|-[0-9a-f]{16,}$", re.IGNORECASE)
SDK_PREFIXES = ("flutter-linux-", "flutter-windows-", "flutter-macos-", "setup-java-", "android-sdk-")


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


def _evict(candidates: Sequence[dict[str, Any]], drop: set[int], total: int, limit: int) -> int:
    key_fn = lambda c: (str(c.get("last_accessed_at") or c.get("created_at") or ""), int(c["id"]))
    for entry in sorted(candidates, key=key_fn):
        if total <= limit:
            break
        drop.add(int(entry["id"]))
        total -= int(entry.get("size_in_bytes") or 0)
    return total


def plan_prune(
    caches: Sequence[dict[str, Any]], *, target_bytes: int = TARGET_BYTES, hard_cap_bytes: int = HARD_CAP_BYTES
) -> dict[str, Any]:
    valid = [c for c in caches if c.get("id") is not None]
    total_before = sum(int(c.get("size_in_bytes") or 0) for c in valid)
    drop: set[int] = set()
    groups: dict[tuple[str, str], list[dict[str, Any]]] = {}
    for c in valid:
        prefix = key_prefix(str(c.get("key") or ""))
        if prefix:
            groups.setdefault((str(c.get("ref") or ""), prefix), []).append(c)
    for group in groups.values():
        group.sort(key=lambda c: (str(c.get("created_at") or ""), int(c["id"])), reverse=True)
        drop.update(int(stale["id"]) for stale in group[1:])
    kept = [c for c in valid if int(c["id"]) not in drop]
    total_after = sum(int(c.get("size_in_bytes") or 0) for c in kept)
    if total_after > target_bytes:
        non_sdk = [c for c in kept if not is_protected_sdk(str(c.get("key") or ""))]
        total_after = _evict(non_sdk, drop, total_after, target_bytes)
    if total_after > hard_cap_bytes:
        sdk = [c for c in kept if int(c["id"]) not in drop]
        total_after = _evict(sdk, drop, total_after, hard_cap_bytes)
    return {"delete_ids": sorted(drop), "total_before": total_before, "total_after": total_after, "deleted_count": len(drop)}


def main() -> int:
    raw = os.environ.get("CACHES_JSON") or ("" if sys.stdin.isatty() else sys.stdin.read())
    print(json.dumps(plan_prune(parse_caches_json(raw or "[]"))))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
