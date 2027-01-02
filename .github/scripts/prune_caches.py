#!/usr/bin/env python3
"""Lean GitHub Actions cache pruner for Bistre CI (stdlib only)."""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from pathlib import Path
from typing import Any, Sequence

import gh_api

TARGET_BYTES = int(8.6 * 1024**3)
HARD_CAP_BYTES = int(9.5 * 1024**3)
MAIN_REF = "refs/heads/main"
REPO_RE = re.compile(r"^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$")
HASH_SUFFIX_RE = re.compile(
    r"(?:-\d+\.\d+\.\d+)?(?:(?:-[0-9a-f]{8}){2,}|-[0-9a-f]{16,})$",
    re.IGNORECASE,
)
SDK_PREFIXES = ("flutter-v5-", "flutter-pub-", "gradle-v4-", "android-sdk-")
TOOL_PREFIXES = (
    "mold-valgrind-debs-v1-",
    "mold-debs-v1-",
    "linux-desktop-debs-v1-",
    "release-linux-glibc231-debs-v1-",
    "demo-ffmpeg-debs-v1-",
    "bistre-tool-bin-v1-",
    "bistre-tool-win-bin-v1-",
    "bistre-ffi-bin-",
    "bistre-daemon-bin-",
    "bistre-desktop-rust-bin-",
    "bistre-lints-bin-v1-",
    "mingw-debs-v1-",
    "ci-security-tools-v1-",
)
PROTECTED_PREFIXES = SDK_PREFIXES + TOOL_PREFIXES
DEFAULT_WORKFLOWS_DIR = Path(__file__).resolve().parent.parent / "workflows"
DEFAULT_ACTIONS_DIR = Path(__file__).resolve().parent.parent / "actions"
_KEY_LINE_RE = re.compile(r"^\s*(?:(?:pub-)?cache-)?key:\s*(.+?)\s*$")
_RUST_KEY_LINE_RE = re.compile(r"^\s*(?:cache-)?shared-key:\s*(.+?)\s*$")
_FLUTTER_ACTION_RE = re.compile(r"(?:subosito/flutter-action|\./\.github/actions/setup-flutter)\b")


def _static_key_prefix(raw_value: str) -> str:
    cleaned = re.sub(r"\s+#.*$", "", raw_value).strip().strip("'\"")
    cleaned = cleaned.split("${{", 1)[0].split(":", 1)[0].strip().lower()
    return cleaned


def _iter_yaml_sources(workflows_dir: Path, actions_dir: Path | None) -> list[Path]:
    files: list[Path] = []
    if workflows_dir.is_dir():
        files.extend(
            sorted(
                p for p in workflows_dir.iterdir()
                if p.is_file() and p.suffix in (".yml", ".yaml")
            )
        )
    resolved_actions = actions_dir
    if resolved_actions is None:
        candidate = workflows_dir.parent / "actions"
        if candidate.is_dir():
            resolved_actions = candidate
    if resolved_actions is not None and resolved_actions.is_dir():
        for action_dir in sorted(p for p in resolved_actions.iterdir() if p.is_dir()):
            for name in ("action.yml", "action.yaml"):
                action_file = action_dir / name
                if action_file.is_file():
                    files.append(action_file)
                    break
    return files


def load_active_prefixes(
    workflows_dir: Path = DEFAULT_WORKFLOWS_DIR,
    actions_dir: Path | None = None,
) -> tuple[str, ...]:
    yaml_files = _iter_yaml_sources(workflows_dir, actions_dir)
    if not yaml_files:
        return ()
    prefixes: set[str] = set()
    for wf in yaml_files:
        text = wf.read_text(encoding="utf-8")
        if _FLUTTER_ACTION_RE.search(text):
            prefixes.add("flutter-v5-")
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


def apply_prune(repo: str, *, retry_delay: float = 5.0) -> tuple[int, dict[str, Any]]:
    if not REPO_RE.fullmatch(repo):
        raise SystemExit(f"ERROR: invalid repository slug '{repo}'")
    _, raw, _ = gh_api.gh_retry(
        ["api", f"repos/{repo}/actions/caches?per_page=100", "--paginate", "--jq", ".actions_caches"],
        retry_delay=retry_delay,
    )
    plan = plan_prune(parse_caches_json(raw))
    deleted = 0
    for cid in plan["delete_ids"]:
        rc, _, err = gh_api.gh_retry(
            ["api", "-X", "DELETE", f"repos/{repo}/actions/caches/{cid}"],
            check=False,
            retry_delay=retry_delay,
        )
        if rc == 0:
            deleted += 1
        elif "404" not in err:
            sys.stderr.write(f"::warning::Failed to delete cache {cid}: {err.strip()}\n")
    return deleted, plan


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Prune superseded and excess GitHub Actions caches.")
    parser.add_argument("--apply", action="store_true", help="Fetch caches via gh api and delete planned IDs.")
    parser.add_argument("--repo", default=os.environ.get("REPO", ""), help="owner/repo slug for --apply.")
    args = parser.parse_args(list(argv) if argv is not None else None)
    if args.apply:
        delay = float(os.environ.get("PRUNE_CACHES_RETRY_DELAY_SECONDS", "5.0"))
        deleted, plan = apply_prune(args.repo, retry_delay=delay)
        print(f"Pruned {deleted} cache entries: {json.dumps(plan)}")
        return 0
    raw = os.environ.get("CACHES_JSON") or ("" if sys.stdin.isatty() else sys.stdin.read())
    print(json.dumps(plan_prune(parse_caches_json(raw or "[]"))))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
