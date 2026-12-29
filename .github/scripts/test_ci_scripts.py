#!/usr/bin/env python3
"""Stdlib-only unit tests for `.github/scripts/` Python modules and path invariants."""

from __future__ import annotations

import ast
import hashlib
import json
import os
import pathlib
import re
import stat
import subprocess
import sys
import tempfile
import tomllib
import unittest

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
REPO_ROOT = SCRIPTS_DIR.parent.parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import ci_planner  # noqa: E402

NO_FLAGS = {
    "touches_lockfile": False,
    "touches_ffi_abi": False,
    "touches_public_api": False,
    "touches_android_cfg": False,
}


class CiPlannerTests(unittest.TestCase):
    def test_plan_single_pr_rust_crate_routing(self) -> None:
        pr_plan = ci_planner.plan_single_pr(["crates/bistre-protocol/src/lib.rs"], NO_FLAGS)
        self.assertEqual(
            pr_plan["selected_jobs"],
            ["guard-and-lint", "rust-linux", "flutter-desktop-linux", "flutter-desktop-windows"],
        )
        self.assertIn("bistre-core", pr_plan["impacted_crates"])
        self.assertIn("bistre-ffi", pr_plan["impacted_crates"])
        self.assertFalse(pr_plan["dart_guard"])
        self.assertFalse(pr_plan["rust_full_workspace"])

        main_plan = ci_planner.plan_single_pr(
            ["crates/bistre-protocol/src/lib.rs"], NO_FLAGS, is_main_commit=True
        )
        self.assertIn("rust-linux", main_plan["selected_jobs"])
        self.assertIn("rust-windows", main_plan["selected_jobs"])
        self.assertIn("flutter-desktop-linux", main_plan["selected_jobs"])
        self.assertIn("flutter-desktop-windows", main_plan["selected_jobs"])

    def test_plan_single_pr_windows_rust_files_run_rust_windows(self) -> None:
        win_paths = (
            "crates/bistre-core/src/platform/http_clients/transport_windows.rs",
            "crates/bistre-core/src/platform/http_clients/winhttp_ffi.rs",
            "crates/bistre-core/src/platform/http_clients/winhttp_ws.rs",
            "crates/bistre-core/src/platform/process_win32.rs",
            "crates/bistre-crypto/src/windows_child_win32.rs",
            "crates/bistre-core/src/platform/windows/mod.rs",
        )
        for path in win_paths:
            pr_plan = ci_planner.plan_single_pr([path], NO_FLAGS)
            self.assertIn("rust-windows", pr_plan["selected_jobs"], f"Expected rust-windows for {path}")
            self.assertIn("rust-linux", pr_plan["selected_jobs"])
            outputs = ci_planner.format_outputs(pr_plan)
            self.assertEqual(outputs["rust_windows"], "true")
            matrix = json.loads(outputs["rust_test_matrix"])
            linux_shards = [entry for entry in matrix if entry["os"] == "ubuntu-24.04"]
            self.assertEqual(
                linux_shards,
                [{"os": "ubuntu-24.04", "shard": 1, "shards": 1}],
                f"Expected 1 Linux shard for {path}",
            )
            win_shards = [entry["shard"] for entry in matrix if entry["os"] == "windows-2025"]
            self.assertEqual(win_shards, [1, 2, 3, 4], f"Expected 4 Windows shards for {path}")

        for non_win_path in (
            "crates/bistre-core/src/tools/rewind.rs",
            "crates/bistre-core/src/platform/http_clients/transport_linux.rs",
            "crates/bistre-protocol/src/lib.rs",
        ):
            pr_plan = ci_planner.plan_single_pr([non_win_path], NO_FLAGS)
            self.assertNotIn(
                "rust-windows",
                pr_plan["selected_jobs"],
                f"Did not expect PR rust-windows for {non_win_path}",
            )
            self.assertEqual(ci_planner.format_outputs(pr_plan)["rust_windows"], "false")

    def test_plan_single_pr_dart_and_android_kotlin(self) -> None:
        dart_plan = ci_planner.plan_single_pr(["apps/bistre_app/lib/main.dart"], NO_FLAGS)
        self.assertEqual(
            dart_plan["selected_jobs"],
            [
                "guard-and-lint",
                "flutter-test-linux",
                "flutter-desktop-linux",
                "flutter-desktop-windows",
            ],
        )
        self.assertTrue(dart_plan["dart_guard"])

        kt_file = next(iter(ci_planner.ANDROID_KOTLIN_SERVICE_FILES))
        pr_kt = ci_planner.plan_single_pr([kt_file], NO_FLAGS)
        self.assertEqual(
            pr_kt["selected_jobs"],
            ["guard-and-lint", "flutter-test-linux", "android-arm64-16kb"],
        )
        self.assertTrue(pr_kt["dart_guard"])

        pr_android_app = ci_planner.plan_single_pr(
            ["apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/BistreApplication.kt"],
            NO_FLAGS,
        )
        self.assertEqual(
            pr_android_app["selected_jobs"],
            ["guard-and-lint", "android-arm64-16kb"],
        )
        self.assertTrue(pr_android_app["dart_guard"])

        pr_ci_workflow = ci_planner.plan_single_pr([".github/workflows/ci.yml"], NO_FLAGS)
        self.assertIn("android-arm64-16kb", pr_ci_workflow["selected_jobs"])
        self.assertEqual(ci_planner.format_outputs(pr_ci_workflow)["android"], "true")

        pr_emu_script = ci_planner.plan_single_pr(
            [".github/scripts/run-android-emulator-perf.sh"], NO_FLAGS
        )
        self.assertIn("android-arm64-16kb", pr_emu_script["selected_jobs"])
        self.assertEqual(ci_planner.format_outputs(pr_emu_script)["android"], "true")

        ffi_flags = {**NO_FLAGS, "touches_ffi_abi": True}
        pr_ffi = ci_planner.plan_single_pr(["crates/bistre-ffi/src/lib.rs"], ffi_flags)
        self.assertNotIn("android-arm64-16kb", pr_ffi["selected_jobs"])

        main_kt = ci_planner.plan_single_pr([kt_file], NO_FLAGS, is_main_commit=True)
        self.assertIn("android-arm64-16kb", main_kt["selected_jobs"])
        self.assertIn("flutter-test-linux", main_kt["selected_jobs"])

    def test_plan_single_pr_android_scripts_select_android_arm64_16kb(self) -> None:
        for script_path in (
            ".github/scripts/build-android-ffi.sh",
            ".github/scripts/provision-android-sdk.sh",
        ):
            pr_plan = ci_planner.plan_single_pr([script_path], NO_FLAGS)
            self.assertIn(
                "android-arm64-16kb",
                pr_plan["selected_jobs"],
                f"Expected android-arm64-16kb for {script_path}",
            )
            self.assertEqual(
                ci_planner.format_outputs(pr_plan)["android"],
                "true",
                f"Expected android=true output for {script_path}",
            )

    def test_ci_workflow_gates_android_apk_verify_on_pull_requests(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        apk_job = ci_text.split("  android-apk-verify:\n", 1)[1].split("  android-emulator-perf:\n", 1)[0]
        self.assertIn("github.event_name == 'pull_request'", apk_job)
        self.assertIn("needs.plan.outputs.pr_scoped_dispatch == 'true'", apk_job)

        emu_job = ci_text.split("  android-emulator-perf:\n", 1)[1].split("  packaging-validate:\n", 1)[0]
        self.assertIn("github.event_name == 'pull_request'", emu_job)
        self.assertIn("needs.plan.outputs.pr_scoped_dispatch == 'true'", emu_job)

        gate_job = ci_text.split("  ci-gate:\n", 1)[1]
        plan_android_line = next(
            line for line in gate_job.splitlines() if "PLAN_ANDROID:" in line
        )
        self.assertIn("github.event_name == 'pull_request'", plan_android_line)
        self.assertIn("needs.plan.outputs.pr_scoped_dispatch == 'true'", plan_android_line)
        plan_android_perf_line = next(
            line for line in gate_job.splitlines() if "PLAN_ANDROID_PERF:" in line
        )
        self.assertIn("github.event_name == 'pull_request'", plan_android_perf_line)
        self.assertIn("needs.plan.outputs.pr_scoped_dispatch == 'true'", plan_android_perf_line)

    def test_plan_single_pr_android_perf_path_filtering(self) -> None:
        trigger_paths = [
            "android/foo.gradle",
            "apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/MainActivity.kt",
            "crates/bistre-ffi/src/lib.rs",
            "apps/bistre_app/lib/main.dart",
            "apps/bistre_app/lib/app/bistre_root_app_shell.dart",
            "apps/bistre_app/lib/bridge/bistre_engine.dart",
            "apps/bistre_app/lib/platform/android_host_contract.dart",
            "Cargo.lock",
            "Cargo.toml",
            "rust-toolchain.toml",
            ".github/scripts/build-android-ffi.sh",
            ".github/scripts/run-android-emulator-perf.sh",
            ".github/scripts/android_meminfo_parser.py",
        ]
        for path in trigger_paths:
            flags = {**NO_FLAGS, "touches_lockfile": path in ("Cargo.lock", "Cargo.toml", "rust-toolchain.toml")}
            pr_plan = ci_planner.plan_single_pr([path], flags)
            self.assertTrue(pr_plan["android_perf"], f"Expected android_perf for {path}")
            self.assertEqual(ci_planner.format_outputs(pr_plan)["android_perf"], "true")

        transitive_clippy_only_paths = [
            "crates/bistre-storage/src/lib.rs",
            "crates/bistre-core/src/lib.rs",
            "crates/bistre-crypto/src/lib.rs",
            "crates/bistre-protocol/src/lib.rs",
            "crates/bistre-protocol-macros/src/lib.rs",
        ]
        for path in transitive_clippy_only_paths:
            pr_plan = ci_planner.plan_single_pr([path], NO_FLAGS)
            self.assertFalse(pr_plan["android_perf"], f"Did not expect PR android_perf for {path}")
            self.assertEqual(ci_planner.format_outputs(pr_plan)["android_perf"], "false")
            self.assertTrue(pr_plan["android_clippy"], f"Expected PR android_clippy for {path}")
            self.assertEqual(ci_planner.format_outputs(pr_plan)["android_clippy"], "true")

            main_plan = ci_planner.plan_single_pr([path], NO_FLAGS, is_main_commit=True)
            self.assertFalse(main_plan["android_perf"], f"Did not expect main android_perf for {path}")
            self.assertTrue(main_plan["android_clippy"], f"Expected main android_clippy for {path}")

        skip_paths = [
            "docs/NOTES.md",
            "docs/CI_AND_RELEASE.md",
            "crates/bistre-daemon/src/main.rs",
            "crates/bistre-ipc-client/src/client.rs",
            "tools/bistre-tool/src/main.rs",
            "apps/bistre_app/lib/features/chat/markdown/code_syntax_highlighter.dart",
            "apps/bistre_app/lib/design/primitives/ink_primitives.dart",
            "apps/bistre_app/lib/platform/desktop_host.dart",
            "apps/bistre_app/test/smoke_test.dart",
            "apps/bistre_app/linux/CMakeLists.txt",
        ]
        for path in skip_paths:
            pr_plan = ci_planner.plan_single_pr([path], NO_FLAGS)
            self.assertFalse(pr_plan["android_perf"], f"Did not expect android_perf for {path}")
            self.assertEqual(ci_planner.format_outputs(pr_plan)["android_perf"], "false")
            self.assertFalse(pr_plan["android_clippy"], f"Did not expect android_clippy for {path}")
            self.assertEqual(ci_planner.format_outputs(pr_plan)["android_clippy"], "false")

    def test_plan_single_pr_desktop_ipc_crate_skips_android_perf(self) -> None:
        discovered = ci_planner.discover_workspace_crates(REPO_ROOT)
        self.assertEqual(set(discovered.keys()), set(ci_planner.DEFAULT_RUST_CRATES.keys()))
        self.assertIn("bistre-protocol-macros", ci_planner.DEFAULT_RUST_CRATES)
        self.assertNotIn("bistre-ipc-client", discovered["bistre-ffi"]["android_workspace_deps"])
        self.assertNotIn("bistre-ipc-client", discovered["bistre-core"]["android_workspace_deps"])

        for crates_graph in (None, discovered):
            ipc_plan = ci_planner.plan_single_pr(
                ["crates/bistre-ipc-client/src/client.rs"], NO_FLAGS, rust_crates=crates_graph
            )
            self.assertFalse(ipc_plan["android_perf"])
            self.assertFalse(ipc_plan["android_clippy"])
            self.assertEqual(ci_planner.format_outputs(ipc_plan)["android_perf"], "false")
            self.assertEqual(ci_planner.format_outputs(ipc_plan)["android_clippy"], "false")
            self.assertIn("rust-linux", ipc_plan["selected_jobs"])
            self.assertIn("bistre-ipc-client", ipc_plan["impacted_crates"])
            self.assertIn("bistre-core", ipc_plan["impacted_crates"])

            for transitive_path in (
                "crates/bistre-core/src/lib.rs",
                "crates/bistre-storage/src/lib.rs",
                "crates/bistre-protocol-macros/src/lib.rs",
            ):
                transitive_plan = ci_planner.plan_single_pr(
                    [transitive_path], NO_FLAGS, rust_crates=crates_graph
                )
                self.assertFalse(
                    transitive_plan["android_perf"],
                    f"Did not expect PR android_perf for {transitive_path}",
                )
                self.assertTrue(
                    transitive_plan["android_clippy"],
                    f"Expected PR android_clippy for {transitive_path}",
                )

            ffi_plan = ci_planner.plan_single_pr(
                ["crates/bistre-ffi/src/lib.rs"], NO_FLAGS, rust_crates=crates_graph
            )
            self.assertTrue(ffi_plan["android_perf"])
            self.assertTrue(ffi_plan["android_clippy"])

    def test_discover_android_feature_graph_indirect_chains_and_default_features_false(self) -> None:
        self.assertFalse(hasattr(ci_planner, "_is_desktop_only_optional_dep"))
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            crates = {
                "bistre-ffi": """
[package]
name = "bistre-ffi"
version = "0.1.0"
edition = "2024"

[features]
default = []
in-process-engine = ["dep:bistre-core"]

[dependencies]
bistre-core = { workspace = true, optional = true, default-features = false, features = ["mobile-opt"] }
""",
                "bistre-core": """
[package]
name = "bistre-core"
version = "0.1.0"
edition = "2024"

[features]
default = ["desktop-ipc", "arbitrary-off-flag"]
desktop-ipc = ["daemon-server"]
daemon-server = ["dep:bistre-ipc-client"]
arbitrary-off-flag = ["dep:unactivated-opt"]
mobile-opt = ["mobile-stage2"]
mobile-stage2 = ["dep:android-enabled-opt"]

[dependencies]
bistre-protocol = { workspace = true }
bistre-ipc-client = { workspace = true, optional = true }
unactivated-opt = { workspace = true, optional = true }
android-enabled-opt = { workspace = true, optional = true }
""",
                "bistre-daemon": """
[package]
name = "bistre-daemon"
version = "0.1.0"
edition = "2024"

[dependencies]
bistre-core = { workspace = true }
bistre-ipc-client = { workspace = true }
""",
                "bistre-protocol": '[package]\nname = "bistre-protocol"\nversion = "0.1.0"\nedition = "2024"\n',
                "bistre-ipc-client": '[package]\nname = "bistre-ipc-client"\nversion = "0.1.0"\nedition = "2024"\n[dependencies]\nbistre-protocol = { workspace = true }\n',
                "unactivated-opt": '[package]\nname = "unactivated-opt"\nversion = "0.1.0"\nedition = "2024"\n',
                "android-enabled-opt": '[package]\nname = "android-enabled-opt"\nversion = "0.1.0"\nedition = "2024"\n',
            }
            members_toml = ", ".join(f'"crates/{name}"' for name in crates)
            ws_deps_toml = "\n".join(f'{name} = {{ path = "crates/{name}" }}' for name in crates)
            (root / "Cargo.toml").write_text(
                f"[workspace]\nmembers = [{members_toml}]\n\n[workspace.dependencies]\n{ws_deps_toml}\n",
                encoding="utf-8",
            )
            for name, toml_body in crates.items():
                cdir = root / "crates" / name
                cdir.mkdir(parents=True, exist_ok=True)
                (cdir / "Cargo.toml").write_text(toml_body.lstrip(), encoding="utf-8")

            discovered = ci_planner.discover_workspace_crates(root)
            self.assertEqual(discovered["bistre-ffi"]["android_workspace_deps"], ["bistre-core"])
            self.assertEqual(
                discovered["bistre-core"]["android_workspace_deps"],
                ["android-enabled-opt", "bistre-protocol"],
            )
            self.assertIn("bistre-ipc-client", discovered["bistre-core"]["workspace_deps"])
            self.assertIn("unactivated-opt", discovered["bistre-core"]["workspace_deps"])
            self.assertEqual(discovered["bistre-daemon"]["android_workspace_deps"], [])
            self.assertEqual(discovered["bistre-ipc-client"]["android_workspace_deps"], [])

    def test_discover_android_feature_graph_weak_strong_and_renamed_dep_activations(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            crates = {
                "bistre-ffi": """
[package]
name = "bistre-ffi"
version = "0.1.0"
edition = "2024"

[features]
default = ["weak-unused?/extra", "weak-used?/enable-leaf"]
in-process-engine = ["dep:weak-used", "strong-opt/enable-strong-leaf", "dep:aliased"]

[dependencies]
weak-unused = { path = "../weak-unused", optional = true }
weak-used = { path = "../weak-used", optional = true }
strong-opt = { path = "../strong-opt", optional = true }
aliased = { package = "renamed-dep", path = "../renamed-dep", optional = true }

[build-dependencies]
build-helper = { path = "../build-helper" }

[target.'cfg(target_os = "android")'.dependencies]
android-only = { path = "../android-only" }

[target.'cfg(windows)'.dependencies]
windows-only = { path = "../windows-only" }
""",
                "weak-unused": '[package]\nname = "weak-unused"\nversion = "0.1.0"\nedition = "2024"\n[features]\nextra = []\n',
                "weak-used": """
[package]
name = "weak-used"
version = "0.1.0"
edition = "2024"

[features]
enable-leaf = ["dep:weak-leaf"]

[dependencies]
weak-leaf = { path = "../weak-leaf", optional = true }
""",
                "weak-leaf": '[package]\nname = "weak-leaf"\nversion = "0.1.0"\nedition = "2024"\n',
                "strong-opt": """
[package]
name = "strong-opt"
version = "0.1.0"
edition = "2024"

[features]
enable-strong-leaf = ["strong-leaf"]

[dependencies]
strong-leaf = { path = "../strong-leaf", optional = true }
""",
                "strong-leaf": '[package]\nname = "strong-leaf"\nversion = "0.1.0"\nedition = "2024"\n',
                "renamed-dep": '[package]\nname = "renamed-dep"\nversion = "0.1.0"\nedition = "2024"\n',
                "build-helper": '[package]\nname = "build-helper"\nversion = "0.1.0"\nedition = "2024"\n',
                "android-only": '[package]\nname = "android-only"\nversion = "0.1.0"\nedition = "2024"\n',
                "windows-only": '[package]\nname = "windows-only"\nversion = "0.1.0"\nedition = "2024"\n',
            }
            members_toml = ", ".join(f'"crates/{name}"' for name in crates)
            (root / "Cargo.toml").write_text(f"[workspace]\nmembers = [{members_toml}]\n", encoding="utf-8")
            for name, toml_body in crates.items():
                cdir = root / "crates" / name
                cdir.mkdir(parents=True, exist_ok=True)
                (cdir / "Cargo.toml").write_text(toml_body.lstrip(), encoding="utf-8")

            discovered = ci_planner.discover_workspace_crates(root)
            self.assertEqual(
                discovered["bistre-ffi"]["android_workspace_deps"],
                ["android-only", "build-helper", "renamed-dep", "strong-opt", "weak-used"],
            )
            self.assertEqual(discovered["weak-used"]["android_workspace_deps"], ["weak-leaf"])
            self.assertEqual(discovered["strong-opt"]["android_workspace_deps"], ["strong-leaf"])
            self.assertEqual(discovered["weak-unused"]["android_workspace_deps"], [])
            self.assertEqual(discovered["windows-only"]["android_workspace_deps"], [])

    def test_cfg_matches_android_target_filtering(self) -> None:
        non_android = (
            'cfg(any(windows, target_os = "linux"))',
            "cfg(windows)",
            'cfg(target_os = "macos")',
            'cfg(target_os = "linux")',
            'cfg(all(unix, not(target_os = "android")))',
            "x86_64-pc-windows-msvc",
        )
        for spec in non_android:
            self.assertFalse(ci_planner._cfg_matches_android(spec), f"Expected False for {spec}")

        android_compatible = (
            'cfg(target_os = "android")',
            "cfg(unix)",
            "cfg(not(windows))",
            'cfg(any(target_os = "android", target_os = "linux"))',
            'cfg(target_arch = "aarch64")',
            "aarch64-linux-android",
        )
        for spec in android_compatible:
            self.assertTrue(ci_planner._cfg_matches_android(spec), f"Expected True for {spec}")

    def test_ci_workflow_splits_strict_main_and_pr_ratchet_android_perf(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        plan_job = ci_text.split("  plan:\n", 1)[1].split("  guard-and-lint:\n", 1)[0]
        self.assertIn("android_perf: ${{ steps.plan.outputs.android_perf }}", plan_job)

        emu_job = ci_text.split("  android-emulator-perf:\n", 1)[1].split("  packaging-validate:\n", 1)[0]
        self.assertIn("needs.plan.outputs.android_perf == 'true'", emu_job)
        self.assertIn("github.event_name == 'pull_request'", emu_job)
        self.assertIn("needs.plan.outputs.pr_scoped_dispatch == 'true'", emu_job)
        self.assertIn('perf_mode="pr_ratchet"', emu_job)
        self.assertIn('perf_mode="strict"', emu_job)
        self.assertIn('ANDROID_PERF_RUNS="5"', emu_job)
        self.assertNotIn("ANDROID_COLD_START_HARD_FAIL_MS", emu_job)
        self.assertIn('ANDROID_COLOREDBOX_FLOOR_APK="${ci_dir}/coloredbox-floor-x86_64-release.apk"', emu_job)
        self.assertIn("android-perf-baseline-v2-", emu_job)
        self.assertIn("android-perf.json", emu_job)

        gate_job = ci_text.split("  ci-gate:\n", 1)[1]
        plan_perf_line = next(
            line for line in gate_job.splitlines() if "PLAN_ANDROID_PERF:" in line
        )
        self.assertIn("needs.plan.outputs.android_perf == 'true'", plan_perf_line)
        self.assertIn("github.event_name == 'pull_request'", plan_perf_line)
        self.assertIn("needs.plan.outputs.pr_scoped_dispatch == 'true'", plan_perf_line)

        docs_text = (REPO_ROOT / "docs/CI_AND_RELEASE.md").read_text(encoding="utf-8")
        self.assertIn("coloredbox_delta_hard_fail_ms = 150", docs_text)
        self.assertIn("main_best_delta_ms", docs_text)
        self.assertIn("350 ms", docs_text)
        self.assertIn("arm64-v8a", docs_text)
        self.assertIn("900 ms", docs_text)
        self.assertIn("ColoredBox", docs_text)

    def test_ci_workflow_runs_android_rust_clippy_on_rust_prs(self) -> None:
        for path in (
            "crates/bistre-core/src/lib.rs",
            "crates/bistre-crypto/src/lib.rs",
            "crates/bistre-storage/src/lib.rs",
            "crates/bistre-protocol/src/lib.rs",
        ):
            pr_plan = ci_planner.plan_single_pr([path], NO_FLAGS)
            outputs = ci_planner.format_outputs(pr_plan)
            self.assertEqual(
                outputs["android_clippy"],
                "true",
                f"Expected android_clippy=true on PR touching {path}",
            )
            self.assertEqual(
                outputs["android_perf"],
                "false",
                f"Expected android_perf=false on PR touching {path}",
            )
            self.assertEqual(outputs["rust_linux"], "true")

        ffi_plan = ci_planner.plan_single_pr(["crates/bistre-ffi/src/lib.rs"], NO_FLAGS)
        ffi_outputs = ci_planner.format_outputs(ffi_plan)
        self.assertEqual(ffi_outputs["android_clippy"], "true")
        self.assertEqual(ffi_outputs["android_perf"], "true")

        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        plan_job = ci_text.split("  plan:\n", 1)[1].split("  guard-and-lint:\n", 1)[0]
        self.assertIn("android_clippy: ${{ steps.plan.outputs.android_clippy }}", plan_job)

        rust_lint_android_job = ci_text.split("  rust-lint-android:\n", 1)[1].split("  rust-lint-windows:\n", 1)[0]
        self.assertIn("if: needs.plan.outputs.android_clippy == 'true'", rust_lint_android_job)
        self.assertIn("components: clippy", rust_lint_android_job)
        self.assertIn("target: x86_64-linux-android", rust_lint_android_job)
        self.assertIn("cache-shared-key: rust-lint-android-v1-ubuntu-24.04", rust_lint_android_job)
        self.assertIn("android-sdk-v3-", rust_lint_android_job)
        self.assertNotIn("actions/cache/save@", rust_lint_android_job)
        self.assertIn("x86_64-linux-android29-clang", rust_lint_android_job)
        self.assertIn("AR_x86_64_linux_android", rust_lint_android_job)
        self.assertIn("CARGO_TARGET_X86_64_LINUX_ANDROID_LINKER", rust_lint_android_job)
        self.assertIn("provision-android-sdk.sh", rust_lint_android_job)
        self.assertIn(
            "cargo clippy --locked --target x86_64-linux-android -p bistre-crypto -p bistre-core -p bistre-ffi --features bistre-ffi/in-process-engine -- -D warnings",
            rust_lint_android_job,
        )
        self.assertIn('run_par_gate "clippy_android" "Android Rust Clippy (x86_64)"', rust_lint_android_job)
        self.assertIn('emit_par "clippy_android"', rust_lint_android_job)

        emu_job = ci_text.split("  android-emulator-perf:\n", 1)[1].split("  packaging-validate:\n", 1)[0]
        self.assertNotIn("Run Clippy for Android code paths (x86_64)", emu_job)
        self.assertIn("id: android-ffi-x64-cache", emu_job)
        self.assertIn("bistre-ffi-android-x64-v1-", emu_job)
        self.assertIn("if: steps.android-ffi-x64-cache.outputs.cache-hit != 'true'", emu_job)
        self.assertIn("ANDROID_FFI_X64_CACHE_HIT: ${{ steps.android-ffi-x64-cache.outputs.cache-hit }}", emu_job)
        self.assertIn("Using cached Android x86_64 libbistre_ffi.so:", emu_job)
        self.assertIn("Save cached Android x86_64 libbistre_ffi library on main", emu_job)
        self.assertIn("components: rust-src", emu_job)
        self.assertIn("cache-shared-key: android-x64-v2", emu_job)
        save_if_line = next(line for line in emu_job.splitlines() if "cache-save-if:" in line)
        self.assertIn("github.ref == 'refs/heads/main'", save_if_line)
        self.assertIn("github.event_name == 'push'", save_if_line)
        self.assertIn("github.event_name == 'schedule'", save_if_line)
        self.assertIn("github.event_name == 'workflow_dispatch'", save_if_line)

        expected_floor_key = (
            "coloredbox-floor-apk-v1-${{ runner.os }}-flutter${{ env.FLUTTER_VERSION }}"
            "-api${{ env.ANDROID_COMPILE_SDK }}-ndk${{ env.ANDROID_NDK_VERSION }}"
            "-${{ hashFiles('apps/bistre_app/android/gradle/wrapper/gradle-wrapper.properties') }}"
        )
        self.assertEqual(emu_job.count(expected_floor_key), 2)
        self.assertIn("id: coloredbox-floor-cache", emu_job)
        self.assertIn("COLOREDBOX_FLOOR_CACHE_HIT: ${{ steps.coloredbox-floor-cache.outputs.cache-hit }}", emu_job)
        self.assertIn('Using cached ColoredBox floor APK:', emu_job)
        self.assertIn("Save cached ColoredBox floor APK on main", emu_job)
        build_step_idx = emu_job.index("Build Android x86_64 emulator release APK")
        build_step = emu_job[build_step_idx:].split("      - name: Save cached Android x86_64 libbistre_ffi library on main", 1)[0]
        self.assertIn(': > "$gates_tsv"', build_step)
        self.assertIn(': > "$fail_log"', build_step)
        self.assertIn('ANDROID_EMU_USE_RUNNING="1"', build_step)

    def test_plan_single_pr_callgrind_core_crate_routing(self) -> None:
        trigger_paths = [
            "crates/bistre-core/src/lib.rs",
            "crates/bistre-storage/src/lib.rs",
            "crates/bistre-protocol/src/lib.rs",
            ".guard/callgrind_baseline.json",
        ]
        for path in trigger_paths:
            pr_plan = ci_planner.plan_single_pr([path], NO_FLAGS)
            self.assertTrue(pr_plan["rust_callgrind"], f"Expected rust_callgrind for {path}")
            self.assertIn("rust-linux", pr_plan["selected_jobs"])
            self.assertEqual(ci_planner.format_outputs(pr_plan)["rust_callgrind"], "true")

        skip_paths = [
            "docs/NOTES.md",
            "apps/bistre_app/lib/main.dart",
            "crates/bistre-daemon/src/main.rs",
        ]
        for path in skip_paths:
            pr_plan = ci_planner.plan_single_pr([path], NO_FLAGS)
            self.assertFalse(pr_plan["rust_callgrind"], f"Did not expect rust_callgrind for {path}")
            self.assertEqual(ci_planner.format_outputs(pr_plan)["rust_callgrind"], "false")

    def test_ci_workflow_gates_callgrind_on_core_crate_pull_requests(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        plan_job = ci_text.split("  plan:\n", 1)[1].split("  guard-and-lint:\n", 1)[0]
        self.assertIn("rust_callgrind: ${{ steps.plan.outputs.rust_callgrind }}", plan_job)

        bench_job = ci_text.split("  rust-bench-stress:\n", 1)[1].split("  ci-gate:\n", 1)[0]
        self.assertIn("needs.plan.outputs.rust_callgrind == 'true'", bench_job)
        self.assertIn("github.event_name == 'pull_request'", bench_job)
        self.assertIn("needs.plan.outputs.pr_scoped_dispatch == 'true'", bench_job)
        self.assertIn("cache-shared-key: rust-callgrind-v1-ubuntu-24.04", bench_job)
        self.assertIn('cache-workspace-crates: "false"', bench_job)
        self.assertNotIn("rust-fortress-v5-ubuntu-24.04", bench_job)
        self.assertIn("key: mold-valgrind-debs-v1-${{ runner.os }}-ubuntu-24.04", bench_job)
        self.assertIn('sudo dpkg -i "${debs_dir}/"*.deb', bench_job)

        save_if_line = next(
            line for line in bench_job.splitlines() if "cache-save-if:" in line
        )
        self.assertIn("github.ref == 'refs/heads/main'", save_if_line)
        self.assertNotIn("pull_request", save_if_line)

        callgrind_step, stress_step = bench_job.split(
            "      - name: Run bounded-memory cgroup stress check (main, merge_group, schedule)\n",
            1,
        )
        self.assertIn("      - name: Run Linux Callgrind Ir benchmark\n", callgrind_step)
        self.assertIn("cap_pct = 3.0", callgrind_step)
        stress_if_line = stress_step.splitlines()[0].strip()
        self.assertIn("github.event_name == 'schedule'", stress_if_line)
        self.assertIn("github.event_name == 'merge_group'", stress_if_line)
        self.assertIn("github.ref == 'refs/heads/main'", stress_if_line)
        self.assertIn("needs.plan.outputs.pr_scoped_dispatch != 'true'", stress_if_line)
        self.assertNotIn("pull_request", stress_if_line)
        self.assertIn("stress_contention", stress_step)
        self.assertIn("office_text_alloc", stress_step)
        self.assertIn("target/debug", stress_step)

        gate_job = ci_text.split("  ci-gate:\n", 1)[1]
        plan_bench_line = next(
            line for line in gate_job.splitlines() if "PLAN_BENCH_STRESS:" in line
        )
        self.assertIn("needs.plan.outputs.rust_callgrind == 'true'", plan_bench_line)
        self.assertIn("github.event_name == 'pull_request'", plan_bench_line)
        self.assertIn("needs.plan.outputs.pr_scoped_dispatch == 'true'", plan_bench_line)

    def test_ci_workflow_push_main_callgrind_only_and_release_bistre_tool(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")

        bench_job = ci_text.split("  rust-bench-stress:\n", 1)[1].split("  ci-gate:\n", 1)[0]
        bench_if = next(
            line.split("if:", 1)[1].strip()
            for line in bench_job.splitlines()
            if line.strip().startswith("if:")
        )
        gate_job = ci_text.split("  ci-gate:\n", 1)[1]
        plan_bench_expr = next(
            line.split("PLAN_BENCH_STRESS:", 1)[1].strip()
            for line in gate_job.splitlines()
            if "PLAN_BENCH_STRESS:" in line
        )
        self.assertEqual(plan_bench_expr, f"${{{{ {bench_if} }}}}")
        self.assertIn(
            "(github.event_name == 'push' && github.ref == 'refs/heads/main')",
            bench_if,
        )

        save_debs_block = bench_job.split(
            "      - name: Save cached mold and valgrind packages on main\n", 1
        )[1].splitlines()[0]
        save_rust_line = next(
            line for line in bench_job.splitlines() if "cache-save-if:" in line
        )
        install_tools_line = next(
            line for line in bench_job.splitlines() if "install-tools:" in line
        )
        stress_if_line = bench_job.split(
            "      - name: Run bounded-memory cgroup stress check (main, merge_group, schedule)\n",
            1,
        )[1].splitlines()[0]

        self.assertIn("github.event_name == 'push'", save_debs_block)
        self.assertIn("github.event_name == 'push'", save_rust_line)
        self.assertNotIn("github.event_name == 'push'", install_tools_line)
        self.assertNotIn("github.event_name == 'push'", stress_if_line)
        self.assertIn("github.event_name == 'workflow_dispatch'", stress_if_line)

        guard_job = ci_text.split("  guard-and-lint:\n", 1)[1].split("  dart-lint:\n", 1)[0]
        self.assertIn("cargo build --locked --release -p bistre-tool", guard_job)
        self.assertIn("cargo test --locked --release -p bistre-tool", guard_job)
        self.assertNotIn("cargo test --locked -p bistre-tool", guard_job)

    def test_plan_single_pr_packaging_and_lockfiles(self) -> None:
        pkg_file = "packaging/linux/dev.bistre.bistre_app.metainfo.xml"
        self.assertEqual(
            ci_planner.plan_single_pr([pkg_file], NO_FLAGS)["selected_jobs"],
            ["guard-and-lint", "flutter-desktop-linux"],
        )
        main_pkg = ci_planner.plan_single_pr([pkg_file], NO_FLAGS, is_main_commit=True)
        self.assertEqual(
            main_pkg["selected_jobs"],
            [
                "guard-and-lint",
                "packaging-validate",
                "flutter-desktop-linux",
                "flutter-desktop-windows",
            ],
        )

        lock_flags = {**NO_FLAGS, "touches_lockfile": True}
        pr_lock = ci_planner.plan_single_pr(["Cargo.lock"], lock_flags)
        self.assertIn("workflow-security", pr_lock["selected_jobs"])
        self.assertIn("rust-linux", pr_lock["selected_jobs"])
        self.assertIn("ffi-roundtrip", pr_lock["selected_jobs"])
        self.assertTrue(pr_lock["rust_full_workspace"])

        main_lock = ci_planner.plan_single_pr(["Cargo.lock"], lock_flags, is_main_commit=True)
        self.assertEqual(main_lock["selected_jobs"], ci_planner.ALL_JOBS)

    def test_ui_golden_gate_triggers_on_test_goldens_without_bypass(self) -> None:
        for golden_path in (
            "apps/bistre_app/test/goldens/linux/settings-agent.png",
            "test/goldens/linux/custom.png",
        ):
            plan = ci_planner.plan_single_pr([golden_path], NO_FLAGS)
            self.assertIn(
                "flutter-test-linux",
                plan["selected_jobs"],
                f"Expected flutter-test-linux for {golden_path}",
            )
            self.assertEqual(ci_planner.format_outputs(plan)["flutter"], "true")

        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        planner_text = (SCRIPTS_DIR / "ci_planner.py").read_text(encoding="utf-8")
        goldens_job = ci_text.split("  flutter-goldens:\n", 1)[1].split("  flutter-desktop:\n", 1)[0]
        self.assertIn("needs.plan.outputs.flutter == 'true'", goldens_job)
        gate_job = ci_text.split("  ci-gate:\n", 1)[1]
        self.assertIn('optional flutter-goldens "$PLAN_FLUTTER" "$RES_FLUTTER_GOLDENS"', gate_job)
        self.assertIn('("flutter-goldens", os.environ.get("PLAN_FLUTTER") == "true"', gate_job)
        self.assertNotIn("[no-visual-change]", ci_text)
        self.assertNotIn("[no-visual-change]", planner_text)

    def test_plan_single_pr_docs_and_github_scripts(self) -> None:
        self.assertEqual(ci_planner.plan_single_pr(["docs/NOTES.md"], NO_FLAGS)["selected_jobs"], [])
        self.assertEqual(
            ci_planner.plan_single_pr(["docs/ARCHITECTURE.md"], NO_FLAGS)["selected_jobs"],
            ["guard-and-lint"],
        )
        self.assertEqual(
            ci_planner.plan_single_pr(["docs/CI_AND_RELEASE.md"], NO_FLAGS)["selected_jobs"],
            ["guard-and-lint", "workflow-security"],
        )

        test_plan = ci_planner.plan_single_pr([".github/scripts/test_ci_scripts.py"], NO_FLAGS)
        self.assertEqual(test_plan["selected_jobs"], ["guard-and-lint", "workflow-security"])
        self.assertFalse(test_plan["dart_guard"])
        self.assertFalse(test_plan["rust_full_workspace"])

        retry_main = ci_planner.plan_single_pr(
            [".github/scripts/with-download-retry.sh"], NO_FLAGS, is_main_commit=True
        )
        self.assertEqual(retry_main["selected_jobs"], ci_planner.ALL_JOBS)

        unknown_main = ci_planner.plan_single_pr(
            [".github/scripts/unregistered.sh"], NO_FLAGS, is_main_commit=True
        )
        self.assertEqual(unknown_main["selected_jobs"], ci_planner.ALL_JOBS)

    def test_all_github_scripts_are_mapped_in_github_script_jobs(self) -> None:
        unmapped = []
        for path in sorted(SCRIPTS_DIR.rglob("*")):
            if path.is_dir():
                continue
            rel_parts = path.relative_to(SCRIPTS_DIR).parts
            if "__pycache__" in rel_parts or path.suffix == ".pyc":
                continue
            rel_path = f".github/scripts/{path.relative_to(SCRIPTS_DIR).as_posix()}"
            if rel_path == ".github/scripts/ci_planner.py":
                continue
            if rel_path not in ci_planner.GITHUB_SCRIPT_JOBS:
                unmapped.append(rel_path)
        self.assertEqual(
            unmapped,
            [],
            f"Unmapped scripts under .github/scripts/ (add to GITHUB_SCRIPT_JOBS): {unmapped}",
        )

        for script_path in (
            ".github/scripts/prune_caches.py",
            ".github/scripts/test_prune_caches.py",
        ):
            plan = ci_planner.plan_single_pr([script_path], NO_FLAGS)
            self.assertEqual(plan["selected_jobs"], ["guard-and-lint", "workflow-security"])
            self.assertFalse(plan["dart_guard"])
            self.assertFalse(plan["rust_full_workspace"])

        gradle_script = ".github/scripts/gradle-maven-mirror.init.gradle.kts"
        gradle_pr_plan = ci_planner.plan_single_pr(
            [gradle_script], NO_FLAGS, is_main_commit=False
        )
        self.assertEqual(
            gradle_pr_plan["selected_jobs"],
            ["guard-and-lint", "workflow-security", "android-arm64-16kb"],
        )
        self.assertFalse(gradle_pr_plan["dart_guard"])
        self.assertFalse(gradle_pr_plan["rust_full_workspace"])

        gradle_main_plan = ci_planner.plan_single_pr(
            [gradle_script], NO_FLAGS, is_main_commit=True
        )
        self.assertEqual(
            gradle_main_plan["selected_jobs"],
            [
                "guard-and-lint",
                "workflow-security",
                "flutter-desktop-linux",
                "flutter-desktop-windows",
                "android-arm64-16kb",
            ],
        )
        self.assertFalse(gradle_main_plan["dart_guard"])
        self.assertFalse(gradle_main_plan["rust_full_workspace"])

    def test_inspect_git_diff_flags_lockfile_and_ffi_abi(self) -> None:
        lock_flags = ci_planner.inspect_git_diff_flags("", "", ["pubspec.lock"])
        self.assertTrue(lock_flags["touches_lockfile"])
        self.assertFalse(lock_flags["touches_ffi_abi"])

        ffi_flags = ci_planner.inspect_git_diff_flags(
            "", "", ["apps/bistre_app/lib/bridge/frb_generated.dart"]
        )
        self.assertFalse(ffi_flags["touches_lockfile"])
        self.assertTrue(ffi_flags["touches_ffi_abi"])

        with tempfile.TemporaryDirectory() as td:
            repo = pathlib.Path(td)

            def git(*args: str) -> str:
                return subprocess.check_output(
                    ["git", *args], cwd=repo, text=True, stderr=subprocess.DEVNULL
                ).strip()

            git("init")
            src = repo / "crates/bistre-core/src/sample.rs"
            src.parent.mkdir(parents=True, exist_ok=True)
            src.write_text("fn internal() {}\n", encoding="utf-8")
            git("add", ".")
            git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-m", "base")
            base_sha = git("rev-parse", "HEAD")

            src.write_text("#[frb]\npub fn exported() {}\n", encoding="utf-8")
            git("add", ".")
            git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-m", "head")
            head_sha = git("rev-parse", "HEAD")

            diff_flags = ci_planner.inspect_git_diff_flags(
                base_sha, head_sha, ["crates/bistre-core/src/sample.rs"], repo_root=repo
            )
            self.assertTrue(diff_flags["touches_public_api"])
            self.assertTrue(diff_flags["touches_ffi_abi"])

    def test_all_ci_workflow_jobs_are_mapped_in_planner(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        spans = ci_planner.parse_ci_workflow_job_spans(ci_text)
        self.assertIsNotNone(spans)
        assert spans is not None
        known = set(ci_planner.CI_WORKFLOW_JOB_MAP.keys()) | ci_planner.CI_WORKFLOW_GLOBAL_JOBS
        self.assertEqual(set(spans.keys()) - known, set())
        self.assertEqual(known - set(spans.keys()), set())

    def test_ci_workflow_diff_hunk_scoping_and_fallbacks(self) -> None:
        base_workflow = (
            "name: CI\n"
            "on:\n"
            "  push:\n"
            "    branches: [main]\n"
            "env:\n"
            "  RUST_VERSION: '1.100.0'\n"
            "jobs:\n"
            "  plan:\n"
            "    runs-on: ubuntu-24.04\n"
            "    steps:\n"
            "      - run: echo plan\n"
            "  flutter-desktop:\n"
            "    runs-on: ubuntu-24.04\n"
            "    steps:\n"
            "      - run: echo desktop-build\n"
            "      - run: echo desktop-flags\n"
            "  android-apk-verify:\n"
            "    runs-on: ubuntu-24.04\n"
            "    steps:\n"
            "      - run: echo apk-verify\n"
            "  android-emulator-perf:\n"
            "    runs-on: ubuntu-24.04\n"
            "    steps:\n"
            "      - run: echo emu-perf\n"
            "  ci-gate:\n"
            "    runs-on: ubuntu-24.04\n"
            "    steps:\n"
            "      - run: echo gate\n"
        )

        def run_case(mutated_text: str, *, is_main_commit: bool = False) -> tuple[dict, dict]:
            with tempfile.TemporaryDirectory() as td:
                repo = pathlib.Path(td)

                def git(*args: str) -> str:
                    return subprocess.check_output(
                        ["git", *args], cwd=repo, text=True, stderr=subprocess.DEVNULL
                    ).strip()

                git("init")
                wf = repo / ".github/workflows/ci.yml"
                wf.parent.mkdir(parents=True, exist_ok=True)
                wf.write_text(base_workflow, encoding="utf-8")
                git("add", ".")
                git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-m", "base")
                base_sha = git("rev-parse", "HEAD")

                wf.write_text(mutated_text, encoding="utf-8")
                git("add", ".")
                git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-m", "head")
                head_sha = git("rev-parse", "HEAD")

                flags = ci_planner.inspect_git_diff_flags(
                    base_sha,
                    head_sha,
                    [".github/workflows/ci.yml"],
                    repo_root=repo,
                    is_main_commit=is_main_commit,
                )
                plan = ci_planner.plan_single_pr(
                    [".github/workflows/ci.yml"], flags, is_main_commit=is_main_commit
                )
                return plan, ci_planner.format_outputs(plan)

        # Simulate PR #969: editing only flutter-desktop in ci.yml.
        desktop_edit = base_workflow.replace("echo desktop-flags", "echo desktop-flags-v2")
        pr_plan, pr_out = run_case(desktop_edit, is_main_commit=False)
        self.assertEqual(pr_out["android"], "false")
        self.assertEqual(pr_out["android_perf"], "false")
        self.assertEqual(
            pr_plan["selected_jobs"],
            ["guard-and-lint", "workflow-security", "flutter-desktop-linux", "flutter-desktop-windows"],
        )

        main_plan, main_out = run_case(desktop_edit, is_main_commit=True)
        self.assertEqual(main_out["android"], "false")
        self.assertEqual(main_out["android_perf"], "false")
        self.assertEqual(
            main_plan["selected_jobs"],
            ["guard-and-lint", "workflow-security", "flutter-desktop-linux", "flutter-desktop-windows"],
        )

        # Deletion-only hunk inside flutter-desktop stays scoped.
        desktop_delete = base_workflow.replace("      - run: echo desktop-flags\n", "")
        del_plan, del_out = run_case(desktop_delete, is_main_commit=True)
        self.assertEqual(del_out["android"], "false")
        self.assertEqual(del_out["android_perf"], "false")
        self.assertEqual(
            del_plan["selected_jobs"],
            ["guard-and-lint", "workflow-security", "flutter-desktop-linux", "flutter-desktop-windows"],
        )

        # Editing android-apk-verify or android-emulator-perf enables android and android_perf on PRs.
        for old_str, new_str in (
            ("echo apk-verify", "echo apk-verify-v2"),
            ("echo emu-perf", "echo emu-perf-v2"),
        ):
            _, android_out = run_case(base_workflow.replace(old_str, new_str), is_main_commit=False)
            self.assertEqual(android_out["android"], "true")
            self.assertEqual(android_out["android_perf"], "true")

        # Global env:, plan, ci-gate, deletion in env:, and unmapped job fall back to ALL_JOBS.
        fallback_variants = (
            base_workflow.replace("RUST_VERSION: '1.100.0'", "RUST_VERSION: '1.101.0'"),
            base_workflow.replace("  RUST_VERSION: '1.100.0'\n", ""),
            base_workflow.replace("echo plan", "echo plan-v2"),
            base_workflow.replace("echo gate", "echo gate-v2"),
            base_workflow + "  unmapped-job:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: echo x\n",
        )
        for variant in fallback_variants:
            fb_main, fb_main_out = run_case(variant, is_main_commit=True)
            self.assertEqual(fb_main["selected_jobs"], ci_planner.ALL_JOBS)
            self.assertEqual(fb_main_out["android"], "true")
            self.assertEqual(fb_main_out["android_perf"], "true")

            _, fb_pr_out = run_case(variant, is_main_commit=False)
            self.assertEqual(fb_pr_out["android"], "true")
            self.assertEqual(fb_pr_out["android_perf"], "true")

        # Missing diff SHAs fail closed to ALL_JOBS and full Android checks.
        missing_flags = ci_planner.inspect_git_diff_flags("", "", [".github/workflows/ci.yml"])
        self.assertIsNone(missing_flags["ci_workflow_jobs"])
        missing_main = ci_planner.plan_single_pr(
            [".github/workflows/ci.yml"], missing_flags, is_main_commit=True
        )
        self.assertEqual(missing_main["selected_jobs"], ci_planner.ALL_JOBS)
        self.assertTrue(missing_main["android_perf"])

    def test_main_commit_android_perf_scoping_and_full_matrix_events(self) -> None:
        for desktop_path in (
            "crates/bistre-daemon/src/main.rs",
            "apps/bistre_app/lib/platform/desktop_host.dart",
        ):
            plan = ci_planner.plan_single_pr([desktop_path], NO_FLAGS, is_main_commit=True)
            self.assertFalse(plan["android_perf"], f"Expected android_perf=False for {desktop_path}")
            self.assertEqual(ci_planner.format_outputs(plan)["android_perf"], "false")

        for android_path in (
            "crates/bistre-ffi/src/lib.rs",
            "apps/bistre_app/lib/main.dart",
        ):
            plan = ci_planner.plan_single_pr([android_path], NO_FLAGS, is_main_commit=True)
            self.assertTrue(plan["android_perf"], f"Expected android_perf=True for {android_path}")
            self.assertEqual(ci_planner.format_outputs(plan)["android_perf"], "true")

        self.assertFalse(ci_planner.should_plan_selectively("schedule", "refs/heads/main"))
        self.assertFalse(ci_planner.should_plan_selectively("merge_group", "refs/heads/main"))
        self.assertFalse(
            ci_planner.should_plan_selectively("workflow_dispatch", "refs/heads/main", full=True)
        )

        for cli_args in (
            ["--event", "schedule", "--ref", "refs/heads/main"],
            ["--event", "workflow_dispatch", "--ref", "refs/heads/main", "--full"],
        ):
            proc = subprocess.run(
                [sys.executable, str(SCRIPTS_DIR / "ci_planner.py"), *cli_args],
                cwd=REPO_ROOT,
                check=True,
                capture_output=True,
                text=True,
            )
            payload = json.loads(proc.stdout)
            self.assertEqual(payload["plan"]["selected_jobs"], ci_planner.ALL_JOBS)
            self.assertTrue(payload["plan"]["android_perf"])
            self.assertEqual(payload["outputs"]["android_perf"], "true")

    def test_cargo_manifest_and_lock_android_perf_scoping(self) -> None:
        base_cargo_toml = (
            "[workspace]\n"
            'resolver = "3"\n'
            "members = [\n"
            '  "crates/bistre-core",\n'
            '  "crates/bistre-ffi",\n'
            '  "crates/bistre-daemon",\n'
            '  "tools/bistre-tool",\n'
            "]\n\n"
            "[workspace.dependencies]\n"
            'serde = "1.0"\n'
            'windows-sys = { version = "0.61", features = ["Win32_Foundation"] }\n\n'
            "[profile.dev.package.bistre-tool]\n"
            "opt-level = 2\n\n"
            "[profile.release]\n"
            "opt-level = 3\n\n"
            "[profile.release-daemon]\n"
            'opt-level = "z"\n'
        )
        base_cargo_lock = (
            "version = 4\n\n"
            "[[package]]\n"
            'name = "bistre-core"\n'
            'version = "2.8.0"\n'
            'dependencies = ["serde"]\n\n'
            "[[package]]\n"
            'name = "bistre-ffi"\n'
            'version = "2.8.0"\n'
            'dependencies = ["bistre-core"]\n\n'
            "[[package]]\n"
            'name = "bistre-daemon"\n'
            'version = "2.8.0"\n'
            'dependencies = ["bistre-core", "daemon-only-dep"]\n\n'
            "[[package]]\n"
            'name = "bistre-tool"\n'
            'version = "2.8.0"\n'
            'dependencies = ["tool-only-dep"]\n\n'
            "[[package]]\n"
            'name = "daemon-only-dep"\n'
            'version = "1.0.0"\n\n'
            "[[package]]\n"
            'name = "tool-only-dep"\n'
            'version = "1.0.0"\n\n'
            "[[package]]\n"
            'name = "serde"\n'
            'version = "1.0.0"\n'
        )

        def run_cargo_diff(
            rel_path: str,
            new_text: str,
            *,
            is_main_commit: bool = False,
        ) -> tuple[dict, dict]:
            with tempfile.TemporaryDirectory() as td:
                repo = pathlib.Path(td)

                def git(*args: str) -> str:
                    return subprocess.check_output(
                        ["git", *args], cwd=repo, text=True, stderr=subprocess.DEVNULL
                    ).strip()

                git("init")
                (repo / "Cargo.toml").write_text(base_cargo_toml, encoding="utf-8")
                (repo / "Cargo.lock").write_text(base_cargo_lock, encoding="utf-8")
                git("add", ".")
                git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-m", "base")
                base_sha = git("rev-parse", "HEAD")

                (repo / rel_path).write_text(new_text, encoding="utf-8")
                git("add", ".")
                git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-m", "head")
                head_sha = git("rev-parse", "HEAD")

                flags = ci_planner.inspect_git_diff_flags(
                    base_sha,
                    head_sha,
                    [rel_path],
                    repo_root=repo,
                    is_main_commit=is_main_commit,
                )
                plan = ci_planner.plan_single_pr([rel_path], flags, is_main_commit=is_main_commit)
                return plan, ci_planner.format_outputs(plan)

        # Desktop-only Cargo.toml edits skip android_perf on both PR and main.
        for toml_mut in (
            base_cargo_toml.replace('[profile.release-daemon]\nopt-level = "z"', '[profile.release-daemon]\nopt-level = "s"'),
            base_cargo_toml.replace("[profile.dev.package.bistre-tool]\nopt-level = 2", "[profile.dev.package.bistre-tool]\nopt-level = 3"),
            base_cargo_toml.replace('windows-sys = { version = "0.61", features = ["Win32_Foundation"] }', 'windows-sys = { version = "0.62", features = ["Win32_Foundation"] }'),
        ):
            for is_main in (False, True):
                plan, out = run_cargo_diff("Cargo.toml", toml_mut, is_main_commit=is_main)
                self.assertFalse(plan["android_perf"])
                self.assertEqual(out["android_perf"], "false")

        # Shared or Android-impacting Cargo.toml edits enable android_perf.
        for toml_mut in (
            base_cargo_toml.replace('serde = "1.0"', 'serde = "1.1"'),
            base_cargo_toml.replace("[profile.release]\nopt-level = 3", "[profile.release]\nopt-level = 2"),
        ):
            plan, out = run_cargo_diff("Cargo.toml", toml_mut, is_main_commit=False)
            self.assertTrue(plan["android_perf"])
            self.assertEqual(out["android_perf"], "true")

        # Desktop-only Cargo.lock edits (bistre-daemon, bistre-tool, or their exclusive deps) skip android_perf.
        for lock_mut in (
            base_cargo_lock.replace('name = "bistre-daemon"\nversion = "2.8.0"', 'name = "bistre-daemon"\nversion = "2.8.1"'),
            base_cargo_lock.replace('name = "bistre-tool"\nversion = "2.8.0"', 'name = "bistre-tool"\nversion = "2.8.1"'),
            base_cargo_lock.replace('name = "daemon-only-dep"\nversion = "1.0.0"', 'name = "daemon-only-dep"\nversion = "1.0.1"'),
        ):
            for is_main in (False, True):
                plan, out = run_cargo_diff("Cargo.lock", lock_mut, is_main_commit=is_main)
                self.assertFalse(plan["android_perf"])
                self.assertEqual(out["android_perf"], "false")

        # Android/FFI or shared dependency Cargo.lock edits enable android_perf.
        for lock_mut in (
            base_cargo_lock.replace('name = "bistre-ffi"\nversion = "2.8.0"', 'name = "bistre-ffi"\nversion = "2.8.1"'),
            base_cargo_lock.replace('name = "serde"\nversion = "1.0.0"', 'name = "serde"\nversion = "1.0.1"'),
        ):
            plan, out = run_cargo_diff("Cargo.lock", lock_mut, is_main_commit=False)
            self.assertTrue(plan["android_perf"])
            self.assertEqual(out["android_perf"], "true")

        # Missing git diff SHAs fail closed to android_perf=True for root Cargo manifests.
        for rel_path in ("Cargo.toml", "Cargo.lock"):
            missing = ci_planner.inspect_git_diff_flags("", "", [rel_path])
            self.assertTrue(missing["cargo_affects_android_perf"])
            plan = ci_planner.plan_single_pr([rel_path], missing)
            self.assertTrue(plan["android_perf"])

    def test_ci_planner_static_repo_paths_exist(self) -> None:
        discovered = ci_planner.discover_workspace_crates(REPO_ROOT)
        for cname, info in ci_planner.DEFAULT_RUST_CRATES.items():
            self.assertTrue((REPO_ROOT / info["rel_dir"]).is_dir(), f"Missing {cname} rel_dir")
            self.assertNotIn("platform_cfg_files", info)
        for info in discovered.values():
            self.assertNotIn("platform_cfg_files", info)
        self.assertNotIn(
            "touches_platform_cfg",
            ci_planner.inspect_git_diff_flags("", "", ["crates/bistre-core/src/lib.rs"]),
        )

        for kt_path in ci_planner.ANDROID_KOTLIN_SERVICE_FILES:
            self.assertTrue((REPO_ROOT / kt_path).is_file(), f"Missing Kotlin file: {kt_path}")

        for script_path in ci_planner.GITHUB_SCRIPT_JOBS:
            self.assertTrue((REPO_ROOT / script_path).is_file(), f"Missing script: {script_path}")

        for trigger_path in ci_planner.WORKFLOW_SECURITY_TRIGGER_FILES:
            self.assertTrue(
                (REPO_ROOT / trigger_path).is_file(),
                f"Missing workflow-security trigger file: {trigger_path}",
            )

        prefixes = ("apps/", "crates/", "packaging/", "tools/", "docs/", "l10n/", ".github/", ".config/", ".cargo/")
        tree = ast.parse((SCRIPTS_DIR / "ci_planner.py").read_text(encoding="utf-8"))
        for node in ast.walk(tree):
            if isinstance(node, ast.Constant) and isinstance(node.value, str) and node.value.startswith(prefixes):
                target = REPO_ROOT / node.value.rstrip("/")
                exists = target.is_dir() if node.value.endswith("/") else target.exists()
                self.assertTrue(exists, f"Stale path literal in ci_planner.py: {node.value!r}")


def _extract_automerge_run_script(workflow_text: str) -> str:
    lines = workflow_text.splitlines()
    start = next(i for i, line in enumerate(lines) if line.strip() == "run: |") + 1
    body: list[str] = []
    for line in lines[start:]:
        if line and not line.startswith(" " * 10):
            break
        body.append(line[10:] if line.startswith(" " * 10) else "")
    return "\n".join(body) + "\n"


def _extract_yaml_block(workflow_text: str, key: str) -> dict[str, str]:
    lines = workflow_text.splitlines()
    start = next(i for i, line in enumerate(lines) if line.strip() == f"{key}:") + 1
    entries: dict[str, str] = {}
    for line in lines[start:]:
        if line and not line.startswith("  "):
            break
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or ":" not in stripped:
            continue
        k, v = stripped.split(":", 1)
        entries[k.strip()] = v.split("#", 1)[0].strip()
    return entries


def _make_stub_pr(
    number: int,
    head_ref: str = "stitch/test-pr",
    head_sha: str = "abc1234",
    author: str = "bot",
    draft: bool = False,
    state: str = "open",
    base_ref: str = "main",
    head_repo: str = "baros4294/bistre",
) -> dict[str, object]:
    return {
        "number": number,
        "state": state,
        "draft": draft,
        "base": {"ref": base_ref},
        "head": {"ref": head_ref, "sha": head_sha, "repo": {"full_name": head_repo}},
        "user": {"login": author},
    }


def _run_automerge_with_stub_gh(
    script: str,
    automerge_token: str,
    fallback_token: str,
    merge_outcomes: list[tuple[int, str]] | None = None,
    api_pull_outcomes: list[tuple[int, str]] | None = None,
    api_checks_outcomes: list[tuple[int, str]] | None = None,
    workflow_run_outcomes: list[tuple[int, str]] | None = None,
    head_ref: str = "stitch/test-pr",
    author: str = "bot",
    token_owner: str = "baros4294",
    check: bool = True,
    input_pr: str = "42",
    event_name: str = "workflow_dispatch",
    pulls_passes: list[list[list[dict[str, object]]]] | None = None,
    check_runs_by_sha: dict[str, int] | None = None,
    merge_outcomes_by_pr: dict[str, list[tuple[int, str]]] | None = None,
    pull_details_by_pr: dict[str, list[dict[str, object]]] | None = None,
    max_passes: int | None = None,
    now_epoch: int | None = None,
) -> tuple[subprocess.CompletedProcess[str], list[dict[str, object]]]:
    with tempfile.TemporaryDirectory() as td:
        root = pathlib.Path(td)
        log_path = root / "gh_calls.jsonl"
        outcomes_path = root / "gh_outcomes.json"
        outcomes_path.write_text(
            json.dumps({
                "pr_merge": merge_outcomes or [],
                "pr_merge_by_pr": merge_outcomes_by_pr or {},
                "api_pull": api_pull_outcomes or [],
                "api_checks": api_checks_outcomes or [],
                "workflow_run": workflow_run_outcomes or [],
                "pulls_passes": pulls_passes or [],
                "check_runs_by_sha": check_runs_by_sha or {},
                "pull_details_by_pr": pull_details_by_pr or {},
            }),
            encoding="utf-8",
        )
        stub_gh = root / "gh"
        stub_gh.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, pathlib, re, sys\n"
            f"log = pathlib.Path({str(log_path)!r})\n"
            f"outcomes_path = pathlib.Path({str(outcomes_path)!r})\n"
            "args = sys.argv[1:]\n"
            "with log.open('a', encoding='utf-8') as f:\n"
            "    f.write(json.dumps({\n"
            "        'args': args,\n"
            "        'gh_token': os.environ.get('GH_TOKEN'),\n"
            "        'automerge_token': os.environ.get('AUTOMERGE_TOKEN'),\n"
            "        'fallback_token': os.environ.get('GITHUB_FALLBACK_TOKEN'),\n"
            "    }) + '\\n')\n"
            "def pop_outcome(key, subkey=None):\n"
            "    data = json.loads(outcomes_path.read_text(encoding='utf-8'))\n"
            "    if subkey is not None:\n"
            "        bucket = data.get(key, {})\n"
            "        queue = bucket.get(subkey, [])\n"
            "    else:\n"
            "        queue = data.get(key, [])\n"
            "    if not queue:\n"
            "        return\n"
            "    rc, msg = queue.pop(0)\n"
            "    if subkey is not None:\n"
            "        bucket[subkey] = queue\n"
            "        data[key] = bucket\n"
            "    else:\n"
            "        data[key] = queue\n"
            "    outcomes_path.write_text(json.dumps(data), encoding='utf-8')\n"
            "    if msg:\n"
            "        (sys.stderr if rc else sys.stdout).write(msg + '\\n')\n"
            "    if rc:\n"
            "        sys.exit(rc)\n"
            "api_path = next((a for a in args[1:] if not a.startswith('-')), '') if args[:1] == ['api'] else ''\n"
            "pull_match = re.search(r'/pulls/(\\d+)$', api_path) if args[:1] == ['api'] else None\n"
            "if pull_match:\n"
            "    pr_id = pull_match.group(1)\n"
            "    pop_outcome('api_pull')\n"
            "    data = json.loads(outcomes_path.read_text(encoding='utf-8'))\n"
            "    detail_queue = data.get('pull_details_by_pr', {}).get(pr_id, [])\n"
            "    if detail_queue:\n"
            "        detail = detail_queue.pop(0) if len(detail_queue) > 1 else detail_queue[0]\n"
            "        data['pull_details_by_pr'][pr_id] = detail_queue\n"
            "        outcomes_path.write_text(json.dumps(data), encoding='utf-8')\n"
            "    else:\n"
            "        detail = {'mergeable': True, 'mergeable_state': 'clean'}\n"
            "    payload = {\n"
            "        'number': int(pr_id), 'state': 'open', 'draft': False,\n"
            "        'base': {'ref': 'main'},\n"
            f"        'head': {{'ref': {head_ref!r}, 'sha': 'abc1234', 'repo': {{'full_name': 'baros4294/bistre'}}}},\n"
            f"        'user': {{'login': {author!r}}},\n"
            "        'mergeable': True, 'mergeable_state': 'clean',\n"
            "    }\n"
            "    payload.update(detail)\n"
            "    print(json.dumps(payload))\n"
            "elif args[:1] == ['api'] and '/pulls?' in api_path:\n"
            "    pop_outcome('api_pull')\n"
            "    data = json.loads(outcomes_path.read_text(encoding='utf-8'))\n"
            "    passes = data.get('pulls_passes', [])\n"
            "    pages = passes.pop(0) if passes else [[]]\n"
            "    data['pulls_passes'] = passes\n"
            "    outcomes_path.write_text(json.dumps(data), encoding='utf-8')\n"
            "    for page in pages:\n"
            "        print(json.dumps(page))\n"
            "elif args[:2] == ['api', 'user']:\n"
            f"    print({token_owner!r})\n"
            "elif args[:1] == ['api'] and '/check-runs' in api_path:\n"
            "    pop_outcome('api_checks')\n"
            "    data = json.loads(outcomes_path.read_text(encoding='utf-8'))\n"
            "    sha = api_path.split('/commits/', 1)[1].split('/check-runs', 1)[0]\n"
            "    print(str(data.get('check_runs_by_sha', {}).get(sha, 1)))\n"
            "elif args[:2] == ['pr', 'merge']:\n"
            "    pr_id = args[2] if len(args) > 2 else ''\n"
            "    data = json.loads(outcomes_path.read_text(encoding='utf-8'))\n"
            "    if pr_id in data.get('pr_merge_by_pr', {}):\n"
            "        pop_outcome('pr_merge_by_pr', pr_id)\n"
            "    else:\n"
            "        pop_outcome('pr_merge')\n"
            "elif args[:2] == ['workflow', 'run']:\n"
            "    pop_outcome('workflow_run')\n",
            encoding="utf-8",
        )
        os.chmod(stub_gh, stat.S_IRWXU)
        if now_epoch is not None:
            stub_date = root / "date"
            stub_date.write_text(
                "#!/usr/bin/env python3\n"
                "import sys\n"
                "if sys.argv[1:] == ['-u', '+%s']:\n"
                f"    print({now_epoch})\n"
                "else:\n"
                "    raise SystemExit(f'unexpected date args: {sys.argv[1:]}')\n",
                encoding="utf-8",
            )
            os.chmod(stub_date, stat.S_IRWXU)
        env = {
            **os.environ,
            "PATH": f"{root}{os.pathsep}{os.environ.get('PATH', '')}",
            "AUTOMERGE_TOKEN": automerge_token,
            "GITHUB_FALLBACK_TOKEN": fallback_token,
            "AUTOMERGE_RETRY_DELAY_SECONDS": "0",
            "REPO": "baros4294/bistre",
            "EVENT_NAME": event_name,
            "INPUT_PR": input_pr,
            "RUN_SHA": "",
            "RUN_BRANCH": "",
        }
        if max_passes is not None:
            env["AUTOMERGE_MAX_PASSES"] = str(max_passes)
        proc = subprocess.run(["bash", "-c", script], env=env, check=check, capture_output=True, text=True)
        calls = [json.loads(line) for line in log_path.read_text(encoding="utf-8").splitlines()]
        return proc, calls


class AutomergeWorkflowTests(unittest.TestCase):
    def test_automerge_concurrency_serializes_main_merges(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        concurrency = _extract_yaml_block(workflow_text, "concurrency")
        self.assertEqual(concurrency.get("group"), "automerge-main")
        self.assertEqual(concurrency.get("cancel-in-progress"), "false")
        self.assertIn("permissions: {}", workflow_text)
        self.assertNotIn("\u2014", workflow_text)

    def test_automerge_token_fallback_and_conditional_ci_dispatch(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        self.assertIn("AUTOMERGE_TOKEN: ${{ secrets.AUTOMERGE_TOKEN }}", workflow_text)
        self.assertIn("GITHUB_FALLBACK_TOKEN: ${{ github.token }}", workflow_text)
        self.assertNotIn("\u2014", workflow_text)

        script = _extract_automerge_run_script(workflow_text)
        self.assertLess(len(script.encode("utf-8")), 63 * 1024)

        _, custom_calls = _run_automerge_with_stub_gh(script, "ghp_custom_token", "ghs_fallback_token")
        self.assertTrue(all(c["gh_token"] == "ghp_custom_token" for c in custom_calls))
        self.assertTrue(all(c["automerge_token"] is None and c["fallback_token"] is None for c in custom_calls))
        custom_cmds = [c["args"] for c in custom_calls]
        self.assertIn(["pr", "merge", "42", "--repo", "baros4294/bistre", "--squash", "--delete-branch", "--match-head-commit", "abc1234"], custom_cmds)
        self.assertFalse(any(args[:2] == ["workflow", "run"] for args in custom_cmds))

        _, fallback_calls = _run_automerge_with_stub_gh(script, "", "ghs_fallback_token")
        self.assertTrue(all(c["gh_token"] == "ghs_fallback_token" for c in fallback_calls))
        fallback_cmds = [c["args"] for c in fallback_calls]
        self.assertIn(["pr", "merge", "42", "--repo", "baros4294/bistre", "--squash", "--delete-branch", "--match-head-commit", "abc1234"], fallback_cmds)
        self.assertIn(["workflow", "run", "ci.yml", "--repo", "baros4294/bistre", "--ref", "main"], fallback_cmds)

    def test_automerge_retries_transient_merge_errors_only(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)
        transient_err = "GraphQL: Base branch was modified. Review and try the merge again. (mergePullRequest)"

        ok_proc, ok_calls = _run_automerge_with_stub_gh(
            script, "ghp_custom_token", "ghs_fallback_token",
            merge_outcomes=[(1, transient_err), (0, "")],
        )
        self.assertEqual(ok_proc.returncode, 0)
        self.assertEqual(sum(1 for c in ok_calls if c["args"][:2] == ["pr", "merge"]), 2)

        exhausted_proc, exhausted_calls = _run_automerge_with_stub_gh(
            script, "ghp_custom_token", "ghs_fallback_token",
            merge_outcomes=[(1, transient_err), (1, transient_err), (1, transient_err)],
            check=False,
        )
        self.assertNotEqual(exhausted_proc.returncode, 0)
        self.assertEqual(sum(1 for c in exhausted_calls if c["args"][:2] == ["pr", "merge"]), 3)

        conflict_proc, conflict_calls = _run_automerge_with_stub_gh(
            script, "ghp_custom_token", "ghs_fallback_token",
            merge_outcomes=[(1, "GraphQL: Pull Request is not mergeable (mergePullRequest)")],
            check=False,
        )
        self.assertNotEqual(conflict_proc.returncode, 0)
        self.assertEqual(sum(1 for c in conflict_calls if c["args"][:2] == ["pr", "merge"]), 1)

    def test_automerge_retries_transient_http_5xx_across_gh_calls(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)
        bad_gateway = "gh: non-200 OK status code: 502 Bad Gateway"

        ok_proc, ok_calls = _run_automerge_with_stub_gh(
            script, "", "ghs_fallback_token",
            api_pull_outcomes=[(1, bad_gateway), (0, "")],
            api_checks_outcomes=[(1, bad_gateway), (0, "")],
            merge_outcomes=[(1, bad_gateway), (0, "")],
            workflow_run_outcomes=[(1, bad_gateway), (0, "")],
        )
        self.assertEqual(ok_proc.returncode, 0)
        self.assertEqual(sum(1 for c in ok_calls if c["args"][:1] == ["api"] and "/pulls/42" in c["args"][1]), 2)
        self.assertEqual(sum(1 for c in ok_calls if c["args"][:1] == ["api"] and "/check-runs" in c["args"][1]), 2)
        self.assertEqual(sum(1 for c in ok_calls if c["args"][:2] == ["pr", "merge"]), 2)
        self.assertEqual(sum(1 for c in ok_calls if c["args"][:2] == ["workflow", "run"]), 2)

        exhausted_proc, exhausted_calls = _run_automerge_with_stub_gh(
            script, "ghp_custom_token", "ghs_fallback_token",
            api_pull_outcomes=[(1, bad_gateway), (1, bad_gateway), (1, bad_gateway)],
            check=False,
        )
        self.assertNotEqual(exhausted_proc.returncode, 0)
        self.assertEqual(sum(1 for c in exhausted_calls if c["args"][:1] == ["api"] and "/pulls/42" in c["args"][1]), 3)

    def test_automerge_retries_go_net_http_timeouts(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)
        io_timeout = 'Get "https://api.github.com/repos/baros4294/bistre/pulls/42": dial tcp 20.29.134.17:443: i/o timeout'
        tls_timeout = 'Get "https://api.github.com/repos/baros4294/bistre/commits/abc1234/check-runs": net/http: TLS handshake timeout'
        dns_err = 'Post "https://api.github.com/graphql": dial tcp: lookup api.github.com: temporary failure in name resolution'

        ok_proc, ok_calls = _run_automerge_with_stub_gh(
            script, "ghp_custom_token", "ghs_fallback_token",
            api_pull_outcomes=[(1, io_timeout), (0, "")],
            api_checks_outcomes=[(1, tls_timeout), (0, "")],
            merge_outcomes=[(1, dns_err), (0, "")],
        )
        self.assertEqual(ok_proc.returncode, 0, ok_proc.stderr)
        self.assertEqual(sum(1 for c in ok_calls if c["args"][:1] == ["api"] and "/pulls/42" in c["args"][1]), 2)
        self.assertEqual(sum(1 for c in ok_calls if c["args"][:1] == ["api"] and "/check-runs" in c["args"][1]), 2)
        self.assertEqual(sum(1 for c in ok_calls if c["args"][:2] == ["pr", "merge"]), 2)

    def test_automerge_fails_fast_on_non_transient_http_4xx(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        not_found_proc, not_found_calls = _run_automerge_with_stub_gh(
            script, "ghp_custom_token", "ghs_fallback_token",
            api_pull_outcomes=[(1, "gh: Not Found (HTTP 404)")],
            check=False,
        )
        self.assertNotEqual(not_found_proc.returncode, 0)
        self.assertEqual(sum(1 for c in not_found_calls if c["args"][:1] == ["api"] and "/pulls/42" in c["args"][1]), 1)

        forbidden_proc, forbidden_calls = _run_automerge_with_stub_gh(
            script, "ghp_custom_token", "ghs_fallback_token",
            api_checks_outcomes=[(1, "gh: Resource not accessible by integration (HTTP 403)")],
            check=False,
        )
        self.assertNotEqual(forbidden_proc.returncode, 0)
        self.assertEqual(sum(1 for c in forbidden_calls if c["args"][:1] == ["api"] and "/check-runs" in c["args"][1]), 1)

        unprocessable_proc, unprocessable_calls = _run_automerge_with_stub_gh(
            script, "ghp_custom_token", "ghs_fallback_token",
            merge_outcomes=[(1, "gh: Validation Failed (HTTP 422): Pull Request #502 is not mergeable")],
            check=False,
        )
        self.assertNotEqual(unprocessable_proc.returncode, 0)
        self.assertEqual(sum(1 for c in unprocessable_calls if c["args"][:2] == ["pr", "merge"]), 1)

    def test_automerge_accepts_sync_goldens_branch_and_rejects_unlisted(self) -> None:
        sync_workflow_text = (REPO_ROOT / ".github/workflows/sync-goldens.yml").read_text(encoding="utf-8")
        self.assertNotIn("\u2014", sync_workflow_text)
        match = re.search(r'^\s*SYNC_BRANCH="([^"]+)"\s*$', sync_workflow_text, re.MULTILINE)
        self.assertIsNotNone(match, "Missing SYNC_BRANCH assignment in sync-goldens.yml")
        assert match is not None
        branch_template = match.group(1)
        self.assertIn("${short_sha}", branch_template)
        sync_branch = branch_template.replace("${short_sha}", "a1b2c3d")

        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        accepted_proc, accepted_calls = _run_automerge_with_stub_gh(
            script, "ghp_custom_token", "ghs_fallback_token", head_ref=sync_branch
        )
        self.assertEqual(accepted_proc.returncode, 0)
        accepted_cmds = [c["args"] for c in accepted_calls]
        self.assertIn(
            ["pr", "merge", "42", "--repo", "baros4294/bistre", "--squash", "--delete-branch", "--match-head-commit", "abc1234"],
            accepted_cmds,
        )

        rejected_proc, rejected_calls = _run_automerge_with_stub_gh(
            script, "ghp_custom_token", "ghs_fallback_token", head_ref="feature/random"
        )
        self.assertEqual(rejected_proc.returncode, 0)
        self.assertIn("is not in automerge allowlist; skipping.", rejected_proc.stdout)
        self.assertFalse(any(c["args"][:2] == ["pr", "merge"] for c in rejected_calls))

    def test_automerge_drains_burst_fifo_across_pages_and_dispatches_ci_once(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        page1 = [
            _make_stub_pr(105, "dependabot/cargo/serde-1.0", "sha105", author="dependabot[bot]"),
            _make_stub_pr(102, "stitch/draft-pr", "sha102", draft=True),
            _make_stub_pr(101, "stitch/first-pr", "sha101"),
            _make_stub_pr(104, "stitch/fork-pr", "sha104", head_repo="other/bistre"),
        ]
        page2 = [
            _make_stub_pr(106, "feature/manual", "sha106"),
            _make_stub_pr(107, "stitch/pending-ci", "sha107"),
            _make_stub_pr(103, "chore/sync-goldens-a1b2c3d", "sha103"),
        ]
        proc, calls = _run_automerge_with_stub_gh(
            script,
            "",
            "ghs_fallback_token",
            input_pr="",
            event_name="workflow_run",
            pulls_passes=[[page1, page2], [[]]],
            check_runs_by_sha={"sha107": 0},
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        list_calls = [c["args"] for c in calls if c["args"][:1] == ["api"] and any("/pulls?" in a for a in c["args"])]
        self.assertEqual(len(list_calls), 2)
        self.assertTrue(all("--paginate" in args for args in list_calls))
        merged = [(c["args"][2], c["args"][-1]) for c in calls if c["args"][:2] == ["pr", "merge"]]
        self.assertEqual(merged, [("101", "sha101"), ("103", "sha103"), ("105", "sha105")])
        reviews = [c["args"][2] for c in calls if c["args"][:2] == ["pr", "review"]]
        self.assertEqual(reviews, ["105"])
        ci_dispatches = [c["args"] for c in calls if c["args"][:2] == ["workflow", "run"]]
        self.assertEqual(ci_dispatches, [["workflow", "run", "ci.yml", "--repo", "baros4294/bistre", "--ref", "main"]])

    def test_automerge_isolates_per_pr_conflict_and_merges_remaining(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        pr_conflict = _make_stub_pr(201, "stitch/conflicted", "sha201")
        pr_ok_1 = _make_stub_pr(202, "stitch/healthy-1", "sha202")
        pr_ok_2 = _make_stub_pr(203, "stitch/healthy-2", "sha203")

        proc, calls = _run_automerge_with_stub_gh(
            script,
            "",
            "ghs_fallback_token",
            input_pr="",
            event_name="workflow_run",
            pulls_passes=[[[pr_conflict, pr_ok_1, pr_ok_2]], [[pr_conflict]]],
            merge_outcomes_by_pr={
                "201": [(1, "GraphQL: Pull Request is not mergeable (mergePullRequest)")],
            },
            check=False,
        )
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("#201", proc.stderr)
        merge_prs = [c["args"][2] for c in calls if c["args"][:2] == ["pr", "merge"]]
        self.assertEqual(merge_prs, ["201", "202", "203"])
        ci_dispatches = [c["args"] for c in calls if c["args"][:2] == ["workflow", "run"]]
        self.assertEqual(len(ci_dispatches), 1)

    def test_automerge_trailing_requery_merges_newly_arrived_pr(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        pr1 = _make_stub_pr(301, "stitch/pass1", "sha301")
        pr2 = _make_stub_pr(302, "stitch/not-green-yet", "sha302")
        pr3 = _make_stub_pr(303, "stitch/arrived-pass2", "sha303")

        proc, calls = _run_automerge_with_stub_gh(
            script,
            "ghp_custom_token",
            "ghs_fallback_token",
            input_pr="",
            event_name="workflow_run",
            pulls_passes=[[[pr1, pr2]], [[pr3]], [[]]],
            check_runs_by_sha={"sha302": 0},
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        merge_prs = [c["args"][2] for c in calls if c["args"][:2] == ["pr", "merge"]]
        self.assertEqual(merge_prs, ["301", "303"])
        self.assertFalse(any(c["args"][:2] == ["workflow", "run"] for c in calls))

    def test_trigger_automerge_dispatches_queue_drain_without_pr_number(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        trigger_idx = ci_text.index("  trigger-automerge:")
        trigger_block = ci_text[trigger_idx:]
        self.assertIn('gh workflow run automerge.yml --repo "$REPO" --ref main', trigger_block)
        self.assertNotIn('-f "pr_number=', trigger_block)

        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)
        proc, calls = _run_automerge_with_stub_gh(
            script,
            "",
            "ghs_fallback_token",
            input_pr="",
            event_name="workflow_dispatch",
            pulls_passes=[[[]]],
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertFalse(any(c["args"][:2] == ["pr", "merge"] for c in calls))
        self.assertFalse(any(c["args"][:2] == ["workflow", "run"] for c in calls))

    def test_automerge_accepts_release_train_branch_for_bot_and_token_owner(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        bot_proc, bot_calls = _run_automerge_with_stub_gh(
            script,
            "",
            "ghs_fallback_token",
            head_ref="chore/release-train",
            author="github-actions[bot]",
        )
        self.assertEqual(bot_proc.returncode, 0)
        self.assertTrue(any(c["args"][:2] == ["pr", "merge"] for c in bot_calls))

        owner_proc, owner_calls = _run_automerge_with_stub_gh(
            script,
            "ghp_custom_token",
            "ghs_fallback_token",
            head_ref="chore/release-train",
            author="baros4294",
            token_owner="baros4294",
        )
        self.assertEqual(owner_proc.returncode, 0)
        self.assertTrue(any(c["args"][:2] == ["pr", "merge"] for c in owner_calls))

        stranger_proc, stranger_calls = _run_automerge_with_stub_gh(
            script,
            "ghp_custom_token",
            "ghs_fallback_token",
            head_ref="chore/release-train",
            author="untrusted-user",
            token_owner="baros4294",
        )
        self.assertEqual(stranger_proc.returncode, 0)
        self.assertIn("is not in automerge allowlist; skipping.", stranger_proc.stdout)
        self.assertFalse(any(c["args"][:2] == ["pr", "merge"] for c in stranger_calls))

    def test_automerge_has_no_expired_release_train_hold_shim(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        self.assertNotIn("1798412400", workflow_text)
        self.assertNotIn("2026-12-27T23:00:00Z", workflow_text)
        script = _extract_automerge_run_script(workflow_text)

        proc, calls = _run_automerge_with_stub_gh(
            script,
            "",
            "ghs_fallback_token",
            head_ref="chore/release-train",
            author="github-actions[bot]",
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertFalse(any(c["args"][:2] == ["pr", "close"] for c in calls))
        self.assertTrue(any(c["args"][:2] == ["pr", "merge"] for c in calls))

    def test_automerge_skips_dirty_pr_in_queue_mode_and_merges_clean_prs(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        pr_dirty = _make_stub_pr(401, "stitch/conflicting-pr", "sha401")
        pr_dirty_dep = _make_stub_pr(402, "dependabot/cargo/tokio-1.0", "sha402", author="dependabot[bot]")
        pr_clean = _make_stub_pr(403, "stitch/clean-pr", "sha403")

        proc, calls = _run_automerge_with_stub_gh(
            script,
            "ghp_custom_token",
            "ghs_fallback_token",
            input_pr="",
            event_name="workflow_run",
            pulls_passes=[[[pr_dirty, pr_dirty_dep, pr_clean]], [[pr_dirty, pr_dirty_dep]]],
            pull_details_by_pr={
                "401": [{"mergeable": False, "mergeable_state": "dirty"}],
                "402": [{"mergeable": False, "mergeable_state": "dirty"}],
                "403": [{"mergeable": True, "mergeable_state": "clean"}],
            },
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("PR #401 (stitch/conflicting-pr @ sha401) has merge conflicts", proc.stdout)
        self.assertIn("PR #402 (dependabot/cargo/tokio-1.0 @ sha402) has merge conflicts", proc.stdout)
        merge_prs = [c["args"][2] for c in calls if c["args"][:2] == ["pr", "merge"]]
        self.assertEqual(merge_prs, ["403"])
        review_prs = [c["args"][2] for c in calls if c["args"][:2] == ["pr", "review"]]
        self.assertEqual(review_prs, [])

    def test_automerge_polls_unknown_mergeability_before_merging_or_skipping(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        pr_becomes_clean = _make_stub_pr(501, "stitch/unknown-then-clean", "sha501")
        pr_becomes_dirty = _make_stub_pr(502, "stitch/unknown-then-dirty", "sha502")

        proc, calls = _run_automerge_with_stub_gh(
            script,
            "ghp_custom_token",
            "ghs_fallback_token",
            input_pr="",
            event_name="workflow_run",
            pulls_passes=[[[pr_becomes_clean, pr_becomes_dirty]], [[pr_becomes_dirty]]],
            pull_details_by_pr={
                "501": [
                    {"mergeable": None, "mergeable_state": "unknown"},
                    {"mergeable": None, "mergeable_state": "unknown"},
                    {"mergeable": True, "mergeable_state": "clean"},
                ],
                "502": [
                    {"mergeable": None, "mergeable_state": "unknown"},
                    {"mergeable": False, "mergeable_state": "dirty"},
                ],
            },
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        poll_501 = sum(1 for c in calls if c["args"][:1] == ["api"] and c["args"][1].endswith("/pulls/501"))
        poll_502 = sum(1 for c in calls if c["args"][:1] == ["api"] and c["args"][1].endswith("/pulls/502"))
        self.assertEqual(poll_501, 3)
        self.assertGreaterEqual(poll_502, 2)
        merge_prs = [c["args"][2] for c in calls if c["args"][:2] == ["pr", "merge"]]
        self.assertEqual(merge_prs, ["501"])
        self.assertIn("PR #502 (stitch/unknown-then-dirty @ sha502) has merge conflicts", proc.stdout)

    def test_release_train_and_cyclonedx_sbom_workflows_enforce_invariants(self) -> None:
        release_text = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertIn("  sbom-cyclonedx:\n", release_text)
        sbom_job = release_text.split("  sbom-cyclonedx:\n", 1)[1].split("  prepare-ota-manifest:\n", 1)[0]
        self.assertIn("needs: [ci]", sbom_job)
        self.assertIn("contents: read", sbom_job)
        self.assertIn("id-token: write", sbom_job)
        self.assertIn("attestations: write", sbom_job)
        self.assertNotIn("${{ secrets.", sbom_job)
        self.assertIn("bistre-ffi:bistre-sbom-default:engine-ipc:20", sbom_job)
        self.assertIn("bistre-ffi:bistre-sbom-android:engine-android:50", sbom_job)
        self.assertIn("bistre-daemon:bistre-sbom-default:daemon:50", sbom_job)
        self.assertIn("sha256sums-sbom.txt", sbom_job)
        self.assertIn("actions/attest-build-provenance@", sbom_job)
        self.assertIn("name: bistre-sbom", sbom_job)

        prepare_ota_job = release_text.split("  prepare-ota-manifest:\n", 1)[1].split("  sign-and-publish:\n", 1)[0]
        self.assertIn("sbom-cyclonedx", prepare_ota_job)

        train_text = (REPO_ROOT / ".github/workflows/release-train.yml").read_text(encoding="utf-8")
        self.assertNotIn("\u2014", train_text)
        self.assertIn("permissions: {}", train_text)
        train_on_block = train_text.split("on:\n", 1)[1].split("\npermissions:", 1)[0]
        self.assertIn("workflow_dispatch:", train_on_block)
        self.assertNotIn("schedule:", train_text)
        self.assertNotIn("cron:", train_text)
        self.assertNotIn("push:", train_on_block)
        self.assertNotIn("pull_request:", train_on_block)
        release_tag_text = (REPO_ROOT / ".github/workflows/release-tag.yml").read_text(encoding="utf-8")
        for workflow_text in (release_text, release_tag_text):
            self.assertNotIn("schedule:", workflow_text)
            self.assertNotIn("cron:", workflow_text)
        self.assertNotIn("workflow_run", train_text)
        self.assertNotIn("WORKFLOW_RUN_SHA", train_text)
        self.assertIn('RELEASE_BRANCH="chore/release-train"', train_text)
        self.assertIn("bistre-tool release-prepare", train_text)
        self.assertIn(
            "git add -- Cargo.toml Cargo.lock apps/bistre_app/pubspec.yaml packaging/windows/bistre.iss packaging/linux/dev.bistre.bistre_app.metainfo.xml README.md CHANGELOG.md",
            train_text,
        )
        self.assertIn("packaging/linux/dev.bistre.bistre_app.metainfo.xml", train_text)
        self.assertIn("README.md", train_text)
        self.assertIn("AUTOMERGE_TOKEN: ${{ secrets.AUTOMERGE_TOKEN }}", train_text)
        self.assertIn("gh_retry pr list", train_text)
        self.assertIn("gh_retry pr create", train_text)
        self.assertIn("gh_retry pr edit", train_text)
        self.assertIn("gh_retry workflow run ci.yml", train_text)
        self.assertIn("i/o timeout", train_text)
        self.assertIn("tls handshake timeout", train_text)
        self.assertIn("temporary failure in name resolution", train_text)

    def test_release_train_forwards_bump_and_version_inputs_without_hold_shim(self) -> None:
        train_text = (REPO_ROOT / ".github/workflows/release-train.yml").read_text(encoding="utf-8")
        self.assertNotIn("\u2014", train_text)
        self.assertNotIn("1798412400", train_text)
        self.assertNotIn("steps.hold", train_text)
        self.assertIn("INPUT_BUMP: ${{ inputs.bump }}", train_text)
        self.assertIn("INPUT_VERSION: ${{ inputs.version }}", train_text)
        self.assertIn(
            'dry_json="$(./target/release/bistre-tool release-prepare --dry-run --json "${prepare_args[@]}")"',
            train_text,
        )
        self.assertIn(
            './target/release/bistre-tool release-prepare --json "${prepare_args[@]}" >/dev/null',
            train_text,
        )

        eval_step = train_text.split("- name: Evaluate commits and open or update release train PR\n", 1)[1]
        eval_script = _extract_automerge_run_script(eval_step)

        cases = (
            ("auto", "", ["release-prepare", "--dry-run", "--json"], 0),
            ("major", "", ["release-prepare", "--dry-run", "--json", "--bump", "major"], 0),
            ("auto", "3.0.0", ["release-prepare", "--dry-run", "--json", "--version", "3.0.0"], 0),
            ("major", "3.0.0", [], 1),
        )
        for input_bump, input_version, expected_args, expected_rc in cases:
            with tempfile.TemporaryDirectory() as td:
                root = pathlib.Path(td)
                bin_dir = root / "target" / "release"
                bin_dir.mkdir(parents=True)
                log_path = root / "bistre_tool_calls.jsonl"
                stub_tool = bin_dir / "bistre-tool"
                stub_tool.write_text(
                    "#!/usr/bin/env python3\n"
                    "import json, pathlib, sys\n"
                    f"log = pathlib.Path({str(log_path)!r})\n"
                    "with log.open('a', encoding='utf-8') as f:\n"
                    "    f.write(json.dumps(sys.argv[1:]) + '\\n')\n"
                    "print(json.dumps({\n"
                    "    'needs_release': True,\n"
                    "    'base_tag': 'v2.8.0',\n"
                    "    'current_semver': '2.8.0',\n"
                    "    'next_semver': '3.0.0',\n"
                    "    'bump': 'major',\n"
                    "    'total_commits': 5,\n"
                    "    'user_facing_commits': 2,\n"
                    "}))\n",
                    encoding="utf-8",
                )
                os.chmod(stub_tool, stat.S_IRWXU)
                env = {
                    **os.environ,
                    "AUTOMERGE_TOKEN": "",
                    "GITHUB_FALLBACK_TOKEN": "ghs_test",
                    "REPO": "baros4294/bistre",
                    "EVENT_NAME": "workflow_dispatch",
                    "INPUT_DRY_RUN": "true",
                    "INPUT_MIN_COMMITS": "1",
                    "INPUT_BUMP": input_bump,
                    "INPUT_VERSION": input_version,
                }
                proc = subprocess.run(
                    ["bash", "-c", eval_script],
                    cwd=root,
                    env=env,
                    check=False,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(
                    proc.returncode,
                    expected_rc,
                    f"bump={input_bump!r}, version={input_version!r}: {proc.stderr}",
                )
                if expected_rc == 0:
                    calls = [json.loads(line) for line in log_path.read_text(encoding="utf-8").splitlines()]
                    self.assertEqual(calls, [expected_args])
                else:
                    self.assertFalse(log_path.exists())


def _run_release_tag_with_stub_gh(
    script: str,
    *,
    main_sha: str = "a" * 40,
    tested_sha: str = "a" * 40,
    event_name: str = "workflow_run",
    cargo_version: str = "2.9.0",
    commits_outcomes: list[tuple[int, str]] | None = None,
    ci_runs_outcomes: list[tuple[int, str]] | None = None,
    cargo_outcomes: list[tuple[int, str]] | None = None,
    tag_get_outcomes: list[tuple[int, str]] | None = None,
    tag_create_outcomes: list[tuple[int, str]] | None = None,
    workflow_run_outcomes: list[tuple[int, str]] | None = None,
    check: bool = True,
) -> tuple[subprocess.CompletedProcess[str], list[dict[str, object]]]:
    import base64

    cargo_b64 = base64.b64encode(f'[workspace.package]\nversion = "{cargo_version}"\n'.encode("utf-8")).decode("ascii")
    with tempfile.TemporaryDirectory() as td:
        root = pathlib.Path(td)
        log_path = root / "gh_calls.jsonl"
        outcomes_path = root / "gh_outcomes.json"
        outcomes_path.write_text(
            json.dumps({
                "commits": commits_outcomes or [],
                "ci_runs": ci_runs_outcomes or [],
                "cargo": cargo_outcomes or [],
                "tag_get": tag_get_outcomes or [],
                "tag_create": tag_create_outcomes or [],
                "workflow_run": workflow_run_outcomes or [],
            }),
            encoding="utf-8",
        )
        stub_gh = root / "gh"
        stub_gh.write_text(
            "#!/usr/bin/env python3\n"
            "import json, pathlib, sys\n"
            f"log = pathlib.Path({str(log_path)!r})\n"
            f"outcomes_path = pathlib.Path({str(outcomes_path)!r})\n"
            "args = sys.argv[1:]\n"
            "with log.open('a', encoding='utf-8') as f:\n"
            "    f.write(json.dumps({'args': args}) + '\\n')\n"
            "def pop_outcome(key):\n"
            "    data = json.loads(outcomes_path.read_text(encoding='utf-8'))\n"
            "    queue = data.get(key, [])\n"
            "    if not queue:\n"
            "        return\n"
            "    rc, msg = queue.pop(0)\n"
            "    data[key] = queue\n"
            "    outcomes_path.write_text(json.dumps(data), encoding='utf-8')\n"
            "    if msg:\n"
            "        (sys.stderr if rc else sys.stdout).write(msg + '\\n')\n"
            "    if rc:\n"
            "        sys.exit(rc)\n"
            "api_path = next((a for a in args[1:] if not a.startswith('-')), '') if args[:1] == ['api'] else ''\n"
            "if args[:1] == ['api'] and api_path.endswith('/commits/main'):\n"
            "    pop_outcome('commits')\n"
            f"    print({main_sha!r})\n"
            "elif args[:1] == ['api'] and '/actions/workflows/ci.yml/runs' in api_path:\n"
            "    pop_outcome('ci_runs')\n"
            "    print(json.dumps({'workflow_runs': [{'event': 'push', 'status': 'completed', 'conclusion': 'success'}]}))\n"
            "elif args[:1] == ['api'] and '/contents/Cargo.toml' in api_path:\n"
            "    pop_outcome('cargo')\n"
            f"    print({cargo_b64!r})\n"
            "elif args[:1] == ['api'] and '/git/ref/tags/' in api_path:\n"
            "    pop_outcome('tag_get')\n"
            "elif args[:1] == ['api'] and api_path.endswith('/git/refs'):\n"
            "    pop_outcome('tag_create')\n"
            "elif args[:2] == ['workflow', 'run']:\n"
            "    pop_outcome('workflow_run')\n",
            encoding="utf-8",
        )
        os.chmod(stub_gh, stat.S_IRWXU)
        env = {
            **os.environ,
            "PATH": f"{root}{os.pathsep}{os.environ.get('PATH', '')}",
            "GH_TOKEN": "ghs_test_token",
            "REPO": "baros4294/bistre",
            "EVENT_NAME": event_name,
            "WORKFLOW_RUN_SHA": tested_sha,
            "INPUT_TESTED_SHA": "",
            "RELEASE_TAG_RETRY_DELAY_SECONDS": "0",
            "RELEASE_TAG_CI_POLL_DELAY_SECONDS": "0",
            "RELEASE_TAG_DISPATCH_DELAY_SECONDS": "0",
        }
        proc = subprocess.run(["bash", "-c", script], env=env, check=check, capture_output=True, text=True)
        calls = [json.loads(line) for line in log_path.read_text(encoding="utf-8").splitlines()]
        return proc, calls


class ReleaseTagWorkflowTests(unittest.TestCase):
    def test_release_tag_preserves_zero_checkout_and_retries_go_io_timeout(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/release-tag.yml").read_text(encoding="utf-8")
        self.assertIn("permissions: {}", workflow_text)
        self.assertNotIn("actions/checkout", workflow_text)
        self.assertNotIn("\u2014", workflow_text)

        script = _extract_automerge_run_script(workflow_text)
        io_timeout = 'Get "https://api.github.com/repos/baros4294/bistre/commits/main": dial tcp 20.29.134.17:443: i/o timeout'
        tls_timeout = 'Get "https://api.github.com/repos/baros4294/bistre/contents/Cargo.toml": net/http: TLS handshake timeout'

        proc, calls = _run_release_tag_with_stub_gh(
            script,
            commits_outcomes=[(1, io_timeout), (0, "")],
            cargo_outcomes=[(1, tls_timeout), (0, "")],
            tag_get_outcomes=[(1, io_timeout), (1, "gh: Not Found (HTTP 404)")],
            tag_create_outcomes=[(1, io_timeout), (0, "")],
            workflow_run_outcomes=[(1, io_timeout), (0, "")],
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(sum(1 for c in calls if c["args"][:1] == ["api"] and c["args"][1].endswith("/commits/main")), 2)
        self.assertEqual(sum(1 for c in calls if c["args"][:1] == ["api"] and "/contents/Cargo.toml" in c["args"][1]), 2)
        self.assertEqual(sum(1 for c in calls if c["args"][:1] == ["api"] and "/git/ref/tags/v2.9.0" in c["args"][1]), 2)
        self.assertEqual(sum(1 for c in calls if c["args"][:1] == ["api"] and c["args"][1].endswith("/git/refs")), 2)
        self.assertEqual(sum(1 for c in calls if c["args"][:2] == ["workflow", "run"]), 2)

    def test_release_tag_distinguishes_200_404_and_fails_closed_on_non_404_lookup_error(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/release-tag.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        exists_proc, exists_calls = _run_release_tag_with_stub_gh(script, tag_get_outcomes=[(0, "")])
        self.assertEqual(exists_proc.returncode, 0, exists_proc.stderr)
        self.assertIn("v2.9.0 already exists", exists_proc.stdout)
        self.assertFalse(any(c["args"][:1] == ["api"] and c["args"][1].endswith("/git/refs") for c in exists_calls))

        io_timeout = 'Get "https://api.github.com/repos/baros4294/bistre/git/ref/tags/v2.9.0": dial tcp 20.29.134.17:443: i/o timeout'
        timeout_proc, timeout_calls = _run_release_tag_with_stub_gh(
            script,
            tag_get_outcomes=[(1, io_timeout), (1, io_timeout), (1, io_timeout)],
            check=False,
        )
        self.assertNotEqual(timeout_proc.returncode, 0)
        self.assertEqual(sum(1 for c in timeout_calls if c["args"][:1] == ["api"] and "/git/ref/tags/v2.9.0" in c["args"][1]), 3)
        self.assertFalse(any(c["args"][:1] == ["api"] and c["args"][1].endswith("/git/refs") for c in timeout_calls))
        self.assertFalse(any(c["args"][:2] == ["workflow", "run"] for c in timeout_calls))

        forbidden_proc, forbidden_calls = _run_release_tag_with_stub_gh(
            script,
            tag_get_outcomes=[(1, "gh: Resource not accessible by integration (HTTP 403)")],
            check=False,
        )
        self.assertNotEqual(forbidden_proc.returncode, 0)
        self.assertEqual(sum(1 for c in forbidden_calls if c["args"][:1] == ["api"] and "/git/ref/tags/v2.9.0" in c["args"][1]), 1)
        self.assertFalse(any(c["args"][:1] == ["api"] and c["args"][1].endswith("/git/refs") for c in forbidden_calls))
        self.assertFalse(any(c["args"][:2] == ["workflow", "run"] for c in forbidden_calls))


class AndroidEmulatorPerfTests(unittest.TestCase):
    def test_emulator_perf_dumps_crash_and_main_logcat_on_missing_process(self) -> None:
        import zipfile

        script = SCRIPTS_DIR / "run-android-emulator-perf.sh"
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            sdk_root = root / "android-sdk"
            avd_home = root / "avd"
            adb_log = root / "adb_calls.jsonl"
            apk_path = root / "app-release.apk"

            with zipfile.ZipFile(apk_path, "w") as zf:
                zf.writestr("assets/dexopt/baseline.prof", b"stub-prof")

            (sdk_root / "system-images/android-35/default/x86_64").mkdir(parents=True)
            sdkmanager = sdk_root / "cmdline-tools/latest/bin/sdkmanager"
            avdmanager = sdk_root / "cmdline-tools/latest/bin/avdmanager"
            emulator = sdk_root / "emulator/emulator"
            adb = sdk_root / "platform-tools/adb"
            for tool in (sdkmanager, avdmanager, emulator, adb):
                tool.parent.mkdir(parents=True, exist_ok=True)

            sdkmanager.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            avdmanager.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                "mkdir -p \"${ANDROID_AVD_HOME}\"\n"
                "printf 'avd.ini.encoding=UTF-8\\n' > \"${ANDROID_AVD_HOME}/bistre_ci_perf.ini\"\n",
                encoding="utf-8",
            )
            emulator.write_text(
                "#!/usr/bin/env bash\n"
                "exec sleep 30\n",
                encoding="utf-8",
            )
            adb.write_text(
                "#!/usr/bin/env python3\n"
                "import json, pathlib, sys\n"
                f"log = pathlib.Path({str(adb_log)!r})\n"
                "args = sys.argv[1:]\n"
                "with log.open('a', encoding='utf-8') as f:\n"
                "    f.write(json.dumps(args) + '\\n')\n"
                "if args[:3] == ['shell', 'getprop', 'sys.boot_completed']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'getprop', 'dev.bootcomplete']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'am', 'start']:\n"
                "    print('Starting: Intent { cmp=dev.bistre.app/dev.bistre.bistre_app.MainActivity }')\n"
                "    print('Status: ok')\n"
                "    print('LaunchState: COLD')\n"
                "    print('TotalTime: 420')\n"
                "    print('Complete')\n"
                "elif args[:3] == ['shell', 'dumpsys', 'meminfo']:\n"
                "    print('No process found for: dev.bistre.app')\n"
                "elif args == ['logcat', '-b', 'crash', '-d', '-t', '80']:\n"
                "    print('FATAL EXCEPTION: main (Process: dev.bistre.app)')\n"
                "elif args == ['logcat', '-d', '-t', '120']:\n"
                "    print('E/AndroidRuntime: java.lang.NoSuchMethodError: asyncWaitForVsync')\n",
                encoding="utf-8",
            )
            for tool in (sdkmanager, avdmanager, emulator, adb):
                os.chmod(tool, stat.S_IRWXU)

            env = {
                **os.environ,
                "ANDROID_HOME": str(sdk_root),
                "ANDROID_SDK_ROOT": str(sdk_root),
                "ANDROID_USER_HOME": str(root / "dot-android"),
                "ANDROID_AVD_HOME": str(avd_home),
                "ANDROID_PERF_RUNS": "1",
                "ANDROID_PERF_SETTLE_S": "0",
                "ANDROID_COLOREDBOX_FLOOR_MS": "400",
            }
            proc = subprocess.run(
                ["bash", str(script), str(apk_path)],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("did not report valid TOTAL PSS", proc.stderr)
            self.assertIn("No process found for: dev.bistre.app", proc.stderr)
            self.assertIn("FATAL EXCEPTION: main (Process: dev.bistre.app)", proc.stderr)
            self.assertIn("java.lang.NoSuchMethodError: asyncWaitForVsync", proc.stderr)

            adb_calls = [
                json.loads(line)
                for line in adb_log.read_text(encoding="utf-8").splitlines()
            ]
            self.assertIn(["logcat", "-b", "crash", "-d", "-t", "80"], adb_calls)
            self.assertIn(["logcat", "-d", "-t", "120"], adb_calls)

    def test_emulator_perf_prepare_only_skips_emulator_boot_and_adb(self) -> None:
        script = SCRIPTS_DIR / "run-android-emulator-perf.sh"
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            sdk_root = root / "android-sdk"
            avd_home = root / "avd"
            calls_log = root / "tool_calls.log"

            (sdk_root / "system-images/android-35/default/x86_64").mkdir(parents=True)
            sdkmanager = sdk_root / "cmdline-tools/latest/bin/sdkmanager"
            avdmanager = sdk_root / "cmdline-tools/latest/bin/avdmanager"
            emulator = sdk_root / "emulator/emulator"
            adb = sdk_root / "platform-tools/adb"
            for tool in (sdkmanager, avdmanager, emulator, adb):
                tool.parent.mkdir(parents=True, exist_ok=True)

            sdkmanager.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            avdmanager.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                f"echo avdmanager >> {str(calls_log)!r}\n"
                "mkdir -p \"${ANDROID_AVD_HOME}\"\n"
                "printf 'avd.ini.encoding=UTF-8\\n' > \"${ANDROID_AVD_HOME}/bistre_ci_perf.ini\"\n",
                encoding="utf-8",
            )
            emulator.write_text(
                "#!/usr/bin/env bash\n"
                f"echo emulator >> {str(calls_log)!r}\n"
                "exit 99\n",
                encoding="utf-8",
            )
            adb.write_text(
                "#!/usr/bin/env bash\n"
                f"echo adb >> {str(calls_log)!r}\n"
                "exit 99\n",
                encoding="utf-8",
            )
            for tool in (sdkmanager, avdmanager, emulator, adb):
                os.chmod(tool, stat.S_IRWXU)

            env = {
                **os.environ,
                "ANDROID_HOME": str(sdk_root),
                "ANDROID_SDK_ROOT": str(sdk_root),
                "ANDROID_USER_HOME": str(root / "dot-android"),
                "ANDROID_AVD_HOME": str(avd_home),
            }
            proc = subprocess.run(
                ["bash", str(script), "--prepare-only"],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("Prepared Android emulator image and AVD", proc.stdout)
            self.assertTrue((avd_home / "bistre_ci_perf.ini").is_file())
            self.assertEqual(calls_log.read_text(encoding="utf-8").splitlines(), ["avdmanager"])

    def test_emulator_perf_boot_only_and_reuse_running_emulator_handoff(self) -> None:
        import signal
        import zipfile

        script = SCRIPTS_DIR / "run-android-emulator-perf.sh"
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            sdk_root = root / "android-sdk"
            avd_home = root / "avd"
            adb_log = root / "adb_calls.jsonl"
            emu_calls_log = root / "emu_calls.log"
            state_file = root / "emu-state.env"
            emu_daemon_log = root / "emu-daemon.log"
            apk_path = root / "app-x86_64-release.apk"
            floor_apk_path = root / "coloredbox-floor-x86_64-release.apk"
            json_out = root / "perf.json"

            with zipfile.ZipFile(apk_path, "w") as zf:
                zf.writestr("assets/dexopt/baseline.prof", b"stub-prof")
            floor_apk_path.write_bytes(b"stub-floor-apk")

            (sdk_root / "system-images/android-35/default/x86_64").mkdir(parents=True)
            sdkmanager = sdk_root / "cmdline-tools/latest/bin/sdkmanager"
            avdmanager = sdk_root / "cmdline-tools/latest/bin/avdmanager"
            emulator = sdk_root / "emulator/emulator"
            adb = sdk_root / "platform-tools/adb"
            for tool in (sdkmanager, avdmanager, emulator, adb):
                tool.parent.mkdir(parents=True, exist_ok=True)

            sdkmanager.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            avdmanager.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                "mkdir -p \"${ANDROID_AVD_HOME}\"\n"
                "printf 'avd.ini.encoding=UTF-8\\n' > \"${ANDROID_AVD_HOME}/bistre_ci_perf.ini\"\n",
                encoding="utf-8",
            )
            emulator.write_text(
                "#!/usr/bin/env bash\n"
                f"echo emulator >> {str(emu_calls_log)!r}\n"
                "exec sleep 60\n",
                encoding="utf-8",
            )
            adb.write_text(
                "#!/usr/bin/env python3\n"
                "import json, pathlib, sys\n"
                f"log = pathlib.Path({str(adb_log)!r})\n"
                "args = sys.argv[1:]\n"
                "with log.open('a', encoding='utf-8') as f:\n"
                "    f.write(json.dumps(args) + '\\n')\n"
                "if args[:3] == ['shell', 'getprop', 'sys.boot_completed']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'getprop', 'dev.bootcomplete']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'am', 'start']:\n"
                "    print('Status: ok')\n"
                "    print('LaunchState: COLD')\n"
                "    print('TotalTime: 900' if 'coloredbox_floor' in args[-1] else 'TotalTime: 940')\n"
                "elif args == ['logcat', '-d']:\n"
                "    print('12-25 08:09:09.590  1234  1256 I BistrePerf: [BISTRE_PERF] phase=process_start epoch_ms=100000')\n"
                "    print('12-25 08:09:09.770  1234  1256 I BistrePerf: [BISTRE_PERF] phase=ffi_dlopen epoch_ms=100180 dur_ms=45')\n"
                "    print('12-25 08:09:09.880  1234  1256 I flutter : [BISTRE_PERF] phase=dart_isolate_ready epoch_ms=100290')\n"
                "    print('12-25 08:09:10.100  1234  1256 I flutter : [BISTRE_PERF] phase=first_frame epoch_ms=100510 first_frame_ms=220 rss_bytes=10485760')\n"
                "    print('12-25 08:09:10.145   567   612 I ActivityTaskManager: Displayed dev.bistre.app/dev.bistre.bistre_app.MainActivity: +510ms')\n"
                "elif args[:3] == ['shell', 'dumpsys', 'meminfo']:\n"
                "    print('TOTAL PSS:   55296')\n",
                encoding="utf-8",
            )
            for tool in (sdkmanager, avdmanager, emulator, adb):
                os.chmod(tool, stat.S_IRWXU)

            base_env = {
                **os.environ,
                "ANDROID_HOME": str(sdk_root),
                "ANDROID_SDK_ROOT": str(sdk_root),
                "ANDROID_USER_HOME": str(root / "dot-android"),
                "ANDROID_AVD_HOME": str(avd_home),
                "ANDROID_EMU_STATE_FILE": str(state_file),
                "ANDROID_EMU_LOG_FILE": str(emu_daemon_log),
                "ANDROID_COLOREDBOX_FLOOR_APK": str(floor_apk_path),
            }
            emu_pid: int | None = None
            try:
                boot_proc = subprocess.run(
                    ["bash", str(script), "--boot-only"],
                    env=base_env,
                    capture_output=True,
                    text=True,
                    timeout=30,
                    check=False,
                )
                self.assertEqual(boot_proc.returncode, 0, boot_proc.stderr)
                self.assertIn("Booted Android emulator 'bistre_ci_perf'", boot_proc.stdout)
                self.assertTrue(state_file.is_file())

                state = dict(
                    line.split("=", 1)
                    for line in state_file.read_text(encoding="utf-8").splitlines()
                    if "=" in line
                )
                self.assertEqual(state["coloredbox_preinstalled"], "1")
                emu_pid = int(state["emu_pid"])
                os.kill(emu_pid, 0)

                measure_env = {
                    **base_env,
                    "ANDROID_EMU_USE_RUNNING": "1",
                    "ANDROID_PERF_RUNS": "2",
                    "ANDROID_PERF_SETTLE_S": "0",
                    "ANDROID_PERF_JSON_OUT": str(json_out),
                }
                measure_proc = subprocess.run(
                    ["bash", str(script), str(apk_path)],
                    env=measure_env,
                    capture_output=True,
                    text=True,
                    timeout=30,
                    check=False,
                )
                self.assertEqual(measure_proc.returncode, 0, measure_proc.stderr)
                self.assertEqual(emu_calls_log.read_text(encoding="utf-8").splitlines(), ["emulator"])

                adb_calls = [
                    json.loads(line)
                    for line in adb_log.read_text(encoding="utf-8").splitlines()
                ]
                floor_installs = [
                    cmd for cmd in adb_calls if cmd == ["install", "-r", "-g", str(floor_apk_path)]
                ]
                self.assertEqual(len(floor_installs), 1)
                self.assertIn(["emu", "kill"], adb_calls)

                data = json.loads(json_out.read_text(encoding="utf-8"))
                self.assertEqual(data["coloredbox_floor_ms"], 900)
                self.assertEqual(data["median_cold_start_ms"], 940)
                self.assertEqual(data["coloredbox_delta_ms"], 40)

                # Fail closed when ANDROID_EMU_USE_RUNNING=1 points at an exited emulator PID.
                dead_proc = subprocess.run(
                    ["bash", str(script), str(apk_path)],
                    env=measure_env,
                    capture_output=True,
                    text=True,
                    timeout=30,
                    check=False,
                )
                self.assertNotEqual(dead_proc.returncode, 0)
                self.assertIn("exited before measurement started", dead_proc.stderr)
            finally:
                if emu_pid is not None:
                    try:
                        os.kill(emu_pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass

    def test_build_android_ffi_uses_thin_lto_for_x86_64_and_fat_lto_for_arm64(self) -> None:
        script_text = (SCRIPTS_DIR / "build-android-ffi.sh").read_text(encoding="utf-8")
        self.assertIn('if [ "$abi" = "x86_64" ]; then', script_text)
        self.assertIn('export CARGO_PROFILE_RELEASE_LTO="thin"', script_text)
        self.assertIn('export CARGO_PROFILE_RELEASE_CODEGEN_UNITS="16"', script_text)
        self.assertIn('export CARGO_PROFILE_RELEASE_LTO="fat"', script_text)
        self.assertIn('export CARGO_PROFILE_RELEASE_CODEGEN_UNITS="1"', script_text)

    def test_emulator_perf_reports_startup_trace_and_enforces_thresholds(self) -> None:
        import zipfile

        script = SCRIPTS_DIR / "run-android-emulator-perf.sh"
        script_text = script.read_text(encoding="utf-8")
        self.assertIn('cold_start_budget_ms="${ANDROID_COLD_START_BUDGET_MS:-650}"', script_text)
        self.assertNotIn("cold_start_hard_fail_ms", script_text)
        self.assertNotIn("ANDROID_COLD_START_HARD_FAIL_MS", script_text)
        self.assertIn('coloredbox_delta_hard_fail_ms="${ANDROID_COLOREDBOX_DELTA_HARD_FAIL_MS:-150}"', script_text)
        self.assertNotIn("display_gap_hard_fail_ms", script_text)
        self.assertIn('idle_pss_budget_mib="${ANDROID_IDLE_PSS_BUDGET_MIB:-65}"', script_text)
        self.assertIn('idle_pss_hard_fail_mib="${ANDROID_IDLE_PSS_HARD_FAIL_MIB:-80}"', script_text)
        self.assertNotIn('unzip -l "$apk" | grep', script_text)

        startup_prof = (
            REPO_ROOT / "apps/bistre_app/android/app/src/main/startup-prof.txt"
        ).read_text(encoding="utf-8")
        self.assertIn(
            "PLdev/bistre/bistre_app/MainActivity;->onFlutterUiDisplayed()V",
            startup_prof,
        )
        manifest_xml = (
            REPO_ROOT / "apps/bistre_app/android/app/src/main/AndroidManifest.xml"
        ).read_text(encoding="utf-8")
        self.assertNotIn("ImpellerLazyShaderInitialization", manifest_xml)

        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            sdk_root = root / "android-sdk"
            avd_home = root / "avd"
            emu_args_log = root / "emu_args.txt"
            apk_path = root / "app-release.apk"

            with zipfile.ZipFile(apk_path, "w") as zf:
                zf.writestr("assets/dexopt/baseline.prof", b"stub-prof")

            (sdk_root / "system-images/android-35/default/x86_64").mkdir(parents=True)
            sdkmanager = sdk_root / "cmdline-tools/latest/bin/sdkmanager"
            avdmanager = sdk_root / "cmdline-tools/latest/bin/avdmanager"
            emulator = sdk_root / "emulator/emulator"
            adb = sdk_root / "platform-tools/adb"
            for tool in (sdkmanager, avdmanager, emulator, adb):
                tool.parent.mkdir(parents=True, exist_ok=True)

            sdkmanager.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            avdmanager.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                "mkdir -p \"${ANDROID_AVD_HOME}\"\n"
                "printf 'avd.ini.encoding=UTF-8\\n' > \"${ANDROID_AVD_HOME}/bistre_ci_perf.ini\"\n",
                encoding="utf-8",
            )
            emulator.write_text(
                "#!/usr/bin/env bash\n"
                f"printf '%s\\n' \"$*\" > {str(emu_args_log)!r}\n"
                "exec sleep 30\n",
                encoding="utf-8",
            )
            adb.write_text(
                "#!/usr/bin/env python3\n"
                "import os, sys\n"
                "args = sys.argv[1:]\n"
                "disp_ts = os.environ.get('TEST_DISPLAYED_TS', '08:09:10.145')\n"
                "pss_kb = os.environ.get('TEST_PSS_KB', '61440')\n"
                "if args[:3] == ['shell', 'getprop', 'sys.boot_completed']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'getprop', 'dev.bootcomplete']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'am', 'start']:\n"
                "    print('Status: ok')\n"
                "    print('LaunchState: COLD')\n"
                "    print('TotalTime: 510')\n"
                "elif args == ['logcat', '-d']:\n"
                "    print('I/EGL     : eglInitialize complete')\n"
                "    print('I/Impeller: Using the Impeller rendering backend (OpenGLES).')\n"
                "    print('12-25 08:09:10.100  1234  1256 I flutter : [BISTRE_PERF] first_frame_ms=42 rss_bytes=10485760')\n"
                "    print(f'12-25 {disp_ts}   567   612 I ActivityTaskManager: Displayed dev.bistre.app/dev.bistre.bistre_app.MainActivity: +510ms')\n"
                "elif args[:3] == ['shell', 'dumpsys', 'meminfo']:\n"
                "    print(f'TOTAL PSS:   {pss_kb}')\n",
                encoding="utf-8",
            )
            for tool in (sdkmanager, avdmanager, emulator, adb):
                os.chmod(tool, stat.S_IRWXU)

            env = {
                **os.environ,
                "ANDROID_HOME": str(sdk_root),
                "ANDROID_SDK_ROOT": str(sdk_root),
                "ANDROID_USER_HOME": str(root / "dot-android"),
                "ANDROID_AVD_HOME": str(avd_home),
                "ANDROID_EMU_CORES": "4",
                "ANDROID_PERF_RUNS": "1",
                "ANDROID_PERF_SETTLE_S": "0",
                "ANDROID_COLOREDBOX_FLOOR_MS": "450",
            }
            proc = subprocess.run(
                ["bash", str(script), str(apk_path)],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("-cores 4", emu_args_log.read_text(encoding="utf-8"))
            self.assertIn("first_frame_ms=42", proc.stdout)
            self.assertIn("Displayed dev.bistre.app/", proc.stdout)
            self.assertIn("cold_start=510ms", proc.stdout)
            self.assertNotIn("Diagnostic Android logcat", proc.stderr)
            self.assertIn("display_gap=45ms (diagnostic)", proc.stdout)
            self.assertIn("idle_total_pss=61440KB/60MiB (budget 65MiB, hard-fail 80MiB)", proc.stdout)

            fail_env = {**env, "ANDROID_COLOREDBOX_DELTA_HARD_FAIL_MS": "50"}
            fail_proc = subprocess.run(
                ["bash", str(script), str(apk_path)],
                env=fail_env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertNotEqual(fail_proc.returncode, 0)
            self.assertIn("Diagnostic Android logcat", fail_proc.stderr)
            self.assertIn("eglInitialize complete", fail_proc.stderr)
            self.assertIn("Impeller rendering backend", fail_proc.stderr)

            # High SwiftShader display_gap (e.g. 1311ms) is reported as diagnostic telemetry and does not hard-fail.
            slow_gap = subprocess.run(
                ["bash", str(script), str(apk_path)],
                env={**env, "TEST_DISPLAYED_TS": "08:09:11.411"},
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertEqual(slow_gap.returncode, 0, slow_gap.stderr)
            self.assertIn("display_gap=1311ms (diagnostic)", slow_gap.stdout)

            # Idle PSS above 80 MiB still hard-fails.
            high_pss = subprocess.run(
                ["bash", str(script), str(apk_path)],
                env={**env, "TEST_PSS_KB": "88064"},
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertNotEqual(high_pss.returncode, 0)
            self.assertIn("idle_total_pss 88064KB (86MiB) exceeds hard-fail threshold 80MiB", high_pss.stderr)

    def test_emulator_perf_speed_profile_phase_telemetry_strict_and_pr_ratchet(self) -> None:
        import zipfile

        script = SCRIPTS_DIR / "run-android-emulator-perf.sh"

        def run_stub(
            *,
            total_times: list[int],
            extra_env: dict[str, str],
            floor_times: list[int] | None = None,
            provide_floor_apk: bool = False,
        ) -> tuple[subprocess.CompletedProcess[str], list[list[str]], pathlib.Path]:
            td_obj = tempfile.TemporaryDirectory()
            self.addCleanup(td_obj.cleanup)
            root = pathlib.Path(td_obj.name)
            sdk_root = root / "android-sdk"
            avd_home = root / "avd"
            adb_log = root / "adb_calls.jsonl"
            run_counter = root / "run_idx.txt"
            run_counter.write_text("0", encoding="utf-8")
            floor_counter = root / "floor_idx.txt"
            floor_counter.write_text("0", encoding="utf-8")
            apk_path = root / "app-release.apk"
            with zipfile.ZipFile(apk_path, "w") as zf:
                zf.writestr("assets/dexopt/baseline.prof", b"stub-prof")

            floor_apk_path = root / "coloredbox-floor.apk"
            if provide_floor_apk:
                with zipfile.ZipFile(floor_apk_path, "w") as zf:
                    zf.writestr("AndroidManifest.xml", b"stub-manifest")

            (sdk_root / "system-images/android-35/default/x86_64").mkdir(parents=True)
            sdkmanager = sdk_root / "cmdline-tools/latest/bin/sdkmanager"
            avdmanager = sdk_root / "cmdline-tools/latest/bin/avdmanager"
            emulator = sdk_root / "emulator/emulator"
            adb = sdk_root / "platform-tools/adb"
            for tool in (sdkmanager, avdmanager, emulator, adb):
                tool.parent.mkdir(parents=True, exist_ok=True)

            sdkmanager.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            avdmanager.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                "mkdir -p \"${ANDROID_AVD_HOME}\"\n"
                "printf 'avd.ini.encoding=UTF-8\\n' > \"${ANDROID_AVD_HOME}/bistre_ci_perf.ini\"\n",
                encoding="utf-8",
            )
            emulator.write_text("#!/usr/bin/env bash\nexec sleep 30\n", encoding="utf-8")
            adb.write_text(
                "#!/usr/bin/env python3\n"
                "import json, pathlib, sys\n"
                f"log = pathlib.Path({str(adb_log)!r})\n"
                f"counter = pathlib.Path({str(run_counter)!r})\n"
                f"floor_counter = pathlib.Path({str(floor_counter)!r})\n"
                f"totals = {total_times!r}\n"
                f"floors = {floor_times!r}\n"
                "args = sys.argv[1:]\n"
                "with log.open('a', encoding='utf-8') as f:\n"
                "    f.write(json.dumps(args) + '\\n')\n"
                "if args[:3] == ['shell', 'getprop', 'sys.boot_completed']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'getprop', 'dev.bootcomplete']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'am', 'start']:\n"
                "    comp = args[-1]\n"
                "    if 'coloredbox_floor' in comp:\n"
                "        idx = int(floor_counter.read_text(encoding='utf-8'))\n"
                "        floor_counter.write_text(str(idx + 1), encoding='utf-8')\n"
                "        t = floors[min(idx, len(floors) - 1)] if floors else 1000\n"
                "    else:\n"
                "        idx = int(counter.read_text(encoding='utf-8'))\n"
                "        counter.write_text(str(idx + 1), encoding='utf-8')\n"
                "        t = totals[min(idx, len(totals) - 1)]\n"
                "    print('Status: ok')\n"
                "    print('LaunchState: COLD')\n"
                "    print(f'TotalTime: {t}')\n"
                "elif args == ['logcat', '-d']:\n"
                "    run_num = int(counter.read_text(encoding='utf-8'))\n"
                "    if run_num == 1:\n"
                "        print('12-25 08:09:09.610  1234  1260 I impeller: Compiling SwiftShader pipeline shader cache (cold)')\n"
                "        print('12-25 08:09:09.680  1234  1260 I impeller: Built 12 Vulkan shaders for SwiftShader')\n"
                "    elif run_num == 2:\n"
                "        print('12-25 08:09:09.615  1234  1260 I impeller: Loaded Vulkan pipeline cache from code_cache')\n"
                "    print('12-25 08:09:09.590  1234  1256 I BistrePerf: [BISTRE_PERF] phase=process_start epoch_ms=100000')\n"
                "    print('12-25 08:09:09.770  1234  1256 I BistrePerf: [BISTRE_PERF] phase=ffi_dlopen epoch_ms=100180 dur_ms=45')\n"
                "    print('12-25 08:09:09.880  1234  1256 I flutter : [BISTRE_PERF] phase=dart_isolate_ready epoch_ms=100290')\n"
                "    print('12-25 08:09:10.100  1234  1256 I flutter : [BISTRE_PERF] phase=first_frame epoch_ms=100510 first_frame_ms=220 rss_bytes=10485760')\n"
                "    print('12-25 08:09:10.145   567   612 I ActivityTaskManager: Displayed dev.bistre.app/dev.bistre.bistre_app.MainActivity: +510ms')\n"
                "elif args[:3] == ['shell', 'dumpsys', 'meminfo']:\n"
                "    print('TOTAL PSS:   61440')\n",
                encoding="utf-8",
            )
            for tool in (sdkmanager, avdmanager, emulator, adb):
                os.chmod(tool, stat.S_IRWXU)

            env = {
                **os.environ,
                "ANDROID_HOME": str(sdk_root),
                "ANDROID_SDK_ROOT": str(sdk_root),
                "ANDROID_USER_HOME": str(root / "dot-android"),
                "ANDROID_AVD_HOME": str(avd_home),
                "ANDROID_PERF_SETTLE_S": "0",
                **extra_env,
            }
            if provide_floor_apk and "ANDROID_COLOREDBOX_FLOOR_APK" not in env:
                env["ANDROID_COLOREDBOX_FLOOR_APK"] = str(floor_apk_path)
            proc = subprocess.run(
                ["bash", str(script), str(apk_path)],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            adb_calls = (
                [json.loads(line) for line in adb_log.read_text(encoding="utf-8").splitlines()]
                if adb_log.is_file()
                else []
            )
            return proc, adb_calls, root

        with tempfile.TemporaryDirectory() as out_td:
            out_dir = pathlib.Path(out_td)

            # 0) Fail fast when ColoredBox floor calibration is missing.
            proc_missing_floor, adb_missing, _ = run_stub(
                total_times=[1100, 1100, 1100, 1100, 1100],
                extra_env={"ANDROID_PERF_MODE": "strict"},
            )
            self.assertNotEqual(proc_missing_floor.returncode, 0)
            self.assertIn("ColoredBox floor calibration required", proc_missing_floor.stderr)
            self.assertEqual(adb_missing, [])

            # 1) Strict main ColoredBox delta gate: 5-run default, same-runner floor APK calibration,
            #    speed-profile before am start, pm clear before Run 1 only, Impeller Run 1 vs Run 2,
            #    fails when delta == 151ms (1651 - 1500), writes phase telemetry JSON and updates
            #    main_best_delta_ms in baseline JSON even when gate fails.
            json_path = out_dir / "strict.json"
            summary_path = out_dir / "summary.md"
            baseline_path = out_dir / "baseline.json"
            proc_strict_fail, adb_calls, _ = run_stub(
                total_times=[1720, 1645, 1651, 1655, 1649],
                floor_times=[1520, 1495, 1500, 1510, 1498],
                provide_floor_apk=True,
                extra_env={
                    "ANDROID_PERF_MODE": "strict",
                    "ANDROID_PERF_JSON_OUT": str(json_path),
                    "ANDROID_PERF_SUMMARY_OUT": str(summary_path),
                    "ANDROID_PERF_UPDATE_BASELINE_FILE": str(baseline_path),
                },
            )
            self.assertNotEqual(proc_strict_fail.returncode, 0)
            self.assertIn("ColoredBox baseline delta 151ms", proc_strict_fail.stderr)
            self.assertIn("coloredbox_delta_main_150ms threshold 150ms", proc_strict_fail.stderr)
            self.assertIn(
                "process_start=0ms -> ffi_dlopen=180ms -> dart_isolate_ready=290ms -> first_frame=510ms (ffi_dlopen_dur=45ms)",
                proc_strict_fail.stdout,
            )
            self.assertIn(
                "process_start->ffi_dlopen=180ms | ffi_dlopen->dart_isolate_ready=110ms | dart_isolate_ready->first_frame=220ms | first_frame->displayed=45ms (bottleneck=dart_isolate_ready->first_frame:220ms)",
                proc_strict_fail.stdout,
            )
            self.assertIn(
                "impeller_run1_vs_run2: run1(pm_clear)=1720ms (impeller_lines=2) vs run2(code_cache)=1645ms (impeller_lines=1) delta=-75ms impeller_lines_delta=-1",
                proc_strict_fail.stdout,
            )

            compile_cmd = ["shell", "cmd", "package", "compile", "-m", "speed-profile", "-f", "dev.bistre.app"]
            pm_clear_cmd = ["shell", "pm", "clear", "dev.bistre.app"]
            uninstall_floor_cmd = ["uninstall", "dev.bistre.coloredbox_floor"]
            self.assertIn(compile_cmd, adb_calls)
            self.assertIn(uninstall_floor_cmd, adb_calls)
            self.assertEqual(adb_calls.count(pm_clear_cmd), 1)
            bistre_start_indices = [
                i
                for i, cmd in enumerate(adb_calls)
                if cmd[:3] == ["shell", "am", "start"] and "dev.bistre.app" in cmd[-1]
            ]
            floor_start_indices = [
                i
                for i, cmd in enumerate(adb_calls)
                if cmd[:3] == ["shell", "am", "start"] and "coloredbox_floor" in cmd[-1]
            ]
            self.assertEqual(len(bistre_start_indices), 5)
            self.assertEqual(len(floor_start_indices), 5)
            self.assertLess(adb_calls.index(compile_cmd), adb_calls.index(pm_clear_cmd))
            self.assertLess(adb_calls.index(pm_clear_cmd), bistre_start_indices[0])

            data = json.loads(json_path.read_text(encoding="utf-8"))
            self.assertEqual(data["release_promotion_blocker"], "v3.0.0")
            self.assertEqual(data["hardware_arm64_hard_target_ms"], 900)
            self.assertEqual(data["hardware_arm64_stretch_target_ms"], 350)
            self.assertEqual(data["median_cold_start_ms"], 1651)
            self.assertEqual(data["coloredbox_floor_ms"], 1500)
            self.assertEqual(data["coloredbox_floor_source"], "measured")
            self.assertEqual(data["coloredbox_delta_ms"], 151)
            self.assertEqual(data["effective_delta_threshold_ms"], 150)
            self.assertNotIn("cold_start_hard_fail_ms", data)
            self.assertEqual(data["median_display_gap_ms"], 45)
            self.assertNotIn("display_gap_hard_fail_ms", data)
            self.assertEqual(data["idle_pss_hard_fail_mib"], 80)
            self.assertEqual(data["phases_median_ms"]["process_start_ms"], 0)
            self.assertEqual(data["phases_median_ms"]["ffi_dlopen_ms"], 180)
            self.assertEqual(data["phases_median_ms"]["ffi_dlopen_dur_ms"], 45)
            self.assertEqual(data["phases_median_ms"]["dart_isolate_ready_ms"], 290)
            self.assertEqual(data["phases_median_ms"]["first_frame_ms"], 510)
            self.assertEqual(data["phase_deltas_median_ms"]["process_start_to_ffi_dlopen_ms"], 180)
            self.assertEqual(data["phase_deltas_median_ms"]["ffi_dlopen_to_dart_isolate_ready_ms"], 110)
            self.assertEqual(data["phase_deltas_median_ms"]["dart_isolate_ready_to_first_frame_ms"], 220)
            self.assertEqual(data["phase_deltas_median_ms"]["process_start_to_dart_isolate_ready_ms"], 290)
            self.assertEqual(data["phase_deltas_median_ms"]["process_start_to_first_frame_ms"], 510)
            self.assertEqual(data["phase_deltas_median_ms"]["first_frame_to_displayed_ms"], 45)
            self.assertEqual(
                data["bottleneck_phase"],
                {"stage": "dart_isolate_ready->first_frame", "delta_ms": 220},
            )
            impeller_diag = data["impeller_diagnostic"]
            self.assertEqual(impeller_diag["run1_post_pm_clear"]["cold_start_ms"], 1720)
            self.assertEqual(impeller_diag["run1_post_pm_clear"]["impeller_log_count"], 2)
            self.assertEqual(impeller_diag["run2_retained_code_cache"]["cold_start_ms"], 1645)
            self.assertEqual(impeller_diag["run2_retained_code_cache"]["impeller_log_count"], 1)
            self.assertEqual(impeller_diag["cold_start_delta_ms"], -75)
            self.assertEqual(impeller_diag["impeller_log_count_delta"], -1)
            self.assertFalse(data["passed"])
            baseline_saved = json.loads(baseline_path.read_text(encoding="utf-8"))
            self.assertEqual(baseline_saved["main_best_delta_ms"], 151)
            self.assertEqual(baseline_saved["last_delta_ms"], 151)
            self.assertEqual(baseline_saved["last_coloredbox_floor_ms"], 1500)
            summary_text = summary_path.read_text(encoding="utf-8")
            self.assertIn("process_start=0ms -> ffi_dlopen=180ms", summary_text)
            self.assertIn("headless SwiftShader `ColoredBox` delta ratchet `<= 150 ms`", summary_text)
            self.assertIn("physical `arm64-v8a` hardware targets `<= 900 ms` hard / `350 ms` stretch", summary_text)
            self.assertIn("Impeller Run 1 (`pm clear`) vs Run 2 (retained `code_cache`)", summary_text)
            self.assertIn("| `process_start -> ffi_dlopen` | `180ms` |", summary_text)
            self.assertIn("| `ffi_dlopen -> dart_isolate_ready` | `110ms` |", summary_text)
            self.assertIn("| `dart_isolate_ready -> first_frame` | `220ms` |", summary_text)
            self.assertIn("| `first_frame -> Displayed` (`display_gap`) | `45ms` |", summary_text)
            self.assertIn("| `ColoredBox` floor (`measured`) | `1500ms` |", summary_text)
            self.assertIn("| `ColoredBox` delta (`TotalTime - floor`) | `151ms` |", summary_text)
            self.assertIn("telemetry/diagnostic; not hard-failed on SwiftShader", summary_text)
            self.assertIn("`dart_isolate_ready->first_frame` (`220 ms`)", summary_text)

            ci_doc = (REPO_ROOT / "docs/CI_AND_RELEASE.md").read_text(encoding="utf-8")
            self.assertIn("coloredbox_delta_hard_fail_ms = 150", ci_doc)
            self.assertIn("max(ceil(main_best_delta_ms * 1.05), 75 ms)", ci_doc)
            self.assertIn("<= 900 ms", ci_doc)
            self.assertIn("350 ms", ci_doc)
            self.assertNotIn("\u2014", ci_doc)

            # 2) Strict main ColoredBox delta passes even at 1743ms absolute SwiftShader median
            #    when floor is 1650ms (delta 93ms <= 150ms), and updates main_best_delta_ms to 93.
            proc_strict_pass, _, _ = run_stub(
                total_times=[1780, 1740, 1743, 1750, 1738],
                extra_env={
                    "ANDROID_PERF_MODE": "strict",
                    "ANDROID_COLOREDBOX_FLOOR_MS": "1650",
                    "ANDROID_PERF_UPDATE_BASELINE_FILE": str(baseline_path),
                },
            )
            self.assertEqual(proc_strict_pass.returncode, 0, proc_strict_pass.stderr)
            self.assertEqual(
                json.loads(baseline_path.read_text(encoding="utf-8"))["main_best_delta_ms"],
                93,
            )

            # 3) PR delta ratchet mode: ceil(100 * 1.05) == 105; passes at delta 105 (1705 - 1600),
            #    fails at delta 106 (1706 - 1600) regardless of absolute SwiftShader median > 1250ms.
            baseline_path.write_text(json.dumps({"main_best_delta_ms": 100}), encoding="utf-8")
            ratchet_ok_json = out_dir / "ratchet_ok.json"
            proc_ratchet_ok, _, _ = run_stub(
                total_times=[1705, 1705, 1705, 1705, 1705],
                extra_env={
                    "ANDROID_PERF_MODE": "pr_ratchet",
                    "ANDROID_COLOREDBOX_FLOOR_MS": "1600",
                    "ANDROID_PERF_BASELINE_FILE": str(baseline_path),
                    "ANDROID_PERF_JSON_OUT": str(ratchet_ok_json),
                },
            )
            self.assertEqual(proc_ratchet_ok.returncode, 0, proc_ratchet_ok.stderr)
            ok_data = json.loads(ratchet_ok_json.read_text(encoding="utf-8"))
            self.assertEqual(ok_data["effective_delta_threshold_ms"], 105)
            self.assertEqual(ok_data["main_best_delta_ms"], 100)
            self.assertEqual(ok_data["coloredbox_delta_ms"], 105)
            self.assertEqual(ok_data["baseline_source"], "baseline_file")
            self.assertTrue(ok_data["passed"])

            proc_ratchet_fail, _, _ = run_stub(
                total_times=[1706, 1706, 1706, 1706, 1706],
                extra_env={
                    "ANDROID_PERF_MODE": "pr_ratchet",
                    "ANDROID_COLOREDBOX_FLOOR_MS": "1600",
                    "ANDROID_PERF_BASELINE_FILE": str(baseline_path),
                },
            )
            self.assertNotEqual(proc_ratchet_fail.returncode, 0)
            self.assertIn("ColoredBox baseline delta 106ms", proc_ratchet_fail.stderr)
            self.assertIn("pr_ratchet threshold 105ms", proc_ratchet_fail.stderr)

            # 4) Unclamped PR delta ratchet: ceil(200 * 1.05) == 210 (not clamped to 150 or 1250).
            baseline_path.write_text(json.dumps({"main_best_delta_ms": 200}), encoding="utf-8")
            unclamped_json = out_dir / "ratchet_unclamped.json"
            proc_unclamped_ok, _, _ = run_stub(
                total_times=[1810, 1810, 1810, 1810, 1810],
                extra_env={
                    "ANDROID_PERF_MODE": "pr_ratchet",
                    "ANDROID_COLOREDBOX_FLOOR_MS": "1600",
                    "ANDROID_PERF_BASELINE_FILE": str(baseline_path),
                    "ANDROID_PERF_JSON_OUT": str(unclamped_json),
                },
            )
            self.assertEqual(proc_unclamped_ok.returncode, 0, proc_unclamped_ok.stderr)
            unclamped_data = json.loads(unclamped_json.read_text(encoding="utf-8"))
            self.assertEqual(unclamped_data["effective_delta_threshold_ms"], 210)
            self.assertEqual(unclamped_data["coloredbox_delta_ms"], 210)

            proc_unclamped_fail, _, _ = run_stub(
                total_times=[1811, 1811, 1811, 1811, 1811],
                extra_env={
                    "ANDROID_PERF_MODE": "pr_ratchet",
                    "ANDROID_COLOREDBOX_FLOOR_MS": "1600",
                    "ANDROID_PERF_BASELINE_FILE": str(baseline_path),
                },
            )
            self.assertNotEqual(proc_unclamped_fail.returncode, 0)
            self.assertIn("pr_ratchet threshold 210ms", proc_unclamped_fail.stderr)

            # 5) PR delta ratchet fallback when no baseline file exists yet (defaults to 150ms delta).
            fallback_json = out_dir / "ratchet_fallback.json"
            proc_fallback, _, _ = run_stub(
                total_times=[1750, 1750, 1750, 1750, 1750],
                extra_env={
                    "ANDROID_PERF_MODE": "pr_ratchet",
                    "ANDROID_COLOREDBOX_FLOOR_MS": "1600",
                    "ANDROID_PERF_BASELINE_FILE": str(out_dir / "missing.json"),
                    "ANDROID_PERF_JSON_OUT": str(fallback_json),
                },
            )
            self.assertEqual(proc_fallback.returncode, 0, proc_fallback.stderr)
            fb_data = json.loads(fallback_json.read_text(encoding="utf-8"))
            self.assertEqual(fb_data["baseline_source"], "fallback")
            self.assertEqual(fb_data["effective_delta_threshold_ms"], 150)
            self.assertEqual(fb_data["coloredbox_delta_ms"], 150)
            self.assertEqual(fb_data["ratchet_min_threshold_ms"], 75)

            # 6) PR delta ratchet noise floor when main_best_delta_ms == 0:
            #    default 75ms floor passes +32ms and +75ms, fails +76ms, applies to env
            #    baselines too, respects explicit ANDROID_PERF_RATCHET_MIN_THRESHOLD_MS
            #    overrides, and rejects invalid non-integer values.
            baseline_path.write_text(json.dumps({"main_best_delta_ms": 0}), encoding="utf-8")
            zero_32_json = out_dir / "ratchet_zero_32.json"
            proc_zero_32, _, _ = run_stub(
                total_times=[1632, 1632, 1632, 1632, 1632],
                extra_env={
                    "ANDROID_PERF_MODE": "pr_ratchet",
                    "ANDROID_COLOREDBOX_FLOOR_MS": "1600",
                    "ANDROID_PERF_BASELINE_FILE": str(baseline_path),
                    "ANDROID_PERF_JSON_OUT": str(zero_32_json),
                },
            )
            self.assertEqual(proc_zero_32.returncode, 0, proc_zero_32.stderr)
            self.assertIn("effective_delta_threshold_ms=75", proc_zero_32.stdout)
            self.assertIn("ratchet_min_threshold_ms=75", proc_zero_32.stdout)
            zero_32_data = json.loads(zero_32_json.read_text(encoding="utf-8"))
            self.assertEqual(zero_32_data["main_best_delta_ms"], 0)
            self.assertEqual(zero_32_data["baseline_source"], "baseline_file")
            self.assertEqual(zero_32_data["effective_delta_threshold_ms"], 75)
            self.assertEqual(zero_32_data["ratchet_min_threshold_ms"], 75)
            self.assertEqual(zero_32_data["coloredbox_delta_ms"], 32)
            self.assertTrue(zero_32_data["passed"])

            proc_zero_75, _, _ = run_stub(
                total_times=[1675, 1675, 1675, 1675, 1675],
                extra_env={
                    "ANDROID_PERF_MODE": "pr_ratchet",
                    "ANDROID_COLOREDBOX_FLOOR_MS": "1600",
                    "ANDROID_PERF_BASELINE_FILE": str(baseline_path),
                },
            )
            self.assertEqual(proc_zero_75.returncode, 0, proc_zero_75.stderr)

            proc_zero_76, _, _ = run_stub(
                total_times=[1676, 1676, 1676, 1676, 1676],
                extra_env={
                    "ANDROID_PERF_MODE": "pr_ratchet",
                    "ANDROID_COLOREDBOX_FLOOR_MS": "1600",
                    "ANDROID_PERF_BASELINE_FILE": str(baseline_path),
                },
            )
            self.assertNotEqual(proc_zero_76.returncode, 0)
            self.assertIn("ColoredBox baseline delta 76ms", proc_zero_76.stderr)
            self.assertIn("pr_ratchet threshold 75ms", proc_zero_76.stderr)

            zero_env_json = out_dir / "ratchet_zero_env.json"
            proc_zero_env, _, _ = run_stub(
                total_times=[1632, 1632, 1632, 1632, 1632],
                extra_env={
                    "ANDROID_PERF_MODE": "pr_ratchet",
                    "ANDROID_COLOREDBOX_FLOOR_MS": "1600",
                    "ANDROID_MAIN_BEST_DELTA_MS": "0",
                    "ANDROID_PERF_JSON_OUT": str(zero_env_json),
                },
            )
            self.assertEqual(proc_zero_env.returncode, 0, proc_zero_env.stderr)
            zero_env_data = json.loads(zero_env_json.read_text(encoding="utf-8"))
            self.assertEqual(zero_env_data["baseline_source"], "env")
            self.assertEqual(zero_env_data["effective_delta_threshold_ms"], 75)
            self.assertEqual(zero_env_data["ratchet_min_threshold_ms"], 75)

            override_ok_json = out_dir / "ratchet_override_ok.json"
            proc_override_ok, _, _ = run_stub(
                total_times=[1640, 1640, 1640, 1640, 1640],
                extra_env={
                    "ANDROID_PERF_MODE": "pr_ratchet",
                    "ANDROID_COLOREDBOX_FLOOR_MS": "1600",
                    "ANDROID_PERF_BASELINE_FILE": str(baseline_path),
                    "ANDROID_PERF_RATCHET_MIN_THRESHOLD_MS": "40",
                    "ANDROID_PERF_JSON_OUT": str(override_ok_json),
                },
            )
            self.assertEqual(proc_override_ok.returncode, 0, proc_override_ok.stderr)
            self.assertIn("ratchet_min_threshold_ms=40", proc_override_ok.stdout)
            override_data = json.loads(override_ok_json.read_text(encoding="utf-8"))
            self.assertEqual(override_data["effective_delta_threshold_ms"], 40)
            self.assertEqual(override_data["ratchet_min_threshold_ms"], 40)

            proc_override_fail, _, _ = run_stub(
                total_times=[1641, 1641, 1641, 1641, 1641],
                extra_env={
                    "ANDROID_PERF_MODE": "pr_ratchet",
                    "ANDROID_COLOREDBOX_FLOOR_MS": "1600",
                    "ANDROID_PERF_BASELINE_FILE": str(baseline_path),
                    "ANDROID_PERF_RATCHET_MIN_THRESHOLD_MS": "40",
                },
            )
            self.assertNotEqual(proc_override_fail.returncode, 0)
            self.assertIn("ColoredBox baseline delta 41ms", proc_override_fail.stderr)
            self.assertIn("pr_ratchet threshold 40ms", proc_override_fail.stderr)

            proc_invalid_floor, adb_invalid_floor, _ = run_stub(
                total_times=[1600, 1600, 1600, 1600, 1600],
                extra_env={
                    "ANDROID_PERF_MODE": "pr_ratchet",
                    "ANDROID_COLOREDBOX_FLOOR_MS": "1600",
                    "ANDROID_PERF_RATCHET_MIN_THRESHOLD_MS": "-5",
                },
            )
            self.assertEqual(proc_invalid_floor.returncode, 2)
            self.assertIn("ANDROID_PERF_RATCHET_MIN_THRESHOLD_MS must be a non-negative integer", proc_invalid_floor.stderr)
            self.assertEqual(adb_invalid_floor, [])

    def test_emulator_perf_parses_meminfo_categories_and_coloredbox_idle_pss_delta(self) -> None:
        import zipfile

        script = SCRIPTS_DIR / "run-android-emulator-perf.sh"
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            sdk_root = root / "android-sdk"
            avd_home = root / "avd"
            state_file = root / "adb_state.json"
            state_file.write_text(json.dumps({"cb_mem": 0, "app_mem": 0}), encoding="utf-8")
            baseline_apk = root / "coloredbox-floor-x86_64-release.apk"
            app_apk = root / "app-x86_64-release.apk"
            for apk_file in (baseline_apk, app_apk):
                with zipfile.ZipFile(apk_file, "w") as zf:
                    zf.writestr("assets/dexopt/baseline.prof", b"stub-prof")

            (sdk_root / "system-images/android-35/default/x86_64").mkdir(parents=True)
            sdkmanager = sdk_root / "cmdline-tools/latest/bin/sdkmanager"
            avdmanager = sdk_root / "cmdline-tools/latest/bin/avdmanager"
            emulator = sdk_root / "emulator/emulator"
            adb = sdk_root / "platform-tools/adb"
            for tool in (sdkmanager, avdmanager, emulator, adb):
                tool.parent.mkdir(parents=True, exist_ok=True)

            sdkmanager.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            avdmanager.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                "mkdir -p \"${ANDROID_AVD_HOME}\"\n"
                "printf 'avd.ini.encoding=UTF-8\\n' > \"${ANDROID_AVD_HOME}/bistre_ci_perf.ini\"\n",
                encoding="utf-8",
            )
            emulator.write_text("#!/usr/bin/env bash\nexec sleep 30\n", encoding="utf-8")
            adb.write_text(
                "#!/usr/bin/env python3\n"
                "import json, pathlib, sys\n"
                f"state_p = pathlib.Path({str(state_file)!r})\n"
                "args = sys.argv[1:]\n"
                "state = json.loads(state_p.read_text(encoding='utf-8'))\n"
                "if args[:3] == ['shell', 'getprop', 'sys.boot_completed']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'getprop', 'dev.bootcomplete']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'am', 'start']:\n"
                "    print('Status: ok')\n"
                "    print('LaunchState: COLD')\n"
                "    print('TotalTime: 900' if 'coloredbox_floor' in args[-1] else 'TotalTime: 960')\n"
                "elif args == ['logcat', '-d']:\n"
                "    print('12-25 08:09:09.590  1234  1256 I BistrePerf: [BISTRE_PERF] phase=process_start epoch_ms=100000')\n"
                "    print('12-25 08:09:10.041  1234  1256 I flutter : [BISTRE_PERF] phase=first_frame epoch_ms=100451 first_frame_ms=220')\n"
                "    print('12-25 08:09:10.500   567   612 I ActivityTaskManager: Displayed dev.bistre.app/dev.bistre.bistre_app.MainActivity: +960ms')\n"
                "elif args[:3] == ['shell', 'dumpsys', 'meminfo']:\n"
                "    is_floor = len(args) >= 4 and args[3] == 'dev.bistre.coloredbox_floor'\n"
                "    if is_floor:\n"
                "        idx = state['cb_mem']\n"
                "        state['cb_mem'] = idx + 1\n"
                "        off = [0, 100, -100][idx % 3]\n"
                "        nh, dh, st, so, apk, dex, egl, gl, gr, tot = 9000+off, 2500+off, 320, 8000, 3000, 1800, 11000, 7000, 18000, 52000+off\n"
                "    else:\n"
                "        idx = state['app_mem']\n"
                "        state['app_mem'] = idx + 1\n"
                "        off = [200, 0, -200][idx % 3]\n"
                "        nh, dh, st, so, apk, dex, egl, gl, gr, tot = 16000+off, 3600+off, 512, 12000, 5400, 3100, 11200, 7200, 18400, 60000+off\n"
                "    state_p.write_text(json.dumps(state), encoding='utf-8')\n"
                "    pkg = args[3] if len(args) >= 4 else 'dev.bistre.app'\n"
                "    print(f'** MEMINFO in pid 1234 [{pkg}] **')\n"
                "    print(f'  Native Heap    {nh}    {nh}        0        0    {nh}')\n"
                "    print(f'  Dalvik Heap     {dh}     {dh}        0        0     {dh}')\n"
                "    print(f'        Stack      {st}      {st}        0        0      {st}')\n"
                "    print(f'     .so mmap    {so}     1000    10000        0    20000')\n"
                "    print(f'    .apk mmap     {apk}        0     5000        0     9000')\n"
                "    print(f'    .dex mmap     {dex}      100     2800        0     6000')\n"
                "    print(f'   EGL mtrack    {egl}    {egl}        0        0    {egl}')\n"
                "    print(f'    GL mtrack     {gl}     {gl}        0        0     {gl}')\n"
                "    print(f'        TOTAL    {tot}    40000    18000        0   100000')\n"
                "    print('')\n"
                "    print(' App Summary')\n"
                "    print(f'         Native Heap:    {nh}')\n"
                "    print(f'            Graphics:    {gr}')\n"
                "    print(f'               Stack:      {st}')\n"
                "    print(f'           TOTAL PSS:    {tot}            TOTAL RSS:   100000')\n",
                encoding="utf-8",
            )
            for tool in (sdkmanager, avdmanager, emulator, adb):
                os.chmod(tool, stat.S_IRWXU)

            json_out = root / "meminfo.json"
            summary_out = root / "meminfo.md"
            env = {
                **os.environ,
                "ANDROID_HOME": str(sdk_root),
                "ANDROID_SDK_ROOT": str(sdk_root),
                "ANDROID_USER_HOME": str(root / "dot-android"),
                "ANDROID_AVD_HOME": str(avd_home),
                "ANDROID_PERF_RUNS": "3",
                "ANDROID_PERF_SETTLE_S": "0",
                "ANDROID_COLOREDBOX_FLOOR_APK": str(baseline_apk),
                "ANDROID_PERF_JSON_OUT": str(json_out),
                "ANDROID_PERF_SUMMARY_OUT": str(summary_out),
            }
            proc = subprocess.run(
                ["bash", str(script), str(app_apk)],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            data = json.loads(json_out.read_text(encoding="utf-8"))
            self.assertEqual(data["idle_pss_breakdown_median_kb"]["native_heap_kb"], 16000)
            self.assertEqual(data["idle_pss_breakdown_median_kb"]["dalvik_heap_kb"], 3600)
            self.assertEqual(data["idle_pss_breakdown_median_kb"]["graphics_egl_gl_kb"], 18400)
            self.assertEqual(data["idle_pss_breakdown_median_kb"]["so_mmap_kb"], 12000)
            self.assertEqual(data["idle_pss_breakdown_median_kb"]["dex_oat_mmap_kb"], 3100)
            self.assertEqual(data["idle_pss_breakdown_median_kb"]["stack_kb"], 512)
            self.assertEqual(data["idle_pss_breakdown_median_kb"]["total_pss_kb"], 60000)
            self.assertEqual(
                data["coloredbox_idle_pss_breakdown_median_kb"]["native_heap_kb"], 9000
            )
            self.assertEqual(
                data["coloredbox_idle_pss_breakdown_median_kb"]["graphics_egl_gl_kb"], 18000
            )
            self.assertEqual(data["coloredbox_idle_pss_floor_kb"], 52000)
            self.assertEqual(data["coloredbox_idle_pss_delta_kb"], 8000)
            self.assertEqual(data["coloredbox_idle_pss_runs_kb"], [52000, 52100, 51900])
            self.assertIn("idle_pss_breakdown: Native Heap=16000KB (15.6MiB)", proc.stdout)
            self.assertIn("Graphics/EGL/GL=18400KB (18.0MiB)", proc.stdout)
            self.assertIn(
                "coloredbox_idle_pss_floor=52000KB/51MiB bistre_over_floor_delta=+8000KB/+7.81MiB",
                proc.stdout,
            )
            self.assertIn(
                "coloredbox_idle_pss_breakdown: Native Heap=9000KB (8.8MiB)", proc.stdout
            )
            summary_text = summary_out.read_text(encoding="utf-8")
            self.assertIn(
                "| `Native Heap` | `16000` | `15.6` | `9000` | `+7000` |", summary_text
            )
            self.assertIn(
                "| `Graphics/EGL/GL` | `18400` | `18.0` | `18000` | `+400` |", summary_text
            )
            self.assertIn(
                "ColoredBox idle PSS floor (median of 3):** `52000 KB` / `51 MiB`", summary_text
            )

    def test_android_meminfo_parser_extracts_categories_and_medians(self) -> None:
        if str(SCRIPTS_DIR) not in sys.path:
            sys.path.insert(0, str(SCRIPTS_DIR))
        import android_meminfo_parser as parser

        sample_full = """Applications Memory Usage (in Kilobytes):
Uptime: 123456 Realtime: 123456

** MEMINFO in pid 4321 [dev.bistre.app] **
                   Pss  Private  Private  SwapPss      Rss     Heap     Heap     Heap
                 Total    Dirty    Clean    Dirty    Total     Size    Alloc     Free
                ------   ------   ------   ------   ------   ------   ------   ------
  Native Heap    15234    15100       12      120    16200    24576    18432     6144
  Dalvik Heap     4312     4200        0       40     5100     8192     4312     3880
 Dalvik Other     1240     1180        0        0     1300
        Stack      620      620        0        0      620
       Ashmem      412      120      292        0     1024
    Other dev       12        0       12        0      256
     .so mmap    28450     1020    14200        0    48900
    .jar mmap        0        0        0        0        0
    .apk mmap     1840        0      920        0     3200
    .ttf mmap      520        0      480        0      900
    .dex mmap     2110       40     1920        0     2800
    .oat mmap     3420        0     2800        0     4500
    .art mmap     1650      980      320        0     3100
   Other mmap      310        4      180        0      800
      Gfx dev      500      500        0        0      500
   EGL mtrack     6400     6400        0        0     6400
    GL mtrack     3200     3200        0        0     3200
      Unknown     4850     4800        0       20     4900
        TOTAL    75080    38164    20936      180   102800    32768    22744    10024

 App Summary
                       Pss(KB)                        Rss(KB)
                        ------                         ------
           Java Heap:     5962                          8200
         Native Heap:    15234                         16200
                Code:    36340                         60300
               Stack:      620                           620
            Graphics:    10100                         10100
       Private Other:     6424
              System:      400
             Unknown:

           TOTAL PSS:    75080            TOTAL RSS:   102800       TOTAL SWAP PSS:      180
"""
        parsed = parser.parse_meminfo_pss(sample_full)
        self.assertEqual(parsed["native_heap_kb"], 15234)
        self.assertEqual(parsed["dalvik_heap_kb"], 4312)
        self.assertEqual(parsed["dalvik_other_kb"], 1240)
        self.assertEqual(parsed["so_mmap_kb"], 28450)
        self.assertEqual(parsed["dex_oat_mmap_kb"], 5530)
        self.assertEqual(parsed["apk_mmap_kb"], 1840)
        self.assertEqual(parsed["ttf_mmap_kb"], 520)
        self.assertEqual(parsed["art_mmap_kb"], 1650)
        self.assertEqual(parsed["other_mmap_kb"], 310)
        self.assertEqual(parsed["graphics_egl_gl_kb"], 10100)
        self.assertEqual(parsed["stack_kb"], 620)
        self.assertEqual(parsed["ashmem_kb"], 412)
        self.assertEqual(parsed["unknown_kb"], 4850)
        self.assertEqual(parsed["other_kb"], 12)
        self.assertEqual(parsed["total_pss_kb"], 75080)

        # App Summary Graphics fallback when Gfx/EGL/GL mtrack rows are absent
        sample_summary_gfx = """
  Native Heap    10000    10000        0        0    10000
  Dalvik Heap     2000     2000        0        0     2000
        TOTAL    20000    12000        0        0    20000

 App Summary
            Graphics:     3500
           TOTAL PSS:    20000
"""
        parsed_gfx = parser.parse_meminfo_pss(sample_summary_gfx)
        self.assertEqual(parsed_gfx["graphics_egl_gl_kb"], 3500)
        self.assertEqual(parsed_gfx["total_pss_kb"], 20000)

        # Minimal TOTAL PSS stub preserves total_pss_kb without fabricating zeroes
        parsed_stub = parser.parse_meminfo_pss("TOTAL PSS:   78615\n")
        self.assertEqual(parsed_stub["total_pss_kb"], 78615)
        self.assertIsNone(parsed_stub["native_heap_kb"])
        self.assertIsNone(parsed_stub["so_mmap_kb"])

        # Multi-run median and formatting
        run2 = dict(parsed)
        run2["native_heap_kb"] = 17234
        run2["total_pss_kb"] = 77080
        run3 = dict(parsed)
        run3["native_heap_kb"] = 16234
        run3["total_pss_kb"] = 76080
        med = parser.summarize_meminfo_runs([parsed, run2, run3])
        self.assertEqual(med["native_heap_kb"], 16234)
        self.assertEqual(med["total_pss_kb"], 76080)

        stdout_line = parser.format_meminfo_stdout(med)
        self.assertIn("Native Heap=16234KB (15.9MiB)", stdout_line)
        self.assertIn("Dalvik Other=1240KB (1.2MiB)", stdout_line)
        self.assertIn(".dex/.oat mmap=5530KB (5.4MiB)", stdout_line)
        self.assertIn(".apk mmap=1840KB (1.8MiB)", stdout_line)
        self.assertIn(".ttf mmap=520KB (0.5MiB)", stdout_line)
        self.assertIn(".art mmap=1650KB (1.6MiB)", stdout_line)
        self.assertIn("Other mmap=310KB (0.3MiB)", stdout_line)
        self.assertIn("Graphics/EGL/GL=10100KB (9.9MiB)", stdout_line)
        self.assertIn("Total PSS=76080KB (74.3MiB)", stdout_line)

        md_table = parser.format_meminfo_markdown(med)
        self.assertIn("| `Native Heap` | `16234` | `15.9` |", md_table)
        self.assertIn("| `Dalvik Other` | `1240` | `1.2` |", md_table)
        self.assertIn("| `.apk mmap` | `1840` | `1.8` |", md_table)
        self.assertIn("| `.ttf mmap` | `520` | `0.5` |", md_table)
        self.assertIn("| `.art mmap` | `1650` | `1.6` |", md_table)
        self.assertIn("| `Other mmap` | `310` | `0.3` |", md_table)
        self.assertIn("| `Total PSS` | `76080` | `74.3` |", md_table)

    def test_emulator_perf_emits_meminfo_category_breakdown(self) -> None:
        import zipfile

        script = SCRIPTS_DIR / "run-android-emulator-perf.sh"
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            sdk_root = root / "android-sdk"
            avd_home = root / "avd"
            apk_path = root / "app-x86_64-release.apk"
            json_out = root / "android-perf.json"
            summary_out = root / "summary.md"

            with zipfile.ZipFile(apk_path, "w") as zf:
                zf.writestr("assets/dexopt/baseline.prof", b"stub-prof")

            (sdk_root / "system-images/android-35/default/x86_64").mkdir(parents=True)
            sdkmanager = sdk_root / "cmdline-tools/latest/bin/sdkmanager"
            avdmanager = sdk_root / "cmdline-tools/latest/bin/avdmanager"
            emulator = sdk_root / "emulator/emulator"
            adb = sdk_root / "platform-tools/adb"
            for tool in (sdkmanager, avdmanager, emulator, adb):
                tool.parent.mkdir(parents=True, exist_ok=True)

            sdkmanager.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            avdmanager.write_text(
                "#!/usr/bin/env bash\nset -euo pipefail\n"
                "mkdir -p \"${ANDROID_AVD_HOME}\"\n"
                "printf 'avd.ini.encoding=UTF-8\\n' > \"${ANDROID_AVD_HOME}/bistre_ci_perf.ini\"\n",
                encoding="utf-8",
            )
            emulator.write_text("#!/usr/bin/env bash\nexec sleep 30\n", encoding="utf-8")
            adb.write_text(
                "#!/usr/bin/env python3\n"
                "import sys\n"
                "args = sys.argv[1:]\n"
                "if args[:3] == ['shell', 'getprop', 'sys.boot_completed']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'getprop', 'dev.bootcomplete']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'am', 'start']:\n"
                "    print('Status: ok\\nLaunchState: COLD\\nTotalTime: 510')\n"
                "elif args == ['logcat', '-d']:\n"
                "    print('12-25 08:09:10.100  1234  1256 I flutter : [BISTRE_PERF] first_frame_ms=42 rss_bytes=10485760')\n"
                "    print('12-25 08:09:10.145   567   612 I ActivityTaskManager: Displayed dev.bistre.app/dev.bistre.bistre_app.MainActivity: +510ms')\n"
                "elif args[:3] == ['shell', 'dumpsys', 'meminfo']:\n"
                "    print('  Native Heap    14000    14000        0        0    15000')\n"
                "    print('  Dalvik Heap     3200     3200        0        0     4000')\n"
                "    print('        Stack      512      512        0        0      512')\n"
                "    print('       Ashmem      256      128      128        0      512')\n"
                "    print('     .so mmap    24000      500    12000        0    40000')\n"
                "    print('    .dex mmap     1800       20     1600        0     2400')\n"
                "    print('    .oat mmap     2200        0     2000        0     3000')\n"
                "    print('   EGL mtrack     5000     5000        0        0     5000')\n"
                "    print('    GL mtrack     2000     2000        0        0     2000')\n"
                "    print('      Unknown     4000     4000        0        0     4000')\n"
                "    print('        TOTAL    56968    29360    15728        0    76424')\n"
                "    print('           TOTAL PSS:    56968')\n",
                encoding="utf-8",
            )
            for tool in (sdkmanager, avdmanager, emulator, adb):
                os.chmod(tool, stat.S_IRWXU)

            env = {
                **os.environ,
                "ANDROID_HOME": str(sdk_root),
                "ANDROID_SDK_ROOT": str(sdk_root),
                "ANDROID_USER_HOME": str(root / "dot-android"),
                "ANDROID_AVD_HOME": str(avd_home),
                "ANDROID_PERF_RUNS": "1",
                "ANDROID_PERF_SETTLE_S": "0",
                "ANDROID_COLOREDBOX_FLOOR_MS": "450",
                "ANDROID_PERF_JSON_OUT": str(json_out),
                "ANDROID_PERF_SUMMARY_OUT": str(summary_out),
            }
            proc = subprocess.run(
                ["bash", str(script), str(apk_path)],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("idle_pss_breakdown: Native Heap=14000KB (13.7MiB)", proc.stdout)
            self.assertIn(".dex/.oat mmap=4000KB (3.9MiB)", proc.stdout)
            self.assertIn("Graphics/EGL/GL=7000KB (6.8MiB)", proc.stdout)

            data = json.loads(json_out.read_text(encoding="utf-8"))
            bd = data["idle_pss_breakdown_median_kb"]
            self.assertEqual(bd["native_heap_kb"], 14000)
            self.assertEqual(bd["dalvik_heap_kb"], 3200)
            self.assertEqual(bd["so_mmap_kb"], 24000)
            self.assertEqual(bd["dex_oat_mmap_kb"], 4000)
            self.assertEqual(bd["graphics_egl_gl_kb"], 7000)
            self.assertEqual(bd["stack_kb"], 512)
            self.assertEqual(bd["ashmem_kb"], 256)
            self.assertEqual(bd["unknown_kb"], 4000)
            self.assertEqual(bd["total_pss_kb"], 56968)
            self.assertEqual(len(data["idle_pss_breakdown_runs_kb"]), 1)

            summary_text = summary_out.read_text(encoding="utf-8")
            self.assertIn("#### Idle PSS Breakdown (Median)", summary_text)
            self.assertIn("| `Native Heap` | `14000` | `13.7` |", summary_text)
            self.assertIn("| `.dex/.oat mmap` | `4000` | `3.9` |", summary_text)
            self.assertIn("| `Total PSS` | `56968` | `55.6` |", summary_text)

    def test_android_proguard_rules_preserve_jni_and_flutter_entrypoints(self) -> None:
        rules = (
            REPO_ROOT / "apps/bistre_app/android/app/proguard-rules.pro"
        ).read_text(encoding="utf-8")
        self.assertNotIn("\u2014", rules)
        required_snippets = [
            "-keep class dev.bistre.bistre_app.AndroidHttpBridge { *; }",
            "-keep class dev.bistre.bistre_app.AndroidHttpResponseHandle { *; }",
            "-keep class dev.bistre.bistre_app.AndroidTlsSocketHandle { *; }",
            "-keepclassmembers class dev.bistre.bistre_app.BistreAgentService",
            "private static native boolean nativeFlushWalCheckpoint(long);",
            "private static native int nativeCancelActiveRuns(long);",
            "-keep class dev.bistre.bistre_app.SafWorkspaceMirror",
            "private static native boolean nativeIsForbiddenSecretPath(java.lang.String);",
            "-keep class io.flutter.embedding.engine.FlutterJNI { *; }",
            "-keep class io.flutter.embedding.engine.FlutterOverlaySurface { *; }",
            "-keep class io.flutter.embedding.engine.mutatorsstack.FlutterMutatorsStack { *; }",
            "-keep class io.flutter.embedding.engine.renderer.SurfaceTextureWrapper { *; }",
            "-keep class io.flutter.view.FlutterCallbackInformation { *; }",
            "-keep class io.flutter.view.TextureRegistry$ImageConsumer { *; }",
            "-keep class io.flutter.plugins.GeneratedPluginRegistrant",
        ]
        for snippet in required_snippets:
            self.assertIn(snippet, rules, f"Missing required ProGuard rule: {snippet}")
        self.assertNotIn("org.rustls.platformverifier", rules)


def _parse_ci_job_cache_saves(
    workflow_text: str,
) -> tuple[dict[str, set[str]], dict[str, set[str]]]:
    import re

    job_needs: dict[str, set[str]] = {}
    job_saves: dict[str, set[str]] = {}
    in_jobs = False
    current_job: str | None = None
    in_needs_list = False
    current_step_saves = False

    for line in workflow_text.splitlines():
        if line == "jobs:":
            in_jobs = True
            continue
        if not in_jobs:
            continue
        if line and not line.startswith(" "):
            break
        job_match = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line)
        if job_match:
            current_job = job_match.group(1)
            job_needs[current_job] = set()
            job_saves[current_job] = set()
            in_needs_list = False
            current_step_saves = False
            continue
        if current_job is None:
            continue
        if in_needs_list:
            item_match = re.match(r"^      -\s+([A-Za-z0-9_-]+)\s*$", line)
            if item_match:
                job_needs[current_job].add(item_match.group(1))
                continue
            if line.strip():
                in_needs_list = False
        needs_inline = re.match(r"^    needs:\s*\[([^\]]*)\]", line)
        if needs_inline:
            for item in needs_inline.group(1).split(","):
                name = item.strip().strip("'\"")
                if name:
                    job_needs[current_job].add(name)
            continue
        needs_single = re.match(r"^    needs:\s*([A-Za-z0-9_-]+)\s*$", line)
        if needs_single:
            job_needs[current_job].add(needs_single.group(1))
            continue
        if re.match(r"^    needs:\s*$", line):
            in_needs_list = True
            continue
        if re.match(r"^      -\s+", line):
            current_step_saves = False
        uses_match = re.match(r"^      (?:- )?\s*uses:\s*(\S+)", line)
        if uses_match:
            action = uses_match.group(1)
            current_step_saves = action.startswith("actions/cache/save@") or action.startswith(
                "actions/cache@"
            )
            continue
        if current_step_saves:
            key_match = re.match(r"^\s+key:\s*(.+?)\s*$", line)
            if key_match:
                cleaned = re.sub(r"\s+#.*$", "", key_match.group(1)).strip().strip("'\"")
                prefix = cleaned.split("${{", 1)[0].strip().lower()
                if prefix:
                    job_saves[current_job].add(prefix)
    return job_needs, job_saves


def _ancestors(job: str, job_needs: dict[str, set[str]]) -> set[str]:
    seen: set[str] = set()
    stack = list(job_needs.get(job, ()))
    while stack:
        dep = stack.pop()
        if dep not in seen:
            seen.add(dep)
            stack.extend(job_needs.get(dep, ()))
    return seen


class CiWorkflowCacheOwnershipTests(unittest.TestCase):
    def test_no_parallel_jobs_save_duplicate_actions_cache_prefix(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        job_needs, job_saves = _parse_ci_job_cache_saves(ci_text)
        prefix_writers: dict[str, list[str]] = {}
        for job, prefixes in job_saves.items():
            for prefix in prefixes:
                prefix_writers.setdefault(prefix, []).append(job)

        self.assertEqual(prefix_writers.get("bistre-tool-bin-v1-"), ["guard-and-lint"])
        self.assertEqual(prefix_writers.get("bistre-ffi-debug-v2-"), ["rust-test"])
        self.assertEqual(prefix_writers.get("mingw-debs-v1-"), ["rust-lint-windows-cross"])
        self.assertEqual(prefix_writers.get("mold-valgrind-debs-v1-"), ["rust-bench-stress"])

        for prefix, writers in prefix_writers.items():
            for idx, first in enumerate(writers):
                for second in writers[idx + 1 :]:
                    ordered = (
                        first in _ancestors(second, job_needs)
                        or second in _ancestors(first, job_needs)
                    )
                    self.assertTrue(
                        ordered,
                        f"Parallel jobs {first!r} and {second!r} both save actions/cache prefix {prefix!r}",
                    )

    @staticmethod
    def _default_linux_workspace_deps(root_crate: str) -> set[str]:
        root_toml = tomllib.loads((REPO_ROOT / "Cargo.toml").read_text(encoding="utf-8"))
        ws = root_toml["workspace"]
        ws_deps = ws.get("dependencies", {})
        manifests: dict[str, tuple[str, dict]] = {}
        for member in ws["members"]:
            manifest_path = REPO_ROOT / member / "Cargo.toml"
            data = tomllib.loads(manifest_path.read_text(encoding="utf-8"))
            manifests[data["package"]["name"]] = (member.rstrip("/"), data)

        def linux_dep_tables(data: dict) -> list[dict]:
            tables = []
            for section in ("dependencies", "build-dependencies"):
                tbl = data.get(section)
                if isinstance(tbl, dict):
                    tables.append(tbl)
            for cfg_expr, cfg_tbl in data.get("target", {}).items():
                if not isinstance(cfg_tbl, dict):
                    continue
                is_linux = (
                    "linux" in cfg_expr
                    or "unix" in cfg_expr
                    or not any(
                        non_linux in cfg_expr
                        for non_linux in ("windows", "android", "macos", "ios")
                    )
                )
                if not is_linux:
                    continue
                for section in ("dependencies", "build-dependencies"):
                    tbl = cfg_tbl.get(section)
                    if isinstance(tbl, dict):
                        tables.append(tbl)
            return tables

        def enabled_default_features(data: dict) -> set[str]:
            features = data.get("features", {})
            enabled: set[str] = set()
            stack = list(features.get("default", []))
            while stack:
                feat = stack.pop()
                if feat in enabled:
                    continue
                enabled.add(feat)
                if feat.startswith("dep:"):
                    enabled.add(feat[4:])
                elif "/" in feat:
                    enabled.add(feat.split("/", 1)[0].rstrip("?"))
                for nested in features.get(feat, []):
                    stack.append(nested)
            return enabled

        visited: set[str] = set()
        stack = [root_crate]
        while stack:
            crate = stack.pop()
            if crate in visited or crate not in manifests:
                continue
            visited.add(crate)
            _, data = manifests[crate]
            default_feats = enabled_default_features(data)
            for tbl in linux_dep_tables(data):
                for dep_key, dep_spec in tbl.items():
                    if not isinstance(dep_spec, dict):
                        continue
                    if dep_spec.get("optional") is True and dep_key not in default_feats:
                        continue
                    dep_name = None
                    if "path" in dep_spec:
                        dep_name = dep_spec.get("package", dep_key)
                    elif dep_spec.get("workspace") is True:
                        ws_spec = ws_deps.get(dep_key)
                        if isinstance(ws_spec, dict) and "path" in ws_spec:
                            dep_name = ws_spec.get("package", dep_key)
                    if dep_name in manifests:
                        stack.append(dep_name)
        return {f"{manifests[name][0]}/**" for name in visited}

    def test_flutter_jobs_provision_libbistre_ffi_for_markdown_parser(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        expected_hash_inputs = self._default_linux_workspace_deps("bistre-ffi") | {
            "Cargo.toml",
            "Cargo.lock",
        }
        self.assertNotIn("crates/bistre-core/**", expected_hash_inputs)
        self.assertNotIn("crates/bistre-storage/**", expected_hash_inputs)
        self.assertNotIn("crates/bistre-daemon/**", expected_hash_inputs)

        plan_job = ci_text.split("  plan:\n", 1)[1].split("  guard-and-lint:\n", 1)[0]
        rust_test_job = ci_text.split("  rust-test:\n", 1)[1].split("  ffi-roundtrip:\n", 1)[0]
        build_ffi_job = ci_text.split("  build-ffi-debug:\n", 1)[1].split("  flutter-test:\n", 1)[0]
        flutter_test_job = ci_text.split("  flutter-test:\n", 1)[1].split("  flutter-goldens:\n", 1)[0]
        flutter_goldens_job = ci_text.split("  flutter-goldens:\n", 1)[1].split("  flutter-desktop:\n", 1)[0]
        ci_gate_job = ci_text.split("  ci-gate:\n", 1)[1].split("  prune-caches:\n", 1)[0]

        key_pattern = (
            r"key:\s*bistre-ffi-debug-v2-\$\{\{\s*runner\.os\s*\}\}-\$\{\{\s*env\.RUST_VERSION\s*\}\}-\$\{\{\s*hashFiles\(([^)]+)\)\s*\}\}"
        )

        # plan probes bistre-ffi-debug-v2 read-only when flutter is planned and exposes ffi_cache_hit.
        self.assertIn("ffi_cache_hit:", plan_job)
        self.assertIn("if: steps.plan.outputs.flutter == 'true'", plan_job)
        self.assertIn("lookup-only: true", plan_job)
        self.assertNotIn("actions/cache/save@", plan_job)

        # rust-test Linux shard 1 is the sole writer of bistre-ffi-debug-v2 on non-PR main runs.
        self.assertIn("lookup-only: true", rust_test_job)
        self.assertIn("needs.plan.outputs.pr_scoped_dispatch != 'true'", rust_test_job)
        self.assertIn("cargo build --locked -p bistre-ffi", rust_test_job)
        self.assertIn("actions/cache/save@", rust_test_job)
        self.assertIn(
            'CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_RUSTFLAGS: "-C link-arg=-fuse-ld=mold"',
            rust_test_job,
        )

        for job_name, job_text, expected_key_count in (
            ("plan", plan_job, 1),
            ("rust-test", rust_test_job, 2),
            ("flutter-test", flutter_test_job, 1),
            ("flutter-goldens", flutter_goldens_job, 1),
        ):
            self.assertIn(
                "path: target/debug/libbistre_ffi.so",
                job_text,
                f"{job_name} must reference target/debug/libbistre_ffi.so",
            )
            self.assertNotIn(
                "bistre-ffi-debug-v1-",
                job_text,
                f"{job_name} must retire broad bistre-ffi-debug-v1- cache key",
            )
            key_matches = re.findall(key_pattern, job_text)
            self.assertEqual(
                len(key_matches),
                expected_key_count,
                f"{job_name} must use bistre-ffi-debug-v2- in {expected_key_count} cache step(s)",
            )
            for raw_args in key_matches:
                parsed_args = set(re.findall(r"'([^']+)'", raw_args))
                self.assertNotIn("crates/**", parsed_args)
                self.assertEqual(
                    parsed_args,
                    expected_hash_inputs,
                    f"{job_name} bistre-ffi-debug-v2 hashFiles must match bistre-ffi default Linux workspace deps",
                )

        # build-ffi-debug compiles libbistre_ffi.so once on cache miss and uploads a 1-day artifact.
        self.assertIn("needs: [plan]", build_ffi_job)
        self.assertIn(
            "if: needs.plan.outputs.flutter == 'true' && needs.plan.outputs.ffi_cache_hit != 'true'",
            build_ffi_job,
        )
        self.assertIn("key: mold-debs-v1-${{ runner.os }}-ubuntu-24.04", build_ffi_job)
        self.assertIn("cache-shared-key: rust-fortress-v5-ubuntu-24.04", build_ffi_job)
        self.assertIn('cache-workspace-crates: "false"', build_ffi_job)
        self.assertIn('cache-save-if: "false"', build_ffi_job)
        self.assertIn(
            'CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_RUSTFLAGS: "-C link-arg=-fuse-ld=mold"',
            build_ffi_job,
        )
        self.assertIn("cargo build --locked -p bistre-ffi", build_ffi_job)
        self.assertIn("actions/upload-artifact@", build_ffi_job)
        self.assertIn("name: bistre-ffi-debug-linux", build_ffi_job)
        self.assertIn("path: target/debug/libbistre_ffi.so", build_ffi_job)
        self.assertIn("retention-days: 1", build_ffi_job)
        self.assertNotIn("actions/cache/save@", build_ffi_job)

        # flutter-test and flutter-goldens fan out from build-ffi-debug or restore cache with no Rust fallback.
        for job_name, job_text in (
            ("flutter-test", flutter_test_job),
            ("flutter-goldens", flutter_goldens_job),
        ):
            self.assertIn("needs: [plan, build-ffi-debug]", job_text)
            self.assertIn("needs.build-ffi-debug.result == 'success'", job_text)
            self.assertIn("needs.build-ffi-debug.result == 'skipped'", job_text)
            self.assertIn("actions/download-artifact@", job_text)
            self.assertIn("name: bistre-ffi-debug-linux", job_text)
            self.assertNotIn(
                "./.github/actions/setup-rust",
                job_text,
                f"{job_name} must not install Rust toolchain fallback",
            )
            self.assertNotIn(
                "cargo build",
                job_text,
                f"{job_name} must not compile libbistre_ffi.so inline",
            )
            self.assertNotIn(
                "mold-debs-v1-",
                job_text,
                f"{job_name} must not install mold fallback",
            )
            self.assertNotIn(
                "rust-fortress-v5-ubuntu-24.04",
                job_text,
                f"{job_name} must not restore Rust cargo cache fallback",
            )

        self.assertIn('BISTRE_EXCLUDE_FFI: "1"', flutter_test_job)
        self.assertIn("--exclude-tags ffi", flutter_test_job)

        # ci-gate enforces and summarizes build-ffi-debug when planned.
        self.assertIn("- build-ffi-debug", ci_gate_job)
        self.assertIn(
            "PLAN_BUILD_FFI_DEBUG: ${{ needs.plan.outputs.flutter == 'true' && needs.plan.outputs.ffi_cache_hit != 'true' }}",
            ci_gate_job,
        )
        self.assertIn('optional build-ffi-debug "$PLAN_BUILD_FFI_DEBUG" "$RES_BUILD_FFI_DEBUG"', ci_gate_job)
        self.assertIn('("build-ffi-debug", os.environ.get("PLAN_BUILD_FFI_DEBUG") == "true"', ci_gate_job)

        ffi_roundtrip_job = ci_text.split("  ffi-roundtrip:\n", 1)[1].split("  build-ffi-debug:\n", 1)[0]
        self.assertIn("ffi_roundtrip_test.dart", ffi_roundtrip_job)

    def test_prune_caches_and_release_workflow_cache_hygiene(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        release_text = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        pruner_text = (SCRIPTS_DIR / "prune_caches.py").read_text(encoding="utf-8")

        prune_section = ci_text.split("  prune-caches:", 1)[1].split("  trigger-release-tag:", 1)[0]
        self.assertIn(".github/scripts", prune_section)
        self.assertIn(".github/workflows", prune_section)
        self.assertNotIn("flutter-desktop-v5-windows-2025", release_text)
        self.assertIn("rust-desktop-release-v3-windows-2025", release_text)
        self.assertIn("release-linux-glibc231-v3", release_text)
        for text in (ci_text, release_text, pruner_text):
            self.assertNotIn("\u2014", text)

    def test_release_workflow_reuses_stage1_tools_without_downstream_cargo_builds(self) -> None:
        release_text = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertIn("  build-release-tools:\n", release_text)
        self.assertIn("name: release-tools-linux-x64", release_text)

        build_tools_job = release_text.split("  build-release-tools:\n", 1)[1].split(
            "  build-desktop-linux:\n", 1
        )[0]
        self.assertNotIn("actions/cache", build_tools_job)
        self.assertNotIn("Swatinem/rust-cache", build_tools_job)
        self.assertNotIn("cache-poisoning", build_tools_job)
        self.assertIn("cargo build --locked -p bistre-core --bin ota_manifest", build_tools_job)
        self.assertIn("cargo build --locked --release -p bistre-tool", build_tools_job)

        sign_android_job = release_text.split("  sign-android:\n", 1)[1].split(
            "  packaging-smoke-linux:\n", 1
        )[0]
        self.assertIn("build-release-tools", sign_android_job)
        self.assertIn("release-tools-linux-x64", sign_android_job)
        self.assertIn("bistre-tool verify-apk", sign_android_job)
        self.assertNotIn("install-rust.sh", sign_android_job)
        self.assertNotIn("flutter-action", sign_android_job)

        smoke_linux_job = release_text.split("  packaging-smoke-linux:\n", 1)[1].split(
            "  packaging-smoke-windows:\n", 1
        )[0]
        self.assertIn("needs: [build-desktop-linux]", smoke_linux_job)
        smoke_windows_job = release_text.split("  packaging-smoke-windows:\n", 1)[1].split(
            "  prepare-ota-manifest:\n", 1
        )[0]
        self.assertIn("needs: [build-desktop-windows]", smoke_windows_job)

        prepare_ota_job = release_text.split("  prepare-ota-manifest:\n", 1)[1].split("  sign-and-publish:\n", 1)[0]
        self.assertIn("build-release-tools", prepare_ota_job)
        self.assertIn("release-tools-linux-x64", prepare_ota_job)
        self.assertIn("./release-tools/ota_manifest render-notes", prepare_ota_job)
        self.assertIn("./release-tools/ota_manifest build", prepare_ota_job)
        self.assertNotIn("install-rust.sh", prepare_ota_job)
        self.assertNotIn("cargo build", prepare_ota_job)

        sign_publish_job = release_text.split("  sign-and-publish:\n", 1)[1]
        self.assertIn("build-release-tools", sign_publish_job)
        self.assertIn("release-tools-linux-x64", sign_publish_job)
        self.assertIn("./release-tools/ota_manifest verify-pre-sign", sign_publish_job)
        self.assertIn("./release-tools/ota_manifest verify-post-sign", sign_publish_job)
        self.assertNotIn("cargo build", sign_publish_job)
        self.assertNotIn("actions/cache", sign_publish_job)

    def test_release_workflow_omits_analyze_size_and_retries_gh_calls(self) -> None:
        release_text = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertNotIn("--analyze-size", release_text)
        self.assertIn(
            "flutter build linux --release --no-pub --obfuscate --split-debug-info=build/debug-info",
            release_text,
        )
        self.assertIn(
            "flutter build windows --release --no-pub --obfuscate --split-debug-info=build/debug-info",
            release_text,
        )
        self.assertIn(
            "flutter build apk --release --target-platform android-arm64 --obfuscate --split-debug-info=build/debug-info",
            release_text,
        )

        ci_job = release_text.split("  ci:\n", 1)[1].split("  build-release-tools:\n", 1)[0]
        self.assertNotIn("actions/checkout", ci_job)
        self.assertIn("actions: read", ci_job)
        self.assertIn("gh_retry()", ci_job)
        self.assertIn('passed="$(gh_retry run list', ci_job)
        raw_ci_gh = [
            line.strip()
            for line in ci_job.splitlines()
            if re.search(r'(?:^|\$\()\s*gh\s+(?:run|api|release)\b', line)
        ]
        self.assertEqual(raw_ci_gh, [], f"Unretried gh call in release.yml ci job: {raw_ci_gh}")

        publish_job = release_text.split("  sign-and-publish:\n", 1)[1]
        gh_lines = [
            line.strip()
            for line in publish_job.splitlines()
            if re.search(r'\bgh\s+(?:api|release)\b', line)
        ]
        self.assertEqual(len(gh_lines), 6, f"Expected 6 gh calls in sign-and-publish, got: {gh_lines}")
        for line in gh_lines:
            self.assertIn(
                "bash .github/scripts/with-download-retry.sh gh ",
                line,
                f"Unretried gh invocation in sign-and-publish: {line}",
            )

    def test_with_download_retry_keeps_stdout_clean_across_transient_retry(self) -> None:
        script_path = SCRIPTS_DIR / "with-download-retry.sh"
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = pathlib.Path(tmp)
            counter = tmp_dir / "attempts.txt"
            flaky = tmp_dir / "flaky.sh"
            flaky.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                f'count_file="{counter}"\n'
                'n=0\n'
                'if [ -f "$count_file" ]; then n="$(cat "$count_file")"; fi\n'
                'n=$((n + 1))\n'
                'printf "%s" "$n" > "$count_file"\n'
                'if [ "$n" -eq 1 ]; then\n'
                '  printf "partial-corrupt-stdout\\n"\n'
                '  printf "gh: Service Unavailable (HTTP 503)\\n" >&2\n'
                '  exit 1\n'
                'fi\n'
                'printf \'{"assets":[{"name":"bistre.tar.gz","size":42}]}\\n\'\n',
                encoding="utf-8",
            )
            flaky.chmod(0o755)
            env = {
                **os.environ,
                "WITH_DOWNLOAD_RETRY_BASE_DELAY_SECONDS": "0",
                "WITH_DOWNLOAD_RETRY_JITTER_SECONDS": "0",
            }
            proc = subprocess.run(
                ["bash", str(script_path), str(flaky)],
                capture_output=True,
                text=True,
                env=env,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(counter.read_text(encoding="utf-8"), "2")
            self.assertEqual(
                json.loads(proc.stdout),
                {"assets": [{"name": "bistre.tar.gz", "size": 42}]},
            )
            self.assertIn("partial-corrupt-stdout", proc.stderr)
            self.assertIn("HTTP 503", proc.stderr)

            non_transient = tmp_dir / "fail422.sh"
            non_transient.write_text(
                "#!/usr/bin/env bash\n"
                'printf "ignored-stdout\\n"\n'
                'printf "gh: Validation Failed (HTTP 422)\\n" >&2\n'
                "exit 1\n",
                encoding="utf-8",
            )
            non_transient.chmod(0o755)
            fail_proc = subprocess.run(
                ["bash", str(script_path), str(non_transient)],
                capture_output=True,
                text=True,
                env=env,
                check=False,
            )
            self.assertEqual(fail_proc.returncode, 1)
            self.assertEqual(fail_proc.stdout, "")
            self.assertIn("HTTP 422", fail_proc.stderr)

    def test_ci_workflow_optimizations_preserve_gates(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        self.assertNotIn("  rust-lint:\n", ci_text)
        self.assertNotIn("rust-lint-v3-", ci_text)

        rust_lint_linux_job = ci_text.split("  rust-lint-linux:\n", 1)[1].split("  rust-lint-windows-cross:\n", 1)[0]
        self.assertIn("if: needs.plan.outputs.rust_linux == 'true'", rust_lint_linux_job)
        self.assertIn("runs-on: ubuntu-24.04", rust_lint_linux_job)
        self.assertIn("components: rustfmt,clippy", rust_lint_linux_job)
        self.assertIn("cache-shared-key: rust-lint-linux-v1-ubuntu-24.04", rust_lint_linux_job)
        self.assertIn('cache-workspace-crates: "false"', rust_lint_linux_job)
        self.assertIn("install-tools: cargo-deny@0.22.0", rust_lint_linux_job)
        self.assertIn('run_par_gate "rust_fmt" "Rust Format"', rust_lint_linux_job)
        self.assertIn('run_par_gate "cargo_deny" "Cargo Deny"', rust_lint_linux_job)
        self.assertIn('run_par_gate "crate_bounds" "Crate Boundaries"', rust_lint_linux_job)
        self.assertIn('run_par_gate "ffi_iso" "FFI Isolation Gate"', rust_lint_linux_job)
        self.assertNotIn("fetch-pr-base", rust_lint_linux_job)
        self.assertIn('run_par_gate "clippy_ws" "Clippy (Workspace)"', rust_lint_linux_job)
        self.assertIn(
            'clippy_feature_args=(--features "bistre-core?/heavy-tests,bistre-storage?/heavy-tests")',
            rust_lint_linux_job,
        )
        self.assertIn(
            'cargo clippy --locked "${clippy_pkg_args[@]}" "${clippy_feature_args[@]}" --all-targets -- -D warnings',
            rust_lint_linux_job,
        )
        self.assertIn('run_par_gate "clippy_ffi" "Clippy (FFI In-Process)"', rust_lint_linux_job)
        self.assertNotIn("heavy_tests_check", rust_lint_linux_job)
        self.assertNotIn("cargo check --locked --tests", rust_lint_linux_job)
        self.assertIn("not impacted", rust_lint_linux_job)
        self.assertNotIn("mingw-debs", rust_lint_linux_job)
        self.assertNotIn("x86_64-pc-windows-gnu", rust_lint_linux_job)
        self.assertNotIn("x86_64-linux-android", rust_lint_linux_job)
        self.assertNotIn("android-sdk-v3", rust_lint_linux_job)

        rust_lint_win_cross_job = ci_text.split("  rust-lint-windows-cross:\n", 1)[1].split("  rust-lint-android:\n", 1)[0]
        self.assertNotIn("github.event_name == 'push'", rust_lint_win_cross_job)
        self.assertIn("github.event_name == 'schedule'", rust_lint_win_cross_job)
        self.assertIn("github.event_name == 'workflow_dispatch'", rust_lint_win_cross_job)
        self.assertIn("runs-on: ubuntu-24.04", rust_lint_win_cross_job)
        self.assertIn("components: clippy", rust_lint_win_cross_job)
        self.assertIn("target: x86_64-pc-windows-gnu", rust_lint_win_cross_job)
        self.assertIn("cache-shared-key: rust-lint-win-cross-v1-ubuntu-24.04", rust_lint_win_cross_job)
        self.assertIn('cache-workspace-crates: "false"', rust_lint_win_cross_job)
        self.assertIn("key: mingw-debs-v1-${{ runner.os }}-ubuntu-24.04", rust_lint_win_cross_job)
        self.assertIn("path: ~/.cache/bistre-mingw-debs", rust_lint_win_cross_job)
        self.assertIn('sudo dpkg -i "${mingw_dir}/"*.deb', rust_lint_win_cross_job)
        self.assertIn("WARM_WINDOWS_CROSS_CACHE:", rust_lint_win_cross_job)
        self.assertIn(
            "cargo check --locked --target x86_64-pc-windows-gnu --workspace --all-targets",
            rust_lint_win_cross_job,
        )
        self.assertIn(
            "cargo check --locked --target x86_64-pc-windows-gnu -p bistre-ffi --all-targets --features in-process-engine",
            rust_lint_win_cross_job,
        )
        self.assertIn("needs.plan.outputs.rust_windows != 'true'", rust_lint_win_cross_job)
        self.assertIn("gcc-mingw-w64-x86-64-win32", rust_lint_win_cross_job)
        self.assertIn(
            'cargo clippy --locked --target x86_64-pc-windows-gnu "${clippy_pkg_args[@]}" --all-targets -- -D warnings',
            rust_lint_win_cross_job,
        )
        self.assertIn('run_par_gate "clippy_win_ffi"', rust_lint_win_cross_job)

        rust_lint_android_job = ci_text.split("  rust-lint-android:\n", 1)[1].split("  rust-lint-windows:\n", 1)[0]
        self.assertIn("runs-on: ubuntu-24.04", rust_lint_android_job)
        self.assertIn("cache-shared-key: rust-lint-android-v1-ubuntu-24.04", rust_lint_android_job)
        self.assertIn('cache-workspace-crates: "false"', rust_lint_android_job)

        rust_lint_windows_job = ci_text.split("  rust-lint-windows:\n", 1)[1].split("  rust-test:\n", 1)[0]
        self.assertIn("if: needs.plan.outputs.rust_windows == 'true'", rust_lint_windows_job)
        self.assertIn("runs-on: windows-2025", rust_lint_windows_job)
        self.assertIn("components: clippy", rust_lint_windows_job)
        self.assertIn("cache-shared-key: rust-lint-windows-v1-windows-2025", rust_lint_windows_job)
        self.assertIn('cache-workspace-crates: "false"', rust_lint_windows_job)
        self.assertIn('run_par_gate "clippy_ws" "Clippy (Workspace)"', rust_lint_windows_job)
        self.assertIn('run_par_gate "clippy_ffi" "Clippy (FFI In-Process)"', rust_lint_windows_job)

        for job_label, job_text in (
            ("rust-lint-linux", rust_lint_linux_job),
            ("rust-lint-windows-cross", rust_lint_win_cross_job),
            ("rust-lint-android", rust_lint_android_job),
            ("rust-lint-windows", rust_lint_windows_job),
        ):
            save_if_line = next(
                line for line in job_text.splitlines() if "cache-save-if:" in line
            )
            self.assertIn("github.ref == 'refs/heads/main'", save_if_line, job_label)
            self.assertNotIn("pull_request", save_if_line, job_label)

        ci_gate_job = ci_text.split("  ci-gate:\n", 1)[1].split("  prune-caches:\n", 1)[0]
        plan_win_cross_line = next(
            line for line in ci_gate_job.splitlines() if "PLAN_RUST_LINT_WIN_CROSS:" in line
        )
        self.assertNotIn("github.event_name == 'push'", plan_win_cross_line)
        self.assertIn("github.event_name == 'schedule'", plan_win_cross_line)
        self.assertIn("github.event_name == 'workflow_dispatch'", plan_win_cross_line)
        for lint_job in (
            "rust-lint-linux",
            "rust-lint-windows-cross",
            "rust-lint-android",
            "rust-lint-windows",
        ):
            self.assertIn(f"- {lint_job}\n", ci_gate_job)
            self.assertIn(f"optional {lint_job} ", ci_gate_job)
            self.assertIn(f'("{lint_job}",', ci_gate_job)

        rust_test_job = ci_text.split("  rust-test:\n", 1)[1].split("  ffi-roundtrip:\n", 1)[0]
        self.assertIn("cache-shared-key: rust-fortress-v5-${{ matrix.os }}", rust_test_job)
        self.assertIn('cache-workspace-crates: "false"', rust_test_job)
        self.assertNotIn('cache-workspace-crates: "true"', rust_test_job)
        self.assertNotIn("Compile Heavy Tests", rust_test_job)
        self.assertNotIn("heavy_guard_pkgs", rust_test_job)
        self.assertNotIn("heavy_guard_feats", rust_test_job)
        self.assertNotIn("cargo test --locked --no-run", rust_test_job)
        self.assertIn('heavy_feature_args=(--features "bistre-core?/heavy-tests,bistre-storage?/heavy-tests")', rust_test_job)

        desktop_job = ci_text.split("  flutter-desktop:\n", 1)[1].split("  android-apk-verify:\n", 1)[0]
        self.assertIn("cache-shared-key: rust-desktop-release-v3-${{ matrix.os }}", desktop_job)
        self.assertIn("bistre-tool-win-bin-v1-", desktop_job)

        apk_job = ci_text.split("  android-apk-verify:\n", 1)[1].split("  android-emulator-perf:\n", 1)[0]
        self.assertIn("bistre-tool-bin-v1-", apk_job)
        self.assertIn("-x compileFlutterBuildDebug", apk_job)
        self.assertIn("-x copyFlutterAssetsDebug", apk_job)

        emu_job = ci_text.split("  android-emulator-perf:\n", 1)[1].split("  packaging-validate:\n", 1)[0]
        self.assertIn("run-android-emulator-perf.sh --boot-only", emu_job)
        self.assertIn("run-android-emulator-perf.sh \"${ci_dir}/app-x86_64-release.apk\"", emu_job)

    def test_gradlew_compile_flutter_debug_exclusion_also_excludes_copy_assets(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        joined_lines: list[str] = []
        buf = ""
        for raw_line in ci_text.splitlines():
            stripped = raw_line.strip()
            if stripped.endswith("\\"):
                buf += stripped[:-1] + " "
            else:
                joined_lines.append(buf + stripped)
                buf = ""
        if buf:
            joined_lines.append(buf)

        gradle_compile_exclusions = [
            line
            for line in joined_lines
            if "gradlew" in line and "-x compileFlutterBuildDebug" in line
        ]
        self.assertGreaterEqual(
            len(gradle_compile_exclusions),
            2,
            "Expected offline and online gradlew invocations with -x compileFlutterBuildDebug",
        )
        for cmd in gradle_compile_exclusions:
            self.assertIn(
                "-x copyFlutterAssetsDebug",
                cmd,
                f"gradlew excludes compileFlutterBuildDebug without copyFlutterAssetsDebug: {cmd}",
            )

    def test_workflow_job_names_never_embed_expressions(self) -> None:
        workflows_dir = REPO_ROOT / ".github/workflows"
        workflow_files = sorted(
            p for p in workflows_dir.iterdir() if p.suffix in {".yml", ".yaml"}
        )
        self.assertTrue(workflow_files, "Expected workflow files under .github/workflows/")

        checked_jobs = 0
        violations: list[str] = []
        matrix_expr_re = re.compile(r"\$\{\{([^}]*)\}\}")
        simple_matrix_ref_re = re.compile(r"^matrix\.[A-Za-z0-9_]+$")

        for wf in workflow_files:
            in_jobs = False
            jobs: dict[str, dict[str, object]] = {}
            current_job: str | None = None
            collecting_name_block = False
            in_strategy = False
            in_matrix = False
            for lineno, raw in enumerate(wf.read_text(encoding="utf-8").splitlines(), start=1):
                stripped = raw.strip()
                if not stripped or stripped.startswith("#"):
                    continue
                indent = len(raw) - len(raw.lstrip(" "))
                if collecting_name_block:
                    if indent > 4:
                        job_info = jobs[current_job]  # type: ignore[index]
                        job_info["name_lines"].append((lineno, stripped))  # type: ignore[attr-defined]
                        continue
                    collecting_name_block = False
                if indent == 0:
                    in_jobs = stripped == "jobs:" or stripped.startswith("jobs: #")
                    current_job = None
                    in_strategy = False
                    in_matrix = False
                    continue
                if not in_jobs:
                    continue
                if indent == 2 and stripped.endswith(":"):
                    current_job = stripped[:-1]
                    in_strategy = False
                    in_matrix = False
                    jobs[current_job] = {
                        "name_lines": [],
                        "has_if": False,
                        "has_matrix": False,
                        "has_static_matrix_include": False,
                    }
                    continue
                if current_job is None:
                    continue
                job_info = jobs[current_job]
                if indent == 4:
                    in_strategy = stripped == "strategy:" or stripped.startswith("strategy: #")
                    in_matrix = False
                    if stripped.startswith("if:"):
                        job_info["has_if"] = True
                    elif stripped.startswith("name:"):
                        checked_jobs += 1
                        val = stripped[len("name:") :].strip()
                        if val in {">", ">-", "|", "|-"}:
                            collecting_name_block = True
                        else:
                            job_info["name_lines"].append((lineno, val))  # type: ignore[attr-defined]
                elif in_strategy and indent == 6:
                    in_matrix = stripped == "matrix:" or stripped.startswith("matrix: #")
                    if in_matrix:
                        job_info["has_matrix"] = True
                elif in_matrix and indent == 8 and stripped == "include:":
                    job_info["has_static_matrix_include"] = True

            for job_id, info in jobs.items():
                name_lines: list[tuple[int, str]] = info["name_lines"]  # type: ignore[assignment]
                has_if = bool(info["has_if"])
                has_matrix = bool(info["has_matrix"])
                has_static_include = bool(info["has_static_matrix_include"])
                has_matrix_expr = False
                for lineno, text in name_lines:
                    if "${{" not in text:
                        continue
                    if has_if or not has_matrix:
                        violations.append(
                            f"{wf.name}:{lineno} ({job_id}): expression in conditional/non-matrix job name: {text}"
                        )
                        continue
                    exprs = matrix_expr_re.findall(text)
                    if not exprs:
                        violations.append(f"{wf.name}:{lineno} ({job_id}): malformed expression in job name: {text}")
                        continue
                    for expr in exprs:
                        if not simple_matrix_ref_re.fullmatch(expr.strip()):
                            violations.append(
                                f"{wf.name}:{lineno} ({job_id}): non-matrix expression in job name: {text}"
                            )
                        else:
                            has_matrix_expr = True
                if has_static_include and not has_matrix_expr:
                    violations.append(
                        f"{wf.name} ({job_id}): static matrix.include job must interpolate ${{{{ matrix.* }}}} in name to avoid verbose auto-generated job titles"
                    )

        self.assertGreater(checked_jobs, 0, "Expected to inspect at least one workflow job name")
        self.assertEqual(
            violations,
            [],
            "Workflow job names must avoid unexpanded expressions when skipped and verbose auto-generated matrix titles:\n"
            + "\n".join(violations),
        )

        plan_outputs = ci_planner.format_outputs(
            {"selected_jobs": ["rust-linux", "rust-windows"], "rust_full_workspace": True}
        )
        rust_test_matrix = json.loads(plan_outputs["rust_test_matrix"])
        self.assertEqual(
            [entry for entry in rust_test_matrix if entry["os"] == "ubuntu-24.04"],
            [{"os": "ubuntu-24.04", "shard": 1, "shards": 1}],
        )
        self.assertEqual(
            [entry for entry in rust_test_matrix if entry["os"] == "windows-2025"],
            [
                {"os": "windows-2025", "shard": shard, "shards": 4}
                for shard in (1, 2, 3, 4)
            ],
        )
        for entry in rust_test_matrix:
            self.assertNotIn("label", entry, f"Unused matrix label key in {entry!r}")


class SqliteFlagsConfigTests(unittest.TestCase):
    def test_cargo_config_libsqlite3_flags_uses_portable_dash_syntax(self) -> None:
        config_path = REPO_ROOT / ".cargo/config.toml"
        config = tomllib.loads(config_path.read_text(encoding="utf-8"))
        flags = config.get("env", {}).get("LIBSQLITE3_FLAGS")
        self.assertIsInstance(flags, str)
        tokens = flags.split()
        self.assertTrue(tokens, "LIBSQLITE3_FLAGS in .cargo/config.toml must not be empty")
        bad_tokens = [
            tok for tok in tokens
            if not re.fullmatch(r"-[DU][A-Za-z0-9_]+(?:=[A-Za-z0-9_]+)?", tok)
        ]
        self.assertEqual(
            bad_tokens,
            [],
            f"LIBSQLITE3_FLAGS must only use -D/-U tokens (no MSVC /D or /U): {bad_tokens}",
        )

    def test_workflows_do_not_override_libsqlite3_flags(self) -> None:
        workflows_dir = REPO_ROOT / ".github/workflows"
        workflow_files = sorted(
            p for p in workflows_dir.iterdir() if p.suffix in {".yml", ".yaml"}
        )
        self.assertTrue(workflow_files, "Expected workflow files under .github/workflows/")
        forbidden_re = re.compile(r"\b(LIBSQLITE3_FLAGS|sqlite_omit_flags|sqlite_undef_flags)\b")
        violations: list[str] = []
        for wf in workflow_files:
            for lineno, line in enumerate(wf.read_text(encoding="utf-8").splitlines(), start=1):
                stripped = line.strip()
                if not stripped or stripped.startswith("#"):
                    continue
                if forbidden_re.search(stripped):
                    violations.append(f"{wf.name}:{lineno}: {stripped}")
        self.assertEqual(
            violations,
            [],
            "Workflows must inherit LIBSQLITE3_FLAGS from .cargo/config.toml without overrides:\n"
            + "\n".join(violations),
        )

    def test_ci_sqlite_fts5_check_compatible_with_omit_compileoption_diags(self) -> None:
        config_path = REPO_ROOT / ".cargo/config.toml"
        config = tomllib.loads(config_path.read_text(encoding="utf-8"))
        flags = config.get("env", {}).get("LIBSQLITE3_FLAGS", "")
        tokens = set(flags.split())
        if "-DSQLITE_OMIT_COMPILEOPTION_DIAGS" not in tokens:
            return
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        desktop_job = ci_text.split("  flutter-desktop:\n", 1)[1].split("  android-apk-verify:\n", 1)[0]
        self.assertNotIn(
            "grep -Fc 'ENABLE_FTS5'",
            desktop_job,
            "SQLITE_OMIT_COMPILEOPTION_DIAGS strips azCompileOpt[] (ENABLE_FTS5); check a runtime FTS5 marker instead",
        )
        self.assertIn(
            "fts5_source_id",
            desktop_job,
            "flutter-desktop must verify FTS5 via the compiled SQLite fts5_source_id runtime marker",
        )

    def test_flutter_desktop_runs_on_prs_and_main_with_self_test_smoke_gate(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        desktop_job = ci_text.split("  flutter-desktop:\n", 1)[1].split("  android-apk-verify:\n", 1)[0]
        desktop_if = next(
            line.split("if:", 1)[1].strip()
            for line in desktop_job.splitlines()
            if line.strip().startswith("if:")
        )
        gate_job = ci_text.split("  ci-gate:\n", 1)[1]
        plan_desktop_expr = next(
            line.split("PLAN_DESKTOP:", 1)[1].strip()
            for line in gate_job.splitlines()
            if "PLAN_DESKTOP:" in line
        )
        self.assertEqual(plan_desktop_expr, f"${{{{ {desktop_if} }}}}")
        self.assertIn("github.event_name == 'pull_request'", desktop_if)
        self.assertIn("(github.event_name == 'push' && github.ref == 'refs/heads/main')", desktop_if)
        self.assertIn(
            "xvfb-run -a timeout 60 ./apps/bistre_app/build/linux/x64/release/bundle/bistre_app --self-test",
            desktop_job,
        )
        self.assertIn('bistre_app.exe --self-test', desktop_job)

    def test_release_packaging_smoke_uses_self_test_without_blind_sleep(self) -> None:
        release_text = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        smoke_linux = release_text.split("  packaging-smoke-linux:\n", 1)[1].split(
            "  packaging-smoke-windows:\n", 1
        )[0]
        smoke_windows = release_text.split("  packaging-smoke-windows:\n", 1)[1].split(
            "  sbom-cyclonedx:\n", 1
        )[0]
        self.assertIn("xvfb-run -a timeout 60 /usr/bin/bistre --self-test", smoke_linux)
        self.assertIn('APPIMAGE_EXTRACT_AND_RUN=1 xvfb-run -a timeout 60 "$appimage" --self-test', smoke_linux)
        self.assertNotIn("timeout 8", smoke_linux)
        self.assertIn("ArgumentList '--self-test'", smoke_windows)
        self.assertNotIn("Start-Sleep -Seconds 8", smoke_windows)


def _parse_dart_test_yaml(text: str) -> tuple[set[str], set[str]]:
    """Parse top-level `tags` and `presets` names from `dart_test.yaml`."""
    sections: dict[str, set[str]] = {"tags": set(), "presets": set()}
    current: str | None = None
    for line in text.splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if not line.startswith(" "):
            key = line.split(":", 1)[0].strip()
            current = key if key in sections else None
            continue
        if current is None:
            continue
        match = re.match(r"^  ([A-Za-z0-9_-]+):\s*(?:#.*)?$", line)
        if match:
            sections[current].add(match.group(1))
    return sections["tags"], sections["presets"]


def _parse_justfile_recipes(text: str) -> set[str]:
    """Parse recipe names and aliases defined in root `justfile`."""
    recipes: set[str] = set()
    ident_re = re.compile(r"^[A-Za-z_][A-Za-z0-9_-]*$")
    for line in text.splitlines():
        if not line or line[0] in (" ", "\t", "#", "["):
            continue
        if line.startswith("alias "):
            parts = line[len("alias ") :].split()
            if parts and ident_re.fullmatch(parts[0]):
                recipes.add(parts[0])
            continue
        if line.startswith(("set ", "export ", "import ", "mod ")):
            continue
        header = line[1:] if line.startswith("@") else line
        if ":" not in header:
            continue
        lhs, rhs = header.split(":", 1)
        if rhs.startswith("="):
            continue
        parts = lhs.split()
        if parts and ident_re.fullmatch(parts[0]):
            recipes.add(parts[0])
    return recipes


class JustfileAndDartTestConfigTests(unittest.TestCase):
    def test_flutter_test_tags_and_presets_exist_in_dart_test_yaml(self) -> None:
        dart_test_yaml = REPO_ROOT / "apps/bistre_app/dart_test.yaml"
        declared_tags, declared_presets = _parse_dart_test_yaml(
            dart_test_yaml.read_text(encoding="utf-8")
        )
        self.assertTrue(declared_tags, "Expected declared tags in dart_test.yaml")
        self.assertTrue(declared_presets, "Expected declared presets in dart_test.yaml")

        files_to_scan = [REPO_ROOT / "justfile"] + sorted(
            p for p in (REPO_ROOT / ".github/workflows").iterdir() if p.suffix in {".yml", ".yaml"}
        )
        flag_re = re.compile(
            r"(?:^|\s)(--tags|--exclude-tags|-P|--preset)(?:=|\s+)([^\s\"'`]+|\"[^\"]+\"|'[^']+')"
        )
        violations: list[str] = []
        for path in files_to_scan:
            rel = path.relative_to(REPO_ROOT).as_posix()
            for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
                stripped = line.strip()
                if not stripped or stripped.startswith("#") or "flutter test" not in stripped:
                    continue
                for match in flag_re.finditer(stripped):
                    flag, raw_val = match.group(1), match.group(2).strip("\"'")
                    if flag in ("-P", "--preset"):
                        if raw_val not in declared_presets:
                            violations.append(f"{rel}:{lineno}: unknown preset {raw_val!r} ({flag})")
                    else:
                        for token in re.findall(r"[A-Za-z0-9_-]+", raw_val):
                            if token in ("and", "or", "not"):
                                continue
                            if token not in declared_tags:
                                violations.append(f"{rel}:{lineno}: unknown tag {token!r} ({flag})")
        self.assertEqual(
            violations,
            [],
            "Found flutter test tag/preset flags not declared in apps/bistre_app/dart_test.yaml:\n"
            + "\n".join(violations),
        )

    def test_workflow_just_references_exist_in_justfile(self) -> None:
        justfile_text = (REPO_ROOT / "justfile").read_text(encoding="utf-8")
        recipes = _parse_justfile_recipes(justfile_text)
        self.assertTrue(recipes, "Expected recipes in root justfile")
        self.assertNotIn("\u2014", justfile_text)

        workflows_dir = REPO_ROOT / ".github/workflows"
        workflow_files = sorted(
            p for p in workflows_dir.iterdir() if p.suffix in {".yml", ".yaml"}
        )
        self.assertTrue(workflow_files, "Expected workflow files under .github/workflows/")
        just_ref_re = re.compile(r"(?:(?<![A-Za-z0-9_-])|\\t)just\s+([A-Za-z_][A-Za-z0-9_-]*)")
        violations: list[str] = []
        for wf in workflow_files:
            for lineno, line in enumerate(wf.read_text(encoding="utf-8").splitlines(), start=1):
                for match in just_ref_re.finditer(line):
                    recipe = match.group(1)
                    if recipe not in recipes:
                        violations.append(
                            f"{wf.name}:{lineno}: unknown `just {recipe}` -> {line.strip()}"
                        )
        self.assertEqual(
            violations,
            [],
            "Found `just <recipe>` references in .github/workflows/ not defined in justfile:\n"
            + "\n".join(violations),
        )

    def test_desktop_perf_workflow_stages_daemon_and_enforces_memory_gates(self) -> None:
        workflows_dir = REPO_ROOT / ".github/workflows"
        for wf in sorted(p for p in workflows_dir.iterdir() if p.suffix in {".yml", ".yaml"}):
            self.assertNotIn(
                "--rss-report-only",
                wf.read_text(encoding="utf-8"),
                f"{wf.name} must not pass --rss-report-only",
            )

        ci_text = (workflows_dir / "ci.yml").read_text(encoding="utf-8")
        self.assertIn(
            "cp -f target/release/bistre-daemon apps/bistre_app/build/linux/x64/release/bundle/bistre-daemon",
            ci_text,
        )
        self.assertIn(
            "cp -f target/release/bistre-daemon.exe apps/bistre_app/build/windows/x64/runner/Release/bistre-daemon.exe",
            ci_text,
        )
        self.assertIn(
            "cp -f ../../target/release/bistre-daemon build/linux/x64/profile/bundle/bistre-daemon",
            ci_text,
        )
        self.assertIn(
            "cp -f ../../target/release/bistre-daemon.exe build/windows/x64/runner/Profile/bistre-daemon.exe",
            ci_text,
        )
        self.assertIn('xvfb-run -a "$tool_bin" perf --mode release\n', ci_text)
        self.assertIn('"$tool_bin" perf --mode release\n', ci_text)
        self.assertIn("integration_test/ui_frame_jank_trace_test.dart", ci_text)
        self.assertIn("--dart-define=BISTRE_PERF_TIMING_MODE=build", ci_text)
        self.assertNotIn("integration_test/streaming_perf_test.dart", ci_text)

    def test_desktop_release_builds_strip_debug_info_and_non_runtime_artifacts(self) -> None:
        workflows_dir = REPO_ROOT / ".github/workflows"
        for wf_name in ("ci.yml", "release.yml"):
            wf_text = (workflows_dir / wf_name).read_text(encoding="utf-8")
            self.assertIn(
                "flutter build linux --release --no-pub --obfuscate --split-debug-info=build/debug-info",
                wf_text,
                f"{wf_name} must pass --obfuscate and --split-debug-info for Linux desktop release builds",
            )
            self.assertIn(
                "flutter build windows --release --no-pub --obfuscate --split-debug-info=build/debug-info",
                wf_text,
                f"{wf_name} must pass --obfuscate and --split-debug-info for Windows desktop release builds",
            )
            self.assertIn(
                'CFLAGS_x86_64_pc_windows_msvc="/O1 /Os /DSQLITE_OMIT_EXPLAIN /Gy /Gw"',
                wf_text,
                f"{wf_name} must set target-prefixed CFLAGS_x86_64_pc_windows_msvc for Windows release daemon C objects",
            )
            self.assertIn(
                'CFLAGS_x86_64_pc_windows_msvc="/O1 /Os /Gy /Gw"',
                wf_text,
                f"{wf_name} must set target-prefixed CFLAGS_x86_64_pc_windows_msvc for Windows release FFI C objects",
            )
            self.assertIn(
                'CFLAGS_x86_64_unknown_linux_gnu="-Oz -DSQLITE_OMIT_EXPLAIN -ffunction-sections -fdata-sections -fno-unwind-tables -fno-asynchronous-unwind-tables"',
                wf_text,
                f"{wf_name} must set target-prefixed CFLAGS_x86_64_unknown_linux_gnu for Linux release daemon C objects",
            )
            self.assertIn(
                'CFLAGS_x86_64_unknown_linux_gnu="-Oz -ffunction-sections -fdata-sections -fno-unwind-tables -fno-asynchronous-unwind-tables"',
                wf_text,
                f"{wf_name} must set target-prefixed CFLAGS_x86_64_unknown_linux_gnu for Linux release FFI C objects",
            )
            self.assertNotRegex(
                wf_text,
                r'(?m)^\s*CFLAGS="',
                f"{wf_name} must not set bare CFLAGS= because .cargo/config.toml target-prefixed CFLAGS_<target> takes precedence in cc-rs",
            )
            self.assertIn(
                "-C link-arg=/OPT:REF -C link-arg=/OPT:ICF -C link-arg=/DEBUG:NONE",
                wf_text,
                f"{wf_name} must enable MSVC /OPT:REF /OPT:ICF /DEBUG:NONE for Windows release Rust links",
            )

        cargo_cfg = (REPO_ROOT / ".cargo/config.toml").read_text(encoding="utf-8")
        self.assertIn('CFLAGS_x86_64_pc_windows_msvc = "/Gy /Gw"', cargo_cfg)

        win_cmake = (REPO_ROOT / "apps/bistre_app/windows/CMakeLists.txt").read_text(
            encoding="utf-8"
        )
        self.assertIn("$<$<CONFIG:Release>:/Gy;/Gw>", win_cmake)
        for ext in ("*.pdb", "*.lib", "*.exp"):
            self.assertIn(ext, win_cmake)

        runner_cmake = (REPO_ROOT / "apps/bistre_app/windows/runner/CMakeLists.txt").read_text(
            encoding="utf-8"
        )
        self.assertIn("$<$<CONFIG:Release>:/GL>", runner_cmake)
        self.assertIn("$<$<CONFIG:Release>:/OPT:REF;/OPT:ICF;/LTCG;/DEBUG:NONE>", runner_cmake)

        linux_cmake = (REPO_ROOT / "apps/bistre_app/linux/CMakeLists.txt").read_text(
            encoding="utf-8"
        )
        self.assertIn(
            "target_compile_options(${TARGET} PRIVATE -std=gnu++14 -Wall -Werror)",
            linux_cmake,
        )
        self.assertIn(
            "$<$<NOT:$<CONFIG:Debug>>:-O3;-ffunction-sections;-fdata-sections>",
            linux_cmake,
        )
        self.assertIn(
            "$<$<NOT:$<CONFIG:Debug>>:-Wl,--gc-sections;-Wl,--strip-all>",
            linux_cmake,
        )

    def test_plan_single_pr_selects_workflow_security_for_ci_test_asserted_files(self) -> None:
        size_check_plan = ci_planner.plan_single_pr(
            ["tools/bistre-tool/src/size_check.rs"], NO_FLAGS
        )
        self.assertIn("workflow-security", size_check_plan["selected_jobs"])
        self.assertIn("rust-linux", size_check_plan["selected_jobs"])
        self.assertEqual(ci_planner.format_outputs(size_check_plan)["security"], "true")

        for trigger_path in sorted(ci_planner.WORKFLOW_SECURITY_TRIGGER_FILES):
            plan = ci_planner.plan_single_pr([trigger_path], NO_FLAGS)
            self.assertIn(
                "workflow-security",
                plan["selected_jobs"],
                f"Expected workflow-security for {trigger_path}",
            )
            self.assertEqual(ci_planner.format_outputs(plan)["security"], "true")

        member_cargo_plan = ci_planner.plan_single_pr(["crates/bistre-ffi/Cargo.toml"], NO_FLAGS)
        self.assertIn("workflow-security", member_cargo_plan["selected_jobs"])

        test_src = pathlib.Path(__file__).read_text(encoding="utf-8")
        referenced_files = sorted(
            {
                rel
                for rel in re.findall(r'REPO_ROOT\s*/\s*"([^"]+)"', test_src)
                if not rel.startswith(".github/") and (REPO_ROOT / rel).is_file()
            }
        )
        self.assertIn("tools/bistre-tool/src/size_check.rs", referenced_files)
        for rel in referenced_files:
            plan = ci_planner.plan_single_pr([rel], NO_FLAGS)
            self.assertIn(
                "workflow-security",
                plan["selected_jobs"],
                f"Non-.github/ file {rel} asserted by test_ci_scripts.py must trigger workflow-security",
            )

    def test_desktop_release_linux_uses_lld_and_calibrated_daemon_ratchets(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        release_text = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        size_check_path = REPO_ROOT / "tools/bistre-tool/src/size_check.rs"
        size_check_text = size_check_path.read_text(encoding="utf-8")
        desktop_job = ci_text.split("  flutter-desktop:\n", 1)[1].split("  android-apk-verify:\n", 1)[0]

        self.assertIn("xvfb lld", desktop_job)
        self.assertNotIn("-fuse-ld=mold", desktop_job)
        self.assertIn("-C link-arg=-Wl,-z,pack-relative-relocs", desktop_job)
        for wf_name, wf_block in (("ci.yml", desktop_job), ("release.yml", release_text)):
            self.assertIn("-C link-arg=-fuse-ld=lld", wf_block, f"{wf_name} must link Linux desktop release binaries with lld")
            for flag in (
                "-Z build-std-features=optimize_for_size",
                "-Z location-detail=none",
                "-Z fmt-debug=none",
                "-Oz -ffunction-sections -fdata-sections -fno-unwind-tables -fno-asynchronous-unwind-tables",
                "-C link-arg=-Wl,--gc-sections",
                "-C link-arg=-Wl,--as-needed",
                "-C link-arg=-Wl,--icf=all",
                "-C link-arg=-Wl,--exclude-libs,ALL",
                "-C link-arg=-Wl,-O2",
            ):
                self.assertIn(flag, wf_block, f"{wf_name} must preserve {flag}")
            self.assertNotIn("-Wl,--icf=safe", wf_block, f"{wf_name} should use --icf=all for desktop release binaries")

        daemon_match = re.search(
            r"DESKTOP_DAEMON_HARD_FAIL_BYTES:\s*u64\s*=\s*([0-9_]+)\s*\*\s*1024",
            size_check_text,
        )
        self.assertIsNotNone(daemon_match, "Expected DESKTOP_DAEMON_HARD_FAIL_BYTES in size_check.rs")
        ffi_match = re.search(
            r"DESKTOP_FFI_HARD_FAIL_BYTES:\s*u64\s*=\s*([0-9_]+)\s*\*\s*1024",
            size_check_text,
        )
        self.assertIsNotNone(ffi_match, "Expected DESKTOP_FFI_HARD_FAIL_BYTES in size_check.rs")
        self.assertNotIn(
            "max_daemon_bytes",
            desktop_job,
            "flutter-desktop must delegate daemon size enforcement to bistre-tool size-check",
        )
        self.assertNotIn(
            "max_ffi_bytes",
            desktop_job,
            "flutter-desktop must delegate FFI size enforcement to bistre-tool size-check",
        )
        self.assertIn('"$tool_bin" size-check', desktop_job)
        self.assertIn("./target/release/bistre-tool size-check", release_text)
        self.assertIn("./target/release/bistre-tool.exe size-check", release_text)
        self.assertIn("Binary ELF & SQLite Guard", desktop_job)
        self.assertNotIn("\u2014", desktop_job)
        self.assertNotIn("\u2014", release_text)

    def test_desktop_release_linux_omits_dt_relr_and_guards_staged_elfs(self) -> None:
        release_text = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        desktop_linux = release_text.split("  build-desktop-linux:\n", 1)[1].split(
            "  build-desktop-windows:\n", 1
        )[0]

        self.assertNotIn("-z,pack-relative-relocs", desktop_linux)
        self.assertNotIn("--pack-dyn-relocs=relr", desktop_linux)

        build_step = desktop_linux.split(
            "- name: Build Rust daemon, FFI, bistre-tool, and Flutter Linux release bundle in parallel (locked)\n",
            1,
        )[1].split("- name: ", 1)[0]
        self.assertIn("CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER: clang", build_step)
        self.assertIn("-C link-arg=-fuse-ld=lld", build_step)

        size_step = desktop_linux.split(
            "- name: Enforce Linux desktop binary and bundle size ratchet\n", 1
        )[1].split("- name: ", 1)[0]
        self.assertIn("./target/release/bistre-tool size-check", size_step)

        stage_step = desktop_linux.split(
            "- name: Stage and package Linux release installers and archives with SHA-256 checksums\n", 1
        )[1].split("- name: ", 1)[0]
        self.assertIn('readelf -d "$1"', stage_step)
        regex_match = re.search(r'readelf -d "\$1" \| grep -Eq "([^"]+)"', stage_step)
        self.assertIsNotNone(regex_match, "Expected readelf -d dynamic tag grep in release.yml")
        relr_regex = regex_match.group(1)
        for tag in ("RELR", "RELRSZ", "RELRENT"):
            self.assertIn(tag, relr_regex)
            hit = subprocess.run(
                ["grep", "-Eq", relr_regex],
                input=f" 0x0000000000000024 ({tag})               0x1000\n",
                text=True,
                check=False,
            )
            self.assertEqual(hit.returncode, 0, f"readelf -d regex must match ({tag})")
        for benign in (
            " 0x000000000000000e (SONAME)             Library soname: [libRELR.so]\n",
            " 0x0000000000000007 (RELA)               0x1808\n",
        ):
            miss = subprocess.run(
                ["grep", "-Eq", relr_regex],
                input=benign,
                text=True,
                check=False,
            )
            self.assertNotEqual(miss.returncode, 0, f"readelf -d regex must not match {benign!r}")


class DenyTomlGuardTests(unittest.TestCase):
    def test_deny_toml_bans_frb_without_wrappers(self) -> None:
        deny_text = (REPO_ROOT / "deny.toml").read_text(encoding="utf-8")
        self.assertNotIn("\u2014", deny_text)
        config = tomllib.loads(deny_text)
        deny_entries = config.get("bans", {}).get("deny", [])
        self.assertIsInstance(deny_entries, list)

        frb_entries = [
            entry
            for entry in deny_entries
            if entry == "flutter_rust_bridge"
            or (isinstance(entry, dict) and entry.get("crate") == "flutter_rust_bridge")
        ]
        self.assertTrue(
            frb_entries,
            "Expected deny.toml [bans].deny to ban flutter_rust_bridge workspace-wide",
        )
        for entry in frb_entries:
            if isinstance(entry, dict):
                self.assertFalse(
                    entry.get("wrappers"),
                    f"flutter_rust_bridge ban in deny.toml must not allow wrappers: {entry!r}",
                )


class NextestConfigTests(unittest.TestCase):
    def test_nextest_fast_profiles_do_not_exclude_sandbox_confinement_redteam(self) -> None:
        nextest_text = (REPO_ROOT / ".config/nextest.toml").read_text(encoding="utf-8")
        self.assertNotIn("\u2014", nextest_text)
        config = tomllib.loads(nextest_text)
        profiles = config.get("profile", {})
        self.assertIsInstance(profiles, dict)

        for profile_name in ("fast", "ci-fast"):
            profile = profiles.get(profile_name)
            self.assertIsInstance(
                profile,
                dict,
                f"Expected [profile.{profile_name}] in .config/nextest.toml",
            )
            default_filter = profile.get("default-filter", "")
            self.assertIsInstance(default_filter, str)
            self.assertNotIn(
                "sandbox_confinement_redteam",
                default_filter,
                f"[profile.{profile_name}].default-filter must not exclude sandbox_confinement_redteam",
            )

        core_cargo = tomllib.loads(
            (REPO_ROOT / "crates/bistre-core/Cargo.toml").read_text(encoding="utf-8")
        )
        for test_entry in core_cargo.get("test", []):
            if (
                isinstance(test_entry, dict)
                and test_entry.get("name") == "sandbox_confinement_redteam"
            ):
                required_features = test_entry.get("required-features", [])
                self.assertNotIn(
                    "heavy-tests",
                    required_features,
                    "sandbox_confinement_redteam must not require heavy-tests in crates/bistre-core/Cargo.toml",
                )


class InstallRustScriptTests(unittest.TestCase):
    def _run_install_rust(
        self,
        root: pathlib.Path,
        *,
        rust_version: str | None = None,
        extra_args: tuple[str, ...] = (),
        github_env: pathlib.Path | None = None,
    ) -> tuple[subprocess.CompletedProcess[str], list[list[str]]]:
        bin_dir = root / "bin"
        bin_dir.mkdir(exist_ok=True)
        calls_log = root / "rustup_calls.jsonl"
        stub_rustup = bin_dir / "rustup"
        stub_rustup.write_text(
            "#!/usr/bin/env python3\n"
            "import json, pathlib, sys\n"
            f"with pathlib.Path({str(calls_log)!r}).open('a', encoding='utf-8') as f:\n"
            "    f.write(json.dumps(sys.argv[1:]) + '\\n')\n",
            encoding="utf-8",
        )
        os.chmod(stub_rustup, stat.S_IRWXU)

        env = os.environ.copy()
        env["PATH"] = f"{bin_dir}{os.pathsep}{env.get('PATH', '')}"
        env.pop("RUST_VERSION", None)
        env.pop("RUST_TOOLCHAIN_FILE", None)
        env.pop("RUSTUP_TOOLCHAIN", None)
        env.pop("GITHUB_ENV", None)
        env.pop("GITHUB_PATH", None)
        if rust_version is not None:
            env["RUST_VERSION"] = rust_version
        if github_env is not None:
            env["GITHUB_ENV"] = str(github_env)

        proc = subprocess.run(
            ["bash", str(SCRIPTS_DIR / "install-rust.sh"), *extra_args],
            cwd=root,
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        calls: list[list[str]] = []
        if calls_log.is_file():
            calls = [
                json.loads(line)
                for line in calls_log.read_text(encoding="utf-8").splitlines()
                if line.strip()
            ]
        return proc, calls

    def test_install_rust_exports_rustup_toolchain_to_github_env(self) -> None:
        for label, env_val, content, expected_version in (
            ("toolchain file", None, '[toolchain]\nchannel = "1.99.3"\n', "1.99.3"),
            ("explicit override", "1.98.7", '[toolchain]\nchannel = "1.99.3"\n', "1.98.7"),
        ):
            with tempfile.TemporaryDirectory() as td:
                root = pathlib.Path(td)
                (root / "rust-toolchain.toml").write_text(content, encoding="utf-8")
                github_env = root / "github_env"
                github_env.write_text("", encoding="utf-8")
                proc, _calls = self._run_install_rust(
                    root,
                    rust_version=env_val,
                    github_env=github_env,
                )
                self.assertEqual(proc.returncode, 0, f"{label} stderr: {proc.stderr}")
                env_lines = github_env.read_text(encoding="utf-8").splitlines()
                self.assertIn(
                    f"RUSTUP_TOOLCHAIN={expected_version}",
                    env_lines,
                    f"install-rust.sh must export RUSTUP_TOOLCHAIN to GITHUB_ENV ({label})",
                )

        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            github_env = root / "github_env"
            github_env.write_text("", encoding="utf-8")
            proc, calls = self._run_install_rust(root, rust_version=None, github_env=github_env)
            self.assertNotEqual(proc.returncode, 0)
            self.assertEqual(calls, [])
            self.assertEqual(github_env.read_text(encoding="utf-8"), "")

    def test_workflows_prevent_lazy_rustup_downloads_and_declare_needed_components(self) -> None:
        workflows_dir = REPO_ROOT / ".github/workflows"
        workflow_files = sorted(
            p for p in workflows_dir.iterdir() if p.suffix in {".yml", ".yaml"}
        )

        parallel_cargo_jobs: set[tuple[str, str]] = set()
        violations: list[str] = []
        target_re = re.compile(
            r"cargo\s+(?:build|check|clippy|test|nextest)\b[^\n]*?--target(?:=|\s+)([A-Za-z0-9_.-]+)"
        )
        host_targets = {"x86_64-unknown-linux-gnu", "x86_64-pc-windows-msvc"}

        for wf in workflow_files:
            lines = wf.read_text(encoding="utf-8").splitlines()
            jobs: dict[str, list[str]] = {}
            section = ""
            current_job: str | None = None
            for raw in lines:
                stripped = raw.strip()
                if not stripped:
                    if current_job is not None:
                        jobs[current_job].append(raw)
                    continue
                indent = len(raw) - len(raw.lstrip(" "))
                if indent == 0 and not stripped.startswith("#"):
                    section = stripped.split(":", 1)[0]
                    current_job = None
                    continue
                if section == "jobs" and indent == 2 and not stripped.startswith("#") and stripped.endswith(":"):
                    current_job = stripped[:-1]
                    jobs[current_job] = []
                    continue
                if current_job is not None:
                    jobs[current_job].append(raw)

            for job_name, job_lines in jobs.items():
                steps: list[list[str]] = []
                in_steps = False
                for raw in job_lines:
                    stripped = raw.strip()
                    indent = len(raw) - len(raw.lstrip(" "))
                    if indent == 4 and not stripped.startswith("#"):
                        in_steps = stripped == "steps:" or stripped.startswith("steps: #")
                        continue
                    if not in_steps:
                        continue
                    if indent == 6 and stripped.startswith("- "):
                        steps.append([raw])
                    elif steps:
                        steps[-1].append(raw)

                setup_step_idx: int | None = None
                declared_components: set[str] = set()
                declared_targets: set[str] = set()
                for idx, step_lines in enumerate(steps):
                    step_text = "\n".join(step_lines)
                    is_setup = (
                        "install-rust.sh" in step_text
                        or "./.github/actions/setup-rust" in step_text
                    )
                    if is_setup:
                        if setup_step_idx is None:
                            setup_step_idx = idx
                        for m in re.finditer(r"--component(?:=|\s+)([A-Za-z0-9_,.-]+)", step_text):
                            declared_components.update(
                                c.strip() for c in m.group(1).split(",") if c.strip()
                            )
                        for m in re.finditer(r"^\s+components:\s*([A-Za-z0-9_,.-]+)", step_text, re.M):
                            declared_components.update(
                                c.strip() for c in m.group(1).split(",") if c.strip()
                            )
                        for m in re.finditer(r"--target(?:=|\s+)([A-Za-z0-9_.-]+)", step_text):
                            declared_targets.add(m.group(1))
                        for m in re.finditer(r"^\s+target:\s*([A-Za-z0-9_.-]+)", step_text, re.M):
                            declared_targets.add(m.group(1))

                    code_lines = [
                        ln for ln in step_lines if not ln.lstrip().startswith("#")
                    ]
                    code_text = "\n".join(code_lines)
                    has_cargo = bool(re.search(r"(^|[^\w-])cargo\s+", code_text))
                    has_bg_wait = bool(re.search(r"&\s*$", code_text, re.M)) and "wait " in code_text

                    if "install-rust.sh" in code_text and has_cargo:
                        if "RUSTUP_TOOLCHAIN" not in code_text:
                            violations.append(
                                f"{wf.name}:{job_name}: step runs install-rust.sh and cargo together without setting RUSTUP_TOOLCHAIN"
                            )

                    if has_cargo and has_bg_wait:
                        parallel_cargo_jobs.add((wf.name, job_name))
                        has_prior_setup = setup_step_idx is not None and setup_step_idx < idx
                        if not (has_prior_setup or "RUSTUP_TOOLCHAIN" in code_text):
                            violations.append(
                                f"{wf.name}:{job_name}: parallel cargo step lacks prior Rust setup or explicit RUSTUP_TOOLCHAIN"
                            )

                    if setup_step_idx is not None:
                        if re.search(r"\bcargo\s+fmt\b", code_text) and "rustfmt" not in declared_components:
                            violations.append(
                                f"{wf.name}:{job_name}: invokes `cargo fmt` without installing component `rustfmt`"
                            )
                        if re.search(r"\bcargo\s+clippy\b", code_text) and "clippy" not in declared_components:
                            violations.append(
                                f"{wf.name}:{job_name}: invokes `cargo clippy` without installing component `clippy`"
                            )
                        if (
                            "-Z build-std" in code_text or "build-android-ffi.sh" in code_text
                        ) and "rust-src" not in declared_components:
                            violations.append(
                                f"{wf.name}:{job_name}: uses `-Z build-std` or build-android-ffi.sh without installing component `rust-src`"
                            )
                        for m in target_re.finditer(code_text):
                            triple = m.group(1)
                            if triple not in host_targets and triple not in declared_targets:
                                violations.append(
                                    f"{wf.name}:{job_name}: compiles for target `{triple}` without installing it in Rust setup"
                                )
                        if "build-android-ffi.sh arm64-v8a" in code_text and "aarch64-linux-android" not in declared_targets:
                            violations.append(
                                f"{wf.name}:{job_name}: runs build-android-ffi.sh arm64-v8a without installing target `aarch64-linux-android`"
                            )
                        if "build-android-ffi.sh x86_64" in code_text and "x86_64-linux-android" not in declared_targets:
                            violations.append(
                                f"{wf.name}:{job_name}: runs build-android-ffi.sh x86_64 without installing target `x86_64-linux-android`"
                            )

        for expected_job in (
            ("release.yml", "build-release-tools"),
            ("release.yml", "build-desktop-linux"),
            ("release.yml", "build-desktop-windows"),
            ("ci.yml", "rust-lint-linux"),
            ("ci.yml", "flutter-desktop"),
        ):
            self.assertIn(
                expected_job,
                parallel_cargo_jobs,
                f"Expected parallel cargo job {expected_job} to be audited",
            )
        self.assertEqual(violations, [], "\n".join(violations))

    def test_install_rust_resolves_channel_from_toolchain_toml_when_unset(self) -> None:
        for env_val, content in (
            (None, '[toolchain]\nchannel = "1.99.3" # pinned\n'),
            ("", '[toolchain]\r\nchannel = "1.99.3"\r\n'),
        ):
            with tempfile.TemporaryDirectory() as td:
                root = pathlib.Path(td)
                (root / "rust-toolchain.toml").write_bytes(content.encode("utf-8"))
                proc, calls = self._run_install_rust(
                    root,
                    rust_version=env_val,
                    extra_args=("--component", "clippy"),
                )
                self.assertEqual(proc.returncode, 0, f"stderr: {proc.stderr}")
                self.assertEqual(
                    calls,
                    [
                        [
                            "toolchain",
                            "install",
                            "1.99.3",
                            "--profile",
                            "minimal",
                            "--no-self-update",
                            "--component",
                            "clippy",
                        ],
                        ["default", "1.99.3"],
                    ],
                )

    def test_install_rust_honors_explicit_env_override(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "rust-toolchain.toml").write_text(
                '[toolchain]\nchannel = "1.99.3"\n', encoding="utf-8"
            )
            proc, calls = self._run_install_rust(root, rust_version="1.98.7")
            self.assertEqual(proc.returncode, 0, f"stderr: {proc.stderr}")
            self.assertEqual(
                calls,
                [
                    ["toolchain", "install", "1.98.7", "--profile", "minimal", "--no-self-update"],
                    ["default", "1.98.7"],
                ],
            )

    def test_install_rust_fails_fast_when_toolchain_missing_or_malformed(self) -> None:
        cases = (
            ("missing file", None, "was not found"),
            ("non-semver channel", '[toolchain]\nchannel = "nightly"\n', "nightly"),
            ("missing channel key", '[toolchain]\ncomponents = ["clippy"]\n', "rust-toolchain.toml"),
        )
        for label, content, expected_diag in cases:
            with tempfile.TemporaryDirectory() as td:
                root = pathlib.Path(td)
                if content is not None:
                    (root / "rust-toolchain.toml").write_text(content, encoding="utf-8")
                proc, calls = self._run_install_rust(root, rust_version=None)
                self.assertNotEqual(proc.returncode, 0, f"Expected non-zero exit for {label}")
                self.assertIn(expected_diag, proc.stderr, f"Unexpected stderr for {label}: {proc.stderr}")
                self.assertEqual(calls, [], f"rustup should not be invoked for {label}")

    def test_workflows_wire_rust_version_for_install_rust_invocations(self) -> None:
        script_text = (SCRIPTS_DIR / "install-rust.sh").read_text(encoding="utf-8")
        train_text = (REPO_ROOT / ".github/workflows/release-train.yml").read_text(encoding="utf-8")
        self.assertNotIn("\u2014", script_text)
        self.assertNotIn("\u2014", train_text)

        pinned_channel = tomllib.loads(
            (REPO_ROOT / "rust-toolchain.toml").read_text(encoding="utf-8")
        )["toolchain"]["channel"]
        workflows_dir = REPO_ROOT / ".github/workflows"
        workflow_files = sorted(
            p for p in workflows_dir.iterdir() if p.suffix in {".yml", ".yaml"}
        )

        audited_workflows: set[str] = set()
        violations: list[str] = []
        for wf in workflow_files:
            lines = wf.read_text(encoding="utf-8").splitlines()
            section = ""
            wf_has_rv = False
            job_has_rv = False
            in_job_env = False
            in_step_env = False
            step_has_rv = False
            step_invocations: list[tuple[int, bool]] = []

            def flush_step() -> None:
                for inv_line, inline_rv in step_invocations:
                    audited_workflows.add(wf.name)
                    if not (wf_has_rv or job_has_rv or step_has_rv or inline_rv):
                        violations.append(
                            f"{wf.name}:{inv_line}: invokes install-rust.sh without wiring RUST_VERSION"
                        )

            for lineno, raw in enumerate(lines, start=1):
                stripped = raw.strip()
                if not stripped or stripped.startswith("#"):
                    continue
                indent = len(raw) - len(raw.lstrip(" "))
                if indent == 0:
                    flush_step()
                    step_invocations = []
                    step_has_rv = False
                    job_has_rv = False
                    in_job_env = False
                    in_step_env = False
                    section = stripped.split(":", 1)[0]
                    continue
                if section == "env" and indent == 2 and stripped.startswith("RUST_VERSION:"):
                    wf_has_rv = True
                    val = stripped.split(":", 1)[1].strip().strip("\"'")
                    if re.fullmatch(r"\d+\.\d+\.\d+", val):
                        self.assertEqual(
                            val,
                            pinned_channel,
                            f"{wf.name}:{lineno}: RUST_VERSION {val!r} drifts from rust-toolchain.toml {pinned_channel!r}",
                        )
                    continue
                if section != "jobs":
                    continue
                if indent == 2 and stripped.endswith(":"):
                    flush_step()
                    step_invocations = []
                    step_has_rv = False
                    job_has_rv = False
                    in_job_env = False
                    in_step_env = False
                    continue
                if indent == 4:
                    in_job_env = stripped == "env:" or stripped.startswith("env: #")
                    if not in_job_env:
                        in_step_env = False
                    continue
                if in_job_env and indent == 6 and stripped.startswith("RUST_VERSION:"):
                    job_has_rv = True
                    continue
                if indent == 6 and stripped.startswith("- "):
                    flush_step()
                    step_invocations = []
                    step_has_rv = False
                    in_step_env = False
                    continue
                if indent == 8:
                    in_step_env = stripped == "env:" or stripped.startswith("env: #")
                elif in_step_env and indent == 10 and stripped.startswith("RUST_VERSION:"):
                    step_has_rv = True
                if "install-rust.sh" in stripped:
                    inline_rv = "RUST_VERSION=" in stripped
                    step_invocations.append((lineno, inline_rv))
            flush_step()

        self.assertIn("release-train.yml", audited_workflows)
        self.assertIn("release.yml", audited_workflows)
        self.assertEqual(violations, [], "\n".join(violations))

    def _assert_ffi_and_flutter_cache_invariants(self, workflow_name: str, wf_text: str) -> None:
        expected_hash_inputs = CiWorkflowCacheOwnershipTests._default_linux_workspace_deps(
            "bistre-ffi"
        ) | {"Cargo.toml", "Cargo.lock"}
        self.assertIn(
            "./.github/actions/setup-flutter",
            wf_text,
            f"{workflow_name} must use ./.github/actions/setup-flutter for SDK and pub caching",
        )
        self.assertNotIn(
            "subosito/flutter-action@",
            wf_text,
            f"{workflow_name} must not bypass ./.github/actions/setup-flutter",
        )
        self.assertNotIn(
            "flutter pub get --enforce-lockfile",
            wf_text,
            f"{workflow_name} must rely on ./.github/actions/setup-flutter for pub get",
        )
        self.assertIn("printf 'rust_version=%s\\n' \"$rust_version\" >> \"$GITHUB_OUTPUT\"", wf_text)
        self.assertIn("path: target/debug/libbistre_ffi.so", wf_text)
        key_pattern = (
            r"key:\s*bistre-ffi-debug-v2-\$\{\{\s*runner\.os\s*\}\}-\$\{\{\s*steps\.toolchain\.outputs\.rust_version\s*\}\}-\$\{\{\s*hashFiles\(([^)]+)\)\s*\}\}"
        )
        key_matches = re.findall(key_pattern, wf_text)
        self.assertEqual(
            len(key_matches),
            1,
            f"{workflow_name} must restore bistre-ffi-debug-v2 once with steps.toolchain.outputs.rust_version",
        )
        parsed_args = set(re.findall(r"'([^']+)'", key_matches[0]))
        self.assertEqual(
            parsed_args,
            expected_hash_inputs,
            f"{workflow_name} bistre-ffi-debug-v2 hashFiles must match bistre-ffi default Linux workspace deps",
        )
        self.assertIn("if: steps.ffi-lib-cache.outputs.cache-hit != 'true'", wf_text)
        self.assertIn("./.github/actions/setup-rust", wf_text)
        self.assertIn("RUST_VERSION: ${{ steps.toolchain.outputs.rust_version }}", wf_text)
        self.assertIn("cache-shared-key: rust-fortress-v5-ubuntu-24.04", wf_text)
        self.assertIn('cache-workspace-crates: "false"', wf_text)
        self.assertIn('cache-save-if: "false"', wf_text)
        self.assertIn("cargo build --locked -p bistre-ffi", wf_text)
        self.assertNotIn(
            "actions/cache/save@",
            wf_text,
            f"{workflow_name} must remain read-only on bistre-ffi-debug-v2",
        )

    def test_publish_demo_assets_workflow_enforces_rebuild_only_invariants(self) -> None:
        wf_text = (REPO_ROOT / ".github/workflows/publish-demo-assets.yml").read_text(encoding="utf-8")
        self.assertNotIn("\u2014", wf_text)
        self.assertIn("permissions: {}", wf_text)
        self.assertIn('if [ "$CURRENT_REF" != "refs/heads/main" ]', wf_text)
        self.assertIn(
            'BISTRE_CAPTURE_DEMO=1 flutter test --no-pub --timeout=none --plain-name "$DEMO_TEST_NAME" test/demo_capture.dart',
            wf_text,
        )
        self.assertIn('python3 tools/assemble_demo_mp4.py --preset "$DEMO_PRESET"', wf_text)
        capture_job = wf_text.split("  capture-and-encode:\n", 1)[1].split("  publish:\n", 1)[0]
        self.assertIn("    name: Capture Demo (${{ matrix.preset }})\n", capture_job)
        self.assertIn("        preset: [desktop, mobile]\n", capture_job)
        self.assertNotIn("        include:\n", capture_job)
        self.assertNotIn("test_name:", capture_job)
        self.assertIn("bistre-demo-desktop.png", wf_text)
        self.assertIn("bistre-demo-mobile.png", wf_text)
        self.assertIn("bistre-demo-60fps.mp4", wf_text)
        self.assertIn("bistre-demo-mobile-60fps.mp4", wf_text)
        self.assertIn('git -C "$tmp_repo" push --force "$origin_url" "HEAD:refs/heads/assets"', wf_text)
        self._assert_ffi_and_flutter_cache_invariants("publish-demo-assets.yml", wf_text)
        for retired in (
            "steps.mode",
            "mode=bootstrap",
            "mode=rebuild",
            "--audit-only",
            "docs/assets/bistre-demo-60fps.mp4",
            "docs/assets/bistre-demo-mobile-60fps.mp4",
            "docs/assets/bistre-demo-desktop.png",
            "docs/assets/bistre-demo-mobile.png",
        ):
            self.assertNotIn(retired, wf_text, f"Retired bootstrap token `{retired}` must not remain")

        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        flutter_goldens_job = ci_text.split("  flutter-goldens:\n", 1)[1].split("  flutter-desktop:\n", 1)[0]
        self.assertIn("flutter test --no-pub test/demo_capture.dart", flutter_goldens_job)
        self.assertNotIn("BISTRE_CAPTURE_DEMO", flutter_goldens_job)

    def test_sync_goldens_workflow_enforces_ffi_and_cache_invariants(self) -> None:
        wf_text = (REPO_ROOT / ".github/workflows/sync-goldens.yml").read_text(encoding="utf-8")
        self.assertNotIn("\u2014", wf_text)
        self.assertIn("permissions: {}", wf_text)
        self.assertIn('if [ "$CURRENT_REF" != "refs/heads/main" ]', wf_text)
        self.assertIn("env BISTRE_GOLDENS=write flutter test --no-pub -P gallery test/gallery_test.dart", wf_text)
        self.assertIn("env BISTRE_GOLDENS=compare flutter test --no-pub -P gallery test/gallery_test.dart", wf_text)
        self._assert_ffi_and_flutter_cache_invariants("sync-goldens.yml", wf_text)

    def test_linux_runner_enforces_cpp14_for_ubuntu_2004_compat(self) -> None:
        linux_cmake = (REPO_ROOT / "apps/bistre_app/linux/CMakeLists.txt").read_text(
            encoding="utf-8"
        )
        self.assertIn(
            "target_compile_options(${TARGET} PRIVATE -std=gnu++14 -Wall -Werror)",
            linux_cmake,
            "Linux runner CMakeLists.txt must enforce -std=gnu++14 -Wall -Werror to match ubuntu:20.04 clang-10",
        )
        runner_cc = (REPO_ROOT / "apps/bistre_app/linux/runner/my_application.cc").read_text(
            encoding="utf-8"
        )
        runner_dir = REPO_ROOT / "apps/bistre_app/linux/runner"
        cpp17_init_stmt = re.compile(r"\b(?:if|switch)\s*\([^;()\n]*;[^()\n]*\)")
        for path in sorted(runner_dir.iterdir()):
            if path.suffix not in {".cc", ".h"}:
                continue
            src = runner_cc if path.name == "my_application.cc" else path.read_text(encoding="utf-8")
            stripped = re.sub(r"//.*", "", src)
            stripped = re.sub(r"/\*.*?\*/", "", stripped, flags=re.S)
            self.assertIsNone(
                cpp17_init_stmt.search(stripped),
                f"{path.relative_to(REPO_ROOT)} uses a C++17 if/switch init-statement incompatible with ubuntu:20.04 clang-10",
            )

    def test_discard_eh_frame_linker_script_lld10_compat(self) -> None:
        linker_rs = (REPO_ROOT / "crates/bistre-ffi/build_linker.rs").read_text(encoding="utf-8")
        daemon_build_rs = (REPO_ROOT / "crates/bistre-daemon/build.rs").read_text(encoding="utf-8")
        ffi_build_rs = (REPO_ROOT / "crates/bistre-ffi/build.rs").read_text(encoding="utf-8")

        self.assertIn("LinkerKind::LldLegacy", linker_rs)
        self.assertIn("LinkerKind::Lld", linker_rs)
        self.assertIn("pub(crate) const fn discard_eh_frame_script", linker_rs)
        self.assertIn("LinkerKind::Mold | LinkerKind::LldLegacy => None,", linker_rs)
        self.assertIn("LinkerKind::Lld | LinkerKind::Other => Some(DISCARD_EH_FRAME_LD),", linker_rs)
        script_const = linker_rs.split("const DISCARD_EH_FRAME_LD: &str =", 1)[1].split("\n", 1)[0]
        self.assertIn("/DISCARD/", script_const)
        self.assertIn("INSERT AFTER .text;", script_const)

        for name, src in (
            ("crates/bistre-daemon/build.rs", daemon_build_rs),
            ("crates/bistre-ffi/build.rs", ffi_build_rs),
        ):
            self.assertIn("build_linker::detect_linker_kind", src, f"{name} must detect linker kind")
            self.assertIn(
                "build_linker::discard_eh_frame_script",
                src,
                f"{name} must select linker script via build_linker::discard_eh_frame_script",
            )
            self.assertNotIn("INSERT AFTER", src, f"{name} must not hardcode INSERT AFTER")
            self.assertNotIn("INSERT BEFORE", src, f"{name} must not hardcode INSERT BEFORE")

    def test_release_and_ci_desktop_build_flags_stay_in_sync(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        release_text = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")

        ci_gen_opts = re.findall(r"--extra-gen-snapshot-options=(\S+)", ci_text)
        rel_gen_opts = re.findall(r"--extra-gen-snapshot-options=(\S+)", release_text)
        self.assertTrue(ci_gen_opts, "Expected --extra-gen-snapshot-options in ci.yml")
        self.assertTrue(rel_gen_opts, "Expected --extra-gen-snapshot-options in release.yml")
        self.assertEqual(
            set(ci_gen_opts),
            set(rel_gen_opts),
            "ci.yml and release.yml must pass identical --extra-gen-snapshot-options",
        )
        self.assertEqual(len(set(ci_gen_opts)), 1, "All --extra-gen-snapshot-options flags must match")
        self.assertIn("--no-inline-alloc", next(iter(set(ci_gen_opts))))

        desktop_ci = ci_text.split("  flutter-desktop:\n", 1)[1].split("  android-apk-verify:\n", 1)[0]
        desktop_rel = release_text.split("  build-desktop-linux:\n", 1)[1].split(
            "  build-android:\n", 1
        )[0]

        for env_var in ("CFLAGS_x86_64_unknown_linux_gnu", "CFLAGS_x86_64_pc_windows_msvc"):
            ci_vals = re.findall(rf'{env_var}="([^"]+)"', desktop_ci)
            rel_vals = re.findall(rf'{env_var}="([^"]+)"', desktop_rel)
            self.assertEqual(
                ci_vals,
                rel_vals,
                f"ci.yml flutter-desktop and release.yml desktop jobs drifted on {env_var}",
            )
            self.assertEqual(len(ci_vals), 2, f"Expected daemon and FFI {env_var} entries")

        ci_rustflags = [
            f.replace(" -C link-arg=-Wl,-z,pack-relative-relocs", "")
            for f in re.findall(r'RUSTFLAGS="(\$\{RUSTFLAGS\} [^"]+)"', desktop_ci)
        ]
        rel_rustflags = re.findall(r'RUSTFLAGS="(\$\{RUSTFLAGS\} [^"]+)"', desktop_rel)
        self.assertEqual(
            set(ci_rustflags),
            set(rel_rustflags),
            "ci.yml flutter-desktop and release.yml desktop jobs drifted on RUSTFLAGS",
        )
        self.assertEqual(
            len(ci_rustflags),
            len(rel_rustflags),
            "Expected matching count of RUSTFLAGS definitions across ci.yml and release.yml desktop jobs",
        )

    def test_release_desktop_job_title_excludes_container_digest(self) -> None:
        release_text = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        desktop_linux = release_text.split("  build-desktop-linux:\n", 1)[1].split(
            "  build-desktop-windows:\n", 1
        )[0]
        desktop_windows = release_text.split("  build-desktop-windows:\n", 1)[1].split(
            "  build-android:\n", 1
        )[0]
        pinned_image = "ubuntu:20.04@sha256:8feb4d8ca5354def3d8fce243717141ce31e2c428701f6682bd2fafe15388214"
        self.assertIn("    name: Build & Attest Desktop (linux-x64)\n", desktop_linux)
        self.assertIn("    name: Build & Attest Desktop (windows-x64)\n", desktop_windows)
        self.assertIn(
            f"    container: {pinned_image}\n",
            desktop_linux,
            "build-desktop-linux must preserve the SHA-256 pinned ubuntu:20.04 container for linux-x64",
        )
        self.assertNotIn(pinned_image, desktop_windows)


if __name__ == "__main__":
    unittest.main()
