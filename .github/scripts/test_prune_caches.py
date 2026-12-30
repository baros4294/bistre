#!/usr/bin/env python3
"""Deterministic unit tests for .github/scripts/prune_caches.py."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import unittest
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import prune_caches  # noqa: E402

MIB = 1024**2
GIB = 1024**3


def make_cache(
    cid: int,
    key: str,
    size_bytes: int,
    *,
    created_at: str = "2026-12-25T10:00:00Z",
    last_accessed_at: str | None = None,
    ref: str = "refs/heads/main",
) -> dict[str, object]:
    return {
        "id": cid,
        "key": key,
        "ref": ref,
        "size_in_bytes": size_bytes,
        "created_at": created_at,
        "last_accessed_at": last_accessed_at or created_at,
    }


class TestPruneCaches(unittest.TestCase):
    def test_parse_paginated_json_variants(self) -> None:
        raw = "\n".join(
            [
                json.dumps([make_cache(1, "k1", 10)]),
                json.dumps([make_cache(2, "k2", 20)]),
                json.dumps({"actions_caches": [make_cache(3, "k3", 30)]}),
            ]
        )
        parsed = prune_caches.parse_caches_json(raw)
        self.assertEqual([c["id"] for c in parsed], [1, 2, 3])
        self.assertEqual(prune_caches.parse_caches_json(""), [])

    def test_key_prefix_strips_lock_hashes(self) -> None:
        self.assertEqual(
            prune_caches.key_prefix("v0-rust-rust-fortress-v5-ubuntu-24.04-deadbeef-12345678"),
            "v0-rust-rust-fortress-v5-ubuntu-24.04",
        )
        self.assertEqual(
            prune_caches.key_prefix(
                "bistre-tool-bin-v1-Linux-1.100.1-" + "a" * 64
            ),
            "bistre-tool-bin-v1-Linux-1.100.1",
        )
        self.assertEqual(
            prune_caches.key_prefix(
                "android-sdk-v3-Linux-api36-bt36.1.0-ndk30.0.14904198"
            ),
            "android-sdk-v3-Linux-api36-bt36.1.0-ndk30.0.14904198",
        )

    def test_dedup_keeps_newest_and_deletes_stale_generations(self) -> None:
        caches = [
            make_cache(
                10,
                "v0-rust-rust-fortress-v5-ubuntu-24.04-11111111-22222222",
                900 * MIB,
                created_at="2026-12-23T00:00:00Z",
            ),
            make_cache(
                11,
                "v0-rust-rust-fortress-v5-ubuntu-24.04-33333333-44444444",
                920 * MIB,
                created_at="2026-12-25T00:00:00Z",
            ),
            make_cache(
                12,
                "v0-rust-rust-lint-linux-v1-ubuntu-24.04-aaaa1111-bbbb2222",
                250 * MIB,
                created_at="2026-12-24T00:00:00Z",
            ),
            make_cache(
                13,
                "v0-rust-rust-lint-linux-v1-ubuntu-24.04-cccc3333-dddd4444",
                260 * MIB,
                created_at="2026-12-25T01:00:00Z",
            ),
        ]
        plan = prune_caches.plan_prune(caches)
        self.assertEqual(plan["delete_ids"], [10, 12])
        self.assertEqual(plan["deleted_count"], 2)
        self.assertEqual(plan["total_after"], (920 + 260) * MIB)

    def test_target_trimming_evicts_oldest_non_protected_and_keeps_sdk(self) -> None:
        caches = [
            make_cache(
                1,
                "flutter-Windows-x64-stable-3.41.4-" + "1" * 40,
                1779 * MIB,
                last_accessed_at="2026-12-20T00:00:00Z",
            ),
            make_cache(
                2,
                "flutter-Linux-x64-stable-3.41.4-" + "2" * 40,
                1596 * MIB,
                last_accessed_at="2026-12-20T01:00:00Z",
            ),
            make_cache(
                3,
                "setup-java-Linux-x64-gradle-v3-" + "3" * 64,
                1298 * MIB,
                last_accessed_at="2026-12-20T02:00:00Z",
            ),
            make_cache(
                4,
                "android-sdk-v3-Linux-api36-bt36.1.0-ndk30.0.14904198",
                780 * MIB,
                last_accessed_at="2026-12-20T03:00:00Z",
            ),
            make_cache(
                5,
                "v0-rust-rust-ffi-v1-ubuntu-24.04-aaaaaaaa-bbbbbbbb",
                2000 * MIB,
                last_accessed_at="2026-12-21T00:00:00Z",
            ),
            make_cache(
                6,
                "v0-rust-rust-fortress-v5-ubuntu-24.04-cccccccc-dddddddd",
                2000 * MIB,
                last_accessed_at="2026-12-25T00:00:00Z",
            ),
        ]
        # Total is 9453 MiB (~9.23 GiB) > 9.0 GiB target.
        # Protected SDK caches (ids 1..4) have older last_accessed_at, but non-protected id 5 must be evicted first.
        plan = prune_caches.plan_prune(caches)
        self.assertEqual(plan["delete_ids"], [5])
        self.assertLessEqual(plan["total_after"], prune_caches.TARGET_BYTES)

    def test_hard_cap_evicts_oldest_protected_sdk_only_as_last_resort(self) -> None:
        caches = [
            make_cache(
                1,
                "flutter-Windows-x64-stable-3.41.4-" + "1" * 40,
                3 * GIB,
                last_accessed_at="2026-12-20T00:00:00Z",
            ),
            make_cache(
                2,
                "flutter-Linux-x64-stable-3.41.4-" + "2" * 40,
                3 * GIB,
                last_accessed_at="2026-12-21T00:00:00Z",
            ),
            make_cache(
                3,
                "setup-java-Linux-x64-gradle-v3-" + "3" * 64,
                4 * GIB,
                last_accessed_at="2026-12-22T00:00:00Z",
            ),
            make_cache(
                4,
                "v0-rust-rust-lint-linux-v1-ubuntu-24.04-11111111-22222222",
                200 * MIB,
                last_accessed_at="2026-12-25T00:00:00Z",
            ),
        ]
        # Even after deleting non-protected id 4, SDK caches total 10.0 GiB > 9.5 GiB hard cap.
        # Oldest SDK cache (id 1) must be evicted to drop total to 7.0 GiB <= 9.5 GiB.
        plan = prune_caches.plan_prune(caches)
        self.assertEqual(plan["delete_ids"], [1, 4])
        self.assertLessEqual(plan["total_after"], prune_caches.HARD_CAP_BYTES)

    def test_sdk_protected_between_target_and_hard_cap(self) -> None:
        caches = [
            make_cache(
                1,
                "flutter-Windows-x64-stable-3.41.4-" + "1" * 40,
                5 * GIB,
                last_accessed_at="2026-12-20T00:00:00Z",
            ),
            make_cache(
                2,
                "flutter-Linux-x64-stable-3.41.4-" + "2" * 40,
                int(4.2 * GIB),
                last_accessed_at="2026-12-21T00:00:00Z",
            ),
        ]
        # Total is 9.2 GiB (> 9.0 GiB target, <= 9.5 GiB hard cap): SDK caches stay protected.
        plan = prune_caches.plan_prune(caches)
        self.assertEqual(plan["delete_ids"], [])
        self.assertLessEqual(plan["total_after"], prune_caches.HARD_CAP_BYTES)

    def test_cli_entrypoint_outputs_plan_json(self) -> None:
        payload = json.dumps(
            [
                make_cache(
                    21,
                    "v0-rust-rust-fortress-v5-ubuntu-24.04-11111111-22222222",
                    100 * MIB,
                    created_at="2026-12-24T00:00:00Z",
                ),
                make_cache(
                    22,
                    "v0-rust-rust-fortress-v5-ubuntu-24.04-33333333-44444444",
                    100 * MIB,
                    created_at="2026-12-25T00:00:00Z",
                ),
            ]
        )
        env = dict(os.environ, CACHES_JSON=payload)
        proc = subprocess.run(
            [sys.executable, str(SCRIPT_DIR / "prune_caches.py")],
            env=env,
            capture_output=True,
            text=True,
            check=True,
        )
        result = json.loads(proc.stdout)
        self.assertEqual(result["delete_ids"], [21])
        self.assertEqual(result["deleted_count"], 1)

        stdin_env = {k: v for k, v in os.environ.items() if k != "CACHES_JSON"}
        proc_stdin = subprocess.run(
            [sys.executable, str(SCRIPT_DIR / "prune_caches.py")],
            input=payload,
            env=stdin_env,
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertEqual(json.loads(proc_stdin.stdout)["delete_ids"], [21])

    def test_load_active_prefixes_derives_workflow_allowlist(self) -> None:
        prefixes = prune_caches.load_active_prefixes()
        for expected in (
            "v0-rust-rust-fortress-v5-",
            "v0-rust-rust-lint-linux-v1-ubuntu-24.04",
            "v0-rust-rust-lint-win-cross-v1-ubuntu-24.04",
            "v0-rust-rust-lint-android-v1-ubuntu-24.04",
            "v0-rust-rust-lint-windows-v1-windows-2025",
            "v0-rust-rust-callgrind-v1-ubuntu-24.04",
            "v0-rust-rust-desktop-release-v3-",
            "v0-rust-release-linux-glibc231-v3",
            "v0-rust-android-x64-v2",
            "bistre-ffi-android-x64-v1-",
            "bistre-tool-bin-v1-",
            "bistre-tool-win-bin-v1-",
            "bistre-ffi-debug-v2-",
            "mingw-debs-v1-",
            "coloredbox-floor-apk-v1-",
            "mold-valgrind-debs-v1-",
            "bistre-desktop-rust-bin-v4-",
            "flutter-",
            "setup-java-",
            "android-sdk-v3-",
        ):
            self.assertIn(expected, prefixes)
        for active_lint_key in (
            "v0-rust-rust-lint-linux-v1-ubuntu-24.04-deadbeef-12345678",
            "v0-rust-rust-lint-win-cross-v1-ubuntu-24.04-deadbeef-12345678",
            "v0-rust-rust-lint-android-v1-ubuntu-24.04-deadbeef-12345678",
            "v0-rust-rust-lint-windows-v1-windows-2025-deadbeef-12345678",
        ):
            self.assertTrue(prune_caches.is_active_key(active_lint_key, prefixes), active_lint_key)
        self.assertFalse(
            prune_caches.is_active_key(
                "v0-rust-rust-lint-v3-ubuntu-24.04-aaaaaaaa-bbbbbbbb", prefixes
            )
        )
        self.assertTrue(
            prune_caches.is_active_key(
                "v0-rust-rust-callgrind-v1-ubuntu-24.04-deadbeef-12345678", prefixes
            )
        )
        self.assertTrue(
            prune_caches.is_active_key(
                "mingw-debs-v1-Linux-ubuntu-24.04", prefixes
            )
        )
        self.assertTrue(
            prune_caches.is_active_key(
                "mold-valgrind-debs-v1-Linux-ubuntu-24.04", prefixes
            )
        )
        self.assertTrue(
            prune_caches.is_active_key(
                "bistre-ffi-debug-v2-Linux-1.100.1-" + "a" * 64, prefixes
            )
        )
        self.assertFalse(
            prune_caches.is_active_key(
                "bistre-ffi-debug-v1-Linux-1.100.1-" + "a" * 64, prefixes
            )
        )
        self.assertFalse(
            prune_caches.is_active_key(
                "v0-rust-rust-lint-v2-ubuntu-24.04-aaaaaaaa-bbbbbbbb", prefixes
            )
        )
        self.assertFalse(
            prune_caches.is_active_key(
                "v0-rust-rust-ffi-v1-ubuntu-24.04-aaaaaaaa-bbbbbbbb", prefixes
            )
        )
        self.assertFalse(
            prune_caches.is_active_key(
                "v0-rust-rust-fortress-v4-ubuntu-24.04-aaaaaaaa-bbbbbbbb", prefixes
            )
        )
        self.assertFalse(
            prune_caches.is_active_key(
                "v0-rust-flutter-desktop-v5-windows-2025-cccccccc-dddddddd", prefixes
            )
        )

    def test_retired_prefixes_evicted_even_below_target(self) -> None:
        caches = [
            make_cache(
                101,
                "v0-rust-rust-fortress-v5-windows-2025-11111111-22222222",
                800 * MIB,
                created_at="2026-12-20T00:00:00Z",
            ),
            make_cache(
                102,
                "v0-rust-rust-ffi-v1-ubuntu-24.04-aaaaaaaa-bbbbbbbb",
                697 * MIB,
                created_at="2026-12-25T12:00:00Z",
            ),
            make_cache(
                103,
                "v0-rust-flutter-desktop-v5-windows-2025-cccccccc-dddddddd",
                500 * MIB,
                created_at="2026-12-25T13:00:00Z",
            ),
            make_cache(
                104,
                "v0-rust-rust-lint-v3-ubuntu-24.04-eeeeeeee-ffffffff",
                350 * MIB,
                created_at="2026-12-25T14:00:00Z",
            ),
            make_cache(
                105,
                "v0-rust-rust-callgrind-v1-ubuntu-24.04-deadbeef-12345678",
                450 * MIB,
                created_at="2026-12-25T15:00:00Z",
            ),
        ]
        plan = prune_caches.plan_prune(caches)
        self.assertEqual(plan["delete_ids"], [102, 103, 104])
        self.assertEqual(plan["deleted_count"], 3)
        self.assertEqual(plan["total_after"], (800 + 450) * MIB)

    def test_non_main_pr_refs_evicted_first(self) -> None:
        caches = [
            make_cache(
                201,
                "v0-rust-rust-fortress-v5-ubuntu-24.04-11111111-22222222",
                700 * MIB,
                ref="refs/heads/main",
            ),
            make_cache(
                202,
                "v0-rust-rust-fortress-v5-ubuntu-24.04-33333333-44444444",
                30 * MIB,
                ref="refs/pull/442/merge",
            ),
            make_cache(
                203,
                "flutter-Linux-x64-stable-3.50.1-" + "a" * 40,
                1500 * MIB,
                ref="refs/heads/feature/tmp",
            ),
        ]
        plan = prune_caches.plan_prune(caches)
        self.assertEqual(plan["delete_ids"], [202, 203])
        self.assertEqual(plan["total_after"], 700 * MIB)

    def test_eight_point_six_gib_headroom_enforced(self) -> None:
        self.assertEqual(prune_caches.TARGET_BYTES, int(8.6 * GIB))
        self.assertEqual(prune_caches.HARD_CAP_BYTES, int(9.5 * GIB))
        caches = [
            make_cache(
                301,
                "flutter-Windows-x64-stable-3.50.1-" + "1" * 40,
                2500 * MIB,
                last_accessed_at="2026-12-20T00:00:00Z",
            ),
            make_cache(
                302,
                "flutter-Linux-x64-stable-3.50.1-" + "2" * 40,
                2600 * MIB,
                last_accessed_at="2026-12-20T01:00:00Z",
            ),
            make_cache(
                303,
                "v0-rust-rust-lint-linux-v1-ubuntu-24.04-11111111-22222222",
                2000 * MIB,
                last_accessed_at="2026-12-21T00:00:00Z",
            ),
            make_cache(
                304,
                "v0-rust-rust-fortress-v5-windows-2025-33333333-44444444",
                1900 * MIB,
                last_accessed_at="2026-12-25T00:00:00Z",
            ),
        ]
        # Total is 9000 MiB (~8.79 GiB): above 8.6 GiB target, below 9.5 GiB hard cap.
        # Oldest active non-protected entry (303) must be evicted; SDK caches (301, 302) stay protected.
        plan = prune_caches.plan_prune(caches)
        self.assertEqual(plan["delete_ids"], [303])
        self.assertLessEqual(plan["total_after"], prune_caches.TARGET_BYTES)

    def test_protected_tool_caches_survive_target_trimming_until_hard_cap(self) -> None:
        protected_keys = (
            "mold-valgrind-debs-v1-Linux-ubuntu-24.04",
            "mold-debs-v1-Linux-ubuntu-24.04",
            "bistre-tool-bin-v1-Linux-1.100.1-" + "a" * 64,
            "bistre-tool-win-bin-v1-1.100.1-" + "b" * 64,
            "mingw-debs-v1-Linux-ubuntu-24.04",
            "ci-security-tools-v1-Linux-actionlint-1.7.12-zizmor-1.33.1",
        )
        for key in protected_keys:
            self.assertTrue(prune_caches.is_protected_cache(key), key)

        caches = [
            make_cache(401, protected_keys[0], 40 * MIB, last_accessed_at="2026-12-19T00:00:00Z"),
            make_cache(402, protected_keys[1], 20 * MIB, last_accessed_at="2026-12-19T01:00:00Z"),
            make_cache(403, protected_keys[2], 30 * MIB, last_accessed_at="2026-12-19T02:00:00Z"),
            make_cache(404, protected_keys[3], 35 * MIB, last_accessed_at="2026-12-19T02:30:00Z"),
            make_cache(405, protected_keys[4], 60 * MIB, last_accessed_at="2026-12-19T03:00:00Z"),
            make_cache(406, protected_keys[5], 25 * MIB, last_accessed_at="2026-12-19T04:00:00Z"),
            make_cache(
                407,
                "flutter-Linux-x64-stable-3.50.1-" + "2" * 40,
                5500 * MIB,
                last_accessed_at="2026-12-20T00:00:00Z",
            ),
            make_cache(
                408,
                "v0-rust-rust-lint-linux-v1-ubuntu-24.04-11111111-22222222",
                1700 * MIB,
                last_accessed_at="2026-12-21T00:00:00Z",
            ),
            make_cache(
                409,
                "v0-rust-rust-callgrind-v1-ubuntu-24.04-deadbeef-12345678",
                1700 * MIB,
                last_accessed_at="2026-12-25T00:00:00Z",
            ),
        ]
        # Total is 9110 MiB (~8.90 GiB) > 8.6 GiB target: protected tool caches (401..406) have the
        # oldest timestamps, but non-protected 408 must be evicted first.
        plan = prune_caches.plan_prune(caches)
        self.assertEqual(plan["delete_ids"], [408])
        self.assertLessEqual(plan["total_after"], prune_caches.TARGET_BYTES)

        # Exceeding HARD_CAP_BYTES (9.5 GiB) with only protected caches evicts oldest protected entry.
        over_cap = [
            make_cache(501, protected_keys[0], 500 * MIB, last_accessed_at="2026-12-19T00:00:00Z"),
            make_cache(502, "flutter-Linux-x64-stable-3.50.1-" + "2" * 40, 5 * GIB, last_accessed_at="2026-12-20T00:00:00Z"),
            make_cache(503, "flutter-Windows-x64-stable-3.50.1-" + "1" * 40, 5 * GIB, last_accessed_at="2026-12-21T00:00:00Z"),
        ]
        hard_plan = prune_caches.plan_prune(over_cap)
        self.assertEqual(hard_plan["delete_ids"], [501, 502])
        self.assertLessEqual(hard_plan["total_after"], prune_caches.HARD_CAP_BYTES)


if __name__ == "__main__":
    unittest.main()
