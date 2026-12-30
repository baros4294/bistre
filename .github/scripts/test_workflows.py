#!/usr/bin/env python3
"""End-to-end behavioral tests for workflows and CI helper scripts."""

from __future__ import annotations

import base64
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

import yaml

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
WORKFLOWS_DIR = SCRIPTS_DIR.parent / "workflows"
REPO_ROOT = SCRIPTS_DIR.parent.parent
sys.path.insert(0, str(SCRIPTS_DIR))

import prune_caches  # noqa: E402


def _bash() -> str:
    found = shutil.which("bash")
    if found:
        return found
    for candidate in (r"C:\Program Files\Git\bin\bash.exe", r"C:\Program Files\Git\usr\bin\bash.exe"):
        if pathlib.Path(candidate).is_file():
            return candidate
    raise unittest.SkipTest("bash not available on this host")


def _extract_inline_python(workflow_file: str) -> str:
    data = yaml.safe_load((WORKFLOWS_DIR / workflow_file).read_text(encoding="utf-8"))
    for job in (data.get("jobs") or {}).values():
        for step in job.get("steps") or []:
            run = step.get("run") or ""
            if "python3 - <<'PY'\n" in run:
                return run.split("python3 - <<'PY'\n", 1)[1].rsplit("\nPY", 1)[0]
    raise AssertionError(f"no inline python block found in {workflow_file}")


def _install_python_shim(bin_dir: pathlib.Path, cmd: str, py_body: str) -> None:
    (bin_dir / f"_{cmd}_stub.py").write_text(py_body, encoding="utf-8")


def _run_inline(workflow_file: str, bin_dir: pathlib.Path, extra_env: dict[str, str]) -> subprocess.CompletedProcess[str]:
    code = _extract_inline_python(workflow_file)
    stub = str(bin_dir / "_gh_stub.py")
    harness = (
        "import pathlib, subprocess, sys\n"
        "_orig_run = subprocess.run\n"
        f"_stub = {stub!r}\n"
        "def _wrapped_run(cmd, *a, **kw):\n"
        "    if isinstance(cmd, (list, tuple)) and cmd and pathlib.Path(str(cmd[0])).stem.lower() == 'gh':\n"
        "        cmd = [sys.executable, _stub, *cmd[1:]]\n"
        "    return _orig_run(cmd, *a, **kw)\n"
        "subprocess.run = _wrapped_run\n"
        f"exec(compile({code!r}, {workflow_file!r}, 'exec'), {{'__name__': '__main__'}})\n"
    )
    env = {**os.environ, **extra_env}
    return subprocess.run([sys.executable, "-B", "-c", harness], env=env, capture_output=True, text=True)


def _make_pr(num: int, ref: str, sha: str, author: str, *, state: str = "clean", repo: str = "owner/bistre", draft: bool = False) -> dict:
    return {
        "number": num, "state": "open", "draft": draft, "base": {"ref": "main"},
        "head": {"ref": ref, "sha": sha, "repo": {"full_name": repo}},
        "user": {"login": author}, "mergeable": state != "dirty", "mergeable_state": state,
    }


_AUTOMERGE_STUB = r'''
import json, os, pathlib, sys
state_file = pathlib.Path(os.environ["STUB_STATE"])
st = json.loads(state_file.read_text(encoding="utf-8"))
args = sys.argv[1:]
st["calls"].append({"args": args, "token": os.environ.get("GH_TOKEN", "")})

def save():
    state_file.write_text(json.dumps(st), encoding="utf-8")

if args[:2] == ["api", "repos/owner/bistre"] and "--jq" in args:
    print("main")
elif args[0] == "api" and "pulls?state=open&base=main" in " ".join(args):
    print(json.dumps(st["open_prs"]))
elif args[0] == "api" and "/check-runs?" in " ".join(args):
    url = next(a for a in args if "/check-runs?" in a)
    sha = url.split("/commits/")[1].split("/")[0]
    print(json.dumps({"check_runs": st["checks"].get(sha, [])}))
elif args[0] == "api" and any(a.startswith("repos/owner/bistre/pulls/") for a in args):
    num = int(next(a for a in args if a.startswith("repos/owner/bistre/pulls/")).rsplit("/", 1)[1])
    pr = next(p for p in st["open_prs"] if p["number"] == num)
    print(json.dumps(pr))
elif args[:2] == ["pr", "review"]:
    num = int(args[2])
    st["approved"].append(num)
    for p in st["open_prs"]:
        if p["number"] == num and p["mergeable_state"] == "blocked":
            p["mergeable_state"] = "clean"
elif args[:2] == ["pr", "merge"]:
    num = int(args[2])
    failures = st.get("merge_failures", {}).get(str(num), [])
    if failures:
        msg = failures.pop(0)
        save()
        sys.stderr.write(msg + "\n")
        raise SystemExit(1)
    st["merged"].append(num)
    st["open_prs"] = [p for p in st["open_prs"] if p["number"] != num]
elif args[0] == "api" and any(a.startswith("repos/owner/bistre/branches/") for a in args):
    br = next(a for a in args if a.startswith("repos/owner/bistre/branches/")).split("/branches/", 1)[1]
    info = st.get("branch_meta", {}).get(br)
    if info == "404":
        save()
        sys.stderr.write("gh: Not Found (HTTP 404)\n")
        raise SystemExit(1)
    print(json.dumps(info or {"name": br, "protected": False}))
elif args[:3] == ["api", "-X", "DELETE"]:
    ref = args[3].split("/refs/heads/", 1)[1]
    st["deleted_refs"].append(ref)
elif args[0] == "api" and "branches?per_page=100" in " ".join(args):
    print(json.dumps(st.get("branches", [])))
elif args[0] == "api" and "pulls?state=all&head=" in " ".join(args):
    url = next(a for a in args if "pulls?state=all&head=" in a)
    head = url.split("head=", 1)[1].split("&", 1)[0]
    print(json.dumps(st.get("branch_pulls", {}).get(head, [])))
elif args[:2] == ["workflow", "run"]:
    st["dispatches"].append(args)
save()
'''

_RELEASE_TAG_STUB = r'''
import json, os, pathlib, sys
state_file = pathlib.Path(os.environ["STUB_STATE"])
st = json.loads(state_file.read_text(encoding="utf-8"))
args = sys.argv[1:]
st["calls"].append(args)
def save(): state_file.write_text(json.dumps(st), encoding="utf-8")

if args[0] == "api" and "/commits/main" in args[1]:
    print(st["main_sha"])
elif args[0] == "api" and "/contents/Cargo.toml" in args[1]:
    if st.get("transient_cargo", 0) > 0:
        st["transient_cargo"] -= 1
        save()
        sys.stderr.write("i/o timeout\n")
        raise SystemExit(1)
    print(st["cargo_b64"])
elif args[0] == "api" and "/git/ref/tags/" in args[1]:
    mode = st.get("tag_lookup", "404")
    if mode == "200":
        save(); raise SystemExit(0)
    save()
    sys.stderr.write("gh: Not Found (HTTP 404)\n" if mode == "404" else "gh: Forbidden (HTTP 403)\n")
    raise SystemExit(1)
elif args[0] == "api" and args[1].endswith("/git/refs"):
    st["created_tags"].append(args)
elif args[:2] == ["workflow", "run"]:
    st["dispatches"].append(args)
save()
'''


class WorkflowBehaviorTests(unittest.TestCase):
    def test_automerge_allowlist_fallback_dispatch_cleanup(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            _install_python_shim(root, "gh", _AUTOMERGE_STUB)
            state_path = root / "state.json"
            good_check = [{"name": "ci-gate", "status": "completed", "conclusion": "success"}]
            state = {
                "open_prs": [
                    _make_pr(10, "stitch/ui-fix", "a" * 40, "user"),
                    _make_pr(11, "feat/manual", "b" * 40, "user"),
                    _make_pr(12, "stitch/fork-pr", "c" * 40, "ext", repo="fork/bistre"),
                    _make_pr(13, "dependabot/cargo/serde-1", "d" * 40, "dependabot[bot]", state="blocked"),
                    _make_pr(14, "chore/release-train", "e" * 40, "github-actions[bot]"),
                ],
                "checks": {s: good_check for s in ("a" * 40, "b" * 40, "c" * 40, "d" * 40, "e" * 40)},
                "approved": [], "merged": [], "deleted_refs": [], "dispatches": [], "calls": [],
            }
            state_path.write_text(json.dumps(state), encoding="utf-8")
            res = _run_inline("automerge.yml", root, {
                "STUB_STATE": str(state_path), "REPO": "owner/bistre", "EVENT_NAME": "workflow_run",
                "GITHUB_FALLBACK_TOKEN": "fb-tok", "AUTOMERGE_TOKEN": "", "AUTOMERGE_RETRY_DELAY_SECONDS": "0",
            })
            self.assertEqual(res.returncode, 0, res.stderr)
            out = json.loads(state_path.read_text(encoding="utf-8"))
            self.assertEqual(out["merged"], [10, 13, 14])
            self.assertEqual(out["approved"], [13])
            self.assertEqual(len(out["dispatches"]), 1)
            self.assertIn("ci.yml", out["dispatches"][0])
            self.assertIn("stitch/ui-fix", out["deleted_refs"])

    def test_automerge_retries_conflict_isolation_stale_sweep(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            _install_python_shim(root, "gh", _AUTOMERGE_STUB)
            state_path = root / "state.json"
            good_check = [{"name": "ci-gate", "status": "completed", "conclusion": "success"}]
            state = {
                "open_prs": [
                    _make_pr(20, "stitch/fail-422", "1" * 40, "u"),
                    _make_pr(21, "stitch/retry-ok", "2" * 40, "u"),
                    _make_pr(22, "stitch/dirty", "3" * 40, "u", state="dirty"),
                ],
                "checks": {"1" * 40: good_check, "2" * 40: good_check, "3" * 40: good_check},
                "merge_failures": {"20": ["HTTP 422: merge conflict"], "21": ["Base branch was modified"]},
                "branches": [
                    {"name": "main", "protected": True, "commit": {"sha": "9" * 40}},
                    {"name": "stitch/old-merged", "protected": False, "commit": {"sha": "7" * 40}},
                    {"name": "stitch/protected", "protected": True, "commit": {"sha": "8" * 40}},
                ],
                "branch_pulls": {
                    "owner%3Astitch%2Fold-merged": [
                        {"state": "closed", "merged_at": "2026-01-01T00:00:00Z", "head": {"ref": "stitch/old-merged", "sha": "7" * 40, "repo": {"full_name": "owner/bistre"}}}
                    ],
                },
                "approved": [], "merged": [], "deleted_refs": [], "dispatches": [], "calls": [],
            }
            state_path.write_text(json.dumps(state), encoding="utf-8")
            res = _run_inline("automerge.yml", root, {
                "STUB_STATE": str(state_path), "REPO": "owner/bistre", "EVENT_NAME": "workflow_dispatch",
                "AUTOMERGE_TOKEN": "custom-tok", "GITHUB_FALLBACK_TOKEN": "fb", "AUTOMERGE_RETRY_DELAY_SECONDS": "0",
            })
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("#20", res.stderr)
            out = json.loads(state_path.read_text(encoding="utf-8"))
            self.assertEqual(out["merged"], [21])
            self.assertEqual(out["dispatches"], [])
            self.assertIn("stitch/old-merged", out["deleted_refs"])
            self.assertNotIn("main", out["deleted_refs"])
            self.assertNotIn("stitch/protected", out["deleted_refs"])

    def test_release_tag_workflow_zero_checkout_semantics(self) -> None:
        for wf in ("automerge.yml", "release-tag.yml"):
            self.assertNotIn("actions/checkout", (WORKFLOWS_DIR / wf).read_text(encoding="utf-8"))
        sha = "a" * 40
        cargo_b64 = base64.b64encode(b'[workspace.package]\nversion = "1.2.3"\n').decode("ascii")
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            _install_python_shim(root, "gh", _RELEASE_TAG_STUB)
            sp = root / "state.json"
            base_env = {
                "STUB_STATE": str(sp), "REPO": "owner/bistre", "EVENT_NAME": "workflow_run",
                "WORKFLOW_RUN_SHA": sha, "RELEASE_TAG_RETRY_DELAY_SECONDS": "0", "RELEASE_TAG_DISPATCH_DELAY_SECONDS": "0",
            }
            sp.write_text(json.dumps({"main_sha": sha, "cargo_b64": cargo_b64, "tag_lookup": "404", "transient_cargo": 1, "created_tags": [], "dispatches": [], "calls": []}), encoding="utf-8")
            r1 = _run_inline("release-tag.yml", root, base_env)
            self.assertEqual(r1.returncode, 0, r1.stderr)
            s1 = json.loads(sp.read_text(encoding="utf-8"))
            self.assertEqual(len(s1["created_tags"]), 1)
            self.assertIn("ref=refs/tags/v1.2.3", s1["created_tags"][0])
            self.assertEqual(len(s1["dispatches"]), 1)

            sp.write_text(json.dumps({"main_sha": sha, "cargo_b64": cargo_b64, "tag_lookup": "200", "created_tags": [], "dispatches": [], "calls": []}), encoding="utf-8")
            r2 = _run_inline("release-tag.yml", root, base_env)
            self.assertEqual(r2.returncode, 0)
            self.assertEqual(json.loads(sp.read_text(encoding="utf-8"))["created_tags"], [])

            sp.write_text(json.dumps({"main_sha": sha, "cargo_b64": cargo_b64, "tag_lookup": "403", "created_tags": [], "dispatches": [], "calls": []}), encoding="utf-8")
            r3 = _run_inline("release-tag.yml", root, base_env)
            self.assertNotEqual(r3.returncode, 0)
            self.assertEqual(json.loads(sp.read_text(encoding="utf-8"))["created_tags"], [])

    def test_download_retry_install_rust_scripts(self) -> None:
        bash = _bash()
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            count_file = root / "count.txt"
            flaky = root / "flaky.sh"
            flaky.write_text(
                f'#!/usr/bin/env bash\nc=$(cat "{count_file.as_posix()}" 2>/dev/null || echo 0)\n'
                f'c=$((c + 1)); echo "$c" > "{count_file.as_posix()}"\n'
                'if [ "$c" -eq 1 ]; then echo "HTTP 503 Service Unavailable" >&2; exit 1; fi\n'
                'echo "CLEAN_STDOUT"\n',
                encoding="utf-8",
            )
            retry_env = {
                **os.environ,
                "WITH_DOWNLOAD_RETRY_BASE_DELAY_SECONDS": "0",
                "WITH_DOWNLOAD_RETRY_JITTER_SECONDS": "0",
            }
            r_ok = subprocess.run(
                [bash, (SCRIPTS_DIR / "with-download-retry.sh").as_posix(), bash, flaky.as_posix()],
                env=retry_env, capture_output=True, text=True,
            )
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            self.assertEqual(r_ok.stdout.strip(), "CLEAN_STDOUT")
            self.assertEqual(count_file.read_text(encoding="utf-8").strip(), "2")

            fail422 = root / "fail422.sh"
            fail422.write_text('#!/usr/bin/env bash\necho "HTTP 422 Unprocessable Entity" >&2; exit 1\n', encoding="utf-8")
            r_fail = subprocess.run(
                [bash, (SCRIPTS_DIR / "with-download-retry.sh").as_posix(), bash, fail422.as_posix()],
                env=retry_env, capture_output=True, text=True,
            )
            self.assertNotEqual(r_fail.returncode, 0)

            rustup_log = root / "rustup.log"
            bin_dir = root / "bin"
            bin_dir.mkdir()
            (bin_dir / "rustup").write_text(
                f'#!/usr/bin/env bash\necho "$*" >> "{rustup_log.as_posix()}"\n',
                encoding="utf-8",
            )
            (bin_dir / "rustup").chmod(0o755)
            gh_env = root / "github.env"
            (root / "rust-toolchain.toml").write_text('[toolchain]\nchannel = "1.99.0"\n', encoding="utf-8")
            inst_env = {k: v for k, v in os.environ.items() if k not in ("RUST_VERSION", "RUST_TOOLCHAIN_FILE")}
            inst_env["PATH"] = f"{bin_dir.as_posix()}:{os.environ.get('PATH', '')}" if os.name != "nt" else f"{bin_dir};{os.environ.get('PATH', '')}"
            inst_env["GITHUB_ENV"] = gh_env.as_posix()
            r_inst = subprocess.run(
                [bash, (SCRIPTS_DIR / "install-rust.sh").as_posix(), "--component", "clippy", "--target", "aarch64-linux-android"],
                cwd=root, env=inst_env, capture_output=True, text=True,
            )
            self.assertEqual(r_inst.returncode, 0, r_inst.stderr)
            self.assertIn("RUSTUP_TOOLCHAIN=1.99.0", gh_env.read_text(encoding="utf-8"))
            self.assertIn("toolchain install 1.99.0", rustup_log.read_text(encoding="utf-8"))

    def test_build_desktop_release_linux_rust_modes(self) -> None:
        bash = _bash()
        script = (SCRIPTS_DIR / "build-desktop-release.sh").as_posix()
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            log_file = root / "calls.log"
            (bin_dir / "cargo").write_text(
                f'#!/usr/bin/env bash\n'
                f'echo "cargo strip=${{CARGO_PROFILE_RELEASE_DAEMON_STRIP:-unset}} cflags=${{CFLAGS_x86_64_unknown_linux_gnu:-}} rf=${{RUSTFLAGS:-}} args=$*" >> "{log_file.as_posix()}"\n'
                'mkdir -p target/x86_64-unknown-linux-gnu/release-daemon\n'
                'touch target/x86_64-unknown-linux-gnu/release-daemon/bistre-daemon target/x86_64-unknown-linux-gnu/release-daemon/libbistre_ffi.so\n',
                encoding="utf-8",
            )
            (bin_dir / "nm").write_text(
                f'#!/usr/bin/env bash\necho "nm $*" >> "{log_file.as_posix()}"\n'
                'if [ "${BAD_SYMBOL:-0}" = "1" ]; then echo "0000 T serde::__private::de::Content"; else echo "0000 T main"; fi\n',
                encoding="utf-8",
            )
            for tool in ("strip", "objcopy"):
                (bin_dir / tool).write_text(f'#!/usr/bin/env bash\necho "{tool} $*" >> "{log_file.as_posix()}"\n', encoding="utf-8")
            for p in bin_dir.iterdir():
                p.chmod(0o755)
            path_val = f"{bin_dir.as_posix()}:{os.environ.get('PATH', '')}" if os.name != "nt" else f"{bin_dir};{os.environ.get('PATH', '')}"
            env = {**os.environ, "PATH": path_val}

            r_plain = subprocess.run([bash, script, "rust", "--platform", "linux"], cwd=root, env=env, capture_output=True, text=True)
            self.assertEqual(r_plain.returncode, 0, r_plain.stderr)
            plain_log = log_file.read_text(encoding="utf-8")
            self.assertIn("strip=unset", plain_log)
            self.assertIn("pack-relative-relocs", plain_log)
            self.assertNotIn("strip --strip-all", plain_log)
            self.assertEqual(plain_log.count("objcopy -R .eh_frame"), 2)

            log_file.write_text("", encoding="utf-8")
            r_sym = subprocess.run([bash, script, "rust", "--platform", "linux", "--glibc231", "--check-symbols"], cwd=root, env=env, capture_output=True, text=True)
            self.assertEqual(r_sym.returncode, 0, r_sym.stderr)
            sym_log = log_file.read_text(encoding="utf-8")
            self.assertIn("strip=none", sym_log)
            self.assertNotIn("pack-relative-relocs", sym_log)
            self.assertIn("nm -C", sym_log)
            self.assertIn("strip --strip-all", sym_log)

            r_bad = subprocess.run([bash, script, "rust", "--platform", "linux", "--check-symbols"], cwd=root, env={**env, "BAD_SYMBOL": "1"}, capture_output=True, text=True)
            self.assertNotEqual(r_bad.returncode, 0)
            self.assertIn("serde::__private::de::Content", r_bad.stderr)

    def test_ci_yml_gate_single_writer_cache_invariants(self) -> None:
        ci_text = (WORKFLOWS_DIR / "ci.yml").read_text(encoding="utf-8")
        ci = yaml.safe_load(ci_text)
        self.assertEqual(ci["name"], "CI")
        self.assertEqual(ci["jobs"]["ci-gate"]["name"], "ci-gate")
        plan_outs = set(ci["jobs"]["plan"]["outputs"])
        refs = set(re.findall(r"needs\.plan\.outputs\.([a-z0-9_]+)", ci_text))
        self.assertEqual(refs - plan_outs, set())
        self.assertEqual(plan_outs - refs, set())
        gate_needs = set(ci["jobs"]["ci-gate"]["needs"])
        post_gate = {"ci-gate", "prune-caches", "trigger-release-tag", "trigger-automerge"}
        self.assertEqual(gate_needs, set(ci["jobs"]) - post_gate)

        writers: dict[str, set[str]] = {}
        for jname, jdef in ci["jobs"].items():
            for step in jdef.get("steps") or []:
                uses = str(step.get("uses") or "")
                if "actions/cache@" in uses or "actions/cache/save@" in uses:
                    pref = prune_caches.key_prefix(str((step.get("with") or {}).get("key") or ""))
                    writers.setdefault(pref, set()).add(jname)
        dups = {p: sorted(js) for p, js in writers.items() if len(js) > 1}
        self.assertEqual(dups, {}, f"duplicate cache writers in ci.yml: {dups}")


if __name__ == "__main__":
    unittest.main()
