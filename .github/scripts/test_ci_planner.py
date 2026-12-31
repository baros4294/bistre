#!/usr/bin/env python3
"""Unit tests for .github/scripts/ci_planner.py."""

from __future__ import annotations

import json
import pathlib
import subprocess
import sys
import tempfile
import unittest

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
REPO_ROOT = SCRIPTS_DIR.parent.parent
sys.path.insert(0, str(SCRIPTS_DIR))

import ci_planner  # noqa: E402

NO_FLAGS = {"touches_lockfile": False, "touches_ffi_abi": False}


def _git(cwd: pathlib.Path, *args: str) -> str:
    return subprocess.check_output(["git", *args], cwd=cwd, text=True).strip()


def _init_git_repo(root: pathlib.Path) -> None:
    _git(root, "init", "-b", "main")
    _git(root, "config", "user.email", "ci-test@example.com")
    _git(root, "config", "user.name", "CI Test")


class CiPlannerTests(unittest.TestCase):
    def test_workspace_crate_discovery_reverse_closure(self) -> None:
        crates = ci_planner.discover_workspace_crates(REPO_ROOT)
        self.assertEqual(set(crates), set(ci_planner.DEFAULT_RUST_CRATES))
        self.assertEqual(crates["bistre-tool"]["rel_dir"], "tools/bistre-tool")
        proto_rev = ci_planner.reverse_closure({"bistre-protocol"}, crates)
        self.assertIn("bistre-core", proto_rev)
        self.assertIn("bistre-ffi", proto_rev)
        self.assertIn("bistre-daemon", proto_rev)
        self.assertNotIn("bistre-tool", proto_rev)
        android_rev = ci_planner.reverse_closure({"bistre-protocol"}, crates, android=True)
        self.assertIn("bistre-ffi", android_rev)
        self.assertNotIn("bistre-ipc-client", android_rev)
        self.assertNotIn("bistre-daemon", android_rev)
        ipc_android = ci_planner.reverse_closure({"bistre-ipc-client"}, crates, android=True)
        self.assertEqual(ipc_android, set())

    def test_ci_workflow_job_map_matches_live_ci_yml(self) -> None:
        ci_text = (REPO_ROOT / ci_planner.CI_WORKFLOW_PATH).read_text(encoding="utf-8")
        spans = ci_planner.parse_ci_workflow_job_spans(ci_text)
        self.assertIsNotNone(spans)
        assert spans is not None
        expected = set(ci_planner.CI_WORKFLOW_JOB_MAP) | ci_planner.CI_WORKFLOW_GLOBAL_JOBS
        self.assertEqual(set(spans), expected)

    def test_rust_crate_pr_windows_routing(self) -> None:
        ipc_plan = ci_planner.plan_single_pr(["crates/bistre-ipc-client/src/lib.rs"], NO_FLAGS)
        self.assertEqual(ipc_plan["selected_jobs"], ["repo-guards", "rust-linux", "flutter-desktop-linux"])
        self.assertFalse(ipc_plan["android_clippy"])
        self.assertFalse(ipc_plan["rust_callgrind"])
        self.assertFalse(ipc_plan["warm_release_linux"])

        core_plan = ci_planner.plan_single_pr(["crates/bistre-core/src/lib.rs"], NO_FLAGS)
        self.assertEqual(core_plan["selected_jobs"], ["repo-guards", "rust-linux", "flutter-desktop-linux"])
        self.assertTrue(core_plan["android_clippy"])
        self.assertTrue(core_plan["rust_callgrind"])

        ffi_plan = ci_planner.plan_single_pr(["crates/bistre-ffi/src/lib.rs"], {"touches_lockfile": False, "touches_ffi_abi": True})
        self.assertIn("ffi-roundtrip", ffi_plan["selected_jobs"])
        self.assertIn("flutter-desktop-linux", ffi_plan["selected_jobs"])
        self.assertNotIn("flutter-desktop-windows", ffi_plan["selected_jobs"])

        win_plan = ci_planner.plan_single_pr(["crates/bistre-core/src/platform/audio/wasapi.rs"], NO_FLAGS)
        self.assertIn("rust-windows", win_plan["selected_jobs"])
        self.assertIn("flutter-desktop-windows", win_plan["selected_jobs"])
        linux_audio = ci_planner.plan_single_pr(["crates/bistre-core/src/platform/audio/linux.rs"], NO_FLAGS)
        self.assertNotIn("rust-windows", linux_audio["selected_jobs"])
        self.assertNotIn("flutter-desktop-windows", linux_audio["selected_jobs"])

    def test_main_push_scoping_windows_sharding(self) -> None:
        tool_plan = ci_planner.plan_single_pr(["tools/bistre-tool/src/main.rs"], NO_FLAGS, is_main_commit=True)
        self.assertEqual(tool_plan["selected_jobs"], ["repo-guards", "rust-linux", "rust-windows"])
        self.assertFalse(tool_plan["warm_release_linux"])
        tool_out = ci_planner.format_outputs(tool_plan)
        win_entries = [m for m in json.loads(tool_out["rust_test_matrix"]) if m["os"] == "windows-2025"]
        self.assertEqual(len(win_entries), 1)
        self.assertEqual(win_entries[0]["shards"], 1)

        core_plan = ci_planner.plan_single_pr(["crates/bistre-core/src/lib.rs"], NO_FLAGS, is_main_commit=True)
        self.assertIn("flutter-desktop-linux", core_plan["selected_jobs"])
        self.assertIn("flutter-desktop-windows", core_plan["selected_jobs"])
        self.assertFalse(core_plan["warm_release_linux"])
        core_out = ci_planner.format_outputs(core_plan)
        core_win = [m for m in json.loads(core_out["rust_test_matrix"]) if m["os"] == "windows-2025"]
        self.assertEqual(len(core_win), 2)
        self.assertEqual(core_win[0]["shards"], 2)

        ver_bump = ci_planner.plan_single_pr(["Cargo.toml"], {"touches_lockfile": True, "touches_ffi_abi": False, "version_only_cargo": True}, is_main_commit=True)
        self.assertEqual(ver_bump["selected_jobs"], ci_planner.ALL_JOBS)
        self.assertFalse(ver_bump["warm_release_linux"])

        dep_bump = ci_planner.plan_single_pr(["Cargo.toml"], {"touches_lockfile": True, "touches_ffi_abi": False, "version_only_cargo": False}, is_main_commit=True)
        self.assertTrue(dep_bump["warm_release_linux"])

    def test_flutter_android_docs_script_routing(self) -> None:
        self.assertEqual(ci_planner.plan_single_pr(["CHANGELOG.md"], NO_FLAGS)["selected_jobs"], [])
        doc_plan = ci_planner.plan_single_pr(["docs/CI_RELEASE.md"], NO_FLAGS)
        self.assertEqual(doc_plan["selected_jobs"], ["repo-guards", "workflow-security"])

        kt_plan = ci_planner.plan_single_pr(["apps/bistre_app/android/app/src/main/kotlin/MainActivity.kt"], NO_FLAGS)
        self.assertEqual(kt_plan["selected_jobs"], ["repo-guards", "flutter-test-linux", "android-arm64-16kb"])
        self.assertTrue(kt_plan["dart_guard"])

        def_script = ci_planner.plan_single_pr([".github/scripts/exclude-windows-defender.ps1"], NO_FLAGS)
        self.assertIn("rust-windows", def_script["selected_jobs"])
        self.assertIn("flutter-desktop-windows", def_script["selected_jobs"])

        prune_plan = ci_planner.plan_single_pr([".github/scripts/prune_caches.py"], NO_FLAGS)
        self.assertEqual(prune_plan["selected_jobs"], ["repo-guards", "workflow-security"])

        desk_script = ci_planner.plan_single_pr([".github/scripts/build-desktop-release.sh"], NO_FLAGS)
        self.assertEqual(desk_script["selected_jobs"], ["repo-guards", "workflow-security", "flutter-desktop-linux", "flutter-desktop-windows"])
        self.assertTrue(desk_script["warm_release_linux"])

        planner_plan = ci_planner.plan_single_pr([".github/scripts/ci_planner.py"], NO_FLAGS)
        self.assertIn("rust-linux", planner_plan["selected_jobs"])
        self.assertIn("android-arm64-16kb", planner_plan["selected_jobs"])
        self.assertTrue(planner_plan["warm_release_linux"])

    def test_ci_workflow_diff_scoping_version_bump(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            _init_git_repo(root)
            wf = root / ci_planner.CI_WORKFLOW_PATH
            wf.parent.mkdir(parents=True, exist_ok=True)
            base_wf = (
                "name: CI\nenv:\n  RUST_VERSION: '1.90.0'\njobs:\n"
                "  plan:\n    runs-on: ubuntu-24.04\n"
                "  dart-lint:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: echo a\n"
                "  rust-test:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: echo b\n"
                "  ci-gate:\n    runs-on: ubuntu-24.04\n"
            )
            wf.write_text(base_wf, encoding="utf-8")
            (root / "Cargo.toml").write_text('[workspace.package]\nversion = "1.0.0"\n', encoding="utf-8")
            _git(root, "add", ".")
            _git(root, "commit", "-m", "base")
            base_sha = _git(root, "rev-parse", "HEAD")

            wf.write_text(base_wf.replace("echo a", "echo a2"), encoding="utf-8")
            (root / "Cargo.toml").write_text('[workspace.package]\nversion = "1.0.1"\n', encoding="utf-8")
            _git(root, "add", ".")
            _git(root, "commit", "-m", "scoped")
            scoped_sha = _git(root, "rev-parse", "HEAD")

            flags = ci_planner.inspect_git_diff_flags(base_sha, scoped_sha, [ci_planner.CI_WORKFLOW_PATH, "Cargo.toml"], repo_root=root, is_main_commit=True)
            self.assertEqual(flags["ci_workflow_jobs"], ["dart-lint"])
            self.assertTrue(flags["version_only_cargo"])

            scoped_plan = ci_planner.plan_single_pr([ci_planner.CI_WORKFLOW_PATH], {"ci_workflow_jobs": ["dart-lint"]})
            self.assertEqual(scoped_plan["selected_jobs"], ["repo-guards", "workflow-security"])
            self.assertTrue(scoped_plan["dart_guard"])
            self.assertFalse(scoped_plan["rust_full_workspace"])

            wf.write_text(base_wf.replace("1.90.0", "1.91.0"), encoding="utf-8")
            _git(root, "add", ".")
            _git(root, "commit", "-m", "env-edit")
            env_sha = _git(root, "rev-parse", "HEAD")
            self.assertIsNone(ci_planner.inspect_ci_workflow_diff(scoped_sha, env_sha, repo_root=root, is_main_commit=True, known_jobs=ci_planner.CI_WORKFLOW_JOB_MAP))

    def test_event_selectivity_cli_outputs_match_ci_yml(self) -> None:
        self.assertTrue(ci_planner.should_plan_selectively("pull_request"))
        self.assertTrue(ci_planner.should_plan_selectively("push", "refs/heads/main"))
        self.assertFalse(ci_planner.should_plan_selectively("push", "refs/heads/feature"))
        self.assertFalse(ci_planner.should_plan_selectively("schedule"))
        self.assertFalse(ci_planner.should_plan_selectively("merge_group"))
        self.assertTrue(ci_planner.should_plan_selectively("workflow_dispatch", "refs/heads/feat", "main", "42"))
        self.assertFalse(ci_planner.should_plan_selectively("workflow_dispatch", "refs/heads/main", full=True))

        with tempfile.TemporaryDirectory() as td:
            out_file = pathlib.Path(td) / "github_output.txt"
            proc = subprocess.run(
                [sys.executable, str(SCRIPTS_DIR / "ci_planner.py"), "--event", "pull_request", "--fallback", "--github-output", str(out_file)],
                cwd=REPO_ROOT, capture_output=True, text=True, check=True,
            )
            data = json.loads(proc.stdout)
            written = dict(ln.split("=", 1) for ln in out_file.read_text(encoding="utf-8").splitlines() if "=" in ln)
            self.assertEqual(written, data["outputs"])
            self.assertEqual(written["rust_linux"], "true")
            self.assertEqual(written["rust_windows"], "false")
            self.assertEqual(written["warm_release_linux"], "false")
            self.assertEqual(written["pr_scoped_dispatch"], "false")


if __name__ == "__main__":
    unittest.main()
