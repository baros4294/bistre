#!/usr/bin/env python3
"""Unit tests for GitHub Actions workflows, automerge, release tags, and cache ownership."""

from __future__ import annotations

import json
import os
import pathlib
import re
import stat
import subprocess
import tempfile
import tomllib
import unittest

from _ci_test_helpers import REPO_ROOT, SCRIPTS_DIR, default_linux_workspace_deps
import ci_planner


def _extract_automerge_run_script(workflow_text: str) -> str:
    lines = workflow_text.splitlines()
    start = next(i for i, line in enumerate(lines) if line.strip() == "run: |") + 1
    body: list[str] = []
    for line in lines[start:]:
        if line and not line.startswith(" " * 10):
            break
        body.append(line[10:] if line.startswith(" " * 10) else "")
    return "\n".join(body) + "\n"


def _extract_yaml_block(workflow_text: str, key: str) -> dict[str, str]:
    lines = workflow_text.splitlines()
    start = next(i for i, line in enumerate(lines) if line.strip() == f"{key}:") + 1
    entries: dict[str, str] = {}
    for line in lines[start:]:
        if line and not line.startswith("  "):
            break
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or ":" not in stripped:
            continue
        k, v = stripped.split(":", 1)
        entries[k.strip()] = v.split("#", 1)[0].strip()
    return entries


def _make_stub_pr(
    number: int,
    head_ref: str = "stitch/test-pr",
    head_sha: str = "abc1234",
    author: str = "bot",
    draft: bool = False,
    state: str = "open",
    base_ref: str = "main",
    head_repo: str = "baros4294/bistre",
) -> dict[str, object]:
    return {
        "number": number,
        "state": state,
        "draft": draft,
        "base": {"ref": base_ref},
        "head": {"ref": head_ref, "sha": head_sha, "repo": {"full_name": head_repo}},
        "user": {"login": author},
    }


def _run_automerge_with_stub_gh(
    script: str,
    automerge_token: str,
    fallback_token: str,
    merge_outcomes: list[tuple[int, str]] | None = None,
    api_pull_outcomes: list[tuple[int, str]] | None = None,
    api_checks_outcomes: list[tuple[int, str]] | None = None,
    workflow_run_outcomes: list[tuple[int, str]] | None = None,
    head_ref: str = "stitch/test-pr",
    author: str = "bot",
    token_owner: str = "baros4294",
    check: bool = True,
    input_pr: str = "42",
    event_name: str = "workflow_dispatch",
    pulls_passes: list[list[list[dict[str, object]]]] | None = None,
    check_runs_by_sha: dict[str, int | list[int]] | None = None,
    merge_outcomes_by_pr: dict[str, list[tuple[int, str]]] | None = None,
    pull_details_by_pr: dict[str, list[dict[str, object]]] | None = None,
    max_passes: int | None = None,
    now_epoch: int | None = None,
    default_branch: str = "main",
    branches_pages: list[list[dict[str, object]]] | None = None,
    branch_info_by_name: dict[str, dict[str, object] | tuple[int, str]] | None = None,
    delete_ref_outcomes: list[tuple[int, str]] | None = None,
    delete_ref_outcomes_by_branch: dict[str, list[tuple[int, str]]] | None = None,
    pulls_by_head: dict[str, list[dict[str, object]]] | None = None,
    sweep_max_branches: int | None = None,
) -> tuple[subprocess.CompletedProcess[str], list[dict[str, object]]]:
    with tempfile.TemporaryDirectory() as td:
        root = pathlib.Path(td)
        log_path = root / "gh_calls.jsonl"
        outcomes_path = root / "gh_outcomes.json"
        outcomes_path.write_text(
            json.dumps({
                "pr_merge": merge_outcomes or [],
                "pr_merge_by_pr": merge_outcomes_by_pr or {},
                "api_pull": api_pull_outcomes or [],
                "api_checks": api_checks_outcomes or [],
                "workflow_run": workflow_run_outcomes or [],
                "pulls_passes": pulls_passes or [],
                "check_runs_by_sha": check_runs_by_sha or {},
                "pull_details_by_pr": pull_details_by_pr or {},
                "default_branch": default_branch,
                "branches_pages": branches_pages or [],
                "branch_info_by_name": branch_info_by_name or {},
                "delete_ref": delete_ref_outcomes or [],
                "delete_ref_by_branch": delete_ref_outcomes_by_branch or {},
                "pulls_by_head": pulls_by_head or {},
            }),
            encoding="utf-8",
        )
        stub_gh = root / "gh"
        stub_gh.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, pathlib, re, sys, urllib.parse\n"
            f"log = pathlib.Path({str(log_path)!r})\n"
            f"outcomes_path = pathlib.Path({str(outcomes_path)!r})\n"
            "args = sys.argv[1:]\n"
            "with log.open('a', encoding='utf-8') as f:\n"
            "    f.write(json.dumps({\n"
            "        'args': args,\n"
            "        'gh_token': os.environ.get('GH_TOKEN'),\n"
            "        'automerge_token': os.environ.get('AUTOMERGE_TOKEN'),\n"
            "        'fallback_token': os.environ.get('GITHUB_FALLBACK_TOKEN'),\n"
            "    }) + '\\n')\n"
            "def pop_outcome(key, subkey=None):\n"
            "    data = json.loads(outcomes_path.read_text(encoding='utf-8'))\n"
            "    if subkey is not None:\n"
            "        bucket = data.get(key, {})\n"
            "        queue = bucket.get(subkey, [])\n"
            "    else:\n"
            "        queue = data.get(key, [])\n"
            "    if not queue:\n"
            "        return\n"
            "    rc, msg = queue.pop(0)\n"
            "    if subkey is not None:\n"
            "        bucket[subkey] = queue\n"
            "        data[key] = bucket\n"
            "    else:\n"
            "        data[key] = queue\n"
            "    outcomes_path.write_text(json.dumps(data), encoding='utf-8')\n"
            "    if msg:\n"
            "        (sys.stderr if rc else sys.stdout).write(msg + '\\n')\n"
            "    if rc:\n"
            "        sys.exit(rc)\n"
            "api_method = 'GET'\n"
            "api_path = ''\n"
            "if args[:1] == ['api']:\n"
            "    i = 1\n"
            "    while i < len(args):\n"
            "        a = args[i]\n"
            "        if a in ('-X', '--method') and i + 1 < len(args):\n"
            "            api_method = args[i + 1].upper()\n"
            "            i += 2\n"
            "            continue\n"
            "        if a.startswith('--method='):\n"
            "            api_method = a.split('=', 1)[1].upper()\n"
            "            i += 1\n"
            "            continue\n"
            "        if a in ('--jq', '-q', '-f', '-F', '-H', '--header', '--input') and i + 1 < len(args):\n"
            "            i += 2\n"
            "            continue\n"
            "        if a.startswith('-'):\n"
            "            i += 1\n"
            "            continue\n"
            "        api_path = a\n"
            "        break\n"
            "pull_match = re.search(r'/pulls/(\\d+)$', api_path) if args[:1] == ['api'] else None\n"
            "if pull_match:\n"
            "    pr_id = pull_match.group(1)\n"
            "    pop_outcome('api_pull')\n"
            "    data = json.loads(outcomes_path.read_text(encoding='utf-8'))\n"
            "    detail_queue = data.get('pull_details_by_pr', {}).get(pr_id, [])\n"
            "    if detail_queue:\n"
            "        detail = detail_queue.pop(0) if len(detail_queue) > 1 else detail_queue[0]\n"
            "        data['pull_details_by_pr'][pr_id] = detail_queue\n"
            "        outcomes_path.write_text(json.dumps(data), encoding='utf-8')\n"
            "    else:\n"
            "        detail = {'mergeable': True, 'mergeable_state': 'clean'}\n"
            "    payload = {\n"
            "        'number': int(pr_id), 'state': 'open', 'draft': False,\n"
            "        'base': {'ref': 'main'},\n"
            f"        'head': {{'ref': {head_ref!r}, 'sha': 'abc1234', 'repo': {{'full_name': 'baros4294/bistre'}}}},\n"
            f"        'user': {{'login': {author!r}}},\n"
            "        'mergeable': True, 'mergeable_state': 'clean',\n"
            "    }\n"
            "    payload.update(detail)\n"
            "    print(json.dumps(payload))\n"
            "elif args[:1] == ['api'] and '/pulls?' in api_path and 'head=' in api_path:\n"
            "    qs = urllib.parse.parse_qs(api_path.split('?', 1)[1])\n"
            "    head_val = qs.get('head', [''])[0]\n"
            "    data = json.loads(outcomes_path.read_text(encoding='utf-8'))\n"
            "    prs = data.get('pulls_by_head', {}).get(head_val, [])\n"
            "    print(json.dumps(prs))\n"
            "elif args[:1] == ['api'] and '/pulls?' in api_path:\n"
            "    pop_outcome('api_pull')\n"
            "    data = json.loads(outcomes_path.read_text(encoding='utf-8'))\n"
            "    passes = data.get('pulls_passes', [])\n"
            "    pages = passes.pop(0) if passes else [[]]\n"
            "    data['pulls_passes'] = passes\n"
            "    outcomes_path.write_text(json.dumps(data), encoding='utf-8')\n"
            "    for page in pages:\n"
            "        print(json.dumps(page))\n"
            "elif args[:1] == ['api'] and api_method == 'DELETE' and '/git/refs/heads/' in api_path:\n"
            "    ref_name = api_path.split('/git/refs/heads/', 1)[1]\n"
            "    decoded_ref = urllib.parse.unquote(ref_name)\n"
            "    data = json.loads(outcomes_path.read_text(encoding='utf-8'))\n"
            "    by_branch = data.get('delete_ref_by_branch', {})\n"
            "    if ref_name in by_branch:\n"
            "        pop_outcome('delete_ref_by_branch', ref_name)\n"
            "    elif decoded_ref in by_branch:\n"
            "        pop_outcome('delete_ref_by_branch', decoded_ref)\n"
            "    else:\n"
            "        pop_outcome('delete_ref')\n"
            "elif args[:1] == ['api'] and '/branches?' in api_path:\n"
            "    data = json.loads(outcomes_path.read_text(encoding='utf-8'))\n"
            "    for page in data.get('branches_pages', []):\n"
            "        print(json.dumps(page))\n"
            "elif args[:1] == ['api'] and '/branches/' in api_path:\n"
            "    branch_enc = api_path.split('/branches/', 1)[1]\n"
            "    branch_dec = urllib.parse.unquote(branch_enc)\n"
            "    data = json.loads(outcomes_path.read_text(encoding='utf-8'))\n"
            "    info_map = data.get('branch_info_by_name', {})\n"
            "    entry = info_map.get(branch_enc, info_map.get(branch_dec))\n"
            "    if isinstance(entry, list) and len(entry) == 2:\n"
            "        rc, msg = entry\n"
            "        if msg:\n"
            "            (sys.stderr if rc else sys.stdout).write(msg + '\\n')\n"
            "        if rc:\n"
            "            sys.exit(rc)\n"
            "    elif isinstance(entry, dict):\n"
            "        print(json.dumps(entry))\n"
            "    else:\n"
            "        print(json.dumps({'name': branch_dec, 'protected': False}))\n"
            "elif args[:1] == ['api'] and re.fullmatch(r'repos/[^/]+/[^/]+', api_path):\n"
            "    data = json.loads(outcomes_path.read_text(encoding='utf-8'))\n"
            "    print(data.get('default_branch', 'main'))\n"
            "elif args[:2] == ['api', 'user']:\n"
            f"    print({token_owner!r})\n"
            "elif args[:1] == ['api'] and '/check-runs' in api_path:\n"
            "    pop_outcome('api_checks')\n"
            "    data = json.loads(outcomes_path.read_text(encoding='utf-8'))\n"
            "    sha = api_path.split('/commits/', 1)[1].split('/check-runs', 1)[0]\n"
            "    val = data.get('check_runs_by_sha', {}).get(sha, 1)\n"
            "    if isinstance(val, list):\n"
            "        for page_count in val:\n"
            "            print(str(page_count))\n"
            "    else:\n"
            "        print(str(val))\n"
            "elif args[:2] == ['pr', 'merge']:\n"
            "    pr_id = args[2] if len(args) > 2 else ''\n"
            "    data = json.loads(outcomes_path.read_text(encoding='utf-8'))\n"
            "    if pr_id in data.get('pr_merge_by_pr', {}):\n"
            "        pop_outcome('pr_merge_by_pr', pr_id)\n"
            "    else:\n"
            "        pop_outcome('pr_merge')\n"
            "elif args[:2] == ['workflow', 'run']:\n"
            "    pop_outcome('workflow_run')\n",
            encoding="utf-8",
        )
        os.chmod(stub_gh, stat.S_IRWXU)
        if now_epoch is not None:
            stub_date = root / "date"
            stub_date.write_text(
                "#!/usr/bin/env python3\n"
                "import sys\n"
                "if sys.argv[1:] == ['-u', '+%s']:\n"
                f"    print({now_epoch})\n"
                "else:\n"
                "    raise SystemExit(f'unexpected date args: {sys.argv[1:]}')\n",
                encoding="utf-8",
            )
            os.chmod(stub_date, stat.S_IRWXU)
        env = {
            **os.environ,
            "PATH": f"{root}{os.pathsep}{os.environ.get('PATH', '')}",
            "AUTOMERGE_TOKEN": automerge_token,
            "GITHUB_FALLBACK_TOKEN": fallback_token,
            "AUTOMERGE_RETRY_DELAY_SECONDS": "0",
            "REPO": "baros4294/bistre",
            "EVENT_NAME": event_name,
            "INPUT_PR": input_pr,
            "RUN_SHA": "",
            "RUN_BRANCH": "",
        }
        if max_passes is not None:
            env["AUTOMERGE_MAX_PASSES"] = str(max_passes)
        if sweep_max_branches is not None:
            env["AUTOMERGE_SWEEP_MAX_BRANCHES"] = str(sweep_max_branches)
        proc = subprocess.run(["bash", "-c", script], env=env, check=check, capture_output=True, text=True)
        calls = [json.loads(line) for line in log_path.read_text(encoding="utf-8").splitlines()]
        return proc, calls


class AutomergeWorkflowTests(unittest.TestCase):
    def test_automerge_concurrency_serializes_main_merges(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        concurrency = _extract_yaml_block(workflow_text, "concurrency")
        self.assertEqual(concurrency.get("group"), "automerge-main")
        self.assertEqual(concurrency.get("cancel-in-progress"), "false")
        self.assertIn("permissions: {}", workflow_text)
        self.assertNotIn("\u2014", workflow_text)

    def test_automerge_token_fallback_and_conditional_ci_dispatch(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        self.assertIn("AUTOMERGE_TOKEN: ${{ secrets.AUTOMERGE_TOKEN }}", workflow_text)
        self.assertIn("GITHUB_FALLBACK_TOKEN: ${{ github.token }}", workflow_text)
        self.assertNotIn("\u2014", workflow_text)

        script = _extract_automerge_run_script(workflow_text)
        self.assertLess(len(script.encode("utf-8")), 63 * 1024)

        _, custom_calls = _run_automerge_with_stub_gh(script, "ghp_custom_token", "ghs_fallback_token")
        self.assertTrue(all(c["gh_token"] == "ghp_custom_token" for c in custom_calls))
        self.assertTrue(all(c["automerge_token"] is None and c["fallback_token"] is None for c in custom_calls))
        custom_cmds = [c["args"] for c in custom_calls]
        self.assertIn(["pr", "merge", "42", "--repo", "baros4294/bistre", "--squash", "--delete-branch", "--match-head-commit", "abc1234"], custom_cmds)
        self.assertFalse(any(args[:2] == ["workflow", "run"] for args in custom_cmds))

        _, fallback_calls = _run_automerge_with_stub_gh(script, "", "ghs_fallback_token")
        self.assertTrue(all(c["gh_token"] == "ghs_fallback_token" for c in fallback_calls))
        fallback_cmds = [c["args"] for c in fallback_calls]
        self.assertIn(["pr", "merge", "42", "--repo", "baros4294/bistre", "--squash", "--delete-branch", "--match-head-commit", "abc1234"], fallback_cmds)
        self.assertIn(["workflow", "run", "ci.yml", "--repo", "baros4294/bistre", "--ref", "main"], fallback_cmds)

    def test_automerge_retries_transient_merge_errors_only(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)
        transient_err = "GraphQL: Base branch was modified. Review and try the merge again. (mergePullRequest)"

        ok_proc, ok_calls = _run_automerge_with_stub_gh(
            script, "ghp_custom_token", "ghs_fallback_token",
            merge_outcomes=[(1, transient_err), (0, "")],
        )
        self.assertEqual(ok_proc.returncode, 0)
        self.assertEqual(sum(1 for c in ok_calls if c["args"][:2] == ["pr", "merge"]), 2)

        exhausted_proc, exhausted_calls = _run_automerge_with_stub_gh(
            script, "ghp_custom_token", "ghs_fallback_token",
            merge_outcomes=[(1, transient_err), (1, transient_err), (1, transient_err)],
            check=False,
        )
        self.assertNotEqual(exhausted_proc.returncode, 0)
        self.assertEqual(sum(1 for c in exhausted_calls if c["args"][:2] == ["pr", "merge"]), 3)

        conflict_proc, conflict_calls = _run_automerge_with_stub_gh(
            script, "ghp_custom_token", "ghs_fallback_token",
            merge_outcomes=[(1, "GraphQL: Pull Request is not mergeable (mergePullRequest)")],
            check=False,
        )
        self.assertNotEqual(conflict_proc.returncode, 0)
        self.assertEqual(sum(1 for c in conflict_calls if c["args"][:2] == ["pr", "merge"]), 1)

    def test_automerge_retries_transient_http_5xx_across_gh_calls(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)
        bad_gateway = "gh: non-200 OK status code: 502 Bad Gateway"

        ok_proc, ok_calls = _run_automerge_with_stub_gh(
            script, "", "ghs_fallback_token",
            api_pull_outcomes=[(1, bad_gateway), (0, "")],
            api_checks_outcomes=[(1, bad_gateway), (0, "")],
            merge_outcomes=[(1, bad_gateway), (0, "")],
            workflow_run_outcomes=[(1, bad_gateway), (0, "")],
        )
        self.assertEqual(ok_proc.returncode, 0)
        self.assertEqual(sum(1 for c in ok_calls if c["args"][:1] == ["api"] and "/pulls/42" in c["args"][1]), 2)
        self.assertEqual(sum(1 for c in ok_calls if c["args"][:1] == ["api"] and any("/check-runs" in a for a in c["args"])), 2)
        self.assertEqual(sum(1 for c in ok_calls if c["args"][:2] == ["pr", "merge"]), 2)
        self.assertEqual(sum(1 for c in ok_calls if c["args"][:2] == ["workflow", "run"]), 2)

        exhausted_proc, exhausted_calls = _run_automerge_with_stub_gh(
            script, "ghp_custom_token", "ghs_fallback_token",
            api_pull_outcomes=[(1, bad_gateway), (1, bad_gateway), (1, bad_gateway)],
            check=False,
        )
        self.assertNotEqual(exhausted_proc.returncode, 0)
        self.assertEqual(sum(1 for c in exhausted_calls if c["args"][:1] == ["api"] and "/pulls/42" in c["args"][1]), 3)

    def test_automerge_retries_go_net_http_timeouts(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)
        io_timeout = 'Get "https://api.github.com/repos/baros4294/bistre/pulls/42": dial tcp 20.29.134.17:443: i/o timeout'
        tls_timeout = 'Get "https://api.github.com/repos/baros4294/bistre/commits/abc1234/check-runs": net/http: TLS handshake timeout'
        dns_err = 'Post "https://api.github.com/graphql": dial tcp: lookup api.github.com: temporary failure in name resolution'

        ok_proc, ok_calls = _run_automerge_with_stub_gh(
            script, "ghp_custom_token", "ghs_fallback_token",
            api_pull_outcomes=[(1, io_timeout), (0, "")],
            api_checks_outcomes=[(1, tls_timeout), (0, "")],
            merge_outcomes=[(1, dns_err), (0, "")],
        )
        self.assertEqual(ok_proc.returncode, 0, ok_proc.stderr)
        self.assertEqual(sum(1 for c in ok_calls if c["args"][:1] == ["api"] and "/pulls/42" in c["args"][1]), 2)
        self.assertEqual(sum(1 for c in ok_calls if c["args"][:1] == ["api"] and any("/check-runs" in a for a in c["args"])), 2)
        self.assertEqual(sum(1 for c in ok_calls if c["args"][:2] == ["pr", "merge"]), 2)

    def test_automerge_fails_fast_on_non_transient_http_4xx(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        not_found_proc, not_found_calls = _run_automerge_with_stub_gh(
            script, "ghp_custom_token", "ghs_fallback_token",
            api_pull_outcomes=[(1, "gh: Not Found (HTTP 404)")],
            check=False,
        )
        self.assertNotEqual(not_found_proc.returncode, 0)
        self.assertEqual(sum(1 for c in not_found_calls if c["args"][:1] == ["api"] and "/pulls/42" in c["args"][1]), 1)

        forbidden_proc, forbidden_calls = _run_automerge_with_stub_gh(
            script, "ghp_custom_token", "ghs_fallback_token",
            api_checks_outcomes=[(1, "gh: Resource not accessible by integration (HTTP 403)")],
            check=False,
        )
        self.assertNotEqual(forbidden_proc.returncode, 0)
        self.assertEqual(sum(1 for c in forbidden_calls if c["args"][:1] == ["api"] and any("/check-runs" in a for a in c["args"])), 1)

        unprocessable_proc, unprocessable_calls = _run_automerge_with_stub_gh(
            script, "ghp_custom_token", "ghs_fallback_token",
            merge_outcomes=[(1, "gh: Validation Failed (HTTP 422): Pull Request #502 is not mergeable")],
            check=False,
        )
        self.assertNotEqual(unprocessable_proc.returncode, 0)
        self.assertEqual(sum(1 for c in unprocessable_calls if c["args"][:2] == ["pr", "merge"]), 1)

    def test_automerge_accepts_sync_goldens_branch_and_rejects_unlisted(self) -> None:
        sync_workflow_text = (REPO_ROOT / ".github/workflows/sync-goldens.yml").read_text(encoding="utf-8")
        self.assertNotIn("\u2014", sync_workflow_text)
        match = re.search(r'^\s*SYNC_BRANCH="([^"]+)"\s*$', sync_workflow_text, re.MULTILINE)
        self.assertIsNotNone(match, "Missing SYNC_BRANCH assignment in sync-goldens.yml")
        assert match is not None
        branch_template = match.group(1)
        self.assertIn("${short_sha}", branch_template)
        sync_branch = branch_template.replace("${short_sha}", "a1b2c3d")

        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        accepted_proc, accepted_calls = _run_automerge_with_stub_gh(
            script, "ghp_custom_token", "ghs_fallback_token", head_ref=sync_branch
        )
        self.assertEqual(accepted_proc.returncode, 0)
        accepted_cmds = [c["args"] for c in accepted_calls]
        self.assertIn(
            ["pr", "merge", "42", "--repo", "baros4294/bistre", "--squash", "--delete-branch", "--match-head-commit", "abc1234"],
            accepted_cmds,
        )

        rejected_proc, rejected_calls = _run_automerge_with_stub_gh(
            script, "ghp_custom_token", "ghs_fallback_token", head_ref="feature/random"
        )
        self.assertEqual(rejected_proc.returncode, 0)
        self.assertIn("is not in automerge allowlist; skipping.", rejected_proc.stdout)
        self.assertFalse(any(c["args"][:2] == ["pr", "merge"] for c in rejected_calls))

    def test_automerge_drains_burst_fifo_across_pages_and_dispatches_ci_once(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        page1 = [
            _make_stub_pr(105, "dependabot/cargo/serde-1.0", "sha105", author="dependabot[bot]"),
            _make_stub_pr(102, "stitch/draft-pr", "sha102", draft=True),
            _make_stub_pr(101, "stitch/first-pr", "sha101"),
            _make_stub_pr(104, "stitch/fork-pr", "sha104", head_repo="other/bistre"),
        ]
        page2 = [
            _make_stub_pr(106, "feature/manual", "sha106"),
            _make_stub_pr(107, "stitch/pending-ci", "sha107"),
            _make_stub_pr(103, "chore/sync-goldens-a1b2c3d", "sha103"),
        ]
        proc, calls = _run_automerge_with_stub_gh(
            script,
            "",
            "ghs_fallback_token",
            input_pr="",
            event_name="workflow_run",
            pulls_passes=[[page1, page2], [[]]],
            check_runs_by_sha={"sha107": 0},
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        list_calls = [c["args"] for c in calls if c["args"][:1] == ["api"] and any("/pulls?" in a for a in c["args"])]
        self.assertEqual(len(list_calls), 2)
        self.assertTrue(all("--paginate" in args for args in list_calls))
        merged = [(c["args"][2], c["args"][-1]) for c in calls if c["args"][:2] == ["pr", "merge"]]
        self.assertEqual(merged, [("101", "sha101"), ("103", "sha103"), ("105", "sha105")])
        reviews = [c["args"][2] for c in calls if c["args"][:2] == ["pr", "review"]]
        self.assertEqual(reviews, ["105"])
        ci_dispatches = [c["args"] for c in calls if c["args"][:2] == ["workflow", "run"]]
        self.assertEqual(ci_dispatches, [["workflow", "run", "ci.yml", "--repo", "baros4294/bistre", "--ref", "main"]])

    def test_automerge_isolates_per_pr_conflict_and_merges_remaining(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        pr_conflict = _make_stub_pr(201, "stitch/conflicted", "sha201")
        pr_ok_1 = _make_stub_pr(202, "stitch/healthy-1", "sha202")
        pr_ok_2 = _make_stub_pr(203, "stitch/healthy-2", "sha203")

        proc, calls = _run_automerge_with_stub_gh(
            script,
            "",
            "ghs_fallback_token",
            input_pr="",
            event_name="workflow_run",
            pulls_passes=[[[pr_conflict, pr_ok_1, pr_ok_2]], [[pr_conflict]]],
            merge_outcomes_by_pr={
                "201": [(1, "GraphQL: Pull Request is not mergeable (mergePullRequest)")],
            },
            check=False,
        )
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("#201", proc.stderr)
        merge_prs = [c["args"][2] for c in calls if c["args"][:2] == ["pr", "merge"]]
        self.assertEqual(merge_prs, ["201", "202", "203"])
        ci_dispatches = [c["args"] for c in calls if c["args"][:2] == ["workflow", "run"]]
        self.assertEqual(len(ci_dispatches), 1)

    def test_automerge_trailing_requery_merges_newly_arrived_pr(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        pr1 = _make_stub_pr(301, "stitch/pass1", "sha301")
        pr2 = _make_stub_pr(302, "stitch/not-green-yet", "sha302")
        pr3 = _make_stub_pr(303, "stitch/arrived-pass2", "sha303")

        proc, calls = _run_automerge_with_stub_gh(
            script,
            "ghp_custom_token",
            "ghs_fallback_token",
            input_pr="",
            event_name="workflow_run",
            pulls_passes=[[[pr1, pr2]], [[pr3]], [[]]],
            check_runs_by_sha={"sha302": 0},
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        merge_prs = [c["args"][2] for c in calls if c["args"][:2] == ["pr", "merge"]]
        self.assertEqual(merge_prs, ["301", "303"])
        self.assertFalse(any(c["args"][:2] == ["workflow", "run"] for c in calls))

    def test_trigger_automerge_dispatches_queue_drain_without_pr_number(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        trigger_idx = ci_text.index("  trigger-automerge:")
        trigger_block = ci_text[trigger_idx:]
        self.assertIn('gh workflow run automerge.yml --repo "$REPO" --ref main', trigger_block)
        self.assertNotIn('-f "pr_number=', trigger_block)

        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)
        proc, calls = _run_automerge_with_stub_gh(
            script,
            "",
            "ghs_fallback_token",
            input_pr="",
            event_name="workflow_dispatch",
            pulls_passes=[[[]]],
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertFalse(any(c["args"][:2] == ["pr", "merge"] for c in calls))
        self.assertFalse(any(c["args"][:2] == ["workflow", "run"] for c in calls))

    def test_automerge_accepts_release_train_branch_for_bot_and_token_owner(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        bot_proc, bot_calls = _run_automerge_with_stub_gh(
            script,
            "",
            "ghs_fallback_token",
            head_ref="chore/release-train",
            author="github-actions[bot]",
        )
        self.assertEqual(bot_proc.returncode, 0)
        self.assertTrue(any(c["args"][:2] == ["pr", "merge"] for c in bot_calls))

        owner_proc, owner_calls = _run_automerge_with_stub_gh(
            script,
            "ghp_custom_token",
            "ghs_fallback_token",
            head_ref="chore/release-train",
            author="baros4294",
            token_owner="baros4294",
        )
        self.assertEqual(owner_proc.returncode, 0)
        self.assertTrue(any(c["args"][:2] == ["pr", "merge"] for c in owner_calls))

        stranger_proc, stranger_calls = _run_automerge_with_stub_gh(
            script,
            "ghp_custom_token",
            "ghs_fallback_token",
            head_ref="chore/release-train",
            author="untrusted-user",
            token_owner="baros4294",
        )
        self.assertEqual(stranger_proc.returncode, 0)
        self.assertIn("is not in automerge allowlist; skipping.", stranger_proc.stdout)
        self.assertFalse(any(c["args"][:2] == ["pr", "merge"] for c in stranger_calls))

    def test_automerge_has_no_expired_release_train_hold_shim(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        self.assertNotIn("1798412400", workflow_text)
        self.assertNotIn("2026-12-27T23:00:00Z", workflow_text)
        script = _extract_automerge_run_script(workflow_text)

        proc, calls = _run_automerge_with_stub_gh(
            script,
            "",
            "ghs_fallback_token",
            head_ref="chore/release-train",
            author="github-actions[bot]",
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertFalse(any(c["args"][:2] == ["pr", "close"] for c in calls))
        self.assertTrue(any(c["args"][:2] == ["pr", "merge"] for c in calls))

    def test_automerge_skips_dirty_pr_in_queue_mode_and_merges_clean_prs(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        pr_dirty = _make_stub_pr(401, "stitch/conflicting-pr", "sha401")
        pr_dirty_dep = _make_stub_pr(402, "dependabot/cargo/tokio-1.0", "sha402", author="dependabot[bot]")
        pr_clean = _make_stub_pr(403, "stitch/clean-pr", "sha403")

        proc, calls = _run_automerge_with_stub_gh(
            script,
            "ghp_custom_token",
            "ghs_fallback_token",
            input_pr="",
            event_name="workflow_run",
            pulls_passes=[[[pr_dirty, pr_dirty_dep, pr_clean]], [[pr_dirty, pr_dirty_dep]]],
            pull_details_by_pr={
                "401": [{"mergeable": False, "mergeable_state": "dirty"}],
                "402": [{"mergeable": False, "mergeable_state": "dirty"}],
                "403": [{"mergeable": True, "mergeable_state": "clean"}],
            },
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("PR #401 (stitch/conflicting-pr @ sha401) has merge conflicts", proc.stdout)
        self.assertIn("PR #402 (dependabot/cargo/tokio-1.0 @ sha402) has merge conflicts", proc.stdout)
        merge_prs = [c["args"][2] for c in calls if c["args"][:2] == ["pr", "merge"]]
        self.assertEqual(merge_prs, ["403"])
        review_prs = [c["args"][2] for c in calls if c["args"][:2] == ["pr", "review"]]
        self.assertEqual(review_prs, [])

    def test_automerge_polls_unknown_mergeability_before_merging_or_skipping(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        pr_becomes_clean = _make_stub_pr(501, "stitch/unknown-then-clean", "sha501")
        pr_becomes_dirty = _make_stub_pr(502, "stitch/unknown-then-dirty", "sha502")

        proc, calls = _run_automerge_with_stub_gh(
            script,
            "ghp_custom_token",
            "ghs_fallback_token",
            input_pr="",
            event_name="workflow_run",
            pulls_passes=[[[pr_becomes_clean, pr_becomes_dirty]], [[pr_becomes_dirty]]],
            pull_details_by_pr={
                "501": [
                    {"mergeable": None, "mergeable_state": "unknown"},
                    {"mergeable": None, "mergeable_state": "unknown"},
                    {"mergeable": True, "mergeable_state": "clean"},
                ],
                "502": [
                    {"mergeable": None, "mergeable_state": "unknown"},
                    {"mergeable": False, "mergeable_state": "dirty"},
                ],
            },
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        poll_501 = sum(1 for c in calls if c["args"][:1] == ["api"] and c["args"][1].endswith("/pulls/501"))
        poll_502 = sum(1 for c in calls if c["args"][:1] == ["api"] and c["args"][1].endswith("/pulls/502"))
        self.assertEqual(poll_501, 3)
        self.assertGreaterEqual(poll_502, 2)
        merge_prs = [c["args"][2] for c in calls if c["args"][:2] == ["pr", "merge"]]
        self.assertEqual(merge_prs, ["501"])
        self.assertIn("PR #502 (stitch/unknown-then-dirty @ sha502) has merge conflicts", proc.stdout)

    def test_automerge_filters_main_push_and_schedule_triggers(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        on_block = workflow_text.split("on:\n", 1)[1].split("\npermissions:", 1)[0]
        self.assertIn('branches-ignore: ["main"]', on_block)

        job_block = workflow_text.split("  automerge:\n", 1)[1].split("    runs-on:", 1)[0]
        self.assertIn("github.event_name == 'workflow_dispatch'", job_block)
        self.assertIn("github.event_name == 'workflow_run'", job_block)
        self.assertIn("github.event.workflow_run.conclusion == 'success'", job_block)
        self.assertIn("github.event.workflow_run.event == 'pull_request'", job_block)
        self.assertIn("github.event.workflow_run.head_branch != 'main'", job_block)

    def test_automerge_paginates_and_filters_ci_gate_check_runs(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        pr_page2_pass = _make_stub_pr(601, "stitch/paginated-pass", "sha601")
        pr_all_pages_zero = _make_stub_pr(602, "stitch/paginated-zero", "sha602")

        proc, calls = _run_automerge_with_stub_gh(
            script,
            "ghp_custom_token",
            "ghs_fallback_token",
            input_pr="",
            event_name="workflow_run",
            pulls_passes=[[[pr_page2_pass, pr_all_pages_zero]], [[pr_all_pages_zero]]],
            check_runs_by_sha={"sha601": [0, 1], "sha602": [0, 0]},
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        check_calls = [c["args"] for c in calls if c["args"][:1] == ["api"] and any("/check-runs" in a for a in c["args"])]
        self.assertGreaterEqual(len(check_calls), 2)
        for args in check_calls:
            self.assertIn("--paginate", args)
            api_path = next(a for a in args[1:] if not a.startswith("-"))
            self.assertIn("check_name=ci-gate&per_page=100", api_path)
        merge_prs = [c["args"][2] for c in calls if c["args"][:2] == ["pr", "merge"]]
        self.assertEqual(merge_prs, ["601"])
        self.assertIn("PR #602 (sha602) does not have a passing ci-gate check run; skipping.", proc.stdout)

    def test_automerge_skips_behind_and_blocked_prs_and_rechecks_dependabot(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        pr_behind = _make_stub_pr(701, "stitch/behind-pr", "sha701")
        pr_behind_dep = _make_stub_pr(702, "dependabot/cargo/behind-1.0", "sha702", author="dependabot[bot]")
        pr_blocked = _make_stub_pr(703, "stitch/blocked-pr", "sha703")
        pr_dep_unblocked = _make_stub_pr(704, "dependabot/cargo/unblocked-1.0", "sha704", author="dependabot[bot]")
        pr_dep_still_blocked = _make_stub_pr(705, "dependabot/cargo/still-blocked-1.0", "sha705", author="dependabot[bot]")

        proc, calls = _run_automerge_with_stub_gh(
            script,
            "ghp_custom_token",
            "ghs_fallback_token",
            input_pr="",
            event_name="workflow_run",
            pulls_passes=[
                [[pr_behind, pr_behind_dep, pr_blocked, pr_dep_unblocked, pr_dep_still_blocked]],
                [[pr_behind, pr_behind_dep, pr_blocked, pr_dep_still_blocked]],
            ],
            pull_details_by_pr={
                "701": [{"mergeable": True, "mergeable_state": "behind"}],
                "702": [{"mergeable": True, "mergeable_state": "behind"}],
                "703": [{"mergeable": True, "mergeable_state": "blocked"}],
                "704": [
                    {"mergeable": True, "mergeable_state": "blocked"},
                    {"mergeable": None, "mergeable_state": "unknown"},
                    {"mergeable": True, "mergeable_state": "clean"},
                ],
                "705": [
                    {"mergeable": True, "mergeable_state": "blocked"},
                    {"mergeable": True, "mergeable_state": "blocked"},
                ],
            },
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("PR #701 (stitch/behind-pr @ sha701) is behind base branch", proc.stdout)
        self.assertIn("PR #702 (dependabot/cargo/behind-1.0 @ sha702) is behind base branch", proc.stdout)
        self.assertIn("PR #703 (stitch/blocked-pr @ sha703) is blocked by branch protection", proc.stdout)
        self.assertIn("PR #705 (dependabot/cargo/still-blocked-1.0 @ sha705) is still blocked after approval", proc.stdout)
        merge_prs = [c["args"][2] for c in calls if c["args"][:2] == ["pr", "merge"]]
        self.assertEqual(merge_prs, ["704"])
        review_prs = [c["args"][2] for c in calls if c["args"][:2] == ["pr", "review"]]
        self.assertIn("704", review_prs)
        self.assertIn("705", review_prs)
        self.assertNotIn("701", review_prs)
        self.assertNotIn("702", review_prs)
        self.assertNotIn("703", review_prs)

    def test_automerge_deletes_merged_branch_via_git_refs_api_and_handles_404_422(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        # Special characters are URL-encoded per path segment and transient 502 retries succeed.
        proc_ok, calls_ok = _run_automerge_with_stub_gh(
            script,
            "ghp_custom_token",
            "ghs_fallback_token",
            head_ref="stitch/fix#123%20branch",
            delete_ref_outcomes=[(1, "gh: non-200 OK status code: 502 Bad Gateway"), (0, "")],
        )
        self.assertEqual(proc_ok.returncode, 0, proc_ok.stderr)
        delete_calls = [
            c["args"]
            for c in calls_ok
            if c["args"][:3] == ["api", "-X", "DELETE"]
        ]
        self.assertEqual(
            delete_calls,
            [
                ["api", "-X", "DELETE", "repos/baros4294/bistre/git/refs/heads/stitch/fix%23123%2520branch"],
                ["api", "-X", "DELETE", "repos/baros4294/bistre/git/refs/heads/stitch/fix%23123%2520branch"],
            ],
        )

        # HTTP 404 on branch lookup means --delete-branch already removed it; no DELETE call needed.
        proc_get_404, calls_get_404 = _run_automerge_with_stub_gh(
            script,
            "ghp_custom_token",
            "ghs_fallback_token",
            head_ref="stitch/already-gone-get",
            branch_info_by_name={"stitch/already-gone-get": (1, "gh: Branch not found (HTTP 404)")},
        )
        self.assertEqual(proc_get_404.returncode, 0, proc_get_404.stderr)
        self.assertIn("Branch 'stitch/already-gone-get' already deleted (PR #42).", proc_get_404.stdout)
        self.assertFalse(any(c["args"][:3] == ["api", "-X", "DELETE"] for c in calls_get_404))

        # HTTP 422 "Reference does not exist" and HTTP 404 on DELETE are treated as already deleted.
        for err_msg in (
            "gh: Reference does not exist (HTTP 422)",
            "gh: Not Found (HTTP 404)",
        ):
            proc_race, calls_race = _run_automerge_with_stub_gh(
                script,
                "ghp_custom_token",
                "ghs_fallback_token",
                head_ref="stitch/already-gone-delete",
                delete_ref_outcomes=[(1, err_msg)],
            )
            self.assertEqual(proc_race.returncode, 0, proc_race.stderr)
            self.assertIn("Branch 'stitch/already-gone-delete' already deleted (PR #42).", proc_race.stdout)
            self.assertEqual(
                sum(1 for c in calls_race if c["args"][:3] == ["api", "-X", "DELETE"]),
                1,
            )

    def test_automerge_refuses_to_delete_default_protected_and_fork_branches(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        # Protected branch is skipped after inspecting branch metadata.
        proc_prot, calls_prot = _run_automerge_with_stub_gh(
            script,
            "ghp_custom_token",
            "ghs_fallback_token",
            head_ref="stitch/protected-branch",
            branch_info_by_name={"stitch/protected-branch": {"name": "stitch/protected-branch", "protected": True}},
        )
        self.assertEqual(proc_prot.returncode, 0, proc_prot.stderr)
        self.assertIn("Skipping branch 'stitch/protected-branch' (PR #42): branch is protected.", proc_prot.stdout)
        self.assertFalse(any(c["args"][:3] == ["api", "-X", "DELETE"] for c in calls_prot))

        # Directly invoke delete_head_branch for main, custom default branch, fork, and protected branches.
        helper_prefix = script.split('echo "Starting automerge sweeper', 1)[0]
        guard_script = (
            helper_prefix
            + 'delete_head_branch "main" "$REPO" "guard-main"\n'
            + 'delete_head_branch "trunk" "$REPO" "guard-default"\n'
            + 'delete_head_branch "stitch/from-fork" "other/bistre" "guard-fork"\n'
            + 'delete_head_branch "stitch/known-protected" "$REPO" "guard-protected" "true"\n'
        )
        proc_guard, calls_guard = _run_automerge_with_stub_gh(
            guard_script,
            "ghp_custom_token",
            "ghs_fallback_token",
            default_branch="trunk",
        )
        self.assertEqual(proc_guard.returncode, 0, proc_guard.stderr)
        self.assertIn("Skipping branch 'main' (guard-main): refusing to delete default branch.", proc_guard.stdout)
        self.assertIn("Skipping branch 'trunk' (guard-default): refusing to delete default branch.", proc_guard.stdout)
        self.assertIn("Skipping branch 'stitch/from-fork' (guard-fork): head repo 'other/bistre' does not match 'baros4294/bistre'.", proc_guard.stdout)
        self.assertIn("Skipping branch 'stitch/known-protected' (guard-protected): branch is protected.", proc_guard.stdout)
        self.assertFalse(any(c["args"][:3] == ["api", "-X", "DELETE"] for c in calls_guard))

    def test_automerge_sweeps_stale_merged_branches_with_safety_guards_and_bound(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/automerge.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        def _make_pr_hist(
            ref: str,
            sha: str,
            *,
            state: str = "closed",
            merged_at: str | None = "2026-12-29T00:00:00Z",
            head_repo: str = "baros4294/bistre",
        ) -> dict[str, object]:
            return {
                "state": state,
                "merged_at": merged_at,
                "head": {"ref": ref, "sha": sha, "repo": {"full_name": head_repo}},
            }

        page1 = [
            {"name": "main", "protected": True, "commit": {"sha": "sha-main"}},
            {"name": "trunk", "protected": False, "commit": {"sha": "sha-trunk"}},
            {"name": "feature/manual", "protected": False, "commit": {"sha": "sha-manual"}},
            {"name": "stitch/protected-old", "protected": True, "commit": {"sha": "sha-prot"}},
            {"name": "stitch/has-open-pr", "protected": False, "commit": {"sha": "sha-open"}},
            {"name": "stitch/closed-unmerged", "protected": False, "commit": {"sha": "sha-closed"}},
        ]
        page2 = [
            {"name": "stitch/fork-only", "protected": False, "commit": {"sha": "sha-fork"}},
            {"name": "stitch/reused-new-commit", "protected": False, "commit": {"sha": "sha-new"}},
            {"name": "stitch/merged-stale", "protected": False, "commit": {"sha": "sha-merged-1"}},
            {"name": "chore/sync-goldens-a1b2c3d", "protected": False, "commit": {"sha": "sha-merged-2"}},
            {"name": "dependabot/cargo/serde-1.0", "protected": False, "commit": {"sha": "sha-merged-3"}},
        ]
        pulls_by_head = {
            "baros4294:stitch/has-open-pr": [
                _make_pr_hist("stitch/has-open-pr", "sha-open", state="open", merged_at=None),
                _make_pr_hist("stitch/has-open-pr", "sha-open"),
            ],
            "baros4294:stitch/closed-unmerged": [
                _make_pr_hist("stitch/closed-unmerged", "sha-closed", state="closed", merged_at=None),
            ],
            "baros4294:stitch/fork-only": [
                _make_pr_hist("stitch/fork-only", "sha-fork", head_repo="other/bistre"),
            ],
            "baros4294:stitch/reused-new-commit": [
                _make_pr_hist("stitch/reused-new-commit", "sha-old"),
            ],
            "baros4294:stitch/merged-stale": [
                _make_pr_hist("stitch/merged-stale", "sha-merged-1"),
            ],
            "baros4294:chore/sync-goldens-a1b2c3d": [
                _make_pr_hist("chore/sync-goldens-a1b2c3d", "sha-merged-2"),
            ],
            "baros4294:dependabot/cargo/serde-1.0": [
                _make_pr_hist("dependabot/cargo/serde-1.0", "sha-merged-3"),
            ],
        }

        proc, calls = _run_automerge_with_stub_gh(
            script,
            "ghp_custom_token",
            "ghs_fallback_token",
            input_pr="",
            event_name="workflow_dispatch",
            pulls_passes=[[[]]],
            default_branch="trunk",
            branches_pages=[page1, page2],
            pulls_by_head=pulls_by_head,
            delete_ref_outcomes_by_branch={
                "dependabot/cargo/serde-1.0": [(1, "gh: Reference does not exist (HTTP 422)")],
            },
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        deleted_refs = [
            c["args"][3].split("/git/refs/heads/", 1)[1]
            for c in calls
            if c["args"][:3] == ["api", "-X", "DELETE"]
        ]
        self.assertEqual(
            deleted_refs,
            [
                "chore/sync-goldens-a1b2c3d",
                "dependabot/cargo/serde-1.0",
                "stitch/merged-stale",
            ],
        )
        self.assertIn("Stale sweep: skipping protected branch 'stitch/protected-old'.", proc.stdout)
        self.assertIn("Stale sweep: skipping branch 'stitch/has-open-pr' (1 open PR(s)).", proc.stdout)
        self.assertIn("Branch 'dependabot/cargo/serde-1.0' already deleted (stale merged sweep).", proc.stdout)

        # Verify AUTOMERGE_SWEEP_MAX_BRANCHES bounds the number of inspected branches.
        proc_bounded, calls_bounded = _run_automerge_with_stub_gh(
            script,
            "ghp_custom_token",
            "ghs_fallback_token",
            input_pr="",
            event_name="workflow_dispatch",
            pulls_passes=[[[]]],
            branches_pages=[page2],
            pulls_by_head=pulls_by_head,
            sweep_max_branches=2,
        )
        self.assertEqual(proc_bounded.returncode, 0, proc_bounded.stderr)
        self.assertIn("Stale sweep: reached max inspected branches (2); stopping.", proc_bounded.stdout)
        bounded_deleted = [
            c["args"][3].split("/git/refs/heads/", 1)[1]
            for c in calls_bounded
            if c["args"][:3] == ["api", "-X", "DELETE"]
        ]
        self.assertEqual(bounded_deleted, ["chore/sync-goldens-a1b2c3d", "dependabot/cargo/serde-1.0"])

    def test_release_train_and_cyclonedx_sbom_workflows_enforce_invariants(self) -> None:
        release_text = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertIn("  sbom-cyclonedx:\n", release_text)
        sbom_job = release_text.split("  sbom-cyclonedx:\n", 1)[1].split("  prepare-ota-manifest:\n", 1)[0]
        self.assertIn("needs: [ci]", sbom_job)
        self.assertIn("contents: read", sbom_job)
        self.assertIn("id-token: write", sbom_job)
        self.assertIn("attestations: write", sbom_job)
        self.assertNotIn("${{ secrets.", sbom_job)
        self.assertIn("bistre-ffi:bistre-sbom-default:engine-ipc:20", sbom_job)
        self.assertIn("bistre-ffi:bistre-sbom-android:engine-android:50", sbom_job)
        self.assertIn("bistre-daemon:bistre-sbom-default:daemon:50", sbom_job)
        self.assertIn("sha256sums-sbom.txt", sbom_job)
        self.assertIn("actions/attest-build-provenance@", sbom_job)
        self.assertIn("name: bistre-sbom", sbom_job)

        prepare_ota_job = release_text.split("  prepare-ota-manifest:\n", 1)[1].split("  publish-release:\n", 1)[0]
        self.assertIn("sbom-cyclonedx", prepare_ota_job)

        train_text = (REPO_ROOT / ".github/workflows/release-train.yml").read_text(encoding="utf-8")
        self.assertNotIn("\u2014", train_text)
        self.assertIn("permissions: {}", train_text)
        train_on_block = train_text.split("on:\n", 1)[1].split("\npermissions:", 1)[0]
        self.assertIn("workflow_dispatch:", train_on_block)
        self.assertNotIn("schedule:", train_text)
        self.assertNotIn("cron:", train_text)
        self.assertNotIn("push:", train_on_block)
        self.assertNotIn("pull_request:", train_on_block)
        release_tag_text = (REPO_ROOT / ".github/workflows/release-tag.yml").read_text(encoding="utf-8")
        for workflow_text in (release_text, release_tag_text):
            self.assertNotIn("schedule:", workflow_text)
            self.assertNotIn("cron:", workflow_text)
        self.assertNotIn("workflow_run", train_text)
        self.assertNotIn("WORKFLOW_RUN_SHA", train_text)
        self.assertIn('RELEASE_BRANCH="chore/release-train"', train_text)
        self.assertIn("bistre-tool release-prepare", train_text)
        self.assertIn(
            "git add -- Cargo.toml Cargo.lock apps/bistre_app/pubspec.yaml packaging/windows/bistre.iss packaging/linux/dev.bistre.bistre_app.metainfo.xml README.md CHANGELOG.md",
            train_text,
        )
        self.assertIn("packaging/linux/dev.bistre.bistre_app.metainfo.xml", train_text)
        self.assertIn("README.md", train_text)
        self.assertIn("AUTOMERGE_TOKEN: ${{ secrets.AUTOMERGE_TOKEN }}", train_text)
        self.assertIn("gh_retry pr list", train_text)
        self.assertIn("gh_retry pr create", train_text)
        self.assertIn("gh_retry pr edit", train_text)
        self.assertIn("gh_retry workflow run ci.yml", train_text)
        self.assertIn("i/o timeout", train_text)
        self.assertIn("tls handshake timeout", train_text)
        self.assertIn("temporary failure in name resolution", train_text)

    def test_release_train_forwards_bump_and_version_inputs_without_hold_shim(self) -> None:
        train_text = (REPO_ROOT / ".github/workflows/release-train.yml").read_text(encoding="utf-8")
        self.assertNotIn("\u2014", train_text)
        self.assertNotIn("1798412400", train_text)
        self.assertNotIn("steps.hold", train_text)
        self.assertIn("INPUT_BUMP: ${{ inputs.bump }}", train_text)
        self.assertIn("INPUT_VERSION: ${{ inputs.version }}", train_text)
        self.assertIn(
            'dry_json="$(./target/release/bistre-tool release-prepare --dry-run --json "${prepare_args[@]}")"',
            train_text,
        )
        self.assertIn(
            './target/release/bistre-tool release-prepare --json "${prepare_args[@]}" >/dev/null',
            train_text,
        )

        eval_step = train_text.split("- name: Evaluate commits and open or update release train PR\n", 1)[1]
        eval_script = _extract_automerge_run_script(eval_step)

        cases = (
            ("auto", "", ["release-prepare", "--dry-run", "--json"], 0),
            ("major", "", ["release-prepare", "--dry-run", "--json", "--bump", "major"], 0),
            ("auto", "3.0.0", ["release-prepare", "--dry-run", "--json", "--version", "3.0.0"], 0),
            ("major", "3.0.0", [], 1),
        )
        for input_bump, input_version, expected_args, expected_rc in cases:
            with tempfile.TemporaryDirectory() as td:
                root = pathlib.Path(td)
                bin_dir = root / "target" / "release"
                bin_dir.mkdir(parents=True)
                log_path = root / "bistre_tool_calls.jsonl"
                stub_tool = bin_dir / "bistre-tool"
                stub_tool.write_text(
                    "#!/usr/bin/env python3\n"
                    "import json, pathlib, sys\n"
                    f"log = pathlib.Path({str(log_path)!r})\n"
                    "with log.open('a', encoding='utf-8') as f:\n"
                    "    f.write(json.dumps(sys.argv[1:]) + '\\n')\n"
                    "print(json.dumps({\n"
                    "    'needs_release': True,\n"
                    "    'base_tag': 'v2.8.0',\n"
                    "    'current_semver': '2.8.0',\n"
                    "    'next_semver': '3.0.0',\n"
                    "    'bump': 'major',\n"
                    "    'total_commits': 5,\n"
                    "    'user_facing_commits': 2,\n"
                    "}))\n",
                    encoding="utf-8",
                )
                os.chmod(stub_tool, stat.S_IRWXU)
                env = {
                    **os.environ,
                    "AUTOMERGE_TOKEN": "",
                    "GITHUB_FALLBACK_TOKEN": "ghs_test",
                    "REPO": "baros4294/bistre",
                    "EVENT_NAME": "workflow_dispatch",
                    "INPUT_DRY_RUN": "true",
                    "INPUT_MIN_COMMITS": "1",
                    "INPUT_BUMP": input_bump,
                    "INPUT_VERSION": input_version,
                }
                proc = subprocess.run(
                    ["bash", "-c", eval_script],
                    cwd=root,
                    env=env,
                    check=False,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(
                    proc.returncode,
                    expected_rc,
                    f"bump={input_bump!r}, version={input_version!r}: {proc.stderr}",
                )
                if expected_rc == 0:
                    calls = [json.loads(line) for line in log_path.read_text(encoding="utf-8").splitlines()]
                    self.assertEqual(calls, [expected_args])
                else:
                    self.assertFalse(log_path.exists())


def _run_release_tag_with_stub_gh(
    script: str,
    *,
    main_sha: str = "a" * 40,
    tested_sha: str = "a" * 40,
    event_name: str = "workflow_run",
    cargo_version: str = "2.9.0",
    commits_outcomes: list[tuple[int, str]] | None = None,
    ci_runs_outcomes: list[tuple[int, str]] | None = None,
    cargo_outcomes: list[tuple[int, str]] | None = None,
    tag_get_outcomes: list[tuple[int, str]] | None = None,
    tag_create_outcomes: list[tuple[int, str]] | None = None,
    workflow_run_outcomes: list[tuple[int, str]] | None = None,
    check: bool = True,
) -> tuple[subprocess.CompletedProcess[str], list[dict[str, object]]]:
    import base64

    cargo_b64 = base64.b64encode(f'[workspace.package]\nversion = "{cargo_version}"\n'.encode("utf-8")).decode("ascii")
    with tempfile.TemporaryDirectory() as td:
        root = pathlib.Path(td)
        log_path = root / "gh_calls.jsonl"
        outcomes_path = root / "gh_outcomes.json"
        outcomes_path.write_text(
            json.dumps({
                "commits": commits_outcomes or [],
                "ci_runs": ci_runs_outcomes or [],
                "cargo": cargo_outcomes or [],
                "tag_get": tag_get_outcomes or [],
                "tag_create": tag_create_outcomes or [],
                "workflow_run": workflow_run_outcomes or [],
            }),
            encoding="utf-8",
        )
        stub_gh = root / "gh"
        stub_gh.write_text(
            "#!/usr/bin/env python3\n"
            "import json, pathlib, sys\n"
            f"log = pathlib.Path({str(log_path)!r})\n"
            f"outcomes_path = pathlib.Path({str(outcomes_path)!r})\n"
            "args = sys.argv[1:]\n"
            "with log.open('a', encoding='utf-8') as f:\n"
            "    f.write(json.dumps({'args': args}) + '\\n')\n"
            "def pop_outcome(key):\n"
            "    data = json.loads(outcomes_path.read_text(encoding='utf-8'))\n"
            "    queue = data.get(key, [])\n"
            "    if not queue:\n"
            "        return\n"
            "    rc, msg = queue.pop(0)\n"
            "    data[key] = queue\n"
            "    outcomes_path.write_text(json.dumps(data), encoding='utf-8')\n"
            "    if msg:\n"
            "        (sys.stderr if rc else sys.stdout).write(msg + '\\n')\n"
            "    if rc:\n"
            "        sys.exit(rc)\n"
            "api_path = next((a for a in args[1:] if not a.startswith('-')), '') if args[:1] == ['api'] else ''\n"
            "if args[:1] == ['api'] and api_path.endswith('/commits/main'):\n"
            "    pop_outcome('commits')\n"
            f"    print({main_sha!r})\n"
            "elif args[:1] == ['api'] and '/actions/workflows/ci.yml/runs' in api_path:\n"
            "    pop_outcome('ci_runs')\n"
            "    print(json.dumps({'workflow_runs': [{'event': 'push', 'status': 'completed', 'conclusion': 'success'}]}))\n"
            "elif args[:1] == ['api'] and '/contents/Cargo.toml' in api_path:\n"
            "    pop_outcome('cargo')\n"
            f"    print({cargo_b64!r})\n"
            "elif args[:1] == ['api'] and '/git/ref/tags/' in api_path:\n"
            "    pop_outcome('tag_get')\n"
            "elif args[:1] == ['api'] and api_path.endswith('/git/refs'):\n"
            "    pop_outcome('tag_create')\n"
            "elif args[:2] == ['workflow', 'run']:\n"
            "    pop_outcome('workflow_run')\n",
            encoding="utf-8",
        )
        os.chmod(stub_gh, stat.S_IRWXU)
        env = {
            **os.environ,
            "PATH": f"{root}{os.pathsep}{os.environ.get('PATH', '')}",
            "GH_TOKEN": "ghs_test_token",
            "REPO": "baros4294/bistre",
            "EVENT_NAME": event_name,
            "WORKFLOW_RUN_SHA": tested_sha,
            "INPUT_TESTED_SHA": "",
            "RELEASE_TAG_RETRY_DELAY_SECONDS": "0",
            "RELEASE_TAG_CI_POLL_DELAY_SECONDS": "0",
            "RELEASE_TAG_DISPATCH_DELAY_SECONDS": "0",
        }
        proc = subprocess.run(["bash", "-c", script], env=env, check=check, capture_output=True, text=True)
        calls = [json.loads(line) for line in log_path.read_text(encoding="utf-8").splitlines()]
        return proc, calls


class ReleaseTagWorkflowTests(unittest.TestCase):
    def test_release_tag_preserves_zero_checkout_and_retries_go_io_timeout(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/release-tag.yml").read_text(encoding="utf-8")
        self.assertIn("permissions: {}", workflow_text)
        self.assertNotIn("actions/checkout", workflow_text)
        self.assertNotIn("\u2014", workflow_text)

        script = _extract_automerge_run_script(workflow_text)
        io_timeout = 'Get "https://api.github.com/repos/baros4294/bistre/commits/main": dial tcp 20.29.134.17:443: i/o timeout'
        tls_timeout = 'Get "https://api.github.com/repos/baros4294/bistre/contents/Cargo.toml": net/http: TLS handshake timeout'

        proc, calls = _run_release_tag_with_stub_gh(
            script,
            commits_outcomes=[(1, io_timeout), (0, "")],
            cargo_outcomes=[(1, tls_timeout), (0, "")],
            tag_get_outcomes=[(1, io_timeout), (1, "gh: Not Found (HTTP 404)")],
            tag_create_outcomes=[(1, io_timeout), (0, "")],
            workflow_run_outcomes=[(1, io_timeout), (0, "")],
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(sum(1 for c in calls if c["args"][:1] == ["api"] and c["args"][1].endswith("/commits/main")), 2)
        self.assertEqual(sum(1 for c in calls if c["args"][:1] == ["api"] and "/contents/Cargo.toml" in c["args"][1]), 2)
        self.assertEqual(sum(1 for c in calls if c["args"][:1] == ["api"] and "/git/ref/tags/v2.9.0" in c["args"][1]), 2)
        self.assertEqual(sum(1 for c in calls if c["args"][:1] == ["api"] and c["args"][1].endswith("/git/refs")), 2)
        self.assertEqual(sum(1 for c in calls if c["args"][:2] == ["workflow", "run"]), 2)

    def test_release_tag_distinguishes_200_404_and_fails_closed_on_non_404_lookup_error(self) -> None:
        workflow_text = (REPO_ROOT / ".github/workflows/release-tag.yml").read_text(encoding="utf-8")
        script = _extract_automerge_run_script(workflow_text)

        exists_proc, exists_calls = _run_release_tag_with_stub_gh(script, tag_get_outcomes=[(0, "")])
        self.assertEqual(exists_proc.returncode, 0, exists_proc.stderr)
        self.assertIn("v2.9.0 already exists", exists_proc.stdout)
        self.assertFalse(any(c["args"][:1] == ["api"] and c["args"][1].endswith("/git/refs") for c in exists_calls))

        io_timeout = 'Get "https://api.github.com/repos/baros4294/bistre/git/ref/tags/v2.9.0": dial tcp 20.29.134.17:443: i/o timeout'
        timeout_proc, timeout_calls = _run_release_tag_with_stub_gh(
            script,
            tag_get_outcomes=[(1, io_timeout), (1, io_timeout), (1, io_timeout)],
            check=False,
        )
        self.assertNotEqual(timeout_proc.returncode, 0)
        self.assertEqual(sum(1 for c in timeout_calls if c["args"][:1] == ["api"] and "/git/ref/tags/v2.9.0" in c["args"][1]), 3)
        self.assertFalse(any(c["args"][:1] == ["api"] and c["args"][1].endswith("/git/refs") for c in timeout_calls))
        self.assertFalse(any(c["args"][:2] == ["workflow", "run"] for c in timeout_calls))

        forbidden_proc, forbidden_calls = _run_release_tag_with_stub_gh(
            script,
            tag_get_outcomes=[(1, "gh: Resource not accessible by integration (HTTP 403)")],
            check=False,
        )
        self.assertNotEqual(forbidden_proc.returncode, 0)
        self.assertEqual(sum(1 for c in forbidden_calls if c["args"][:1] == ["api"] and "/git/ref/tags/v2.9.0" in c["args"][1]), 1)
        self.assertFalse(any(c["args"][:1] == ["api"] and c["args"][1].endswith("/git/refs") for c in forbidden_calls))
        self.assertFalse(any(c["args"][:2] == ["workflow", "run"] for c in forbidden_calls))


def _parse_ci_job_cache_saves(
    workflow_text: str,
) -> tuple[dict[str, set[str]], dict[str, set[str]]]:
    import re

    job_needs: dict[str, set[str]] = {}
    job_saves: dict[str, set[str]] = {}
    in_jobs = False
    current_job: str | None = None
    in_needs_list = False
    current_step_saves = False

    for line in workflow_text.splitlines():
        if line == "jobs:":
            in_jobs = True
            continue
        if not in_jobs:
            continue
        if line and not line.startswith(" "):
            break
        job_match = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line)
        if job_match:
            current_job = job_match.group(1)
            job_needs[current_job] = set()
            job_saves[current_job] = set()
            in_needs_list = False
            current_step_saves = False
            continue
        if current_job is None:
            continue
        if in_needs_list:
            item_match = re.match(r"^      -\s+([A-Za-z0-9_-]+)\s*$", line)
            if item_match:
                job_needs[current_job].add(item_match.group(1))
                continue
            if line.strip():
                in_needs_list = False
        needs_inline = re.match(r"^    needs:\s*\[([^\]]*)\]", line)
        if needs_inline:
            for item in needs_inline.group(1).split(","):
                name = item.strip().strip("'\"")
                if name:
                    job_needs[current_job].add(name)
            continue
        needs_single = re.match(r"^    needs:\s*([A-Za-z0-9_-]+)\s*$", line)
        if needs_single:
            job_needs[current_job].add(needs_single.group(1))
            continue
        if re.match(r"^    needs:\s*$", line):
            in_needs_list = True
            continue
        if re.match(r"^      -\s+", line):
            current_step_saves = False
        uses_match = re.match(r"^      (?:- )?\s*uses:\s*(\S+)", line)
        if uses_match:
            action = uses_match.group(1)
            current_step_saves = action.startswith("actions/cache/save@") or action.startswith(
                "actions/cache@"
            )
            continue
        if current_step_saves:
            key_match = re.match(r"^\s+key:\s*(.+?)\s*$", line)
            if key_match:
                cleaned = re.sub(r"\s+#.*$", "", key_match.group(1)).strip().strip("'\"")
                prefix = cleaned.split("${{", 1)[0].strip().lower()
                if prefix:
                    job_saves[current_job].add(prefix)
    return job_needs, job_saves


def _ancestors(job: str, job_needs: dict[str, set[str]]) -> set[str]:
    seen: set[str] = set()
    stack = list(job_needs.get(job, ()))
    while stack:
        dep = stack.pop()
        if dep not in seen:
            seen.add(dep)
            stack.extend(job_needs.get(dep, ()))
    return seen


class CiWorkflowCacheOwnershipTests(unittest.TestCase):
    def test_no_parallel_jobs_save_duplicate_actions_cache_prefix(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        job_needs, job_saves = _parse_ci_job_cache_saves(ci_text)
        prefix_writers: dict[str, list[str]] = {}
        for job, prefixes in job_saves.items():
            for prefix in prefixes:
                prefix_writers.setdefault(prefix, []).append(job)

        self.assertEqual(prefix_writers.get("bistre-tool-bin-v1-"), ["repo-guards"])
        self.assertEqual(prefix_writers.get("bistre-ffi-debug-v2-"), ["rust-test"])
        self.assertEqual(prefix_writers.get("mingw-debs-v1-"), ["rust-lint-windows-cross"])
        self.assertEqual(prefix_writers.get("mold-valgrind-debs-v1-"), ["rust-bench-stress"])

        for prefix, writers in prefix_writers.items():
            for idx, first in enumerate(writers):
                for second in writers[idx + 1 :]:
                    ordered = (
                        first in _ancestors(second, job_needs)
                        or second in _ancestors(first, job_needs)
                    )
                    self.assertTrue(
                        ordered,
                        f"Parallel jobs {first!r} and {second!r} both save actions/cache prefix {prefix!r}",
                    )


    def test_flutter_jobs_provision_libbistre_ffi_for_markdown_parser(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        expected_hash_inputs = default_linux_workspace_deps("bistre-ffi") | {
            "Cargo.toml",
            "Cargo.lock",
        }
        self.assertNotIn("crates/bistre-core/**", expected_hash_inputs)
        self.assertNotIn("crates/bistre-storage/**", expected_hash_inputs)
        self.assertNotIn("crates/bistre-daemon/**", expected_hash_inputs)

        plan_job = ci_text.split("  plan:\n", 1)[1].split("  repo-guards:\n", 1)[0]
        rust_test_job = ci_text.split("  rust-test:\n", 1)[1].split("  ffi-roundtrip:\n", 1)[0]
        build_ffi_job = ci_text.split("  build-ffi-debug:\n", 1)[1].split("  flutter-test:\n", 1)[0]
        flutter_test_job = ci_text.split("  flutter-test:\n", 1)[1].split("  flutter-goldens:\n", 1)[0]
        flutter_goldens_job = ci_text.split("  flutter-goldens:\n", 1)[1].split("  flutter-desktop:\n", 1)[0]
        ci_gate_job = ci_text.split("  ci-gate:\n", 1)[1].split("  prune-caches:\n", 1)[0]

        key_pattern = (
            r"key:\s*bistre-ffi-debug-v2-\$\{\{\s*runner\.os\s*\}\}-\$\{\{\s*env\.RUST_VERSION\s*\}\}-\$\{\{\s*hashFiles\(([^)]+)\)\s*\}\}"
        )

        # plan probes bistre-ffi-debug-v2 read-only when flutter is planned and exposes ffi_cache_hit.
        self.assertIn("ffi_cache_hit:", plan_job)
        self.assertIn("if: steps.plan.outputs.flutter == 'true'", plan_job)
        self.assertIn("lookup-only: true", plan_job)
        self.assertNotIn("actions/cache/save@", plan_job)

        # rust-test Linux shard 1 is the sole writer of bistre-ffi-debug-v2 on non-PR main runs.
        self.assertIn("lookup-only: true", rust_test_job)
        self.assertIn("needs.plan.outputs.pr_scoped_dispatch != 'true'", rust_test_job)
        self.assertIn("cargo build --locked -p bistre-ffi", rust_test_job)
        self.assertIn("actions/cache/save@", rust_test_job)
        self.assertIn(
            'CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_RUSTFLAGS: "-C link-arg=-fuse-ld=mold"',
            rust_test_job,
        )

        for job_name, job_text, expected_key_count in (
            ("plan", plan_job, 1),
            ("rust-test", rust_test_job, 2),
            ("flutter-test", flutter_test_job, 1),
            ("flutter-goldens", flutter_goldens_job, 1),
        ):
            self.assertIn(
                "path: target/debug/libbistre_ffi.so",
                job_text,
                f"{job_name} must reference target/debug/libbistre_ffi.so",
            )
            self.assertNotIn(
                "bistre-ffi-debug-v1-",
                job_text,
                f"{job_name} must retire broad bistre-ffi-debug-v1- cache key",
            )
            key_matches = re.findall(key_pattern, job_text)
            self.assertEqual(
                len(key_matches),
                expected_key_count,
                f"{job_name} must use bistre-ffi-debug-v2- in {expected_key_count} cache step(s)",
            )
            for raw_args in key_matches:
                parsed_args = set(re.findall(r"'([^']+)'", raw_args))
                self.assertNotIn("crates/**", parsed_args)
                self.assertEqual(
                    parsed_args,
                    expected_hash_inputs,
                    f"{job_name} bistre-ffi-debug-v2 hashFiles must match bistre-ffi default Linux workspace deps",
                )

        # build-ffi-debug compiles libbistre_ffi.so once on cache miss and uploads a 1-day artifact.
        self.assertIn("needs: [plan]", build_ffi_job)
        self.assertIn(
            "if: needs.plan.outputs.flutter == 'true' && needs.plan.outputs.ffi_cache_hit != 'true'",
            build_ffi_job,
        )
        self.assertIn("key: mold-debs-v1-${{ runner.os }}-ubuntu-24.04", build_ffi_job)
        self.assertIn("cache-shared-key: rust-fortress-v5-ubuntu-24.04", build_ffi_job)
        self.assertIn('cache-workspace-crates: "false"', build_ffi_job)
        self.assertIn('cache-save-if: "false"', build_ffi_job)
        self.assertIn(
            'CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_RUSTFLAGS: "-C link-arg=-fuse-ld=mold"',
            build_ffi_job,
        )
        self.assertIn("cargo build --locked -p bistre-ffi", build_ffi_job)
        self.assertIn("actions/upload-artifact@", build_ffi_job)
        self.assertIn("name: bistre-ffi-debug-linux", build_ffi_job)
        self.assertIn("path: target/debug/libbistre_ffi.so", build_ffi_job)
        self.assertIn("retention-days: 1", build_ffi_job)
        self.assertNotIn("actions/cache/save@", build_ffi_job)

        # flutter-test and flutter-goldens fan out from build-ffi-debug or restore cache with no Rust fallback.
        self.assertIn("needs: [plan, build-ffi-debug, repo-guards]", flutter_test_job)
        self.assertIn("name: bistre-tool-linux", flutter_test_job)
        self.assertIn("./target/release/bistre-tool generate-flutter-shards", flutter_test_job)
        self.assertIn("needs: [plan, build-ffi-debug]", flutter_goldens_job)
        for job_name, job_text in (
            ("flutter-test", flutter_test_job),
            ("flutter-goldens", flutter_goldens_job),
        ):
            self.assertIn("needs.build-ffi-debug.result == 'success'", job_text)
            self.assertIn("needs.build-ffi-debug.result == 'skipped'", job_text)
            self.assertIn("actions/download-artifact@", job_text)
            self.assertIn("name: bistre-ffi-debug-linux", job_text)
            self.assertNotIn(
                "./.github/actions/setup-rust",
                job_text,
                f"{job_name} must not install Rust toolchain fallback",
            )
            self.assertNotIn(
                "cargo build",
                job_text,
                f"{job_name} must not compile libbistre_ffi.so inline",
            )
            self.assertNotIn(
                "mold-debs-v1-",
                job_text,
                f"{job_name} must not install mold fallback",
            )
            self.assertNotIn(
                "rust-fortress-v5-ubuntu-24.04",
                job_text,
                f"{job_name} must not restore Rust cargo cache fallback",
            )

        self.assertIn('BISTRE_EXCLUDE_FFI: "1"', flutter_test_job)
        self.assertIn("--exclude-tags ffi", flutter_test_job)

        # ci-gate enforces and summarizes build-ffi-debug when planned.
        self.assertIn("- build-ffi-debug", ci_gate_job)
        self.assertIn(
            "PLAN_BUILD_FFI_DEBUG: ${{ needs.plan.outputs.flutter == 'true' && needs.plan.outputs.ffi_cache_hit != 'true' }}",
            ci_gate_job,
        )
        self.assertIn('optional build-ffi-debug "$PLAN_BUILD_FFI_DEBUG" "$RES_BUILD_FFI_DEBUG"', ci_gate_job)
        self.assertIn('("build-ffi-debug", os.environ.get("PLAN_BUILD_FFI_DEBUG") == "true"', ci_gate_job)

        ffi_roundtrip_job = ci_text.split("  ffi-roundtrip:\n", 1)[1].split("  build-ffi-debug:\n", 1)[0]
        self.assertIn("ffi_roundtrip_test.dart", ffi_roundtrip_job)

    def test_prune_caches_and_release_workflow_cache_hygiene(self) -> None:
        import prune_caches

        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        release_text = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        pruner_text = (SCRIPTS_DIR / "prune_caches.py").read_text(encoding="utf-8")

        prune_section = ci_text.split("  prune-caches:", 1)[1].split("  trigger-release-tag:", 1)[0]
        self.assertIn(".github/scripts", prune_section)
        self.assertIn(".github/workflows", prune_section)
        self.assertNotIn("flutter-desktop-v5-windows-2025", release_text)
        self.assertIn("rust-desktop-release-v3-windows-2025", release_text)
        self.assertIn("release-linux-glibc231-v3", release_text)
        self.assertIn("  prune-caches:\n", release_text)
        release_prune = release_text.split("  prune-caches:\n", 1)[1]
        self.assertIn("needs: [build-desktop-linux, build-desktop-windows, build-android]", release_prune)
        self.assertIn("if: always() && !cancelled()", release_prune)
        self.assertIn("actions: write", release_prune)
        self.assertIn("python3 .github/scripts/prune_caches.py", release_prune)
        prune_plan = prune_caches.plan_prune(
            [
                {
                    "id": 1,
                    "key": "flutter-linux-3.50.1-stable-x64-aaaa1111bbbb2222",
                    "ref": "refs/heads/main",
                    "size_in_bytes": 1_500_000_000,
                },
                {
                    "id": 2,
                    "key": "flutter-linux-3.50.1-stable-x64-aaaa1111bbbb2222",
                    "ref": "refs/heads/refs/tags/v2.8.0",
                    "size_in_bytes": 1_500_000_000,
                },
                {
                    "id": 3,
                    "key": "flutter-pub-linux-3.50.1-stable-x64-cccc3333dddd4444",
                    "ref": "refs/tags/v2.8.0",
                    "size_in_bytes": 90_000_000,
                },
            ]
        )
        self.assertEqual(prune_plan["delete_ids"], [2, 3])
        for text in (ci_text, release_text, pruner_text):
            self.assertNotIn("\u2014", text)

    def test_release_workflow_reuses_stage1_tools_without_downstream_cargo_builds(self) -> None:
        release_text = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertIn("  build-release-tools:\n", release_text)
        self.assertIn("name: release-tools-linux-x64", release_text)

        build_tools_job = release_text.split("  build-release-tools:\n", 1)[1].split(
            "  build-desktop-linux:\n", 1
        )[0]
        self.assertNotIn("actions/cache", build_tools_job)
        self.assertNotIn("Swatinem/rust-cache", build_tools_job)
        self.assertNotIn("cache-poisoning", build_tools_job)
        self.assertIn("cargo build --locked -p bistre-core --bin ota_manifest", build_tools_job)
        self.assertIn("cargo build --locked --release -p bistre-tool", build_tools_job)

        sign_android_job = release_text.split("  sign-android:\n", 1)[1].split(
            "  packaging-smoke-linux:\n", 1
        )[0]
        self.assertIn("build-release-tools", sign_android_job)
        self.assertIn("release-tools-linux-x64", sign_android_job)
        self.assertIn("bistre-tool verify-apk", sign_android_job)
        self.assertNotIn("install-rust.sh", sign_android_job)
        self.assertNotIn("flutter-action", sign_android_job)

        smoke_linux_job = release_text.split("  packaging-smoke-linux:\n", 1)[1].split(
            "  packaging-smoke-windows:\n", 1
        )[0]
        self.assertIn("needs: [build-desktop-linux]", smoke_linux_job)
        smoke_windows_job = release_text.split("  packaging-smoke-windows:\n", 1)[1].split(
            "  prepare-ota-manifest:\n", 1
        )[0]
        self.assertIn("needs: [build-desktop-windows]", smoke_windows_job)

        prepare_ota_job = release_text.split("  prepare-ota-manifest:\n", 1)[1].split("  publish-release:\n", 1)[0]
        self.assertIn("build-release-tools", prepare_ota_job)
        self.assertIn("release-tools-linux-x64", prepare_ota_job)
        self.assertIn("./release-tools/ota_manifest render-notes", prepare_ota_job)
        self.assertIn("./release-tools/ota_manifest build", prepare_ota_job)
        self.assertNotIn("install-rust.sh", prepare_ota_job)
        self.assertNotIn("cargo build", prepare_ota_job)

        publish_job = release_text.split("  publish-release:\n", 1)[1].split(
            "  prune-caches:\n", 1
        )[0]
        self.assertIn("build-release-tools", publish_job)
        self.assertIn("release-tools-linux-x64", publish_job)
        self.assertIn("./release-tools/ota_manifest verify-pre-sign", publish_job)
        self.assertIn("./release-tools/ota_manifest verify-post-sign", publish_job)
        self.assertNotIn("cargo build", publish_job)
        self.assertNotIn("actions/cache", publish_job)

    def test_release_workflow_omits_analyze_size_and_retries_gh_calls(self) -> None:
        release_text = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertNotIn("--analyze-size", release_text)
        self.assertIn(
            "flutter build linux --release --no-pub --obfuscate --split-debug-info=build/debug-info",
            release_text,
        )
        self.assertIn(
            "flutter build windows --release --no-pub --obfuscate --split-debug-info=build/debug-info",
            release_text,
        )
        self.assertIn(
            "flutter build apk --release --target-platform android-arm64 --obfuscate --split-debug-info=build/debug-info",
            release_text,
        )

        ci_job = release_text.split("  ci:\n", 1)[1].split("  build-release-tools:\n", 1)[0]
        self.assertNotIn("actions/checkout", ci_job)
        self.assertIn("actions: read", ci_job)
        self.assertIn("gh_retry()", ci_job)
        self.assertIn('passed="$(gh_retry run list', ci_job)
        raw_ci_gh = [
            line.strip()
            for line in ci_job.splitlines()
            if re.search(r'(?:^|\$\()\s*gh\s+(?:run|api|release)\b', line)
        ]
        self.assertEqual(raw_ci_gh, [], f"Unretried gh call in release.yml ci job: {raw_ci_gh}")

        publish_job = release_text.split("  publish-release:\n", 1)[1].split(
            "  prune-caches:\n", 1
        )[0]
        gh_lines = [
            line.strip()
            for line in publish_job.splitlines()
            if re.search(r'\bgh\s+(?:api|release)\b', line)
        ]
        self.assertEqual(len(gh_lines), 6, f"Expected 6 gh calls in publish-release, got: {gh_lines}")
        for line in gh_lines:
            self.assertIn(
                "bash .github/scripts/with-download-retry.sh gh ",
                line,
                f"Unretried gh invocation in publish-release: {line}",
            )

    def test_with_download_retry_keeps_stdout_clean_across_transient_retry(self) -> None:
        script_path = SCRIPTS_DIR / "with-download-retry.sh"
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = pathlib.Path(tmp)
            counter = tmp_dir / "attempts.txt"
            flaky = tmp_dir / "flaky.sh"
            flaky.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                f'count_file="{counter}"\n'
                'n=0\n'
                'if [ -f "$count_file" ]; then n="$(cat "$count_file")"; fi\n'
                'n=$((n + 1))\n'
                'printf "%s" "$n" > "$count_file"\n'
                'if [ "$n" -eq 1 ]; then\n'
                '  printf "partial-corrupt-stdout\\n"\n'
                '  printf "gh: Service Unavailable (HTTP 503)\\n" >&2\n'
                '  exit 1\n'
                'fi\n'
                'printf \'{"assets":[{"name":"bistre.tar.gz","size":42}]}\\n\'\n',
                encoding="utf-8",
            )
            flaky.chmod(0o755)
            env = {
                **os.environ,
                "WITH_DOWNLOAD_RETRY_BASE_DELAY_SECONDS": "0",
                "WITH_DOWNLOAD_RETRY_JITTER_SECONDS": "0",
            }
            proc = subprocess.run(
                ["bash", str(script_path), str(flaky)],
                capture_output=True,
                text=True,
                env=env,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(counter.read_text(encoding="utf-8"), "2")
            self.assertEqual(
                json.loads(proc.stdout),
                {"assets": [{"name": "bistre.tar.gz", "size": 42}]},
            )
            self.assertIn("partial-corrupt-stdout", proc.stderr)
            self.assertIn("HTTP 503", proc.stderr)

            non_transient = tmp_dir / "fail422.sh"
            non_transient.write_text(
                "#!/usr/bin/env bash\n"
                'printf "ignored-stdout\\n"\n'
                'printf "gh: Validation Failed (HTTP 422)\\n" >&2\n'
                "exit 1\n",
                encoding="utf-8",
            )
            non_transient.chmod(0o755)
            fail_proc = subprocess.run(
                ["bash", str(script_path), str(non_transient)],
                capture_output=True,
                text=True,
                env=env,
                check=False,
            )
            self.assertEqual(fail_proc.returncode, 1)
            self.assertEqual(fail_proc.stdout, "")
            self.assertIn("HTTP 422", fail_proc.stderr)

    def test_ci_workflow_optimizations_preserve_gates(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        self.assertNotIn("  rust-lint:\n", ci_text)
        self.assertNotIn("rust-lint-v3-", ci_text)

        rust_lint_linux_job = ci_text.split("  rust-lint-linux:\n", 1)[1].split("  rust-lint-windows-cross:\n", 1)[0]
        self.assertIn("if: needs.plan.outputs.rust_linux == 'true'", rust_lint_linux_job)
        self.assertIn("runs-on: ubuntu-24.04", rust_lint_linux_job)
        self.assertIn("components: rustfmt,clippy", rust_lint_linux_job)
        self.assertIn("cache-shared-key: rust-lint-linux-v1-ubuntu-24.04", rust_lint_linux_job)
        self.assertIn('cache-workspace-crates: "false"', rust_lint_linux_job)
        self.assertIn("install-tools: cargo-deny@0.22.0", rust_lint_linux_job)
        self.assertIn('run_par_gate "rust_fmt" "Rust Format"', rust_lint_linux_job)
        self.assertIn('run_par_gate "cargo_deny" "Cargo Deny"', rust_lint_linux_job)
        self.assertIn('run_par_gate "crate_bounds" "Crate Boundaries"', rust_lint_linux_job)
        self.assertIn('run_par_gate "ffi_iso" "FFI Isolation Gate"', rust_lint_linux_job)
        self.assertNotIn("fetch-pr-base", rust_lint_linux_job)
        self.assertIn('run_par_gate "clippy_ws" "Clippy (Workspace)"', rust_lint_linux_job)
        self.assertIn(
            'clippy_feature_args=(--features "bistre-core?/heavy-tests,bistre-storage?/heavy-tests")',
            rust_lint_linux_job,
        )
        self.assertIn(
            'cargo clippy --locked "${clippy_pkg_args[@]}" "${clippy_feature_args[@]}" --all-targets -- -D warnings',
            rust_lint_linux_job,
        )
        self.assertIn('run_par_gate "clippy_ffi" "Clippy (FFI In-Process)"', rust_lint_linux_job)
        self.assertNotIn("heavy_tests_check", rust_lint_linux_job)
        self.assertNotIn("cargo check --locked --tests", rust_lint_linux_job)
        self.assertIn("not impacted", rust_lint_linux_job)
        self.assertNotIn("mingw-debs", rust_lint_linux_job)
        self.assertNotIn("x86_64-pc-windows-gnu", rust_lint_linux_job)
        self.assertNotIn("x86_64-linux-android", rust_lint_linux_job)
        self.assertNotIn("android-sdk-v3", rust_lint_linux_job)

        rust_lint_win_cross_job = ci_text.split("  rust-lint-windows-cross:\n", 1)[1].split("  rust-lint-android:\n", 1)[0]
        self.assertNotIn("github.event_name == 'push'", rust_lint_win_cross_job)
        self.assertIn("github.event_name == 'schedule'", rust_lint_win_cross_job)
        self.assertIn("github.event_name == 'workflow_dispatch'", rust_lint_win_cross_job)
        self.assertIn("runs-on: ubuntu-24.04", rust_lint_win_cross_job)
        self.assertIn("components: clippy", rust_lint_win_cross_job)
        self.assertIn("target: x86_64-pc-windows-gnu", rust_lint_win_cross_job)
        self.assertIn("cache-shared-key: rust-lint-win-cross-v1-ubuntu-24.04", rust_lint_win_cross_job)
        self.assertIn('cache-workspace-crates: "false"', rust_lint_win_cross_job)
        self.assertIn("key: mingw-debs-v1-${{ runner.os }}-ubuntu-24.04", rust_lint_win_cross_job)
        self.assertIn("path: ~/.cache/bistre-mingw-debs", rust_lint_win_cross_job)
        self.assertIn('sudo dpkg -i "${mingw_dir}/"*.deb', rust_lint_win_cross_job)
        self.assertIn("WARM_WINDOWS_CROSS_CACHE:", rust_lint_win_cross_job)
        self.assertIn(
            "cargo check --locked --target x86_64-pc-windows-gnu --workspace --all-targets",
            rust_lint_win_cross_job,
        )
        self.assertIn(
            "cargo check --locked --target x86_64-pc-windows-gnu -p bistre-ffi --all-targets --features in-process-engine",
            rust_lint_win_cross_job,
        )
        self.assertIn("needs.plan.outputs.rust_windows != 'true'", rust_lint_win_cross_job)
        self.assertIn("gcc-mingw-w64-x86-64-win32", rust_lint_win_cross_job)
        self.assertIn(
            'cargo clippy --locked --target x86_64-pc-windows-gnu "${clippy_pkg_args[@]}" --all-targets -- -D warnings',
            rust_lint_win_cross_job,
        )
        self.assertIn('run_par_gate "clippy_win_ffi"', rust_lint_win_cross_job)

        rust_lint_android_job = ci_text.split("  rust-lint-android:\n", 1)[1].split("  rust-lint-windows:\n", 1)[0]
        self.assertIn("runs-on: ubuntu-24.04", rust_lint_android_job)
        self.assertIn("cache-shared-key: rust-lint-android-v1-ubuntu-24.04", rust_lint_android_job)
        self.assertIn('cache-workspace-crates: "false"', rust_lint_android_job)

        rust_lint_windows_job = ci_text.split("  rust-lint-windows:\n", 1)[1].split("  rust-test:\n", 1)[0]
        self.assertIn("if: needs.plan.outputs.rust_windows == 'true'", rust_lint_windows_job)
        self.assertIn("runs-on: windows-2025", rust_lint_windows_job)
        self.assertIn("components: clippy", rust_lint_windows_job)
        self.assertIn("cache-shared-key: rust-lint-windows-v1-windows-2025", rust_lint_windows_job)
        self.assertIn('cache-workspace-crates: "false"', rust_lint_windows_job)
        self.assertIn('run_par_gate "clippy_ws" "Clippy (Workspace)"', rust_lint_windows_job)
        self.assertIn('run_par_gate "clippy_ffi" "Clippy (FFI In-Process)"', rust_lint_windows_job)

        for job_label, job_text in (
            ("rust-lint-linux", rust_lint_linux_job),
            ("rust-lint-windows-cross", rust_lint_win_cross_job),
            ("rust-lint-android", rust_lint_android_job),
            ("rust-lint-windows", rust_lint_windows_job),
        ):
            save_if_line = next(
                line for line in job_text.splitlines() if "cache-save-if:" in line
            )
            self.assertIn("github.ref == 'refs/heads/main'", save_if_line, job_label)
            self.assertNotIn("pull_request", save_if_line, job_label)

        ci_gate_job = ci_text.split("  ci-gate:\n", 1)[1].split("  prune-caches:\n", 1)[0]
        plan_win_cross_line = next(
            line for line in ci_gate_job.splitlines() if "PLAN_RUST_LINT_WIN_CROSS:" in line
        )
        self.assertNotIn("github.event_name == 'push'", plan_win_cross_line)
        self.assertIn("github.event_name == 'schedule'", plan_win_cross_line)
        self.assertIn("github.event_name == 'workflow_dispatch'", plan_win_cross_line)
        for lint_job in (
            "rust-lint-linux",
            "rust-lint-windows-cross",
            "rust-lint-android",
            "rust-lint-windows",
        ):
            self.assertIn(f"- {lint_job}\n", ci_gate_job)
            self.assertIn(f"optional {lint_job} ", ci_gate_job)
            self.assertIn(f'("{lint_job}",', ci_gate_job)

        rust_test_job = ci_text.split("  rust-test:\n", 1)[1].split("  ffi-roundtrip:\n", 1)[0]
        self.assertIn("cache-shared-key: rust-fortress-v5-${{ matrix.os }}", rust_test_job)
        self.assertIn('cache-workspace-crates: "false"', rust_test_job)
        self.assertNotIn('cache-workspace-crates: "true"', rust_test_job)
        self.assertNotIn("Compile Heavy Tests", rust_test_job)
        self.assertNotIn("heavy_guard_pkgs", rust_test_job)
        self.assertNotIn("heavy_guard_feats", rust_test_job)
        self.assertNotIn("cargo test --locked --no-run", rust_test_job)
        self.assertIn('heavy_feature_args=(--features "bistre-core?/heavy-tests,bistre-storage?/heavy-tests")', rust_test_job)

        desktop_job = ci_text.split("  flutter-desktop:\n", 1)[1].split("  android-apk-verify:\n", 1)[0]
        self.assertIn("cache-shared-key: rust-desktop-release-v3-${{ matrix.os }}", desktop_job)
        self.assertIn("bistre-tool-win-bin-v1-", desktop_job)

        apk_job = ci_text.split("  android-apk-verify:\n", 1)[1].split("  android-emulator-perf:\n", 1)[0]
        self.assertIn("bistre-tool-bin-v1-", apk_job)
        self.assertIn("-x compileFlutterBuildDebug", apk_job)
        self.assertIn("-x copyFlutterAssetsDebug", apk_job)

        emu_job = ci_text.split("  android-emulator-perf:\n", 1)[1].split("  packaging-validate:\n", 1)[0]
        self.assertIn("run-android-emulator-perf.sh --boot-only", emu_job)
        self.assertIn("run-android-emulator-perf.sh \"${ci_dir}/app-x86_64-release.apk\"", emu_job)

    def test_gradlew_compile_flutter_debug_exclusion_also_excludes_copy_assets(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        joined_lines: list[str] = []
        buf = ""
        for raw_line in ci_text.splitlines():
            stripped = raw_line.strip()
            if stripped.endswith("\\"):
                buf += stripped[:-1] + " "
            else:
                joined_lines.append(buf + stripped)
                buf = ""
        if buf:
            joined_lines.append(buf)

        gradle_compile_exclusions = [
            line
            for line in joined_lines
            if "gradlew" in line and "-x compileFlutterBuildDebug" in line
        ]
        self.assertGreaterEqual(
            len(gradle_compile_exclusions),
            2,
            "Expected offline and online gradlew invocations with -x compileFlutterBuildDebug",
        )
        for cmd in gradle_compile_exclusions:
            self.assertIn(
                "-x copyFlutterAssetsDebug",
                cmd,
                f"gradlew excludes compileFlutterBuildDebug without copyFlutterAssetsDebug: {cmd}",
            )

    def test_workflow_job_names_never_embed_expressions(self) -> None:
        workflows_dir = REPO_ROOT / ".github/workflows"
        workflow_files = sorted(
            p for p in workflows_dir.iterdir() if p.suffix in {".yml", ".yaml"}
        )
        self.assertTrue(workflow_files, "Expected workflow files under .github/workflows/")

        checked_jobs = 0
        violations: list[str] = []
        expr_re = re.compile(r"\$\{\{([^}]*)\}\}")
        allowed_matrix_ref_re = re.compile(r"^matrix\.label$")

        for wf in workflow_files:
            in_jobs = False
            jobs: dict[str, dict[str, object]] = {}
            current_job: str | None = None
            collecting_name_block = False
            in_strategy = False
            in_matrix = False
            for lineno, raw in enumerate(wf.read_text(encoding="utf-8").splitlines(), start=1):
                stripped = raw.strip()
                if not stripped or stripped.startswith("#"):
                    continue
                indent = len(raw) - len(raw.lstrip(" "))
                if collecting_name_block:
                    if indent > 4:
                        job_info = jobs[current_job]  # type: ignore[index]
                        job_info["name_lines"].append((lineno, stripped))  # type: ignore[attr-defined]
                        continue
                    collecting_name_block = False
                if indent == 0:
                    in_jobs = stripped == "jobs:" or stripped.startswith("jobs: #")
                    current_job = None
                    in_strategy = False
                    in_matrix = False
                    continue
                if not in_jobs:
                    continue
                if indent == 2 and stripped.endswith(":"):
                    current_job = stripped[:-1]
                    in_strategy = False
                    in_matrix = False
                    jobs[current_job] = {
                        "name_lines": [],
                        "has_matrix": False,
                    }
                    continue
                if current_job is None:
                    continue
                job_info = jobs[current_job]
                if indent == 4:
                    in_strategy = stripped == "strategy:" or stripped.startswith("strategy: #")
                    in_matrix = False
                    if stripped.startswith("name:"):
                        checked_jobs += 1
                        val = stripped[len("name:") :].strip()
                        if val in {">", ">-", "|", "|-"}:
                            collecting_name_block = True
                        else:
                            job_info["name_lines"].append((lineno, val))  # type: ignore[attr-defined]
                elif in_strategy and indent == 6:
                    in_matrix = stripped == "matrix:" or stripped.startswith("matrix: #")
                    if in_matrix:
                        job_info["has_matrix"] = True

            for job_id, info in jobs.items():
                name_lines: list[tuple[int, str]] = info["name_lines"]  # type: ignore[assignment]
                has_matrix = bool(info["has_matrix"])
                has_matrix_label = False
                for lineno, text in name_lines:
                    if "${{" not in text:
                        continue
                    if not has_matrix:
                        violations.append(
                            f"{wf.name}:{lineno} ({job_id}): expression in non-matrix job name: {text}"
                        )
                        continue
                    exprs = expr_re.findall(text)
                    if not exprs:
                        violations.append(f"{wf.name}:{lineno} ({job_id}): malformed expression in job name: {text}")
                        continue
                    for expr in exprs:
                        if not allowed_matrix_ref_re.fullmatch(expr.strip()):
                            violations.append(
                                f"{wf.name}:{lineno} ({job_id}): matrix job name must interpolate matrix.label, got: {text}"
                            )
                        else:
                            has_matrix_label = True
                if has_matrix and not has_matrix_label:
                    violations.append(
                        f"{wf.name} ({job_id}): matrix job must interpolate ${{{{ matrix.label }}}} in name to avoid raw auto-appended suffixes"
                    )

        self.assertGreater(checked_jobs, 0, "Expected to inspect at least one workflow job name")
        self.assertEqual(
            violations,
            [],
            "Workflow job names must keep non-matrix names static and give matrix jobs clean matrix.label templates:\n"
            + "\n".join(violations),
        )

        plan_outputs = ci_planner.format_outputs(
            {
                "selected_jobs": [
                    "rust-linux",
                    "rust-windows",
                    "flutter-desktop-linux",
                    "flutter-desktop-windows",
                ],
                "rust_full_workspace": True,
            }
        )
        rust_test_matrix = json.loads(plan_outputs["rust_test_matrix"])
        self.assertEqual(
            [entry for entry in rust_test_matrix if entry["os"] == "ubuntu-24.04"],
            [{"os": "ubuntu-24.04", "shard": 1, "shards": 1, "label": "Linux"}],
        )
        self.assertEqual(
            [entry for entry in rust_test_matrix if entry["os"] == "windows-2025"],
            [
                {
                    "os": "windows-2025",
                    "shard": shard,
                    "shards": 4,
                    "label": f"Windows Shard {shard}/4",
                }
                for shard in (1, 2, 3, 4)
            ],
        )
        expected_os_entries = [
            {"os": "ubuntu-24.04", "label": "Linux"},
            {"os": "windows-2025", "label": "Windows"},
        ]
        self.assertEqual(json.loads(plan_outputs["rust_os_matrix"]), expected_os_entries)
        self.assertEqual(json.loads(plan_outputs["desktop_os_matrix"]), expected_os_entries)

    def test_publish_demo_assets_watches_demo_mp4_helper_modules(self) -> None:
        wf_text = (REPO_ROOT / ".github/workflows/publish-demo-assets.yml").read_text(encoding="utf-8")
        lines = wf_text.splitlines()
        paths_start = next(i for i, line in enumerate(lines) if line.strip() == "paths:") + 1
        watched_paths: list[str] = []
        for line in lines[paths_start:]:
            if not line.startswith("      - "):
                break
            watched_paths.append(line.strip().removeprefix("- ").strip().strip('"').strip("'"))
        self.assertIn("tools/assemble_demo_mp4.py", watched_paths)
        self.assertIn("tools/_demo_mp4_*.py", watched_paths)

    def test_ci_workflow_omits_analyze_size_and_enables_pub_cache(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        self.assertNotIn("--analyze-size", ci_text)
        self.assertIn(
            "flutter build linux --release --no-pub --obfuscate --split-debug-info=build/debug-info",
            ci_text,
        )
        self.assertIn(
            "flutter build windows --release --no-pub --obfuscate --split-debug-info=build/debug-info",
            ci_text,
        )
        self.assertIn(
            "flutter build apk --release --target-platform android-arm64 --obfuscate --split-debug-info=build/debug-info",
            ci_text,
        )

        ffi_job = ci_text.split("  ffi-roundtrip:\n", 1)[1].split("  build-ffi-debug:\n", 1)[0]
        desktop_job = ci_text.split("  flutter-desktop:\n", 1)[1].split("  android-apk-verify:\n", 1)[0]
        for job_name, job_block in (("ffi-roundtrip", ffi_job), ("flutter-desktop", desktop_job)):
            setup_block = job_block.split("uses: ./.github/actions/setup-flutter", 1)[1].split("\n      - ", 1)[0]
            self.assertRegex(
                setup_block,
                r"(?m)^\s+pub-cache:\s+true\s*$",
                f"{job_name} must set pub-cache: true unconditionally on setup-flutter",
            )
            self.assertNotIn(
                "runner.os == 'Linux'",
                setup_block,
                f"{job_name} must not conditionally disable pub-cache on Windows PRs",
            )

    def test_desktop_rust_builds_unify_target_and_warm_main_release_caches(self) -> None:
        import prune_caches

        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        release_text = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")

        desktop_job = ci_text.split("  flutter-desktop:\n", 1)[1].split("  android-apk-verify:\n", 1)[0]
        warm_job = ci_text.split("  warm-release-linux-cache:\n", 1)[1].split(
            "  rust-bench-stress:\n", 1
        )[0]
        ci_gate_job = ci_text.split("  ci-gate:\n", 1)[1].split("  prune-caches:\n", 1)[0]
        rel_linux_job = release_text.split("  build-desktop-linux:\n", 1)[1].split(
            "  build-desktop-windows:\n", 1
        )[0]
        rel_win_job = release_text.split("  build-desktop-windows:\n", 1)[1].split(
            "  build-android:\n", 1
        )[0]

        # Requirement 1: flutter-desktop saves rust-desktop-release-v3-* on main push, schedule, and non-PR dispatch.
        setup_rust_block = desktop_job.split("uses: ./.github/actions/setup-rust", 1)[1].split(
            "\n      - ", 1
        )[0]
        save_if_line = next(
            line for line in setup_rust_block.splitlines() if "cache-save-if:" in line
        )
        self.assertIn("github.ref == 'refs/heads/main'", save_if_line)
        self.assertIn("github.event_name == 'push'", save_if_line)
        self.assertIn("github.event_name == 'schedule'", save_if_line)
        self.assertIn("github.event_name == 'workflow_dispatch'", save_if_line)
        self.assertIn("needs.plan.outputs.pr_scoped_dispatch != 'true'", save_if_line)
        self.assertIn("steps.desktop-rust-bin-cache.outputs.cache-hit != 'true'", save_if_line)
        self.assertNotIn("pull_request", save_if_line)
        self.assertIn('cache-workspace-crates: "false"', setup_rust_block)

        # Requirements 2 & 3: no target-ffi or --profile release-ffi; sequential release-daemon builds in target/.
        for wf_label, wf_text in (("ci.yml", ci_text), ("release.yml", release_text)):
            self.assertNotIn("target-ffi", wf_text, f"{wf_label} must not use target-ffi")
            self.assertNotIn(
                "--profile release-ffi",
                wf_text,
                f"{wf_label} must use --profile release-daemon for bistre-ffi",
            )
        for job_label, job_block in (
            ("ci.yml flutter-desktop", desktop_job),
            ("ci.yml warm-release-linux-cache", warm_job),
            ("release.yml build-desktop-linux", rel_linux_job),
            ("release.yml build-desktop-windows", rel_win_job),
        ):
            self.assertIn("--profile release-daemon", job_block, job_label)
            self.assertIn("-p bistre-daemon", job_block, job_label)
            self.assertIn("-p bistre-ffi", job_block, job_label)
            self.assertLess(
                job_block.index("-p bistre-daemon"),
                job_block.index("-p bistre-ffi"),
                f"{job_label} must build bistre-daemon before bistre-ffi sequentially",
            )

        # Requirement 4: warm-release-linux-cache runs on refs/heads/main inside pinned ubuntu:20.04 container.
        pinned_image = "ubuntu:20.04@sha256:8feb4d8ca5354def3d8fce243717141ce31e2c428701f6682bd2fafe15388214"
        self.assertIn(f"container: {pinned_image}", warm_job)
        self.assertIn("github.ref == 'refs/heads/main'", warm_job)
        self.assertIn("shared-key: release-linux-glibc231-v3", warm_job)
        self.assertIn("cache-workspace-crates: false", warm_job)
        self.assertIn("steps.release-linux-rust-cache.outputs.cache-hit != 'true'", warm_job)
        self.assertNotIn("-Wl,-z,pack-relative-relocs", warm_job)
        self.assertIn("- warm-release-linux-cache\n", ci_gate_job)
        self.assertIn("optional warm-release-linux-cache ", ci_gate_job)

        # Requirement 5: bistre-tool-win-bin-v1- is protected in prune_caches.TOOL_PREFIXES.
        self.assertIn("bistre-tool-win-bin-v1-", prune_caches.TOOL_PREFIXES)
        self.assertTrue(
            prune_caches.is_protected_cache("bistre-tool-win-bin-v1-1.100.1-" + "a" * 64)
        )

        # Requirement 6: Windows Defender exclusions on windows-2025 desktop jobs.
        for job_label, job_block in (
            ("ci.yml flutter-desktop", desktop_job),
            ("release.yml build-desktop-windows", rel_win_job),
        ):
            self.assertIn("Add-MpPreference -ExclusionPath", job_block, job_label)
            self.assertIn("WORKSPACE_DIR: ${{ github.workspace }}", job_block, job_label)
            self.assertIn("CARGO_HOME", job_block, job_label)

        # Guardrail: release.yml Windows cache restore stays read-only.
        self.assertIn("save-if: false", rel_win_job)

    def test_workflow_naming(self) -> None:
        workflows_dir = REPO_ROOT / ".github/workflows"
        workflow_files = sorted(
            p for p in workflows_dir.iterdir() if p.suffix in {".yml", ".yaml"}
        )
        self.assertTrue(workflow_files, "Expected workflow files under .github/workflows/")

        compound_word_re = re.compile(r"(?:^|[^A-Za-z0-9_])and(?:[^A-Za-z0-9_]|$)", re.IGNORECASE)
        compound_id_re = re.compile(r"(?:^|-)and(?:-|$)", re.IGNORECASE)
        runner_slug_re = re.compile(
            r"\b(?:ubuntu-(?:latest|\d+\.\d+)|windows-(?:latest|\d{4})|macos-(?:latest|\d+))\b",
            re.IGNORECASE,
        )
        matrix_label_expr_re = re.compile(r"\$\{\{\s*matrix\.label\s*\}\}")
        checked_workflows = 0
        checked_jobs = 0
        checked_matrix_jobs = 0
        saw_ci_gate = False
        violations: list[str] = []

        def check_display_label(context: str, label: str) -> None:
            if "&" in label or compound_word_re.search(label) or "\u2014" in label:
                violations.append(f"{context}: compound or em-dash label: {label!r}")
            if runner_slug_re.search(label):
                violations.append(f"{context}: raw runner slug in label: {label!r}")
            if not label or not label[0].isupper():
                violations.append(f"{context}: label must start uppercase: {label!r}")

        for wf in workflow_files:
            top_name: str | None = None
            in_jobs = False
            current_job: str | None = None
            in_strategy = False
            in_matrix = False
            in_static_include = False
            jobs: dict[str, dict[str, object]] = {}

            for lineno, raw in enumerate(wf.read_text(encoding="utf-8").splitlines(), start=1):
                stripped = raw.strip()
                if not stripped or stripped.startswith("#"):
                    continue
                indent = len(raw) - len(raw.lstrip(" "))
                if indent == 0:
                    if stripped.startswith("name:"):
                        top_name = stripped[len("name:") :].strip().strip("\"'")
                        checked_workflows += 1
                        if wf.name == "ci.yml" and top_name != "CI":
                            violations.append(f"{wf.name}:{lineno}: top-level name must stay 'CI', got {top_name!r}")
                        check_display_label(f"{wf.name}:{lineno}", top_name)
                    in_jobs = stripped == "jobs:" or stripped.startswith("jobs: #")
                    current_job = None
                    in_strategy = False
                    in_matrix = False
                    in_static_include = False
                    continue
                if not in_jobs:
                    continue
                if indent == 2 and stripped.endswith(":"):
                    current_job = stripped[:-1]
                    in_strategy = False
                    in_matrix = False
                    in_static_include = False
                    jobs[current_job] = {
                        "name": None,
                        "name_lineno": lineno,
                        "has_matrix": False,
                        "has_static_include": False,
                        "static_entries": 0,
                        "static_labels": [],
                    }
                    if current_job != "ci-gate" and compound_id_re.search(current_job):
                        violations.append(f"{wf.name}:{lineno}: compound job ID: {current_job!r}")
                    continue
                if current_job is None:
                    continue
                job_info = jobs[current_job]
                if indent == 4:
                    in_strategy = stripped == "strategy:" or stripped.startswith("strategy: #")
                    in_matrix = False
                    in_static_include = False
                    if stripped.startswith("name:"):
                        job_name = stripped[len("name:") :].strip().strip("\"'")
                        checked_jobs += 1
                        job_info["name"] = job_name
                        job_info["name_lineno"] = lineno
                        if wf.name == "ci.yml" and current_job == "ci-gate":
                            saw_ci_gate = True
                            if job_name != "ci-gate":
                                violations.append(f"{wf.name}:{lineno}: ci-gate name must stay 'ci-gate', got {job_name!r}")
                            continue
                        check_display_label(f"{wf.name}:{lineno} ({current_job})", job_name)
                elif in_strategy and indent == 6:
                    in_matrix = stripped == "matrix:" or stripped.startswith("matrix: #")
                    in_static_include = False
                    if in_matrix:
                        job_info["has_matrix"] = True
                elif in_matrix and indent == 8:
                    in_static_include = stripped == "include:"
                    if in_static_include:
                        job_info["has_static_include"] = True
                elif in_static_include and indent >= 10:
                    if indent == 10 and stripped.startswith("- "):
                        job_info["static_entries"] = int(job_info["static_entries"]) + 1  # type: ignore[arg-type]
                        rest = stripped[2:].strip()
                        if rest.startswith("label:"):
                            label_val = rest[len("label:") :].strip().strip("\"'")
                            job_info["static_labels"].append((lineno, label_val))  # type: ignore[attr-defined]
                    elif stripped.startswith("label:"):
                        label_val = stripped[len("label:") :].strip().strip("\"'")
                        job_info["static_labels"].append((lineno, label_val))  # type: ignore[attr-defined]

            if top_name is None:
                violations.append(f"{wf.name}: missing top-level name:")

            for job_id, info in jobs.items():
                if not info["has_matrix"]:
                    continue
                checked_matrix_jobs += 1
                job_name = info["name"]
                lineno = int(info["name_lineno"])  # type: ignore[arg-type]
                if not isinstance(job_name, str) or not matrix_label_expr_re.search(job_name):
                    violations.append(
                        f"{wf.name}:{lineno} ({job_id}): matrix job name must interpolate ${{{{ matrix.label }}}}, got {job_name!r}"
                    )
                if info["has_static_include"]:
                    static_entries = int(info["static_entries"])  # type: ignore[arg-type]
                    static_labels: list[tuple[int, str]] = info["static_labels"]  # type: ignore[assignment]
                    if len(static_labels) != static_entries or static_entries == 0:
                        violations.append(
                            f"{wf.name} ({job_id}): every static matrix.include entry must define a label ({len(static_labels)}/{static_entries})"
                        )
                    for lbl_line, lbl in static_labels:
                        check_display_label(f"{wf.name}:{lbl_line} ({job_id} matrix.label)", lbl)

        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        fallback_matches = re.findall(
            r"(?:rust_os_matrix|rust_test_matrix|desktop_os_matrix)='?(\[[^\n']*\])'",
            ci_text,
        )
        self.assertGreaterEqual(len(fallback_matches), 5, "Expected ci.yml fallback matrices")
        for idx, raw_json in enumerate(fallback_matches):
            entries = json.loads(raw_json)
            for entry in entries:
                self.assertIsInstance(entry, dict, f"ci.yml fallback matrix #{idx} must contain objects")
                label = entry.get("label", "")
                check_display_label(f"ci.yml fallback matrix #{idx}", str(label))

        plan_outputs = ci_planner.format_outputs(
            {
                "selected_jobs": [
                    "rust-linux",
                    "rust-windows",
                    "flutter-desktop-linux",
                    "flutter-desktop-windows",
                ],
                "rust_full_workspace": True,
            }
        )
        for key in ("rust_test_matrix", "rust_os_matrix", "desktop_os_matrix"):
            entries = json.loads(plan_outputs[key])
            self.assertTrue(entries, f"Expected non-empty {key}")
            for entry in entries:
                self.assertIsInstance(entry, dict, f"{key} entries must be objects with label")
                check_display_label(f"ci_planner {key}", str(entry.get("label", "")))

        self.assertTrue(saw_ci_gate, "Expected ci-gate job in .github/workflows/ci.yml")
        self.assertGreater(checked_workflows, 0)
        self.assertGreater(checked_jobs, 0)
        self.assertGreaterEqual(checked_matrix_jobs, 5)
        self.assertEqual(violations, [], "\n".join(violations))


if __name__ == "__main__":
    unittest.main()
