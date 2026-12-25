#!/usr/bin/env python3
"""Plan GitHub Actions cache pruning for Bistre CI (stdlib only)."""

from __future__ import annotations

import json
import os
import re
from datetime import datetime, timedelta, timezone
from typing import Any, Sequence

CAP_BYTES = int(7.5 * 1024 * 1024 * 1024)
PR_MAX_AGE_DAYS = 3

RUST_CACHE_RE = re.compile(r"^(v\d+-rust-.+?)-[0-9a-f]{8}-[0-9a-f]{8}$")
GRADLE_CACHE_RE = re.compile(r"^(setup-java-[^-]+-[^-]+-gradle)-")
FLUTTER_PUB_CACHE_RE = re.compile(r"^(flutter-pub-[^-]+)-")
FLUTTER_SDK_CACHE_RE = re.compile(
    r"^(flutter-(?:linux|windows|macos)-[^-]+)-",
    re.IGNORECASE,
)
ANDROID_SDK_CACHE_RE = re.compile(r"^(android-sdk-v\d+-[^-]+)-")
BISTRE_LINT_AST_CACHE_RE = re.compile(r"^(bistre-lint-ast-bin-v\d+-[^-]+)-")
BISTRE_GUARD_CACHE_RE = re.compile(r"^(bistre-guard-bin-v\d+-[^-]+)-")
BISTRE_DESKTOP_RUST_CACHE_RE = re.compile(r"^(bistre-desktop-rust-bin-v\d+-[^-]+)-")
DART_ANALYZER_CACHE_RE = re.compile(r"^(dart-analyzer-v\d+-[^-]+)-")
CI_SECURITY_TOOLS_CACHE_RE = re.compile(r"^(ci-security-tools-v\d+-[^-]+)-")
MOLD_DEBS_CACHE_RE = re.compile(r"^(mold-debs-v\d+-[^-]+)-")

PROTECTED_SMALL_CACHE_PREFIXES = (
    "bistre-guard-bin-",
    "bistre-lint-ast-bin-",
    "bistre-desktop-rust-bin-",
    "dart-analyzer-",
    "flutter-pub-",
    "noto-arabic-font",
    "ci-security-tools-",
    "mold-debs-",
)


def parse_caches_json(raw: str) -> list[dict[str, Any]]:
    """Parse newline-delimited JSON cache arrays from `gh api --paginate`."""
    caches: list[dict[str, Any]] = []
    for line in raw.strip().splitlines():
        line = line.strip()
        if not line:
            continue
        chunk = json.loads(line)
        if isinstance(chunk, list):
            caches.extend(chunk)
    return caches


def family_for(key: str) -> str:
    """Return the deduplication family for a cache key, or empty string if unclassified."""
    m = RUST_CACHE_RE.match(key)
    if m:
        return re.sub(r"-v\d+", "", m.group(1))
    m = GRADLE_CACHE_RE.match(key)
    if m:
        return m.group(1)
    m = FLUTTER_PUB_CACHE_RE.match(key)
    if m:
        return m.group(1)
    m = FLUTTER_SDK_CACHE_RE.match(key)
    if m:
        return m.group(1).lower()
    m = ANDROID_SDK_CACHE_RE.match(key)
    if m:
        return m.group(1)
    for regex in (
        BISTRE_LINT_AST_CACHE_RE,
        BISTRE_GUARD_CACHE_RE,
        BISTRE_DESKTOP_RUST_CACHE_RE,
        DART_ANALYZER_CACHE_RE,
        CI_SECURITY_TOOLS_CACHE_RE,
        MOLD_DEBS_CACHE_RE,
    ):
        m = regex.match(key)
        if m:
            return re.sub(r"-v\d+", "", m.group(1))
    if key.startswith("noto-arabic-font-"):
        return "noto-arabic-font"
    return ""


def is_protected_small_cache(key: str) -> bool:
    """Return True for small tool, binary, and analyzer caches kept until last resort."""
    fam = family_for(key)
    return bool(fam) and fam.startswith(PROTECTED_SMALL_CACHE_PREFIXES)


def _eviction_sort_key(entry: dict[str, Any]) -> tuple[str, int]:
    ts = entry.get("last_accessed_at") or entry.get("created_at", "")
    return (str(ts), int(entry.get("id", 0)))


def _evict_candidates(
    candidates: list[dict[str, Any]],
    to_delete: dict[int, dict[str, Any]],
    total_after: int,
    cap_bytes: int,
) -> int:
    for entry in sorted(candidates, key=_eviction_sort_key):
        if total_after <= cap_bytes:
            break
        cid = entry["id"]
        to_delete[cid] = entry
        total_after -= int(entry.get("size_in_bytes", 0))
    return total_after


def plan_prune(
    caches: Sequence[dict[str, Any]],
    *,
    now: datetime | None = None,
    cap_bytes: int = CAP_BYTES,
    pr_max_age_days: int = PR_MAX_AGE_DAYS,
) -> dict[str, Any]:
    """Compute cache entries to delete via PR TTL, per-family dedup, and priority-tiered cap eviction."""
    total_before = sum(int(c.get("size_in_bytes", 0)) for c in caches)
    current_time = now if now is not None else datetime.now(timezone.utc)
    pr_cutoff = current_time - timedelta(days=pr_max_age_days)

    to_delete: dict[int, dict[str, Any]] = {}
    by_family: dict[tuple[str, str], list[dict[str, Any]]] = {}

    for entry in caches:
        cid = entry.get("id")
        if cid is None:
            continue
        key = entry.get("key", "")
        ref = entry.get("ref", "")
        if ref.startswith("refs/pull/"):
            created_raw = entry.get("created_at", "1970-01-01T00:00:00Z")
            created = datetime.fromisoformat(created_raw.replace("Z", "+00:00"))
            if created < pr_cutoff:
                to_delete[cid] = entry
            continue
        fam = family_for(key)
        if fam:
            by_family.setdefault((ref, fam), []).append(entry)

    for group in by_family.values():
        group.sort(
            key=lambda c: (str(c.get("created_at", "")), int(c.get("id", 0))),
            reverse=True,
        )
        for stale in group[1:]:
            to_delete[stale["id"]] = stale

    # Drop the large Cargo build cache for bistre-lint-ast on main once the prebuilt binary is cached.
    kept_pre = [c for c in caches if c.get("id") not in to_delete]
    has_main_ast_bin = any(
        c.get("ref", "") == "refs/heads/main"
        and family_for(c.get("key", "")).startswith("bistre-lint-ast-bin-")
        for c in kept_pre
    )
    if has_main_ast_bin:
        for entry in kept_pre:
            if entry.get("ref", "") == "refs/heads/main" and family_for(entry.get("key", "")).startswith(
                "v0-rust-rust-ast-lint"
            ):
                to_delete[entry["id"]] = entry

    kept = [c for c in caches if c.get("id") not in to_delete]
    total_after = sum(int(c.get("size_in_bytes", 0)) for c in kept)

    if total_after > cap_bytes:
        non_main_kept = [c for c in kept if c.get("ref", "") != "refs/heads/main"]
        total_after = _evict_candidates(non_main_kept, to_delete, total_after, cap_bytes)

    if total_after > cap_bytes:
        main_large = [
            c
            for c in kept
            if c.get("ref", "") == "refs/heads/main" and not is_protected_small_cache(c.get("key", ""))
        ]
        total_after = _evict_candidates(main_large, to_delete, total_after, cap_bytes)

    if total_after > cap_bytes:
        main_protected = [
            c
            for c in kept
            if c.get("ref", "") == "refs/heads/main" and is_protected_small_cache(c.get("key", ""))
        ]
        total_after = _evict_candidates(main_protected, to_delete, total_after, cap_bytes)

    return {
        "delete_ids": sorted(to_delete.keys()),
        "total_before": total_before,
        "total_after": total_after,
        "deleted_count": len(to_delete),
    }


def main() -> int:
    caches = parse_caches_json(os.environ.get("CACHES_JSON", "[]"))
    plan = plan_prune(caches)
    print(json.dumps(plan))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
