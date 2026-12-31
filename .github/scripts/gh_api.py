#!/usr/bin/env python3
"""Shared GitHub CLI retry, pagination, ref-encoding, and CI-job verification helpers."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.parse
from collections.abc import Callable

HTTP_NET_RE = re.compile(
    r"(?:^|[^a-z0-9#/])(?:429|500|502|503|504)(?:[^a-z0-9/]|$)|too many requests|bad gateway|"
    r"service unavailable|gateway timeout|internal server error|connection reset|connection refused|"
    r"broken pipe|timed out|i/o timeout|tls handshake timeout|temporary failure in name resolution|"
    r"no such host|(?:^|[^a-z0-9])eof(?:[^a-z0-9]|$)"
)

REQUIRED_CI_JOBS = (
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


def gh_retry(
    args: list[str],
    *,
    check: bool = True,
    retry_delay: float = 5.0,
    max_attempts: int = 3,
    env: dict[str, str] | None = None,
    gh_bin: str | None = None,
    extra_transient_check: Callable[[list[str], str], bool] | None = None,
    log_retries: bool = False,
) -> tuple[int, str, str]:
    """Run `gh <args>` with retries on transient HTTP/network failures."""
    run_env = env if env is not None else os.environ
    resolved_bin = gh_bin or shutil.which("gh", path=run_env.get("PATH")) or "gh"
    for attempt in range(1, max_attempts + 1):
        proc = subprocess.run([resolved_bin, *args], env=env, capture_output=True, text=True)
        if proc.returncode == 0:
            return 0, proc.stdout, proc.stderr
        err_lc = f"{proc.stderr}\n{proc.stdout}".lower()
        transient = bool(HTTP_NET_RE.search(err_lc)) or (
            extra_transient_check is not None and extra_transient_check(args, err_lc)
        )
        if attempt < max_attempts and transient:
            if log_retries:
                sys.stderr.write(
                    f"Transient gh error on attempt {attempt}/{max_attempts}; retrying in {retry_delay}s...\n"
                )
            time.sleep(retry_delay)
            continue
        if check:
            sys.stderr.write(proc.stderr or proc.stdout)
            raise subprocess.CalledProcessError(proc.returncode, ["gh", *args], proc.stdout, proc.stderr)
        return proc.returncode, proc.stdout, proc.stderr
    raise AssertionError("unreachable")


def parse_json_pages(raw: str) -> list:
    """Decode one or more concatenated JSON documents returned by `gh api --paginate`."""
    items: list = []
    dec = json.JSONDecoder()
    idx, n = 0, len(raw)
    while idx < n:
        while idx < n and raw[idx].isspace():
            idx += 1
        if idx >= n:
            break
        obj, idx = dec.raw_decode(raw, idx)
        items.extend(obj if isinstance(obj, list) else [obj])
    return items


def encode_ref(branch: str) -> str:
    """Percent-encode each path segment of a git branch or ref name."""
    return "/".join(urllib.parse.quote(seg, safe="") for seg in branch.split("/"))


def missing_required_jobs(
    repo: str,
    run_id: int,
    *,
    retry_delay: float = 5.0,
    env: dict[str, str] | None = None,
) -> list[str]:
    """Return any required CI job names that did not complete with `success` in `run_id`."""
    _, raw, _ = gh_retry(
        ["api", "--paginate", f"repos/{repo}/actions/runs/{run_id}/jobs?per_page=100"],
        retry_delay=retry_delay,
        env=env,
    )
    jobs = [
        j
        for page in parse_json_pages(raw)
        if isinstance(page, dict)
        for j in (page.get("jobs") or [])
        if isinstance(j, dict)
    ]
    passed = {
        str(j.get("name") or "")
        for j in jobs
        if j.get("conclusion") == "success" and j.get("status", "completed") == "completed"
    }
    return [name for name in REQUIRED_CI_JOBS if name not in passed]
