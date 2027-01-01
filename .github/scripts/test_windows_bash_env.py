#!/usr/bin/env python3
"""Stdlib-only guard preventing unguarded MSYS2-mangled /FLAG env vars in Windows bash steps."""

from __future__ import annotations

import pathlib
import re
import unittest
from typing import Iterable, List, Tuple

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
GITHUB_DIR = SCRIPTS_DIR.parent
WORKFLOWS_DIR = GITHUB_DIR / "workflows"
ACTIONS_DIR = GITHUB_DIR / "actions"

# MSVC / Windows toolchain env vars whose leading-slash flags (/MP, /O1, /OPT:REF)
# are mangled by MSYS2 Git Bash into Windows paths (for example C:/Program Files/Git/MP4)
# unless excluded via MSYS2_ENV_CONV_EXCL.
MSVC_FLAG_ENV_VARS = frozenset({
    "CL",
    "_CL_",
    "LINK",
    "_LINK_",
    "CFLAGS",
    "CXXFLAGS",
    "LDFLAGS",
    "RCFLAGS",
})

# Matches a single slash-prefixed flag token (for example /MP2, /MP4, /O1, /OPT:REF)
# rather than a multi-segment POSIX path (/tmp/foo, /usr/bin/env).
_SLASH_FLAG_RE = re.compile(r"^/[A-Za-z][A-Za-z0-9_:=+-]*$")
_VAR_ASSIGN_RE = re.compile(
    r"""(?<![A-Za-z0-9_])([A-Za-z_][A-Za-z0-9_]*)=("([^"\\]*)"|'([^'\\]*)'|([^\s;|&]+))"""
)
_VAR_REF_RE = re.compile(r"^\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?$")
_ENV_CONV_EXCL_RE = re.compile(
    r"""MSYS2_ENV_CONV_EXCL=(?:"([^"]*)"|'([^']*)'|([^\s;|&]+))"""
)


def _indent_of(line: str) -> int:
    return len(line) - len(line.lstrip(" "))


def _strip_quotes(val: str) -> str:
    val = val.strip()
    if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
        return val[1:-1]
    return val


def _is_slash_flag_value(raw: str) -> bool:
    """Return True if raw starts with a leading-slash MSVC/Win32 flag token."""
    tokens = raw.strip().split()
    return bool(tokens) and bool(_SLASH_FLAG_RE.match(tokens[0]))


def _extract_windows_bash_steps(text: str, *, is_action: bool) -> List[Tuple[str, str, List[Tuple[int, str, str]], List[Tuple[int, str]]]]:
    """Parse workflow or composite action YAML with stdlib only.

    Returns a list of (scope_label, shell_name, env_entries, run_lines) tuples for
    steps that run on Windows under bash.
      - env_entries: [(line_no, key, value), ...]
      - run_lines: [(line_no, line_text), ...]
    """
    lines = text.splitlines()
    results: List[Tuple[str, str, List[Tuple[int, str, str]], List[Tuple[int, str]]]] = []

    current_job = "<action>" if is_action else ""
    job_indent = -1
    job_is_windows = is_action
    job_env: List[Tuple[int, str, str]] = []

    in_steps = False
    steps_indent = -1
    step_indent = -1
    step_name = ""
    step_shell = ""
    step_if = ""
    step_env: List[Tuple[int, str, str]] = []
    step_run: List[Tuple[int, str]] = []

    def flush_step() -> None:
        nonlocal step_name, step_shell, step_if, step_env, step_run
        if step_indent < 0:
            return
        runs_on_windows = job_is_windows
        if is_action:
            cond = step_if.lower()
            if "linux" in cond and "windows" not in cond and "!=" not in cond:
                runs_on_windows = False
            elif "runner.os != 'windows'" in cond or 'runner.os != "windows"' in cond:
                runs_on_windows = False
        if runs_on_windows and step_shell.lower() == "bash":
            label = f"{current_job}:{step_name or '<unnamed>'}"
            results.append((label, step_shell, list(job_env) + list(step_env), list(step_run)))
        step_name = ""
        step_shell = ""
        step_if = ""
        step_env = []
        step_run = []

    i = 0
    n = len(lines)
    while i < n:
        line = lines[i]
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            i += 1
            continue
        indent = _indent_of(line)

        if not is_action:
            if stripped == "jobs:" and indent == 0:
                i += 1
                continue
            if indent == 2 and stripped.endswith(":") and not stripped.startswith("-"):
                flush_step()
                step_indent = -1
                in_steps = False
                current_job = stripped[:-1].strip()
                job_indent = indent
                job_is_windows = False
                job_env = []
                i += 1
                continue
            if current_job and indent == job_indent + 2 and not in_steps:
                if stripped.startswith("runs-on:"):
                    val = stripped.split(":", 1)[1].strip().lower()
                    job_is_windows = "windows" in val
                    i += 1
                    continue
                if stripped == "env:":
                    env_indent = indent
                    i += 1
                    while i < n:
                        el = lines[i]
                        es = el.strip()
                        if not es or es.startswith("#"):
                            i += 1
                            continue
                        if _indent_of(el) <= env_indent:
                            break
                        if ":" in es:
                            k, v = es.split(":", 1)
                            job_env.append((i + 1, k.strip(), _strip_quotes(v)))
                        i += 1
                    continue

        if stripped == "steps:":
            flush_step()
            step_indent = -1
            in_steps = True
            steps_indent = indent
            i += 1
            continue

        if in_steps and indent <= steps_indent and not stripped.startswith("- "):
            flush_step()
            step_indent = -1
            in_steps = False
            continue

        if in_steps and stripped.startswith("- "):
            if step_indent < 0 or indent == step_indent:
                flush_step()
                step_indent = indent
                rest = stripped[2:].strip()
                if rest.startswith("name:"):
                    step_name = _strip_quotes(rest.split(":", 1)[1])
                elif rest.startswith("shell:"):
                    step_shell = _strip_quotes(rest.split(":", 1)[1])
                elif rest.startswith("if:"):
                    step_if = rest.split(":", 1)[1].strip()
                elif rest.startswith("run:"):
                    val = rest.split(":", 1)[1].strip()
                    if val in ("|", "|-", "|+", ">", ">-", ">+"):
                        block_indent = step_indent + 2
                        i += 1
                        while i < n:
                            rl = lines[i]
                            if rl.strip() and _indent_of(rl) <= block_indent:
                                break
                            step_run.append((i + 1, rl))
                            i += 1
                        continue
                    step_run.append((i + 1, val))
                i += 1
                continue

        if in_steps and step_indent >= 0 and indent > step_indent:
            if stripped.startswith("name:"):
                step_name = _strip_quotes(stripped.split(":", 1)[1])
            elif stripped.startswith("shell:"):
                step_shell = _strip_quotes(stripped.split(":", 1)[1])
            elif stripped.startswith("if:"):
                step_if = stripped.split(":", 1)[1].strip()
            elif stripped == "env:":
                env_indent = indent
                i += 1
                while i < n:
                    el = lines[i]
                    es = el.strip()
                    if not es or es.startswith("#"):
                        i += 1
                        continue
                    if _indent_of(el) <= env_indent:
                        break
                    if ":" in es:
                        k, v = es.split(":", 1)
                        step_env.append((i + 1, k.strip(), _strip_quotes(v)))
                    i += 1
                continue
            elif stripped.startswith("run:"):
                val = stripped.split(":", 1)[1].strip()
                if val in ("|", "|-", "|+", ">", ">-", ">+"):
                    run_key_indent = indent
                    i += 1
                    while i < n:
                        rl = lines[i]
                        if rl.strip() and _indent_of(rl) <= run_key_indent:
                            break
                        step_run.append((i + 1, rl))
                        i += 1
                    continue
                step_run.append((i + 1, val))
        i += 1

    flush_step()
    return results


def _env_var_excluded(var_name: str, excl_values: Iterable[str]) -> bool:
    for excl in excl_values:
        parts = [p.strip() for p in excl.split(";") if p.strip()]
        if "*" in parts or var_name in parts:
            return True
    return False


def find_unguarded_windows_slash_env_vars(text: str, *, source: str, is_action: bool = False) -> List[str]:
    """Return human-readable violation strings for unguarded /FLAG env vars in Windows bash steps."""
    violations: List[str] = []
    for label, _shell, env_entries, run_lines in _extract_windows_bash_steps(text, is_action=is_action):
        step_excl = [v for _, k, v in env_entries if k == "MSYS2_ENV_CONV_EXCL"]

        # 1. Check YAML env: entries on the job or step.
        for line_no, key, val in env_entries:
            if key in MSVC_FLAG_ENV_VARS and _is_slash_flag_value(val):
                if not _env_var_excluded(key, step_excl):
                    violations.append(
                        f"{source}:{line_no} ({label}): env var {key}={val!r} starts with '/' "
                        "in a Windows bash step without MSYS2_ENV_CONV_EXCL"
                    )

        # 2. Scan bash run: lines, tracking shell variables holding leading-slash flags.
        slash_flag_vars: dict[str, str] = {}
        block_excl = list(step_excl)
        for line_no, raw_line in run_lines:
            code = raw_line.split("#", 1)[0]
            if not code.strip():
                continue

            line_excl = list(block_excl)
            for m in _ENV_CONV_EXCL_RE.finditer(code):
                excl_val = next(g for g in m.groups() if g is not None)
                line_excl.append(excl_val)
                if re.search(r"(?:^|[;&|]\s*)export\s+MSYS2_ENV_CONV_EXCL=", code):
                    block_excl.append(excl_val)

            for m in _VAR_ASSIGN_RE.finditer(code):
                var_name = m.group(1)
                val = next(g for g in m.groups()[2:] if g is not None)

                resolved_flag: str | None = None
                if _is_slash_flag_value(val):
                    resolved_flag = val
                    slash_flag_vars[var_name] = val
                else:
                    ref_match = _VAR_REF_RE.match(val)
                    if ref_match and ref_match.group(1) in slash_flag_vars:
                        resolved_flag = slash_flag_vars[ref_match.group(1)]

                if resolved_flag is None:
                    continue

                is_msvc_env = var_name in MSVC_FLAG_ENV_VARS
                is_exported = bool(re.search(rf"(?:^|[;&|]\s*)export\s+{re.escape(var_name)}=", code))
                if (is_msvc_env or is_exported) and not _env_var_excluded(var_name, line_excl):
                    violations.append(
                        f"{source}:{line_no} ({label}): unguarded {var_name}={val!r} "
                        f"(resolves to {resolved_flag!r}) in Windows bash step; MSYS2 mangles "
                        "leading '/' env vars into Windows paths"
                    )
    return violations


class WindowsBashEnvGuardTests(unittest.TestCase):
    def test_detects_pr1432_indirect_cl_flag_pattern(self) -> None:
        bad_wf = """\
name: CI
jobs:
  windows-desktop:
    runs-on: windows-2025
    steps:
      - name: Build Windows bundle
        shell: bash
        run: |
          if [ "$rust_active" = "true" ]; then
            flutter_cl_flags="/MP2"
          else
            flutter_cl_flags="/MP4"
          fi
          CMAKE_BUILD_PARALLEL_LEVEL=2 CL="$flutter_cl_flags" bash build.sh
"""
        hits = find_unguarded_windows_slash_env_vars(bad_wf, source="synthetic.yml")
        self.assertEqual(len(hits), 1, f"expected 1 violation, got {hits}")
        self.assertIn("CL=", hits[0])

    def test_detects_direct_cl_and_yaml_env_and_export(self) -> None:
        bad_wf = """\
name: CI
jobs:
  win-job:
    runs-on: windows-2025
    steps:
      - name: Direct inline CL
        shell: bash
        run: CL="/MP4" flutter build windows
      - name: Exported CL
        shell: bash
        run: |
          export CL="/MP2"
          flutter build windows
      - name: YAML env CL
        shell: bash
        env:
          CL: /MP4
        run: flutter build windows
"""
        hits = find_unguarded_windows_slash_env_vars(bad_wf, source="synthetic.yml")
        self.assertEqual(len(hits), 3, f"expected 3 violations, got {hits}")

    def test_allows_guarded_and_non_flag_values(self) -> None:
        ok_wf = """\
name: CI
jobs:
  windows-desktop:
    runs-on: windows-2025
    steps:
      - name: Guarded CL
        shell: bash
        run: MSYS2_ENV_CONV_EXCL="CL" CL="/MP2" flutter build windows
      - name: Normal POSIX paths and numeric env
        shell: bash
        env:
          RUSTFLAGS: --remap-path-prefix=/workspace=/bistre
        run: |
          tmp_dir="/tmp/bistre-smoke"
          CMAKE_BUILD_PARALLEL_LEVEL=2 bash build.sh
  linux-desktop:
    runs-on: ubuntu-24.04
    steps:
      - name: Non-Windows job ignored
        shell: bash
        run: CL="/MP4" echo ok
"""
        hits = find_unguarded_windows_slash_env_vars(ok_wf, source="synthetic.yml")
        self.assertEqual(hits, [])

    def test_repo_workflows_and_actions_have_no_unguarded_windows_slash_env_vars(self) -> None:
        all_hits: List[str] = []
        for wf in sorted(WORKFLOWS_DIR.glob("*.yml")):
            all_hits.extend(
                find_unguarded_windows_slash_env_vars(
                    wf.read_text(encoding="utf-8"),
                    source=str(wf.relative_to(GITHUB_DIR.parent)),
                    is_action=False,
                )
            )
        for action in sorted(ACTIONS_DIR.glob("*/action.yml")):
            all_hits.extend(
                find_unguarded_windows_slash_env_vars(
                    action.read_text(encoding="utf-8"),
                    source=str(action.relative_to(GITHUB_DIR.parent)),
                    is_action=True,
                )
            )
        self.assertEqual(all_hits, [], "\n".join(all_hits))


if __name__ == "__main__":
    unittest.main()
