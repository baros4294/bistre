#!/usr/bin/env python3
"""Resolve and verify a same-repo target commit for sync-goldens.yml."""

from __future__ import annotations

import json
import os
import pathlib
import re
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import gh_api  # noqa: E402

SHA_RE = re.compile(r"^[0-9a-f]{40}$")
PERMANENT = frozenset({"main", "assets", "pr-assets"})


def main() -> None:
    repo = os.environ["REPO"]
    input_pr = os.environ.get("INPUT_PR", "").strip()
    out_path = os.environ["GITHUB_OUTPUT"]
    retry_delay = float(os.environ.get("SYNC_GOLDENS_RETRY_DELAY_SECONDS", "5"))

    def gh_json(args: list[str]) -> dict:
        _, out, _ = gh_api.gh_retry(args, check=True, retry_delay=retry_delay)
        return json.loads(out)

    if (
        os.environ.get("CURRENT_REF") != "refs/heads/main"
        or os.environ.get("REF_TYPE") != "branch"
        or os.environ.get("TARGET_BRANCH") != "main"
    ):
        raise SystemExit("ERROR: sync-goldens.yml must be dispatched from refs/heads/main.")

    if not input_pr:
        sha = os.environ.get("WORKFLOW_SHA", "").strip()
        if not SHA_RE.fullmatch(sha):
            raise SystemExit(f"ERROR: invalid main SHA '{sha}'")
        outputs = {"mode": "main", "checkout_sha": sha, "target_branch": "main", "pr_number": ""}
    else:
        if not input_pr.isdigit():
            raise SystemExit(f"ERROR: invalid pr_number '{input_pr}'")
        pr = gh_json(["api", f"repos/{repo}/pulls/{input_pr}"])
        head = pr.get("head") or {}
        head_ref = head.get("ref") or ""
        head_sha = head.get("sha") or ""
        head_repo = (head.get("repo") or {}).get("full_name") or ""
        base_ref = (pr.get("base") or {}).get("ref") or ""
        if pr.get("state") != "open" or base_ref != "main" or head_repo != repo:
            raise SystemExit(f"ERROR: PR #{input_pr} must be an open same-repo PR targeting main.")
        if not head_ref or head_ref in PERMANENT or not SHA_RE.fullmatch(head_sha):
            raise SystemExit(f"ERROR: refusing disallowed PR head '{head_ref}' ({head_sha}).")
        enc = gh_api.encode_ref(head_ref)
        br = gh_json(["api", f"repos/{repo}/branches/{enc}"])
        if br.get("protected"):
            raise SystemExit(f"ERROR: refusing to push goldens to protected branch '{head_ref}'.")
        outputs = {"mode": "pr", "checkout_sha": head_sha, "target_branch": head_ref, "pr_number": input_pr}

    with open(out_path, "a", encoding="utf-8") as fh:
        for k, v in outputs.items():
            fh.write(f"{k}={v}\n")
    print(f"Resolved sync target: {outputs}")


if __name__ == "__main__":
    main()
