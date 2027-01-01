#!/usr/bin/env python3
"""Stdlib-only contract tests for GitHub workflows and extracted CI helper scripts."""

from __future__ import annotations

import base64
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
GITHUB_DIR = SCRIPTS_DIR.parent
WORKFLOWS_DIR = GITHUB_DIR / "workflows"
ACTIONS_DIR = GITHUB_DIR / "actions"
sys.path.insert(0, str(SCRIPTS_DIR))

import ci_planner  # noqa: E402
import gh_api  # noqa: E402


def _strip_yaml_scalar(raw: str) -> str:
    return re.sub(r"\s+#.*$", "", raw).strip().strip("'\"")


def _parse_ci_jobs(text: str) -> tuple[dict[str, dict[str, object]], set[str]]:
    """Lightweight stdlib parser for ci.yml top-level jobs, display names, shards, and ci-gate needs."""
    jobs: dict[str, dict[str, object]] = {}
    plan_outputs: set[str] = set()
    in_jobs = False
    cur_job: str | None = None
    in_plan_outputs = False
    in_gate_needs = False
    in_matrix = False

    for line in text.splitlines():
        if not in_jobs:
            if line == "jobs:":
                in_jobs = True
            continue
        if line and not line[0].isspace():
            break
        if not line.strip() or line.lstrip().startswith("#"):
            continue

        job_m = re.match(r"^  ([a-zA-Z0-9_-]+):\s*$", line)
        if job_m:
            cur_job = job_m.group(1)
            jobs[cur_job] = {"name": cur_job, "shards": [], "needs": []}
            in_plan_outputs = False
            in_gate_needs = False
            in_matrix = False
            continue
        if cur_job is None:
            continue

        if re.match(r"^    [a-zA-Z0-9_-]+:", line):
            in_plan_outputs = cur_job == "plan" and line.strip() == "outputs:"
            in_gate_needs = cur_job == "ci-gate" and line.strip() == "needs:"
            in_matrix = False

            name_m = re.match(r"^    name:\s*(.+)$", line)
            if name_m:
                jobs[cur_job]["name"] = _strip_yaml_scalar(name_m.group(1))
            inline_needs = re.match(r"^    needs:\s*\[([^\]]+)\]", line)
            if inline_needs and cur_job == "ci-gate":
                jobs[cur_job]["needs"] = [x.strip() for x in inline_needs.group(1).split(",") if x.strip()]
            continue

        if in_plan_outputs:
            out_m = re.match(r"^      ([a-zA-Z0-9_-]+):", line)
            if out_m:
                plan_outputs.add(out_m.group(1))
        elif in_gate_needs:
            need_m = re.match(r"^      -\s+([a-zA-Z0-9_-]+)\s*$", line)
            if need_m:
                jobs[cur_job]["needs"].append(need_m.group(1))  # type: ignore[union-attr]

        if line.strip() == "matrix:":
            in_matrix = True
        elif in_matrix:
            shard_m = re.match(r"^\s+shard:\s*\[([^\]]+)\]", line)
            if shard_m:
                jobs[cur_job]["shards"] = [x.strip() for x in shard_m.group(1).split(",") if x.strip()]
                in_matrix = False

    return jobs, plan_outputs


def _install_gh_stub(bin_dir: pathlib.Path, py_body: str) -> None:
    (bin_dir / "_gh_stub.py").write_text(py_body, encoding="utf-8")


def _run_script(
    script_name: str, bin_dir: pathlib.Path, extra_env: dict[str, str]
) -> subprocess.CompletedProcess[str]:
    script_path = SCRIPTS_DIR / script_name
    code = script_path.read_text(encoding="utf-8")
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
        f"exec(compile({code!r}, {str(script_path)!r}, 'exec'), {{'__name__': '__main__', '__file__': {str(script_path)!r}}})\n"
    )
    env = {**os.environ, **extra_env}
    return subprocess.run([sys.executable, "-B", "-c", harness], env=env, capture_output=True, text=True)


def _full_ci_jobs() -> list[dict]:
    return [{"name": name, "status": "completed", "conclusion": "success"} for name in gh_api.REQUIRED_CI_JOBS]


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
) -> dict:
    return {
        "number": num,
        "state": "open",
        "draft": draft,
        "author_association": assoc,
        "labels": [{"name": lbl} for lbl in (labels or [])],
        "base": {"ref": base_ref},
        "head": {"ref": ref, "sha": sha, "repo": {"full_name": repo}},
        "user": {"login": author, "type": user_type},
        "mergeable": state not in ("dirty", "unknown"),
        "mergeable_state": state,
    }


_AUTOMERGE_STUB = r'''
import json, os, pathlib, sys
state_file = pathlib.Path(os.environ["STUB_STATE"])
st = json.loads(state_file.read_text(encoding="utf-8"))
args = sys.argv[1:]
st["calls"].append({"args": args, "token": os.environ.get("GH_TOKEN", "")})
def save(): state_file.write_text(json.dumps(st), encoding="utf-8")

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
    print(json.dumps(next(p for p in st["open_prs"] if p["number"] == num)))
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
    print(json.dumps({"name": br, "protected": False}))
elif args[:3] == ["api", "-X", "DELETE"]:
    st["deleted_refs"].append(args[3].split("/refs/heads/", 1)[1])
elif args[0] == "api" and "branches?per_page=100" in " ".join(args):
    print(json.dumps(st.get("branches", [])))
elif args[0] == "api" and "pulls?state=all&head=" in " ".join(args):
    print(json.dumps([]))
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

joined = " ".join(args)
if args[0] == "api" and "/commits/main" in joined:
    print(st["main_sha"])
elif args[0] == "api" and "/workflows/ci.yml/runs" in joined:
    print(json.dumps({"workflow_runs": st.get("ci_runs", [])}))
elif args[0] == "api" and "/actions/runs/" in joined and "/jobs" in joined:
    endpoint = next(a for a in args if "/actions/runs/" in a)
    run_id = endpoint.split("/actions/runs/", 1)[1].split("/", 1)[0]
    print(json.dumps({"jobs": st.get("run_jobs", {}).get(run_id, [])}))
elif args[0] == "api" and "/contents/Cargo.toml" in joined:
    print(st["cargo_b64"])
elif args[0] == "api" and "/git/ref/tags/" in joined:
    if st.get("tag_lookup", "404") == "200":
        print(json.dumps({"ref": "refs/tags/v1.2.3", "object": {"sha": st["main_sha"], "type": "commit"}}))
        save(); raise SystemExit(0)
    save()
    sys.stderr.write("gh: Not Found (HTTP 404)\n")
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
joined = " ".join(args)
if args[0] == "api" and "/workflows/ci.yml/runs" in joined:
    print(json.dumps({"workflow_runs": st.get("ci_runs", [])}))
elif args[0] == "api" and "/actions/runs/" in joined and "/jobs" in joined:
    endpoint = next(a for a in args if "/actions/runs/" in a)
    run_id = endpoint.split("/actions/runs/", 1)[1].split("/", 1)[0]
    print(json.dumps({"jobs": st.get("run_jobs", {}).get(run_id, [])}))
elif args[0] == "api" and "/releases" in joined:
    print(st.get("releases_raw", "[]"))
else:
    sys.stderr.write(f"unexpected gh args: {args}\n")
    raise SystemExit(2)
'''

_DEMO_FRESHNESS_STUB = r'''
import json, os, pathlib, sys
st = json.loads(pathlib.Path(os.environ["STUB_STATE"]).read_text(encoding="utf-8"))
args = sys.argv[1:]
endpoint = args[1] if len(args) >= 2 and args[0] == "api" else ""
if endpoint.endswith("/commits/main"):
    print(json.dumps({"sha": st["main_sha"]}))
elif endpoint.endswith("/commits/assets"):
    print(json.dumps({"commit": {"message": st["assets_msg"]}}))
elif "/compare/" in endpoint:
    print(json.dumps(st["compare"]))
else:
    raise SystemExit(f"unexpected gh call: {args}")
'''


class WorkflowContractTests(unittest.TestCase):
    def test_all_actions_pinned_to_40_hex_sha(self) -> None:
        uses_re = re.compile(r"^\s*(?:-\s*)?uses:\s*(.+)$")
        sha_re = re.compile(r"^[^@\s]+@[0-9a-f]{40}$")
        files = sorted(WORKFLOWS_DIR.glob("*.yml")) + sorted(ACTIONS_DIR.glob("*/action.yml"))
        self.assertTrue(files)
        for path in files:
            for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                if line.lstrip().startswith("#"):
                    continue
                m = uses_re.match(line)
                if not m:
                    continue
                ref = _strip_yaml_scalar(m.group(1))
                if ref.startswith("./"):
                    continue
                self.assertRegex(ref, sha_re, f"{path.relative_to(GITHUB_DIR)}:{lineno} unpinned action: {ref}")

    def test_workflow_and_job_display_name_hygiene(self) -> None:
        for path in sorted(WORKFLOWS_DIR.glob("*.yml")):
            for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                if re.match(r"^(?:name|    name):", line):
                    val = _strip_yaml_scalar(line.split(":", 1)[1])
                    self.assertNotIn("&", val, f"{path.name}:{lineno} display name contains '&': {val}")
                    self.assertNotIn("Linux Android", val, f"{path.name}:{lineno} display name contains 'Linux Android': {val}")
                    if path.name == "ci.yml" and line.startswith("    name:"):
                        self.assertNotIn("Test", val, f"ci.yml:{lineno} job display name contains 'Test': {val}")

    def test_privileged_workflow_checkout_safety(self) -> None:
        for wf in ("automerge.yml", "release-tag.yml"):
            text = (WORKFLOWS_DIR / wf).read_text(encoding="utf-8")
            self.assertIn("uses: actions/checkout@", text, f"{wf} missing checkout step")
            self.assertRegex(text, r"(?m)^\s+ref:\s*main\s*$", f"{wf} must pin checkout ref: main")
            self.assertRegex(text, r"(?m)^\s+fetch-depth:\s*1\s*$", f"{wf} must use fetch-depth: 1")
            self.assertRegex(text, r"(?m)^\s+persist-credentials:\s*false\s*$", f"{wf} must disable persist-credentials")
            self.assertRegex(text, r"(?m)^\s+sparse-checkout:\s*\.github/scripts\s*$", f"{wf} must sparse-checkout .github/scripts")
        automerge_text = (WORKFLOWS_DIR / "automerge.yml").read_text(encoding="utf-8")
        self.assertIn("github.event.workflow_run.head_repository.full_name == github.repository", automerge_text)
        self.assertIn("github.event.pull_request.head.repo.full_name == github.repository", automerge_text)

    def test_ci_yml_gate_and_required_jobs_sync(self) -> None:
        text = (WORKFLOWS_DIR / "ci.yml").read_text(encoding="utf-8")
        jobs, plan_outputs = _parse_ci_jobs(text)

        self.assertNotRegex(text, r"(?m)^\s+matrix:\s*$", "ci.yml must not use matrix shards")
        for job_id, info in jobs.items():
            self.assertEqual(info["shards"], [], f"ci.yml job {job_id!r} must not declare shards")

        expected_gate_needs = sorted(j for j in jobs if j not in ("ci-gate", "post-ci"))
        actual_gate_needs = sorted(jobs["ci-gate"]["needs"])  # type: ignore[arg-type]
        self.assertEqual(actual_gate_needs, expected_gate_needs)

        expected_plan_outputs = set(ci_planner.PLAN_KEYS) | {"pr_scoped_dispatch"}
        self.assertEqual(plan_outputs, expected_plan_outputs)
        referenced_outputs = set(re.findall(r"needs\.plan\.outputs\.([a-zA-Z0-9_-]+)", text))
        self.assertTrue(referenced_outputs.issubset(plan_outputs), f"missing plan outputs: {referenced_outputs - plan_outputs}")

        live_job_names = {str(info["name"]) for info in jobs.values()}
        for req in gh_api.REQUIRED_CI_JOBS:
            self.assertIn(req, live_job_names, f"REQUIRED_CI_JOBS entry {req!r} not found in ci.yml")
        expected_required = {
            str(info["name"])
            for job_id, info in jobs.items()
            if job_id not in ("plan", "nightly-audit", "post-ci")
        }
        self.assertEqual(set(gh_api.REQUIRED_CI_JOBS), expected_required)

    def test_ffi_bin_cache_keys_cover_bistre_ffi_workspace_closure(self) -> None:
        import tomllib

        crates_dir = GITHUB_DIR.parent / "crates"
        manifests: dict[str, dict] = {}
        for cargo_toml in sorted(crates_dir.glob("*/Cargo.toml")):
            data = tomllib.loads(cargo_toml.read_text(encoding="utf-8"))
            name = data.get("package", {}).get("name")
            if name:
                manifests[name] = data

        closure: set[str] = set()
        stack = ["bistre-ffi"]
        while stack:
            name = stack.pop()
            if name in closure or name not in manifests:
                continue
            closure.add(name)
            data = manifests[name]
            dep_tables = [data.get("dependencies", {})]
            for target_cfg in data.get("target", {}).values():
                if isinstance(target_cfg, dict):
                    dep_tables.append(target_cfg.get("dependencies", {}))
            for deps in dep_tables:
                for dep_name, spec in deps.items():
                    optional = isinstance(spec, dict) and bool(spec.get("optional", False))
                    if not optional and dep_name in manifests:
                        stack.append(dep_name)

        expected_globs = {f"crates/{name}/**" for name in closure}
        key_re = re.compile(r"bistre-ffi-bin-[^\n]*hashFiles\(([^)]+)\)")
        for path in (ACTIONS_DIR / "restore-linux-ffi" / "action.yml", WORKFLOWS_DIR / "ci.yml"):
            matches = key_re.findall(path.read_text(encoding="utf-8"))
            self.assertTrue(matches, f"{path.name} missing bistre-ffi-bin hashFiles key")
            for args in matches:
                globs = {m.strip().strip("'\"") for m in args.split(",")}
                self.assertTrue(
                    expected_globs.issubset(globs),
                    f"{path.name} bistre-ffi-bin hashFiles missing crates: {sorted(expected_globs - globs)}",
                )


class ScriptBehaviorTests(unittest.TestCase):
    def test_automerge_eligibility_opt_outs_and_conflict_isolation(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            _install_gh_stub(root, _AUTOMERGE_STUB)
            sp = root / "state.json"

            sha_ok, sha_fork, sha_hold, sha_dirty = "1" * 40, "2" * 40, "3" * 40, "4" * 40
            green = [{"id": 1, "name": "ci-gate", "status": "completed", "conclusion": "success", "app": {"id": 15368}}]
            state = {
                "open_prs": [
                    _make_pr(10, "feat/ok", sha_ok, "owner", state="clean"),
                    _make_pr(11, "feat/fork", sha_fork, "ext", repo="ext/bistre", assoc="NONE"),
                    _make_pr(12, "feat/hold", sha_hold, "owner", labels=["do-not-merge"]),
                    _make_pr(13, "feat/dirty", sha_dirty, "owner", state="dirty"),
                    _make_pr(14, "feat/bot", sha_ok, "dependabot[bot]", state="blocked", user_type="Bot", assoc="NONE"),
                ],
                "checks": {sha_ok: green, sha_fork: green, sha_hold: green, sha_dirty: green},
                "approved": [], "merged": [], "deleted_refs": [], "dispatches": [], "calls": [],
            }
            sp.write_text(json.dumps(state), encoding="utf-8")
            res = _run_script("automerge.py", root, {
                "STUB_STATE": str(sp), "REPO": "owner/bistre",
                "AUTOMERGE_TOKEN": "pat-token", "GITHUB_FALLBACK_TOKEN": "gh-token",
                "EVENT_NAME": "workflow_run", "INPUT_PR": "", "AUTOMERGE_RETRY_DELAY_SECONDS": "0",
            })
            self.assertEqual(res.returncode, 0, res.stderr)
            out = json.loads(sp.read_text(encoding="utf-8"))
            self.assertEqual(out["merged"], [10, 14])
            self.assertEqual(out["approved"], [14])

    def test_check_demo_freshness_behavior(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            _install_gh_stub(root, _DEMO_FRESHNESS_STUB)
            sp, gh_out = root / "state.json", root / "gh_out.txt"
            sha_new, sha_old = "a" * 40, "b" * 40

            def run_gate(st_obj: dict, extra: dict[str, str]) -> dict[str, str]:
                sp.write_text(json.dumps(st_obj), encoding="utf-8")
                gh_out.write_text("", encoding="utf-8")
                res = _run_script("check_demo_freshness.py", root, {
                    "STUB_STATE": str(sp), "REPO": "owner/bistre", "GITHUB_OUTPUT": str(gh_out),
                    "CURRENT_REF": "refs/heads/main", "REF_TYPE": "branch", "TARGET_BRANCH": "main",
                    "GITHUB_SHA": sha_new, "WORKFLOW_RUN_SHA": sha_new, **extra,
                })
                self.assertEqual(res.returncode, 0, res.stderr)
                return dict(ln.split("=", 1) for ln in gh_out.read_text(encoding="utf-8").splitlines() if "=" in ln)

            self.assertEqual(run_gate({"main_sha": sha_new}, {"EVENT_NAME": "workflow_dispatch"}), {"should_run": "true", "source_sha": sha_new})
            self.assertEqual(run_gate({"main_sha": "c" * 40}, {"EVENT_NAME": "workflow_run"})["should_run"], "false")
            self.assertEqual(run_gate({
                "main_sha": sha_new,
                "assets_msg": f"chore(assets): publish from {sha_old[:7]}\n\nsource-sha: {sha_old}",
                "compare": {"status": "ahead", "ahead_by": 1, "files": [{"filename": "crates/bistre-core/src/lib.rs"}]},
            }, {"EVENT_NAME": "workflow_run"})["should_run"], "false")
            self.assertEqual(run_gate({
                "main_sha": sha_new,
                "assets_msg": f"chore(assets): publish from {sha_old[:7]}",
                "compare": {"status": "ahead", "ahead_by": 2, "files": [{"filename": "apps/bistre_app/lib/app.dart"}]},
            }, {"EVENT_NAME": "workflow_run"}), {"should_run": "true", "source_sha": sha_new})

    def test_release_tag_behavior(self) -> None:
        sha = "a" * 40
        cargo_b64 = base64.b64encode(b'[workspace.package]\nversion = "1.2.3"\n').decode("ascii")
        full_jobs = _full_ci_jobs()
        selective_jobs = [j for j in full_jobs if j["name"] != "Linux Rust"]

        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            _install_gh_stub(root, _RELEASE_TAG_STUB)
            sp = root / "state.json"
            base_env = {
                "STUB_STATE": str(sp), "REPO": "owner/bistre", "EVENT_NAME": "workflow_run",
                "WORKFLOW_RUN_ID": "501", "WORKFLOW_RUN_SHA": sha,
                "RELEASE_TAG_RETRY_DELAY_SECONDS": "0", "RELEASE_TAG_CI_POLL_DELAY_SECONDS": "0",
                "RELEASE_TAG_DISPATCH_DELAY_SECONDS": "0",
            }

            # Full CI green -> creates tag and dispatches release.yml.
            sp.write_text(json.dumps({
                "main_sha": sha, "cargo_b64": cargo_b64, "tag_lookup": "404",
                "ci_runs": [{"id": 501, "status": "completed", "conclusion": "success", "event": "push", "head_branch": "main", "head_sha": sha}],
                "run_jobs": {"501": full_jobs}, "created_tags": [], "dispatches": [], "calls": [],
            }), encoding="utf-8")
            r_ok = _run_script("release_tag.py", root, base_env)
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            st_ok = json.loads(sp.read_text(encoding="utf-8"))
            self.assertEqual(len(st_ok["created_tags"]), 1)
            self.assertEqual(len(st_ok["dispatches"]), 1)

            # Incomplete CI -> fails closed without creating a tag.
            sp.write_text(json.dumps({
                "main_sha": sha, "cargo_b64": cargo_b64, "tag_lookup": "404",
                "ci_runs": [{"id": 501, "status": "completed", "conclusion": "success", "event": "push", "head_branch": "main", "head_sha": sha}],
                "run_jobs": {"501": selective_jobs}, "created_tags": [], "dispatches": [], "calls": [],
            }), encoding="utf-8")
            r_skip = _run_script("release_tag.py", root, base_env)
            self.assertNotEqual(r_skip.returncode, 0)
            self.assertIn("missing required jobs", r_skip.stderr)
            st_skip = json.loads(sp.read_text(encoding="utf-8"))
            self.assertEqual(st_skip["created_tags"], [])

            # Existing tag with published release -> exits early before querying CI jobs.
            sp.write_text(json.dumps({
                "main_sha": sha, "cargo_b64": cargo_b64, "tag_lookup": "200",
                "releases": [{"tag_name": "v1.2.3", "draft": False}],
                "created_tags": [], "dispatches": [], "calls": [],
            }), encoding="utf-8")
            r_exist = _run_script("release_tag.py", root, base_env)
            self.assertEqual(r_exist.returncode, 0, r_exist.stderr)
            st_exist = json.loads(sp.read_text(encoding="utf-8"))
            self.assertFalse(any("/jobs" in " ".join(c) for c in st_exist["calls"]))

    def test_verify_release_ci_behavior(self) -> None:
        sha = "b" * 40
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            _install_gh_stub(root, _RELEASE_CI_STUB)
            sp = root / "state.json"
            base_env = {
                "STUB_STATE": str(sp), "REPO": "owner/bistre", "SHA": sha,
                "REF_TYPE": "tag", "RELEASE_TAG": "v1.2.3", "RELEASE_CI_RETRY_DELAY_SECONDS": "0",
            }
            # Duplicate published release fails closed.
            sp.write_text(json.dumps({
                "releases_raw": json.dumps([{"tag_name": "v1.2.3", "draft": False}]),
                "ci_runs": [], "run_jobs": {},
            }), encoding="utf-8")
            self.assertNotEqual(_run_script("verify_release_ci.py", root, base_env).returncode, 0)

            # Full CI green passes.
            sp.write_text(json.dumps({
                "releases_raw": "[]",
                "ci_runs": [{"id": 701, "status": "completed", "conclusion": "success", "event": "push", "head_branch": "main", "head_sha": sha}],
                "run_jobs": {"701": _full_ci_jobs()},
            }), encoding="utf-8")
            r_ok = _run_script("verify_release_ci.py", root, base_env)
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)

    def test_gh_api_shared_helpers(self) -> None:
        self.assertEqual(gh_api.parse_json_pages(""), [])
        self.assertEqual(gh_api.parse_json_pages('[{"a": 1}]\n[{"a": 2}]'), [{"a": 1}, {"a": 2}])
        self.assertEqual(gh_api.encode_ref("feat/a b#c"), "feat/a%20b%23c")

        attempts = {"n": 0}
        orig_run = subprocess.run

        def fake_retry(cmd, *args, **kwargs):
            attempts["n"] += 1
            if attempts["n"] == 1:
                return subprocess.CompletedProcess(cmd, 1, "", "HTTP 503 Service Unavailable")
            return subprocess.CompletedProcess(cmd, 0, "ok\n", "")

        try:
            subprocess.run = fake_retry  # type: ignore[assignment]
            rc, out, _ = gh_api.gh_retry(["api", "repos/o/r"], retry_delay=0.0)
            self.assertEqual((rc, out.strip(), attempts["n"]), (0, "ok", 2))

            subprocess.run = lambda cmd, *a, **kw: subprocess.CompletedProcess(cmd, 0, json.dumps({"jobs": _full_ci_jobs()}), "")  # type: ignore[assignment]
            self.assertEqual(gh_api.missing_required_jobs("owner/bistre", 100, retry_delay=0.0), [])

            partial = [j for j in _full_ci_jobs() if j["name"] != "ci-gate"]
            subprocess.run = lambda cmd, *a, **kw: subprocess.CompletedProcess(cmd, 0, json.dumps({"jobs": partial}), "")  # type: ignore[assignment]
            self.assertEqual(gh_api.missing_required_jobs("owner/bistre", 101, retry_delay=0.0), ["ci-gate"])

            subprocess.run = lambda cmd, *a, **kw: subprocess.CompletedProcess(cmd, 1, "", "HTTP 404 Not Found")  # type: ignore[assignment]
            with self.assertRaises(subprocess.CalledProcessError):
                gh_api.gh_retry(["api", "repos/o/r"], retry_delay=0.0)
        finally:
            subprocess.run = orig_run

    def test_resolve_golden_target_script(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            gh_out = root / "gh_out.txt"
            _install_gh_stub(
                root,
                'import json, sys\n'
                'args = sys.argv[1:]\n'
                'if args[:2] == ["api", "repos/owner/bistre/pulls/42"]:\n'
                '    print(json.dumps({"state": "open", "base": {"ref": "main"}, "head": {"ref": "feat/ui", "sha": "a" * 40, "repo": {"full_name": "owner/bistre"}}}))\n'
                'elif args[:2] == ["api", "repos/owner/bistre/branches/feat/ui"]:\n'
                '    print(json.dumps({"name": "feat/ui", "protected": False}))\n'
                'else:\n'
                '    sys.stderr.write(f"unexpected: {args}\\n"); raise SystemExit(1)\n',
            )
            res = _run_script("resolve_golden_target.py", root, {
                "REPO": "owner/bistre", "CURRENT_REF": "refs/heads/main", "REF_TYPE": "branch",
                "TARGET_BRANCH": "main", "INPUT_PR": "42",
                "SYNC_GOLDENS_RETRY_DELAY_SECONDS": "0", "GITHUB_OUTPUT": str(gh_out),
            })
            self.assertEqual(res.returncode, 0, res.stderr)
            out = dict(ln.split("=", 1) for ln in gh_out.read_text(encoding="utf-8").splitlines() if "=" in ln)
            self.assertEqual(out["mode"], "pr")
            self.assertEqual(out["target_branch"], "feat/ui")
            self.assertEqual(out["checkout_sha"], "a" * 40)
            self.assertEqual(out["pr_number"], "42")


if __name__ == "__main__":
    unittest.main()
