#!/usr/bin/env python3
"""Unit tests for .github/scripts/prune_caches.py."""

from __future__ import annotations

import json
import os
import pathlib
import subprocess
import sys
import unittest

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS_DIR))

import prune_caches  # noqa: E402

GIB = 1024 * 1024 * 1024


def _entry(cid: int, key: str, *, ref: str = "refs/heads/main", size: int = 100 * 1024 * 1024, ts: str = "2026-01-01T00:00:00Z") -> dict:
    return {"id": cid, "key": key, "ref": ref, "size_in_bytes": size, "last_accessed_at": ts, "created_at": ts}


class PruneCachesTests(unittest.TestCase):
    def test_parse_caches_json_semver_key_prefix(self) -> None:
        raw = json.dumps([_entry(1, "k1")]) + "\n" + json.dumps([_entry(2, "k2")])
        self.assertEqual([e["id"] for e in prune_caches.parse_caches_json(raw)], [1, 2])
        self.assertEqual(prune_caches.parse_caches_json(""), [])

        old_key = "v0-rust-rust-linux-dev-v1-ubuntu-24.04-1.99.0-" + "a" * 32
        new_key = "v0-rust-rust-linux-dev-v1-ubuntu-24.04-1.100.0-" + "b" * 32
        self.assertEqual(prune_caches.key_prefix(old_key), "v0-rust-rust-linux-dev-v1-ubuntu-24.04")
        self.assertEqual(prune_caches.key_prefix(old_key), prune_caches.key_prefix(new_key))

    def test_load_active_prefixes_matches_live_workflows(self) -> None:
        prefixes = prune_caches.load_active_prefixes()
        for expected in (
            "v0-rust-rust-linux-dev-v1-ubuntu-24.04",
            "v0-rust-rust-windows-dev-v1-windows-2025",
            "v0-rust-rust-desktop-release-v4-ubuntu-24.04",
            "v0-rust-rust-desktop-release-v4-windows-2025",
            "v0-rust-release-linux-glibc231-v4",
            "v0-rust-android-arm64-v4",
            "bistre-desktop-rust-bin-linux-v1-",
            "bistre-desktop-rust-bin-win-v1-",
            "bistre-lints-bin-v1-",
            "dart-analyzer-v2-",
            "gradle-v4-",
            "android-sdk-v3-",
            "linux-desktop-debs-v1-",
            "demo-ffmpeg-debs-v1-",
            "flutter-v2-",
            "flutter-pub-",
        ):
            self.assertIn(expected, prefixes)
        for retired in (
            "noto-arabic-font-ubuntu-24.04-v1",
            "setup-java-",
            "v0-rust-rust-fortress-v5-",
            "v0-rust-android-arm64-v3",
            "v0-rust-release-linux-glibc231-v3",
            "flutter-",
        ):
            self.assertNotIn(retired, prefixes)
        self.assertTrue(prune_caches.is_protected_cache("flutter-v2-linux-linux-stable-3.50.1"))
        self.assertTrue(prune_caches.is_protected_cache("gradle-v4-Linux-x64-abc"))
        self.assertTrue(prune_caches.is_protected_cache("bistre-lints-bin-v1-Linux-3.50.1"))
        self.assertTrue(prune_caches.is_protected_cache("linux-desktop-debs-v1-Linux-ubuntu-24.04"))

    def test_evicts_non_main_retired_superseded_caches(self) -> None:
        active = ("v0-rust-lint-v1", "flutter-v2-")
        caches = [
            _entry(1, "v0-rust-lint-v1-" + "a" * 16, ref="refs/pull/42/merge"),
            _entry(2, "flutter-linux-stable-3.50.1-" + "b" * 16),
            _entry(3, "v0-rust-lint-v1-1.99.0-" + "c" * 16, ts="2026-01-01T00:00:00Z"),
            _entry(4, "v0-rust-lint-v1-1.100.0-" + "d" * 16, ts="2026-01-02T00:00:00Z"),
            _entry(5, "flutter-v2-linux-linux-stable-3.50.1-" + "e" * 16, ts="2026-01-02T00:00:00Z"),
        ]
        plan = prune_caches.plan_prune(caches, active_prefixes=active)
        self.assertEqual(plan["delete_ids"], [1, 2, 3])
        self.assertEqual(plan["deleted_count"], 3)

    def test_trim_target_preserves_sdk_until_hard_cap(self) -> None:
        active = ("flutter-v2-", "android-sdk-v3-", "v0-rust-a", "v0-rust-b")
        caches = [
            _entry(10, "flutter-v2-linux-x64-" + "a" * 16, size=3 * GIB, ts="2026-01-01T00:00:00Z"),
            _entry(11, "android-sdk-v3-api36", size=3 * GIB, ts="2026-01-01T01:00:00Z"),
            _entry(12, "v0-rust-a-" + "b" * 16, size=2 * GIB, ts="2026-01-01T02:00:00Z"),
            _entry(13, "v0-rust-b-" + "c" * 16, size=2 * GIB, ts="2026-01-01T03:00:00Z"),
        ]
        plan = prune_caches.plan_prune(caches, active_prefixes=active, target_bytes=8 * GIB, hard_cap_bytes=9 * GIB)
        self.assertEqual(plan["delete_ids"], [12])
        self.assertEqual(plan["total_after"], 8 * GIB)

        hard_plan = prune_caches.plan_prune(caches[:2], active_prefixes=active, target_bytes=4 * GIB, hard_cap_bytes=5 * GIB)
        self.assertEqual(hard_plan["delete_ids"], [10])
        self.assertEqual(hard_plan["total_after"], 3 * GIB)

    def test_cli_stdin_entrypoint(self) -> None:
        payload = json.dumps([
            _entry(99, "flutter-v2-linux-" + "a" * 16, ref="refs/pull/9/merge"),
            _entry(100, "flutter-v2-linux-" + "b" * 16, ref="refs/heads/main"),
        ])
        proc = subprocess.run(
            [sys.executable, str(SCRIPTS_DIR / "prune_caches.py")],
            input=payload, env=dict(os.environ),
            capture_output=True, text=True, check=True,
        )
        out = json.loads(proc.stdout)
        self.assertEqual(out["delete_ids"], [99])
        self.assertEqual(out["deleted_count"], 1)


if __name__ == "__main__":
    unittest.main()
