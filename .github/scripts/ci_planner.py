#!/usr/bin/env python3
"""Bistre CI/CD Selective Trigger Planner.

Computes per-OS selective CI job matrices (`rust_linux`, `rust_windows`,
`desktop_linux`, `desktop_windows`, `ffi_roundtrip`, `flutter`, `android`,
`packaging`, `security`) from transitive workspace crate dependencies
and changed paths.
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
from typing import Any, Dict, List, NamedTuple, Set

try:
    import tomllib
except ImportError:  # pragma: no cover - Python 3.11+ provides tomllib in stdlib
    tomllib = None  # type: ignore[assignment]

DEFAULT_RUST_CRATES: Dict[str, Dict[str, Any]] = {
    "bistre-protocol-macros": {
        "rel_dir": "crates/bistre-protocol-macros",
        "workspace_deps": [],
    },
    "bistre-protocol": {
        "rel_dir": "crates/bistre-protocol",
        "workspace_deps": ["bistre-protocol-macros"],
    },
    "bistre-crypto": {
        "rel_dir": "crates/bistre-crypto",
        "workspace_deps": ["bistre-protocol"],
    },
    "bistre-ipc-client": {
        "rel_dir": "crates/bistre-ipc-client",
        "workspace_deps": ["bistre-protocol", "bistre-crypto"],
    },
    "bistre-storage": {
        "rel_dir": "crates/bistre-storage",
        "workspace_deps": ["bistre-protocol", "bistre-crypto"],
    },
    "bistre-core": {
        "rel_dir": "crates/bistre-core",
        "workspace_deps": [
            "bistre-protocol",
            "bistre-crypto",
            "bistre-ipc-client",
            "bistre-storage",
        ],
        "android_workspace_deps": [
            "bistre-protocol",
            "bistre-crypto",
            "bistre-storage",
        ],
    },
    "bistre-ffi": {
        "rel_dir": "crates/bistre-ffi",
        "workspace_deps": [
            "bistre-protocol",
            "bistre-crypto",
            "bistre-ipc-client",
            "bistre-storage",
            "bistre-core",
        ],
        "android_workspace_deps": [
            "bistre-protocol",
            "bistre-core",
        ],
    },
    "bistre-daemon": {
        "rel_dir": "crates/bistre-daemon",
        "workspace_deps": [
            "bistre-protocol",
            "bistre-crypto",
            "bistre-ipc-client",
            "bistre-storage",
            "bistre-core",
        ],
    },
    "bistre-tool": {
        "rel_dir": "tools/bistre-tool",
        "workspace_deps": [],
    },
}

ANDROID_KOTLIN_SERVICE_FILES: Set[str] = {
    "apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/BistreAgentService.kt",
    "apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/AgentRecoveryJobService.kt",
    "apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/MainActivity.kt",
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
    "apps/bistre_app/lib/platform/android_host_contract.dart",
    "rust-toolchain.toml",
    ".github/scripts/build-android-ffi.sh",
    ".github/scripts/run-android-emulator-perf.sh",
    ".github/scripts/android_meminfo_parser.py",
}

ANDROID_PERF_CARGO_CRATES: Set[str] = {
    "bistre-ffi",
    "bistre-core",
    "bistre-crypto",
    "bistre-storage",
    "bistre-protocol",
    "bistre-protocol-macros",
}

CI_WORKFLOW_PATH = ".github/workflows/ci.yml"

CI_WORKFLOW_GLOBAL_JOBS: Set[str] = {
    "plan",
    "ci-gate",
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
    "guard-and-lint": _CiWorkflowJobRule(jobs=("guard-and-lint",)),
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
    "apps/bistre_app/linux/runner/my_application.cc",
    "crates/bistre-daemon/build.rs",
    "crates/bistre-ffi/build.rs",
    "crates/bistre-ffi/build_linker.rs",
    ".config/nextest.toml",
    "crates/bistre-core/Cargo.toml",
}

ALL_JOBS: List[str] = [
    "guard-and-lint",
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
    ".github/scripts/provision-android-sdk.sh": {
        "android-arm64-16kb",
        "guard-and-lint",
        "workflow-security",
    },
    ".github/scripts/build-android-ffi.sh": {
        "android-arm64-16kb",
        "guard-and-lint",
        "workflow-security",
    },
    ".github/scripts/run-android-emulator-perf.sh": {
        "android-arm64-16kb",
        "guard-and-lint",
        "workflow-security",
    },
    ".github/scripts/android_meminfo_parser.py": {
        "android-arm64-16kb",
        "guard-and-lint",
        "workflow-security",
    },
    ".github/scripts/gradle-maven-mirror.init.gradle.kts": {
        "android-arm64-16kb",
        "guard-and-lint",
        "workflow-security",
    },
    ".github/scripts/ensure-windows-unzip.sh": {
        "rust-windows",
        "flutter-desktop-windows",
        "guard-and-lint",
        "workflow-security",
    },
    ".github/scripts/install-rust.sh": {
        "rust-linux",
        "rust-windows",
        "ffi-roundtrip",
        "flutter-desktop-linux",
        "flutter-desktop-windows",
        "android-arm64-16kb",
        "guard-and-lint",
        "workflow-security",
    },
    ".github/scripts/with-download-retry.sh": set(ALL_JOBS),
    ".github/scripts/install-actionlint.sh": {
        "guard-and-lint",
        "workflow-security",
    },
    ".github/scripts/_ci_test_helpers.py": {
        "guard-and-lint",
        "workflow-security",
    },
    ".github/scripts/test_ci_planner.py": {
        "guard-and-lint",
        "workflow-security",
    },
    ".github/scripts/test_workflows.py": {
        "guard-and-lint",
        "workflow-security",
    },
    ".github/scripts/test_android_emulator_perf.py": {
        "guard-and-lint",
        "workflow-security",
    },
    ".github/scripts/test_repo_configs.py": {
        "guard-and-lint",
        "workflow-security",
    },
    ".github/scripts/prune_caches.py": {
        "guard-and-lint",
        "workflow-security",
    },
    ".github/scripts/test_prune_caches.py": {
        "guard-and-lint",
        "workflow-security",
    },
}


def _expand_member_patterns(repo_root: pathlib.Path, patterns: List[str]) -> List[pathlib.Path]:
    matched: List[pathlib.Path] = []
    for raw in patterns:
        if not isinstance(raw, str) or not raw.strip():
            continue
        pattern = raw.strip()
        if any(ch in pattern for ch in "*?["):
            matched.extend(p for p in sorted(repo_root.glob(pattern)) if p.is_dir())
        else:
            cand = repo_root / pattern
            if cand.is_dir():
                matched.append(cand)
    return matched


_CFG_TOKEN_RE = re.compile(r'\s*(?:([(),=])|"([^"]*)"|([A-Za-z_][A-Za-z0-9_]*)|(\S))')


def _parse_android_cfg_expr(tokens: List[tuple[str, str]], pos: int) -> tuple[bool | None, int]:
    if pos >= len(tokens):
        raise ValueError("unexpected end of cfg expression")
    kind, val = tokens[pos]
    if kind != "ident":
        raise ValueError(f"expected identifier, got {val!r}")
    pos += 1
    if pos < len(tokens) and tokens[pos] == ("punct", "("):
        pos += 1
        args: List[bool | None] = []
        while pos < len(tokens) and tokens[pos] != ("punct", ")"):
            arg_val, pos = _parse_android_cfg_expr(tokens, pos)
            args.append(arg_val)
            if pos < len(tokens) and tokens[pos] == ("punct", ","):
                pos += 1
        if pos >= len(tokens) or tokens[pos] != ("punct", ")"):
            raise ValueError("unclosed parenthesis in cfg expression")
        pos += 1
        if val == "not" and len(args) == 1:
            return (None if args[0] is None else not args[0]), pos
        if val == "all":
            if any(a is False for a in args):
                return False, pos
            return (True if all(a is True for a in args) else None), pos
        if val == "any":
            if any(a is True for a in args):
                return True, pos
            return (False if all(a is False for a in args) else None), pos
        return None, pos
    if pos < len(tokens) and tokens[pos] == ("punct", "="):
        pos += 1
        if pos >= len(tokens) or tokens[pos][0] != "str":
            raise ValueError("expected string literal after '='")
        rhs = tokens[pos][1]
        pos += 1
        if val == "target_os":
            return rhs == "android", pos
        if val == "target_family":
            return rhs == "unix", pos
        if val == "target_env":
            return rhs == "", pos
        return None, pos
    if val in ("unix", "android"):
        return True, pos
    if val in ("windows", "macos", "ios", "linux", "wasm"):
        return False, pos
    return None, pos


def _cfg_matches_android(target_spec: str) -> bool:
    """Returns False only when a Cargo `[target.<spec>]` table provably cannot match Android."""
    spec = target_spec.strip()
    if not spec:
        return True
    if not spec.startswith("cfg("):
        return "android" in spec.lower()
    if not spec.endswith(")"):
        return True
    inner = spec[4:-1]
    tokens: List[tuple[str, str]] = []
    for match in _CFG_TOKEN_RE.finditer(inner):
        punct, string_lit, ident, bad = match.groups()
        if bad is not None:
            return True
        if punct is not None:
            tokens.append(("punct", punct))
        elif string_lit is not None:
            tokens.append(("str", string_lit))
        elif ident is not None:
            tokens.append(("ident", ident))
    if not tokens:
        return True
    try:
        result, end_pos = _parse_android_cfg_expr(tokens, 0)
    except ValueError:
        return True
    if end_pos != len(tokens):
        return True
    return result is not False


ANDROID_ROOT_CRATE = "bistre-ffi"
ANDROID_ROOT_FEATURES: tuple[str, ...] = ("in-process-engine",)


class _WorkspaceDepEdge(NamedTuple):
    dep_key: str
    target_crate: str
    optional: bool
    default_features: bool
    features: tuple[str, ...]


def _iter_dep_tables(
    manifest_data: Dict[str, Any],
    *,
    android_only: bool = False,
) -> List[Dict[str, Any]]:
    sections = ("dependencies", "build-dependencies") if android_only else (
        "dependencies",
        "dev-dependencies",
        "build-dependencies",
    )
    tables: List[Dict[str, Any]] = []
    for section in sections:
        tbl = manifest_data.get(section)
        if isinstance(tbl, dict):
            tables.append(tbl)
    targets = manifest_data.get("target")
    if isinstance(targets, dict):
        for target_spec, cfg_table in targets.items():
            if not isinstance(cfg_table, dict):
                continue
            if android_only and isinstance(target_spec, str) and not _cfg_matches_android(target_spec):
                continue
            for section in sections:
                tbl = cfg_table.get(section)
                if isinstance(tbl, dict):
                    tables.append(tbl)
    return tables


def _spec_default_features(spec: Dict[str, Any], fallback: bool = True) -> bool:
    if "default-features" in spec:
        return bool(spec["default-features"])
    if "default_features" in spec:
        return bool(spec["default_features"])
    return fallback


def _spec_features(spec: Dict[str, Any]) -> List[str]:
    raw = spec.get("features")
    if not isinstance(raw, list):
        return []
    return [item for item in raw if isinstance(item, str) and item]


def _extract_workspace_dep_edges(
    manifest_data: Dict[str, Any],
    ws_deps: Dict[str, Any],
    crate_names: Set[str],
    *,
    android_only: bool = False,
) -> List[_WorkspaceDepEdge]:
    edges: List[_WorkspaceDepEdge] = []
    for table in _iter_dep_tables(manifest_data, android_only=android_only):
        for dep_key, dep_spec in table.items():
            if not isinstance(dep_spec, dict):
                continue
            target_name: str | None = None
            ws_spec: Dict[str, Any] | None = None
            if "path" in dep_spec:
                pkg_override = dep_spec.get("package")
                target_name = pkg_override if isinstance(pkg_override, str) else dep_key
            elif dep_spec.get("workspace") is True:
                raw_ws_spec = ws_deps.get(dep_key)
                if isinstance(raw_ws_spec, dict) and "path" in raw_ws_spec:
                    ws_spec = raw_ws_spec
                    pkg_override = raw_ws_spec.get("package")
                    target_name = pkg_override if isinstance(pkg_override, str) else dep_key
            if not target_name or target_name not in crate_names:
                continue
            ws_default = _spec_default_features(ws_spec) if ws_spec is not None else True
            default_features = _spec_default_features(dep_spec, fallback=ws_default)
            merged_features: List[str] = []
            if ws_spec is not None:
                merged_features.extend(_spec_features(ws_spec))
            merged_features.extend(_spec_features(dep_spec))
            edges.append(
                _WorkspaceDepEdge(
                    dep_key=dep_key,
                    target_crate=target_name,
                    optional=dep_spec.get("optional") is True,
                    default_features=default_features,
                    features=tuple(dict.fromkeys(merged_features)),
                )
            )
    return edges


def _extract_workspace_deps(
    manifest_data: Dict[str, Any],
    ws_deps: Dict[str, Any],
    crate_names: Set[str],
) -> List[str]:
    return sorted(
        {edge.target_crate for edge in _extract_workspace_dep_edges(manifest_data, ws_deps, crate_names)}
    )


def _parse_manifest_features(manifest_data: Dict[str, Any]) -> tuple[Dict[str, List[str]], Set[str]]:
    raw_features = manifest_data.get("features")
    if not isinstance(raw_features, dict):
        return {}, set()
    features_table: Dict[str, List[str]] = {}
    explicit_dep_keys: Set[str] = set()
    for feat_name, entries in raw_features.items():
        if not isinstance(feat_name, str) or not isinstance(entries, list):
            continue
        cleaned = [item for item in entries if isinstance(item, str) and item]
        features_table[feat_name] = cleaned
        for item in cleaned:
            if item.startswith("dep:"):
                explicit_dep_keys.add(item[4:])
    return features_table, explicit_dep_keys


def _expand_crate_features(
    features_table: Dict[str, List[str]],
    optional_dep_keys: Set[str],
    explicit_dep_keys: Set[str],
    active_feats: Set[str],
    active_opt_deps: Set[str],
    strong_dep_feats: Dict[str, Set[str]],
    weak_dep_feats: Dict[str, Set[str]],
) -> bool:
    changed = False
    for feat in list(active_feats):
        entries = features_table.get(feat)
        if entries is None:
            if feat in optional_dep_keys and feat not in explicit_dep_keys and feat not in active_opt_deps:
                active_opt_deps.add(feat)
                changed = True
            continue
        for item in entries:
            if item.startswith("dep:"):
                dk = item[4:]
                if dk not in active_opt_deps:
                    active_opt_deps.add(dk)
                    changed = True
            elif "?/" in item:
                dk, sub = item.split("?/", 1)
                bucket = weak_dep_feats.setdefault(dk, set())
                if sub not in bucket:
                    bucket.add(sub)
                    changed = True
            elif "/" in item:
                dk, sub = item.split("/", 1)
                if dk not in active_opt_deps:
                    active_opt_deps.add(dk)
                    changed = True
                bucket = strong_dep_feats.setdefault(dk, set())
                if sub not in bucket:
                    bucket.add(sub)
                    changed = True
            elif item in features_table:
                if item not in active_feats:
                    active_feats.add(item)
                    changed = True
            elif item in optional_dep_keys and item not in explicit_dep_keys:
                if item not in active_opt_deps:
                    active_opt_deps.add(item)
                    changed = True
    return changed


def _resolve_android_workspace_deps(
    crate_manifests: Dict[str, tuple[Dict[str, Any], str]],
    ws_deps: Dict[str, Any],
    *,
    root_crate: str = ANDROID_ROOT_CRATE,
    root_features: tuple[str, ...] = ANDROID_ROOT_FEATURES,
) -> Dict[str, List[str]]:
    crate_names = set(crate_manifests.keys())
    android_edges: Dict[str, List[_WorkspaceDepEdge]] = {}
    features_tables: Dict[str, Dict[str, List[str]]] = {}
    explicit_dep_keys: Dict[str, Set[str]] = {}
    optional_dep_keys: Dict[str, Set[str]] = {}

    for cname, (manifest_data, _) in crate_manifests.items():
        edges = _extract_workspace_dep_edges(manifest_data, ws_deps, crate_names, android_only=True)
        android_edges[cname] = edges
        ftable, explicit_keys = _parse_manifest_features(manifest_data)
        features_tables[cname] = ftable
        explicit_dep_keys[cname] = explicit_keys
        optional_dep_keys[cname] = {edge.dep_key for edge in edges if edge.optional}

    reachable: Set[str] = set()
    active_feats: Dict[str, Set[str]] = {cname: set() for cname in crate_names}
    active_opt_deps: Dict[str, Set[str]] = {cname: set() for cname in crate_names}
    strong_dep_feats: Dict[str, Dict[str, Set[str]]] = {cname: {} for cname in crate_names}
    weak_dep_feats: Dict[str, Dict[str, Set[str]]] = {cname: {} for cname in crate_names}

    if root_crate in crate_names:
        reachable.add(root_crate)
        if "default" in features_tables[root_crate]:
            active_feats[root_crate].add("default")
        active_feats[root_crate].update(root_features)

    changed = True
    while changed:
        changed = False
        for cname in list(reachable):
            if _expand_crate_features(
                features_tables[cname],
                optional_dep_keys[cname],
                explicit_dep_keys[cname],
                active_feats[cname],
                active_opt_deps[cname],
                strong_dep_feats[cname],
                weak_dep_feats[cname],
            ):
                changed = True
            for edge in android_edges[cname]:
                if edge.optional and edge.dep_key not in active_opt_deps[cname]:
                    continue
                target = edge.target_crate
                if target not in reachable:
                    reachable.add(target)
                    changed = True
                target_feats = active_feats[target]
                if edge.default_features and "default" in features_tables[target] and "default" not in target_feats:
                    target_feats.add("default")
                    changed = True
                for feat in edge.features:
                    if feat not in target_feats:
                        target_feats.add(feat)
                        changed = True
                for feat in strong_dep_feats[cname].get(edge.dep_key, ()):
                    if feat not in target_feats:
                        target_feats.add(feat)
                        changed = True
                for feat in weak_dep_feats[cname].get(edge.dep_key, ()):
                    if feat not in target_feats:
                        target_feats.add(feat)
                        changed = True

    return {
        cname: (
            sorted(
                {
                    edge.target_crate
                    for edge in android_edges[cname]
                    if not edge.optional or edge.dep_key in active_opt_deps[cname]
                }
            )
            if cname in reachable
            else []
        )
        for cname in crate_names
    }


def discover_workspace_crates(repo_root: pathlib.Path) -> Dict[str, Dict[str, Any]]:
    """Derives crate membership and workspace dependency edges from root and member
    `Cargo.toml` manifests using stdlib `tomllib`, falling back to `DEFAULT_RUST_CRATES`
    when manifests are absent or unparseable."""
    if tomllib is None:
        return DEFAULT_RUST_CRATES
    root_manifest = repo_root / "Cargo.toml"
    try:
        root_data = tomllib.loads(root_manifest.read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError, ValueError):
        return DEFAULT_RUST_CRATES

    workspace = root_data.get("workspace")
    if not isinstance(workspace, dict):
        return DEFAULT_RUST_CRATES
    raw_members = workspace.get("members")
    if not isinstance(raw_members, list):
        return DEFAULT_RUST_CRATES

    resolved_root = repo_root.resolve()
    raw_exclude = workspace.get("exclude")
    excluded_dirs = (
        {p.resolve() for p in _expand_member_patterns(repo_root, raw_exclude)}
        if isinstance(raw_exclude, list)
        else set()
    )
    ws_deps = workspace.get("dependencies")
    ws_deps_table = ws_deps if isinstance(ws_deps, dict) else {}

    crate_manifests: Dict[str, tuple[Dict[str, Any], str]] = {}
    for member_dir in _expand_member_patterns(repo_root, raw_members):
        resolved_member = member_dir.resolve()
        if resolved_member in excluded_dirs:
            continue
        manifest_path = member_dir / "Cargo.toml"
        if not manifest_path.is_file():
            continue
        try:
            member_data = tomllib.loads(manifest_path.read_text(encoding="utf-8"))
            rel_dir = resolved_member.relative_to(resolved_root).as_posix().rstrip("/")
        except (OSError, tomllib.TOMLDecodeError, ValueError):
            return DEFAULT_RUST_CRATES
        if rel_dir in ("", "."):
            continue
        pkg = member_data.get("package")
        pkg_name = pkg.get("name") if isinstance(pkg, dict) else None
        if isinstance(pkg_name, str) and pkg_name:
            crate_manifests[pkg_name] = (member_data, rel_dir)

    if not crate_manifests:
        return DEFAULT_RUST_CRATES

    crate_names = set(crate_manifests.keys())
    android_workspace_deps = _resolve_android_workspace_deps(crate_manifests, ws_deps_table)
    return {
        name: {
            "rel_dir": rel_dir,
            "workspace_deps": _extract_workspace_deps(member_data, ws_deps_table, crate_names),
            "android_workspace_deps": android_workspace_deps[name],
        }
        for name, (member_data, rel_dir) in sorted(crate_manifests.items())
    }


def build_reverse_crate_graph(
    rust_crates: Dict[str, Dict[str, Any]],
    *,
    dep_key: str = "workspace_deps",
) -> Dict[str, Set[str]]:
    rev: Dict[str, Set[str]] = {c: set() for c in rust_crates}
    for cname, cinfo in rust_crates.items():
        deps = cinfo.get(dep_key)
        if deps is None:
            deps = cinfo.get("workspace_deps", [])
        for dep in deps:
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


def is_windows_rust_file(path: str) -> bool:
    if not (path.startswith("crates/") and path.endswith(".rs")):
        return False
    if "/windows/" in path:
        return True
    name = pathlib.PurePosixPath(path).name.lower()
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
        "CONTRIBUTING.md",
        "docs/ARCHITECTURE.md",
        "docs/PROVIDERS_AND_AGENT.md",
        "docs/UI_DESIGN.md",
        "docs/CI_AND_RELEASE.md",
    )


def is_non_guarded_doc(path: str) -> bool:
    return (
        (
            path.endswith(".md")
            or path.endswith(".txt")
            or path in ("LICENSE", "NOTICE", "AUTHORS")
        )
        and not is_guarded_doc(path)
        and path not in WORKFLOW_SECURITY_TRIGGER_FILES
        and not path.startswith((".github/", ".config/"))
    )


_HUNK_HEADER_RE = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")
_CI_JOB_KEY_RE = re.compile(r"^  ([A-Za-z0-9_-]+):\s*(?:#.*)?$")
_TOML_SECTION_RE = re.compile(r"^\[([^\]]+)\]\s*(?:#.*)?$")
_TOML_KEY_RE = re.compile(r"^([A-Za-z0-9_-]+)\s*=")
_PROFILE_PKG_SECTION_RE = re.compile(
    r'^profile\.(?:dev|release|test|bench)\.package\.(?:"([^"]+)"|([A-Za-z0-9_-]+))$'
)


def parse_ci_workflow_job_spans(workflow_text: str) -> Dict[str, tuple[int, int]] | None:
    """Parses 1-indexed `(start_line, end_line)` spans for top-level `jobs:` keys using stdlib only."""
    lines = workflow_text.splitlines()
    jobs_line_idx: int | None = None
    for idx, line in enumerate(lines):
        if re.match(r"^jobs:\s*(?:#.*)?$", line):
            jobs_line_idx = idx
            break
    if jobs_line_idx is None:
        return None

    job_starts: List[tuple[str, int]] = []
    seen_jobs: Set[str] = set()
    jobs_end_line = len(lines)
    for lineno in range(jobs_line_idx + 2, len(lines) + 1):
        line = lines[lineno - 1]
        if line and not line[0].isspace() and not line.startswith("#"):
            jobs_end_line = lineno - 1
            break
        match = _CI_JOB_KEY_RE.match(line)
        if match:
            job_key = match.group(1)
            if job_key in seen_jobs:
                return None
            seen_jobs.add(job_key)
            job_starts.append((job_key, lineno))

    if not job_starts:
        return None

    spans: Dict[str, tuple[int, int]] = {}
    for idx, (job_key, start_line) in enumerate(job_starts):
        end_line = job_starts[idx + 1][1] - 1 if idx + 1 < len(job_starts) else jobs_end_line
        spans[job_key] = (start_line, end_line)
    return spans


def _parse_unified_diff_hunks(diff_text: str) -> List[tuple[int, int, int, int]]:
    hunks: List[tuple[int, int, int, int]] = []
    for line in diff_text.splitlines():
        match = _HUNK_HEADER_RE.match(line)
        if not match:
            continue
        old_start = int(match.group(1))
        old_count = int(match.group(2)) if match.group(2) is not None else 1
        new_start = int(match.group(3))
        new_count = int(match.group(4)) if match.group(4) is not None else 1
        hunks.append((old_start, old_count, new_start, new_count))
    return hunks


def _git_output(args: List[str], repo_root: pathlib.Path | None) -> str:
    return subprocess.check_output(
        ["git", *args],
        cwd=str(repo_root) if repo_root is not None else None,
        text=True,
        stderr=subprocess.DEVNULL,
    )


def _resolve_diff_refs(
    base_sha: str,
    head_sha: str,
    repo_root: pathlib.Path | None,
    *,
    is_main_commit: bool = False,
) -> tuple[str, str]:
    if is_main_commit:
        return f"{base_sha}..{head_sha}", base_sha
    merge_base = _git_output(["merge-base", base_sha, head_sha], repo_root).strip()
    if not merge_base:
        raise ValueError("empty merge-base")
    return f"{base_sha}...{head_sha}", merge_base


def _map_line_to_span(lineno: int, spans: Dict[str, tuple[int, int]]) -> str | None:
    for key, (start_line, end_line) in spans.items():
        if start_line <= lineno <= end_line:
            return key
    return None


def inspect_ci_workflow_diff(
    base_sha: str,
    head_sha: str,
    repo_root: pathlib.Path | None = None,
    *,
    is_main_commit: bool = False,
) -> List[str] | None:
    """Returns sorted isolated `ci.yml` job keys touched by the diff, or `None` to fail closed."""
    if not base_sha or not head_sha:
        return None
    try:
        diff_spec, old_ref = _resolve_diff_refs(
            base_sha, head_sha, repo_root, is_main_commit=is_main_commit
        )
        diff_text = _git_output(
            ["diff", "-U0", diff_spec, "--", CI_WORKFLOW_PATH],
            repo_root,
        )
    except (subprocess.SubprocessError, ValueError):
        return None

    hunks = _parse_unified_diff_hunks(diff_text)
    if not hunks:
        return None

    need_old = any(old_count > 0 for _, old_count, _, _ in hunks)
    need_new = any(new_count > 0 for _, _, _, new_count in hunks)
    old_spans: Dict[str, tuple[int, int]] | None = None
    new_spans: Dict[str, tuple[int, int]] | None = None
    try:
        if need_old:
            old_text = _git_output(["show", f"{old_ref}:{CI_WORKFLOW_PATH}"], repo_root)
            old_spans = parse_ci_workflow_job_spans(old_text)
            if old_spans is None:
                return None
        if need_new:
            new_text = _git_output(["show", f"{head_sha}:{CI_WORKFLOW_PATH}"], repo_root)
            new_spans = parse_ci_workflow_job_spans(new_text)
            if new_spans is None:
                return None
    except subprocess.SubprocessError:
        return None

    touched_jobs: Set[str] = set()
    for old_start, old_count, new_start, new_count in hunks:
        if old_count == 0 and new_count == 0:
            return None
        if old_count > 0:
            assert old_spans is not None
            for lineno in range(old_start, old_start + old_count):
                job_key = _map_line_to_span(lineno, old_spans)
                if job_key is None or job_key in CI_WORKFLOW_GLOBAL_JOBS or job_key not in CI_WORKFLOW_JOB_MAP:
                    return None
                touched_jobs.add(job_key)
        if new_count > 0:
            assert new_spans is not None
            for lineno in range(new_start, new_start + new_count):
                job_key = _map_line_to_span(lineno, new_spans)
                if job_key is None or job_key in CI_WORKFLOW_GLOBAL_JOBS or job_key not in CI_WORKFLOW_JOB_MAP:
                    return None
                touched_jobs.add(job_key)

    return sorted(touched_jobs) if touched_jobs else None


def _resolve_android_and_desktop_crates(
    crates_graph: Dict[str, Dict[str, Any]],
) -> tuple[Set[str], Set[str]]:
    android_crates = set(ANDROID_PERF_CARGO_CRATES)
    if ANDROID_ROOT_CRATE in crates_graph:
        queue = collections.deque([ANDROID_ROOT_CRATE])
        android_crates.add(ANDROID_ROOT_CRATE)
        while queue:
            curr = queue.popleft()
            cinfo = crates_graph.get(curr, {})
            deps = cinfo.get("android_workspace_deps")
            if deps is None:
                deps = cinfo.get("workspace_deps", [])
            for dep in deps:
                if dep not in android_crates:
                    android_crates.add(dep)
                    queue.append(dep)
    desktop_only_crates = set(crates_graph.keys()) - android_crates
    return android_crates, desktop_only_crates


def _cargo_toml_line_is_desktop_only(
    lines: List[str],
    lineno: int,
    desktop_only_crates: Set[str],
    desktop_only_dirs: Set[str],
) -> bool:
    if lineno < 1 or lineno > len(lines):
        return False
    section = ""
    active_key = ""
    bracket_depth = 0
    for idx in range(1, lineno + 1):
        raw = lines[idx - 1]
        stripped = raw.strip()
        sec_match = _TOML_SECTION_RE.match(stripped)
        if sec_match and bracket_depth == 0:
            section = sec_match.group(1).strip()
            active_key = ""
            continue
        if bracket_depth == 0:
            key_match = _TOML_KEY_RE.match(stripped)
            if key_match:
                active_key = key_match.group(1)
        code_part = stripped.split("#", 1)[0]
        if idx < lineno:
            bracket_depth = max(
                0,
                bracket_depth
                + code_part.count("{")
                + code_part.count("[")
                - code_part.count("}")
                - code_part.count("]"),
            )

    target_stripped = lines[lineno - 1].strip()
    if section in ("profile.release-daemon", "profile.bench-callgrind"):
        return True
    pkg_prof = _PROFILE_PKG_SECTION_RE.match(section)
    if pkg_prof:
        pkg_name = pkg_prof.group(1) or pkg_prof.group(2)
        return pkg_name in desktop_only_crates
    if section == "workspace.dependencies":
        if target_stripped.startswith("["):
            return False
        return active_key in desktop_only_crates or active_key == "windows-sys"
    if section == "workspace" and active_key == "members":
        member_match = re.fullmatch(r'"([^"]+)"\s*,?(?:\s*#.*)?', target_stripped)
        if member_match:
            return member_match.group(1).rstrip("/") in desktop_only_dirs
    return False


def _inspect_cargo_toml_android_perf(
    diff_spec: str,
    old_ref: str,
    head_sha: str,
    repo_root: pathlib.Path | None,
    desktop_only_crates: Set[str],
    desktop_only_dirs: Set[str],
) -> bool:
    try:
        diff_text = _git_output(["diff", "-U0", diff_spec, "--", "Cargo.toml"], repo_root)
    except subprocess.SubprocessError:
        return True
    hunks = _parse_unified_diff_hunks(diff_text)
    if not hunks:
        return True

    old_lines: List[str] | None = None
    new_lines: List[str] | None = None
    try:
        if any(old_count > 0 for _, old_count, _, _ in hunks):
            old_lines = _git_output(["show", f"{old_ref}:Cargo.toml"], repo_root).splitlines()
        if any(new_count > 0 for _, _, _, new_count in hunks):
            new_lines = _git_output(["show", f"{head_sha}:Cargo.toml"], repo_root).splitlines()
    except subprocess.SubprocessError:
        return True

    for old_start, old_count, new_start, new_count in hunks:
        if old_count == 0 and new_count == 0:
            return True
        if old_count > 0:
            assert old_lines is not None
            for lineno in range(old_start, old_start + old_count):
                if not _cargo_toml_line_is_desktop_only(
                    old_lines, lineno, desktop_only_crates, desktop_only_dirs
                ):
                    return True
        if new_count > 0:
            assert new_lines is not None
            for lineno in range(new_start, new_start + new_count):
                if not _cargo_toml_line_is_desktop_only(
                    new_lines, lineno, desktop_only_crates, desktop_only_dirs
                ):
                    return True
    return False


def _parse_cargo_lock_blocks(lock_text: str) -> tuple[List[tuple[int, int, str]], Dict[str, Set[str]]] | None:
    if tomllib is None:
        return None
    try:
        parsed = tomllib.loads(lock_text)
    except (tomllib.TOMLDecodeError, ValueError):
        return None
    raw_packages = parsed.get("package")
    if not isinstance(raw_packages, list):
        return None

    dep_graph: Dict[str, Set[str]] = {}
    for pkg in raw_packages:
        if not isinstance(pkg, dict):
            continue
        name = pkg.get("name")
        if not isinstance(name, str) or not name:
            continue
        bucket = dep_graph.setdefault(name, set())
        deps = pkg.get("dependencies")
        if isinstance(deps, list):
            for dep_entry in deps:
                if isinstance(dep_entry, str) and dep_entry.strip():
                    bucket.add(dep_entry.split()[0])

    lines = lock_text.splitlines()
    block_starts: List[int] = [
        idx + 1 for idx, line in enumerate(lines) if line.strip() == "[[package]]"
    ]
    if not block_starts:
        return None

    blocks: List[tuple[int, int, str]] = []
    for idx, start_line in enumerate(block_starts):
        end_line = block_starts[idx + 1] - 1 if idx + 1 < len(block_starts) else len(lines)
        pkg_name: str | None = None
        for lineno in range(start_line + 1, end_line + 1):
            match = re.match(r'^name\s*=\s*"([^"]+)"', lines[lineno - 1].strip())
            if match:
                pkg_name = match.group(1)
                break
        if pkg_name is None:
            return None
        blocks.append((start_line, end_line, pkg_name))
    return blocks, dep_graph


def _lock_reachable_packages(
    roots: Set[str],
    dep_graph: Dict[str, Set[str]],
    *,
    blocked: Set[str] | None = None,
) -> Set[str]:
    skip = blocked or set()
    closure: Set[str] = {r for r in roots if r not in skip}
    queue = collections.deque(closure)
    while queue:
        curr = queue.popleft()
        for dep in dep_graph.get(curr, set()):
            if dep in skip or dep in closure:
                continue
            closure.add(dep)
            queue.append(dep)
    return closure


def _map_line_to_lock_pkg(lineno: int, blocks: List[tuple[int, int, str]]) -> str | None:
    for start_line, end_line, pkg_name in blocks:
        if start_line <= lineno <= end_line:
            return pkg_name
    return None


def _inspect_cargo_lock_android_perf(
    diff_spec: str,
    old_ref: str,
    head_sha: str,
    repo_root: pathlib.Path | None,
    android_crates: Set[str],
    desktop_only_crates: Set[str],
) -> bool:
    try:
        diff_text = _git_output(["diff", "-U0", diff_spec, "--", "Cargo.lock"], repo_root)
    except subprocess.SubprocessError:
        return True
    hunks = _parse_unified_diff_hunks(diff_text)
    if not hunks:
        return True

    old_parsed: tuple[List[tuple[int, int, str]], Dict[str, Set[str]]] | None = None
    new_parsed: tuple[List[tuple[int, int, str]], Dict[str, Set[str]]] | None = None
    try:
        if any(old_count > 0 for _, old_count, _, _ in hunks):
            old_parsed = _parse_cargo_lock_blocks(_git_output(["show", f"{old_ref}:Cargo.lock"], repo_root))
            if old_parsed is None:
                return True
        if any(new_count > 0 for _, _, _, new_count in hunks):
            new_parsed = _parse_cargo_lock_blocks(_git_output(["show", f"{head_sha}:Cargo.lock"], repo_root))
            if new_parsed is None:
                return True
    except subprocess.SubprocessError:
        return True

    android_reachable: Set[str] = set(android_crates)
    desktop_reachable: Set[str] = set(desktop_only_crates)
    for parsed in (old_parsed, new_parsed):
        if parsed is None:
            continue
        _, dep_graph = parsed
        android_reachable.update(
            _lock_reachable_packages(android_crates, dep_graph, blocked=desktop_only_crates)
        )
        desktop_reachable.update(_lock_reachable_packages(desktop_only_crates, dep_graph))

    touched_packages: Set[str] = set()
    for old_start, old_count, new_start, new_count in hunks:
        if old_count == 0 and new_count == 0:
            return True
        if old_count > 0:
            assert old_parsed is not None
            old_blocks, _ = old_parsed
            for lineno in range(old_start, old_start + old_count):
                pkg = _map_line_to_lock_pkg(lineno, old_blocks)
                if pkg is None:
                    return True
                touched_packages.add(pkg)
        if new_count > 0:
            assert new_parsed is not None
            new_blocks, _ = new_parsed
            for lineno in range(new_start, new_start + new_count):
                pkg = _map_line_to_lock_pkg(lineno, new_blocks)
                if pkg is None:
                    return True
                touched_packages.add(pkg)

    if not touched_packages:
        return True
    for pkg in touched_packages:
        if pkg in android_reachable or pkg not in desktop_reachable:
            return True
    return False


def inspect_cargo_android_perf_diff(
    base_sha: str,
    head_sha: str,
    files: List[str],
    repo_root: pathlib.Path | None = None,
    rust_crates: Dict[str, Dict[str, Any]] | None = None,
    *,
    is_main_commit: bool = False,
) -> bool:
    """Returns True if root `Cargo.toml`/`Cargo.lock` diffs impact Android/FFI builds (fail closed)."""
    touches_cargo_toml = "Cargo.toml" in files
    touches_cargo_lock = "Cargo.lock" in files
    if not (touches_cargo_toml or touches_cargo_lock):
        return False
    if not base_sha or not head_sha:
        return True

    crates_graph = rust_crates if rust_crates is not None else DEFAULT_RUST_CRATES
    android_crates, desktop_only_crates = _resolve_android_and_desktop_crates(crates_graph)
    desktop_only_dirs = {
        crates_graph[cname].get("rel_dir", f"crates/{cname}").rstrip("/")
        for cname in desktop_only_crates
        if cname in crates_graph
    }
    try:
        diff_spec, old_ref = _resolve_diff_refs(
            base_sha, head_sha, repo_root, is_main_commit=is_main_commit
        )
    except (subprocess.SubprocessError, ValueError):
        return True

    if touches_cargo_toml and _inspect_cargo_toml_android_perf(
        diff_spec, old_ref, head_sha, repo_root, desktop_only_crates, desktop_only_dirs
    ):
        return True
    if touches_cargo_lock and _inspect_cargo_lock_android_perf(
        diff_spec, old_ref, head_sha, repo_root, android_crates, desktop_only_crates
    ):
        return True
    return False


def inspect_git_diff_flags(
    base_sha: str,
    head_sha: str,
    files: List[str],
    repo_root: pathlib.Path | None = None,
    rust_crates: Dict[str, Dict[str, Any]] | None = None,
    *,
    is_main_commit: bool = False,
) -> Dict[str, Any]:
    touches_lockfile = any(
        f in ("Cargo.lock", "pubspec.lock", "Cargo.toml", "rust-toolchain.toml")
        for f in files
    )
    touches_ffi_abi = any(
        f.startswith("crates/bistre-ffi/")
        or f.startswith("apps/bistre_app/lib/bridge/")
        or f == "apps/bistre_app/test/ffi_roundtrip_test.dart"
        for f in files
    )
    touches_public_api = False
    touches_android_cfg = False
    crates_graph = rust_crates if rust_crates is not None else DEFAULT_RUST_CRATES
    crate_prefixes = tuple(
        f"{cinfo.get('rel_dir', f'crates/{cname}').rstrip('/')}/"
        for cname, cinfo in crates_graph.items()
        if cinfo.get("rel_dir", f"crates/{cname}").rstrip("/") not in ("", ".")
    )
    rs_files = [
        f
        for f in files
        if f.endswith(".rs") and (f.startswith("crates/") or f.startswith(crate_prefixes))
    ]
    diff_spec = f"{base_sha}..{head_sha}" if is_main_commit else f"{base_sha}...{head_sha}"
    if rs_files and base_sha and head_sha:
        try:
            diff = _git_output(["diff", "-U0", diff_spec, "--", *rs_files], repo_root)
            for line in diff.splitlines():
                if not line.startswith(("+", "-")) or line.startswith(("+++", "---")):
                    continue
                body = line[1:].lstrip()
                if re.match(
                    r"^pub\s+(?:async\s+)?(?:unsafe\s+)?(?:const\s+)?(?:fn|struct|enum|trait|type|const|static|mod)\b",
                    body,
                ):
                    touches_public_api = True
                if any(tok in body for tok in ("#[frb", 'extern "C"', 'extern "system"', "no_mangle")):
                    touches_ffi_abi = True
        except subprocess.SubprocessError:
            touches_public_api = True

    ci_workflow_jobs: List[str] | None = None
    if CI_WORKFLOW_PATH in files:
        ci_workflow_jobs = inspect_ci_workflow_diff(
            base_sha, head_sha, repo_root=repo_root, is_main_commit=is_main_commit
        )

    cargo_affects_android_perf = inspect_cargo_android_perf_diff(
        base_sha,
        head_sha,
        files,
        repo_root=repo_root,
        rust_crates=crates_graph,
        is_main_commit=is_main_commit,
    )

    return {
        "touches_lockfile": touches_lockfile,
        "touches_ffi_abi": touches_ffi_abi,
        "touches_public_api": touches_public_api,
        "touches_android_cfg": touches_android_cfg,
        "ci_workflow_jobs": ci_workflow_jobs,
        "cargo_affects_android_perf": cargo_affects_android_perf,
    }


MAIN_FULL_TRIGGER_FILES: Set[str] = {
    "Cargo.toml",
    "Cargo.lock",
    "pubspec.yaml",
    "pubspec.lock",
}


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
        if f in WORKFLOW_SECURITY_TRIGGER_FILES or f.endswith("/Cargo.toml"):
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
                    extra_jobs.update(("guard-and-lint", "workflow-security"))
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
        if f.startswith(ANDROID_PERF_TRIGGER_PREFIXES) or f in ANDROID_PERF_TRIGGER_FILES or f.startswith(".cargo/"):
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
                    ("apps/bistre_app/android/", "apps/bistre_app/windows/", "apps/bistre_app/linux/")
                )
            )
            or (
                f.startswith("tools/")
                and not f.startswith("tools/bistre-tool/")
            )
            or f in ("pubspec.yaml", "pubspec.lock", "analysis_options.yaml")
        ):
            has_guard_lint = True
            has_flutter_ui = True
            has_dart_guard = True
        if f.endswith(".dart"):
            has_dart_guard = True
        if f.startswith("l10n/") or f == "docs/UI_DESIGN.md" or "/features/" in f:
            has_flutter_ui = True
            has_guard_lint = True
            has_dart_guard = True
        if f == "apps/bistre_app/integration_test/ui_frame_jank_trace_test.dart" or f.startswith(
            "apps/bistre_app/test_driver/"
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
        selected_jobs_set.add("guard-and-lint")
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
        selected_jobs_set.add("guard-and-lint")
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


def format_outputs(plan: Dict[str, Any]) -> Dict[str, str]:
    jobs = set(plan["selected_jobs"])
    rust_linux = "rust-linux" in jobs
    rust_windows = "rust-windows" in jobs
    desktop_linux = "flutter-desktop-linux" in jobs
    desktop_windows = "flutter-desktop-windows" in jobs
    rust_os = [
        *(["ubuntu-24.04"] if rust_linux else []),
        *(["windows-2025"] if rust_windows else []),
    ]
    rust_test_matrix = [
        *(
            [
                {
                    "os": "ubuntu-24.04",
                    "shard": 1,
                    "shards": 1,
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
                }
                for shard in (1, 2, 3, 4)
            ]
            if rust_windows
            else []
        ),
    ]
    desktop_os = [
        *(["ubuntu-24.04"] if desktop_linux else []),
        *(["windows-2025"] if desktop_windows else []),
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
        "ffi_roundtrip": str("ffi-roundtrip" in jobs).lower(),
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
