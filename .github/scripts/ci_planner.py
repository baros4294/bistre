#!/usr/bin/env python3
"""Bistre CI/CD Selective Trigger Planner.

Computes per-OS selective CI job matrices (`rust_linux`, `rust_windows`,
`desktop_linux`, `desktop_windows`, `ffi_roundtrip`, `flutter`, `android`,
`packaging`, `security`) from transitive workspace crate dependencies
and changed paths.
Dependencies: Python standard library and sibling `_ci_planner_*` modules.
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
from typing import Any, Dict, List, NamedTuple, Set

from _ci_planner_cargo import (
    ANDROID_PERF_CARGO_CRATES,
    ANDROID_ROOT_CRATE,
    ANDROID_ROOT_FEATURES,
    DEFAULT_RUST_CRATES,
    _WorkspaceDepEdge,
    _cfg_matches_android,
    _resolve_android_and_desktop_crates,
    _resolve_android_workspace_deps,
    build_reverse_crate_graph,
    discover_workspace_crates,
    transitive_reverse_crates,
)
from _ci_planner_diff import (
    CI_WORKFLOW_GLOBAL_JOBS,
    CI_WORKFLOW_PATH,
    inspect_cargo_android_perf_diff,
    inspect_ci_workflow_diff,
    inspect_git_diff_flags,
    parse_ci_workflow_job_spans,
)

__all__ = [
    "ALL_JOBS",
    "ANDROID_KOTLIN_SERVICE_FILES",
    "ANDROID_PERF_CARGO_CRATES",
    "ANDROID_PERF_TRIGGER_FILES",
    "ANDROID_PERF_TRIGGER_PREFIXES",
    "ANDROID_ROOT_CRATE",
    "ANDROID_ROOT_FEATURES",
    "CALLGRIND_TRIGGER_FILES",
    "CALLGRIND_TRIGGER_PREFIXES",
    "CI_WORKFLOW_GLOBAL_JOBS",
    "CI_WORKFLOW_JOB_MAP",
    "CI_WORKFLOW_PATH",
    "DEFAULT_RUST_CRATES",
    "DESKTOP_SHARED_TRIGGER_PREFIXES",
    "GITHUB_SCRIPT_JOBS",
    "MAIN_FULL_TRIGGER_FILES",
    "PR_EXCLUDED_JOBS",
    "WORKFLOW_SECURITY_TRIGGER_FILES",
    "_CiWorkflowJobRule",
    "_WorkspaceDepEdge",
    "_cfg_matches_android",
    "_resolve_android_and_desktop_crates",
    "_resolve_android_workspace_deps",
    "build_reverse_crate_graph",
    "discover_workspace_crates",
    "format_outputs",
    "inspect_cargo_android_perf_diff",
    "inspect_ci_workflow_diff",
    "inspect_git_diff_flags",
    "is_guarded_doc",
    "is_non_guarded_doc",
    "is_pr_scoped_dispatch",
    "is_windows_rust_file",
    "main",
    "parse_ci_workflow_job_spans",
    "plan_single_pr",
    "should_plan_selectively",
    "transitive_reverse_crates",
]

ANDROID_KOTLIN_SERVICE_FILES: Set[str] = {
    "apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/BistreAgentService.kt",
    "apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/AgentRecoveryJobService.kt",
    "apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/MainActivity.kt",
    "apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/AndroidHostContract.kt",
    "apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/AndroidHostChannelRouter.kt",
    "apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/AndroidFilePickerHost.kt",
    "apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/AndroidStartupCoordinator.kt",
    "apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/AndroidPowerBridge.kt",
    "apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/TermuxBridge.kt",
}

CALLGRIND_TRIGGER_PREFIXES = (
    "crates/bistre-core/",
    "crates/bistre-storage/",
    "crates/bistre-protocol/",
)

CALLGRIND_TRIGGER_FILES: Set[str] = {
    ".guard/callgrind_baseline.json",
}

ANDROID_PERF_TRIGGER_PREFIXES = (
    "android/",
    "apps/bistre_app/android/",
    "crates/bistre-ffi/",
    "apps/bistre_app/lib/app/",
    "apps/bistre_app/lib/bridge/",
)

DESKTOP_SHARED_TRIGGER_PREFIXES = (
    "crates/bistre-ffi/",
    "crates/bistre-daemon/",
    "crates/bistre-ipc-client/",
    "crates/bistre-core/",
    "crates/bistre-crypto/",
    "crates/bistre-storage/",
    "crates/bistre-protocol/",
    "apps/bistre_app/lib/",
)

ANDROID_PERF_TRIGGER_FILES: Set[str] = {
    "apps/bistre_app/lib/main.dart",
    "apps/bistre_app/lib/main_android.dart",
    "apps/bistre_app/lib/platform/android_host_contract.dart",
    "rust-toolchain.toml",
    ".github/scripts/build-android-ffi.sh",
    ".github/scripts/run-android-emulator-perf.sh",
    ".github/scripts/android_meminfo_parser.py",
}


class _CiWorkflowJobRule(NamedTuple):
    jobs: tuple[str, ...] = ()
    direct_android: bool = False
    direct_windows_rust: bool = False
    android_perf: bool = False
    android_clippy: bool = False
    dart_guard: bool = False
    rust_full_workspace: bool = False
    rust_callgrind: bool = False


CI_WORKFLOW_JOB_MAP: Dict[str, _CiWorkflowJobRule] = {
    "repo-guards": _CiWorkflowJobRule(jobs=("repo-guards",)),
    "dart-lint": _CiWorkflowJobRule(dart_guard=True),
    "workflow-security": _CiWorkflowJobRule(jobs=("workflow-security",)),
    "rust-lint-linux": _CiWorkflowJobRule(jobs=("rust-linux",), rust_full_workspace=True),
    "rust-lint-windows-cross": _CiWorkflowJobRule(jobs=("rust-linux",), rust_full_workspace=True),
    "rust-lint-android": _CiWorkflowJobRule(android_clippy=True),
    "rust-lint-windows": _CiWorkflowJobRule(
        jobs=("rust-windows",),
        direct_windows_rust=True,
        rust_full_workspace=True,
    ),
    "rust-test": _CiWorkflowJobRule(
        jobs=("rust-linux", "rust-windows"),
        rust_full_workspace=True,
    ),
    "ffi-roundtrip": _CiWorkflowJobRule(jobs=("ffi-roundtrip",)),
    "build-ffi-debug": _CiWorkflowJobRule(jobs=("flutter-test-linux",), dart_guard=True),
    "flutter-test": _CiWorkflowJobRule(jobs=("flutter-test-linux",), dart_guard=True),
    "flutter-goldens": _CiWorkflowJobRule(jobs=("flutter-test-linux",), dart_guard=True),
    "flutter-desktop": _CiWorkflowJobRule(
        jobs=("flutter-desktop-linux", "flutter-desktop-windows"),
    ),
    "android-apk-verify": _CiWorkflowJobRule(
        jobs=("android-arm64-16kb",),
        direct_android=True,
        android_perf=True,
    ),
    "android-emulator-perf": _CiWorkflowJobRule(
        jobs=("android-arm64-16kb",),
        direct_android=True,
        android_perf=True,
    ),
    "packaging-validate": _CiWorkflowJobRule(jobs=("packaging-validate",)),
    "warm-release-linux-cache": _CiWorkflowJobRule(jobs=("flutter-desktop-linux",)),
    "rust-bench-stress": _CiWorkflowJobRule(
        jobs=("rust-linux",),
        rust_full_workspace=True,
        rust_callgrind=True,
    ),
    "prune-caches": _CiWorkflowJobRule(),
    "trigger-release-tag": _CiWorkflowJobRule(),
    "trigger-automerge": _CiWorkflowJobRule(),
}

WORKFLOW_SECURITY_TRIGGER_FILES: Set[str] = {
    "tools/bistre-tool/src/size_check.rs",
    "docs/CI_AND_RELEASE.md",
    "crates/bistre-core/src/ota/updater.rs",
    "apps/bistre_app/android/app/src/main/startup-prof.txt",
    "apps/bistre_app/android/app/src/main/AndroidManifest.xml",
    "apps/bistre_app/android/app/proguard-rules.pro",
    "apps/bistre_app/dart_test.yaml",
    "justfile",
    "apps/bistre_app/windows/CMakeLists.txt",
    "apps/bistre_app/windows/runner/CMakeLists.txt",
    "apps/bistre_app/linux/CMakeLists.txt",
    "apps/bistre_app/test/platform/host_action_l10n_suite.dart",
    "crates/bistre-daemon/build.rs",
    "crates/bistre-ffi/build.rs",
    "crates/bistre-ffi/build_linker.rs",
    ".config/nextest.toml",
    "crates/bistre-core/Cargo.toml",
}

ALL_JOBS: List[str] = [
    "repo-guards",
    "workflow-security",
    "packaging-validate",
    "rust-linux",
    "rust-windows",
    "ffi-roundtrip",
    "flutter-test-linux",
    "flutter-desktop-linux",
    "flutter-desktop-windows",
    "android-arm64-16kb",
]

PR_EXCLUDED_JOBS: Set[str] = {
    "packaging-validate",
    "rust-windows",
    "android-arm64-16kb",
}

GITHUB_SCRIPT_JOBS: Dict[str, Set[str]] = {
    ".github/scripts/_ci_planner_cargo.py": set(ALL_JOBS),
    ".github/scripts/_ci_planner_diff.py": set(ALL_JOBS),
    ".github/scripts/provision-android-sdk.sh": {
        "android-arm64-16kb",
        "repo-guards",
        "workflow-security",
    },
    ".github/scripts/build-android-ffi.sh": {
        "android-arm64-16kb",
        "repo-guards",
        "workflow-security",
    },
    ".github/scripts/run-android-emulator-perf.sh": {
        "android-arm64-16kb",
        "repo-guards",
        "workflow-security",
    },
    ".github/scripts/android_meminfo_parser.py": {
        "android-arm64-16kb",
        "repo-guards",
        "workflow-security",
    },
    ".github/scripts/gradle-maven-mirror.init.gradle.kts": {
        "android-arm64-16kb",
        "repo-guards",
        "workflow-security",
    },
    ".github/scripts/ensure-windows-unzip.sh": {
        "rust-windows",
        "flutter-desktop-windows",
        "repo-guards",
        "workflow-security",
    },
    ".github/scripts/install-rust.sh": {
        "rust-linux",
        "rust-windows",
        "ffi-roundtrip",
        "flutter-desktop-linux",
        "flutter-desktop-windows",
        "android-arm64-16kb",
        "repo-guards",
        "workflow-security",
    },
    ".github/scripts/with-download-retry.sh": set(ALL_JOBS),
    ".github/scripts/install-actionlint.sh": {
        "repo-guards",
        "workflow-security",
    },
    ".github/scripts/_ci_test_helpers.py": {
        "repo-guards",
        "workflow-security",
    },
    ".github/scripts/test_ci_planner.py": {
        "repo-guards",
        "workflow-security",
    },
    ".github/scripts/test_workflows.py": {
        "repo-guards",
        "workflow-security",
    },
    ".github/scripts/test_android_emulator_perf.py": {
        "repo-guards",
        "workflow-security",
    },
    ".github/scripts/test_repo_configs.py": {
        "repo-guards",
        "workflow-security",
    },
    ".github/scripts/prune_caches.py": {
        "repo-guards",
        "workflow-security",
    },
    ".github/scripts/test_prune_caches.py": {
        "repo-guards",
        "workflow-security",
    },
}

MAIN_FULL_TRIGGER_FILES: Set[str] = {
    "Cargo.toml",
    "Cargo.lock",
    "pubspec.yaml",
    "pubspec.lock",
}


def is_windows_rust_file(path: str) -> bool:
    if not (path.startswith("crates/") and path.endswith(".rs")):
        return False
    if "/windows/" in path:
        return True
    name = pathlib.PurePosixPath(path).name.lower()
    if path.startswith("crates/bistre-core/src/platform/audio/"):
        is_linux_only = (
            "/linux/" in path.lower()
            or "_linux" in name
            or name.startswith("linux_")
            or name == "linux.rs"
        )
        return not is_linux_only
    return (
        "_windows" in name
        or name.startswith("windows_")
        or name == "windows.rs"
        or "winhttp" in name
        or "win32" in name
    )


def is_guarded_doc(path: str) -> bool:
    return path in (
        "README.md",
        "AGENTS.md",
        "SOUL.md",
        "CONTRIBUTING.md",
        "SECURITY.md",
        "THIRD_PARTY_NOTICES.md",
        "docs/ARCHITECTURE.md",
        "docs/PROVIDERS_AND_AGENT.md",
        "docs/UI_DESIGN.md",
        "docs/CI_AND_RELEASE.md",
    ) or (path.startswith(".agents/skills/") and path.endswith("/SKILL.md"))


def is_non_guarded_doc(path: str) -> bool:
    is_txt_doc = path.endswith(".txt") and not path.startswith(
        ("apps/", "crates/", "packaging/", "tools/")
    )
    return (
        (
            path.endswith(".md")
            or is_txt_doc
            or path in ("LICENSE", "NOTICE", "AUTHORS")
        )
        and not is_guarded_doc(path)
        and path not in WORKFLOW_SECURITY_TRIGGER_FILES
        and not path.startswith((".github/", ".config/"))
    )


def plan_single_pr(
    files: List[str],
    flags: Dict[str, Any],
    rust_crates: Dict[str, Dict[str, Any]] | None = None,
    *,
    is_main_commit: bool = False,
) -> Dict[str, Any]:
    crates_graph = rust_crates if rust_crates is not None else DEFAULT_RUST_CRATES

    if is_main_commit and any(f in MAIN_FULL_TRIGGER_FILES for f in files):
        cargo_android_perf = bool(flags.get("cargo_affects_android_perf", True))
        main_android_perf = (
            any(f in ("pubspec.yaml", "pubspec.lock") for f in files)
            or bool(flags.get("touches_ffi_abi", False))
            or any(
                f.startswith(ANDROID_PERF_TRIGGER_PREFIXES)
                or f in ANDROID_PERF_TRIGGER_FILES
                or f.startswith(".cargo/")
                for f in files
            )
            or (any(f in ("Cargo.toml", "Cargo.lock") for f in files) and cargo_android_perf)
        )
        if CI_WORKFLOW_PATH in files:
            scoped_jobs = flags.get("ci_workflow_jobs")
            if not scoped_jobs or any(
                job not in CI_WORKFLOW_JOB_MAP or CI_WORKFLOW_JOB_MAP[job].android_perf
                for job in scoped_jobs
            ):
                main_android_perf = True
        return {
            "selected_jobs": list(ALL_JOBS),
            "impacted_crates": sorted(crates_graph.keys()),
            "dart_guard": True,
            "rust_full_workspace": True,
            "rust_callgrind": True,
            "android_clippy": True,
            "android_perf": main_android_perf,
        }

    if files and all(is_non_guarded_doc(f) for f in files):
        return {
            "selected_jobs": [],
            "impacted_crates": [],
            "dart_guard": False,
            "rust_full_workspace": False,
            "rust_callgrind": False,
            "android_clippy": False,
            "android_perf": False,
        }

    rev = build_reverse_crate_graph(crates_graph)
    android_rev = build_reverse_crate_graph(crates_graph, dep_key="android_workspace_deps")

    crate_dir_map = sorted(
        (
            (f"{cinfo.get('rel_dir', f'crates/{cname}').rstrip('/')}/", cname)
            for cname, cinfo in crates_graph.items()
            if cinfo.get("rel_dir", f"crates/{cname}").rstrip("/") not in ("", ".")
        ),
        key=lambda item: len(item[0]),
        reverse=True,
    )
    directly_touched_crates: Set[str] = set()
    for f in files:
        for prefix, cname in crate_dir_map:
            if f.startswith(prefix):
                directly_touched_crates.add(cname)
                break
    impacted_crates = transitive_reverse_crates(directly_touched_crates, rev)
    android_impacted_crates = transitive_reverse_crates(directly_touched_crates, android_rev)

    has_github = False
    has_workflow_security = False
    has_packaging = False
    has_supply_chain = flags["touches_lockfile"]
    has_rust_linux = False
    has_rust_windows = False
    has_flutter_ui = False
    has_desktop_linux = False
    has_desktop_windows = False
    has_android = False
    has_direct_android_edit = False
    has_direct_windows_rust_edit = False
    has_guard_lint = False
    has_dart_guard = False
    has_rust_full_workspace = flags["touches_lockfile"]
    has_rust_callgrind = False
    has_android_clippy = bool(
        android_impacted_crates & {"bistre-crypto", "bistre-core", "bistre-ffi"}
    )
    has_android_perf = False
    has_ffi_boundary = flags["touches_ffi_abi"]
    extra_jobs: Set[str] = set()

    for f in files:
        if is_guarded_doc(f):
            has_guard_lint = True
        if (
            f in WORKFLOW_SECURITY_TRIGGER_FILES
            or f.endswith("/Cargo.toml")
            or (f.startswith("apps/bistre_app/linux/runner/") and f.endswith((".cc", ".h")))
        ):
            has_workflow_security = True
            has_guard_lint = True
        if f.startswith(".github/"):
            has_github = True
            has_guard_lint = True
            if f == CI_WORKFLOW_PATH:
                scoped_ci_jobs = flags.get("ci_workflow_jobs")
                if (
                    isinstance(scoped_ci_jobs, list)
                    and scoped_ci_jobs
                    and all(job in CI_WORKFLOW_JOB_MAP for job in scoped_ci_jobs)
                ):
                    extra_jobs.update(("repo-guards", "workflow-security"))
                    for job_key in scoped_ci_jobs:
                        rule = CI_WORKFLOW_JOB_MAP[job_key]
                        extra_jobs.update(rule.jobs)
                        if rule.direct_android:
                            has_direct_android_edit = True
                        if rule.direct_windows_rust:
                            has_direct_windows_rust_edit = True
                        if rule.android_perf:
                            has_android_perf = True
                        if rule.android_clippy:
                            has_android_clippy = True
                        if rule.dart_guard:
                            has_dart_guard = True
                        if rule.rust_full_workspace:
                            has_rust_full_workspace = True
                        if rule.rust_callgrind:
                            has_rust_callgrind = True
                else:
                    extra_jobs.update(ALL_JOBS)
                    has_direct_android_edit = True
                    has_android_perf = True
                    has_dart_guard = True
                    has_rust_full_workspace = True
                    has_rust_callgrind = True
            elif f.startswith(".github/scripts/"):
                script_jobs = GITHUB_SCRIPT_JOBS.get(f, ALL_JOBS)
                extra_jobs.update(script_jobs)
                if f in (
                    ".github/scripts/gradle-maven-mirror.init.gradle.kts",
                    ".github/scripts/run-android-emulator-perf.sh",
                    ".github/scripts/android_meminfo_parser.py",
                    ".github/scripts/build-android-ffi.sh",
                    ".github/scripts/provision-android-sdk.sh",
                ):
                    has_direct_android_edit = True
                if len(script_jobs) == len(ALL_JOBS):
                    has_dart_guard = True
                    has_rust_full_workspace = True
        if f.startswith(".config/"):
            has_rust_linux = True
            has_rust_windows = True
            has_guard_lint = True
            has_rust_full_workspace = True
        if f.startswith("packaging/"):
            has_packaging = True
            has_guard_lint = True
            if not f.startswith(("packaging/windows/", "packaging/linux/")):
                has_desktop_linux = True
                has_desktop_windows = True
        if (
            f in ("Cargo.toml", "Cargo.lock", "rust-toolchain.toml", "clippy.toml", "deny.toml")
            or f.startswith(".cargo/")
        ):
            has_supply_chain = has_rust_linux = has_rust_windows = True
            has_flutter_ui = has_desktop_linux = has_desktop_windows = True
            has_android = has_guard_lint = True
            has_dart_guard = has_rust_full_workspace = has_rust_callgrind = True
            if f in ("Cargo.toml", "Cargo.lock"):
                extra_jobs.add("ffi-roundtrip")
                if bool(flags.get("cargo_affects_android_perf", True)):
                    has_android_perf = True
            else:
                has_ffi_boundary = True
        if (
            f.startswith(ANDROID_PERF_TRIGGER_PREFIXES)
            or f in ANDROID_PERF_TRIGGER_FILES
            or f.startswith(".cargo/")
        ):
            has_android_perf = True
        if f.startswith(CALLGRIND_TRIGGER_PREFIXES) or f in CALLGRIND_TRIGGER_FILES:
            has_rust_callgrind = True
            has_rust_linux = True
            has_guard_lint = True
        if (
            f.startswith("crates/")
            or f.startswith("apps/bistre_app/lib/bridge/")
            or f == "apps/bistre_app/test/ffi_roundtrip_test.dart"
        ):
            has_rust_linux = True
            has_guard_lint = True
        if is_windows_rust_file(f):
            has_rust_windows = True
            has_direct_windows_rust_edit = True
        if (
            f.startswith("crates/bistre-ffi/")
            or f.startswith("apps/bistre_app/lib/bridge/")
            or f == "apps/bistre_app/test/ffi_roundtrip_test.dart"
        ):
            has_ffi_boundary = True
        if f.startswith("apps/bistre_app/android/"):
            has_android = True
            has_direct_android_edit = True
            has_guard_lint = True
            has_dart_guard = True
            if f in ANDROID_KOTLIN_SERVICE_FILES:
                has_flutter_ui = True
        if f.startswith(DESKTOP_SHARED_TRIGGER_PREFIXES):
            has_desktop_linux = True
            has_desktop_windows = True
        if f.startswith("apps/bistre_app/windows/") or f.startswith("packaging/windows/"):
            has_desktop_windows = True
            has_guard_lint = True
        if f.startswith("apps/bistre_app/linux/") or f.startswith("packaging/linux/"):
            has_desktop_linux = True
            has_guard_lint = True
        if f.startswith("test/goldens/") or "/test/goldens/" in f:
            has_flutter_ui = True
            has_guard_lint = True
            has_dart_guard = True
        if (
            (
                f.startswith("apps/")
                and not f.startswith(
                    (
                        "apps/bistre_app/android/",
                        "apps/bistre_app/windows/",
                        "apps/bistre_app/linux/",
                    )
                )
            )
            or f in ("pubspec.yaml", "pubspec.lock", "analysis_options.yaml")
        ):
            has_guard_lint = True
            has_flutter_ui = True
            has_dart_guard = True
        if f.startswith("tools/") and not f.startswith("tools/bistre-tool/"):
            has_guard_lint = True
            if f.startswith("tools/bistre_lints/"):
                has_flutter_ui = True
                has_dart_guard = True
            elif f.endswith(".py"):
                has_workflow_security = True
            else:
                has_workflow_security = True
                has_flutter_ui = True
                has_dart_guard = True
        if f.endswith(".dart"):
            has_dart_guard = True
        if f.startswith("l10n/") or f == "docs/UI_DESIGN.md" or "/features/" in f:
            has_flutter_ui = True
            has_guard_lint = True
            has_dart_guard = True
        if (
            f == "apps/bistre_app/integration_test/ui_frame_jank_trace_test.dart"
            or f.startswith("apps/bistre_app/test_driver/")
        ):
            has_desktop_linux = True
            if is_main_commit:
                has_desktop_windows = True
            has_dart_guard = True

    if has_ffi_boundary:
        has_guard_lint = has_rust_linux = has_rust_windows = has_flutter_ui = True
        has_desktop_linux = has_desktop_windows = has_android = True
        has_dart_guard = has_android_perf = True

    if directly_touched_crates:
        has_guard_lint = True
        has_rust_linux = True
        if is_main_commit:
            has_rust_windows = True

    if is_main_commit:
        has_desktop_linux = True
        has_desktop_windows = True

    selected_jobs_set: Set[str] = set(extra_jobs)
    if has_guard_lint or has_supply_chain or has_github or has_packaging:
        selected_jobs_set.add("repo-guards")
    if has_github or has_supply_chain or has_workflow_security:
        selected_jobs_set.add("workflow-security")
    if has_packaging:
        selected_jobs_set.add("packaging-validate")
    if has_rust_linux:
        selected_jobs_set.add("rust-linux")
    if has_rust_windows:
        selected_jobs_set.add("rust-windows")
    if has_ffi_boundary:
        selected_jobs_set.add("ffi-roundtrip")
    if has_flutter_ui or has_ffi_boundary:
        selected_jobs_set.add("flutter-test-linux")
        has_dart_guard = True
    if has_desktop_linux:
        selected_jobs_set.add("flutter-desktop-linux")
    if has_desktop_windows:
        selected_jobs_set.add("flutter-desktop-windows")
    if has_android:
        selected_jobs_set.add("android-arm64-16kb")
    if not is_main_commit:
        excluded = set(PR_EXCLUDED_JOBS)
        if has_direct_android_edit:
            excluded.discard("android-arm64-16kb")
        if has_direct_windows_rust_edit:
            excluded.discard("rust-windows")
        selected_jobs_set.difference_update(excluded)
    if not selected_jobs_set and files:
        selected_jobs_set.add("repo-guards")
    selected_jobs: List[str] = [job for job in ALL_JOBS if job in selected_jobs_set]

    rust_selected = "rust-linux" in selected_jobs_set or "rust-windows" in selected_jobs_set
    if rust_selected and not impacted_crates:
        has_rust_full_workspace = True
    if "rust-linux" in selected_jobs_set and has_rust_full_workspace:
        has_android_clippy = True

    return {
        "selected_jobs": selected_jobs,
        "impacted_crates": sorted(impacted_crates),
        "dart_guard": has_dart_guard,
        "rust_full_workspace": has_rust_full_workspace,
        "rust_callgrind": has_rust_callgrind,
        "android_clippy": has_android_clippy,
        "android_perf": has_android_perf,
    }


OS_LABELS: Dict[str, str] = {
    "ubuntu-24.04": "Linux",
    "windows-2025": "Windows",
}


def _os_label(runner_os: str) -> str:
    return OS_LABELS.get(runner_os, runner_os)


def _shard_label(runner_os: str, shard: int, shards: int) -> str:
    os_name = _os_label(runner_os)
    if shards <= 1:
        return os_name
    return f"{os_name} Shard {shard}/{shards}"


def format_outputs(plan: Dict[str, Any]) -> Dict[str, str]:
    jobs = set(plan["selected_jobs"])
    rust_linux = "rust-linux" in jobs
    rust_windows = "rust-windows" in jobs
    ffi_roundtrip = "ffi-roundtrip" in jobs
    desktop_linux = "flutter-desktop-linux" in jobs
    desktop_windows = "flutter-desktop-windows" in jobs
    rust_os_runners = [
        *(["ubuntu-24.04"] if rust_linux else []),
        *(["windows-2025"] if rust_windows else []),
    ]
    if ffi_roundtrip and not rust_os_runners:
        rust_os_runners = ["ubuntu-24.04"]
    rust_os = [{"os": os_name, "label": _os_label(os_name)} for os_name in rust_os_runners]
    rust_test_matrix = [
        *(
            [
                {
                    "os": "ubuntu-24.04",
                    "shard": 1,
                    "shards": 1,
                    "label": _shard_label("ubuntu-24.04", 1, 1),
                }
            ]
            if rust_linux
            else []
        ),
        *(
            [
                {
                    "os": "windows-2025",
                    "shard": shard,
                    "shards": 4,
                    "label": _shard_label("windows-2025", shard, 4),
                }
                for shard in (1, 2, 3, 4)
            ]
            if rust_windows
            else []
        ),
    ]
    desktop_os = [
        {"os": os_name, "label": _os_label(os_name)}
        for os_name in (
            *(["ubuntu-24.04"] if desktop_linux else []),
            *(["windows-2025"] if desktop_windows else []),
        )
    ]
    dart_guard = bool(plan.get("dart_guard", True))
    rust_full_workspace = bool(plan.get("rust_full_workspace", True))
    rust_callgrind = bool(plan.get("rust_callgrind", False))
    android_clippy = bool(plan.get("android_clippy", False))
    android_perf = bool(plan.get("android_perf", "android-arm64-16kb" in jobs))
    impacted = [] if rust_full_workspace else list(plan.get("impacted_crates", []))
    return {
        "security": str("workflow-security" in jobs).lower(),
        "packaging": str("packaging-validate" in jobs).lower(),
        "rust_linux": str(rust_linux).lower(),
        "rust_windows": str(rust_windows).lower(),
        "rust_test": str(bool(rust_test_matrix)).lower(),
        "rust_os_matrix": json.dumps(rust_os, separators=(",", ":")),
        "rust_test_matrix": json.dumps(rust_test_matrix, separators=(",", ":")),
        "ffi_roundtrip": str(ffi_roundtrip).lower(),
        "flutter": str("flutter-test-linux" in jobs).lower(),
        "desktop_linux": str(desktop_linux).lower(),
        "desktop_windows": str(desktop_windows).lower(),
        "desktop_os_matrix": json.dumps(desktop_os, separators=(",", ":")),
        "android": str("android-arm64-16kb" in jobs).lower(),
        "android_clippy": str(android_clippy).lower(),
        "android_perf": str(android_perf).lower(),
        "dart_guard": str(dart_guard).lower(),
        "rust_full_workspace": str(rust_full_workspace).lower(),
        "rust_callgrind": str(rust_callgrind).lower(),
        "impacted_crates": json.dumps(impacted, separators=(",", ":")),
    }


def is_pr_scoped_dispatch(event: str, base_ref: str, pr_number: str) -> bool:
    return (
        event == "workflow_dispatch"
        and base_ref == "main"
        and bool(re.fullmatch(r"[0-9]+", pr_number))
    )


def should_plan_selectively(
    event: str,
    ref: str = "",
    base_ref: str = "",
    pr_number: str = "",
    *,
    full: bool = False,
) -> bool:
    if full:
        return False
    if event == "pull_request":
        return True
    normalized_ref = ref.strip()
    if event == "push":
        return normalized_ref == "refs/heads/main"
    if event == "workflow_dispatch":
        if base_ref or pr_number:
            return is_pr_scoped_dispatch(event, base_ref, pr_number)
        return bool(normalized_ref) and normalized_ref != "refs/heads/main"
    return False


def main() -> int:
    parser = argparse.ArgumentParser(description="Bistre Selective CI Planner")
    parser.add_argument("--event", required=True)
    parser.add_argument("--ref", default="")
    parser.add_argument("--base-ref", default="")
    parser.add_argument("--pr-number", default="")
    parser.add_argument("--base-sha", default="")
    parser.add_argument("--head-sha", default="")
    parser.add_argument("--changed-file", default="")
    parser.add_argument("--full", action="store_true")
    parser.add_argument("--github-output", default=os.environ.get("GITHUB_OUTPUT", ""))
    args = parser.parse_args()

    repo_root = pathlib.Path.cwd()
    rust_crates = discover_workspace_crates(repo_root)

    if (
        not should_plan_selectively(
            args.event,
            args.ref,
            base_ref=args.base_ref,
            pr_number=args.pr_number,
            full=args.full,
        )
        or not args.changed_file
    ):
        plan = {
            "selected_jobs": list(ALL_JOBS),
            "impacted_crates": sorted(rust_crates.keys()),
            "dart_guard": True,
            "rust_full_workspace": True,
            "rust_callgrind": True,
            "android_clippy": True,
            "android_perf": True,
        }
    else:
        files = [
            line.strip()
            for line in pathlib.Path(args.changed_file).read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]
        is_pr_dispatch = is_pr_scoped_dispatch(args.event, args.base_ref, args.pr_number)
        is_main_commit = (
            args.event == "push"
            and args.ref.strip() == "refs/heads/main"
            and not is_pr_dispatch
        )
        flags = inspect_git_diff_flags(
            args.base_sha,
            args.head_sha,
            files,
            repo_root=repo_root,
            rust_crates=rust_crates,
            is_main_commit=is_main_commit,
            ci_workflow_known_jobs=CI_WORKFLOW_JOB_MAP,
        )
        plan = plan_single_pr(
            files,
            flags,
            rust_crates=rust_crates,
            is_main_commit=is_main_commit,
        )

    outputs = format_outputs(plan)
    if args.github_output:
        with open(args.github_output, "a", encoding="utf-8", newline="\n") as fh:
            for k, v in outputs.items():
                fh.write(f"{k}={v}\n")
    print(json.dumps({"plan": plan, "outputs": outputs}, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
