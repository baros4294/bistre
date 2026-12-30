"""Git diff inspection, CI workflow job span parsing, and Cargo diff analysis.

Separates pure diff/manifest parsers from the effectful git subprocess shell.
Dependencies: Python standard library and `_ci_planner_cargo`.
"""

from __future__ import annotations

import collections
import pathlib
import re
import subprocess
from typing import Any, Collection, Dict, List, Set

try:
    import tomllib
except ImportError:  # pragma: no cover (Python 3.11+ provides tomllib in stdlib)
    tomllib = None  # type: ignore[assignment]

from _ci_planner_cargo import DEFAULT_RUST_CRATES, _resolve_android_and_desktop_crates

CI_WORKFLOW_PATH = ".github/workflows/ci.yml"

CI_WORKFLOW_GLOBAL_JOBS: Set[str] = {
    "plan",
    "ci-gate",
}

_HUNK_HEADER_RE = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")
_CI_JOB_KEY_RE = re.compile(r"^  ([A-Za-z0-9_-]+):\s*(?:#.*)?$")
_TOML_SECTION_RE = re.compile(r"^\[([^\]]+)\]\s*(?:#.*)?$")
_TOML_KEY_RE = re.compile(r"^([A-Za-z0-9_-]+)\s*=")
_PROFILE_PKG_SECTION_RE = re.compile(
    r'^profile\.(?:dev|release|test|bench)\.package\.(?:"([^"]+)"|([A-Za-z0-9_-]+))$'
)
_CARGO_TOML_VERSION_LINE_RE = re.compile(r'^version\s*=\s*"[^"]+"(?:\s*#.*)?$')
_CARGO_LOCK_VERSION_LINE_RE = re.compile(r'^version\s*=\s*"[^"]+"$')


def parse_ci_workflow_job_spans(workflow_text: str) -> Dict[str, tuple[int, int]] | None:
    """Parse 1-indexed `(start_line, end_line)` spans for top-level `jobs:` keys."""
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


def _map_line_to_span(lineno: int, spans: Dict[str, tuple[int, int]]) -> str | None:
    for key, (start_line, end_line) in spans.items():
        if start_line <= lineno <= end_line:
            return key
    return None


def _cargo_toml_line_skips_android_perf(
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
    if section == "workspace.package" and active_key == "version":
        return bracket_depth == 0 and bool(_CARGO_TOML_VERSION_LINE_RE.fullmatch(target_stripped))
    if section == "workspace" and active_key == "members":
        member_match = re.fullmatch(r'"([^"]+)"\s*,?(?:\s*#.*)?', target_stripped)
        if member_match:
            return member_match.group(1).rstrip("/") in desktop_only_dirs
    return False


def _parse_cargo_lock_blocks(
    lock_text: str,
) -> tuple[List[tuple[int, int, str]], Dict[str, Set[str]], Set[str]] | None:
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
    sourced_packages: Set[str] = set()
    for pkg in raw_packages:
        if not isinstance(pkg, dict):
            continue
        name = pkg.get("name")
        if not isinstance(name, str) or not name:
            continue
        if pkg.get("source") is not None:
            sourced_packages.add(name)
        bucket = dep_graph.setdefault(name, set())
        deps = pkg.get("dependencies")
        if isinstance(deps, list):
            for dep_entry in deps:
                if isinstance(dep_entry, str) and dep_entry.strip():
                    bucket.add(dep_entry.split()[0])
    local_packages = {name for name in dep_graph if name not in sourced_packages}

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
    return blocks, dep_graph, local_packages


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


def inspect_ci_workflow_diff(
    base_sha: str,
    head_sha: str,
    repo_root: pathlib.Path | None = None,
    *,
    is_main_commit: bool = False,
    known_jobs: Collection[str] | None = None,
) -> List[str] | None:
    """Return sorted isolated `ci.yml` job keys touched by the diff, or `None` to fail closed."""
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
                if (
                    job_key is None
                    or job_key in CI_WORKFLOW_GLOBAL_JOBS
                    or (known_jobs is not None and job_key not in known_jobs)
                ):
                    return None
                touched_jobs.add(job_key)
        if new_count > 0:
            assert new_spans is not None
            for lineno in range(new_start, new_start + new_count):
                job_key = _map_line_to_span(lineno, new_spans)
                if (
                    job_key is None
                    or job_key in CI_WORKFLOW_GLOBAL_JOBS
                    or (known_jobs is not None and job_key not in known_jobs)
                ):
                    return None
                touched_jobs.add(job_key)

    return sorted(touched_jobs) if touched_jobs else None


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
                if not _cargo_toml_line_skips_android_perf(
                    old_lines, lineno, desktop_only_crates, desktop_only_dirs
                ):
                    return True
        if new_count > 0:
            assert new_lines is not None
            for lineno in range(new_start, new_start + new_count):
                if not _cargo_toml_line_skips_android_perf(
                    new_lines, lineno, desktop_only_crates, desktop_only_dirs
                ):
                    return True
    return False


def _is_workspace_lock_version_replacement(
    old_lines: List[str],
    new_lines: List[str],
    old_lineno: int,
    new_lineno: int,
    old_pkg: str,
    new_pkg: str,
    workspace_crates: Set[str],
    old_local_packages: Set[str],
    new_local_packages: Set[str],
) -> bool:
    if old_pkg != new_pkg or old_pkg not in workspace_crates:
        return False
    if old_pkg not in old_local_packages or new_pkg not in new_local_packages:
        return False
    if not (1 <= old_lineno <= len(old_lines) and 1 <= new_lineno <= len(new_lines)):
        return False
    return bool(
        _CARGO_LOCK_VERSION_LINE_RE.fullmatch(old_lines[old_lineno - 1].strip())
        and _CARGO_LOCK_VERSION_LINE_RE.fullmatch(new_lines[new_lineno - 1].strip())
    )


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

    old_lines: List[str] | None = None
    new_lines: List[str] | None = None
    old_parsed: tuple[List[tuple[int, int, str]], Dict[str, Set[str]], Set[str]] | None = None
    new_parsed: tuple[List[tuple[int, int, str]], Dict[str, Set[str]], Set[str]] | None = None
    try:
        if any(old_count > 0 for _, old_count, _, _ in hunks):
            old_text = _git_output(["show", f"{old_ref}:Cargo.lock"], repo_root)
            old_lines = old_text.splitlines()
            old_parsed = _parse_cargo_lock_blocks(old_text)
            if old_parsed is None:
                return True
        if any(new_count > 0 for _, _, _, new_count in hunks):
            new_text = _git_output(["show", f"{head_sha}:Cargo.lock"], repo_root)
            new_lines = new_text.splitlines()
            new_parsed = _parse_cargo_lock_blocks(new_text)
            if new_parsed is None:
                return True
    except subprocess.SubprocessError:
        return True

    android_reachable: Set[str] = set(android_crates)
    desktop_reachable: Set[str] = set(desktop_only_crates)
    for parsed in (old_parsed, new_parsed):
        if parsed is None:
            continue
        _, dep_graph, _ = parsed
        android_reachable.update(
            _lock_reachable_packages(android_crates, dep_graph, blocked=desktop_only_crates)
        )
        desktop_reachable.update(_lock_reachable_packages(desktop_only_crates, dep_graph))

    workspace_crates = android_crates | desktop_only_crates
    touched_packages: Set[str] = set()
    skipped_workspace_version = False
    for old_start, old_count, new_start, new_count in hunks:
        if old_count == 0 and new_count == 0:
            return True
        if old_count == new_count and old_count > 0:
            assert old_parsed is not None and new_parsed is not None
            assert old_lines is not None and new_lines is not None
            old_blocks, _, old_local = old_parsed
            new_blocks, _, new_local = new_parsed
            for offset in range(old_count):
                old_lineno = old_start + offset
                new_lineno = new_start + offset
                old_pkg = _map_line_to_lock_pkg(old_lineno, old_blocks)
                new_pkg = _map_line_to_lock_pkg(new_lineno, new_blocks)
                if old_pkg is None or new_pkg is None:
                    return True
                if _is_workspace_lock_version_replacement(
                    old_lines,
                    new_lines,
                    old_lineno,
                    new_lineno,
                    old_pkg,
                    new_pkg,
                    workspace_crates,
                    old_local,
                    new_local,
                ):
                    skipped_workspace_version = True
                    continue
                touched_packages.add(old_pkg)
                touched_packages.add(new_pkg)
            continue
        if old_count > 0:
            assert old_parsed is not None
            old_blocks, _, _ = old_parsed
            for lineno in range(old_start, old_start + old_count):
                pkg = _map_line_to_lock_pkg(lineno, old_blocks)
                if pkg is None:
                    return True
                touched_packages.add(pkg)
        if new_count > 0:
            assert new_parsed is not None
            new_blocks, _, _ = new_parsed
            for lineno in range(new_start, new_start + new_count):
                pkg = _map_line_to_lock_pkg(lineno, new_blocks)
                if pkg is None:
                    return True
                touched_packages.add(pkg)

    if not touched_packages and not skipped_workspace_version:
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
    """Return True if root `Cargo.toml` or `Cargo.lock` diffs impact Android/FFI builds."""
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
    ci_workflow_known_jobs: Collection[str] | None = None,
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
                if any(
                    tok in body
                    for tok in ("#[frb", 'extern "C"', 'extern "system"', "no_mangle")
                ):
                    touches_ffi_abi = True
        except subprocess.SubprocessError:
            touches_public_api = True

    ci_workflow_jobs: List[str] | None = None
    if CI_WORKFLOW_PATH in files:
        ci_workflow_jobs = inspect_ci_workflow_diff(
            base_sha,
            head_sha,
            repo_root=repo_root,
            is_main_commit=is_main_commit,
            known_jobs=ci_workflow_known_jobs,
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
