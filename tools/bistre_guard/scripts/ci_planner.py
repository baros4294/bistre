#!/usr/bin/env python3
"""Bistre CI/CD Selective Trigger, Shared-Cache & Adaptive Test-Shard Planner.

Production port of Candidate 378 (selective transitive crate/FFI/platform-cfg
triggering, lockfile-safe cache save policies, and LPT + local-search test sharding).
Dependencies: Python standard library only.
"""

from __future__ import annotations

import argparse
import collections
import json
import os
import pathlib
import re
import subprocess
from typing import Any, Dict, List, Set, Tuple

DEFAULT_RUST_CRATES: Dict[str, Dict[str, Any]] = {
    "bistre-protocol": {"workspace_deps": [], "platform_cfg_files": []},
    "bistre-crypto": {
        "workspace_deps": ["bistre-protocol"],
        "platform_cfg_files": [
            "crates/bistre-crypto/src/lib.rs",
            "crates/bistre-crypto/src/containment.rs",
            "crates/bistre-crypto/src/pipe_identity.rs",
        ],
    },
    "bistre-storage": {
        "workspace_deps": ["bistre-protocol", "bistre-crypto"],
        "platform_cfg_files": [],
    },
    "bistre-core": {
        "workspace_deps": ["bistre-protocol", "bistre-crypto", "bistre-storage"],
        "platform_cfg_files": [
            "crates/bistre-core/src/platform/process_util.rs",
            "crates/bistre-core/src/platform/vault_key.rs",
            "crates/bistre-core/src/ota/ota_install.rs",
            "crates/bistre-core/src/daemon/daemon_launch.rs",
        ],
    },
    "bistre-ffi": {
        "workspace_deps": [
            "bistre-protocol",
            "bistre-crypto",
            "bistre-storage",
            "bistre-core",
        ],
        "platform_cfg_files": ["crates/bistre-ffi/src/lib.rs"],
    },
    "bistre-daemon": {
        "workspace_deps": [
            "bistre-protocol",
            "bistre-crypto",
            "bistre-storage",
            "bistre-core",
        ],
        "platform_cfg_files": [
            "crates/bistre-daemon/src/main.rs",
            "crates/bistre-daemon/src/power_win32.rs",
            "crates/bistre-daemon/src/power_linux.rs",
            "crates/bistre-daemon/src/tray_linux.rs",
        ],
    },
}

ANDROID_KOTLIN_SERVICE_FILES: Set[str] = {
    "apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/BistreAgentService.kt",
    "apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/AgentRecoveryWorker.kt",
    "apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/MainActivity.kt",
    "apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/TermuxBridge.kt",
}

DEFAULT_JOBS_SPEC: Dict[str, Dict[str, Any]] = {
    "guard-and-lint": {"max_shards": 1, "base_setup_s": 25.0, "shard_startup_s": 10.0, "cacheable_build_s": 15.0},
    "workflow-security": {"max_shards": 1, "base_setup_s": 15.0, "shard_startup_s": 8.0, "cacheable_build_s": 10.0},
    "packaging-validate": {"max_shards": 1, "base_setup_s": 10.0, "shard_startup_s": 5.0, "cacheable_build_s": 5.0},
    "rust-linux": {"max_shards": 3, "base_setup_s": 30.0, "shard_startup_s": 20.0, "cacheable_build_s": 90.0},
    "rust-windows": {"max_shards": 2, "base_setup_s": 45.0, "shard_startup_s": 30.0, "cacheable_build_s": 120.0},
    "flutter-test-linux": {"max_shards": 4, "base_setup_s": 30.0, "shard_startup_s": 18.0, "cacheable_build_s": 35.0},
    "flutter-desktop-linux": {"max_shards": 1, "base_setup_s": 45.0, "shard_startup_s": 25.0, "cacheable_build_s": 150.0},
    "flutter-desktop-windows": {"max_shards": 1, "base_setup_s": 60.0, "shard_startup_s": 30.0, "cacheable_build_s": 180.0},
    "android-arm64-16kb": {"max_shards": 1, "base_setup_s": 60.0, "shard_startup_s": 30.0, "cacheable_build_s": 200.0},
    "codeql-rust": {"max_shards": 1, "base_setup_s": 30.0, "shard_startup_s": 20.0, "cacheable_build_s": 120.0},
}


def discover_workspace_crates(repo_root: pathlib.Path) -> Dict[str, Dict[str, Any]]:
    """Derives crate membership, workspace dependencies, and platform-cfg files dynamically
    from `cargo metadata --no-deps --format-version 1` (falling back to DEFAULT_RUST_CRATES
    only when `cargo` is unavailable in an isolated test environment)."""
    try:
        raw = subprocess.check_output(
            ["cargo", "metadata", "--no-deps", "--format-version", "1"],
            cwd=str(repo_root),
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=30,
        )
        meta = json.loads(raw)
    except (subprocess.SubprocessError, OSError, json.JSONDecodeError):
        return DEFAULT_RUST_CRATES

    workspace_ids = set(meta.get("workspace_members", []))
    crate_packages: Dict[str, Dict[str, Any]] = {}
    for pkg in meta.get("packages", []):
        if pkg.get("id") not in workspace_ids:
            continue
        manifest = pathlib.Path(pkg["manifest_path"])
        try:
            rel_dir = manifest.parent.relative_to(repo_root).as_posix()
        except ValueError:
            continue
        if not rel_dir.startswith("crates/"):
            continue
        crate_packages[pkg["name"]] = (pkg, manifest.parent)

    if not crate_packages:
        return DEFAULT_RUST_CRATES

    cfg_re = re.compile(r"cfg\([^)]*(?:target_os|windows|android|unix|linux)")
    discovered: Dict[str, Dict[str, Any]] = {}
    for name, (pkg, crate_dir) in sorted(crate_packages.items()):
        wdeps = sorted(
            {
                dep["name"]
                for dep in pkg.get("dependencies", [])
                if dep["name"] in crate_packages and dep.get("path")
            }
        )
        platform_files: List[str] = []
        src_dir = crate_dir / "src"
        if src_dir.is_dir():
            for rs in sorted(src_dir.rglob("*.rs")):
                try:
                    txt = rs.read_text(encoding="utf-8", errors="ignore")
                except OSError:
                    continue
                if cfg_re.search(txt):
                    platform_files.append(rs.relative_to(repo_root).as_posix())
        discovered[name] = {
            "workspace_deps": wdeps,
            "platform_cfg_files": platform_files,
        }
    return discovered


def build_reverse_crate_graph(rust_crates: Dict[str, Dict[str, Any]]) -> Dict[str, Set[str]]:
    rev: Dict[str, Set[str]] = {c: set() for c in rust_crates}
    for cname, cinfo in rust_crates.items():
        for dep in cinfo.get("workspace_deps", []):
            if dep in rev:
                rev[dep].add(cname)
    return rev


def transitive_reverse_crates(start: Set[str], rev: Dict[str, Set[str]]) -> Set[str]:
    closure = set(start)
    q = collections.deque(start)
    while q:
        curr = q.popleft()
        for rdep in rev.get(curr, set()):
            if rdep not in closure:
                closure.add(rdep)
                q.append(rdep)
    return closure


def is_guarded_doc(path: str) -> bool:
    return (
        path in ("README.md", "AGENTS.md", "CONTRIBUTING.md", "docs/STACK.md", "docs/design.md")
        or path.startswith("docs/specs/")
        or path.startswith("docs/adr/")
    )


def is_non_guarded_doc(path: str) -> bool:
    return (
        path.endswith(".md")
        or path.endswith(".txt")
        or path in ("LICENSE", "NOTICE", "AUTHORS")
    ) and not is_guarded_doc(path)


def inspect_git_diff_flags(base_sha: str, head_sha: str, files: List[str]) -> Dict[str, bool]:
    touches_lockfile = any(
        f in ("Cargo.lock", "pubspec.lock", "Cargo.toml", "rust-toolchain.toml")
        for f in files
    )
    touches_ffi_abi = any(
        f.startswith("crates/bistre-ffi/")
        or f.startswith("apps/bistre_app/lib/bridge/")
        or f.startswith("apps/bistre_app/hook/")
        or f == "apps/bistre_app/test/ffi_roundtrip_test.dart"
        for f in files
    )
    touches_public_api = False
    touches_platform_cfg = False
    touches_android_cfg = False
    rs_files = [f for f in files if f.startswith("crates/") and f.endswith(".rs")]
    if rs_files and base_sha and head_sha:
        try:
            diff = subprocess.check_output(
                ["git", "diff", "-U0", f"{base_sha}..{head_sha}", "--", *rs_files],
                text=True,
                stderr=subprocess.DEVNULL,
            )
            for line in diff.splitlines():
                if not line.startswith(("+", "-")) or line.startswith(("+++", "---")):
                    continue
                body = line[1:].lstrip()
                if re.match(
                    r"^pub\s+(?:async\s+)?(?:unsafe\s+)?(?:const\s+)?(?:fn|struct|enum|trait|type|const|static|mod)\b",
                    body,
                ):
                    touches_public_api = True
                if "cfg(" in body and any(
                    tok in body for tok in ("target_os", "windows", "android", "unix", "linux")
                ):
                    touches_platform_cfg = True
                    if "android" in body:
                        touches_android_cfg = True
                if any(tok in body for tok in ("#[frb", 'extern "C"', 'extern "system"', "no_mangle")):
                    touches_ffi_abi = True
        except subprocess.SubprocessError:
            touches_public_api = True
            touches_platform_cfg = True
            touches_android_cfg = True
    return {
        "touches_lockfile": touches_lockfile,
        "touches_ffi_abi": touches_ffi_abi,
        "touches_public_api": touches_public_api,
        "touches_platform_cfg": touches_platform_cfg,
        "touches_android_cfg": touches_android_cfg,
    }


def partition_optimal(
    tests: List[str],
    k: int,
    durations: Dict[str, float],
) -> Tuple[List[List[str]], float]:
    if not tests:
        return [], 0.0
    if k <= 1 or len(tests) <= 1:
        return [list(tests)], sum(durations.get(t, 5.0) for t in tests)
    k = min(k, len(tests))

    sorted_tests = sorted(tests, key=lambda x: durations.get(x, 5.0), reverse=True)
    shards: List[List[str]] = [[] for _ in range(k)]
    sums = [0.0] * k
    for t in sorted_tests:
        min_i = min(range(k), key=sums.__getitem__)
        shards[min_i].append(t)
        sums[min_i] += durations.get(t, 5.0)

    improved = True
    max_iter = 20
    while improved and max_iter > 0:
        max_iter -= 1
        improved = False
        max_idx = max(range(k), key=sums.__getitem__)
        min_idx = min(range(k), key=sums.__getitem__)
        max_val = sums[max_idx]

        best_move = None
        best_diff = 0.0
        for idx_item, t in enumerate(shards[max_idx]):
            w = durations.get(t, 5.0)
            new_peak = max(sums[max_idx] - w, sums[min_idx] + w)
            if new_peak < max_val - 1e-4:
                diff = max_val - new_peak
                if diff > best_diff:
                    best_diff = diff
                    best_move = (idx_item, t)
        if best_move:
            idx_item, t = best_move
            w = durations.get(t, 5.0)
            shards[max_idx].pop(idx_item)
            shards[min_idx].append(t)
            sums[max_idx] -= w
            sums[min_idx] += w
            improved = True
            continue

        best_swap = None
        best_swap_diff = 0.0
        for o_idx in range(k):
            if o_idx == max_idx:
                continue
            for i_max, t_max in enumerate(shards[max_idx]):
                w_max = durations.get(t_max, 5.0)
                for i_o, t_o in enumerate(shards[o_idx]):
                    w_o = durations.get(t_o, 5.0)
                    if w_max <= w_o:
                        continue
                    delta = w_max - w_o
                    new_peak = max(sums[max_idx] - delta, sums[o_idx] + delta)
                    if new_peak < max_val - 1e-4:
                        diff = max_val - new_peak
                        if diff > best_swap_diff:
                            best_swap_diff = diff
                            best_swap = (max_idx, o_idx, i_max, i_o, delta)
        if best_swap:
            m_i, o_i, im, io, delta = best_swap
            tm = shards[m_i].pop(im)
            to = shards[o_i].pop(io)
            shards[m_i].append(to)
            shards[o_i].append(tm)
            sums[m_i] -= delta
            sums[o_i] += delta
            improved = True

    active = [s for s in shards if s]
    return active, (max(sums) if sums else 0.0)


def plan_single_pr(
    files: List[str],
    flags: Dict[str, bool],
    flutter_tests: List[str],
    durations: Dict[str, float],
    wall_threshold_s: float = 575.0,
    rust_crates: Dict[str, Dict[str, Any]] | None = None,
) -> Dict[str, Any]:
    if files and all(is_non_guarded_doc(f) for f in files):
        return {
            "selected_jobs": [],
            "dep_save_policy": "read_only",
            "flutter_shards": [],
            "impacted_crates": [],
        }

    crates_graph = rust_crates if rust_crates is not None else DEFAULT_RUST_CRATES
    rev = build_reverse_crate_graph(crates_graph)
    platform_cfg_files = {
        pf for c in crates_graph.values() for pf in c.get("platform_cfg_files", [])
    }

    directly_touched_crates: Set[str] = set()
    for f in files:
        if f.startswith("crates/"):
            parts = f.split("/")
            if len(parts) >= 2 and parts[1] in crates_graph:
                directly_touched_crates.add(parts[1])
    impacted_crates = transitive_reverse_crates(directly_touched_crates, rev)

    has_github = False
    has_packaging = False
    has_supply_chain = flags["touches_lockfile"]
    has_rust_core = False
    has_rust_windows = False
    has_flutter_ui = False
    has_desktop_linux = False
    has_desktop_windows = False
    has_android = False
    has_guard_lint = False
    has_ffi_boundary = flags["touches_ffi_abi"]

    for f in files:
        if is_guarded_doc(f):
            has_guard_lint = True
        if f.startswith(".github/"):
            has_github = True
            has_guard_lint = True
        if f.startswith("packaging/"):
            has_packaging = True
            has_guard_lint = True
            if not f.startswith(("packaging/windows/", "packaging/linux/")):
                has_desktop_linux = True
                has_desktop_windows = True
        if f in ("Cargo.toml", "Cargo.lock", "rust-toolchain.toml", "clippy.toml", "deny.toml") or f.startswith(".cargo/"):
            has_supply_chain = has_rust_core = has_rust_windows = True
            has_flutter_ui = has_desktop_linux = has_desktop_windows = True
            has_android = has_guard_lint = True
        if (
            f.startswith("crates/")
            or f.startswith("apps/bistre_app/lib/bridge/")
            or f.startswith("apps/bistre_app/hook/")
            or f == "apps/bistre_app/test/ffi_roundtrip_test.dart"
        ):
            has_rust_core = True
            has_guard_lint = True
        if (
            f.startswith("crates/bistre-ffi/")
            or f.startswith("apps/bistre_app/lib/bridge/")
            or f.startswith("apps/bistre_app/hook/")
            or f == "apps/bistre_app/test/ffi_roundtrip_test.dart"
        ):
            has_ffi_boundary = True
        if f in platform_cfg_files or flags["touches_platform_cfg"]:
            has_rust_windows = True
            has_desktop_windows = True
            if flags["touches_android_cfg"] or f in (
                "crates/bistre-core/src/platform/vault_key.rs",
                "crates/bistre-core/src/platform/process_util.rs",
                "crates/bistre-ffi/src/lib.rs",
            ):
                has_android = True
        if f.startswith("apps/bistre_app/android/"):
            has_android = True
            has_guard_lint = True
            if f in ANDROID_KOTLIN_SERVICE_FILES:
                has_flutter_ui = True
        if f.startswith("apps/bistre_app/windows/") or f.startswith("packaging/windows/"):
            has_desktop_windows = True
            has_guard_lint = True
        if f.startswith("apps/bistre_app/linux/") or f.startswith("packaging/linux/"):
            has_desktop_linux = True
            has_guard_lint = True
        if (
            (f.startswith("apps/") and not f.startswith(("apps/bistre_app/android/", "apps/bistre_app/windows/", "apps/bistre_app/linux/")))
            or f.startswith("tools/")
            or f in ("pubspec.yaml", "pubspec.lock", "analysis_options.yaml")
        ):
            has_guard_lint = True
            has_flutter_ui = True
        if f.startswith("l10n/") or f == "docs/design.md" or "/features/" in f:
            has_flutter_ui = True
            has_guard_lint = True
        if f in (
            "tools/bistre_guard/lib/perf_runner.dart",
            "apps/bistre_app/integration_test/streaming_perf_test.dart",
        ) or f.startswith("apps/bistre_app/test_driver/"):
            has_desktop_linux = True
            has_desktop_windows = True

    if flags["touches_public_api"] and (impacted_crates & {"bistre-core", "bistre-ffi", "bistre-storage", "bistre-daemon"}):
        has_ffi_boundary = True
        has_rust_windows = True

    if has_ffi_boundary:
        has_guard_lint = has_rust_core = has_rust_windows = has_flutter_ui = True
        has_desktop_linux = has_desktop_windows = has_android = True

    if directly_touched_crates:
        has_guard_lint = True
        has_rust_core = True
        if flags["touches_platform_cfg"] or (impacted_crates & {"bistre-daemon", "bistre-storage", "bistre-ffi"}):
            has_rust_windows = True

    selected_jobs: List[str] = []
    if has_guard_lint or has_supply_chain or has_github or has_packaging:
        selected_jobs.append("guard-and-lint")
    if has_github or has_supply_chain:
        selected_jobs.append("workflow-security")
    if has_packaging:
        selected_jobs.append("packaging-validate")
    if has_rust_core:
        selected_jobs.append("rust-linux")
    if has_rust_windows:
        selected_jobs.append("rust-windows")
    if has_flutter_ui or has_ffi_boundary:
        selected_jobs.append("flutter-test-linux")
    if has_desktop_linux:
        selected_jobs.append("flutter-desktop-linux")
    if has_desktop_windows:
        selected_jobs.append("flutter-desktop-windows")
    if has_android:
        selected_jobs.append("android-arm64-16kb")
    if not selected_jobs and files:
        selected_jobs.append("guard-and-lint")

    flutter_shards: List[List[str]] = []
    if "flutter-test-linux" in selected_jobs and flutter_tests:
        jspec = DEFAULT_JOBS_SPEC["flutter-test-linux"]
        candidates = []
        for k in range(1, min(jspec["max_shards"], len(flutter_tests)) + 1):
            shards, makespan = partition_optimal(flutter_tests, k, durations)
            fanout = 15.0 if len(shards) > 1 else 0.0
            overhead = jspec["base_setup_s"] + (jspec["cacheable_build_s"] * 0.15 + 12.0) + jspec["shard_startup_s"] + fanout
            wall = 12.0 + overhead + makespan + 8.0
            rm = sum(overhead + sum(durations.get(t, 5.0) for t in s) for s in shards)
            candidates.append((wall, rm, shards))
        valid = [c for c in candidates if c[0] <= wall_threshold_s + 1e-4]
        chosen = min(valid, key=lambda x: x[1]) if valid else min(candidates, key=lambda x: x[0])
        flutter_shards = chosen[2]

    return {
        "selected_jobs": selected_jobs,
        "dep_save_policy": "read_only" if flags["touches_lockfile"] else "on_miss",
        "flutter_shards": flutter_shards,
        "impacted_crates": sorted(impacted_crates),
    }


def discover_flutter_tests(repo_root: pathlib.Path) -> List[str]:
    test_dir = repo_root / "apps/bistre_app/test"
    if not test_dir.is_dir():
        return []
    return sorted(
        p.relative_to(repo_root / "apps/bistre_app").as_posix()
        for p in test_dir.rglob("*_test.dart")
        if p.name != "ffi_roundtrip_test.dart"
    )


def main() -> int:
    parser = argparse.ArgumentParser(description="Bistre Selective CI Planner")
    parser.add_argument("--event", required=True)
    parser.add_argument("--base-sha", default="")
    parser.add_argument("--head-sha", default="")
    parser.add_argument("--changed-file", default="")
    parser.add_argument("--timings", default=".github/ci-test-timings.json")
    parser.add_argument("--wall-threshold-s", type=float, default=575.0)
    parser.add_argument("--github-output", default=os.environ.get("GITHUB_OUTPUT", ""))
    args = parser.parse_args()

    repo_root = pathlib.Path.cwd()
    rust_crates = discover_workspace_crates(repo_root)
    flutter_tests = discover_flutter_tests(repo_root)
    durations: Dict[str, float] = {}
    timings_path = repo_root / args.timings
    if timings_path.is_file():
        durations = json.loads(timings_path.read_text(encoding="utf-8"))

    if args.event != "pull_request":
        shards, _ = partition_optimal(flutter_tests, 3, durations)
        plan = {
            "selected_jobs": list(DEFAULT_JOBS_SPEC.keys()),
            "dep_save_policy": "on_miss",
            "flutter_shards": shards,
            "impacted_crates": sorted(rust_crates.keys()),
        }
    else:
        files = [
            line.strip()
            for line in pathlib.Path(args.changed_file).read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]
        flags = inspect_git_diff_flags(args.base_sha, args.head_sha, files)
        plan = plan_single_pr(
            files,
            flags,
            flutter_tests,
            durations,
            args.wall_threshold_s,
            rust_crates=rust_crates,
        )

    jobs = set(plan["selected_jobs"])
    outputs = {
        "security": str("workflow-security" in jobs).lower(),
        "packaging": str("packaging-validate" in jobs).lower(),
        "rust": str("rust-linux" in jobs or "rust-windows" in jobs).lower(),
        "flutter": str("flutter-test-linux" in jobs).lower(),
        "desktop_build": str("flutter-desktop-linux" in jobs or "flutter-desktop-windows" in jobs).lower(),
        "android": str("android-arm64-16kb" in jobs).lower(),
        "dep_save_policy": plan["dep_save_policy"],
    }

    if args.github_output:
        with open(args.github_output, "a", encoding="utf-8", newline="\n") as fh:
            for k, v in outputs.items():
                fh.write(f"{k}={v}\n")
    print(json.dumps({"plan": plan, "outputs": outputs}, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
