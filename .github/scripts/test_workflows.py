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

import gh_api  # noqa: E402
import prune_caches  # noqa: E402


def _bash() -> str:
    found = shutil.which("bash")
    if found:
        return found
    for candidate in (r"C:\Program Files\Git\bin\bash.exe", r"C:\Program Files\Git\usr\bin\bash.exe"):
        if pathlib.Path(candidate).is_file():
            return candidate
    raise unittest.SkipTest("bash not available on this host")


def _extract_workflow_python(workflow_file: str, job_id: str | None = None) -> tuple[str, str]:
    data = yaml.safe_load((WORKFLOWS_DIR / workflow_file).read_text(encoding="utf-8"))
    jobs = data.get("jobs") or {}
    selected = [jobs[job_id]] if job_id is not None else list(jobs.values())
    script_re = re.compile(r"python3\s+(?:-B\s+)?\.github/scripts/([A-Za-z0-9_.-]+\.py)\b")
    for job in selected:
        for step in job.get("steps") or []:
            run = step.get("run") or ""
            match = script_re.search(run)
            if match:
                script_path = SCRIPTS_DIR / match.group(1)
                return script_path.read_text(encoding="utf-8"), str(script_path)
            if "python3 - <<'PY'\n" in run:
                return run.split("python3 - <<'PY'\n", 1)[1].rsplit("\nPY", 1)[0], workflow_file
    raise AssertionError(f"no python step found in {workflow_file} (job={job_id})")


def _install_python_shim(bin_dir: pathlib.Path, cmd: str, py_body: str) -> None:
    (bin_dir / f"_{cmd}_stub.py").write_text(py_body, encoding="utf-8")


def _run_inline(
    workflow_file: str, bin_dir: pathlib.Path, extra_env: dict[str, str], *, job_id: str | None = None
) -> subprocess.CompletedProcess[str]:
    code, filename = _extract_workflow_python(workflow_file, job_id=job_id)
    stub = str(bin_dir / "_gh_stub.py")
    scripts_dir = str(SCRIPTS_DIR)
    harness = (
        "import pathlib, subprocess, sys\n"
        f"sys.path.insert(0, {scripts_dir!r})\n"
        "_orig_run = subprocess.run\n"
        f"_stub = {stub!r}\n"
        "def _wrapped_run(cmd, *a, **kw):\n"
        "    if isinstance(cmd, (list, tuple)) and cmd and pathlib.Path(str(cmd[0])).stem.lower() == 'gh':\n"
        "        cmd = [sys.executable, _stub, *cmd[1:]]\n"
        "    return _orig_run(cmd, *a, **kw)\n"
        "subprocess.run = _wrapped_run\n"
        f"exec(compile({code!r}, {filename!r}, 'exec'), {{'__name__': '__main__', '__file__': {filename!r}}})\n"
    )
    env = {**os.environ, **extra_env}
    return subprocess.run([sys.executable, "-B", "-c", harness], env=env, capture_output=True, text=True)


def _make_pr(
    num: int,
    ref: str,
    sha: str,
    author: str,
    *,
    state: str = "clean",
    repo: str = "owner/bistre",
    base_ref: str = "main",
    draft: bool = False,
    assoc: str = "OWNER",
    user_type: str = "User",
    labels: list[str] | None = None,
    mergeable: bool | None = None,
) -> dict:
    resolved_mergeable = (state != "dirty" and state != "unknown") if mergeable is None else mergeable
    return {
        "number": num,
        "state": "open",
        "draft": draft,
        "author_association": assoc,
        "labels": [{"name": lbl} for lbl in (labels or [])],
        "base": {"ref": base_ref},
        "head": {"ref": ref, "sha": sha, "repo": {"full_name": repo}},
        "user": {"login": author, "type": user_type},
        "mergeable": resolved_mergeable,
        "mergeable_state": state,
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
elif args[0] == "api" and "/reviews?" in " ".join(args):
    url = next(a for a in args if "/reviews?" in a)
    num = url.split("/pulls/")[1].split("/")[0]
    print(json.dumps(st.get("reviews", {}).get(num, [])))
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
            p["mergeable"] = True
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
    st.setdefault("queried_heads", []).append(head)
    print(json.dumps(st.get("branch_pulls", {}).get(head, [])))
elif args[:2] == ["workflow", "run"]:
    st["dispatches"].append(args)
save()
'''

_REQUIRED_CI_JOBS = (
    "Linux Rust Lint",
    "Linux Rust Test Build",
    "Linux Rust Test (1)",
    "Linux Rust Test (2)",
    "Linux Flutter Test",
    "Linux Desktop",
    "Linux Android Lint and Test",
    "Linux Android APK",
    "Linux Callgrind",
    "Windows Rust Build",
    "Windows Rust (1)",
    "Windows Rust (2)",
    "Windows Desktop",
    "ci-gate",
)


def _full_ci_jobs() -> list[dict]:
    return [{"name": name, "status": "completed", "conclusion": "success"} for name in _REQUIRED_CI_JOBS]


_RELEASE_TAG_STUB = r'''
import json, os, pathlib, sys
state_file = pathlib.Path(os.environ["STUB_STATE"])
st = json.loads(state_file.read_text(encoding="utf-8"))
args = sys.argv[1:]
st["calls"].append(args)
def save(): state_file.write_text(json.dumps(st), encoding="utf-8")

joined = " ".join(args)
if args[0] == "api" and "/commits/main" in joined:
    print(st["main_sha"])
elif args[0] == "api" and "/workflows/ci.yml/runs" in joined:
    if st.get("transient_ci_runs", 0) > 0:
        st["transient_ci_runs"] -= 1
        save()
        sys.stderr.write("HTTP 503 Service Unavailable\n")
        raise SystemExit(1)
    print(json.dumps({"workflow_runs": st.get("ci_runs", [])}))
elif args[0] == "api" and "/actions/runs/" in joined and "/jobs" in joined:
    if st.get("transient_ci_jobs", 0) > 0:
        st["transient_ci_jobs"] -= 1
        save()
        sys.stderr.write("HTTP 429 Too Many Requests\n")
        raise SystemExit(1)
    endpoint = next(a for a in args if "/actions/runs/" in a)
    run_id = endpoint.split("/actions/runs/", 1)[1].split("/", 1)[0]
    print(json.dumps({"jobs": st.get("run_jobs", {}).get(run_id, [])}))
elif args[0] == "api" and "/contents/Cargo.toml" in joined:
    if st.get("transient_cargo", 0) > 0:
        st["transient_cargo"] -= 1
        save()
        sys.stderr.write("i/o timeout\n")
        raise SystemExit(1)
    print(st["cargo_b64"])
elif args[0] == "api" and "/git/ref/tags/" in joined:
    mode = st.get("tag_lookup", "404")
    if mode == "200":
        print(json.dumps({"ref": "refs/tags/v1.2.3", "object": {"sha": st.get("tag_sha", st["main_sha"]), "type": "commit"}}))
        save(); raise SystemExit(0)
    save()
    sys.stderr.write("gh: Not Found (HTTP 404)\n" if mode == "404" else "gh: Forbidden (HTTP 403)\n")
    raise SystemExit(1)
elif args[0] == "api" and "/releases" in joined:
    print(json.dumps(st.get("releases", [])))
elif args[0] == "api" and "/workflows/release.yml/runs" in joined:
    print(json.dumps({"workflow_runs": st.get("release_runs", [])}))
elif args[0] == "api" and any(a.endswith("/git/refs") for a in args):
    st["created_tags"].append(args)
elif args[:2] == ["workflow", "run"]:
    st["dispatches"].append(args)
save()
'''

_RELEASE_CI_STUB = r'''
import json, os, pathlib, sys
state_file = pathlib.Path(os.environ["STUB_STATE"])
st = json.loads(state_file.read_text(encoding="utf-8"))
args = sys.argv[1:]
st["calls"].append(args)
def save(): state_file.write_text(json.dumps(st), encoding="utf-8")

joined = " ".join(args)
if args[0] == "api" and "/workflows/ci.yml/runs" in joined:
    if st.get("transient_runs", 0) > 0:
        st["transient_runs"] -= 1
        save()
        sys.stderr.write("HTTP 503 Service Unavailable\n")
        raise SystemExit(1)
    print(json.dumps({"workflow_runs": st.get("ci_runs", [])}))
elif args[0] == "api" and "/actions/runs/" in joined and "/jobs" in joined:
    if st.get("transient_jobs", 0) > 0:
        st["transient_jobs"] -= 1
        save()
        sys.stderr.write("HTTP 429 Too Many Requests\n")
        raise SystemExit(1)
    endpoint = next(a for a in args if "/actions/runs/" in a)
    run_id = endpoint.split("/actions/runs/", 1)[1].split("/", 1)[0]
    print(json.dumps({"jobs": st.get("run_jobs", {}).get(run_id, [])}))
elif args[0] == "api" and "/releases" in joined:
    print(st.get("releases_raw", "[]"))
else:
    save()
    sys.stderr.write(f"unexpected gh args: {args}\n")
    raise SystemExit(2)
save()
'''

_DEMO_FRESHNESS_STUB = r'''
import json, os, pathlib, sys
st = json.loads(pathlib.Path(os.environ["STUB_STATE"]).read_text(encoding="utf-8"))
args = sys.argv[1:]
endpoint = args[1] if len(args) >= 2 and args[0] == "api" else ""
if endpoint.endswith("/commits/main"):
    print(json.dumps({"sha": st["main_sha"]}))
elif endpoint.endswith("/commits/assets"):
    if st.get("assets_missing"):
        sys.stderr.write("HTTP 404 Not Found\n")
        raise SystemExit(1)
    print(json.dumps({"commit": {"message": st["assets_msg"]}}))
elif "/compare/" in endpoint:
    print(json.dumps(st["compare"]))
else:
    raise SystemExit(f"unexpected gh call: {args}")
'''


class WorkflowBehaviorTests(unittest.TestCase):
    def test_automerge_universal_owner_bot_fork_refusal(self) -> None:
        wf_text = (WORKFLOWS_DIR / "automerge.yml").read_text(encoding="utf-8")
        self.assertIn("github.event.workflow_run.head_repository.full_name == github.repository", wf_text)
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            _install_python_shim(root, "gh", _AUTOMERGE_STUB)
            state_path = root / "state.json"
            good_check = [{"id": 100, "name": "ci-gate", "status": "completed", "conclusion": "success", "app": {"id": 15368}}]
            shas = [c * 40 for c in "abcdefghijkl"]
            state = {
                "open_prs": [
                    _make_pr(10, "phase2/clean-sheet-dag-ui", shas[0], "owner", assoc="OWNER"),
                    _make_pr(11, "feat/member-fix", shas[1], "member", assoc="MEMBER"),
                    _make_pr(12, "feat/collab-fix", shas[2], "collab", assoc="COLLABORATOR"),
                    _make_pr(13, "any/custom-bot-branch", shas[3], "custom-app[bot]", assoc="NONE", user_type="Bot"),
                    _make_pr(14, "deps/update-serde", shas[4], "any-bot[bot]", state="blocked", assoc="CONTRIBUTOR", user_type="Bot"),
                    _make_pr(15, "feat/fork-human", shas[5], "ext", repo="fork/bistre", assoc="NONE"),
                    _make_pr(16, "feat/fork-bot", shas[6], "ext-bot[bot]", repo="fork/bistre", assoc="NONE", user_type="Bot"),
                    _make_pr(17, "feat/fork-owner", shas[7], "owner", repo="fork/bistre", assoc="OWNER"),
                    _make_pr(18, "feat/untrusted-human", shas[8], "random-user", assoc="CONTRIBUTOR"),
                    _make_pr(19, "feat/owner-blocked", shas[9], "owner", state="blocked", assoc="OWNER"),
                    _make_pr(23, "feat/spoofed-app-gate", shas[10], "owner", assoc="OWNER"),
                    _make_pr(24, "feat/stale-pass-gate", shas[11], "owner", assoc="OWNER"),
                ],
                "checks": {
                    **{s: good_check for s in shas[:10]},
                    shas[10]: [{"id": 200, "name": "ci-gate", "status": "completed", "conclusion": "success", "app": {"id": 99999}}],
                    shas[11]: [
                        {"id": 100, "name": "ci-gate", "status": "completed", "conclusion": "success", "app": {"id": 15368}},
                        {"id": 101, "name": "ci-gate", "status": "completed", "conclusion": "failure", "app": {"id": 15368}},
                    ],
                },
                "approved": [], "merged": [], "deleted_refs": [], "dispatches": [], "calls": [],
            }
            state_path.write_text(json.dumps(state), encoding="utf-8")
            res = _run_inline("automerge.yml", root, {
                "STUB_STATE": str(state_path), "REPO": "owner/bistre", "EVENT_NAME": "workflow_run",
                "GITHUB_FALLBACK_TOKEN": "fb-tok", "AUTOMERGE_TOKEN": "", "AUTOMERGE_RETRY_DELAY_SECONDS": "0",
            })
            self.assertEqual(res.returncode, 0, res.stderr)
            out = json.loads(state_path.read_text(encoding="utf-8"))
            self.assertEqual(out["merged"], [10, 11, 12, 13, 14])
            self.assertEqual(out["approved"], [14])
            self.assertEqual(len(out["dispatches"]), 1)
            self.assertIn("ci.yml", out["dispatches"][0])
            self.assertIn("phase2/clean-sheet-dag-ui", out["deleted_refs"])
            self.assertIn("any/custom-bot-branch", out["deleted_refs"])

    def test_automerge_opt_outs_hold_labels_reviews_states(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            _install_python_shim(root, "gh", _AUTOMERGE_STUB)
            state_path = root / "state.json"
            good_check = [{"id": 100, "name": "ci-gate", "status": "completed", "conclusion": "success", "app": {"id": 15368}}]
            shas = [c * 40 for c in "1234567890"]
            state = {
                "open_prs": [
                    _make_pr(30, "feat/hold-label", shas[0], "owner", labels=["Do-Not-Merge"]),
                    _make_pr(31, "feat/changes-req", shas[1], "owner"),
                    _make_pr(32, "feat/reapproved", shas[2], "owner"),
                    _make_pr(33, "feat/unstable", shas[3], "owner", state="unstable"),
                    _make_pr(34, "feat/unknown", shas[4], "owner", state="unknown", mergeable=None),
                    _make_pr(35, "feat/has-hooks", shas[5], "owner", state="has_hooks", mergeable=True),
                    _make_pr(36, "release/protected", shas[6], "owner"),
                    _make_pr(37, "feat/draft", shas[7], "owner", draft=True),
                    _make_pr(38, "main", shas[8], "owner"),
                    _make_pr(39, "feat/non-default-base", shas[9], "owner", base_ref="release/v1"),
                ],
                "branch_meta": {
                    "release/protected": {"name": "release/protected", "protected": True},
                },
                "checks": {s: good_check for s in shas},
                "reviews": {
                    "31": [
                        {"user": {"login": "rev1"}, "state": "CHANGES_REQUESTED"},
                        {"user": {"login": "rev1"}, "state": "COMMENTED"},
                    ],
                    "32": [
                        {"user": {"login": "rev1"}, "state": "CHANGES_REQUESTED"},
                        {"user": {"login": "rev1"}, "state": "APPROVED"},
                    ],
                },
                "approved": [], "merged": [], "deleted_refs": [], "dispatches": [], "calls": [],
            }
            state_path.write_text(json.dumps(state), encoding="utf-8")
            res = _run_inline("automerge.yml", root, {
                "STUB_STATE": str(state_path), "REPO": "owner/bistre", "EVENT_NAME": "pull_request_target",
                "AUTOMERGE_TOKEN": "custom-tok", "GITHUB_FALLBACK_TOKEN": "fb", "AUTOMERGE_RETRY_DELAY_SECONDS": "0",
            })
            self.assertEqual(res.returncode, 0, res.stderr)
            out = json.loads(state_path.read_text(encoding="utf-8"))
            self.assertEqual(out["merged"], [32, 35])
            self.assertNotIn("release/protected", out["deleted_refs"])
            self.assertNotIn("main", out["deleted_refs"])

    def test_automerge_retries_conflict_isolation_stale_sweep(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            _install_python_shim(root, "gh", _AUTOMERGE_STUB)
            state_path = root / "state.json"
            good_check = [{"id": 100, "name": "ci-gate", "status": "completed", "conclusion": "success", "app": {"id": 15368}}]
            state = {
                "open_prs": [
                    _make_pr(20, "feat/fail-422", "1" * 40, "owner"),
                    _make_pr(21, "feat/retry-ok", "2" * 40, "owner"),
                    _make_pr(22, "feat/dirty", "3" * 40, "owner", state="dirty"),
                ],
                "checks": {"1" * 40: good_check, "2" * 40: good_check, "3" * 40: good_check},
                "merge_failures": {"20": ["HTTP 422: merge conflict"], "21": ["Base branch was modified"]},
                "branches": [
                    {"name": "main", "protected": True, "commit": {"sha": "9" * 40}},
                    {"name": "assets", "protected": False, "commit": {"sha": "a" * 40}},
                    {"name": "pr-assets", "protected": False, "commit": {"sha": "b" * 40}},
                    {"name": "feat/other-base", "protected": False, "commit": {"sha": "c" * 40}},
                    {"name": "feat/moved-tip", "protected": False, "commit": {"sha": "d" * 40}},
                    {"name": "feat/reopened", "protected": False, "commit": {"sha": "e" * 40}},
                    {"name": "stitch/old-merged", "protected": False, "commit": {"sha": "7" * 40}},
                    {"name": "phase1/old-merged", "protected": False, "commit": {"sha": "6" * 40}},
                    {"name": "chore/release-train", "protected": False, "commit": {"sha": "5" * 40}},
                    {"name": "feat/empty-tip", "protected": False, "commit": {"sha": ""}},
                    {"name": "release/protected", "protected": True, "commit": {"sha": "8" * 40}},
                ],
                "branch_pulls": {
                    "owner%3Apr-assets": [
                        {"state": "closed", "merged_at": "2026-01-01T00:00:00Z", "base": {"ref": "main"}, "head": {"ref": "pr-assets", "sha": "b" * 40, "repo": {"full_name": "owner/bistre"}}}
                    ],
                    "owner%3Afeat%2Fother-base": [
                        {"state": "closed", "merged_at": "2026-01-01T00:00:00Z", "base": {"ref": "release/v1"}, "head": {"ref": "feat/other-base", "sha": "c" * 40, "repo": {"full_name": "owner/bistre"}}}
                    ],
                    "owner%3Afeat%2Fmoved-tip": [
                        {"state": "closed", "merged_at": "2026-01-01T00:00:00Z", "base": {"ref": "main"}, "head": {"ref": "feat/moved-tip", "sha": "0" * 40, "repo": {"full_name": "owner/bistre"}}}
                    ],
                    "owner%3Afeat%2Freopened": [
                        {"state": "closed", "merged_at": "2026-01-01T00:00:00Z", "base": {"ref": "main"}, "head": {"ref": "feat/reopened", "sha": "e" * 40, "repo": {"full_name": "owner/bistre"}}},
                        {"state": "open", "merged_at": None, "base": {"ref": "main"}, "head": {"ref": "feat/reopened", "sha": "e" * 40, "repo": {"full_name": "owner/bistre"}}},
                    ],
                    "owner%3Astitch%2Fold-merged": [
                        {"state": "closed", "merged_at": "2026-01-01T00:00:00Z", "base": {"ref": "main"}, "head": {"ref": "stitch/old-merged", "sha": "7" * 40, "repo": {"full_name": "owner/bistre"}}}
                    ],
                    "owner%3Aphase1%2Fold-merged": [
                        {"state": "closed", "merged_at": "2026-01-01T00:00:00Z", "base": {"ref": "main"}, "head": {"ref": "phase1/old-merged", "sha": "6" * 40, "repo": {"full_name": "owner/bistre"}}}
                    ],
                    "owner%3Achore%2Frelease-train": [
                        {"state": "closed", "merged_at": "2026-01-01T00:00:00Z", "base": {"ref": "main"}, "head": {"ref": "chore/release-train", "sha": "5" * 40, "repo": {"full_name": "owner/bistre"}}}
                    ],
                    "owner%3Afeat%2Fempty-tip": [
                        {"state": "closed", "merged_at": "2026-01-01T00:00:00Z", "base": {"ref": "main"}, "head": {"ref": "feat/empty-tip", "sha": "4" * 40, "repo": {"full_name": "owner/bistre"}}}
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
            for expected in ("stitch/old-merged", "phase1/old-merged", "chore/release-train"):
                self.assertIn(expected, out["deleted_refs"])
            for preserved in (
                "main",
                "assets",
                "pr-assets",
                "feat/other-base",
                "feat/moved-tip",
                "feat/reopened",
                "release/protected",
                "feat/empty-tip",
            ):
                self.assertNotIn(preserved, out["deleted_refs"])
            self.assertNotIn("owner%3Amain", out.get("queried_heads", []))
            self.assertNotIn("owner%3Aassets", out.get("queried_heads", []))
            self.assertNotIn("owner%3Apr-assets", out.get("queried_heads", []))
            self.assertNotIn("owner%3Arelease%2Fprotected", out.get("queried_heads", []))

    def test_publish_demo_assets_freshness_gate(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            _install_python_shim(root, "gh", _DEMO_FRESHNESS_STUB)
            sp, gh_out = root / "state.json", root / "gh_out.txt"
            sha_new, sha_old = "a" * 40, "b" * 40

            def run_gate(st_obj: dict, extra: dict[str, str]) -> dict[str, str]:
                sp.write_text(json.dumps(st_obj), encoding="utf-8")
                gh_out.write_text("", encoding="utf-8")
                env = {
                    "STUB_STATE": str(sp), "REPO": "owner/bistre", "GITHUB_OUTPUT": str(gh_out),
                    "CURRENT_REF": "refs/heads/main", "REF_TYPE": "branch", "TARGET_BRANCH": "main",
                    "GITHUB_SHA": sha_new, "WORKFLOW_RUN_SHA": sha_new, **extra,
                }
                res = _run_inline("publish-demo-assets.yml", root, env, job_id="check-freshness")
                self.assertEqual(res.returncode, 0, res.stderr)
                return dict(ln.split("=", 1) for ln in gh_out.read_text(encoding="utf-8").splitlines() if "=" in ln)

            out_disp = run_gate({"main_sha": sha_new}, {"EVENT_NAME": "workflow_dispatch"})
            self.assertEqual(out_disp, {"should_run": "true", "source_sha": sha_new})

            out_moved = run_gate({"main_sha": "c" * 40}, {"EVENT_NAME": "workflow_run"})
            self.assertEqual(out_moved["should_run"], "false")

            out_skip = run_gate({
                "main_sha": sha_new,
                "assets_msg": f"chore(assets): publish from {sha_old[:7]}\n\nsource-sha: {sha_old}",
                "compare": {"status": "ahead", "ahead_by": 1, "files": [{"filename": "crates/bistre-core/src/lib.rs"}]},
            }, {"EVENT_NAME": "workflow_run"})
            self.assertEqual(out_skip["should_run"], "false")

            out_ui = run_gate({
                "main_sha": sha_new,
                "assets_msg": f"chore(assets): publish from {sha_old[:7]}",
                "compare": {"status": "ahead", "ahead_by": 2, "files": [{"filename": "apps/bistre_app/lib/app.dart"}]},
            }, {"EVENT_NAME": "workflow_run"})
            self.assertEqual(out_ui, {"should_run": "true", "source_sha": sha_new})

    def test_release_tag_workflow_zero_checkout_semantics(self) -> None:
        for wf in ("automerge.yml", "release-tag.yml"):
            doc = yaml.safe_load((WORKFLOWS_DIR / wf).read_text(encoding="utf-8"))
            checkout_steps = [
                step
                for job in (doc.get("jobs") or {}).values()
                for step in (job.get("steps") or [])
                if "actions/checkout@" in str(step.get("uses") or "")
            ]
            self.assertGreaterEqual(len(checkout_steps), 1, f"{wf} must sparsely checkout .github/scripts from main")
            for step in checkout_steps:
                with_cfg = step.get("with") or {}
                self.assertEqual(with_cfg.get("ref"), "main", f"{wf} checkout must be pinned strictly to ref: main")
                self.assertIs(with_cfg.get("persist-credentials"), False, f"{wf} checkout must disable persist-credentials")
                self.assertEqual(with_cfg.get("fetch-depth"), 1, f"{wf} checkout must use fetch-depth: 1")
                self.assertEqual(
                    str(with_cfg.get("sparse-checkout") or "").strip(),
                    ".github/scripts",
                    f"{wf} checkout must sparse-checkout only .github/scripts",
                )
        sha = "a" * 40
        cargo_b64 = base64.b64encode(b'[workspace.package]\nversion = "1.2.3"\n').decode("ascii")
        full_jobs = _full_ci_jobs()
        selective_jobs = [
            {**j, "conclusion": "skipped"} if j["name"] == "Windows Rust (2)" else j
            for j in full_jobs
            if j["name"] != "Linux Rust Test (1)"
        ]
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            _install_python_shim(root, "gh", _RELEASE_TAG_STUB)
            sp = root / "state.json"
            base_env = {
                "STUB_STATE": str(sp), "REPO": "owner/bistre", "EVENT_NAME": "workflow_run",
                "WORKFLOW_RUN_ID": "501", "WORKFLOW_RUN_SHA": sha,
                "RELEASE_TAG_RETRY_DELAY_SECONDS": "0", "RELEASE_TAG_CI_POLL_DELAY_SECONDS": "0",
                "RELEASE_TAG_DISPATCH_DELAY_SECONDS": "0",
            }
            sp.write_text(json.dumps({
                "main_sha": sha, "cargo_b64": cargo_b64, "tag_lookup": "404", "transient_cargo": 1,
                "run_jobs": {"501": full_jobs}, "created_tags": [], "dispatches": [], "calls": [],
            }), encoding="utf-8")
            r1 = _run_inline("release-tag.yml", root, base_env)
            self.assertEqual(r1.returncode, 0, r1.stderr)
            s1 = json.loads(sp.read_text(encoding="utf-8"))
            self.assertEqual(len(s1["created_tags"]), 1)
            self.assertIn("ref=refs/tags/v1.2.3", s1["created_tags"][0])
            self.assertEqual(len(s1["dispatches"]), 1)

            # Selective workflow_run missing required jobs fails closed without tagging.
            sp.write_text(json.dumps({
                "main_sha": sha, "cargo_b64": cargo_b64, "tag_lookup": "404",
                "run_jobs": {"501": selective_jobs}, "created_tags": [], "dispatches": [], "calls": [],
            }), encoding="utf-8")
            r_sel_wf = _run_inline("release-tag.yml", root, base_env)
            self.assertNotEqual(r_sel_wf.returncode, 0)
            self.assertIn("Windows Rust (2)", r_sel_wf.stderr)
            self.assertIn("Linux Rust Test (1)", r_sel_wf.stderr)
            s_sel_wf = json.loads(sp.read_text(encoding="utf-8"))
            self.assertEqual(s_sel_wf["created_tags"], [])
            self.assertEqual(s_sel_wf["dispatches"], [])

            # Selective workflow_dispatch run fails closed; full workflow_dispatch run succeeds with retry.
            dispatch_env = {**base_env, "EVENT_NAME": "workflow_dispatch", "WORKFLOW_RUN_ID": "", "INPUT_TESTED_SHA": sha}
            sp.write_text(json.dumps({
                "main_sha": sha, "cargo_b64": cargo_b64, "tag_lookup": "404",
                "ci_runs": [{"id": 601, "head_branch": "main", "event": "push", "status": "completed", "conclusion": "success"}],
                "run_jobs": {"601": selective_jobs}, "created_tags": [], "dispatches": [], "calls": [],
            }), encoding="utf-8")
            r_sel_disp = _run_inline("release-tag.yml", root, dispatch_env)
            self.assertNotEqual(r_sel_disp.returncode, 0)
            self.assertIn("Windows Rust (2)", r_sel_disp.stderr)
            self.assertIn("Linux Rust Test (1)", r_sel_disp.stderr)
            self.assertEqual(json.loads(sp.read_text(encoding="utf-8"))["created_tags"], [])

            sp.write_text(json.dumps({
                "main_sha": sha, "cargo_b64": cargo_b64, "tag_lookup": "404", "transient_ci_jobs": 1,
                "ci_runs": [
                    {"id": 601, "head_branch": "main", "event": "push", "status": "completed", "conclusion": "success"},
                    {"id": 602, "head_branch": "main", "event": "workflow_dispatch", "status": "completed", "conclusion": "success"},
                ],
                "run_jobs": {"601": selective_jobs, "602": full_jobs}, "created_tags": [], "dispatches": [], "calls": [],
            }), encoding="utf-8")
            r_full_disp = _run_inline("release-tag.yml", root, dispatch_env)
            self.assertEqual(r_full_disp.returncode, 0, r_full_disp.stderr)
            self.assertEqual(len(json.loads(sp.read_text(encoding="utf-8"))["created_tags"]), 1)

            # Existing tag at same SHA with no release and only failed release.yml run recovers by dispatching release.yml.
            sp.write_text(json.dumps({
                "main_sha": sha, "cargo_b64": cargo_b64, "tag_lookup": "200", "tag_sha": sha,
                "run_jobs": {"501": full_jobs},
                "releases": [],
                "release_runs": [{"head_branch": "v1.2.3", "status": "completed", "conclusion": "failure"}],
                "created_tags": [], "dispatches": [], "calls": [],
            }), encoding="utf-8")
            r2 = _run_inline("release-tag.yml", root, base_env)
            self.assertEqual(r2.returncode, 0, r2.stderr)
            s2 = json.loads(sp.read_text(encoding="utf-8"))
            self.assertEqual(s2["created_tags"], [])
            self.assertEqual(len(s2["dispatches"]), 1)

            # Existing tag with a GitHub Release or non-failed release.yml run does not re-dispatch.
            sp.write_text(json.dumps({
                "main_sha": sha, "cargo_b64": cargo_b64, "tag_lookup": "200", "tag_sha": sha,
                "run_jobs": {"501": full_jobs},
                "releases": [{"tag_name": "v1.2.3"}], "release_runs": [],
                "created_tags": [], "dispatches": [], "calls": [],
            }), encoding="utf-8")
            r2b = _run_inline("release-tag.yml", root, base_env)
            self.assertEqual(r2b.returncode, 0, r2b.stderr)
            self.assertEqual(json.loads(sp.read_text(encoding="utf-8"))["dispatches"], [])

            sp.write_text(json.dumps({
                "main_sha": sha, "cargo_b64": cargo_b64, "tag_lookup": "200", "tag_sha": sha,
                "run_jobs": {"501": full_jobs},
                "releases": [],
                "release_runs": [{"head_branch": "v1.2.3", "status": "in_progress", "conclusion": None}],
                "created_tags": [], "dispatches": [], "calls": [],
            }), encoding="utf-8")
            r2c = _run_inline("release-tag.yml", root, base_env)
            self.assertEqual(r2c.returncode, 0, r2c.stderr)
            self.assertEqual(json.loads(sp.read_text(encoding="utf-8"))["dispatches"], [])

            sp.write_text(json.dumps({
                "main_sha": sha, "cargo_b64": cargo_b64, "tag_lookup": "403",
                "run_jobs": {"501": full_jobs}, "created_tags": [], "dispatches": [], "calls": [],
            }), encoding="utf-8")
            r3 = _run_inline("release-tag.yml", root, base_env)
            self.assertNotEqual(r3.returncode, 0)
            self.assertEqual(json.loads(sp.read_text(encoding="utf-8"))["created_tags"], [])

    def test_release_tag_checks_existing_tag_before_required_ci_jobs(self) -> None:
        sha = "a" * 40
        older_sha = "b" * 40
        cargo_b64 = base64.b64encode(b'[workspace.package]\nversion = "1.2.3"\n').decode("ascii")
        non_android_jobs = [
            {**j, "conclusion": "skipped"} if j["name"] == "Linux Android APK" else j
            for j in _full_ci_jobs()
        ]
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            _install_python_shim(root, "gh", _RELEASE_TAG_STUB)
            sp = root / "state.json"
            base_env = {
                "STUB_STATE": str(sp), "REPO": "owner/bistre", "EVENT_NAME": "workflow_run",
                "WORKFLOW_RUN_ID": "701", "WORKFLOW_RUN_SHA": sha,
                "RELEASE_TAG_RETRY_DELAY_SECONDS": "0", "RELEASE_TAG_CI_POLL_DELAY_SECONDS": "0",
                "RELEASE_TAG_DISPATCH_DELAY_SECONDS": "0",
            }

            # Path-filtered main CI run (Linux Android APK skipped) exits 0 when Cargo.toml version is already tagged on an earlier commit.
            sp.write_text(json.dumps({
                "main_sha": sha, "cargo_b64": cargo_b64, "tag_lookup": "200", "tag_sha": older_sha,
                "run_jobs": {"701": non_android_jobs}, "created_tags": [], "dispatches": [], "calls": [],
            }), encoding="utf-8")
            r_earlier = _run_inline("release-tag.yml", root, base_env)
            self.assertEqual(r_earlier.returncode, 0, r_earlier.stderr)
            self.assertIn("already exists", r_earlier.stdout)
            s_earlier = json.loads(sp.read_text(encoding="utf-8"))
            self.assertEqual(s_earlier["created_tags"], [])
            self.assertEqual(s_earlier["dispatches"], [])
            self.assertFalse(any("/actions/runs/" in " ".join(c) and "/jobs" in " ".join(c) for c in s_earlier["calls"]))

            # Path-filtered main CI run exits 0 when tag at tested_sha already has a GitHub Release.
            sp.write_text(json.dumps({
                "main_sha": sha, "cargo_b64": cargo_b64, "tag_lookup": "200", "tag_sha": sha,
                "releases": [{"tag_name": "v1.2.3"}], "release_runs": [],
                "run_jobs": {"701": non_android_jobs}, "created_tags": [], "dispatches": [], "calls": [],
            }), encoding="utf-8")
            r_released = _run_inline("release-tag.yml", root, base_env)
            self.assertEqual(r_released.returncode, 0, r_released.stderr)
            self.assertIn("already has a GitHub Release", r_released.stdout)
            s_released = json.loads(sp.read_text(encoding="utf-8"))
            self.assertEqual(s_released["created_tags"], [])
            self.assertEqual(s_released["dispatches"], [])
            self.assertFalse(any("/actions/runs/" in " ".join(c) and "/jobs" in " ".join(c) for c in s_released["calls"]))

            # Path-filtered workflow_dispatch also exits 0 without polling CI runs when version is already tagged.
            dispatch_env = {**base_env, "EVENT_NAME": "workflow_dispatch", "WORKFLOW_RUN_ID": "", "INPUT_TESTED_SHA": sha}
            sp.write_text(json.dumps({
                "main_sha": sha, "cargo_b64": cargo_b64, "tag_lookup": "200", "tag_sha": older_sha,
                "ci_runs": [{"id": 702, "head_branch": "main", "event": "push", "status": "completed", "conclusion": "success"}],
                "run_jobs": {"702": non_android_jobs}, "created_tags": [], "dispatches": [], "calls": [],
            }), encoding="utf-8")
            r_disp_tagged = _run_inline("release-tag.yml", root, dispatch_env)
            self.assertEqual(r_disp_tagged.returncode, 0, r_disp_tagged.stderr)
            s_disp_tagged = json.loads(sp.read_text(encoding="utf-8"))
            self.assertFalse(any("/workflows/ci.yml/runs" in " ".join(c) for c in s_disp_tagged["calls"]))
            self.assertFalse(any("/actions/runs/" in " ".join(c) and "/jobs" in " ".join(c) for c in s_disp_tagged["calls"]))

            # Untagged Cargo.toml version still enforces Linux Android APK strictly and fails closed.
            sp.write_text(json.dumps({
                "main_sha": sha, "cargo_b64": cargo_b64, "tag_lookup": "404",
                "run_jobs": {"701": non_android_jobs}, "created_tags": [], "dispatches": [], "calls": [],
            }), encoding="utf-8")
            r_untagged = _run_inline("release-tag.yml", root, base_env)
            self.assertNotEqual(r_untagged.returncode, 0)
            self.assertIn("Linux Android APK", r_untagged.stderr)
            s_untagged = json.loads(sp.read_text(encoding="utf-8"))
            self.assertEqual(s_untagged["created_tags"], [])
            self.assertEqual(s_untagged["dispatches"], [])

            # Recovery dispatch for an unreleased tag at tested_sha still enforces Linux Android APK strictly.
            sp.write_text(json.dumps({
                "main_sha": sha, "cargo_b64": cargo_b64, "tag_lookup": "200", "tag_sha": sha,
                "releases": [], "release_runs": [{"head_branch": "v1.2.3", "status": "completed", "conclusion": "failure"}],
                "run_jobs": {"701": non_android_jobs}, "created_tags": [], "dispatches": [], "calls": [],
            }), encoding="utf-8")
            r_recover_incomplete = _run_inline("release-tag.yml", root, base_env)
            self.assertNotEqual(r_recover_incomplete.returncode, 0)
            self.assertIn("Linux Android APK", r_recover_incomplete.stderr)
            s_recover = json.loads(sp.read_text(encoding="utf-8"))
            self.assertEqual(s_recover["created_tags"], [])
            self.assertEqual(s_recover["dispatches"], [])

    def test_release_ci_duplicate_published_release_gate(self) -> None:
        full_jobs = _full_ci_jobs()
        selective_jobs = [
            {**j, "conclusion": "skipped"} if j["name"] == "Windows Rust (2)" else j
            for j in full_jobs
            if j["name"] != "Linux Rust Test (1)"
        ]
        linux_only_jobs = [j for j in full_jobs if not j["name"].startswith("Windows")]
        windows_only_jobs = [j for j in full_jobs if j["name"].startswith("Windows") or j["name"] == "ci-gate"]
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            _install_python_shim(root, "gh", _RELEASE_CI_STUB)
            sp = root / "state.json"
            base_env = {
                "STUB_STATE": str(sp), "GH_TOKEN": "tok", "REPO": "owner/bistre",
                "SHA": "a" * 40, "REF_TYPE": "tag", "RELEASE_TAG": "v1.2.3",
                "RELEASE_CI_RETRY_DELAY_SECONDS": "0",
            }

            # Selective main push run that skipped Windows Rust (2) and omitted Linux Rust Test (1) must fail closed.
            sp.write_text(json.dumps({
                "ci_runs": [{"id": 101, "head_branch": "main", "event": "push", "status": "completed", "conclusion": "success"}],
                "run_jobs": {"101": selective_jobs}, "releases_raw": "[]", "calls": [],
            }), encoding="utf-8")
            r_sel = _run_inline("release.yml", root, {**base_env, "REF_TYPE": "branch"}, job_id="ci")
            self.assertNotEqual(r_sel.returncode, 0)
            self.assertIn("Windows Rust (2)", r_sel.stderr)
            self.assertIn("Linux Rust Test (1)", r_sel.stderr)

            # Two partial runs whose union covers all 12 jobs must still fail because no single run passed all 12.
            sp.write_text(json.dumps({
                "ci_runs": [
                    {"id": 102, "head_branch": "main", "event": "push", "status": "completed", "conclusion": "success"},
                    {"id": 103, "head_branch": "main", "event": "workflow_dispatch", "status": "completed", "conclusion": "success"},
                ],
                "run_jobs": {"102": linux_only_jobs, "103": windows_only_jobs}, "releases_raw": "[]", "calls": [],
            }), encoding="utf-8")
            r_split = _run_inline("release.yml", root, {**base_env, "REF_TYPE": "branch"}, job_id="ci")
            self.assertNotEqual(r_split.returncode, 0)

            # Passing full run with transient retries on runs and jobs endpoints succeeds.
            sp.write_text(json.dumps({
                "transient_runs": 1, "transient_jobs": 1,
                "ci_runs": [{"id": 104, "head_branch": "main", "event": "workflow_dispatch", "status": "completed", "conclusion": "success"}],
                "run_jobs": {"104": full_jobs}, "releases_raw": "[]", "calls": [],
            }), encoding="utf-8")
            r_full = _run_inline("release.yml", root, {**base_env, "REF_TYPE": "branch"}, job_id="ci")
            self.assertEqual(r_full.returncode, 0, r_full.stderr)

            for label, payload, expect_ok in (
                ("no-release", "[]", True),
                ("draft-only", '[{"id":11,"tag_name":"v1.2.3","draft":true}]', True),
                ("other-tag-published", '[{"id":12,"tag_name":"v1.2.2","draft":false}]', True),
                ("published-duplicate", '[{"id":12,"tag_name":"v1.2.2","draft":false}]\n[{"id":42,"tag_name":"v1.2.3","draft":false}]', False),
            ):
                sp.write_text(json.dumps({
                    "ci_runs": [{"id": 104, "head_branch": "main", "event": "push", "status": "completed", "conclusion": "success"}],
                    "run_jobs": {"104": full_jobs}, "releases_raw": payload, "calls": [],
                }), encoding="utf-8")
                res = _run_inline("release.yml", root, base_env, job_id="ci")
                if expect_ok:
                    self.assertEqual(res.returncode, 0, f"{label} failed: {res.stderr}")
                else:
                    self.assertNotEqual(res.returncode, 0, f"{label} unexpectedly passed")
                    self.assertIn("42", res.stderr)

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
                f'tdir="${{CARGO_TARGET_DIR:-target}}"\n'
                f'echo "cargo tdir=${{tdir}} jobs=${{CARGO_BUILD_JOBS:-unset}} strip=${{CARGO_PROFILE_RELEASE_DAEMON_STRIP:-unset}} cflags=${{CFLAGS_x86_64_unknown_linux_gnu:-}} wincflags=${{CFLAGS_x86_64_pc_windows_msvc:-}} sqlite=${{LIBSQLITE3_FLAGS:-}} rf=${{RUSTFLAGS:-}} args=$*" >> "{log_file.as_posix()}"\n'
                'mkdir -p "${tdir}/x86_64-unknown-linux-gnu/release-daemon" "${tdir}/x86_64-pc-windows-msvc/release-daemon" target/release-ci\n'
                'touch "${tdir}/x86_64-unknown-linux-gnu/release-daemon/bistre-daemon" "${tdir}/x86_64-unknown-linux-gnu/release-daemon/libbistre_ffi.so"\n'
                'touch "${tdir}/x86_64-pc-windows-msvc/release-daemon/bistre-daemon.exe" "${tdir}/x86_64-pc-windows-msvc/release-daemon/bistre_ffi.dll"\n'
                'touch target/release-ci/bistre-daemon target/release-ci/libbistre_ffi.so\n',
                encoding="utf-8",
            )
            (bin_dir / "nproc").write_text("#!/usr/bin/env bash\necho 4\n", encoding="utf-8")
            (bin_dir / "flutter").write_text(
                f'#!/usr/bin/env bash\n'
                f'echo "flutter cmake=${{CMAKE_BUILD_PARALLEL_LEVEL:-unset}} args=$*" >> "{log_file.as_posix()}"\n',
                encoding="utf-8",
            )
            (root / "apps" / "bistre_app").mkdir(parents=True)
            (root / ".cargo").mkdir()
            (root / ".cargo" / "config.toml").write_text('[env]\nLIBSQLITE3_FLAGS = "-USQLITE_ENABLE_FTS3"\n', encoding="utf-8")
            (bin_dir / "nm").write_text(
                f'#!/usr/bin/env bash\necho "nm $*" >> "{log_file.as_posix()}"\n'
                'if [ "${BAD_SYMBOL:-0}" = "1" ]; then echo "0000 T serde::__private::de::Content"; '
                'elif [ "${BAD_SYMBOL:-0}" = "backtrace" ]; then echo "0000 T std::backtrace_rs::symbolize::gimli::resolve"; '
                'else echo "0000 T main"; fi\n',
                encoding="utf-8",
            )
            for tool in ("strip", "objcopy"):
                (bin_dir / tool).write_text(f'#!/usr/bin/env bash\necho "{tool} $*" >> "{log_file.as_posix()}"\n', encoding="utf-8")
            for p in bin_dir.iterdir():
                p.chmod(0o755)
            path_val = f"{bin_dir.as_posix()}:{os.environ.get('PATH', '')}" if os.name != "nt" else f"{bin_dir};{os.environ.get('PATH', '')}"
            env = {k: v for k, v in os.environ.items() if k not in ("CARGO_BUILD_JOBS", "CMAKE_BUILD_PARALLEL_LEVEL")}
            env["PATH"] = path_val
            env["NUMBER_OF_PROCESSORS"] = "4"

            r_fast = subprocess.run([bash, script, "rust", "--platform", "linux", "--ci-fast"], cwd=root, env=env, capture_output=True, text=True)
            self.assertEqual(r_fast.returncode, 0, r_fast.stderr)
            fast_log = log_file.read_text(encoding="utf-8")
            fast_cargos = [ln for ln in fast_log.splitlines() if ln.startswith("cargo ")]
            self.assertEqual(len(fast_cargos), 1)
            self.assertIn("jobs=2 ", fast_cargos[0])
            self.assertIn("--profile release-ci -p bistre-daemon -p bistre-ffi", fast_cargos[0])
            self.assertNotIn("build-std", fast_log)
            self.assertTrue((root / "target" / "release" / "bistre-daemon").is_file())
            self.assertTrue((root / "target" / "release" / "libbistre_ffi.so").is_file())

            log_file.write_text("", encoding="utf-8")
            r_plain = subprocess.run([bash, script, "rust", "--platform", "linux"], cwd=root, env=env, capture_output=True, text=True)
            self.assertEqual(r_plain.returncode, 0, r_plain.stderr)
            plain_log = log_file.read_text(encoding="utf-8")
            plain_cargos = [ln for ln in plain_log.splitlines() if ln.startswith("cargo ")]
            self.assertEqual(len(plain_cargos), 2)
            daemon_line = next(ln for ln in plain_cargos if " -p bistre-daemon" in ln)
            ffi_line = next(ln for ln in plain_cargos if " -p bistre-ffi" in ln)
            self.assertIn("tdir=target ", daemon_line)
            self.assertIn("tdir=target-ffi ", ffi_line)
            self.assertEqual(
                daemon_line.split(" strip=", 1)[1].split(" args=")[0],
                ffi_line.split(" strip=", 1)[1].split(" args=")[0],
            )
            self.assertIn("strip=unset", plain_log)
            self.assertIn("-Z checksum-freshness", plain_log)
            self.assertIn("sqlite=-USQLITE_ENABLE_FTS3 -DSQLITE_OMIT_EXPLAIN", plain_log)
            self.assertIn("rustc --locked --profile release-daemon", ffi_line)
            self.assertIn("--crate-type cdylib", ffi_line)
            self.assertIn("pack-relative-relocs", plain_log)
            self.assertNotIn("strip --strip-all", plain_log)
            self.assertEqual(plain_log.count("objcopy -R .eh_frame"), 2)
            self.assertFalse((root / "target-ffi").exists())

            log_file.write_text("", encoding="utf-8")
            r_sym = subprocess.run([bash, script, "rust", "--platform", "linux", "--glibc231", "--check-symbols"], cwd=root, env=env, capture_output=True, text=True)
            self.assertEqual(r_sym.returncode, 0, r_sym.stderr)
            sym_log = log_file.read_text(encoding="utf-8")
            sym_cargos = [ln for ln in sym_log.splitlines() if ln.startswith("cargo ")]
            self.assertEqual(len(sym_cargos), 2)
            sym_daemon = next(ln for ln in sym_cargos if " -p bistre-daemon" in ln)
            sym_ffi = next(ln for ln in sym_cargos if " -p bistre-ffi" in ln)
            self.assertEqual(
                sym_daemon.split(" strip=", 1)[1].split(" args=")[0],
                sym_ffi.split(" strip=", 1)[1].split(" args=")[0],
            )
            self.assertIn("strip=none", sym_log)
            self.assertNotIn("pack-relative-relocs", sym_log)
            self.assertIn("nm -C", sym_log)
            self.assertEqual(sym_log.count("strip --strip-all"), 2)

            log_file.write_text("", encoding="utf-8")
            r_win = subprocess.run([bash, script, "rust", "--platform", "windows"], cwd=root, env=env, capture_output=True, text=True)
            self.assertEqual(r_win.returncode, 0, r_win.stderr)
            win_log = log_file.read_text(encoding="utf-8")
            win_cargos = [ln for ln in win_log.splitlines() if ln.startswith("cargo ")]
            self.assertEqual(len(win_cargos), 2)
            win_daemon = next(ln for ln in win_cargos if " -p bistre-daemon" in ln)
            win_ffi = next(ln for ln in win_cargos if " -p bistre-ffi" in ln)
            self.assertIn("tdir=target ", win_daemon)
            self.assertIn("tdir=target-ffi ", win_ffi)
            self.assertIn("jobs=1 ", win_daemon)
            self.assertIn("jobs=1 ", win_ffi)
            self.assertIn("--target x86_64-pc-windows-msvc", win_daemon)
            self.assertIn("--crate-type cdylib", win_ffi)
            self.assertTrue((root / "target" / "release" / "bistre-daemon.exe").is_file())
            self.assertTrue((root / "target" / "release" / "bistre_ffi.dll").is_file())
            self.assertFalse((root / "target-ffi").exists())

            log_file.write_text("", encoding="utf-8")
            r_win_override = subprocess.run(
                [bash, script, "rust", "--platform", "windows"],
                cwd=root,
                env={**env, "CARGO_BUILD_JOBS": "2"},
                capture_output=True,
                text=True,
            )
            self.assertEqual(r_win_override.returncode, 0, r_win_override.stderr)
            for ln in [l for l in log_file.read_text(encoding="utf-8").splitlines() if l.startswith("cargo ")]:
                self.assertIn("jobs=2 ", ln)

            log_file.write_text("", encoding="utf-8")
            r_win_fl = subprocess.run([bash, script, "flutter", "--platform", "windows"], cwd=root, env=env, capture_output=True, text=True)
            self.assertEqual(r_win_fl.returncode, 0, r_win_fl.stderr)
            self.assertIn("flutter cmake=2 ", log_file.read_text(encoding="utf-8"))

            r_bad = subprocess.run([bash, script, "rust", "--platform", "linux", "--check-symbols"], cwd=root, env={**env, "BAD_SYMBOL": "1"}, capture_output=True, text=True)
            self.assertNotEqual(r_bad.returncode, 0)
            self.assertIn("serde::__private::de::Content", r_bad.stderr)

            r_bt = subprocess.run([bash, script, "rust", "--platform", "linux", "--check-symbols"], cwd=root, env={**env, "BAD_SYMBOL": "backtrace"}, capture_output=True, text=True)
            self.assertNotEqual(r_bt.returncode, 0)
            self.assertIn("backtrace_rs/gimli/addr2line/rustc_demangle", r_bt.stderr)

    def test_build_android_ffi_arm64_modes(self) -> None:
        bash = _bash()
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            fake_scripts = root / ".github" / "scripts"
            fake_scripts.mkdir(parents=True)
            script = fake_scripts / "build-android-ffi.sh"
            shutil.copy2(SCRIPTS_DIR / "build-android-ffi.sh", script)
            script_text = script.read_text(encoding="utf-8")
            self.assertNotIn("-DSQLITE_OMIT_JSON", script_text)
            self.assertNotIn("-USQLITE_ENABLE_FTS3", script_text)
            (root / ".cargo").mkdir()
            (root / ".cargo" / "config.toml").write_text(
                '[env]\nLIBSQLITE3_FLAGS = "-DSQLITE_OMIT_JSON -USQLITE_ENABLE_FTS3"\n',
                encoding="utf-8",
            )
            ndk_bin = root / "ndk" / "toolchains" / "llvm" / "prebuilt" / "linux-x86_64" / "bin"
            ndk_bin.mkdir(parents=True)
            for tool in ("aarch64-linux-android29-clang", "llvm-ar"):
                p = ndk_bin / tool
                p.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
                p.chmod(0o755)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            log_file = root / "android.log"
            (bin_dir / "cargo").write_text(
                f'#!/usr/bin/env bash\n'
                f'echo "cargo lto=${{CARGO_PROFILE_RELEASE_LTO:-unset}} cgu=${{CARGO_PROFILE_RELEASE_CODEGEN_UNITS:-unset}} cflags=${{CFLAGS_aarch64_linux_android:-}} rf=${{CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS:-}} args=$*" >> "{log_file.as_posix()}"\n'
                'mkdir -p "${CARGO_TARGET_DIR}/aarch64-linux-android/release-ci" "${CARGO_TARGET_DIR}/aarch64-linux-android/release"\n'
                'printf "elf" > "${CARGO_TARGET_DIR}/aarch64-linux-android/release-ci/libbistre_ffi.so"\n'
                'printf "elf" > "${CARGO_TARGET_DIR}/aarch64-linux-android/release/libbistre_ffi.so"\n',
                encoding="utf-8",
            )
            for p in bin_dir.iterdir():
                p.chmod(0o755)
            env = {**os.environ, "ANDROID_NDK_HOME": (root / "ndk").as_posix()}
            run_sh = lambda *args: subprocess.run(
                [
                    bash, "-c",
                    'uname() { echo Linux; }; export -f uname; bp="$1"; command -v cygpath >/dev/null 2>&1 && bp="$(cygpath -u "$1")"; export PATH="${bp}:$PATH"; shift; bash "$@"',
                    "_", bin_dir.as_posix(), script.as_posix(), *args,
                ],
                cwd=root, env=env, capture_output=True, text=True,
            )

            r_fast = run_sh("arm64-v8a", "--ci-fast")
            self.assertEqual(r_fast.returncode, 0, r_fast.stderr)
            fast_log = log_file.read_text(encoding="utf-8")
            self.assertIn("--profile release-ci --target aarch64-linux-android", fast_log)
            self.assertIn("--crate-type cdylib", fast_log)
            self.assertIn("max-page-size=16384", fast_log)
            self.assertNotIn("build-std", fast_log)

            log_file.write_text("", encoding="utf-8")
            r_ship = run_sh("arm64-v8a")
            self.assertEqual(r_ship.returncode, 0, r_ship.stderr)
            ship_log = log_file.read_text(encoding="utf-8")
            self.assertIn("lto=fat cgu=1", ship_log)
            self.assertIn("-Z build-std=std,panic_abort", ship_log)
            self.assertIn("--crate-type cdylib", ship_log)
            self.assertIn("max-page-size=16384", ship_log)
            self.assertIn("-DSQLITE_OMIT_JSON -USQLITE_ENABLE_FTS3", ship_log)
            self.assertIn("-DSQLITE_OMIT_EXPLAIN", ship_log)
            self.assertTrue((root / "apps/bistre_app/android/app/src/main/jniLibs/arm64-v8a/libbistre_ffi.so").is_file())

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
        post_gate = {"ci-gate", "post-ci"}
        self.assertEqual(gate_needs, set(ci["jobs"]) - post_gate)

        sync_text = (WORKFLOWS_DIR / "sync-goldens.yml").read_text(encoding="utf-8")
        sync_wf = yaml.safe_load(sync_text)
        self.assertNotIn("push", sync_wf.get(True) or sync_wf.get("on") or {})
        self.assertIn("resolve_golden_target.py", sync_text)
        self.assertIn('"pr-assets"', (SCRIPTS_DIR / "resolve_golden_target.py").read_text(encoding="utf-8"))
        automerge_text = (WORKFLOWS_DIR / "automerge.yml").read_text(encoding="utf-8")
        self.assertIn("automerge.py", automerge_text)
        self.assertIn('"pr-assets"', (SCRIPTS_DIR / "automerge.py").read_text(encoding="utf-8"))
        release_text = (WORKFLOWS_DIR / "release.yml").read_text(encoding="utf-8")
        release = yaml.safe_load(release_text)
        self.assertIn("verify_release_ci.py", release_text)
        verify_release_ci_text = (SCRIPTS_DIR / "verify_release_ci.py").read_text(encoding="utf-8")
        self.assertIn('r.get("head_branch", "main") == "main"', verify_release_ci_text)
        self.assertIn("gh_api.missing_required_jobs", verify_release_ci_text)
        self.assertIn('/actions/runs/{run_id}/jobs?per_page=100', (SCRIPTS_DIR / "gh_api.py").read_text(encoding="utf-8"))
        self.assertIn("git config --system --add safe.directory", release_text)
        self.assertIn('git -C "$flutter_root" rev-parse HEAD', release_text)
        self.assertLess(release_text.index("git config --system --add safe.directory '*'"), release_text.index("subosito/flutter-action"))

        # No workflow YAML may duplicate gh_retry or composite-action cache keys inline.
        for wf_path in sorted(WORKFLOWS_DIR.glob("*.yml")):
            wf_body = wf_path.read_text(encoding="utf-8")
            for forbidden in ("def gh_retry", "gradle-v4-", "android-sdk-v3-", "bistre-desktop-rust-bin-linux-v1-"):
                self.assertNotIn(forbidden, wf_body, f"{wf_path.name} must not inline {forbidden}")

        # Desktop --self-test must execute in Linux and Windows CI + release packaging smoke jobs.
        for wf_name, wf_doc, req_jobs in (
            ("ci.yml", ci, ("linux-desktop", "windows-desktop")),
            ("release.yml", release, ("packaging-smoke-linux", "packaging-smoke-windows")),
        ):
            for job_id in req_jobs:
                runs = "\n".join(str(s.get("run") or "") for s in (wf_doc["jobs"][job_id].get("steps") or []))
                self.assertIn("--self-test", runs, f"{wf_name} job {job_id} missing --self-test gate")

        # Windows Rust and Flutter cache restores must prefer native bsdtar before Swatinem/rust-cache
        # and subosito/flutter-action without adding C:\Windows\System32 to GITHUB_PATH.
        setup_rust_text = (SCRIPTS_DIR.parent / "actions" / "setup-rust" / "action.yml").read_text(encoding="utf-8")
        setup_rust_doc = yaml.safe_load(setup_rust_text)
        setup_rust_steps = (setup_rust_doc.get("runs") or {}).get("steps") or []
        setup_rust_bsdtar_idx = next(
            (i for i, s in enumerate(setup_rust_steps) if "prefer-windows-bsdtar.sh" in str(s.get("run") or "")),
            None,
        )
        setup_rust_cache_idx = next(
            (i for i, s in enumerate(setup_rust_steps) if "Swatinem/rust-cache" in str(s.get("uses") or "")),
            None,
        )
        self.assertIsNotNone(setup_rust_bsdtar_idx, "setup-rust missing prefer-windows-bsdtar.sh")
        self.assertIsNotNone(setup_rust_cache_idx, "setup-rust missing Swatinem/rust-cache")
        self.assertLess(setup_rust_bsdtar_idx, setup_rust_cache_idx)
        self.assertIn("runner.os == 'Windows'", str(setup_rust_steps[setup_rust_bsdtar_idx].get("if") or ""))
        self.assertNotIn("Windows\\System32", setup_rust_text)

        setup_flutter_text = (SCRIPTS_DIR.parent / "actions" / "setup-flutter" / "action.yml").read_text(encoding="utf-8")
        self.assertIn("prefer-windows-bsdtar.sh", setup_flutter_text)
        self.assertLess(
            setup_flutter_text.index("prefer-windows-bsdtar.sh"),
            setup_flutter_text.index("subosito/flutter-action"),
        )
        self.assertIn("rm -f cache.tar", setup_flutter_text)
        self.assertNotIn("Windows\\System32", setup_flutter_text)

        win_release_steps = release["jobs"]["build-desktop-windows"].get("steps") or []
        bsdtar_idx = next(
            (i for i, s in enumerate(win_release_steps) if "prefer-windows-bsdtar.sh" in str(s.get("run") or "")),
            None,
        )
        rust_cache_idx = next(
            (i for i, s in enumerate(win_release_steps) if "Swatinem/rust-cache" in str(s.get("uses") or "")),
            None,
        )
        flutter_idx = next(
            (i for i, s in enumerate(win_release_steps) if "subosito/flutter-action" in str(s.get("uses") or "")),
            None,
        )
        self.assertIsNotNone(bsdtar_idx, "release.yml build-desktop-windows missing prefer-windows-bsdtar.sh")
        self.assertIsNotNone(rust_cache_idx, "release.yml build-desktop-windows missing Swatinem/rust-cache")
        self.assertIsNotNone(flutter_idx, "release.yml build-desktop-windows missing subosito/flutter-action")
        self.assertLess(bsdtar_idx, rust_cache_idx)
        self.assertLess(bsdtar_idx, flutter_idx)
        win_release_runs = "\n".join(str(s.get("run") or "") for s in win_release_steps)
        self.assertIn("rm -f cache.tar", win_release_runs)
        self.assertNotIn("Windows\\System32", win_release_runs)

        # .cargo/config.toml must not hardcode build.jobs so parallel release scripts control worker budgets.
        cargo_cfg_text = (SCRIPTS_DIR.parent.parent / ".cargo" / "config.toml").read_text(encoding="utf-8")
        self.assertNotRegex(cargo_cfg_text, r"(?m)^\s*jobs\s*=")

        writers: dict[str, set[str]] = {}
        rust_writers: dict[str, set[str]] = {}
        for jname, jdef in ci["jobs"].items():
            for step in jdef.get("steps") or []:
                uses = str(step.get("uses") or "")
                with_cfg = step.get("with") or {}
                if "actions/cache@" in uses or "actions/cache/save@" in uses:
                    pref = prune_caches.key_prefix(str(with_cfg.get("key") or ""))
                    writers.setdefault(pref, set()).add(jname)
                if uses.endswith("/setup-android") and str(with_cfg.get("mode") or "setup") == "save":
                    writers.setdefault("android-sdk-v3-", set()).add(jname)
                    if str(with_cfg.get("setup-gradle") or "true").lower() != "false":
                        writers.setdefault("gradle-v4-", set()).add(jname)
                if uses.endswith("/restore-linux-ffi") and str(with_cfg.get("mode") or "restore") == "save":
                    writers.setdefault("bistre-desktop-rust-bin-linux-v1-", set()).add(jname)
                if uses.endswith("/setup-rust") and str(with_cfg.get("cache-shared-key") or ""):
                    if str(with_cfg.get("cache-save-if") or "false").lower() != "false":
                        rust_writers.setdefault(str(with_cfg["cache-shared-key"]), set()).add(jname)
        dups = {p: sorted(js) for p, js in writers.items() if len(js) > 1}
        self.assertEqual(dups, {}, f"duplicate cache writers in ci.yml: {dups}")
        rust_dups = {p: sorted(js) for p, js in rust_writers.items() if len(js) > 1}
        self.assertEqual(rust_dups, {}, f"duplicate rust cache writers in ci.yml: {rust_dups}")

        # No workflow or job display name may contain an ampersand (&).
        for wf_path in sorted(WORKFLOWS_DIR.glob("*.yml")):
            wf_doc = yaml.safe_load(wf_path.read_text(encoding="utf-8")) or {}
            self.assertNotIn("&", str(wf_doc.get("name") or ""), f"{wf_path.name} workflow name contains '&'")
            for jid, jdef in (wf_doc.get("jobs") or {}).items():
                self.assertNotIn("&", str(jdef.get("name") or ""), f"{wf_path.name}:{jid} job name contains '&'")

        self.assertNotIn("linux-android", ci["jobs"])
        lint_job = ci["jobs"]["linux-android-lint-test"]
        apk_job = ci["jobs"]["linux-android-apk"]
        self.assertEqual(lint_job["name"], "Linux Android Lint and Test")
        self.assertEqual(apk_job["name"], "Linux Android APK")
        self.assertEqual(lint_job["needs"], ["plan"])
        self.assertEqual(apk_job["needs"], ["plan"])

        lint_steps = lint_job.get("steps") or []
        lint_runs = "\n".join(str(s.get("run") or "") for s in lint_steps)
        self.assertIn("cargo clippy --locked --target aarch64-linux-android", lint_runs)
        self.assertIn("flutter build apk --config-only --debug", lint_runs)
        self.assertIn(":app:testDebugUnitTest -x compileFlutterBuildDebug -x copyFlutterAssetsDebug", lint_runs)
        self.assertNotIn("testReleaseUnitTest", lint_runs)
        self.assertNotIn("actions/cache/save@", "\n".join(str(s.get("uses") or "") for s in lint_steps))
        self.assertNotIn("linux-android-lint-test", {j for js in writers.values() for j in js})
        self.assertNotIn("linux-android-lint-test", {j for js in rust_writers.values() for j in js})

        apk_steps = apk_job.get("steps") or []
        apk_runs = "\n".join(str(s.get("run") or "") for s in apk_steps)
        self.assertIn("build-android-ffi.sh", apk_runs)
        self.assertIn("flutter build apk --release", apk_runs)
        self.assertIn("verify-elf", apk_runs)
        self.assertIn("zipalign\" -c -P 16 4", apk_runs)
        self.assertIn("REQUEST_INSTALL_PACKAGES", apk_runs)
        self.assertTrue(
            any(
                "actions/upload-artifact@" in str(s.get("uses") or "")
                and (s.get("with") or {}).get("name") == "symbols-android-arm64"
                for s in apk_steps
            )
        )
        self.assertIn("linux-android-apk", {j for js in writers.values() for j in js})
        self.assertIn("linux-android-apk", {j for js in rust_writers.values() for j in js})

        # Release critical-path invariants:
        # 1. nightly-release-audit installs zstd so Swatinem/rust-cache compression matches build-desktop-linux.
        nightly_runs = "\n".join(
            str(s.get("run") or "") for s in (ci["jobs"]["nightly-release-audit"].get("steps") or [])
        )
        self.assertIn("zstd", nightly_runs)

        # 2. build-desktop-linux bind-mounts host ext4 Flutter/pub caches, caches glibc 2.31 .debs, and omits bistre-tool compile.
        linux_job = release["jobs"]["build-desktop-linux"]
        container_cfg = linux_job["container"]
        self.assertIsInstance(container_cfg, dict)
        volumes = container_cfg.get("volumes") or []
        self.assertIn("/home/runner/.flutter:/home/runner/.flutter", volumes)
        self.assertIn("/home/runner/.pub-cache:/home/runner/.pub-cache", volumes)
        linux_runs = "\n".join(str(s.get("run") or "") for s in (linux_job.get("steps") or []))
        self.assertNotIn("-p bistre-tool", linux_runs)
        self.assertNotIn("bistre-tool size-check", linux_runs)
        linux_keys = [
            str((s.get("with") or {}).get("key") or "")
            for s in (linux_job.get("steps") or [])
        ]
        self.assertTrue(
            any(k.startswith("release-linux-glibc231-debs-v1-") for k in linux_keys),
            "build-desktop-linux missing release-linux-glibc231-debs-v1- cache",
        )

        # 3. build-release-tools runs on both tag runs and dry-runs, packaging-smoke-linux enforces size-check,
        # and build-android consumes release-tools-linux-x64 without bistre-tool-bin-v1 cache or Cargo fallback.
        self.assertNotIn("if", release["jobs"]["build-release-tools"])
        smoke_linux = release["jobs"]["packaging-smoke-linux"]
        self.assertIn("build-release-tools", smoke_linux["needs"])
        smoke_downloads = [
            str((s.get("with") or {}).get("name") or "")
            for s in (smoke_linux.get("steps") or [])
            if "actions/download-artifact@" in str(s.get("uses") or "")
        ]
        self.assertIn("release-tools-linux-x64", smoke_downloads)
        smoke_linux_runs = "\n".join(str(s.get("run") or "") for s in (smoke_linux.get("steps") or []))
        self.assertIn("bistre-tool size-check", smoke_linux_runs)
        self.assertIn("--bundle-dir /opt/bistre", smoke_linux_runs)

        android_job = release["jobs"]["build-android"]
        self.assertIn("build-release-tools", android_job["needs"])
        android_downloads = [
            str((s.get("with") or {}).get("name") or "")
            for s in (android_job.get("steps") or [])
            if "actions/download-artifact@" in str(s.get("uses") or "")
        ]
        self.assertIn("release-tools-linux-x64", android_downloads)
        android_text = yaml.safe_dump(android_job)
        self.assertNotIn("bistre-tool-bin-v1", android_text)
        android_runs = "\n".join(str(s.get("run") or "") for s in (android_job.get("steps") or []))
        self.assertIn("./release-tools/bistre-tool verify-apk", android_runs)
        self.assertNotIn("cargo build --locked --release -p bistre-tool", android_runs)

        # 4. prepare-ota-manifest overlaps with both smoke jobs, while publish-release gates on all four.
        ota_needs = set(release["jobs"]["prepare-ota-manifest"]["needs"])
        self.assertNotIn("packaging-smoke-linux", ota_needs)
        self.assertNotIn("packaging-smoke-windows", ota_needs)
        pub_needs = set(release["jobs"]["publish-release"]["needs"])
        self.assertTrue(
            {"prepare-ota-manifest", "build-release-tools", "packaging-smoke-linux", "packaging-smoke-windows"}.issubset(pub_needs),
            f"publish-release.needs missing required gates: {pub_needs}",
        )

        # 5. Cargo.toml does not carry the dead [profile.release-ffi] section.
        cargo_toml = (SCRIPTS_DIR.parent.parent / "Cargo.toml").read_text(encoding="utf-8")
        self.assertNotIn("[profile.release-ffi]", cargo_toml)

        self.assertNotIn("linux-rust", ci["jobs"])
        self.assertIn("linux-rust-lint", ci["jobs"])
        self.assertIn("linux-rust-test-build", ci["jobs"])
        self.assertIn("linux-rust-test", ci["jobs"])
        self.assertIn("linux-desktop-rust-build", ci["jobs"])
        lint_job = ci["jobs"]["linux-rust-lint"]
        test_build_job = ci["jobs"]["linux-rust-test-build"]
        test_job = ci["jobs"]["linux-rust-test"]
        desktop_rust_job = ci["jobs"]["linux-desktop-rust-build"]
        self.assertEqual(lint_job["name"], "Linux Rust Lint")
        self.assertEqual(test_build_job["name"], "Linux Rust Test Build")
        self.assertEqual(test_job["name"], "Linux Rust Test")
        self.assertEqual(desktop_rust_job["name"], "Linux Desktop Rust Build")
        self.assertEqual(test_job["needs"], ["plan", "linux-rust-test-build"])
        self.assertEqual((test_job.get("strategy") or {}).get("fail-fast"), False)
        self.assertEqual(((test_job.get("strategy") or {}).get("matrix") or {}).get("shard"), [1, 2])
        for step in test_job.get("steps") or []:
            uses = str(step.get("uses") or "")
            self.assertNotIn("./.github/actions/setup-rust", uses)
            self.assertNotIn("actions/cache/save@", uses)
        for step in test_build_job.get("steps") or []:
            uses = str(step.get("uses") or "")
            if "./.github/actions/setup-rust" in uses:
                self.assertNotIn("components", step.get("with") or {})
                self.assertNotIn("target", step.get("with") or {})
                self.assertNotIn("cargo-deny", str((step.get("with") or {}).get("install-tools") or ""))
        lint_text = yaml.safe_dump(lint_job)
        test_build_text = yaml.safe_dump(test_build_job)
        test_text = yaml.safe_dump(test_job)
        test_build_runs = "\n".join(str(s.get("run") or "") for s in (test_build_job.get("steps") or []))
        test_runs = "\n".join(str(s.get("run") or "") for s in (test_job.get("steps") or []))
        self.assertNotIn("mold-debs", lint_text)
        self.assertNotIn("cargo-nextest", lint_text)
        self.assertIn("needs.plan.outputs.windows_clippy", lint_text)
        self.assertNotIn("mingw-debs", test_build_text)
        self.assertNotIn("x86_64-pc-windows-gnu", test_build_text)
        self.assertNotIn("bistre-tool-bin", test_build_text)
        self.assertNotIn("mold-debs", test_text)
        self.assertIn("cargo nextest archive", test_build_runs)
        self.assertIn("--workspace --exclude bistre-tool", test_build_runs)
        self.assertIn("-p bistre-ffi --features in-process-engine", test_build_runs)
        self.assertIn("cargo test --doc --locked --workspace --exclude bistre-tool", test_build_runs)
        self.assertIn("cargo-nextest nextest run", test_runs)
        self.assertNotIn("cargo nextest run", test_runs)
        self.assertIn("--archive-file", test_runs)
        self.assertIn("--workspace-remap .", test_runs)
        self.assertIn("--extract-to .", test_runs)
        self.assertIn("--extract-overwrite", test_runs)
        self.assertIn('--partition "hash:${SHARD}/2"', test_runs)

        # Deduplicated Linux desktop Rust build feeds both linux-flutter-test and linux-desktop.
        self.assertIn("linux-desktop-rust-build", ci["jobs"]["linux-flutter-test"]["needs"])
        self.assertIn("linux-desktop-rust-build", ci["jobs"]["linux-desktop"]["needs"])
        self.assertIn("needs.linux-desktop-rust-build.result == 'skipped'", str(ci["jobs"]["linux-flutter-test"].get("if") or ""))
        self.assertIn("needs.linux-desktop-rust-build.result == 'skipped'", str(ci["jobs"]["linux-desktop"].get("if") or ""))

        win_rust_build_job = ci["jobs"]["windows-rust-build"]
        win_rust_job = ci["jobs"]["windows-rust"]
        self.assertEqual(win_rust_build_job["name"], "Windows Rust Build")
        self.assertEqual(win_rust_job["name"], "Windows Rust")
        self.assertEqual(win_rust_job["needs"], ["plan", "windows-rust-build"])
        self.assertEqual((win_rust_job.get("strategy") or {}).get("fail-fast"), False)
        self.assertEqual(((win_rust_job.get("strategy") or {}).get("matrix") or {}).get("shard"), [1, 2])
        for step in win_rust_job.get("steps") or []:
            self.assertNotIn("./.github/actions/setup-rust", str(step.get("uses") or ""))
        win_rust_build_runs = "\n".join(str(s.get("run") or "") for s in (win_rust_build_job.get("steps") or []))
        win_rust_runs = "\n".join(str(s.get("run") or "") for s in (win_rust_job.get("steps") or []))
        self.assertIn("cargo nextest archive", win_rust_build_runs)
        self.assertIn("-p bistre-tool", win_rust_build_runs)
        self.assertIn("-p bistre-ffi --features in-process-engine", win_rust_build_runs)
        self.assertIn("cargo clippy --locked --workspace --all-targets", win_rust_build_runs)
        self.assertIn("cargo-nextest nextest run", win_rust_runs)
        self.assertNotIn("cargo nextest run", win_rust_runs)
        self.assertIn("--archive-file", win_rust_runs)
        self.assertIn("--workspace-remap .", win_rust_runs)
        self.assertIn("--extract-to .", win_rust_runs)
        self.assertIn("--extract-overwrite", win_rust_runs)
        self.assertIn('--partition "hash:${SHARD}/2"', win_rust_runs)
        self.assertIn('if [ "$SHARD" = "2" ]; then', win_rust_runs)
        shard2_block = win_rust_runs.split('if [ "$SHARD" = "2" ]; then', 1)[1]
        self.assertIn("bistre-tool.tar.zst", shard2_block)
        self.assertIn("ffi-inproc.tar.zst", shard2_block)

        # Windows Desktop overlaps pub get with Rust build and bounds CMake parallelism without CL env vars.
        win_desktop_job = ci["jobs"]["windows-desktop"]
        win_desktop_setup_flutter = next(
            (s.get("with") or {} for s in (win_desktop_job.get("steps") or []) if str(s.get("uses") or "").endswith("/setup-flutter")),
            {},
        )
        self.assertIs(win_desktop_setup_flutter.get("pub-get"), False)
        win_desktop_runs = "\n".join(str(s.get("run") or "") for s in (win_desktop_job.get("steps") or []))
        self.assertIn("flutter pub get --enforce-lockfile --offline", win_desktop_runs)
        self.assertIn('CMAKE_BUILD_PARALLEL_LEVEL="$flutter_cmake_jobs"', win_desktop_runs)
        self.assertNotIn("CL=", win_desktop_runs)

    def test_shared_rust_cache_key_linux_linker_parity(self) -> None:
        setup_rust_path = SCRIPTS_DIR.parent / "actions" / "setup-rust" / "action.yml"
        setup_rust_text = setup_rust_path.read_text(encoding="utf-8")
        setup_rust = yaml.safe_load(setup_rust_text)
        inputs = setup_rust.get("inputs") or {}
        self.assertIn("linux-linker", inputs)
        self.assertEqual(str(inputs["linux-linker"].get("default") or ""), "")
        self.assertIn("mold-debs-v1-${{ runner.os }}-ubuntu-24.04", setup_rust_text)
        self.assertIn('ci-helpers.sh apt-cached "${HOME}/.cache/bistre-mold-debs" mold', setup_rust_text)
        self.assertIn(
            "CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_RUSTFLAGS=-C link-arg=-fuse-ld=mold",
            setup_rust_text,
        )
        self.assertIn("GITHUB_ENV", setup_rust_text)

        env_var = "CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_RUSTFLAGS"
        inline_re = re.compile(rf'{env_var}=(?:"([^"]*)"|\'([^\']*)\'|([^\s\\]+))')
        shared_key_configs: dict[str, list[tuple[str, str, tuple[str, ...]]]] = {}
        shared_key_writers: dict[str, set[str]] = {}

        restore_ffi_doc = yaml.safe_load(
            (SCRIPTS_DIR.parent / "actions" / "restore-linux-ffi" / "action.yml").read_text(encoding="utf-8")
        )
        restore_ffi_setup_rust = next(
            (
                step.get("with") or {}
                for step in (restore_ffi_doc.get("runs") or {}).get("steps") or []
                if str(step.get("uses") or "").endswith("/setup-rust")
            ),
            {},
        )
        self.assertEqual(restore_ffi_setup_rust.get("cache-shared-key"), "rust-linux-ci-release-v1-ubuntu-24.04")
        self.assertEqual(restore_ffi_setup_rust.get("linux-linker"), "mold")
        self.assertEqual(str(restore_ffi_setup_rust.get("cache-save-if") or "").lower(), "false")

        for wf_path in sorted(WORKFLOWS_DIR.glob("*.yml")):
            doc = yaml.safe_load(wf_path.read_text(encoding="utf-8")) or {}
            wf_env = doc.get("env") or {}
            for job_id, job in (doc.get("jobs") or {}).items():
                runs_on = str(job.get("runs-on") or "")
                if "ubuntu" not in runs_on.lower():
                    continue
                job_env = job.get("env") or {}
                steps = job.get("steps") or []
                explicit_flags: list[str] = []
                if env_var in wf_env:
                    explicit_flags.append(str(wf_env[env_var]).strip())
                if env_var in job_env:
                    explicit_flags.append(str(job_env[env_var]).strip())
                for step in steps:
                    step_env = step.get("env") or {}
                    if env_var in step_env:
                        explicit_flags.append(str(step_env[env_var]).strip())
                    run_text = str(step.get("run") or "")
                    for match in inline_re.finditer(run_text):
                        val = next(g for g in match.groups() if g is not None)
                        explicit_flags.append(val.strip())

                for step in steps:
                    uses = str(step.get("uses") or "")
                    with_cfg = step.get("with") or {}
                    if uses.endswith("/setup-rust"):
                        effective_cfg = with_cfg
                    elif (
                        uses.endswith("/restore-linux-ffi")
                        and str(with_cfg.get("mode") or "restore") == "restore"
                        and str(with_cfg.get("setup-rust-on-miss") or "false").lower() == "true"
                    ):
                        effective_cfg = restore_ffi_setup_rust
                    else:
                        continue
                    shared_key = str(effective_cfg.get("cache-shared-key") or "").strip()
                    if not shared_key:
                        continue
                    linux_linker = str(effective_cfg.get("linux-linker") or "").strip()
                    label = f"{wf_path.name}:{job_id}"
                    shared_key_configs.setdefault(shared_key, []).append(
                        (label, linux_linker, tuple(sorted(set(explicit_flags))))
                    )
                    if str(effective_cfg.get("cache-save-if") or "false").lower() != "false":
                        shared_key_writers.setdefault(shared_key, set()).add(label)

        for shared_key, entries in shared_key_configs.items():
            if len(entries) < 2:
                continue
            unique_cfgs = {(linker, flags) for _, linker, flags in entries}
            self.assertEqual(
                len(unique_cfgs),
                1,
                f"jobs sharing cache-shared-key '{shared_key}' use mismatched Linux linker configs: {entries}",
            )

        release_ci_key = "rust-linux-ci-release-v1-ubuntu-24.04"
        release_entries = shared_key_configs.get(release_ci_key) or []
        self.assertEqual(
            {label for label, _, _ in release_entries},
            {
                "ci.yml:linux-desktop-rust-build",
                "ci.yml:linux-flutter-test",
                "ci.yml:linux-desktop",
                "publish-demo-assets.yml:prepare-ffi",
                "sync-goldens.yml:render-goldens",
            },
        )
        for label, linker, flags in release_entries:
            self.assertEqual(linker, "mold", f"{label} must pass linux-linker: mold")
            self.assertEqual(flags, (), f"{label} must not override {env_var}: {flags}")
        self.assertEqual(shared_key_writers.get(release_ci_key), {"ci.yml:linux-desktop-rust-build"})

        ci = yaml.safe_load((WORKFLOWS_DIR / "ci.yml").read_text(encoding="utf-8"))
        linux_desktop_runs = "\n".join(
            str(s.get("run") or "") for s in (ci["jobs"]["linux-desktop"].get("steps") or [])
        )
        self.assertIn("liblzma-dev lld", linux_desktop_runs)
        self.assertIn("env -u RUSTFLAGS", linux_desktop_runs)

        for wf_name, job_id in (
            ("publish-demo-assets.yml", "prepare-ffi"),
            ("sync-goldens.yml", "render-goldens"),
        ):
            wf_doc = yaml.safe_load((WORKFLOWS_DIR / wf_name).read_text(encoding="utf-8"))
            job_dump = yaml.safe_dump(wf_doc["jobs"][job_id])
            self.assertNotIn("mold-debs-v1-", job_dump, f"{wf_name}:{job_id} should not duplicate mold apt cache")
            self.assertNotIn("apt-cached", job_dump, f"{wf_name}:{job_id} should delegate mold install to setup-rust")

    def test_prefer_windows_bsdtar_script(self) -> None:
        bash = _bash()
        script = SCRIPTS_DIR / "prefer-windows-bsdtar.sh"
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            sys_tar = root / "System32" / "tar.exe"
            git_tar = root / "Git" / "usr" / "bin" / "tar.exe"
            runner_temp = root / "runner_temp"
            gh_path = root / "github_path.txt"
            sys_tar.parent.mkdir(parents=True)
            git_tar.parent.mkdir(parents=True)
            runner_temp.mkdir()
            sys_tar.write_text("#!/bin/sh\necho 'bsdtar 3.7.7'\n", encoding="utf-8")
            git_tar.write_text("#!/bin/sh\necho 'tar (GNU tar) 1.35'\n", encoding="utf-8")
            gh_path.write_text("", encoding="utf-8")

            env = {
                **os.environ,
                "BISTRE_WIN_SYSTEM_TAR": sys_tar.as_posix(),
                "BISTRE_WIN_GIT_TAR": git_tar.as_posix(),
                "RUNNER_TEMP": runner_temp.as_posix(),
                "GITHUB_PATH": gh_path.as_posix(),
            }
            for _ in range(2):
                res = subprocess.run([bash, script.as_posix()], env=env, capture_output=True, text=True)
                self.assertEqual(res.returncode, 0, res.stderr)

            self.assertFalse(git_tar.exists())
            self.assertTrue(git_tar.with_name("tar.exe.msys2-disabled").is_file())
            self.assertTrue((runner_temp / "bistre-shims" / "tar.exe").is_file())
            path_lines = [ln for ln in gh_path.read_text(encoding="utf-8").splitlines() if ln.strip()]
            self.assertEqual(len(path_lines), 1)
            self.assertIn("bistre-shims", path_lines[0])
            self.assertNotIn("System32", path_lines[0])

            # Fail-safe when native Windows tar.exe is absent: leave git tar.exe untouched.
            git_tar2 = root / "Git2" / "usr" / "bin" / "tar.exe"
            git_tar2.parent.mkdir(parents=True)
            git_tar2.write_text("gnu", encoding="utf-8")
            res_missing = subprocess.run(
                [bash, script.as_posix()],
                env={
                    **env,
                    "BISTRE_WIN_SYSTEM_TAR": (root / "missing" / "tar.exe").as_posix(),
                    "BISTRE_WIN_GIT_TAR": git_tar2.as_posix(),
                },
                capture_output=True,
                text=True,
            )
            self.assertEqual(res_missing.returncode, 0, res_missing.stderr)
            self.assertTrue(git_tar2.is_file())

    def test_exclude_windows_defender_script_contract(self) -> None:
        script_text = (SCRIPTS_DIR / "exclude-windows-defender.ps1").read_text(encoding="utf-8")
        self.assertIn("try {", script_text)
        self.assertIn("} catch {", script_text)
        self.assertIn("Add-MpPreference -ExclusionPath $path -ErrorAction Stop", script_text)
        self.assertIn("::warning::", script_text)
        self.assertIn("$path", script_text)
        self.assertIn("exit 0", script_text)

        ci = yaml.safe_load((WORKFLOWS_DIR / "ci.yml").read_text(encoding="utf-8"))
        release = yaml.safe_load((WORKFLOWS_DIR / "release.yml").read_text(encoding="utf-8"))
        for wf_name, wf_doc, job_ids in (
            ("ci.yml", ci, ("windows-rust-build", "windows-rust", "windows-desktop")),
            ("release.yml", release, ("build-desktop-windows", "packaging-smoke-windows")),
        ):
            for job_id in job_ids:
                runs = "\n".join(str(s.get("run") or "") for s in (wf_doc["jobs"][job_id].get("steps") or []))
                self.assertIn(
                    ".github/scripts/exclude-windows-defender.ps1",
                    runs,
                    f"{wf_name} job {job_id} missing exclude-windows-defender.ps1",
                )
                self.assertNotIn(
                    "Add-MpPreference",
                    runs,
                    f"{wf_name} job {job_id} must not inline Add-MpPreference",
                )
        smoke_win_steps = release["jobs"]["packaging-smoke-windows"].get("steps") or []
        self.assertTrue(
            any(
                "actions/checkout@" in str(s.get("uses") or "")
                and (s.get("with") or {}).get("fetch-depth") == 1
                and (s.get("with") or {}).get("persist-credentials") is False
                and ".github/scripts" in str((s.get("with") or {}).get("sparse-checkout") or "")
                for s in smoke_win_steps
            ),
            "packaging-smoke-windows missing sparse checkout of .github/scripts",
        )

    def test_exclude_windows_defender_script_behavior(self) -> None:
        pwsh = shutil.which("pwsh")
        if not pwsh:
            raise unittest.SkipTest("pwsh not available on this host")
        script_path = (SCRIPTS_DIR / "exclude-windows-defender.ps1").as_posix()
        ps_cmd = (
            "function Get-Service { param($Name, $ErrorAction) "
            "if ($env:_TEST_SVC_STATUS -eq 'missing') { return $null }; "
            "[pscustomobject]@{ Name = $Name; Status = $env:_TEST_SVC_STATUS } }; "
            "function Add-MpPreference { param([string[]]$ExclusionPath, $ErrorAction) "
            "$fails = @($env:_TEST_FAIL_PATHS -split '\\|' | Where-Object { $_ }); "
            "foreach ($p in $ExclusionPath) { "
            "if ($fails -contains '*' -or $fails -contains $p) { throw 'Provider load failure' } "
            "Add-Content -Path $env:_TEST_LOG_FILE -Value $p } }; "
            f"& '{script_path}'"
        )

        def run_case(
            root: pathlib.Path,
            *,
            svc_status: str,
            fail_paths: str,
            extra_env: dict[str, str],
        ) -> tuple[subprocess.CompletedProcess[str], list[str]]:
            log_file = root / "excluded.log"
            if log_file.exists():
                log_file.unlink()
            env = {
                k: v
                for k, v in os.environ.items()
                if k
                not in (
                    "WORKSPACE_DIR",
                    "GITHUB_WORKSPACE",
                    "CARGO_HOME",
                    "USERPROFILE",
                    "RUNNER_TOOL_CACHE",
                    "RUNNER_TEMP",
                    "LOCALAPPDATA",
                )
            }
            env.update(
                {
                    "_TEST_SVC_STATUS": svc_status,
                    "_TEST_FAIL_PATHS": fail_paths,
                    "_TEST_LOG_FILE": log_file.as_posix(),
                    **extra_env,
                }
            )
            res = subprocess.run([pwsh, "-NoProfile", "-Command", ps_cmd], env=env, capture_output=True, text=True)
            logged = log_file.read_text(encoding="utf-8").splitlines() if log_file.is_file() else []
            return res, logged

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            sample_env = {
                "WORKSPACE_DIR": "/work/bistre",
                "CARGO_HOME": "/work/cargo",
                "RUNNER_TOOL_CACHE": "/work/toolcache",
                "RUNNER_TEMP": "/work/temp",
            }

            r_stopped, logged_stopped = run_case(root, svc_status="Stopped", fail_paths="", extra_env=sample_env)
            self.assertEqual(r_stopped.returncode, 0, r_stopped.stderr)
            self.assertEqual(logged_stopped, [])
            self.assertNotIn("::warning::", r_stopped.stdout)

            r_ok, logged_ok = run_case(root, svc_status="Running", fail_paths="", extra_env=sample_env)
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            self.assertEqual(
                logged_ok,
                ["/work/bistre", "/work/cargo", "/work/toolcache", "/work/temp"],
            )
            self.assertNotIn("::warning::", r_ok.stdout)

            r_all_fail, logged_all_fail = run_case(root, svc_status="Running", fail_paths="*", extra_env=sample_env)
            self.assertEqual(r_all_fail.returncode, 0, r_all_fail.stderr)
            self.assertEqual(logged_all_fail, [])
            self.assertIn("::warning::", r_all_fail.stdout)
            self.assertIn("/work/bistre", r_all_fail.stdout)
            self.assertIn("Provider load failure", r_all_fail.stdout)

            r_partial, logged_partial = run_case(
                root, svc_status="Running", fail_paths="/work/cargo", extra_env=sample_env
            )
            self.assertEqual(r_partial.returncode, 0, r_partial.stderr)
            self.assertEqual(logged_partial, ["/work/bistre", "/work/toolcache", "/work/temp"])
            self.assertIn("::warning::", r_partial.stdout)
            self.assertIn("/work/cargo", r_partial.stdout)
            self.assertIn("Provider load failure", r_partial.stdout)

    def test_gh_api_shared_helpers(self) -> None:
        self.assertEqual(gh_api.parse_json_pages(""), [])
        self.assertEqual(gh_api.parse_json_pages('[{"a": 1}]\n[{"a": 2}]'), [{"a": 1}, {"a": 2}])
        self.assertEqual(gh_api.parse_json_pages('{"id": 7}'), [{"id": 7}])
        self.assertEqual(gh_api.encode_ref("feat/a b#c"), "feat/a%20b%23c")

        attempts = {"n": 0}
        orig_run = subprocess.run

        def fake_run(cmd, *args, **kwargs):
            attempts["n"] += 1
            if attempts["n"] == 1:
                return subprocess.CompletedProcess(cmd, 1, "", "HTTP 503 Service Unavailable")
            return subprocess.CompletedProcess(cmd, 0, "ok\n", "")

        try:
            subprocess.run = fake_run  # type: ignore[assignment]
            rc, out, _ = gh_api.gh_retry(["api", "repos/o/r"], retry_delay=0.0)
            self.assertEqual(rc, 0)
            self.assertEqual(out.strip(), "ok")
            self.assertEqual(attempts["n"], 2)

            def fake_jobs_full(cmd, *args, **kwargs):
                return subprocess.CompletedProcess(cmd, 0, json.dumps({"jobs": _full_ci_jobs()}), "")

            subprocess.run = fake_jobs_full  # type: ignore[assignment]
            self.assertEqual(gh_api.missing_required_jobs("owner/bistre", 100, retry_delay=0.0), [])

            def fake_jobs_partial(cmd, *args, **kwargs):
                partial = [j for j in _full_ci_jobs() if j["name"] != "ci-gate"]
                return subprocess.CompletedProcess(cmd, 0, json.dumps({"jobs": partial}), "")

            subprocess.run = fake_jobs_partial  # type: ignore[assignment]
            self.assertEqual(gh_api.missing_required_jobs("owner/bistre", 101, retry_delay=0.0), ["ci-gate"])

            def fake_404(cmd, *args, **kwargs):
                return subprocess.CompletedProcess(cmd, 1, "", "HTTP 404 Not Found")

            subprocess.run = fake_404  # type: ignore[assignment]
            with self.assertRaises(subprocess.CalledProcessError):
                gh_api.gh_retry(["api", "repos/o/r"], retry_delay=0.0)
        finally:
            subprocess.run = orig_run

    def test_resolve_golden_target_script(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            gh_out = root / "gh_out.txt"
            _install_python_shim(
                root,
                "gh",
                'import json, sys\n'
                'args = sys.argv[1:]\n'
                'if args[:2] == ["api", "repos/owner/bistre/pulls/42"]:\n'
                '    print(json.dumps({"state": "open", "base": {"ref": "main"}, "head": {"ref": "feat/ui", "sha": "a" * 40, "repo": {"full_name": "owner/bistre"}}}))\n'
                'elif args[:2] == ["api", "repos/owner/bistre/branches/feat/ui"]:\n'
                '    print(json.dumps({"name": "feat/ui", "protected": False}))\n'
                'else:\n'
                '    sys.stderr.write(f"unexpected: {args}\\n"); raise SystemExit(1)\n',
            )
            res = _run_inline(
                "sync-goldens.yml",
                root,
                {
                    "REPO": "owner/bistre",
                    "CURRENT_REF": "refs/heads/main",
                    "REF_TYPE": "branch",
                    "TARGET_BRANCH": "main",
                    "INPUT_PR": "42",
                    "SYNC_GOLDENS_RETRY_DELAY_SECONDS": "0",
                    "GITHUB_OUTPUT": str(gh_out),
                },
                job_id="render-goldens",
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            out = dict(ln.split("=", 1) for ln in gh_out.read_text(encoding="utf-8").splitlines() if "=" in ln)
            self.assertEqual(out["mode"], "pr")
            self.assertEqual(out["target_branch"], "feat/ui")
            self.assertEqual(out["checkout_sha"], "a" * 40)
            self.assertEqual(out["pr_number"], "42")


if __name__ == "__main__":
    unittest.main()
