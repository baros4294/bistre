#!/usr/bin/env python3
"""Check whether watched UI or demo paths changed since the last orphan assets publish."""

from __future__ import annotations

import json
import os
import pathlib
import re
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import gh_api  # noqa: E402

SHA_RE = re.compile(r"^[0-9a-f]{40}$")
TRAILER_RE = re.compile(r"^source-sha:\s*([0-9a-f]{40})\s*$", re.I | re.M)
LEGACY_RE = re.compile(r"\bfrom\s+([0-9a-f]{7,40})\b", re.I)

WATCHED_PREFIXES = (
    "apps/bistre_app/lib/",
    "apps/bistre_app/test/support/",
    "apps/bistre_app/test/demo_capture",
    "l10n/",
    "docs/tokens/",
)
WATCHED_FILES = frozenset(
    {
        "apps/bistre_app/test/demo_capture_desktop_test.dart",
        "apps/bistre_app/test/demo_capture_mobile_test.dart",
        "tools/assemble_demo_mp4.py",
        "tools/_demo_mp4_audit.py",
    }
)


def is_watched(path: str) -> bool:
    return path in WATCHED_FILES or path.startswith(WATCHED_PREFIXES)


def main() -> None:
    repo = os.environ["REPO"]
    event_name = os.environ["EVENT_NAME"]
    out_path = os.environ["GITHUB_OUTPUT"]
    retry_delay = float(os.environ.get("DEMO_FRESHNESS_RETRY_DELAY_SECONDS", "5"))

    def emit(should_run: bool, source_sha: str) -> None:
        with open(out_path, "a", encoding="utf-8") as fh:
            fh.write(f"should_run={'true' if should_run else 'false'}\n")
            fh.write(f"source_sha={source_sha}\n")

    def call_api(endpoint: str) -> tuple[int, str, str]:
        return gh_api.gh_retry(["api", endpoint], check=False, retry_delay=retry_delay)

    if event_name == "workflow_dispatch":
        if (
            os.environ.get("CURRENT_REF") != "refs/heads/main"
            or os.environ.get("REF_TYPE") != "branch"
            or os.environ.get("TARGET_BRANCH") != "main"
        ):
            raise SystemExit("ERROR: publish-demo-assets.yml only supports refs/heads/main.")
        sha = os.environ.get("GITHUB_SHA", "").strip()
        if not SHA_RE.fullmatch(sha):
            raise SystemExit(f"ERROR: invalid main SHA '{sha}'")
        print(f"Manual dispatch on main @ {sha[:7]}; running demo asset publish.")
        emit(True, sha)
        raise SystemExit(0)

    run_sha = os.environ.get("WORKFLOW_RUN_SHA", "").strip()
    if not SHA_RE.fullmatch(run_sha):
        raise SystemExit(f"ERROR: invalid workflow_run SHA '{run_sha}'")
    rc_m, out_m, err_m = call_api(f"repos/{repo}/commits/main")
    if rc_m != 0:
        raise SystemExit(f"ERROR: failed to query main HEAD: {err_m or out_m}")
    main_sha = str(json.loads(out_m).get("sha") or "").strip()
    if main_sha != run_sha:
        print(f"main moved past {run_sha[:7]} (HEAD is {main_sha[:7]}); deferring to newer CI run.")
        emit(False, run_sha)
        raise SystemExit(0)

    rc_a, out_a, _ = call_api(f"repos/{repo}/commits/assets")
    if rc_a != 0:
        print("No existing assets branch commit found; publishing fresh demo assets.")
        emit(True, run_sha)
        raise SystemExit(0)

    assets_msg = str((json.loads(out_a).get("commit") or {}).get("message") or "")
    match = TRAILER_RE.search(assets_msg) or LEGACY_RE.search(assets_msg)
    if not match:
        print("Existing assets commit lacks source-sha marker; publishing fresh demo assets.")
        emit(True, run_sha)
        raise SystemExit(0)

    last_sha = match.group(1)
    if run_sha.startswith(last_sha):
        print(f"Demo assets already match main @ {run_sha[:7]}; skipping.")
        emit(False, run_sha)
        raise SystemExit(0)

    rc_c, out_c, _ = call_api(f"repos/{repo}/compare/{last_sha}...{run_sha}")
    if rc_c != 0:
        print(f"Compare {last_sha[:7]}...{run_sha[:7]} unavailable; failing open to publish.")
        emit(True, run_sha)
        raise SystemExit(0)

    cmp_data = json.loads(out_c)
    files = cmp_data.get("files") or []
    if cmp_data.get("status") == "identical" or cmp_data.get("ahead_by", 0) == 0:
        print(f"main @ {run_sha[:7]} has zero commits ahead of {last_sha[:7]}; skipping.")
        emit(False, run_sha)
        raise SystemExit(0)
    if len(files) >= 300:
        print(f"Compare {last_sha[:7]}...{run_sha[:7]} truncated at {len(files)} files; failing open to publish.")
        emit(True, run_sha)
        raise SystemExit(0)

    matched = [str(f.get("filename") or "") for f in files if is_watched(str(f.get("filename") or ""))]
    if not matched:
        print(f"No watched UI/demo files changed in {last_sha[:7]}...{run_sha[:7]} ({len(files)} file(s)); skipping.")
        emit(False, run_sha)
        raise SystemExit(0)

    sample = ", ".join(matched[:5])
    print(f"Watched UI/demo files changed ({len(matched)} match(es), e.g. {sample}); publishing demo assets for {run_sha[:7]}.")
    emit(True, run_sha)


if __name__ == "__main__":
    main()
