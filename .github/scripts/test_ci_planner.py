#!/usr/bin/env python3
"""Unit tests for `.github/scripts/ci_planner.py` routing and path invariants."""

from __future__ import annotations

import ast
import json
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

from _ci_test_helpers import NO_FLAGS, REPO_ROOT, SCRIPTS_DIR
import ci_planner


class CiPlannerTests(unittest.TestCase):
    def test_plan_single_pr_rust_crate_routing(self) -> None:
        pr_plan = ci_planner.plan_single_pr(["crates/bistre-protocol/src/lib.rs"], NO_FLAGS)
        self.assertEqual(
            pr_plan["selected_jobs"],
            ["repo-guards", "rust-linux", "flutter-desktop-linux", "flutter-desktop-windows"],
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
                [{"os": "ubuntu-24.04", "shard": 1, "shards": 1, "label": "Linux"}],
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

    def test_plan_single_pr_platform_audio_routes_non_linux_to_rust_windows(self) -> None:
        audio_win_paths = (
            "crates/bistre-core/src/platform/audio/mod.rs",
            "crates/bistre-core/src/platform/audio/pcm.rs",
            "crates/bistre-core/src/platform/audio/state.rs",
            "crates/bistre-core/src/platform/audio/tests.rs",
            "crates/bistre-core/src/platform/audio/backend_windows.rs",
            "crates/bistre-core/src/platform/audio/wasapi.rs",
            "crates/bistre-core/src/platform/audio/win_capture.rs",
        )
        for path in audio_win_paths:
            self.assertTrue(
                ci_planner.is_windows_rust_file(path),
                f"Expected is_windows_rust_file=True for {path}",
            )
            pr_plan = ci_planner.plan_single_pr([path], NO_FLAGS)
            self.assertIn(
                "rust-windows",
                pr_plan["selected_jobs"],
                f"Expected rust-windows on PR for {path}",
            )
            self.assertIn("rust-linux", pr_plan["selected_jobs"])
            self.assertEqual(ci_planner.format_outputs(pr_plan)["rust_windows"], "true")

        audio_linux_only_paths = (
            "crates/bistre-core/src/platform/audio/backend_linux.rs",
            "crates/bistre-core/src/platform/audio/backend_linux_alsa.rs",
            "crates/bistre-core/src/platform/audio/backend_linux_pulse.rs",
            "crates/bistre-core/src/platform/audio/linux.rs",
            "crates/bistre-core/src/platform/audio/linux_alsa.rs",
            "crates/bistre-core/src/platform/audio/linux/alsa.rs",
        )
        for path in audio_linux_only_paths:
            self.assertFalse(
                ci_planner.is_windows_rust_file(path),
                f"Expected is_windows_rust_file=False for {path}",
            )
            pr_plan = ci_planner.plan_single_pr([path], NO_FLAGS)
            self.assertNotIn(
                "rust-windows",
                pr_plan["selected_jobs"],
                f"Did not expect PR rust-windows for Linux-only audio file {path}",
            )
            self.assertEqual(ci_planner.format_outputs(pr_plan)["rust_windows"], "false")

    def test_plan_single_pr_dart_and_android_kotlin(self) -> None:
        dart_plan = ci_planner.plan_single_pr(["apps/bistre_app/lib/main.dart"], NO_FLAGS)
        self.assertEqual(
            dart_plan["selected_jobs"],
            [
                "repo-guards",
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
            ["repo-guards", "flutter-test-linux", "android-arm64-16kb"],
        )
        self.assertTrue(pr_kt["dart_guard"])

        pr_android_app = ci_planner.plan_single_pr(
            ["apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/BistreApplication.kt"],
            NO_FLAGS,
        )
        self.assertEqual(
            pr_android_app["selected_jobs"],
            ["repo-guards", "android-arm64-16kb"],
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

    def test_host_action_l10n_suite_kotlin_refs_trigger_flutter_tests(self) -> None:
        suite_path = REPO_ROOT / "apps/bistre_app/test/platform/host_action_l10n_suite.dart"
        suite_text = suite_path.read_text(encoding="utf-8")
        referenced_kt = sorted(
            {
                f"apps/bistre_app/{rel}"
                for rel in re.findall(
                    r"android/app/src/main/kotlin/[A-Za-z0-9_/]+\.kt",
                    suite_text,
                )
            }
        )
        self.assertTrue(
            referenced_kt,
            "Expected host_action_l10n_suite.dart to reference Android Kotlin host files",
        )
        for kt_path in referenced_kt:
            self.assertTrue(
                (REPO_ROOT / kt_path).is_file(),
                f"Referenced Kotlin file does not exist: {kt_path}",
            )
            plan = ci_planner.plan_single_pr([kt_path], NO_FLAGS)
            self.assertIn(
                "flutter-test-linux",
                plan["selected_jobs"],
                f"Kotlin file {kt_path} asserted by host_action_l10n_suite.dart must trigger flutter-test-linux",
            )
            self.assertEqual(
                ci_planner.format_outputs(plan)["flutter"],
                "true",
                f"Expected flutter=true output for {kt_path}",
            )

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

    def test_ci_workflow_uses_unified_stable_android_perf_ceiling(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        plan_job = ci_text.split("  plan:\n", 1)[1].split("  repo-guards:\n", 1)[0]
        self.assertIn("android_perf: ${{ steps.plan.outputs.android_perf }}", plan_job)

        emu_job = ci_text.split("  android-emulator-perf:\n", 1)[1].split("  packaging-validate:\n", 1)[0]
        self.assertIn("needs.plan.outputs.android_perf == 'true'", emu_job)
        self.assertIn("github.event_name == 'pull_request'", emu_job)
        self.assertIn("needs.plan.outputs.pr_scoped_dispatch == 'true'", emu_job)
        self.assertNotIn("pr_ratchet", emu_job)
        self.assertNotIn("ANDROID_PERF_MODE", emu_job)
        self.assertNotIn("android-perf-baseline-v2-", emu_job)
        self.assertIn('ANDROID_PERF_RUNS="5"', emu_job)
        self.assertNotIn("ANDROID_COLD_START_HARD_FAIL_MS", emu_job)
        self.assertIn('ANDROID_COLOREDBOX_FLOOR_APK="${ci_dir}/coloredbox-floor-x86_64-release.apk"', emu_job)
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
        self.assertNotIn("main_best_delta_ms", docs_text)
        self.assertNotIn("android-perf-baseline-v2-", docs_text)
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
        plan_job = ci_text.split("  plan:\n", 1)[1].split("  repo-guards:\n", 1)[0]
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
        plan_job = ci_text.split("  plan:\n", 1)[1].split("  repo-guards:\n", 1)[0]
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

        guard_job = ci_text.split("  repo-guards:\n", 1)[1].split("  dart-lint:\n", 1)[0]
        self.assertIn("cargo build --locked --release -p bistre-tool", guard_job)
        self.assertIn("cargo test --locked --release -p bistre-tool", guard_job)
        self.assertNotIn("cargo test --locked -p bistre-tool", guard_job)

    def test_plan_single_pr_packaging_and_lockfiles(self) -> None:
        pkg_file = "packaging/linux/dev.bistre.bistre_app.metainfo.xml"
        self.assertEqual(
            ci_planner.plan_single_pr([pkg_file], NO_FLAGS)["selected_jobs"],
            ["repo-guards", "flutter-desktop-linux"],
        )
        main_pkg = ci_planner.plan_single_pr([pkg_file], NO_FLAGS, is_main_commit=True)
        self.assertEqual(
            main_pkg["selected_jobs"],
            [
                "repo-guards",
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
            ["repo-guards"],
        )
        self.assertEqual(
            ci_planner.plan_single_pr(["docs/CI_AND_RELEASE.md"], NO_FLAGS)["selected_jobs"],
            ["repo-guards", "workflow-security"],
        )

        for test_script in (
            ".github/scripts/_ci_test_helpers.py",
            ".github/scripts/test_ci_planner.py",
            ".github/scripts/test_workflows.py",
            ".github/scripts/test_android_emulator_perf.py",
            ".github/scripts/test_repo_configs.py",
        ):
            test_plan = ci_planner.plan_single_pr([test_script], NO_FLAGS)
            self.assertEqual(test_plan["selected_jobs"], ["repo-guards", "workflow-security"])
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

    def test_plan_single_pr_tools_routing_splits_python_and_bistre_lints(self) -> None:
        for py_path in (
            "tools/assemble_demo_mp4.py",
            "tools/_demo_mp4_captions.py",
            "tools/_demo_mp4_audit.py",
            "tools/test_assemble_demo_mp4.py",
            "tools/subset_fonts.py",
        ):
            plan = ci_planner.plan_single_pr([py_path], NO_FLAGS)
            outputs = ci_planner.format_outputs(plan)
            self.assertEqual(
                plan["selected_jobs"],
                ["repo-guards", "workflow-security"],
                f"Expected repo-guards + workflow-security for {py_path}",
            )
            self.assertFalse(plan["dart_guard"], f"Expected dart_guard=False for {py_path}")
            self.assertNotIn("flutter-test-linux", plan["selected_jobs"])
            self.assertEqual(outputs["security"], "true")
            self.assertEqual(outputs["dart_guard"], "false")
            self.assertEqual(outputs["flutter"], "false")

        lints_plan = ci_planner.plan_single_pr(["tools/bistre_lints/lib/main.dart"], NO_FLAGS)
        lints_outputs = ci_planner.format_outputs(lints_plan)
        self.assertEqual(
            lints_plan["selected_jobs"],
            ["repo-guards", "flutter-test-linux"],
        )
        self.assertTrue(lints_plan["dart_guard"])
        self.assertEqual(lints_outputs["dart_guard"], "true")
        self.assertEqual(lints_outputs["flutter"], "true")

        tool_crate_plan = ci_planner.plan_single_pr(["tools/bistre-tool/src/main.rs"], NO_FLAGS)
        self.assertEqual(tool_crate_plan["selected_jobs"], ["repo-guards", "rust-linux"])
        self.assertFalse(tool_crate_plan["dart_guard"])

        fallback_plan = ci_planner.plan_single_pr(["tools/custom_helper.sh"], NO_FLAGS)
        self.assertEqual(
            fallback_plan["selected_jobs"],
            ["repo-guards", "workflow-security", "flutter-test-linux"],
        )
        self.assertTrue(fallback_plan["dart_guard"])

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
            self.assertEqual(plan["selected_jobs"], ["repo-guards", "workflow-security"])
            self.assertFalse(plan["dart_guard"])
            self.assertFalse(plan["rust_full_workspace"])

        gradle_script = ".github/scripts/gradle-maven-mirror.init.gradle.kts"
        gradle_pr_plan = ci_planner.plan_single_pr(
            [gradle_script], NO_FLAGS, is_main_commit=False
        )
        self.assertEqual(
            gradle_pr_plan["selected_jobs"],
            ["repo-guards", "workflow-security", "android-arm64-16kb"],
        )
        self.assertFalse(gradle_pr_plan["dart_guard"])
        self.assertFalse(gradle_pr_plan["rust_full_workspace"])

        gradle_main_plan = ci_planner.plan_single_pr(
            [gradle_script], NO_FLAGS, is_main_commit=True
        )
        self.assertEqual(
            gradle_main_plan["selected_jobs"],
            [
                "repo-guards",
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

        # Editing only flutter-desktop in ci.yml stays scoped to desktop jobs.
        desktop_edit = base_workflow.replace("echo desktop-flags", "echo desktop-flags-v2")
        pr_plan, pr_out = run_case(desktop_edit, is_main_commit=False)
        self.assertEqual(pr_out["android"], "false")
        self.assertEqual(pr_out["android_perf"], "false")
        self.assertEqual(
            pr_plan["selected_jobs"],
            ["repo-guards", "workflow-security", "flutter-desktop-linux", "flutter-desktop-windows"],
        )

        main_plan, main_out = run_case(desktop_edit, is_main_commit=True)
        self.assertEqual(main_out["android"], "false")
        self.assertEqual(main_out["android_perf"], "false")
        self.assertEqual(
            main_plan["selected_jobs"],
            ["repo-guards", "workflow-security", "flutter-desktop-linux", "flutter-desktop-windows"],
        )

        # Deletion-only hunk inside flutter-desktop stays scoped.
        desktop_delete = base_workflow.replace("      - run: echo desktop-flags\n", "")
        del_plan, del_out = run_case(desktop_delete, is_main_commit=True)
        self.assertEqual(del_out["android"], "false")
        self.assertEqual(del_out["android_perf"], "false")
        self.assertEqual(
            del_plan["selected_jobs"],
            ["repo-guards", "workflow-security", "flutter-desktop-linux", "flutter-desktop-windows"],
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
            "[workspace.package]\n"
            'version = "2.8.0"\n'
            'edition = "2024"\n'
            'rust-version = "1.100"\n'
            'license = "MIT"\n\n'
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
            'version = "1.0.0"\n'
            'source = "registry+https://github.com/rust-lang/crates.io-index"\n\n'
            "[[package]]\n"
            'name = "tool-only-dep"\n'
            'version = "1.0.0"\n'
            'source = "registry+https://github.com/rust-lang/crates.io-index"\n\n'
            "[[package]]\n"
            'name = "serde"\n'
            'version = "1.0.0"\n'
            'source = "registry+https://github.com/rust-lang/crates.io-index"\n'
        )

        def run_cargo_diff(
            updates: dict[str, str],
            *,
            base_overrides: dict[str, str] | None = None,
            is_main_commit: bool = False,
        ) -> tuple[dict, dict]:
            with tempfile.TemporaryDirectory() as td:
                repo = pathlib.Path(td)

                def git(*args: str) -> str:
                    return subprocess.check_output(
                        ["git", *args], cwd=repo, text=True, stderr=subprocess.DEVNULL
                    ).strip()

                git("init")
                base_files = {
                    "Cargo.toml": base_cargo_toml,
                    "Cargo.lock": base_cargo_lock,
                    **(base_overrides or {}),
                }
                for rel_path, content in base_files.items():
                    (repo / rel_path).write_text(content, encoding="utf-8")
                git("add", ".")
                git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-m", "base")
                base_sha = git("rev-parse", "HEAD")

                changed_paths = sorted(updates.keys())
                for rel_path, content in updates.items():
                    (repo / rel_path).write_text(content, encoding="utf-8")
                git("add", ".")
                git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-m", "head")
                head_sha = git("rev-parse", "HEAD")

                flags = ci_planner.inspect_git_diff_flags(
                    base_sha,
                    head_sha,
                    changed_paths,
                    repo_root=repo,
                    is_main_commit=is_main_commit,
                )
                plan = ci_planner.plan_single_pr(
                    changed_paths, flags, is_main_commit=is_main_commit
                )
                return plan, ci_planner.format_outputs(plan)

        # Desktop-only and workspace-version Cargo.toml edits skip android_perf on PR and main.
        for toml_mut in (
            base_cargo_toml.replace('[workspace.package]\nversion = "2.8.0"', '[workspace.package]\nversion = "2.9.0"'),
            base_cargo_toml.replace('[workspace.package]\nversion = "2.8.0"', '[workspace.package]\nversion = "2.9.0" # release'),
            base_cargo_toml.replace('[profile.release-daemon]\nopt-level = "z"', '[profile.release-daemon]\nopt-level = "s"'),
            base_cargo_toml.replace("[profile.dev.package.bistre-tool]\nopt-level = 2", "[profile.dev.package.bistre-tool]\nopt-level = 3"),
            base_cargo_toml.replace('windows-sys = { version = "0.61", features = ["Win32_Foundation"] }', 'windows-sys = { version = "0.62", features = ["Win32_Foundation"] }'),
        ):
            for is_main in (False, True):
                plan, out = run_cargo_diff({"Cargo.toml": toml_mut}, is_main_commit=is_main)
                self.assertFalse(plan["android_perf"])
                self.assertEqual(out["android_perf"], "false")

        # Shared, Android-impacting, non-version workspace metadata, or mixed Cargo.toml edits enable android_perf.
        for toml_mut in (
            base_cargo_toml.replace('edition = "2024"', 'edition = "2027"'),
            base_cargo_toml.replace('rust-version = "1.100"', 'rust-version = "1.101"'),
            base_cargo_toml.replace('license = "MIT"', 'license = "Apache-2.0"'),
            base_cargo_toml.replace('version = "2.8.0"', 'version = """\n2.9.0\n"""'),
            base_cargo_toml.replace('serde = "1.0"', 'serde = "1.1"'),
            base_cargo_toml.replace("[profile.release]\nopt-level = 3", "[profile.release]\nopt-level = 2"),
            base_cargo_toml.replace('version = "2.8.0"', 'version = "2.9.0"').replace('serde = "1.0"', 'serde = "1.1"'),
        ):
            plan, out = run_cargo_diff({"Cargo.toml": toml_mut}, is_main_commit=False)
            self.assertTrue(plan["android_perf"])
            self.assertEqual(out["android_perf"], "true")

        # Desktop-only and workspace-member version Cargo.lock edits skip android_perf on PR and main.
        bumped_workspace_lock = base_cargo_lock.replace('version = "2.8.0"', 'version = "2.9.0"')
        for lock_mut in (
            base_cargo_lock.replace('name = "bistre-core"\nversion = "2.8.0"', 'name = "bistre-core"\nversion = "2.9.0"'),
            base_cargo_lock.replace('name = "bistre-ffi"\nversion = "2.8.0"', 'name = "bistre-ffi"\nversion = "2.9.0"'),
            base_cargo_lock.replace('name = "bistre-daemon"\nversion = "2.8.0"', 'name = "bistre-daemon"\nversion = "2.8.1"'),
            base_cargo_lock.replace('name = "bistre-tool"\nversion = "2.8.0"', 'name = "bistre-tool"\nversion = "2.8.1"'),
            base_cargo_lock.replace('name = "daemon-only-dep"\nversion = "1.0.0"', 'name = "daemon-only-dep"\nversion = "1.0.1"'),
            bumped_workspace_lock,
        ):
            for is_main in (False, True):
                plan, out = run_cargo_diff({"Cargo.lock": lock_mut}, is_main_commit=is_main)
                self.assertFalse(plan["android_perf"])
                self.assertEqual(out["android_perf"], "false")

        # Combined workspace release-prep commits skip android_perf on both PR and main.
        bumped_cargo_toml = base_cargo_toml.replace('version = "2.8.0"', 'version = "2.9.0"')
        for is_main in (False, True):
            plan, out = run_cargo_diff(
                {"Cargo.toml": bumped_cargo_toml, "Cargo.lock": bumped_workspace_lock},
                is_main_commit=is_main,
            )
            self.assertFalse(plan["android_perf"])
            self.assertEqual(out["android_perf"], "false")

        # Android/FFI dependency edits, third-party version bumps, and non-replacement hunks enable android_perf.
        for lock_mut in (
            base_cargo_lock.replace(
                'name = "bistre-ffi"\nversion = "2.8.0"\ndependencies = ["bistre-core"]',
                'name = "bistre-ffi"\nversion = "2.8.0"\ndependencies = ["bistre-core", "serde"]',
            ),
            base_cargo_lock.replace('name = "serde"\nversion = "1.0.0"', 'name = "serde"\nversion = "1.0.1"'),
            base_cargo_lock.replace('name = "bistre-ffi"\nversion = "2.8.0"\n', 'name = "bistre-ffi"\n'),
        ):
            plan, out = run_cargo_diff({"Cargo.lock": lock_mut}, is_main_commit=False)
            self.assertTrue(plan["android_perf"])
            self.assertEqual(out["android_perf"], "true")

        # A workspace-named package with a source field fails closed to android_perf=True.
        sourced_ffi_base = base_cargo_lock.replace(
            'name = "bistre-ffi"\nversion = "2.8.0"',
            'name = "bistre-ffi"\nversion = "2.8.0"\nsource = "registry+https://github.com/rust-lang/crates.io-index"',
        )
        sourced_ffi_head = sourced_ffi_base.replace(
            'name = "bistre-ffi"\nversion = "2.8.0"',
            'name = "bistre-ffi"\nversion = "2.9.0"',
        )
        plan, out = run_cargo_diff(
            {"Cargo.lock": sourced_ffi_head},
            base_overrides={"Cargo.lock": sourced_ffi_base},
            is_main_commit=False,
        )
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

    def test_ffi_roundtrip_only_workflow_edit_populates_rust_os_matrix(self) -> None:
        flags = {**NO_FLAGS, "ci_workflow_jobs": ["ffi-roundtrip"]}
        pr_plan = ci_planner.plan_single_pr([".github/workflows/ci.yml"], flags, is_main_commit=False)
        pr_out = ci_planner.format_outputs(pr_plan)
        self.assertEqual(pr_out["ffi_roundtrip"], "true")
        self.assertEqual(pr_out["rust_linux"], "false")
        self.assertEqual(pr_out["rust_windows"], "false")
        self.assertEqual(pr_out["rust_test"], "false")
        self.assertEqual(json.loads(pr_out["rust_test_matrix"]), [])
        self.assertEqual(
            json.loads(pr_out["rust_os_matrix"]),
            [{"os": "ubuntu-24.04", "label": "Linux"}],
        )

        # Normal FFI PR still selects rust-linux and keeps rust_os_matrix scoped to Linux.
        ffi_pr_plan = ci_planner.plan_single_pr(["crates/bistre-ffi/src/lib.rs"], NO_FLAGS, is_main_commit=False)
        ffi_pr_out = ci_planner.format_outputs(ffi_pr_plan)
        self.assertEqual(ffi_pr_out["ffi_roundtrip"], "true")
        self.assertEqual(
            json.loads(ffi_pr_out["rust_os_matrix"]),
            [{"os": "ubuntu-24.04", "label": "Linux"}],
        )

        # Unrelated docs/workflow edits without rust or ffi-roundtrip keep rust_os_matrix empty.
        doc_plan = ci_planner.plan_single_pr(["docs/CI_AND_RELEASE.md"], NO_FLAGS, is_main_commit=False)
        self.assertEqual(json.loads(ci_planner.format_outputs(doc_plan)["rust_os_matrix"]), [])

    def test_plan_single_pr_code_tree_txt_files_do_not_bypass_ci(self) -> None:
        baseline_plan = ci_planner.plan_single_pr(
            ["apps/bistre_app/android/app/src/main/baseline-prof.txt"], NO_FLAGS
        )
        self.assertEqual(
            baseline_plan["selected_jobs"],
            ["repo-guards", "android-arm64-16kb"],
        )
        self.assertTrue(baseline_plan["android_perf"])
        self.assertEqual(ci_planner.format_outputs(baseline_plan)["android_perf"], "true")

        for linux_cmake in (
            "apps/bistre_app/linux/runner/CMakeLists.txt",
            "apps/bistre_app/linux/flutter/CMakeLists.txt",
        ):
            linux_plan = ci_planner.plan_single_pr([linux_cmake], NO_FLAGS)
            self.assertEqual(
                linux_plan["selected_jobs"],
                ["repo-guards", "flutter-desktop-linux"],
                f"Expected repo-guards + flutter-desktop-linux for {linux_cmake}",
            )

        windows_plan = ci_planner.plan_single_pr(
            ["apps/bistre_app/windows/flutter/CMakeLists.txt"], NO_FLAGS
        )
        self.assertEqual(
            windows_plan["selected_jobs"],
            ["repo-guards", "flutter-desktop-windows"],
        )

        fonts_plan = ci_planner.plan_single_pr(
            ["apps/bistre_app/assets/fonts/sha256sums.txt"], NO_FLAGS
        )
        self.assertEqual(
            fonts_plan["selected_jobs"],
            ["repo-guards", "flutter-test-linux"],
        )

    def test_plan_single_pr_guarded_docs_match_bistre_tool_collect_doc_files(self) -> None:
        for guarded_doc in (
            "SOUL.md",
            "SECURITY.md",
            "THIRD_PARTY_NOTICES.md",
            ".agents/skills/plan/SKILL.md",
        ):
            plan = ci_planner.plan_single_pr([guarded_doc], NO_FLAGS)
            self.assertEqual(
                plan["selected_jobs"],
                ["repo-guards"],
                f"Expected repo-guards for {guarded_doc}",
            )

        self.assertEqual(
            ci_planner.plan_single_pr(["docs/NOTES.md"], NO_FLAGS)["selected_jobs"],
            [],
        )

    def test_plan_single_pr_main_android_dart_triggers_android_perf(self) -> None:
        pr_plan = ci_planner.plan_single_pr(["apps/bistre_app/lib/main_android.dart"], NO_FLAGS)
        self.assertTrue(pr_plan["android_perf"])
        self.assertEqual(ci_planner.format_outputs(pr_plan)["android_perf"], "true")

        main_plan = ci_planner.plan_single_pr(
            ["apps/bistre_app/lib/main_android.dart"], NO_FLAGS, is_main_commit=True
        )
        self.assertTrue(main_plan["android_perf"])
        self.assertEqual(ci_planner.format_outputs(main_plan)["android_perf"], "true")


if __name__ == "__main__":
    unittest.main()
