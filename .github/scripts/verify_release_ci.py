#!/usr/bin/env python3
"""Verify that a single full CI run passed on this commit and no duplicate release exists."""

from __future__ import annotations

import os
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import gh_api  # noqa: E402


def main() -> None:
    repo = os.environ["REPO"]
    sha = os.environ["SHA"]
    ref_type = os.environ.get("REF_TYPE", "")
    release_tag = os.environ.get("RELEASE_TAG", "")
    retry_delay = float(os.environ.get("RELEASE_CI_RETRY_DELAY_SECONDS", "5"))

    _, runs_raw, _ = gh_api.gh_retry(
        ["api", "--paginate", f"repos/{repo}/actions/workflows/ci.yml/runs?branch=main&head_sha={sha}&per_page=100"],
        retry_delay=retry_delay,
    )
    runs = [
        r
        for page in gh_api.parse_json_pages(runs_raw)
        if isinstance(page, dict)
        for r in (page.get("workflow_runs") or [])
        if isinstance(r, dict)
        and r.get("head_branch", "main") == "main"
        and r.get("event") in ("push", "workflow_dispatch", "schedule")
        and r.get("status") == "completed"
        and r.get("conclusion") == "success"
        and r.get("id") is not None
    ]
    runs.sort(key=lambda r: int(r["id"]), reverse=True)

    verified_run_id = None
    latest_failure: tuple[int, list[str]] | None = None
    for run in runs:
        run_id = int(run["id"])
        missing = gh_api.missing_required_jobs(repo, run_id, retry_delay=retry_delay)
        if not missing:
            verified_run_id = run_id
            break
        if latest_failure is None:
            latest_failure = (run_id, missing)

    if verified_run_id is None:
        if latest_failure is not None:
            run_id, missing = latest_failure
            raise SystemExit(
                f"ERROR: no full CI run passed on {sha}; passing main run {run_id} is missing required jobs: "
                f"{', '.join(missing)}. Dispatch a full CI run with: gh workflow run ci.yml --ref main -f full=true"
            )
        raise SystemExit(
            f"ERROR: no full CI run passed on {sha}; dispatch a full CI run with: "
            f"gh workflow run ci.yml --ref main -f full=true"
        )

    if ref_type == "tag":
        _, rel_raw, _ = gh_api.gh_retry(
            ["api", "--paginate", f"repos/{repo}/releases?per_page=100"],
            retry_delay=retry_delay,
        )
        pub_ids = [
            str(r["id"])
            for r in gh_api.parse_json_pages(rel_raw)
            if isinstance(r, dict) and r.get("tag_name") == release_tag and not r.get("draft")
        ]
        if pub_ids:
            raise SystemExit(
                f"ERROR: published GitHub Release already exists for {release_tag} ({', '.join(pub_ids)}); "
                f"refusing to run tag release."
            )


if __name__ == "__main__":
    main()
