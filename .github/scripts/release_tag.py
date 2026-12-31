#!/usr/bin/env python3
"""Tag a new CI-verified SemVer release on main and dispatch release.yml."""

from __future__ import annotations

import base64
import json
import os
import pathlib
import re
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import gh_api  # noqa: E402

SHA_RE = re.compile(r"^[0-9a-f]{40}$")
SEMVER_RE = re.compile(r'^version = "([0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?)"$', re.M)
NOT_FOUND_RE = re.compile(r'http 404|404 not found|"status"\s*:\s*"404"')


def main() -> None:
    repo = os.environ["REPO"]
    event_name = os.environ.get("EVENT_NAME", "")
    workflow_run_id_raw = os.environ.get("WORKFLOW_RUN_ID", "").strip()
    retry_delay = float(os.environ.get("RELEASE_TAG_RETRY_DELAY_SECONDS", "5"))
    ci_poll_delay = float(os.environ.get("RELEASE_TAG_CI_POLL_DELAY_SECONDS", "5"))
    dispatch_delay = float(os.environ.get("RELEASE_TAG_DISPATCH_DELAY_SECONDS", "3"))

    def call_gh(args: list[str], *, check: bool = True) -> tuple[int, str, str]:
        return gh_api.gh_retry(args, check=check, retry_delay=retry_delay)

    _, main_raw, _ = call_gh(["api", f"repos/{repo}/commits/main", "--jq", ".sha"])
    main_sha = main_raw.strip()
    if not SHA_RE.fullmatch(main_sha):
        raise SystemExit("ERROR: invalid main HEAD SHA")
    tested_sha = (
        (os.environ.get("INPUT_TESTED_SHA", "").strip() or main_sha)
        if event_name == "workflow_dispatch"
        else os.environ.get("WORKFLOW_RUN_SHA", "").strip()
    )
    if not SHA_RE.fullmatch(tested_sha):
        raise SystemExit("ERROR: invalid tested SHA")
    if main_sha != tested_sha:
        print(f"main moved past {tested_sha}; its own CI run tags it.")
        raise SystemExit(0)

    _, cargo_b64, _ = call_gh(["api", f"repos/{repo}/contents/Cargo.toml?ref={tested_sha}", "--jq", ".content"])
    cargo_text = base64.b64decode(cargo_b64).decode("utf-8")
    m = SEMVER_RE.search(cargo_text)
    if not m:
        raise SystemExit(f"ERROR: Cargo.toml at {tested_sha} has no valid SemVer workspace version")
    tag = f"v{m.group(1)}"

    rc, out, err = call_gh(["api", f"repos/{repo}/git/ref/tags/{tag}"], check=False)
    if rc == 0:
        ref_obj = json.loads(out or "{}").get("object") or {}
        tag_sha = str(ref_obj.get("sha") or "").strip()
        if tag_sha != tested_sha:
            print(f"{tag} already exists at {tag_sha or 'unknown'}; nothing to release.")
            raise SystemExit(0)
        _, rel_raw, _ = call_gh(["api", "--paginate", f"repos/{repo}/releases?per_page=100"])
        if any(isinstance(r, dict) and r.get("tag_name") == tag for r in gh_api.parse_json_pages(rel_raw)):
            print(f"{tag} already has a GitHub Release; nothing to release.")
            raise SystemExit(0)
        _, runs_raw, _ = call_gh(["api", f"repos/{repo}/actions/workflows/release.yml/runs?branch={tag}&per_page=20"])
        rel_runs = json.loads(runs_raw or "{}").get("workflow_runs") or []
        has_non_failed = any(
            r.get("head_branch") == tag
            and (r.get("status") != "completed" or r.get("conclusion") not in ("failure", "cancelled", "timed_out"))
            for r in rel_runs
        )
        if has_non_failed:
            print(f"{tag} already has a non-failed release.yml run; nothing to release.")
            raise SystemExit(0)
        create_tag = False
    elif NOT_FOUND_RE.search(f"{err}\n{out}".lower()):
        create_tag = True
    else:
        sys.stderr.write(err or out)
        raise SystemExit(f"ERROR: tag lookup failed for {tag} (exit {rc}); refusing to create tag.")

    if event_name == "workflow_run" and workflow_run_id_raw.isdigit():
        run_id = int(workflow_run_id_raw)
        missing = gh_api.missing_required_jobs(repo, run_id, retry_delay=retry_delay)
        if missing:
            raise SystemExit(
                f"ERROR: CI run {run_id} on {tested_sha} is missing required jobs: {', '.join(missing)}. "
                f"Dispatch a full CI run with: gh workflow run ci.yml --ref main -f full=true"
            )
    else:
        verified = False
        checked_runs: dict[int, list[str]] = {}
        latest_failure: tuple[int, list[str]] | None = None
        max_polls = 18 if event_name == "workflow_dispatch" else 1
        for _ in range(max_polls):
            _, runs_raw, _ = call_gh(
                ["api", "--paginate", f"repos/{repo}/actions/workflows/ci.yml/runs?branch=main&head_sha={tested_sha}&per_page=100"]
            )
            runs = [
                r
                for page in gh_api.parse_json_pages(runs_raw)
                if isinstance(page, dict)
                for r in (page.get("workflow_runs") or [])
                if isinstance(r, dict)
                and r.get("head_branch", "main") == "main"
                and r.get("event") in ("push", "workflow_dispatch", "schedule")
            ]
            passing = sorted(
                (r for r in runs if r.get("status") == "completed" and r.get("conclusion") == "success" and r.get("id") is not None),
                key=lambda r: int(r["id"]),
                reverse=True,
            )
            for run in passing:
                run_id = int(run["id"])
                if run_id not in checked_runs:
                    checked_runs[run_id] = gh_api.missing_required_jobs(repo, run_id, retry_delay=retry_delay)
                missing = checked_runs[run_id]
                if not missing:
                    verified = True
                    break
                if latest_failure is None:
                    latest_failure = (run_id, missing)
            if verified:
                break
            if not any(r.get("status") in ("queued", "in_progress", "waiting", "pending", "requested") for r in runs):
                break
            time.sleep(ci_poll_delay)
        if not verified:
            if latest_failure is not None:
                run_id, missing = latest_failure
                raise SystemExit(
                    f"ERROR: no full CI run passed on {tested_sha}; passing main run {run_id} is missing required jobs: "
                    f"{', '.join(missing)}. Dispatch a full CI run with: gh workflow run ci.yml --ref main -f full=true"
                )
            raise SystemExit(
                f"ERROR: no full CI run passed on {tested_sha}; dispatch a full CI run with: "
                f"gh workflow run ci.yml --ref main -f full=true"
            )

    def dispatch_release(tag_name: str, action_msg: str) -> None:
        for attempt in range(1, 6):
            rc_d, _, _ = call_gh(["workflow", "run", "release.yml", "--repo", repo, "--ref", tag_name], check=False)
            if rc_d == 0:
                print(action_msg)
                raise SystemExit(0)
            if attempt < 5:
                time.sleep(dispatch_delay)
        raise SystemExit(f"ERROR: failed to dispatch release.yml for {tag_name}")

    if create_tag:
        call_gh(["api", f"repos/{repo}/git/refs", "-f", f"ref=refs/tags/{tag}", "-f", f"sha={tested_sha}", "--silent"])
        dispatch_release(tag, f"Tagged {tested_sha} as {tag} and started its release.")
    dispatch_release(tag, f"Recovered {tag} ({tested_sha}) and dispatched release.yml.")


if __name__ == "__main__":
    main()
