#!/usr/bin/env python3
"""Evaluate and squash-merge eligible same-repo PRs and sweep stale merged branches."""

from __future__ import annotations

import json
import os
import pathlib
import re
import sys
import time
import urllib.parse

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import gh_api  # noqa: E402

MERGE_RE = re.compile(r"base branch was modified|try the merge again|mergeability|still being computed")
NOT_FOUND_RE = re.compile(r"http 404|not found")
REF_MISSING_RE = re.compile(r"http 404|not found|reference does not exist")

HOLD_LABELS = frozenset({"do-not-merge", "hold", "wip", "no-automerge"})
PERMANENT_BRANCHES = frozenset({"assets", "pr-assets"})
TRUSTED_ASSOCIATIONS = frozenset({"OWNER", "MEMBER", "COLLABORATOR"})
MERGEABLE_STATES = frozenset({"clean", "has_hooks"})
DECISIVE_REVIEWS = frozenset({"APPROVED", "CHANGES_REQUESTED", "DISMISSED"})


def main() -> None:
    custom_token = os.environ.pop("AUTOMERGE_TOKEN", "")
    fallback_token = os.environ.pop("GITHUB_FALLBACK_TOKEN", "")
    used_custom = bool(custom_token)
    gh_env = {**os.environ, "GH_TOKEN": custom_token if used_custom else fallback_token}
    repo = os.environ["REPO"]
    event_name = os.environ.get("EVENT_NAME", "unknown")
    input_pr = os.environ.get("INPUT_PR", "").strip()
    retry_delay = float(os.environ.get("AUTOMERGE_RETRY_DELAY_SECONDS", "5"))

    def is_transient_merge(args: list[str], err_lc: str) -> bool:
        return args[:2] == ["pr", "merge"] and bool(MERGE_RE.search(err_lc))

    def call_gh(args: list[str], *, check: bool = True) -> tuple[int, str, str]:
        return gh_api.gh_retry(
            args,
            check=check,
            retry_delay=retry_delay,
            env=gh_env,
            extra_transient_check=is_transient_merge,
            log_retries=True,
        )

    state: dict = {
        "default_branch": "",
        "branch_protected": {},
        "deleted": set(),
        "failed_sha": {},
        "failed_prs": [],
        "merged": 0,
        "pass_merged": 0,
    }

    def default_branch() -> str:
        if not state["default_branch"]:
            rc, out, _ = call_gh(["api", f"repos/{repo}", "--jq", '.default_branch // ""'], check=False)
            state["default_branch"] = out.strip() if rc == 0 and out.strip() else "main"
        return state["default_branch"]

    def check_branch_protected(branch: str) -> str:
        cached = state["branch_protected"].get(branch)
        if cached is not None:
            return cached
        rc, out, err = call_gh(["api", f"repos/{repo}/branches/{gh_api.encode_ref(branch)}"], check=False)
        if rc != 0:
            if NOT_FOUND_RE.search(f"{err}\n{out}".lower()):
                return "missing"
            sys.stderr.write(f"WARNING: branch lookup failed for '{branch}': {err or out}\n")
            return "error"
        try:
            protected = json.loads(out or "{}").get("protected")
        except json.JSONDecodeError:
            sys.stderr.write(f"WARNING: invalid branch metadata for '{branch}'\n")
            return "error"
        status = "unprotected" if protected is False else "protected"
        state["branch_protected"][branch] = status
        return status

    def find_hold_label(pr: dict) -> str:
        for lbl in pr.get("labels") or []:
            if isinstance(lbl, dict):
                name = str(lbl.get("name") or "").strip()
                if name.lower() in HOLD_LABELS:
                    return name
        return ""

    def delete_head_branch(branch: str, head_repo: str, ctx: str, known_protected: bool | None = None) -> bool:
        if not branch or head_repo != repo:
            print(f"Skipping branch '{branch}' ({ctx}): fork or empty.")
            return False
        if branch == default_branch() or branch in PERMANENT_BRANCHES:
            print(f"Skipping branch '{branch}' ({ctx}): refusing to delete permanent branch.")
            return False
        if known_protected is True:
            print(f"Skipping branch '{branch}' ({ctx}): branch is protected.")
            return False
        enc = gh_api.encode_ref(branch)
        if known_protected is None:
            status = check_branch_protected(branch)
            if status == "missing":
                print(f"Branch '{branch}' already deleted ({ctx}).")
                state["deleted"].add(branch)
                return True
            if status != "unprotected":
                if status == "protected":
                    print(f"Skipping branch '{branch}' ({ctx}): branch is protected.")
                return False
        rc, out, err = call_gh(["api", "-X", "DELETE", f"repos/{repo}/git/refs/heads/{enc}"], check=False)
        if rc == 0 or REF_MISSING_RE.search(f"{err}\n{out}".lower()):
            print(f"{'Deleted' if rc == 0 else 'Branch already deleted'} '{branch}' ({ctx}).")
            state["deleted"].add(branch)
            return True
        sys.stderr.write(f"WARNING: failed to delete '{branch}' ({ctx}): {err or out}\n")
        return False

    def poll_pr_detail(pr_num: int, head_sha: str, initial: dict | None) -> dict | None:
        detail = initial
        for attempt in range(4):
            if detail is None:
                rc, out, _ = call_gh(["api", f"repos/{repo}/pulls/{pr_num}"], check=False)
                if rc != 0:
                    state["failed_sha"][pr_num] = head_sha
                    state["failed_prs"].append(f"#{pr_num}")
                    return None
                detail = json.loads(out)
            m_state = str(detail.get("mergeable_state") or "")
            if m_state and m_state != "unknown":
                return detail
            if attempt == 3:
                return detail
            if m_state == "unknown":
                time.sleep(retry_delay)
            detail = None
        return None

    def has_changes_requested(pr_num: int, head_sha: str) -> bool | None:
        rc, out, _ = call_gh(
            ["api", "--paginate", f"repos/{repo}/pulls/{pr_num}/reviews?per_page=100"],
            check=False,
        )
        if rc != 0:
            state["failed_sha"][pr_num] = head_sha
            state["failed_prs"].append(f"#{pr_num}")
            return None
        latest: dict[str, str] = {}
        for rev in gh_api.parse_json_pages(out):
            if not isinstance(rev, dict):
                continue
            rev_state = str(rev.get("state") or "").upper()
            if rev_state not in DECISIVE_REVIEWS:
                continue
            reviewer = str((rev.get("user") or {}).get("login") or "").lower()
            if reviewer:
                latest[reviewer] = rev_state
        return any(st == "CHANGES_REQUESTED" for st in latest.values())

    def is_eligible(pr: dict, pr_num: int, head_sha: str, target_branch: str) -> tuple[bool, bool]:
        head = pr.get("head") or {}
        head_ref = head.get("ref") or ""
        head_repo = (head.get("repo") or {}).get("full_name") or ""
        base_ref = (pr.get("base") or {}).get("ref") or ""
        user = pr.get("user") or {}
        is_bot = str(user.get("type") or "") == "Bot"
        assoc = str(pr.get("author_association") or "").upper()
        if (
            not head_ref
            or head_ref == target_branch
            or head_ref in PERMANENT_BRANCHES
            or base_ref != target_branch
            or head_repo != repo
        ):
            return False, False
        if not (is_bot or assoc in TRUSTED_ASSOCIATIONS):
            return False, False
        status = check_branch_protected(head_ref)
        if status == "error":
            state["failed_sha"][pr_num] = head_sha
            state["failed_prs"].append(f"#{pr_num}")
            return False, False
        if status != "unprotected":
            return False, False
        return True, is_bot

    def pr_snapshot_matches(detail: dict, head_sha: str, target_branch: str) -> bool:
        head = detail.get("head") or {}
        return (
            detail.get("state") == "open"
            and not detail.get("draft")
            and (detail.get("base") or {}).get("ref") == target_branch
            and (head.get("repo") or {}).get("full_name") == repo
            and (head.get("sha") or "") == head_sha
            and not find_hold_label(detail)
        )

    def process_pr(pr: dict, target_branch: str) -> None:
        pr_num = int(pr["number"])
        head = pr.get("head") or {}
        head_ref = head.get("ref") or ""
        head_sha = head.get("sha") or ""
        head_repo = (head.get("repo") or {}).get("full_name") or ""
        user = pr.get("user") or {}
        author = user.get("login") or ""
        user_type = str(user.get("type") or "")
        if not head_sha or state["failed_sha"].get(pr_num) == head_sha:
            return
        if (
            pr.get("state") != "open"
            or pr.get("draft")
            or (pr.get("base") or {}).get("ref") != target_branch
            or head_repo != repo
        ):
            return
        hold = find_hold_label(pr)
        if hold:
            print(f"PR #{pr_num} ({head_ref}) has hold label '{hold}'; skipping.")
            return
        eligible, is_bot = is_eligible(pr, pr_num, head_sha, target_branch)
        if not eligible:
            print(
                f"PR #{pr_num} (branch '{head_ref}', author '{author}', type '{user_type}') not eligible; skipping."
            )
            return
        rc, out, _ = call_gh(
            ["api", "--paginate", f"repos/{repo}/commits/{head_sha}/check-runs?check_name=ci-gate&per_page=100"],
            check=False,
        )
        if rc != 0:
            state["failed_sha"][pr_num] = head_sha
            state["failed_prs"].append(f"#{pr_num}")
            return
        runs = [
            r
            for page in gh_api.parse_json_pages(out)
            for r in (page.get("check_runs", []) if isinstance(page, dict) else [])
        ]
        gate_runs = [
            r for r in runs if r.get("name") == "ci-gate" and (r.get("app") or {}).get("id") == 15368
        ]
        latest_gate = max(gate_runs, key=lambda r: int(r.get("id") or 0), default=None)
        if not latest_gate or latest_gate.get("status") != "completed" or latest_gate.get("conclusion") != "success":
            print(f"PR #{pr_num} ({head_sha}) lacks latest passing GitHub Actions ci-gate; skipping.")
            return
        blocked_by_review = has_changes_requested(pr_num, head_sha)
        if blocked_by_review is None:
            return
        if blocked_by_review:
            print(f"PR #{pr_num} ({head_ref}) has CHANGES_REQUESTED review; skipping.")
            return
        detail = poll_pr_detail(pr_num, head_sha, pr if "mergeable_state" in pr else None)
        if detail is None:
            return
        if not pr_snapshot_matches(detail, head_sha, target_branch):
            print(f"PR #{pr_num} ({head_ref}) state changed during poll; skipping.")
            return
        mergeable = detail.get("mergeable")
        m_state = str(detail.get("mergeable_state") or "")
        if is_bot and m_state == "blocked" and mergeable is not False:
            call_gh(["pr", "review", str(pr_num), "--repo", repo, "--approve"], check=False)
            detail = poll_pr_detail(pr_num, head_sha, None)
            if detail is None or not pr_snapshot_matches(detail, head_sha, target_branch):
                print(f"PR #{pr_num} changed or failed poll after bot approval; skipping.")
                return
            mergeable = detail.get("mergeable")
            m_state = str(detail.get("mergeable_state") or "")
        if mergeable is not True or m_state not in MERGEABLE_STATES:
            print(f"PR #{pr_num} ({head_ref} @ {head_sha}) skipped (mergeable={mergeable}, state={m_state or 'empty'}).")
            return
        rc, _, err = call_gh(
            ["pr", "merge", str(pr_num), "--repo", repo, "--squash", "--delete-branch", "--match-head-commit", head_sha],
            check=False,
        )
        if rc != 0:
            sys.stderr.write(f"ERROR: failed to squash-merge PR #{pr_num} ({head_ref}): {err}\n")
            state["failed_sha"][pr_num] = head_sha
            state["failed_prs"].append(f"#{pr_num}")
            return
        print(f"Squash-merged PR #{pr_num} ({head_ref} @ {head_sha}).")
        delete_head_branch(head_ref, head_repo, f"PR #{pr_num}", known_protected=False)
        state["merged"] += 1
        state["pass_merged"] += 1

    def sweep_stale_branches(target_branch: str) -> None:
        max_b = int(os.environ.get("AUTOMERGE_SWEEP_MAX_BRANCHES", "25"))
        if max_b < 1:
            raise SystemExit("ERROR: AUTOMERGE_SWEEP_MAX_BRANCHES must be >= 1")
        rc, out, _ = call_gh(["api", "--paginate", f"repos/{repo}/branches?per_page=100"], check=False)
        if rc != 0:
            return
        owner = repo.split("/", 1)[0]
        inspected = deleted = 0
        for br in sorted(gh_api.parse_json_pages(out), key=lambda b: b.get("name", "")):
            name = br.get("name") or ""
            if (
                not name
                or name == target_branch
                or name in PERMANENT_BRANCHES
                or name in state["deleted"]
                or br.get("protected") is not False
            ):
                continue
            if inspected >= max_b:
                print(f"Stale sweep: reached max inspected branches ({max_b}); stopping.")
                break
            inspected += 1
            head_q = urllib.parse.quote(f"{owner}:{name}", safe="")
            rc_p, out_p, _ = call_gh(
                ["api", "--paginate", f"repos/{repo}/pulls?state=all&head={head_q}&per_page=100"],
                check=False,
            )
            if rc_p != 0:
                continue
            prs = gh_api.parse_json_pages(out_p)
            if any(p.get("state") == "open" and (p.get("head") or {}).get("ref") == name for p in prs):
                continue
            tip_sha = (br.get("commit") or {}).get("sha") or ""
            if tip_sha and any(
                p.get("merged_at")
                and (p.get("base") or {}).get("ref") == target_branch
                and (p.get("head") or {}).get("ref") == name
                and ((p.get("head") or {}).get("repo") or {}).get("full_name") == repo
                and (p.get("head") or {}).get("sha") == tip_sha
                for p in prs
            ):
                if delete_head_branch(name, repo, "stale merged sweep", known_protected=False):
                    deleted += 1
        print(f"Stale branch sweep complete (inspected={inspected}, deleted={deleted}).")

    target_branch = default_branch()
    print(f"Starting automerge sweeper (event={event_name}, target={target_branch}, input_pr={input_pr or '<queue>'}).")
    if input_pr:
        if not input_pr.isdigit():
            raise SystemExit(f"ERROR: invalid pr_number '{input_pr}'")
        _, pr_raw, _ = call_gh(["api", f"repos/{repo}/pulls/{input_pr}"])
        process_pr(json.loads(pr_raw), target_branch)
    else:
        max_passes = int(os.environ.get("AUTOMERGE_MAX_PASSES", "10"))
        if max_passes < 1:
            raise SystemExit("ERROR: AUTOMERGE_MAX_PASSES must be >= 1")
        base_q = urllib.parse.quote(target_branch, safe="")
        for _ in range(max_passes):
            state["pass_merged"] = 0
            _, raw, _ = call_gh(["api", "--paginate", f"repos/{repo}/pulls?state=open&base={base_q}&per_page=100"])
            prs = sorted(gh_api.parse_json_pages(raw), key=lambda p: int(p["number"]))
            for pr in prs:
                process_pr(pr, target_branch)
            if state["pass_merged"] == 0:
                break

    if state["merged"] > 0 and not used_custom:
        call_gh(["workflow", "run", "ci.yml", "--repo", repo, "--ref", target_branch])
        print(f"Dispatched ci.yml on {target_branch} after merging {state['merged']} PR(s).")

    sweep_stale_branches(target_branch)
    if state["failed_prs"]:
        raise SystemExit(f"ERROR: failed to merge PR(s): {' '.join(state['failed_prs'])}")


if __name__ == "__main__":
    main()
