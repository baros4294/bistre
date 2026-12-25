#!/usr/bin/env python3
"""Unit tests for codeql.yml and mutants.yml workflow optimizations."""

from __future__ import annotations

import os
import pathlib
import subprocess
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
CODEQL_YML = REPO_ROOT / ".github" / "workflows" / "codeql.yml"
MUTANTS_YML = REPO_ROOT / ".github" / "workflows" / "mutants.yml"
MUTANTS_MANIFEST_PY = REPO_ROOT / ".github" / "scripts" / "mutants_manifest.py"
ZERO_SHA = "0" * 40


def _extract_step_run_script(workflow_text: str, step_name: str) -> str:
    marker = f"      - name: {step_name}\n"
    idx = workflow_text.index(marker) + len(marker)
    tail = workflow_text[idx:]
    run_marker = "        run: |\n"
    run_idx = tail.index(run_marker) + len(run_marker)
    lines: list[str] = []
    for ln in tail[run_idx:].splitlines():
        if ln.startswith("          "):
            lines.append(ln[10:])
        elif ln == "":
            lines.append("")
        else:
            break
    return "\n".join(lines) + "\n"


def _parse_github_output(path: pathlib.Path) -> dict[str, str]:
    out: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    return out


def _git(repo: pathlib.Path, *args: str) -> str:
    res = subprocess.run(
        ["git", *args],
        cwd=repo,
        capture_output=True,
        text=True,
        check=True,
    )
    return res.stdout.strip()


def _init_repo(repo: pathlib.Path) -> str:
    repo.mkdir(parents=True, exist_ok=True)
    _git(repo, "init", "-b", "main")
    _git(repo, "config", "user.email", "test@example.com")
    _git(repo, "config", "user.name", "Test")
    (repo / "README.md").write_text("base\n", encoding="utf-8")
    _git(repo, "add", ".")
    _git(repo, "commit", "-m", "init")
    return _git(repo, "rev-parse", "HEAD")


class CodeqlWorkflowTests(unittest.TestCase):
    def test_codeql_shallow_checkout_and_full_dispatch_input(self) -> None:
        text = CODEQL_YML.read_text(encoding="utf-8")
        plan_job = text.split("\n  plan:\n", 1)[1].split("\n  analyze:\n", 1)[0]
        self.assertIn("fetch-depth: 1", plan_job)
        self.assertNotIn("fetch-depth: 0", plan_job)
        self.assertIn("git fetch --no-tags", plan_job)
        self.assertIn("--depth=2", plan_job)
        self.assertIn("--unshallow", plan_job)
        self.assertIn("full:", text)
        self.assertIn("type: boolean", text)
        self.assertIn("default: false", text)
        self.assertIn("BEFORE_SHA: ${{ github.event.before }}", plan_job)
        self.assertIn("INPUT_FULL: ${{ inputs.full }}", plan_job)
        on_section = text.split("\npermissions:", 1)[0]
        self.assertNotIn("pull_request:", on_section)
        self.assertIn("push:", on_section)
        self.assertIn("schedule:", on_section)
        self.assertIn("workflow_dispatch:", on_section)

    def test_codeql_main_push_single_commit_scoping(self) -> None:
        if os.name == "nt":
            self.skipTest("bash workflow simulation runs on POSIX hosts")
        text = CODEQL_YML.read_text(encoding="utf-8")
        script = _extract_step_run_script(text, "Select CodeQL languages from changed paths")

        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            repo = tmp / "repo"
            sha0 = _init_repo(repo)

            def run_plan(env_extra: dict[str, str]) -> dict[str, str]:
                out_file = tmp / f"out_{len(list(tmp.glob('out_*')))}.txt"
                out_file.write_text("", encoding="utf-8")
                env = {
                    **os.environ,
                    "GITHUB_OUTPUT": str(out_file),
                    "REPO": "baros4294/bistre",
                    "GH_TOKEN": "",
                    "BASE_SHA": "",
                    "BEFORE_SHA": "",
                    "INPUT_FULL": "false",
                    **env_extra,
                }
                subprocess.run(
                    ["bash", "-c", script],
                    cwd=repo,
                    env=env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                return _parse_github_output(out_file)

            # Single-commit Dart-only push on main -> []
            dart_file = repo / "apps" / "bistre_app" / "lib" / "main.dart"
            dart_file.parent.mkdir(parents=True)
            dart_file.write_text("void main() {}\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-m", "dart only")
            sha1 = _git(repo, "rev-parse", "HEAD")

            res_dart = run_plan({
                "EVENT_NAME": "push",
                "GITHUB_REF": "refs/heads/main",
                "BEFORE_SHA": sha0,
                "HEAD_SHA": sha1,
            })
            self.assertEqual(res_dart["languages"], "[]")

            # Empty/zero BEFORE_SHA still scopes single commit HEAD~1..HEAD
            res_zero = run_plan({
                "EVENT_NAME": "push",
                "GITHUB_REF": "refs/heads/main",
                "BEFORE_SHA": ZERO_SHA,
                "HEAD_SHA": sha1,
            })
            self.assertEqual(res_zero["languages"], "[]")

            # Single-commit Rust-only push on main -> ["rust"]
            rs_file = repo / "crates" / "bistre-core" / "src" / "lib.rs"
            rs_file.parent.mkdir(parents=True)
            rs_file.write_text("pub fn a() {}\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-m", "rust only")
            sha2 = _git(repo, "rev-parse", "HEAD")

            res_rust = run_plan({
                "EVENT_NAME": "push",
                "GITHUB_REF": "refs/heads/main",
                "BEFORE_SHA": sha1,
                "HEAD_SHA": sha2,
            })
            self.assertEqual(res_rust["languages"], '["rust"]')

            # Multi-commit push on main (BEFORE_SHA != HEAD~1) -> full ["rust","actions"]
            res_multi = run_plan({
                "EVENT_NAME": "push",
                "GITHUB_REF": "refs/heads/main",
                "BEFORE_SHA": sha0,
                "HEAD_SHA": sha2,
            })
            self.assertEqual(res_multi["languages"], '["rust","actions"]')

            # Single-commit workflow edit push -> ["actions"]
            wf_file = repo / ".github" / "workflows" / "demo.yml"
            wf_file.parent.mkdir(parents=True)
            wf_file.write_text("name: demo\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-m", "actions only")
            sha3 = _git(repo, "rev-parse", "HEAD")

            res_actions = run_plan({
                "EVENT_NAME": "push",
                "GITHUB_REF": "refs/heads/main",
                "BEFORE_SHA": sha2,
                "HEAD_SHA": sha3,
            })
            self.assertEqual(res_actions["languages"], '["actions"]')

            # workflow_dispatch on main with full=false scopes HEAD~1..HEAD
            res_wd_scoped = run_plan({
                "EVENT_NAME": "workflow_dispatch",
                "GITHUB_REF": "refs/heads/main",
                "HEAD_SHA": sha3,
                "INPUT_FULL": "false",
            })
            self.assertEqual(res_wd_scoped["languages"], '["actions"]')

            # workflow_dispatch on main with full=true runs full matrix
            res_wd_full = run_plan({
                "EVENT_NAME": "workflow_dispatch",
                "GITHUB_REF": "refs/heads/main",
                "HEAD_SHA": sha3,
                "INPUT_FULL": "true",
            })
            self.assertEqual(res_wd_full["languages"], '["rust","actions"]')

            # schedule always runs full matrix
            res_sched = run_plan({
                "EVENT_NAME": "schedule",
                "GITHUB_REF": "refs/heads/main",
                "HEAD_SHA": sha3,
            })
            self.assertEqual(res_sched["languages"], '["rust","actions"]')

            # Root commit (no HEAD~1) fails closed to full matrix
            res_root = run_plan({
                "EVENT_NAME": "push",
                "GITHUB_REF": "refs/heads/main",
                "BEFORE_SHA": ZERO_SHA,
                "HEAD_SHA": sha0,
            })
            self.assertEqual(res_root["languages"], '["rust","actions"]')


class MutantsWorkflowTests(unittest.TestCase):
    def test_mutants_folded_job_and_shallow_checkouts(self) -> None:
        text = MUTANTS_YML.read_text(encoding="utf-8")
        on_section = text.split("\npermissions:", 1)[0]
        self.assertNotIn("pull_request:", on_section)
        self.assertIn("schedule:", on_section)
        self.assertIn("workflow_dispatch:", on_section)
        self.assertNotIn("\n  detect-windows-diff:\n", text)
        self.assertNotIn("fetch-depth: 0", text)
        self.assertGreaterEqual(text.count("fetch-depth: 1"), 4)
        self.assertIn("needs: [validate-manifest]", text.split("\n  cargo-mutants-windows:\n", 1)[1])
        self.assertIn("needs.validate-manifest.outputs.run_windows == 'true'", text)
        self.assertIn("uses: ./.github/actions/fetch-pr-base", text)
        self.assertIn("uses: ./.github/actions/setup-rust", text)
        fetch_action = (REPO_ROOT / ".github" / "actions" / "fetch-pr-base" / "action.yml").read_text(
            encoding="utf-8"
        )
        self.assertIn("git fetch --no-tags", fetch_action)
        self.assertIn("--unshallow", fetch_action)

    def test_mutants_dynamic_shard_sizing_and_windows_flag(self) -> None:
        if os.name == "nt":
            self.skipTest("bash workflow simulation runs on POSIX hosts")
        text = MUTANTS_YML.read_text(encoding="utf-8")
        script = _extract_step_run_script(text, "Detect Linux and Windows manifest diffs")

        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            repo = tmp / "repo"
            _init_repo(repo)

            # Install manifest script and synthetic manifest with 3 linux + 1 windows target
            scripts_dir = repo / ".github" / "scripts"
            scripts_dir.mkdir(parents=True)
            (scripts_dir / "mutants_manifest.py").write_bytes(MUTANTS_MANIFEST_PY.read_bytes())
            (repo / ".github" / "mutants-targets.txt").write_text(
                "# [linux]\n"
                "crates/a/src/one.rs\n"
                "crates/a/src/two.rs\n"
                "crates/b/src/three.rs\n"
                "# [windows]\n"
                "crates/bistre-crypto/src/pipe_win32.rs\n",
                encoding="utf-8",
            )
            for rel in (
                "crates/a/src/one.rs",
                "crates/a/src/two.rs",
                "crates/b/src/three.rs",
                "crates/bistre-crypto/src/pipe_win32.rs",
            ):
                p = repo / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text("// base\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-m", "add targets")
            base_sha = _git(repo, "rev-parse", "HEAD")

            def run_detect(head_sha: str, event_name: str = "pull_request") -> dict[str, str]:
                out_file = tmp / f"mut_{len(list(tmp.glob('mut_*')))}.txt"
                out_file.write_text("", encoding="utf-8")
                env = {
                    **os.environ,
                    "GITHUB_OUTPUT": str(out_file),
                    "EVENT_NAME": event_name,
                    "BASE_SHA": base_sha,
                    "HEAD_SHA": head_sha,
                    "GITHUB_SHA_ACTUAL": head_sha,
                }
                subprocess.run(
                    ["bash", "-c", script],
                    cwd=repo,
                    env=env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                return _parse_github_output(out_file)

            # 1. Small diff: 1 file, 10 lines -> [0], total=1, run_windows=false
            _git(repo, "checkout", "-b", "small-diff", base_sha)
            (repo / "crates/a/src/one.rs").write_text(
                "// base\n" + "".join(f"pub fn f{i}() {{}}\n" for i in range(10)),
                encoding="utf-8",
            )
            _git(repo, "add", ".")
            _git(repo, "commit", "-m", "small")
            out_small = run_detect(_git(repo, "rev-parse", "HEAD"))
            self.assertEqual(out_small["run_linux"], "true")
            self.assertEqual(out_small["linux_shards"], "[0]")
            self.assertEqual(out_small["linux_shard_total"], "1")
            self.assertEqual(out_small["run_windows"], "false")

            # 2. Medium diff: 2 files, 60 lines -> [0,1], total=2
            _git(repo, "checkout", "-b", "med-diff", base_sha)
            (repo / "crates/a/src/one.rs").write_text(
                "// base\n" + "".join(f"pub fn f{i}() {{}}\n" for i in range(30)),
                encoding="utf-8",
            )
            (repo / "crates/a/src/two.rs").write_text(
                "// base\n" + "".join(f"pub fn g{i}() {{}}\n" for i in range(30)),
                encoding="utf-8",
            )
            _git(repo, "add", ".")
            _git(repo, "commit", "-m", "medium")
            out_med = run_detect(_git(repo, "rev-parse", "HEAD"))
            self.assertEqual(out_med["run_linux"], "true")
            self.assertEqual(out_med["linux_shards"], "[0,1]")
            self.assertEqual(out_med["linux_shard_total"], "2")
            self.assertEqual(out_med["run_windows"], "false")

            # 3. Large diff (3 files) + Windows diff -> [0,1,2,3], total=4, run_windows=true
            _git(repo, "checkout", "-b", "large-diff", base_sha)
            for rel in ("crates/a/src/one.rs", "crates/a/src/two.rs", "crates/b/src/three.rs"):
                (repo / rel).write_text("// base\npub fn changed() {}\n", encoding="utf-8")
            (repo / "crates/bistre-crypto/src/pipe_win32.rs").write_text(
                "// base\npub fn win() {}\n", encoding="utf-8"
            )
            _git(repo, "add", ".")
            _git(repo, "commit", "-m", "large+win")
            out_large = run_detect(_git(repo, "rev-parse", "HEAD"))
            self.assertEqual(out_large["run_linux"], "true")
            self.assertEqual(out_large["linux_shards"], "[0,1,2,3]")
            self.assertEqual(out_large["linux_shard_total"], "4")
            self.assertEqual(out_large["run_windows"], "true")

            # 4. Windows-only diff -> run_linux=false, linux_shards=[], run_windows=true
            _git(repo, "checkout", "-b", "win-only", base_sha)
            (repo / "crates/bistre-crypto/src/pipe_win32.rs").write_text(
                "// base\npub fn win_only() {}\n", encoding="utf-8"
            )
            _git(repo, "add", ".")
            _git(repo, "commit", "-m", "win only")
            out_win = run_detect(_git(repo, "rev-parse", "HEAD"))
            self.assertEqual(out_win["run_linux"], "false")
            self.assertEqual(out_win["linux_shards"], "[]")
            self.assertEqual(out_win["linux_shard_total"], "0")
            self.assertEqual(out_win["run_windows"], "true")


if __name__ == "__main__":
    unittest.main()
