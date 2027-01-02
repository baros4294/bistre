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


class CiPlannerTests(unittest.TestCase):
    def test_pr_route_keeps_win_off_prs(self) -> None:
        core = ci_planner.plan_changes(["crates/bistre-core/src/lib.rs"], is_main=False)
        self.assertTrue(core["rust"])
        self.assertFalse(core["windows_clippy"])
        self.assertFalse(core["bistre_tool"])
        self.assertFalse(core["flutter"])
        self.assertTrue(core["linux_desktop"])
        self.assertTrue(core["android_clippy"])
        self.assertFalse(core["android_apk"])
        self.assertTrue(core["callgrind"])
        self.assertFalse(core["windows_rust"])
        self.assertFalse(core["windows_desktop"])
        self.assertFalse(core["nightly_audit"])

        for path in (
            "crates/bistre-ffi/src/lib.rs",
            "crates/bistre-protocol/src/lib.rs",
            "crates/bistre-protocol-macros/src/lib.rs",
        ):
            routed = ci_planner.plan_changes([path], is_main=False)
            self.assertTrue(routed["flutter"], f"expected flutter=True for {path}")
            self.assertTrue(routed["linux_desktop"], f"expected linux_desktop=True for {path}")

        win_pr = ci_planner.plan_changes(
            ["crates/bistre-platform/src/audio/wasapi.rs", "apps/bistre_app/windows/CMakeLists.txt"],
            is_main=False,
        )
        self.assertTrue(win_pr["rust"])
        self.assertTrue(win_pr["windows_clippy"])
        self.assertTrue(win_pr["flutter"])
        self.assertTrue(win_pr["linux_desktop"])
        self.assertFalse(win_pr["windows_rust"])
        self.assertFalse(win_pr["windows_desktop"])
        self.assertFalse(win_pr["packaging"])

        for path in (
            "crates/bistre-ffi/src/lib.rs",
            "crates/bistre-daemon/src/main.rs",
            "crates/bistre-ota/src/ota_manifest.rs",
            "crates/bistre-crypto/src/containment_win32.rs",
            "crates/bistre-core/Cargo.toml",
            "Cargo.toml",
        ):
            routed = ci_planner.plan_changes([path], is_main=False)
            self.assertTrue(routed["windows_clippy"], f"expected windows_clippy=True for {path}")

    def test_crate_classification_covers(self) -> None:
        android = set(ci_planner.ANDROID_RUST_PREFIXES)
        desktop_only = set(ci_planner.DESKTOP_ONLY_RUST_PREFIXES)
        self.assertEqual(android & desktop_only, set())

        crates_dir = REPO_ROOT / "crates"
        discovered = {
            f"crates/{entry.name}/"
            for entry in crates_dir.iterdir()
            if entry.is_dir() and (entry / "Cargo.toml").is_file()
        }
        self.assertEqual(discovered, android | desktop_only)

    def test_pr_desk_crates_skip_droid(self) -> None:
        for path in (
            "crates/bistre-daemon/src/daemon_serve.rs",
            "crates/bistre-ipc-client/src/client.rs",
        ):
            routed = ci_planner.plan_changes([path], is_main=False)
            self.assertTrue(routed["rust"], f"expected rust=True for {path}")
            self.assertTrue(routed["windows_clippy"], f"expected windows_clippy=True for {path}")
            self.assertFalse(routed["flutter"], f"expected flutter=False for {path}")
            self.assertTrue(routed["linux_desktop"], f"expected linux_desktop=True for {path}")
            self.assertFalse(routed["android_clippy"], f"expected android_clippy=False for {path}")
            self.assertFalse(routed["android_apk"], f"expected android_apk=False for {path}")
            self.assertFalse(routed["callgrind"], f"expected callgrind=False for {path}")

        ota = ci_planner.plan_changes(["crates/bistre-ota/src/ota_install.rs"], is_main=False)
        self.assertTrue(ota["rust"])
        self.assertTrue(ota["windows_clippy"])
        self.assertTrue(ota["android_clippy"])
        self.assertFalse(ota["flutter"])
        self.assertTrue(ota["linux_desktop"])
        self.assertFalse(ota["android_apk"])
        self.assertFalse(ota["callgrind"])

    def test_pr_droid_graph_leaf_crates(self) -> None:
        for path in (
            "crates/bistre-runtime/src/task_spawn.rs",
            "crates/bistre-catalog/src/effort_levels.rs",
        ):
            routed = ci_planner.plan_changes([path], is_main=False)
            self.assertTrue(routed["rust"], f"expected rust=True for {path}")
            self.assertTrue(routed["android_clippy"], f"expected android_clippy=True for {path}")
            self.assertTrue(routed["callgrind"], f"expected callgrind=True for {path}")
            self.assertFalse(routed["windows_clippy"], f"expected windows_clippy=False for {path}")
            self.assertFalse(routed["android_apk"], f"expected android_apk=False for {path}")

        mixed = ci_planner.plan_changes(
            ["crates/bistre-ota/src/lib.rs", "crates/bistre-catalog/src/lib.rs"],
            is_main=False,
        )
        self.assertTrue(mixed["rust"])
        self.assertTrue(mixed["windows_clippy"])
        self.assertTrue(mixed["android_clippy"])
        self.assertTrue(mixed["callgrind"])
        self.assertFalse(mixed["android_apk"])

    def test_pr_ui_android_doc_routing(self) -> None:
        ui_pr = ci_planner.plan_changes(["apps/bistre_app/lib/app.dart"], is_main=False)
        self.assertFalse(ui_pr["rust"])
        self.assertTrue(ui_pr["flutter"])
        self.assertTrue(ui_pr["linux_desktop"])
        self.assertFalse(ui_pr["android_clippy"])
        self.assertFalse(ui_pr["callgrind"])

        lints_pr = ci_planner.plan_changes(["tools/bistre_lints/lib/src/runner.dart"], is_main=False)
        self.assertTrue(lints_pr["flutter"])
        self.assertFalse(lints_pr["linux_desktop"])

        android_pr = ci_planner.plan_changes(["apps/bistre_app/android/app/build.gradle.kts"], is_main=False)
        self.assertTrue(android_pr["android_clippy"])
        self.assertTrue(android_pr["android_apk"])
        self.assertFalse(android_pr["flutter"])
        self.assertFalse(android_pr["linux_desktop"])

        kotlin_pr = ci_planner.plan_changes(["apps/bistre_app/android/app/src/main/kotlin/MainActivity.kt"], is_main=False)
        self.assertTrue(kotlin_pr["android_apk"])
        self.assertTrue(kotlin_pr["flutter"])
        self.assertFalse(kotlin_pr["linux_desktop"])

        doc_skip = ci_planner.plan_changes(["CHANGELOG.md"], is_main=False)
        self.assertTrue(all(not v for v in doc_skip.values()))

        ci_doc = ci_planner.plan_changes(["docs/CI_RELEASE.md"], is_main=False)
        self.assertTrue(ci_doc["workflow_checks"])
        self.assertFalse(ci_doc["rust"])

        pkg_pr = ci_planner.plan_changes(["packaging/linux/build-packages.sh"], is_main=False)
        self.assertTrue(pkg_pr["packaging"])
        self.assertFalse(pkg_pr["flutter"])
        self.assertTrue(pkg_pr["linux_desktop"])
        self.assertFalse(pkg_pr["windows_rust"])
        self.assertFalse(pkg_pr["windows_desktop"])

    def test_pr_ci_infra_runs_win_desk(self) -> None:
        for path in (
            ".github/workflows/ci.yml",
            ".github/actions/setup-flutter/action.yml",
            ".github/scripts/build-desktop-release.sh",
            ".github/scripts/prune-flutter-sdk.sh",
            ".github/scripts/prefer-windows-bsdtar.sh",
        ):
            routed = ci_planner.plan_changes([path], is_main=False)
            self.assertTrue(routed["workflow_checks"], f"expected workflow_checks=True for {path}")
            self.assertTrue(routed["windows_desktop"], f"expected windows_desktop=True for {path}")
            self.assertFalse(routed["windows_rust"], f"expected windows_rust=False for {path}")

        planner_only = ci_planner.plan_changes([".github/scripts/test_ci_planner.py"], is_main=False)
        self.assertTrue(planner_only["workflow_checks"])
        self.assertFalse(planner_only["windows_desktop"])

    def test_main_push_routing(self) -> None:
        main_core = ci_planner.plan_changes(["crates/bistre-core/src/lib.rs"], is_main=True)
        self.assertTrue(main_core["rust"])
        self.assertFalse(main_core["flutter"])
        self.assertTrue(main_core["linux_desktop"])
        self.assertTrue(main_core["windows_rust"])
        self.assertTrue(main_core["windows_desktop"])

        main_ui = ci_planner.plan_changes(["apps/bistre_app/lib/app.dart"], is_main=True)
        self.assertTrue(main_ui["flutter"])
        self.assertTrue(main_ui["linux_desktop"])
        self.assertFalse(main_ui["bistre_tool"])
        self.assertTrue(main_ui["windows_desktop"])
        self.assertFalse(main_ui["windows_rust"])
        self.assertFalse(main_ui["nightly_audit"])

        main_tool = ci_planner.plan_changes(["tools/bistre-tool/src/main.rs"], is_main=True)
        self.assertTrue(main_tool["rust"])
        self.assertTrue(main_tool["windows_clippy"])
        self.assertTrue(main_tool["bistre_tool"])
        self.assertTrue(main_tool["windows_rust"])
        self.assertFalse(main_tool["flutter"])

        main_cfg = ci_planner.plan_changes([".config/nextest.toml"], is_main=True)
        self.assertTrue(main_cfg["rust"])
        self.assertTrue(main_cfg["bistre_tool"])
        self.assertTrue(main_cfg["windows_rust"])

        main_cargo = ci_planner.plan_changes(["Cargo.lock"], is_main=True)
        self.assertTrue(main_cargo["rust"])
        self.assertTrue(main_cargo["bistre_tool"])
        self.assertTrue(main_cargo["windows_rust"])
        self.assertTrue(main_cargo["windows_desktop"])
        self.assertTrue(main_cargo["android_apk"])
        self.assertFalse(main_cargo["nightly_audit"])

        main_cargo_toml = ci_planner.plan_changes(["Cargo.toml"], is_main=True)
        self.assertTrue(main_cargo_toml["rust"])
        self.assertTrue(main_cargo_toml["android_clippy"])
        self.assertTrue(main_cargo_toml["android_apk"])
        self.assertTrue(main_cargo_toml["windows_rust"])
        self.assertTrue(main_cargo_toml["windows_desktop"])

    def test_pr_cargo_toml_narrows_droid(self) -> None:
        cargo_only = ci_planner.plan_changes(["Cargo.toml"], is_main=False)
        self.assertTrue(cargo_only["rust"])
        self.assertTrue(cargo_only["workflow_checks"])
        self.assertTrue(cargo_only["flutter"])
        self.assertTrue(cargo_only["android_clippy"])
        self.assertTrue(cargo_only["callgrind"])
        self.assertFalse(cargo_only["android_apk"])

        cargo_with_lock = ci_planner.plan_changes(["Cargo.toml", "Cargo.lock"], is_main=False)
        self.assertTrue(cargo_with_lock["android_clippy"])
        self.assertTrue(cargo_with_lock["android_apk"])

        cargo_with_android = ci_planner.plan_changes(
            ["Cargo.toml", "apps/bistre_app/android/app/build.gradle.kts"],
            is_main=False,
        )
        self.assertTrue(cargo_with_android["android_clippy"])
        self.assertTrue(cargo_with_android["android_apk"])

    def test_event_selectivity(self) -> None:
        self.assertTrue(ci_planner.should_plan_selectively("pull_request"))
        self.assertTrue(ci_planner.should_plan_selectively("push", "refs/heads/main"))
        self.assertFalse(ci_planner.should_plan_selectively("schedule"))
        self.assertFalse(ci_planner.should_plan_selectively("merge_group"))
        self.assertTrue(ci_planner.should_plan_selectively("workflow_dispatch", "refs/heads/feat", "main", "42"))
        self.assertFalse(ci_planner.should_plan_selectively("workflow_dispatch", "refs/heads/main", full=True))

    def test_cli_github_output_modes(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            out_pr = pathlib.Path(td) / "pr.txt"
            proc_pr = subprocess.run(
                [sys.executable, str(SCRIPTS_DIR / "ci_planner.py"), "--event", "pull_request", "--fallback", "--github-output", str(out_pr)],
                cwd=REPO_ROOT, capture_output=True, text=True, check=True,
            )
            pr_written = dict(ln.split("=", 1) for ln in out_pr.read_text(encoding="utf-8").splitlines() if "=" in ln)
            self.assertEqual(pr_written, json.loads(proc_pr.stdout)["outputs"])
            self.assertEqual(pr_written["rust"], "true")
            self.assertEqual(pr_written["windows_clippy"], "true")
            self.assertEqual(pr_written["bistre_tool"], "true")
            self.assertEqual(pr_written["packaging"], "true")
            self.assertEqual(pr_written["windows_rust"], "false")
            self.assertEqual(pr_written["windows_desktop"], "false")
            self.assertEqual(pr_written["nightly_audit"], "false")

            out_sched = pathlib.Path(td) / "sched.txt"
            subprocess.run(
                [sys.executable, str(SCRIPTS_DIR / "ci_planner.py"), "--event", "schedule", "--github-output", str(out_sched)],
                cwd=REPO_ROOT, capture_output=True, text=True, check=True,
            )
            sched_written = dict(ln.split("=", 1) for ln in out_sched.read_text(encoding="utf-8").splitlines() if "=" in ln)
            self.assertEqual(sched_written["bistre_tool"], "true")
            self.assertEqual(sched_written["windows_clippy"], "true")
            self.assertEqual(sched_written["windows_rust"], "true")
            self.assertEqual(sched_written["windows_desktop"], "true")
            self.assertEqual(sched_written["nightly_audit"], "true")

            out_rel = pathlib.Path(td) / "release_pending.txt"
            changed_doc = pathlib.Path(td) / "changed.txt"
            changed_doc.write_text("THIRD_PARTY_NOTICES.md\n", encoding="utf-8")
            subprocess.run(
                [
                    sys.executable,
                    str(SCRIPTS_DIR / "ci_planner.py"),
                    "--event",
                    "push",
                    "--ref",
                    "refs/heads/main",
                    "--changed-file",
                    str(changed_doc),
                    "--release-pending",
                    "--github-output",
                    str(out_rel),
                ],
                cwd=REPO_ROOT,
                capture_output=True,
                text=True,
                check=True,
            )
            rel_written = dict(ln.split("=", 1) for ln in out_rel.read_text(encoding="utf-8").splitlines() if "=" in ln)
            self.assertEqual(rel_written["rust"], "true")
            self.assertEqual(rel_written["flutter"], "true")
            self.assertEqual(rel_written["android_apk"], "true")
            self.assertEqual(rel_written["windows_rust"], "true")
            self.assertEqual(rel_written["windows_desktop"], "true")
            self.assertEqual(rel_written["nightly_audit"], "false")


if __name__ == "__main__":
    unittest.main()
