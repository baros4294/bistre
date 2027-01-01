#!/usr/bin/env python3
"""Unit tests for .github/scripts/prune_caches.py."""

from __future__ import annotations

import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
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
        with tempfile.TemporaryDirectory() as td:
            wf_dir = pathlib.Path(td)
            (wf_dir / "sample.yml").write_text(
                "\n".join([
                    "jobs:",
                    "  build:",
                    "    steps:",
                    "      - uses: ./.github/actions/setup-flutter",
                    "      # key: commented-out-prefix-${{ hashFiles('x') }}",
                    "      - uses: actions/cache@v4",
                    "        with:",
                    "          key: demo-tool-v1-${{ runner.os }}-${{ hashFiles('a') }}",
                    "      - uses: Swatinem/rust-cache@v2",
                    "        with:",
                    "          shared-key: demo-rust-v2 # trailing comment",
                ]),
                encoding="utf-8",
            )
            syn = prune_caches.load_active_prefixes(wf_dir)
            self.assertEqual(syn, ("demo-tool-v1-", "flutter-pub-", "flutter-v5-", "v0-rust-demo-rust-v2"))
            self.assertTrue(prune_caches.is_active_key("demo-tool-v1-Linux-abcdef", syn))
            self.assertTrue(prune_caches.is_active_key("v0-rust-demo-rust-v2-1.99.0-abc", syn))
            self.assertFalse(prune_caches.is_active_key("commented-out-prefix-abc", syn))

            # Verify composite actions under sibling actions/ are also discovered.
            gh_root = pathlib.Path(td) / "gh"
            (gh_root / "workflows").mkdir(parents=True)
            (gh_root / "actions" / "custom").mkdir(parents=True)
            (gh_root / "workflows" / "ci.yml").write_text("name: CI\n", encoding="utf-8")
            (gh_root / "actions" / "custom" / "action.yml").write_text(
                "runs:\n  using: composite\n  steps:\n    - uses: actions/cache/restore@v6\n      with:\n        key: action-scoped-v1-${{ runner.os }}\n",
                encoding="utf-8",
            )
            act_prefixes = prune_caches.load_active_prefixes(gh_root / "workflows")
            self.assertIn("action-scoped-v1-", act_prefixes)
            self.assertTrue(prune_caches.is_active_key("action-scoped-v1-Linux", act_prefixes))

        live_prefixes = prune_caches.load_active_prefixes()
        self.assertTrue(live_prefixes)
        cache_field_re = re.compile(r"^\s+(key|cache-key|shared-key|cache-shared-key):\s*(.+?)\s*$")
        prefix_fmts = {
            "key": "{}",
            "cache-key": "{}",
            "shared-key": "v0-rust-{}",
            "cache-shared-key": "v0-rust-{}",
        }
        yaml_sources = (
            list(sorted(prune_caches.DEFAULT_WORKFLOWS_DIR.glob("*.yml")))
            + list(sorted(prune_caches.DEFAULT_ACTIONS_DIR.glob("*/action.yml")))
        )
        for wf_path in yaml_sources:
            for line in wf_path.read_text(encoding="utf-8").splitlines():
                if line.lstrip().startswith("#"):
                    continue
                m = cache_field_re.match(line)
                if not m:
                    continue
                field = m.group(1)
                raw = re.sub(r"\s+#.*$", "", m.group(2)).strip().strip("'\"")
                static = prune_caches._static_key_prefix(raw)
                if not static:
                    continue
                base = prefix_fmts[field].format(static)
                sample = f"{base}sample" if base.endswith("-") else f"{base}-sample"
                self.assertTrue(
                    prune_caches.is_active_key(sample, live_prefixes),
                    f"{wf_path.relative_to(prune_caches.DEFAULT_WORKFLOWS_DIR.parent)} {field}={raw!r} not covered by load_active_prefixes()",
                )

        self.assertTrue(prune_caches.is_protected_cache("flutter-v5-linux-linux-stable-3.50.1"))
        self.assertTrue(prune_caches.is_protected_cache("gradle-v4-Linux-x64-abc"))
        self.assertTrue(prune_caches.is_protected_cache("bistre-lints-bin-v1-Linux-3.50.1"))
        self.assertTrue(prune_caches.is_protected_cache("bistre-ffi-bin-linux-v1-1.100.1-abc"))
        self.assertTrue(prune_caches.is_protected_cache("bistre-daemon-bin-linux-v1-1.100.1-abc"))
        self.assertTrue(prune_caches.is_protected_cache("linux-desktop-debs-v1-Linux-ubuntu-24.04"))
        self.assertTrue(prune_caches.is_protected_cache("release-linux-glibc231-debs-v1-Linux-ubuntu-20.04"))

    def test_evicts_non_main_retired_superseded_caches(self) -> None:
        active = ("v0-rust-lint-v1", "flutter-v5-")
        caches = [
            _entry(1, "v0-rust-lint-v1-" + "a" * 16, ref="refs/pull/42/merge"),
            _entry(2, "flutter-v4-linux-linux-stable-3.50.1-" + "b" * 16),
            _entry(3, "v0-rust-lint-v1-1.99.0-" + "c" * 16, ts="2026-01-01T00:00:00Z"),
            _entry(4, "v0-rust-lint-v1-1.100.0-" + "d" * 16, ts="2026-01-02T00:00:00Z"),
            _entry(5, "flutter-v5-linux-linux-stable-3.50.1-" + "e" * 16, ts="2026-01-02T00:00:00Z"),
        ]
        plan = prune_caches.plan_prune(caches, active_prefixes=active)
        self.assertEqual(plan["delete_ids"], [1, 2, 3])
        self.assertEqual(plan["deleted_count"], 3)

    def test_trim_target_preserves_sdk_until_hard_cap(self) -> None:
        active = ("flutter-v5-", "android-sdk-v3-", "v0-rust-a", "v0-rust-b")
        caches = [
            _entry(10, "flutter-v5-linux-x64-" + "a" * 16, size=3 * GIB, ts="2026-01-01T00:00:00Z"),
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
            _entry(99, "flutter-v5-linux-" + "a" * 16, ref="refs/pull/9/merge"),
            _entry(100, "flutter-v5-linux-" + "b" * 16, ref="refs/heads/main"),
        ])
        proc = subprocess.run(
            [sys.executable, str(SCRIPTS_DIR / "prune_caches.py")],
            input=payload, env=dict(os.environ),
            capture_output=True, text=True, check=True,
        )
        out = json.loads(proc.stdout)
        self.assertEqual(out["delete_ids"], [99])
        self.assertEqual(out["deleted_count"], 1)

    def test_apply_prune_deletes_planned_ids_via_gh_retry(self) -> None:
        calls: list[list[str]] = []
        orig_retry = prune_caches.gh_api.gh_retry
        payload = json.dumps([
            _entry(7, "flutter-v5-linux-" + "a" * 16, ref="refs/pull/1/merge"),
            _entry(8, "flutter-v5-linux-" + "b" * 16, ref="refs/heads/main"),
            _entry(9, "flutter-v4-linux-" + "c" * 16, ref="refs/heads/main"),
        ])

        def fake_retry(args: list[str], **kwargs: object) -> tuple[int, str, str]:
            calls.append(args)
            if args[:2] == ["api", "repos/owner/bistre/actions/caches?per_page=100"]:
                return 0, payload, ""
            if args[:3] == ["api", "-X", "DELETE"]:
                return (0, "", "") if args[3].endswith("/7") else (1, "", "HTTP 404 Not Found")
            raise AssertionError(f"unexpected gh call: {args}")

        try:
            prune_caches.gh_api.gh_retry = fake_retry  # type: ignore[assignment]
            deleted, plan = prune_caches.apply_prune("owner/bistre", retry_delay=0.0)
        finally:
            prune_caches.gh_api.gh_retry = orig_retry  # type: ignore[assignment]
        self.assertEqual(plan["delete_ids"], [7, 9])
        self.assertEqual(deleted, 1)
        self.assertEqual(len(calls), 3)
        with self.assertRaises(SystemExit):
            prune_caches.apply_prune("bad repo slug", retry_delay=0.0)


if __name__ == "__main__":
    unittest.main()
