#!/usr/bin/env python3
"""Bistre selective CI job planner (stdlib only)."""

from __future__ import annotations

import argparse
import collections
import json
import os
import pathlib
import re
import subprocess
import tomllib
from typing import Any, Collection, Dict, List, NamedTuple, Set

CI_WORKFLOW_PATH = ".github/workflows/ci.yml"
CI_WORKFLOW_GLOBAL_JOBS: Set[str] = {"plan", "ci-gate"}
ANDROID_EXCLUDED_CRATES: Set[str] = {"bistre-ipc-client", "bistre-daemon", "bistre-tool"}
ANDROID_CLIPPY_ROOTS: Set[str] = {"bistre-crypto", "bistre-core", "bistre-ffi"}

_DEFAULT_CRATE_SPECS = (
    ("bistre-protocol-macros", "crates/bistre-protocol-macros", ()),
    ("bistre-protocol", "crates/bistre-protocol", ("bistre-protocol-macros",)),
    ("bistre-crypto", "crates/bistre-crypto", ("bistre-protocol",)),
    ("bistre-ipc-client", "crates/bistre-ipc-client", ("bistre-protocol", "bistre-crypto")),
    ("bistre-storage", "crates/bistre-storage", ("bistre-protocol", "bistre-crypto")),
    ("bistre-core", "crates/bistre-core", ("bistre-protocol", "bistre-crypto", "bistre-ipc-client", "bistre-storage")),
    ("bistre-ffi", "crates/bistre-ffi", ("bistre-protocol", "bistre-crypto", "bistre-ipc-client", "bistre-storage", "bistre-core")),
    ("bistre-daemon", "crates/bistre-daemon", ("bistre-protocol", "bistre-crypto", "bistre-ipc-client", "bistre-storage", "bistre-core")),
    ("bistre-tool", "tools/bistre-tool", ()),
)
DEFAULT_RUST_CRATES: Dict[str, Dict[str, Any]] = {
    n: {"rel_dir": r, "workspace_deps": list(d)} for n, r, d in _DEFAULT_CRATE_SPECS
}

ALL_JOBS: List[str] = [
    "repo-guards", "workflow-security", "packaging-validate", "rust-linux", "rust-windows",
    "ffi-roundtrip", "flutter-test-linux", "flutter-desktop-linux", "flutter-desktop-windows", "android-arm64-16kb",
]
PR_EXCLUDED_JOBS: Set[str] = {"packaging-validate", "rust-windows", "android-arm64-16kb"}
MAIN_FULL_TRIGGER_FILES: Set[str] = {"Cargo.toml", "Cargo.lock", "pubspec.yaml", "pubspec.lock"}
ROOT_CARGO_FILES: Set[str] = {"Cargo.toml", "Cargo.lock", "rust-toolchain.toml", "clippy.toml", "deny.toml"}
CALLGRIND_PREFIXES = ("crates/bistre-core/", "crates/bistre-storage/", "crates/bistre-protocol/")
ANDROID_PERF_PREFIXES = (
    "android/", "apps/bistre_app/android/", "crates/bistre-ffi/",
    "apps/bistre_app/lib/app/", "apps/bistre_app/lib/bridge/",
)
ANDROID_PERF_FILES: Set[str] = {
    "apps/bistre_app/lib/main.dart", "apps/bistre_app/lib/main_android.dart",
    "apps/bistre_app/lib/platform/android_host_contract.dart", "rust-toolchain.toml",
    ".github/scripts/build-android-ffi.sh", ".github/scripts/run-android-emulator-perf.sh",
    ".github/scripts/android_perf_report.py",
}
DESKTOP_SHARED_PREFIXES = (
    "crates/bistre-ffi/", "crates/bistre-daemon/", "crates/bistre-ipc-client/", "crates/bistre-core/",
    "crates/bistre-crypto/", "crates/bistre-storage/", "crates/bistre-protocol/", "apps/bistre_app/lib/",
)
GUARDED_ROOT_DOCS: Set[str] = {
    "README.md", "AGENTS.md", "SOUL.md", "CONTRIBUTING.md", "SECURITY.md", "THIRD_PARTY_NOTICES.md",
    "docs/ARCHITECTURE.md", "docs/PROVIDERS_AGENT.md", "docs/UI_DESIGN.md", "docs/CI_RELEASE.md",
}


class _JobRule(NamedTuple):
    jobs: tuple[str, ...] = ()
    flags: tuple[str, ...] = ()


_FULL_FLAGS = (
    "direct_android", "android_perf", "dart_guard",
    "rust_full_workspace", "rust_callgrind", "warm_release_linux",
)
_FULL_RULE = _JobRule(tuple(ALL_JOBS), _FULL_FLAGS)
CI_WORKFLOW_JOB_MAP: Dict[str, _JobRule] = {
    "repo-guards": _JobRule(("repo-guards",)),
    "dart-lint": _JobRule((), ("dart_guard",)),
    "workflow-security": _JobRule(("workflow-security",)),
    "rust-lint-linux": _JobRule(("rust-linux",), ("rust_full_workspace",)),
    "rust-lint-windows-cross": _JobRule(("rust-linux",), ("rust_full_workspace",)),
    "rust-lint-android": _JobRule((), ("android_clippy",)),
    "rust-lint-windows": _JobRule(("rust-windows",), ("direct_windows_rust", "rust_full_workspace")),
    "rust-test": _JobRule(("rust-linux", "rust-windows"), ("rust_full_workspace",)),
    "ffi-roundtrip": _JobRule(("ffi-roundtrip",)),
    "flutter-test": _JobRule(("flutter-test-linux",), ("dart_guard",)),
    "flutter-desktop": _JobRule(("flutter-desktop-linux", "flutter-desktop-windows")),
    "android-apk-verify": _JobRule(("android-arm64-16kb",), ("direct_android", "android_perf")),
    "android-emulator-perf": _JobRule(("android-arm64-16kb",), ("direct_android", "android_perf")),
    "packaging-validate": _JobRule(("packaging-validate",)),
    "warm-release-linux-cache": _JobRule(("flutter-desktop-linux",), ("warm_release_linux",)),
    "rust-bench-stress": _JobRule(("rust-linux",), ("rust_full_workspace", "rust_callgrind")),
    "prune-caches": _JobRule(),
    "trigger-release-tag": _JobRule(),
    "trigger-automerge": _JobRule(),
}
_PLAN_FLAG_KEYS = (
    "dart_guard", "rust_full_workspace", "rust_callgrind",
    "android_clippy", "android_perf", "warm_release_linux",
)
_FLAG_TO_JOB = (
    ("guard", "repo-guards"), ("security", "workflow-security"), ("packaging", "packaging-validate"),
    ("rust_linux", "rust-linux"), ("rust_windows", "rust-windows"), ("ffi_boundary", "ffi-roundtrip"),
    ("flutter", "flutter-test-linux"), ("desktop_linux", "flutter-desktop-linux"),
    ("desktop_windows", "flutter-desktop-windows"), ("android", "android-arm64-16kb"),
)
_ROOT_CARGO_FLAGS = (
    "security", "rust_linux", "rust_windows", "flutter", "desktop_linux", "desktop_windows",
    "android", "guard", "dart_guard", "rust_full_workspace", "rust_callgrind", "warm_release_linux",
)
_FFI_BOUNDARY_FLAGS = (
    "guard", "rust_linux", "rust_windows", "flutter", "desktop_linux", "android", "dart_guard", "android_perf",
)
_HUNK_RE = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")
_JOB_KEY_RE = re.compile(r"^  ([A-Za-z0-9_-]+):\s*(?:#.*)?$")
_VERSION_ONLY_RE = re.compile(r'^version\s*=\s*"[^"]+"(?:\s*#.*)?$')


def _make_plan(selected_jobs: List[str], impacted: List[str], **flags: bool) -> Dict[str, Any]:
    return {"selected_jobs": selected_jobs, "impacted_crates": impacted, **{k: bool(flags.get(k, False)) for k in _PLAN_FLAG_KEYS}}


def discover_workspace_crates(repo_root: pathlib.Path) -> Dict[str, Dict[str, Any]]:
    try:
        ws = tomllib.loads((repo_root / "Cargo.toml").read_text(encoding="utf-8"))["workspace"]
        members = ws["members"]
    except (OSError, KeyError, TypeError, tomllib.TOMLDecodeError):
        return DEFAULT_RUST_CRATES
    ws_deps = ws.get("dependencies") if isinstance(ws.get("dependencies"), dict) else {}
    manifests: Dict[str, tuple[Dict[str, Any], str]] = {}
    for raw in members:
        mdir = repo_root / raw.strip() if isinstance(raw, str) else None
        if mdir is None or not (mdir / "Cargo.toml").is_file():
            continue
        try:
            data = tomllib.loads((mdir / "Cargo.toml").read_text(encoding="utf-8"))
            name, rel = data["package"]["name"], mdir.resolve().relative_to(repo_root.resolve()).as_posix().rstrip("/")
        except (OSError, KeyError, ValueError, tomllib.TOMLDecodeError):
            return DEFAULT_RUST_CRATES
        if isinstance(name, str) and rel not in ("", "."):
            manifests[name] = (data, rel)
    if not manifests:
        return DEFAULT_RUST_CRATES
    names, sections = set(manifests), ("dependencies", "dev-dependencies", "build-dependencies")
    out: Dict[str, Dict[str, Any]] = {}
    for name, (data, rel) in sorted(manifests.items()):
        tables = [data.get(s) for s in sections] + [cfg.get(s) for cfg in (data.get("target") or {}).values() if isinstance(cfg, dict) for s in sections]
        deps: Set[str] = set()
        for tbl in (t for t in tables if isinstance(t, dict)):
            for k, spec in tbl.items():
                if isinstance(spec, dict):
                    target = spec.get("package", k) if "path" in spec else (
                        ws_deps[k].get("package", k) if spec.get("workspace") is True and isinstance(ws_deps.get(k), dict) and "path" in ws_deps[k] else None
                    )
                    if isinstance(target, str) and target in names:
                        deps.add(target)
        out[name] = {"rel_dir": rel, "workspace_deps": sorted(deps)}
    return out


def reverse_closure(start: Set[str], crates: Dict[str, Dict[str, Any]], *, android: bool = False) -> Set[str]:
    skip = ANDROID_EXCLUDED_CRATES if android else set()
    rev: Dict[str, Set[str]] = {c: set() for c in crates}
    for cname, info in crates.items():
        if cname not in skip:
            for dep in info.get("workspace_deps", []):
                if dep in rev and dep not in skip:
                    rev[dep].add(cname)
    seen = {c for c in start if c not in skip}
    q = collections.deque(seen)
    while q:
        for nxt in rev.get(q.popleft(), ()):
            if nxt not in seen:
                seen.add(nxt)
                q.append(nxt)
    return seen


def is_windows_rust_file(path: str) -> bool:
    if not (path.startswith("crates/") and path.endswith(".rs")):
        return False
    if "/windows/" in path:
        return True
    name = pathlib.PurePosixPath(path).name.lower()
    if path.startswith("crates/bistre-core/src/platform/audio/"):
        return not ("/linux/" in path.lower() or "_linux" in name or name.startswith("linux_") or name == "linux.rs")
    return any(t in name for t in ("_windows", "winhttp", "win32")) or name.startswith("windows_") or name == "windows.rs"


def is_guarded_doc(path: str) -> bool:
    return path in GUARDED_ROOT_DOCS or (path.startswith(".agents/skills/") and path.endswith("/SKILL.md"))


def is_non_guarded_doc(path: str) -> bool:
    is_txt = path.endswith(".txt") and not path.startswith(("apps/", "crates/", "packaging/", "tools/"))
    return (
        (path.endswith(".md") or is_txt or path in ("LICENSE", "NOTICE", "AUTHORS"))
        and not is_guarded_doc(path) and not path.startswith((".github/", ".config/"))
    )


def parse_ci_workflow_job_spans(workflow_text: str) -> Dict[str, tuple[int, int]] | None:
    lines = workflow_text.splitlines()
    jobs_idx = next((i for i, ln in enumerate(lines) if re.match(r"^jobs:\s*(?:#.*)?$", ln)), None)
    if jobs_idx is None:
        return None
    starts, seen, end_line = [], set(), len(lines)
    for lineno in range(jobs_idx + 2, len(lines) + 1):
        ln = lines[lineno - 1]
        if ln and not ln[0].isspace() and not ln.startswith("#"):
            end_line = lineno - 1
            break
        if m := _JOB_KEY_RE.match(ln):
            if m.group(1) in seen:
                return None
            seen.add(m.group(1))
            starts.append((m.group(1), lineno))
    if not starts:
        return None
    return {k: (s, starts[i + 1][1] - 1 if i + 1 < len(starts) else end_line) for i, (k, s) in enumerate(starts)}


def _git_output(args: List[str], repo_root: pathlib.Path | None) -> str:
    return subprocess.check_output(["git", *args], cwd=str(repo_root) if repo_root else None, text=True, stderr=subprocess.DEVNULL)


def _diff_refs(base_sha: str, head_sha: str, repo_root: pathlib.Path | None, is_main: bool) -> tuple[str, str]:
    if is_main:
        return f"{base_sha}..{head_sha}", base_sha
    mb = _git_output(["merge-base", base_sha, head_sha], repo_root).strip()
    if not mb:
        raise ValueError("empty merge-base")
    return f"{base_sha}...{head_sha}", mb


def inspect_ci_workflow_diff(
    base_sha: str, head_sha: str, repo_root: pathlib.Path | None = None, *, is_main_commit: bool = False, known_jobs: Collection[str] | None = None
) -> List[str] | None:
    if not base_sha or not head_sha:
        return None
    try:
        spec, old_ref = _diff_refs(base_sha, head_sha, repo_root, is_main_commit)
        hunks = [
            (int(m.group(1)), int(m.group(2)) if m.group(2) else 1, int(m.group(3)), int(m.group(4)) if m.group(4) else 1)
            for ln in _git_output(["diff", "-U0", spec, "--", CI_WORKFLOW_PATH], repo_root).splitlines()
            if (m := _HUNK_RE.match(ln))
        ]
        if not hunks:
            return None
        old_spans = parse_ci_workflow_job_spans(_git_output(["show", f"{old_ref}:{CI_WORKFLOW_PATH}"], repo_root)) if any(oc > 0 for _, oc, _, _ in hunks) else None
        new_spans = parse_ci_workflow_job_spans(_git_output(["show", f"{head_sha}:{CI_WORKFLOW_PATH}"], repo_root)) if any(nc > 0 for _, _, _, nc in hunks) else None
    except (subprocess.SubprocessError, ValueError):
        return None
    touched: Set[str] = set()
    for os_, oc, ns, nc in hunks:
        if oc == 0 and nc == 0:
            return None
        for spans, start, count in ((old_spans, os_, oc), (new_spans, ns, nc)):
            if count and spans is None:
                return None
            for lineno in range(start, start + count):
                key = next((k for k, (a, b) in spans.items() if a <= lineno <= b), None)
                if key is None or key in CI_WORKFLOW_GLOBAL_JOBS or (known_jobs is not None and key not in known_jobs):
                    return None
                touched.add(key)
    return sorted(touched) if touched else None


def _is_version_only_cargo_diff(base_sha: str, head_sha: str, files: List[str], repo_root: pathlib.Path | None, is_main: bool) -> bool:
    cargo_files = [f for f in files if f in ("Cargo.toml", "Cargo.lock")]
    if not cargo_files or not base_sha or not head_sha:
        return False
    try:
        diff_text = _git_output(["diff", "-U0", _diff_refs(base_sha, head_sha, repo_root, is_main)[0], "--", *cargo_files], repo_root)
    except (subprocess.SubprocessError, ValueError):
        return False
    changed = [ln[1:].strip() for ln in diff_text.splitlines() if ln.startswith(("+", "-")) and not ln.startswith(("+++", "---"))]
    return bool(changed) and all(_VERSION_ONLY_RE.fullmatch(ln) for ln in changed)


def inspect_git_diff_flags(
    base_sha: str, head_sha: str, files: List[str], repo_root: pathlib.Path | None = None, *, is_main_commit: bool = False
) -> Dict[str, Any]:
    touches_ffi = any(f.startswith(("crates/bistre-ffi/", "apps/bistre_app/lib/bridge/")) or f == "apps/bistre_app/test/ffi_roundtrip_test.dart" for f in files)
    rs_files = [f for f in files if f.endswith(".rs") and f.startswith("crates/")]
    if not touches_ffi and rs_files and base_sha and head_sha:
        try:
            spec = f"{base_sha}..{head_sha}" if is_main_commit else f"{base_sha}...{head_sha}"
            diff = _git_output(["diff", "-U0", spec, "--", *rs_files], repo_root)
            touches_ffi = any(
                ln.startswith(("+", "-")) and not ln.startswith(("+++", "---"))
                and any(t in ln[1:] for t in ('extern "C"', 'extern "system"', "no_mangle"))
                for ln in diff.splitlines()
            )
        except subprocess.SubprocessError:
            pass
    return {
        "touches_lockfile": any(f in ("Cargo.lock", "pubspec.lock", "Cargo.toml", "rust-toolchain.toml") for f in files),
        "touches_ffi_abi": touches_ffi,
        "ci_workflow_jobs": inspect_ci_workflow_diff(base_sha, head_sha, repo_root, is_main_commit=is_main_commit, known_jobs=CI_WORKFLOW_JOB_MAP) if CI_WORKFLOW_PATH in files else None,
        "cargo_affects_android_perf": any(f in ("Cargo.toml", "Cargo.lock") for f in files) and not _is_version_only_cargo_diff(base_sha, head_sha, files, repo_root, is_main_commit),
    }


def _route_github_script(path: str) -> _JobRule:
    name = pathlib.PurePosixPath(path).name
    if name in ("ci_planner.py", "with-download-retry.sh", "install-rust.sh"):
        return _FULL_RULE
    for match, rule in (
        ("android" in name or name.startswith("gradle"), _JobRule(("repo-guards", "workflow-security", "android-arm64-16kb"), ("direct_android", "android_perf"))),
        (name == "build-desktop-release.sh", _JobRule(("repo-guards", "workflow-security", "flutter-desktop-linux", "flutter-desktop-windows"), ("warm_release_linux",))),
        (name.startswith("ensure-windows"), _JobRule(("repo-guards", "workflow-security", "rust-windows", "flutter-desktop-windows"), ("direct_windows_rust",))),
        (name == "ci-helpers.sh", _JobRule(("repo-guards", "workflow-security", "rust-linux", "flutter-test-linux"), ("dart_guard",))),
        (name.startswith("test_") or name == "prune_caches.py", _JobRule(("repo-guards", "workflow-security"))),
    ):
        if match:
            return rule
    return _FULL_RULE


def _apply_rule(rule: _JobRule, st: Dict[str, Any]) -> None:
    st["extra_jobs"].update(rule.jobs)
    for flag in rule.flags:
        st[flag] = True


def _route_file(f: str, flags: Dict[str, Any], st: Dict[str, Any], is_main: bool) -> None:
    if is_guarded_doc(f):
        st["guard"], st["security"] = True, st["security"] or (f == "docs/CI_RELEASE.md")
    if f.startswith(".github/"):
        st["guard"] = st["security"] = True
        if f == CI_WORKFLOW_PATH:
            scoped = flags.get("ci_workflow_jobs")
            if isinstance(scoped, list) and scoped and all(j in CI_WORKFLOW_JOB_MAP for j in scoped):
                st["extra_jobs"].update(("repo-guards", "workflow-security"))
                for jk in scoped:
                    _apply_rule(CI_WORKFLOW_JOB_MAP[jk], st)
            else:
                _apply_rule(_FULL_RULE, st)
        elif f.startswith(".github/scripts/"):
            _apply_rule(_route_github_script(f), st)
        elif f.startswith(".github/actions/setup-rust/"):
            st["rust_linux"] = st["rust_full_workspace"] = True
        elif f.startswith(".github/actions/setup-flutter/"):
            st["flutter"] = st["desktop_linux"] = st["dart_guard"] = True
    if f in ROOT_CARGO_FILES or f.startswith(".cargo/"):
        st.update(dict.fromkeys(_ROOT_CARGO_FLAGS, True))
        if f in ("Cargo.toml", "Cargo.lock"):
            st["extra_jobs"].add("ffi-roundtrip")
            st["android_perf"] |= bool(flags.get("cargo_affects_android_perf", True))
        else:
            st["ffi_boundary"] = True
    for cond, keys in (
        (f.startswith(".config/"), ("rust_linux", "rust_windows", "guard", "rust_full_workspace")),
        (f.startswith("packaging/"), ("packaging", "guard")),
        (f.startswith("packaging/") and not f.startswith(("packaging/windows/", "packaging/linux/")), ("desktop_linux", "desktop_windows")),
        (f.startswith(ANDROID_PERF_PREFIXES) or f in ANDROID_PERF_FILES or f.startswith(".cargo/"), ("android_perf",)),
        (f.startswith(CALLGRIND_PREFIXES) or f == ".guard/callgrind_baseline.json", ("rust_callgrind", "rust_linux", "guard")),
        (f.startswith(("crates/", "apps/bistre_app/lib/bridge/")) or f == "apps/bistre_app/test/ffi_roundtrip_test.dart", ("rust_linux", "guard")),
        (is_windows_rust_file(f), ("rust_windows", "direct_windows_rust", "desktop_windows")),
        (f.startswith(("crates/bistre-ffi/", "apps/bistre_app/lib/bridge/")) or f == "apps/bistre_app/test/ffi_roundtrip_test.dart", ("ffi_boundary",)),
        (f.startswith("apps/bistre_app/android/"), ("android", "direct_android", "guard", "dart_guard")),
        (f.startswith("apps/bistre_app/android/app/src/main/kotlin/"), ("flutter",)),
        (f.startswith(DESKTOP_SHARED_PREFIXES), ("desktop_linux", "desktop_windows") if is_main else ("desktop_linux",)),
        (f.startswith(("apps/bistre_app/windows/", "packaging/windows/")), ("desktop_windows", "guard")),
        (f.startswith(("apps/bistre_app/linux/", "packaging/linux/")), ("desktop_linux", "guard")),
        (f.startswith(("test/goldens/", "l10n/")) or "/test/goldens/" in f or f == "docs/UI_DESIGN.md" or "/features/" in f, ("flutter", "guard", "dart_guard")),
        ((f.startswith("apps/") and not f.startswith(("apps/bistre_app/android/", "apps/bistre_app/windows/", "apps/bistre_app/linux/"))) or f in ("pubspec.yaml", "pubspec.lock", "analysis_options.yaml"), ("guard", "flutter", "dart_guard")),
        (f in ("pubspec.yaml", "pubspec.lock"), ("desktop_linux", "desktop_windows")),
        (f.endswith(".dart"), ("dart_guard",)),
        (f.startswith("apps/bistre_app/test_driver/"), ("desktop_linux", "dart_guard", "desktop_windows") if is_main else ("desktop_linux", "dart_guard")),
    ):
        if cond:
            st.update(dict.fromkeys(keys, True))
    if f.startswith("tools/") and not f.startswith("tools/bistre-tool/"):
        st["guard"] = True
        st["flutter"] |= not f.endswith(".py")
        st["dart_guard"] |= not f.endswith(".py")
        st["security"] |= not f.startswith("tools/bistre_lints/")


def plan_single_pr(
    files: List[str], flags: Dict[str, Any], rust_crates: Dict[str, Dict[str, Any]] | None = None, *, is_main_commit: bool = False
) -> Dict[str, Any]:
    crates = rust_crates if rust_crates is not None else DEFAULT_RUST_CRATES
    if is_main_commit and any(f in MAIN_FULL_TRIGGER_FILES for f in files):
        main_ap = (
            any(f in ("pubspec.yaml", "pubspec.lock") or f in ANDROID_PERF_FILES or f.startswith((*ANDROID_PERF_PREFIXES, ".cargo/")) for f in files)
            or bool(flags.get("touches_ffi_abi"))
            or (any(f in ("Cargo.toml", "Cargo.lock") for f in files) and bool(flags.get("cargo_affects_android_perf", True)))
        )
        warm = any(f in ("Cargo.toml", "Cargo.lock", "rust-toolchain.toml") or f.startswith(".cargo/") for f in files)
        return _make_plan(list(ALL_JOBS), sorted(crates), dart_guard=True, rust_full_workspace=True, rust_callgrind=True, android_clippy=True, android_perf=main_ap, warm_release_linux=warm)
    if files and all(is_non_guarded_doc(f) for f in files):
        return _make_plan([], [])

    dir_map = sorted(((f"{i['rel_dir'].rstrip('/')}/", n) for n, i in crates.items()), key=lambda x: len(x[0]), reverse=True)
    touched = {n for f in files for pref, n in dir_map if f.startswith(pref)}
    impacted = reverse_closure(touched, crates)
    st: Dict[str, Any] = dict.fromkeys(
        ("guard", "security", "packaging", "rust_linux", "rust_windows", "flutter", "desktop_linux", "desktop_windows",
         "android", "ffi_boundary", "direct_android", "direct_windows_rust", *_PLAN_FLAG_KEYS),
        False,
    )
    st.update(
        extra_jobs=set(), guard=bool(touched), security=bool(flags.get("touches_lockfile")),
        rust_linux=bool(touched), rust_windows=bool(touched) and is_main_commit,
        ffi_boundary=bool(flags.get("touches_ffi_abi")), rust_full_workspace=bool(flags.get("touches_lockfile")),
        android_clippy=bool(reverse_closure(touched, crates, android=True) & ANDROID_CLIPPY_ROOTS),
    )
    for f in files:
        _route_file(f, flags, st, is_main_commit)
    if st["ffi_boundary"]:
        st.update(dict.fromkeys(_FFI_BOUNDARY_FLAGS, True))
        st["desktop_windows"] |= is_main_commit

    selected = set(st["extra_jobs"]) | {job for flag, job in _FLAG_TO_JOB if st[flag]}
    st["dart_guard"] |= "flutter-test-linux" in selected
    if not is_main_commit:
        excluded = set(PR_EXCLUDED_JOBS) - ({"android-arm64-16kb"} if st["direct_android"] else set()) - ({"rust-windows"} if st["direct_windows_rust"] else set())
        selected.difference_update(excluded)
    if not selected and files:
        selected.add("repo-guards")
    st["rust_full_workspace"] |= ("rust-linux" in selected or "rust-windows" in selected) and not impacted
    st["android_clippy"] |= "rust-linux" in selected and st["rust_full_workspace"]
    return _make_plan([j for j in ALL_JOBS if j in selected], sorted(impacted), **{k: st[k] for k in _PLAN_FLAG_KEYS})


def format_outputs(plan: Dict[str, Any]) -> Dict[str, str]:
    jobs = set(plan["selected_jobs"])
    rl, rw, ffi = "rust-linux" in jobs, "rust-windows" in jobs, "ffi-roundtrip" in jobs
    dl, dw = "flutter-desktop-linux" in jobs, "flutter-desktop-windows" in jobs
    full_ws = bool(plan.get("rust_full_workspace", True))
    impacted = [] if full_ws else list(plan.get("impacted_crates", []))
    rust_os = [*([{"os": "ubuntu-24.04", "label": "Linux"}] if rl or (ffi and not rw) else []), *([{"os": "windows-2025", "label": "Windows"}] if rw else [])]
    win_shards = 4 if (full_ws or not impacted or "bistre-core" in impacted) else 1
    rust_test = [
        *([{"os": "ubuntu-24.04", "shard": 1, "shards": 1, "label": "Linux"}] if rl else []),
        *([{"os": "windows-2025", "shard": s, "shards": win_shards, "label": "Windows" if win_shards == 1 else f"Windows Shard {s}/{win_shards}"} for s in range(1, win_shards + 1)] if rw else []),
    ]
    desktop_os = [*([{"os": "ubuntu-24.04", "label": "Linux"}] if dl else []), *([{"os": "windows-2025", "label": "Windows"}] if dw else [])]
    b = lambda v: "true" if v else "false"
    return {
        "security": b("workflow-security" in jobs), "packaging": b("packaging-validate" in jobs),
        "rust_linux": b(rl), "rust_windows": b(rw), "rust_test": b(bool(rust_test)),
        "rust_os_matrix": json.dumps(rust_os, separators=(",", ":")), "rust_test_matrix": json.dumps(rust_test, separators=(",", ":")),
        "ffi_roundtrip": b(ffi), "flutter": b("flutter-test-linux" in jobs),
        "desktop_linux": b(dl), "desktop_windows": b(dw), "desktop_os_matrix": json.dumps(desktop_os, separators=(",", ":")),
        "android": b("android-arm64-16kb" in jobs), "android_clippy": b(bool(plan.get("android_clippy", False))),
        "android_perf": b(bool(plan.get("android_perf", "android-arm64-16kb" in jobs))),
        "dart_guard": b(bool(plan.get("dart_guard", True))), "rust_full_workspace": b(full_ws),
        "rust_callgrind": b(bool(plan.get("rust_callgrind", False))),
        "warm_release_linux": b(bool(plan.get("warm_release_linux", False))),
        "impacted_crates": json.dumps(impacted, separators=(",", ":")),
    }


def is_pr_scoped_dispatch(event: str, base_ref: str, pr_number: str) -> bool:
    return event == "workflow_dispatch" and base_ref == "main" and bool(re.fullmatch(r"[0-9]+", pr_number))


def should_plan_selectively(event: str, ref: str = "", base_ref: str = "", pr_number: str = "", *, full: bool = False) -> bool:
    if full:
        return False
    ref = ref.strip()
    if event == "pull_request":
        return True
    if event == "push":
        return ref == "refs/heads/main"
    return (is_pr_scoped_dispatch(event, base_ref, pr_number) if (base_ref or pr_number) else (bool(ref) and ref != "refs/heads/main")) if event == "workflow_dispatch" else False


def _fallback_plan(crates: Dict[str, Dict[str, Any]], *, pr_only: bool) -> Dict[str, Any]:
    return (
        _make_plan(["repo-guards", "workflow-security", "rust-linux", "flutter-test-linux", "flutter-desktop-linux"], [], **{k: k != "warm_release_linux" for k in _PLAN_FLAG_KEYS})
        if pr_only
        else _make_plan(list(ALL_JOBS), sorted(crates), **{k: True for k in _PLAN_FLAG_KEYS})
    )


def main() -> int:
    p = argparse.ArgumentParser(description="Bistre Selective CI Planner")
    for flag in ("--event", "--ref", "--base-ref", "--pr-number", "--base-sha", "--head-sha", "--changed-file"):
        p.add_argument(flag, required=(flag == "--event"), default="")
    p.add_argument("--full", action="store_true")
    p.add_argument("--fallback", action="store_true")
    p.add_argument("--github-output", default=os.environ.get("GITHUB_OUTPUT", ""))
    args = p.parse_args()

    repo_root, pr_dispatch = pathlib.Path.cwd(), is_pr_scoped_dispatch(args.event, args.base_ref, args.pr_number)
    crates = discover_workspace_crates(repo_root)
    if args.fallback:
        plan = _fallback_plan(crates, pr_only=(args.event == "pull_request" or pr_dispatch))
    elif not should_plan_selectively(args.event, args.ref, args.base_ref, args.pr_number, full=args.full) or not args.changed_file:
        plan = _fallback_plan(crates, pr_only=False)
    else:
        files = [ln.strip() for ln in pathlib.Path(args.changed_file).read_text(encoding="utf-8").splitlines() if ln.strip()]
        is_main = args.event == "push" and args.ref.strip() == "refs/heads/main" and not pr_dispatch
        plan = plan_single_pr(files, inspect_git_diff_flags(args.base_sha, args.head_sha, files, repo_root=repo_root, is_main_commit=is_main), rust_crates=crates, is_main_commit=is_main)

    outputs = {**format_outputs(plan), "pr_scoped_dispatch": "true" if pr_dispatch else "false"}
    if args.github_output:
        with open(args.github_output, "a", encoding="utf-8", newline="\n") as fh:
            fh.write("".join(f"{k}={v}\n" for k, v in outputs.items()))
    print(json.dumps({"plan": plan, "outputs": outputs}, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
