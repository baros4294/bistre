#!/usr/bin/env python3
"""Flat path-based CI planner for Bistre (stdlib only)."""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
from typing import Dict, Iterable, Sequence

PLAN_KEYS = (
    "rust",
    "windows_clippy",
    "bistre_tool",
    "workflow_checks",
    "packaging",
    "flutter",
    "linux_desktop",
    "android_clippy",
    "android_apk",
    "callgrind",
    "windows_rust",
    "windows_desktop",
    "nightly_audit",
)

ROOT_CARGO_FILES = frozenset({
    "Cargo.toml", "Cargo.lock", "rust-toolchain.toml", "clippy.toml", "deny.toml",
})
ANDROID_APK_CARGO_FILES = frozenset({"Cargo.lock", "rust-toolchain.toml"})
MAIN_FULL_FILES = frozenset({"Cargo.toml", "Cargo.lock", "pubspec.yaml", "pubspec.lock"})
GUARDED_DOCS = frozenset({
    "README.md", "AGENTS.md", "SOUL.md", "CONTRIBUTING.md", "SECURITY.md", "THIRD_PARTY_NOTICES.md",
    "docs/ARCHITECTURE.md", "docs/PROVIDERS_AGENT.md", "docs/UI_DESIGN.md", "docs/CI_RELEASE.md",
})
ANDROID_RUST_PREFIXES = (
    "crates/bistre-protocol-macros/",
    "crates/bistre-protocol/",
    "crates/bistre-runtime/",
    "crates/bistre-crypto/",
    "crates/bistre-platform/",
    "crates/bistre-storage/",
    "crates/bistre-catalog/",
    "crates/bistre-ota/",
    "crates/bistre-core/",
    "crates/bistre-ffi/",
)
DESKTOP_ONLY_RUST_PREFIXES = (
    "crates/bistre-daemon/",
    "crates/bistre-ipc-client/",
)
CALLGRIND_PREFIXES = (
    "crates/bistre-core/",
    "crates/bistre-storage/",
    "crates/bistre-protocol/",
    "crates/bistre-runtime/",
    "crates/bistre-catalog/",
)
WINDOWS_CLIPPY_PREFIXES = (
    "crates/bistre-ffi/",
    "crates/bistre-daemon/",
    "crates/bistre-ipc-client/",
    "crates/bistre-ota/",
    "crates/bistre-platform/",
    "crates/bistre-core/src/platform/",
)
FLUTTER_RUST_PREFIXES = (
    "crates/bistre-protocol-macros/",
    "crates/bistre-protocol/",
    "crates/bistre-ffi/",
)


def is_pr_scoped_dispatch(event: str, base_ref: str, pr_number: str) -> bool:
    return event == "workflow_dispatch" and base_ref == "main" and bool(re.fullmatch(r"[0-9]+", pr_number))


def should_plan_selectively(
    event: str, ref: str = "", base_ref: str = "", pr_number: str = "", *, full: bool = False
) -> bool:
    if full:
        return False
    ref = ref.strip()
    if event == "pull_request":
        return True
    if event == "push":
        return ref == "refs/heads/main"
    if event == "workflow_dispatch":
        return is_pr_scoped_dispatch(event, base_ref, pr_number) if (base_ref or pr_number) else (bool(ref) and ref != "refs/heads/main")
    return False


def is_non_guarded_doc(path: str) -> bool:
    is_txt = path.endswith(".txt") and not path.startswith(("apps/", "crates/", "packaging/", "tools/"))
    is_guarded = path in GUARDED_DOCS or (path.startswith(".agents/skills/") and path.endswith("/SKILL.md"))
    return (
        (path.endswith(".md") or is_txt or path in ("LICENSE", "NOTICE", "AUTHORS"))
        and not is_guarded and not path.startswith((".github/", ".config/"))
    )


def _full_plan(*, include_windows: bool, nightly_audit: bool) -> Dict[str, bool]:
    return {
        "rust": True,
        "windows_clippy": True,
        "bistre_tool": True,
        "workflow_checks": True,
        "packaging": True,
        "flutter": True,
        "linux_desktop": True,
        "android_clippy": True,
        "android_apk": True,
        "callgrind": True,
        "windows_rust": include_windows,
        "windows_desktop": include_windows,
        "nightly_audit": nightly_audit,
    }


def plan_changes(files: Sequence[str], *, is_main: bool = False) -> Dict[str, bool]:
    if is_main and any(f in MAIN_FULL_FILES for f in files):
        return _full_plan(include_windows=True, nightly_audit=False)
    if files and all(is_non_guarded_doc(f) for f in files):
        return dict.fromkeys(PLAN_KEYS, False)

    plan = dict.fromkeys(PLAN_KEYS, False)
    plan["workflow_checks"] = is_main
    pr_windows_desktop = False
    for f in files:
        if f.startswith(".github/"):
            plan["workflow_checks"] = True
            if f in (".github/workflows/ci.yml", ".github/scripts/ci_planner.py", ".github/scripts/install-rust.sh", ".github/scripts/with-download-retry.sh"):
                for k in ("rust", "windows_clippy", "flutter", "linux_desktop", "android_clippy", "android_apk", "callgrind"):
                    plan[k] = True
                if f == ".github/workflows/ci.yml":
                    pr_windows_desktop = True
            elif "android" in f or "gradle" in f:
                plan["android_clippy"] = plan["android_apk"] = True
            elif f.startswith(".github/actions/setup-flutter/") or f.endswith(("build-desktop-release.sh", "prune-flutter-sdk.sh")):
                plan["flutter"] = plan["linux_desktop"] = True
                pr_windows_desktop = True
            elif f.startswith(".github/actions/restore-linux-ffi/"):
                plan["flutter"] = plan["linux_desktop"] = True
            elif f.startswith(".github/actions/setup-rust/") or f.endswith("ci-helpers.sh"):
                plan["rust"] = plan["windows_clippy"] = plan["flutter"] = plan["linux_desktop"] = True
            elif "windows" in f:
                plan["windows_rust"] = plan["windows_desktop"] = True
                pr_windows_desktop = True
        if f in ROOT_CARGO_FILES or f.startswith((".cargo/", ".config/")):
            for k in ("rust", "windows_clippy", "bistre_tool", "workflow_checks", "flutter", "linux_desktop", "android_clippy", "callgrind"):
                plan[k] = True
            if f in ANDROID_APK_CARGO_FILES or f.startswith((".cargo/", ".config/")):
                plan["android_apk"] = True
        if f.startswith(("crates/", "tools/bistre-tool/")):
            plan["rust"] = True
            if f.startswith("tools/bistre-tool/"):
                plan["bistre_tool"] = True
            if f.startswith("crates/"):
                plan["linux_desktop"] = True
                if f.startswith(FLUTTER_RUST_PREFIXES):
                    plan["flutter"] = True
            f_lower = f.lower()
            if (
                f.startswith(WINDOWS_CLIPPY_PREFIXES)
                or f.endswith("Cargo.toml")
                or "win32" in f_lower
                or "windows" in f_lower
            ):
                plan["windows_clippy"] = True
        if f.startswith(ANDROID_RUST_PREFIXES):
            plan["android_clippy"] = True
        if f.startswith(CALLGRIND_PREFIXES) or f == ".guard/callgrind_baseline.json":
            plan["callgrind"] = True
        if f.startswith("apps/bistre_app/android/"):
            plan["android_clippy"] = plan["android_apk"] = True
            if f.startswith("apps/bistre_app/android/app/src/main/kotlin/"):
                plan["flutter"] = True
        elif f.startswith("tools/bistre_lints/"):
            plan["flutter"] = True
        elif f.startswith(("apps/", "l10n/", "docs/tokens/")) or f in ("pubspec.yaml", "pubspec.lock", "analysis_options.yaml", "docs/UI_DESIGN.md"):
            plan["flutter"] = plan["linux_desktop"] = True
        if f.startswith("packaging/"):
            plan["packaging"] = True
            plan["linux_desktop"] = True
        if f.startswith("tools/") and f.endswith(".py") or f == "docs/CI_RELEASE.md":
            plan["workflow_checks"] = True

    # Windows runs on main, merge_group, schedule, and full dispatch; PRs run
    # windows_desktop only when CI workflow, Flutter setup, or Windows scripts change.
    if is_main:
        plan["windows_clippy"] = plan["windows_clippy"] or plan["rust"]
        plan["windows_rust"] = plan["windows_rust"] or plan["rust"]
        plan["windows_desktop"] = plan["windows_desktop"] or plan["flutter"] or plan["linux_desktop"]
    else:
        plan["windows_rust"] = False
        plan["windows_desktop"] = pr_windows_desktop
    return plan


def format_outputs(plan: Dict[str, bool], *, pr_scoped_dispatch: bool = False) -> Dict[str, str]:
    out = {k: ("true" if plan.get(k, False) else "false") for k in PLAN_KEYS}
    out["pr_scoped_dispatch"] = "true" if pr_scoped_dispatch else "false"
    return out


def _read_changed(path: str) -> list[str]:
    return [ln.strip() for ln in pathlib.Path(path).read_text(encoding="utf-8").splitlines() if ln.strip()]


def main(argv: Iterable[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Bistre Flat CI Planner")
    for flag in ("--event", "--ref", "--base-ref", "--pr-number", "--changed-file"):
        p.add_argument(flag, required=(flag == "--event"), default="")
    p.add_argument("--full", action="store_true")
    p.add_argument("--release-pending", action="store_true")
    p.add_argument("--fallback", action="store_true")
    p.add_argument("--github-output", default=os.environ.get("GITHUB_OUTPUT", ""))
    args = p.parse_args(list(argv) if argv is not None else None)

    pr_dispatch = is_pr_scoped_dispatch(args.event, args.base_ref, args.pr_number)
    is_pr = args.event == "pull_request" or pr_dispatch
    is_nightly = args.event == "schedule" or (args.event == "workflow_dispatch" and args.full)

    if args.release_pending:
        plan = _full_plan(include_windows=True, nightly_audit=False)
    elif args.fallback:
        plan = _full_plan(include_windows=not is_pr, nightly_audit=is_nightly)
    elif not should_plan_selectively(args.event, args.ref, args.base_ref, args.pr_number, full=args.full) or not args.changed_file:
        plan = _full_plan(include_windows=not is_pr, nightly_audit=is_nightly)
    else:
        is_main = args.event == "push" and args.ref.strip() == "refs/heads/main" and not pr_dispatch
        plan = plan_changes(_read_changed(args.changed_file), is_main=is_main)

    outputs = format_outputs(plan, pr_scoped_dispatch=pr_dispatch)
    if args.github_output:
        with open(args.github_output, "a", encoding="utf-8", newline="\n") as fh:
            fh.write("".join(f"{k}={v}\n" for k, v in outputs.items()))
    print(json.dumps({"plan": plan, "outputs": outputs}, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
