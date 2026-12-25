#!/usr/bin/env python3
"""Unit tests for `.github/scripts/ci_summary.py`, `prune_caches.py`, `render_release_notes.py`, and `verify_release_manifest.py`."""

from __future__ import annotations

import concurrent.futures
import hashlib
import io
import json
import os
import pathlib
import re
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import types
import unittest
from contextlib import contextmanager, redirect_stderr, redirect_stdout
from datetime import datetime, timezone

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
REPO_ROOT = SCRIPTS_DIR.parent.parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import ci_summary  # noqa: E402
import prune_caches  # noqa: E402
import render_release_notes  # noqa: E402
import verify_release_manifest  # noqa: E402

_MAX_SIM_WORKERS = min(4, os.cpu_count() or 4)
_GH_ACTIVE_STATUSES = {"queued", "in_progress", "waiting", "pending", "requested"}
_GH_ALLOWED_EVENTS = {"pull_request", "workflow_dispatch"}
_GH_CUTOFF_RE = re.compile(r'\(\(\.created_at // ""\) >= "([^"]+)"\)')


def _gh_qs_get(endpoint: str, key: str) -> str:
    if "?" not in endpoint:
        return ""
    for part in endpoint.split("?", 1)[1].split("&"):
        if "=" in part:
            k, v = part.split("=", 1)
            if k == key:
                return v
    return ""


def _gh_load_state(path: str):
    with open(path, encoding="utf-8") as sf:
        return json.load(sf)


def _gh_mutate_state(path: str, fn):
    with open(path, encoding="utf-8") as sf:
        st = json.load(sf)
    fn(st)
    tmp = f"{path}.tmp.{os.getpid()}.{threading.get_ident()}"
    with open(tmp, "w", encoding="utf-8") as tf:
        json.dump(st, tf)
    os.replace(tmp, path)
    return st


def _gh_append_line(path: str, line: str) -> None:
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
    try:
        os.write(fd, (line + "\n").encode("utf-8"))
    finally:
        os.close(fd)


def _gh_fast_jq(obj, expr: str) -> str | None:
    if expr == ".behind_by // -1":
        v = obj.get("behind_by") if isinstance(obj, dict) else None
        return f"{-1 if (v is None or v is False) else v}\n"
    if expr == '.object.sha // ""':
        v = ((obj.get("object") or {}).get("sha")) if isinstance(obj, dict) else None
        return f"{'' if (v is None or v is False) else v}\n"
    if expr == '.head.sha // ""':
        v = ((obj.get("head") or {}).get("sha")) if isinstance(obj, dict) else None
        return f"{'' if (v is None or v is False) else v}\n"
    if 'sort_by(.created_at) | reverse | first | if . == null then "missing"' in expr:
        runs = [
            r
            for r in ((obj.get("workflow_runs") or []) if isinstance(obj, dict) else [])
            if r.get("event") in _GH_ALLOWED_EVENTS
        ]
        if not runs:
            return "missing\n"
        runs.sort(key=lambda r: r.get("created_at") or "", reverse=True)
        top = runs[0]
        if top.get("status") != "completed":
            return "pending\n"
        return f"{top.get('conclusion') or 'unknown'}\n"
    if "| first | .id // empty" in expr and ".workflow_runs[]" in expr:
        need_ev = '.event == "pull_request"' in expr
        m_cut = _GH_CUTOFF_RE.search(expr)
        cutoff = m_cut.group(1) if m_cut else ""
        for r in ((obj.get("workflow_runs") or []) if isinstance(obj, dict) else []):
            if need_ev and r.get("event") not in _GH_ALLOWED_EVENTS:
                continue
            if r.get("status") not in _GH_ACTIVE_STATUSES:
                continue
            if cutoff and (r.get("created_at") or "") < cutoff:
                continue
            rid = r.get("id")
            return f"{rid}\n" if (rid is not None and rid is not False) else ""
        return ""
    return None


class _ReuseThreadingTCPServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True
    request_queue_size = 256


@contextmanager
def _fake_gh_server(bin_dir: pathlib.Path, stub_body: str):
    """Serve fake `gh` invocations in-process over loopback `/dev/tcp` to avoid per-call Python startup."""
    compiled = compile(stub_body, "<fake-gh-stub>", "exec")
    lock = threading.Lock()

    def _fake_exit(code=0):
        raise SystemExit(code)

    class _Handler(socketserver.StreamRequestHandler):
        def handle(self) -> None:
            gh_token = self.rfile.readline().rstrip(b"\n").decode("utf-8", errors="replace")
            fake_gh_dir = self.rfile.readline().rstrip(b"\n").decode("utf-8", errors="replace")
            argc_line = self.rfile.readline().strip()
            if not argc_line:
                return
            argc = int(argc_line)
            args = [
                self.rfile.readline().rstrip(b"\n").decode("utf-8", errors="replace").replace("\x01", "\n")
                for _ in range(argc)
            ]
            out_buf = io.StringIO()
            err_buf = io.StringIO()

            def _emit(obj, call_args) -> None:
                if "--jq" in call_args:
                    expr = call_args[call_args.index("--jq") + 1]
                    fast = None if "--slurp" in call_args else _gh_fast_jq(obj, expr)
                    if fast is not None:
                        out_buf.write(fast)
                        return
                    raw = json.dumps([obj] if "--slurp" in call_args else obj)
                    proc = subprocess.run(["jq", "-r", expr], input=raw, text=True, capture_output=True, check=True)
                    out_buf.write(proc.stdout)
                else:
                    out_buf.write(json.dumps([obj] if "--slurp" in call_args else obj))

            ns = {
                "__name__": "__main__",
                "json": json,
                "pathlib": pathlib,
                "re": re,
                "os": types.SimpleNamespace(
                    environ={"GH_TOKEN": gh_token, "FAKE_GH_DIR": fake_gh_dir},
                    path=os.path,
                    open=os.open,
                    write=os.write,
                    close=os.close,
                    replace=os.replace,
                    getpid=os.getpid,
                ),
                "sys": types.SimpleNamespace(
                    argv=["gh", *args],
                    stdout=out_buf,
                    stderr=err_buf,
                    exit=_fake_exit,
                ),
                "_qs_get": _gh_qs_get,
                "_load_state": _gh_load_state,
                "_mutate_state": _gh_mutate_state,
                "_append_line": _gh_append_line,
                "_fast_jq": _gh_fast_jq,
                "_emit": _emit,
            }
            rc = 0
            try:
                with lock:
                    exec(compiled, ns)
            except SystemExit as exc:
                if exc.code is None or exc.code == 0:
                    rc = 0
                elif isinstance(exc.code, int):
                    rc = exc.code
                else:
                    rc = 1
                    err_buf.write(f"{exc.code}\n")
            except Exception:
                rc = 1
                err_buf.write(traceback.format_exc())

            payload = out_buf.getvalue() if rc == 0 else err_buf.getvalue()
            self.wfile.write(f"{rc}\n".encode("utf-8") + payload.encode("utf-8"))
            self.wfile.flush()

    server = _ReuseThreadingTCPServer(("127.0.0.1", 0), _Handler)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
    thread.start()
    gh_stub = bin_dir / "gh"
    gh_stub.write_text(
        "#!/usr/bin/env bash\n"
        "connected=0\n"
        "for _attempt in 1 2 3 4 5; do\n"
        f"  if exec 3<>/dev/tcp/127.0.0.1/{port} 2>/dev/null; then\n"
        "    connected=1\n"
        "    break\n"
        "  fi\n"
        "  /bin/sleep 0.02\n"
        "done\n"
        "if [ \"$connected\" -ne 1 ]; then\n"
        f"  exec 3<>/dev/tcp/127.0.0.1/{port}\n"
        "fi\n"
        "printf '%s\\n%s\\n%d\\n' \"${GH_TOKEN:-}\" \"${FAKE_GH_DIR:-}\" \"$#\" >&3\n"
        "for a in \"$@\"; do\n"
        "  a=\"${a//$'\\r'/}\"\n"
        "  printf '%s\\n' \"${a//$'\\n'/$'\\x01'}\" >&3\n"
        "done\n"
        "IFS= read -r rc <&3\n"
        "if [ \"$rc\" = \"0\" ]; then\n"
        "  cat <&3\n"
        "else\n"
        "  cat <&3 >&2\n"
        "fi\n"
        "exec 3<&- 3>&-\n"
        "exit \"${rc:-1}\"\n",
        encoding="utf-8",
        newline="\n",
    )
    gh_stub.chmod(0o755)
    try:
        yield
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=1.0)


def _write_sleep_stub(bin_dir: pathlib.Path) -> None:
    sleep_stub = bin_dir / "sleep"
    sleep_stub.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8", newline="\n")
    sleep_stub.chmod(0o755)


def _run_parallel(fn, items: list) -> list:
    if len(items) <= 1:
        return [fn(item) for item in items]
    with concurrent.futures.ThreadPoolExecutor(max_workers=min(_MAX_SIM_WORKERS, len(items))) as pool:
        return list(pool.map(fn, items))


class CiSummaryTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = pathlib.Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_guard_green_and_red_with_annotations(self) -> None:
        gates_ok = self.tmp / "gates_ok.tsv"
        gates_ok.write_text(
            "Policy Lock Verification\tpass\t1\tjust policy-verify\tok\n"
            "Repository Guards\tpass\t4\tjust guard\t0 violations\n"
            "Assertion Delta Check\tskip\t0\tjust guard\tnon-PR event\n",
            encoding="utf-8",
            newline="\n",
        )
        md_ok, anns_ok, _ = ci_summary.dispatch(["guard", "--gates", str(gates_ok)])
        self.assertIn("\u2713 PASS", md_ok)
        self.assertIn("`0`", md_ok)
        self.assertIn("2/2 active passed, 1 skipped", md_ok)
        self.assertNotIn("[!CAUTION]", md_ok)
        self.assertEqual(anns_ok, [])

        gates_fail = self.tmp / "gates_fail.tsv"
        gates_fail.write_text(
            "Repository Guards\tfail\t3\tjust guard\t2 violation(s)\n",
            encoding="utf-8",
            newline="\n",
        )
        findings = self.tmp / "guard_findings.jsonl"
        findings.write_text(
            json.dumps(
                {
                    "file": "apps/bistre_app/lib/sample.dart",
                    "line": 42,
                    "rule": "writing",
                    "severity": "error",
                    "message": "contains forbidden filler word",
                    "fix_hint": "Use plain factual wording.",
                }
            )
            + "\n"
            + json.dumps(
                {
                    "file": "crates/bistre-core/src/lib.rs",
                    "line": 12,
                    "rule": "error-silencing",
                    "severity": "warning",
                    "message": "drops result: line1\nline2",
                    "fix_hint": "Propagate with ?",
                }
            )
            + "\n",
            encoding="utf-8",
            newline="\n",
        )
        md_fail, anns_fail, _ = ci_summary.dispatch(
            [
                "guard",
                "--gates",
                str(gates_fail),
                "--findings",
                str(findings),
                "--emit-annotations",
            ]
        )
        self.assertIn("\u2717 FAIL", md_fail)
        self.assertIn("> [!CAUTION]", md_fail)
        self.assertIn("`just guard`", md_fail)
        self.assertIn("`apps/bistre_app/lib/sample.dart:42`", md_fail)
        self.assertEqual(len(anns_fail), 2)
        self.assertTrue(
            anns_fail[0].startswith(
                "::error file=apps/bistre_app/lib/sample.dart,line=42,title=bistre_guard [writing]::"
            )
        )
        self.assertIn("%0A", anns_fail[1])

    def test_rust_junit_green_red_and_slowest(self) -> None:
        junit_dir = self.tmp / "junit"
        junit_dir.mkdir()
        (junit_dir / "junit-workspace.xml").write_text(
            '<?xml version="1.0" encoding="UTF-8"?>\n'
            '<testsuites name="nextest-run">\n'
            '  <testsuite name="bistre-core::tests" tests="4" failures="1">\n'
            '    <testcase classname="bistre-core::ota" name="verify_manifest_ok" time="0.15"/>\n'
            '    <testcase classname="bistre-core::ota" name="verify_manifest_slow" time="2.40"/>\n'
            '    <testcase classname="bistre-storage::wal" name="recover_wal" time="1.10"/>\n'
            '    <testcase classname="bistre-core::ssrf" name="reject_loopback" time="0.55">\n'
            '      <failure message="assertion failed: expected Err">panic at ssrf.rs:99</failure>\n'
            '    </testcase>\n'
            '  </testsuite>\n'
            '</testsuites>\n',
            encoding="utf-8",
            newline="\n",
        )
        gates = self.tmp / "rust_gates.tsv"
        gates.write_text(
            "Rust Format\tpass\t1\tcargo fmt --all -- --check\tok\n"
            "Workspace Nextest\tfail\t12\tjust test-rust\texit 100\n",
            encoding="utf-8",
            newline="\n",
        )
        cg_file = self.tmp / "callgrind.json"
        cg_file.write_text(
            json.dumps({"ir": 1250000, "baseline_ir": 1240000, "delta_pct": 0.81, "cap_pct": 3.0, "status": "ok"}),
            encoding="utf-8",
            newline="\n",
        )
        md, anns, _ = ci_summary.dispatch(
            [
                "rust",
                "--os",
                "windows-2025",
                "--junit-dir",
                str(junit_dir),
                "--gates",
                str(gates),
                "--callgrind",
                str(cg_file),
                "--emit-annotations",
            ]
        )
        self.assertIn("Rust Core & FFI (windows-2025)", md)
        self.assertIn("Callgrind Instruction Telemetry", md)
        self.assertIn("`1,250,000`", md)
        self.assertIn("+0.81%", md)
        self.assertIn("\u2717 FAIL", md)
        self.assertIn("`3/4` passed, `1` failed", md)
        self.assertIn("`cargo nextest run -p bistre-core reject_loopback`", md)
        self.assertIn("Top 5 Slowest Rust Tests", md)
        self.assertIn("verify_manifest_slow", md)
        self.assertEqual(len(anns), 1)
        self.assertIn("Rust Test Failed (bistre-core%3A%3Assrf%3A%3Areject_loopback)", anns[0])

    def test_flutter_ndjson_4shard_green_and_red(self) -> None:
        report = self.tmp / "flutter.json"
        events = [
            {"type": "suite", "suite": {"id": 0, "path": "test/shards/shard_1_test.dart"}},
            {"type": "suite", "suite": {"id": 1, "path": "test/shards/shard_2_test.dart"}},
            {"type": "group", "group": {"id": 10, "name": "shell/composer_test.dart"}},
            {"type": "group", "group": {"id": 11, "name": "markdown/parser_test.dart"}},
            {
                "type": "testStart",
                "time": 100,
                "test": {"id": 100, "name": "submits prompt", "suiteID": 0, "groupIDs": [10]},
            },
            {"type": "testDone", "time": 2600, "testID": 100, "result": "success", "skipped": False, "hidden": False},
            {
                "type": "testStart",
                "time": 200,
                "test": {"id": 101, "name": "parses table", "suiteID": 1, "groupIDs": [11]},
            },
            {
                "type": "error",
                "testID": 101,
                "error": "Expected: <3>\n  Actual: <2>",
                "stackTrace": "package:bistre_app/parser.dart 88:5",
            },
            {"type": "testDone", "time": 11200, "testID": 101, "result": "failure", "skipped": False, "hidden": False},
        ]
        report.write_text("\n".join(json.dumps(e) for e in events) + "\n", encoding="utf-8", newline="\n")
        gallery = self.tmp / "goldens"
        gallery.mkdir()
        (gallery / "scene_a.png").write_bytes(b"\x89PNG")
        (gallery / "scene_b.png").write_bytes(b"\x89PNG")

        md, anns, _ = ci_summary.dispatch(
            [
                "flutter",
                "--report",
                str(report),
                "--gallery-dir",
                str(gallery),
                "--emit-annotations",
            ]
        )
        self.assertIn("\u2717 FAIL", md)
        self.assertIn("`1/2` passed across `2` suites / `2` shards", md)
        self.assertIn("**Goldens:** `2` PNGs", md)
        self.assertIn("`cd apps/bistre_app && flutter test test/markdown/parser_test.dart`", md)
        self.assertIn("Top 5 Slowest Flutter Suites (Budget: 10.0s)", md)
        self.assertIn("110%", md)
        self.assertEqual(len(anns), 1)
        self.assertIn("file=apps/bistre_app/test/markdown/parser_test.dart", anns[0])

    def test_desktop_android_gate_cache_policy_and_fuzz(self) -> None:
        perf_log = self.tmp / "perf.log"
        perf_log.write_text(
            "OK   desktop_first_frame (median of 3): 240ms (budget 400ms)\n"
            "OVER desktop_idle_rss_after_10s: 130MB (budget 120MB)\n",
            encoding="utf-8",
            newline="\n",
        )
        md_desk, _, _ = ci_summary.dispatch(["desktop", "--os", "ubuntu-24.04", "--perf-log", str(perf_log)])
        self.assertIn("\u2713 PASS", md_desk)
        self.assertIn("desktop_first_frame (median of 3)", md_desk)
        self.assertIn("\u25b2 WARN", md_desk)

        apk_log = self.tmp / "android.log"
        apk_log.write_text(
            "APK size (app-release.apk): 20971520 bytes\n"
            "Verification succesful\n"
            "libbistre_ffi.so size (app-release.apk): 5242880 bytes\n"
            "OK: lib/arm64-v8a/libbistre_ffi.so PT_LOAD aligned to 16384\n",
            encoding="utf-8",
            newline="\n",
        )
        md_and, _, _ = ci_summary.dispatch(["android", "--verify-log", str(apk_log)])
        self.assertIn("`20.00 MiB`", md_and)
        self.assertIn("`5.00 MiB`", md_and)
        self.assertIn("62%", md_and)

        and_gates = self.tmp / "android_gates_fail.tsv"
        and_gates.write_text(
            "Android Rust Clippy\tpass\t5\tjust lint-rust\tok\n"
            "Build arm64-v8a Release APK\tpass\t40\tjust test-android\tok\n"
            "APK Budgets & 16 KiB ELF\tpass\t2\tbash .github/scripts/verify-android-apk.sh <apk>\tverified\n"
            "Android Kotlin Unit Tests\tfail\t18\tjust test-android\texit 1\n",
            encoding="utf-8",
            newline="\n",
        )
        and_fail_log = self.tmp / "android_fail.log"
        and_fail_log.write_text("SecurityStorageTest > fails FAILED\n", encoding="utf-8", newline="\n")
        md_and_fail, _, _ = ci_summary.dispatch(
            [
                "android",
                "--gates",
                str(and_gates),
                "--verify-log",
                str(apk_log),
                "--log-tail",
                str(and_fail_log),
                "--status",
                "failure",
            ]
        )
        self.assertIn("\u2717 FAIL", md_and_fail)
        self.assertIn("> [!CAUTION]", md_and_fail)
        self.assertIn("Android Kotlin Unit Tests", md_and_fail)
        self.assertIn("`just test-android`", md_and_fail)

        md_gate, _, _ = ci_summary.dispatch(
            [
                "gate",
                "--job",
                "plan=true:success",
                "--job",
                "guard-and-lint=true:success",
                "--job",
                "rust-and-ffi=true:failure",
                "--job",
                "android-arm64-16kb=false:skipped",
            ]
        )
        self.assertIn("\u2717 FAIL", md_gate)
        self.assertIn("> [!CAUTION]", md_gate)
        self.assertIn("`rust-and-ffi` finished with `failure`", md_gate)
        self.assertIn("`2/3` passed, `1` skipped", md_gate)

        plan_json = json.dumps(
            {
                "delete_ids": [1, 2],
                "total_before": int(2.6 * 1024**3),
                "total_after": int(1.5 * 1024**3),
                "deleted_count": 2,
            }
        )
        md_cache, _, _ = ci_summary.dispatch(["cache", "--plan-json-str", plan_json, "--deleted", "2"])
        self.assertIn("1.50 GiB", md_cache)
        self.assertIn("`2.20 GiB` cap", md_cache)

        md_pol, _, _ = ci_summary.dispatch(
            [
                "policy",
                "--pr-number",
                "77",
                "--base-sha",
                "a" * 40,
                "--head-sha",
                "b" * 40,
                "--same-repo",
                "false",
                "--protected-file",
                ".github/workflows/ci.yml",
            ]
        )
        self.assertIn("\u2717 FAIL", md_pol)
        self.assertIn("> [!CAUTION]", md_pol)
        self.assertIn("`.github/workflows/ci.yml`", md_pol)
        self.assertIn("| Same-Repo PR | `false` |", md_pol)
        self.assertNotIn("policy-approved", md_pol)

        md_pol_ok, _, _ = ci_summary.dispatch(
            [
                "policy",
                "--pr-number",
                "78",
                "--base-sha",
                "a" * 40,
                "--head-sha",
                "b" * 40,
                "--same-repo",
                "true",
                "--protected-file",
                ".github/workflows/ci.yml",
            ]
        )
        self.assertIn("\u2713 PASS", md_pol_ok)
        self.assertNotIn("> [!CAUTION]", md_pol_ok)
        self.assertIn("| Same-Repo PR | `true` |", md_pol_ok)

        md_codeql, _, _ = ci_summary.dispatch(["codeql", "--language", "rust", "--status", "success"])
        self.assertIn("CodeQL (rust)", md_codeql)
        self.assertIn("\u2713 PASS", md_codeql)

        plan_file = self.tmp / "plan.json"
        plan_file.write_text(
            json.dumps(
                {
                    "plan": {"selected_jobs": ["guard-and-lint", "rust-linux"], "impacted_crates": ["bistre-core"]},
                    "outputs": {"rust_linux": "true", "rust_windows": "false", "flutter": "false"},
                }
            ),
            encoding="utf-8",
            newline="\n",
        )
        md_plan, _, _ = ci_summary.dispatch(["plan", "--event", "pull_request", "--plan-json", str(plan_file)])
        self.assertIn("Selective Job Plan", md_plan)
        self.assertIn("`bistre-core`", md_plan)

        md_pkg, _, _ = ci_summary.dispatch(["packaging", "--status", "success"])
        self.assertIn("Packaging Validation", md_pkg)
        self.assertIn("\u2713 PASS", md_pkg)

        fuzz_dir = self.tmp / "fuzz_junit"
        fuzz_dir.mkdir()
        (fuzz_dir / "junit-fuzz.xml").write_text(
            '<?xml version="1.0" encoding="UTF-8"?>\n'
            '<testsuites><testsuite name="skill_zip_fuzz"><testcase classname="skill_zip_fuzz" name="fuzz_zip_bomb" time="3.25"/></testsuite></testsuites>\n',
            encoding="utf-8",
            newline="\n",
        )
        md_fuzz, _, _ = ci_summary.dispatch(["fuzz", "--os", "ubuntu-24.04", "--junit-dir", str(fuzz_dir)])
        self.assertIn("Rust Extended Fuzz", md_fuzz)
        self.assertIn("fuzz_zip_bomb", md_fuzz)
        self.assertIn("Top 5 Slowest Fuzz Tests", md_fuzz)

    def test_fail_safe_on_missing_and_corrupt_inputs(self) -> None:
        out_file = self.tmp / "summary.md"
        corrupt = self.tmp / "corrupt.xml"
        corrupt.write_text("<<< not valid xml >>>", encoding="utf-8")
        buf_out, buf_err = io.StringIO(), io.StringIO()
        with redirect_stdout(buf_out), redirect_stderr(buf_err):
            rc = ci_summary.main(
                [
                    "rust",
                    "--junit-dir",
                    str(self.tmp),
                    "--gates",
                    str(self.tmp / "missing.tsv"),
                    "--output",
                    str(out_file),
                ]
            )
        self.assertEqual(rc, 0)
        self.assertTrue(out_file.is_file())
        self.assertIn("Rust Core & FFI", out_file.read_text(encoding="utf-8"))

    def test_android_perf_summary_and_terminal_reporter_parsing(self) -> None:
        perf_log = self.tmp / "android-perf.log"
        perf_log.write_text(
            "Android emulator perf environment: api=35 tag=default arch=x86_64 kvm=enabled\n"
            "[--release AOT] android_perf: runs_ms=[780,710,735] median_total_time_ms=735 "
            "total_pss_kb=98304 total_pss_mib=96.00\n"
            "  [warn]  [--release AOT] android_cold_start_total_time  ############  735ms / budget 650ms\n"
            "  [ok]  [--release AOT] android_total_pss_after_10s  ##########--  96MB / budget 110MB\n",
            encoding="utf-8",
            newline="\n",
        )
        rows = ci_summary.parse_perf_log(str(perf_log))
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[0].status, "OVER")
        self.assertEqual(rows[0].measured, "735 ms")
        self.assertEqual(rows[0].budget, "650 ms")
        self.assertEqual(rows[1].status, "OK")
        self.assertEqual(rows[1].measured, "96 MB")

        md, _, _ = ci_summary.dispatch(["android", "--perf-log", str(perf_log)])
        self.assertIn("\u2713 PASS", md)
        self.assertIn("Android Emulator Cold Start & Memory (`TOTAL PSS`)", md)
        self.assertIn("`735 ms`", md)
        self.assertIn("`96.00 MiB` (`98,304 KB`)", md)
        self.assertIn("runs: 780 ms, 710 ms, 735 ms", md)
        self.assertIn("KVM `enabled`", md)

        ci_yml = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        self.assertIn("run-android-emulator-perf.sh", ci_yml)
        self.assertIn("--target-platform android-x64", ci_yml)
        self.assertIn("--perf-log \"${ci_dir}/android-perf.log\"", ci_yml)
        self.assertIn("name: android-perf-measurements", ci_yml)

        emu_script = (SCRIPTS_DIR / "run-android-emulator-perf.sh").read_text(encoding="utf-8")
        self.assertIn("--android-report-only", emu_script)
        self.assertIn("with-download-retry.sh", emu_script)


class RenderReleaseNotesTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = pathlib.Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_renders_complete_platform_supply_chain_and_verification_sections(self) -> None:
        dist = self.tmp / "dist"
        dist.mkdir()
        tag = "v2.6.0"
        repo = "baros4294/bistre"
        files = {
            f"bistre-{tag}-windows-x64-setup.exe": b"win-setup" * 1024,
            f"bistre-{tag}-windows-x64.zip": b"win-zip" * 512,
            f"bistre-{tag}-linux-x64.deb": b"deb-pkg" * 1024,
            f"bistre-{tag}-linux-x64.rpm": b"rpm-pkg" * 1024,
            f"bistre-{tag}-linux-x64.AppImage": b"appimage" * 1024,
            f"bistre-{tag}-linux-x64.tar.gz": b"tarball" * 512,
            f"bistre-{tag}-android-arm64.apk": b"apk-bin" * 2048,
            f"bistre-{tag}-engine-ipc.cdx.json": b'{"bomFormat":"CycloneDX"}',
            f"bistre-{tag}-engine-android.cdx.json": b'{"bomFormat":"CycloneDX"}',
            f"bistre-{tag}-daemon.cdx.json": b'{"bomFormat":"CycloneDX"}',
        }
        for name, payload in files.items():
            (dist / name).write_bytes(payload)

        linux_deb_sha = hashlib.sha256(files[f"bistre-{tag}-linux-x64.deb"]).hexdigest()
        (dist / "sha256sums-linux-x64.txt").write_text(
            f"{linux_deb_sha}  bistre-{tag}-linux-x64.deb\n",
            encoding="utf-8",
            newline="\n",
        )
        sbom_hashes = {
            name: hashlib.sha256(files[name]).hexdigest()
            for name in (
                f"bistre-{tag}-daemon.cdx.json",
                f"bistre-{tag}-engine-android.cdx.json",
                f"bistre-{tag}-engine-ipc.cdx.json",
            )
        }
        (dist / "sha256sums-sbom.txt").write_text(
            "".join(f"{digest}  {name}\n" for name, digest in sbom_hashes.items()),
            encoding="utf-8",
            newline="\n",
        )
        parsed_digests = render_release_notes.parse_checksum_files(dist)
        self.assertEqual({name: parsed_digests.get(name) for name in sbom_hashes}, sbom_hashes)
        self.assertEqual(
            render_release_notes.classify_artifact("sha256sums-sbom.txt"),
            (60, "Checksums", "sbom", "SHA-256 Digest List", "supply_chain"),
        )
        raw_notes = self.tmp / "raw-notes.md"
        raw_notes.write_text(
            "## What's Changed\n* feat: ship executive CI summaries by @baros4294 in #101\n",
            encoding="utf-8",
            newline="\n",
        )
        out_md = self.tmp / "release-notes.md"
        rc = render_release_notes.main(
            [
                "--dist-dir",
                str(dist),
                "--tag",
                tag,
                "--repo",
                repo,
                "--raw-notes",
                str(raw_notes),
                "--changelog",
                "",
                "--updater-rs",
                str(REPO_ROOT / "crates/bistre-core/src/ota/updater.rs"),
                "--output",
                str(out_md),
            ]
        )
        self.assertEqual(rc, 0)
        rendered = out_md.read_text(encoding="utf-8")
        self.assertIn(f"# Bistre {tag}", rendered)
        self.assertIn("**Stable** release", rendered)
        self.assertIn("## Downloads by Platform", rendered)
        self.assertIn(f"bistre-{tag}-windows-x64-setup.exe", rendered)
        self.assertIn(f"bistre-{tag}-linux-x64.AppImage", rendered)
        self.assertIn(f"bistre-{tag}-android-arm64.apk", rendered)
        self.assertIn("manifest.json.minisig", rendered)
        self.assertIn("Signed at publish", rendered)
        self.assertIn("RWSzNjkoCQGmhPhmWgUEVRju0AEHELP3evLMpoKRKRvhlpCZAL43T2Yb", rendered)
        self.assertIn("sha256sum -c sha256sums-linux-x64.txt", rendered)
        self.assertIn("| Checksums | `sbom` | SHA-256 Digest List | [`sha256sums-sbom.txt`]", rendered)
        self.assertIn(f"Get-FileHash .\\bistre-{tag}-windows-x64-setup.exe -Algorithm SHA256", rendered)
        self.assertIn("gh attestation verify", rendered)
        self.assertIn(linux_deb_sha, rendered)
        self.assertIn("## What Changed", rendered)
        self.assertNotIn("## What's Changed", rendered)
        self.assertIn("feat: ship executive CI summaries", rendered)

    def test_empty_raw_notes_fallback_and_prerelease_label(self) -> None:
        dist = self.tmp / "empty_dist"
        dist.mkdir()
        rendered = render_release_notes.render_release_notes(
            dist_dir=dist,
            tag="v2.6.0-rc.1",
            repo="baros4294/bistre",
            raw_notes="   \n  ",
            pubkey="RWTestKey123",
        )
        self.assertIn("**Prerelease** release", rendered)
        self.assertIn("Bistre v2.6.0-rc.1 release.", rendered)
        self.assertIn("minisign -V -P RWTestKey123 -m manifest.json -x manifest.json.minisig", rendered)

    def test_prefers_curated_changelog_section_and_keeps_compare_link(self) -> None:
        dist = self.tmp / "curated_dist"
        dist.mkdir()
        changelog = self.tmp / "CHANGELOG.md"
        changelog.write_text(
            "# Changelog\n\n"
            "## v2.6.0\n\n"
            "### Performance & Hardening\n\n"
            "- Recovered 11.5 MiB on bistre-daemon and cut warm guard runs to 150 ms.\n\n"
            "## v2.5.0\n\n"
            "- Prior release entry.\n",
            encoding="utf-8",
            newline="\n",
        )
        raw_notes = self.tmp / "raw.md"
        raw_notes.write_text(
            "**Full Changelog**: https://github.com/baros4294/bistre/compare/v2.5.0...v2.6.0\n",
            encoding="utf-8",
            newline="\n",
        )
        out_md = self.tmp / "out.md"
        rc = render_release_notes.main(
            [
                "--dist-dir",
                str(dist),
                "--tag",
                "v2.6.0",
                "--repo",
                "baros4294/bistre",
                "--raw-notes",
                str(raw_notes),
                "--changelog",
                str(changelog),
                "--updater-rs",
                str(REPO_ROOT / "crates/bistre-core/src/ota/updater.rs"),
                "--output",
                str(out_md),
            ]
        )
        self.assertEqual(rc, 0)
        rendered = out_md.read_text(encoding="utf-8")
        self.assertIn("### Performance & Hardening", rendered)
        self.assertIn("Recovered 11.5 MiB on bistre-daemon", rendered)
        self.assertIn("https://github.com/baros4294/bistre/compare/v2.5.0...v2.6.0", rendered)
        self.assertNotIn("Prior release entry.", rendered)


class WithDownloadRetryTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = pathlib.Path(self._tmp.name)
        self.bin_dir = self.tmp / "bin"
        self.bin_dir.mkdir()
        self.sleep_log = self.tmp / "sleep.log"
        sleep_stub = self.bin_dir / "sleep"
        sleep_stub.write_text(
            f'#!/usr/bin/env bash\nprintf "%s\\n" "$*" >> "{self.sleep_log}"\n',
            encoding="utf-8",
            newline="\n",
        )
        sleep_stub.chmod(0o755)
        self.retry_script = SCRIPTS_DIR / "with-download-retry.sh"

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _run_retry(
        self,
        messages: list[str],
        exit_code: int = 1,
        succeed_after: int | None = None,
        extra_env: dict[str, str] | None = None,
    ) -> tuple[subprocess.CompletedProcess[str], int, list[str]]:
        attempts_file = self.tmp / "attempts.txt"
        attempts_file.write_text("0\n", encoding="utf-8", newline="\n")
        payload_file = self.tmp / "messages.json"
        payload_file.write_text(json.dumps(messages), encoding="utf-8", newline="\n")
        cmd = [
            "bash",
            str(self.retry_script),
            sys.executable,
            "-c",
            (
                "import json, pathlib, sys; "
                "af, pf = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]); "
                "n = int(af.read_text(encoding='utf-8').strip()) + 1; "
                "af.write_text(f'{n}\\n', encoding='utf-8'); "
                "msgs = json.loads(pf.read_text(encoding='utf-8')); "
                "sa = int(sys.argv[4]) if sys.argv[4] else None; "
                "sys.exit(0) if (sa is not None and n > sa) else None; "
                "print(msgs[min(n - 1, len(msgs) - 1)], file=sys.stderr); "
                "sys.exit(int(sys.argv[3]))"
            ),
            str(attempts_file),
            str(payload_file),
            str(exit_code),
            "" if succeed_after is None else str(succeed_after),
        ]
        env = dict(os.environ)
        env.pop("WITH_DOWNLOAD_RETRY_JITTER_SECONDS", None)
        if extra_env:
            env.update(extra_env)
        env["PATH"] = f"{self.bin_dir}{os.pathsep}{env.get('PATH', '')}"
        proc = subprocess.run(cmd, capture_output=True, text=True, env=env, check=False)
        attempts = int(attempts_file.read_text(encoding="utf-8").strip())
        sleeps = (
            self.sleep_log.read_text(encoding="utf-8").splitlines()
            if self.sleep_log.exists()
            else []
        )
        return proc, attempts, sleeps

    def test_retries_transient_gh_errors_and_succeeds(self) -> None:
        transient_errors = [
            "gh: HTTP 429: API rate limit exceeded",
            'Post "https://uploads.github.com/repos/o/r/releases/1/assets": dial tcp 140.82.114.13:443: i/o timeout',
            'Post "https://uploads.github.com/repos/o/r/releases/1/assets": read tcp 10.0.0.1:443: connection reset by peer',
        ]
        proc, attempts, sleeps = self._run_retry(
            transient_errors,
            exit_code=1,
            succeed_after=3,
            extra_env={"WITH_DOWNLOAD_RETRY_JITTER_SECONDS": "0"},
        )
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertEqual(attempts, 4)
        self.assertEqual(sleeps, ["10", "20", "40"])

        self.sleep_log.unlink(missing_ok=True)
        proc_j, attempts_j, sleeps_j = self._run_retry(
            transient_errors,
            exit_code=1,
            succeed_after=3,
            extra_env={"WITH_DOWNLOAD_RETRY_JITTER_SECONDS": "7"},
        )
        self.assertEqual(proc_j.returncode, 0, msg=proc_j.stderr)
        self.assertEqual(attempts_j, 4)
        self.assertEqual(sleeps_j, ["17", "27", "47"])

        self.sleep_log.unlink(missing_ok=True)
        proc_rand, attempts_rand, sleeps_rand = self._run_retry(
            transient_errors,
            exit_code=1,
            succeed_after=3,
        )
        self.assertEqual(proc_rand.returncode, 0, msg=proc_rand.stderr)
        self.assertEqual(attempts_rand, 4)
        self.assertEqual(len(sleeps_rand), 3)
        for sleep_val, base in zip(sleeps_rand, (10, 20, 40), strict=True):
            delay = int(sleep_val)
            self.assertGreaterEqual(delay, base)
            self.assertLessEqual(delay, base + 9)

    def test_fails_fast_on_http_422_and_403_errors(self) -> None:
        for err_msg in (
            "gh: HTTP 422: Validation Failed (already_exists)",
            "gh: HTTP 403: Resource not accessible by integration",
        ):
            with self.subTest(err_msg=err_msg):
                self.sleep_log.unlink(missing_ok=True)
                proc, attempts, sleeps = self._run_retry([err_msg], exit_code=1)
                self.assertEqual(proc.returncode, 1)
                self.assertEqual(attempts, 1)
                self.assertEqual(sleeps, [])

    def test_fails_fast_on_fatal_error_even_with_transient_text(self) -> None:
        proc, attempts, sleeps = self._run_retry(
            ["HTTP 502 Bad Gateway\nsha256sum: WARNING: 1 computed checksum did NOT match"],
            exit_code=1,
        )
        self.assertEqual(proc.returncode, 1)
        self.assertEqual(attempts, 1)
        self.assertEqual(sleeps, [])
        self.assertIn("non-transient failure", proc.stderr)


class ScriptHygieneTests(unittest.TestCase):
    def test_scripts_contain_no_emoji_runes_or_crlf(self) -> None:
        for script_name in (
            "ci_summary.py",
            "render_release_notes.py",
            "test_ci_scripts.py",
            "verify_release_manifest.py",
        ):
            raw = (SCRIPTS_DIR / script_name).read_bytes()
            self.assertNotIn(b"\r\n", raw, f"{script_name} must use LF line endings")
            text = raw.decode("utf-8")
            for ch in text:
                cp = ord(ch)
                forbidden = (0x2600 <= cp <= 0x27BF) or (0x1F300 <= cp <= 0x1FAFF)
                self.assertFalse(forbidden, f"{script_name} contains forbidden rune U+{cp:04X}")

    def test_scripts_forbid_em_dash_escapes(self) -> None:
        em_dash = chr(0x2014)
        forbidden_tokens = (
            "\\u" + "2014",
            "\\u" + "00002014",
            "\\n{" + "em dash}",
        )
        py_files = sorted(SCRIPTS_DIR.rglob("*.py"))
        self.assertGreater(len(py_files), 0)
        for path in py_files:
            rel = path.relative_to(REPO_ROOT).as_posix()
            text = path.read_text(encoding="utf-8")
            self.assertFalse(em_dash in text, f"{rel} contains literal U+2014")
            lowered = text.lower()
            for token in forbidden_tokens:
                self.assertFalse(token in lowered, f"{rel} contains forbidden escape {token}")

    def test_rendered_summaries_omit_em_dash(self) -> None:
        em_dash = chr(0x2014)
        self.assertFalse(hasattr(ci_summary, "EM_DASH"))
        self.assertFalse(hasattr(render_release_notes, "EM_DASH"))
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = pathlib.Path(tmpdir)
            gates_fail = tmp / "gates.tsv"
            gates_fail.write_text("Gate\tfail\t\tjust guard\t\n", encoding="utf-8", newline="\n")
            findings = tmp / "findings.jsonl"
            findings.write_text(
                json.dumps({"file": "", "line": 0, "rule": "writing", "severity": "error", "message": "bad", "fix_hint": "fix"})
                + "\n",
                encoding="utf-8",
                newline="\n",
            )
            cg_file = tmp / "cg.json"
            cg_file.write_text(json.dumps({"ir": 1000, "status": "ok"}), encoding="utf-8", newline="\n")
            perf_log = tmp / "perf.log"
            perf_log.write_text("OK metric: 10 ms\n", encoding="utf-8", newline="\n")
            modes = (
                ["guard", "--gates", str(gates_fail), "--findings", str(findings)],
                ["rust", "--os", "ubuntu-24.04", "--callgrind", str(cg_file)],
                ["flutter", "--gates", str(gates_fail)],
                ["desktop", "--os", "ubuntu-24.04", "--perf-log", str(perf_log)],
                ["android", "--perf-log", str(perf_log)],
                ["packaging", "--status", "failure"],
                ["gate", "--job", "rust-test=true:failure"],
                ["cache", "--plan-json-str", "{}"],
                ["policy", "--same-repo", "false", "--protected-file", ".github/workflows/ci.yml"],
                ["fuzz", "--status", "failure"],
                ["plan", "--event", "pull_request"],
                ["codeql", "--language", "rust", "--status", "failure"],
            )
            for argv in modes:
                md, _, _ = ci_summary.dispatch(argv)
                self.assertNotIn(em_dash, md, f"ci_summary {argv[0]} emitted U+2014")
            self.assertNotIn(em_dash, ci_summary.fmt_duration(None))
            self.assertNotIn(em_dash, ci_summary.budget_bar(1.0, 0.0))
            notes = render_release_notes.render_release_notes(
                dist_dir=tmp,
                tag="v2.6.0",
                repo="baros4294/bistre",
                raw_notes="",
                pubkey="RWTestKey123",
            )
            self.assertNotIn(em_dash, notes, "render_release_notes emitted U+2014")

    def test_windows_unzip_shim_matches_flutter_setup_in_rust_jobs(self) -> None:
        ci_yml = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        setup_flutter = (REPO_ROOT / ".github/actions/setup-flutter/action.yml").read_text(encoding="utf-8")
        for marker, next_marker in (
            ("  rust-lint:\n", "\n  rust-test:\n"),
            ("  rust-test:\n", "\n  flutter-test:\n"),
        ):
            self.assertIn(marker, ci_yml)
            rust_job = ci_yml.split(marker, 1)[1].split(next_marker, 1)[0]
            self.assertIn("uses: ./.github/actions/setup-flutter", rust_job)
        shim_idx = setup_flutter.index("bash .github/scripts/ensure-windows-unzip.sh")
        flutter_idx = setup_flutter.index("uses: subosito/flutter-action@")
        self.assertLess(shim_idx, flutter_idx)
        shim_block = setup_flutter[setup_flutter.rfind("- name: Ensure unzip shim", 0, shim_idx) : shim_idx]
        self.assertIn("if: runner.os == 'Windows'\n", shim_block)
        self.assertNotIn("ffi_roundtrip", shim_block)


class PolicyGateWorkflowContractTests(unittest.TestCase):
    def test_automerge_and_sync_workflows_avoid_policy_gate_and_non_target_churn(self) -> None:
        workflows_dir = REPO_ROOT / ".github" / "workflows"
        self.assertFalse((workflows_dir / "policy-gate.yml").exists())
        automerge_wf = (workflows_dir / "dependabot-automerge.yml").read_text(encoding="utf-8")
        stitch_wf = (workflows_dir / "stitch-automerge.yml").read_text(encoding="utf-8")
        sync_wf = (workflows_dir / "sync-goldens.yml").read_text(encoding="utf-8")

        for wf in (automerge_wf, stitch_wf):
            self.assertNotIn("actions/checkout", wf)
            self.assertNotIn("pull_request_target", wf)
            self.assertNotIn("Policy Gate (Lane 2)", wf)
            self.assertNotIn("bistre/policy-gate", wf)

        self.assertIn('workflows: ["CI"]', automerge_wf)
        self.assertIn("for wf in ci.yml; do", automerge_wf)
        self.assertNotIn("codeql.yml", automerge_wf)
        self.assertIn("dependabot-automerge-run-", automerge_wf)
        self.assertIn("github.event.workflow_run.actor.login == 'dependabot[bot]'", automerge_wf)
        self.assertIn("needs: [validate-metadata]", automerge_wf)
        self.assertIn('context="bistre/dependabot-metadata"', automerge_wf)
        self.assertIn('select(.context == "bistre/dependabot-metadata")', automerge_wf)
        self.assertNotIn("pubspec.lock", automerge_wf)
        self.assertNotIn(".github/workflows/*", automerge_wf)

        self.assertIn('workflows: ["CI"]', stitch_wf)
        self.assertIn('tracked_workflows = {"CI"}', stitch_wf)
        self.assertNotIn("codeql.yml", stitch_wf)
        self.assertNotIn("mutants.yml", stitch_wf)
        self.assertIn("GH_TOKEN: ${{ github.token }}", stitch_wf)
        self.assertNotIn("GH_TOKEN=\"$UPDATE_BRANCH_TOKEN\" gh pr merge", stitch_wf)
        self.assertNotIn("statuses: read", stitch_wf)

        self.assertNotIn("policy-gate.yml", sync_wf)
        self.assertNotIn("bistre/policy-gate", sync_wf)

    def test_dependabot_metadata_validator_enforces_fail_closed_semver_policy(self) -> None:
        automerge_wf = (REPO_ROOT / ".github" / "workflows" / "dependabot-automerge.yml").read_text(encoding="utf-8")
        marker = "verdict=\"$(python3 - <<'PY'\n"
        start = automerge_wf.index(marker) + len(marker)
        end = automerge_wf.index("\n          PY\n", start)
        raw_lines = automerge_wf[start:end].splitlines()
        validator_src = "\n".join(ln[10:] if ln.startswith(" " * 10) else ln for ln in raw_lines)

        def run_validator(pr: dict, commits: list[dict]) -> str:
            env = {
                **os.environ,
                "REPO": "baros4294/bistre",
                "PR_JSON": json.dumps(pr),
                "COMMITS_JSON": json.dumps(commits),
            }
            proc = subprocess.run(
                [sys.executable, "-c", validator_src],
                env=env,
                capture_output=True,
                text=True,
                check=True,
            )
            return proc.stdout.strip()

        def make_pr(body: str, *, draft: bool = False, head_repo: str = "baros4294/bistre") -> dict:
            return {
                "state": "open",
                "draft": draft,
                "user": {"login": "dependabot[bot]"},
                "base": {"ref": "main"},
                "head": {"repo": {"full_name": head_repo}},
                "body": body,
            }

        def make_commit(message: str, *, author: str = "dependabot[bot]") -> dict:
            return {"author": {"login": author}, "commit": {"message": message}}

        safe_table_body = (
            "| Package | From | To |\n"
            "| --- | --- | --- |\n"
            "| [globset](https://example.com) | `0.4.21` | `0.4.22` |\n"
            "| [tiktoken](https://example.com) | `5.1.1` | `5.3.0` |\n"
        )
        safe_table_msg = (
            "build(deps): bump group\n\n---\nupdated-dependencies:\n"
            "- dependency-name: globset\n  dependency-version: 0.4.22\n  update-type: version-update:semver-patch\n"
            "- dependency-name: tiktoken\n  dependency-version: 5.3.0\n  update-type: version-update:semver-minor\n...\n"
        )
        self.assertTrue(
            run_validator(make_pr(safe_table_body), [make_commit(safe_table_msg)]).startswith("ALLOW:")
        )

        safe_actions_msg = (
            "build(deps): bump actions\n\n"
            "Updates `taiki-e/install-action` from 2.90.7 to 2.90.8\n\n"
            "---\nupdated-dependencies:\n"
            "- dependency-name: taiki-e/install-action\n  dependency-version: 2.90.8\n"
            "  update-type: version-update:semver-patch\n...\n"
        )
        self.assertTrue(
            run_validator(make_pr(""), [make_commit(safe_actions_msg)]).startswith("ALLOW:")
        )

        major_msg = (
            "Updates `foo` from 1.2.3 to 2.0.0\n---\nupdated-dependencies:\n"
            "- dependency-name: foo\n  dependency-version: 2.0.0\n  update-type: version-update:semver-major\n...\n"
        )
        self.assertTrue(run_validator(make_pr(""), [make_commit(major_msg)]).startswith("REJECT:"))

        zero_minor_msg = (
            "Updates `globset` from 0.4.21 to 0.5.0\n---\nupdated-dependencies:\n"
            "- dependency-name: globset\n  dependency-version: 0.5.0\n  update-type: version-update:semver-minor\n...\n"
        )
        self.assertTrue(run_validator(make_pr(""), [make_commit(zero_minor_msg)]).startswith("REJECT:"))

        unparseable_msg = (
            "Updates `globset` from 0.4.21 to latest\n---\nupdated-dependencies:\n"
            "- dependency-name: globset\n  dependency-version: latest\n  update-type: version-update:semver-patch\n...\n"
        )
        self.assertTrue(run_validator(make_pr(""), [make_commit(unparseable_msg)]).startswith("REJECT:"))

        self.assertTrue(
            run_validator(make_pr(safe_table_body, draft=True), [make_commit(safe_table_msg)]).startswith("REJECT:")
        )
        self.assertTrue(
            run_validator(make_pr(safe_table_body, head_repo="evil/bistre"), [make_commit(safe_table_msg)]).startswith(
                "REJECT:"
            )
        )
        self.assertTrue(
            run_validator(make_pr(safe_table_body), [make_commit(safe_table_msg, author="someone")]).startswith(
                "REJECT:"
            )
        )

    def test_windows_flutter_sdk_jobs_always_install_unzip_shim(self) -> None:
        workflows_dir = REPO_ROOT / ".github" / "workflows"
        for wf_name in ("ci.yml", "release.yml"):
            text = (workflows_dir / wf_name).read_text(encoding="utf-8")
            lines = text.splitlines()
            for idx, line in enumerate(lines):
                if "ensure-windows-unzip.sh" not in line:
                    continue
                window = "\n".join(lines[max(0, idx - 3) : idx + 6])
                self.assertIn("if: runner.os == 'Windows'\n", window, f"{wf_name}:{idx + 1} must not gate unzip shim beyond Windows")
                self.assertIn("subosito/flutter-action@", window, f"{wf_name}:{idx + 1} must precede subosito/flutter-action")

    def test_sign_android_disables_v4_idsig_and_guards_dist_contents(self) -> None:
        release_yml = (REPO_ROOT / ".github" / "workflows" / "release.yml").read_text(encoding="utf-8")
        sign_start = release_yml.index("\n  sign-android:\n")
        sign_end = release_yml.index("\n  sbom-cyclonedx:\n", sign_start)
        sign_job = release_yml[sign_start:sign_end]

        sign_cmd_match = re.search(
            r'"\$apksigner_bin" sign[\s\S]*?--out "\$dst" "\$src"',
            sign_job,
        )
        self.assertIsNotNone(sign_cmd_match, "sign-android must invoke apksigner sign")
        assert sign_cmd_match is not None
        self.assertIn(
            "--v4-signing-enabled false",
            sign_cmd_match.group(0),
            "sign-android must pass --v4-signing-enabled false to apksigner sign",
        )

        sha_idx = sign_job.index("sha256sum bistre-*.apk > sha256sums-android-arm64.txt")
        upload_idx = sign_job.index("actions/upload-artifact@", sha_idx)
        post_sha = sign_job[sha_idx:upload_idx]
        guard_start = post_sha.index('expected_apk="bistre-${RELEASE_TAG}-android-arm64.apk"')
        guard_end = post_sha.index("\n      - name:", guard_start)
        guard_lines = [
            ln[10:] if ln.startswith(" " * 10) else ln
            for ln in post_sha[guard_start:guard_end].splitlines()
        ]
        guard_script = "set -euo pipefail\n" + "\n".join(guard_lines) + "\n"

        tag = "v2.7.0"
        apk_name = f"bistre-{tag}-android-arm64.apk"
        sums_name = "sha256sums-android-arm64.txt"

        def run_guard(files: list[str]) -> subprocess.CompletedProcess[str]:
            with tempfile.TemporaryDirectory() as tmpdir:
                dist = pathlib.Path(tmpdir) / "dist"
                dist.mkdir()
                for name in files:
                    (dist / name).write_text("x\n", encoding="utf-8")
                return subprocess.run(
                    ["bash", "-c", guard_script],
                    cwd=tmpdir,
                    env={**os.environ, "RELEASE_TAG": tag},
                    capture_output=True,
                    text=True,
                    check=False,
                )

        ok = run_guard([apk_name, sums_name])
        self.assertEqual(ok.returncode, 0, msg=ok.stderr)

        for extra_name in (f"{apk_name}.idsig", "unexpected.txt"):
            bad = run_guard([apk_name, sums_name, extra_name])
            self.assertNotEqual(bad.returncode, 0, msg=f"dist guard must reject {extra_name}")
            self.assertIn(extra_name, bad.stderr)

        missing = run_guard([apk_name])
        self.assertNotEqual(missing.returncode, 0, msg="dist guard must reject missing checksum file")

    def test_stitch_automerge_uses_temp_files_isolates_errors_and_handles_large_payload(self) -> None:
        wf = (REPO_ROOT / ".github" / "workflows" / "stitch-automerge.yml").read_text(encoding="utf-8")
        self.assertNotIn("actions/checkout", wf)
        self.assertNotIn("pull_request_target", wf)
        for forbidden_export in ("export PR_JSON=", "export COMMITS_JSON=", "export FILES_JSON="):
            self.assertNotIn(forbidden_export, wf)
        self.assertIn("schedule:", wf)
        self.assertIn("cron:", wf)
        self.assertIn("github.event_name == 'schedule'", wf)
        self.assertIn("timeout-minutes: 15", wf)
        self.assertIn("mktemp -d", wf)
        self.assertIn('verdict="$(python3 - "$pr_file" "$commits_file" "$files_file" <<\'PY\'', wf)
        self.assertIn('::warning::PR #${number} evaluation failed', wf)

        marker = 'verdict="$(python3 - "$pr_file" "$commits_file" "$files_file" <<\'PY\'\n'
        start = wf.index(marker) + len(marker)
        end = wf.index("\n          PY\n", start)
        raw_lines = wf[start:end].splitlines()
        validator_src = "\n".join(ln[10:] if ln.startswith(" " * 10) else ln for ln in raw_lines)

        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = pathlib.Path(tmpdir)

            def run_validator(pr: dict, commits: list[dict], files: list[dict]) -> str:
                pr_p = tmp / "pr.json"
                commits_p = tmp / "commits.json"
                files_p = tmp / "files.json"
                pr_p.write_text(json.dumps(pr), encoding="utf-8", newline="\n")
                commits_p.write_text(json.dumps(commits), encoding="utf-8", newline="\n")
                files_p.write_text(json.dumps(files), encoding="utf-8", newline="\n")
                proc = subprocess.run(
                    [sys.executable, "-c", validator_src, str(pr_p), str(commits_p), str(files_p)],
                    env={**os.environ, "REPO": "baros4294/bistre"},
                    capture_output=True,
                    text=True,
                    check=True,
                )
                return proc.stdout.strip()

            base_pr = {
                "state": "open",
                "draft": False,
                "title": "fix: workflow blockers",
                "user": {"login": "google-labs-stitch[bot]"},
                "base": {"ref": "main"},
                "head": {"ref": "stitch/fix-blockers", "repo": {"full_name": "baros4294/bistre"}},
                "labels": [],
            }
            base_commits = [{"author": {"login": "google-labs-stitch[bot]"}}]
            large_files = [{"filename": "docs/example.txt", "patch": "+" + ("x" * 220_000)}]
            self.assertEqual(
                run_validator(base_pr, base_commits, large_files),
                "ALLOW:verified Stitch PR (1 file(s))",
            )
            self.assertTrue(
                run_validator({**base_pr, "draft": True}, base_commits, large_files).startswith("REJECT:")
            )
            self.assertTrue(
                run_validator(
                    {**base_pr, "head": {"ref": "stitch/x", "repo": {"full_name": "evil/bistre"}}},
                    base_commits,
                    large_files,
                ).startswith("REJECT:")
            )
            self.assertTrue(
                run_validator(
                    {**base_pr, "labels": [{"name": "hold"}]},
                    base_commits,
                    large_files,
                ).startswith("REJECT:")
            )
            self.assertTrue(
                run_validator(
                    base_pr,
                    [{"author": {"login": "outsider"}}],
                    large_files,
                ).startswith("REJECT:")
            )
            self.assertTrue(
                run_validator(
                    base_pr,
                    base_commits,
                    [{"filename": "Cargo.toml", "patch": '+version = "2.7.0"'}],
                ).startswith("REJECT:")
            )
            self.assertEqual(
                run_validator(
                    base_pr,
                    base_commits,
                    [{"filename": "Cargo.toml", "patch": '+serde = { version = "1.0" }'}],
                ),
                "ALLOW:verified Stitch PR (1 file(s))",
            )

    def _extract_stitch_automerge_validator(self) -> str:
        wf = (REPO_ROOT / ".github" / "workflows" / "stitch-automerge.yml").read_text(encoding="utf-8")
        marker = 'verdict="$(python3 - "$pr_file" "$commits_file" "$files_file" <<\'PY\'\n'
        start = wf.index(marker) + len(marker)
        end = wf.index("\n          PY\n", start)
        raw_lines = wf[start:end].splitlines()
        return "\n".join(ln[10:] if ln.startswith(" " * 10) else ln for ln in raw_lines)

    def _run_stitch_automerge_validator(
        self, validator_src: str, tmp: pathlib.Path, pr: dict, commits: list[dict], files: list[dict]
    ) -> str:
        pr_p = tmp / "pr.json"
        commits_p = tmp / "commits.json"
        files_p = tmp / "files.json"
        pr_p.write_text(json.dumps(pr), encoding="utf-8", newline="\n")
        commits_p.write_text(json.dumps(commits), encoding="utf-8", newline="\n")
        files_p.write_text(json.dumps(files), encoding="utf-8", newline="\n")
        proc = subprocess.run(
            [sys.executable, "-c", validator_src, str(pr_p), str(commits_p), str(files_p)],
            env={**os.environ, "REPO": "baros4294/bistre"},
            capture_output=True,
            text=True,
            check=True,
        )
        return proc.stdout.strip()

    def _make_release_files(
        self,
        old_ver: str = "2.7.0",
        new_ver: str = "2.7.1",
        pubspec_old: str | None = None,
        pubspec_new: str | None = None,
        changelog_heading: str | None = None,
        extra_files: list[dict] | None = None,
    ) -> list[dict]:
        p_old = pubspec_old or f"{old_ver}+31"
        p_new = pubspec_new or f"{new_ver}+32"
        heading = f"## v{new_ver}" if changelog_heading is None else changelog_heading
        files: list[dict] = [
            {
                "filename": "Cargo.toml",
                "patch": f'@@ -14,3 +14,3 @@\n [workspace.package]\n-version = "{old_ver}"\n+version = "{new_ver}"',
            },
            {
                "filename": "Cargo.lock",
                "patch": f'@@ -1,2 +1,2 @@\n-version = "{old_ver}"\n+version = "{new_ver}"',
            },
            {
                "filename": "apps/bistre_app/pubspec.yaml",
                "patch": f"@@ -3,3 +3,3 @@\n publish_to: none\n-version: {p_old}\n+version: {p_new}",
            },
            {
                "filename": "CHANGELOG.md",
                "patch": f"@@ -4,2 +4,6 @@\n+{heading}\n+\n+### Fixed\n+- Automated release.\n",
            },
            {
                "filename": "README.md",
                "patch": f"@@ -1,2 +1,2 @@\n-version-v{old_ver}-blue\n+version-v{new_ver}-blue",
            },
            {
                "filename": "packaging/windows/bistre.iss",
                "patch": f'@@ -1,2 +1,2 @@\n-#define MyAppVersion "{old_ver}"\n+#define MyAppVersion "{new_ver}"',
            },
            {
                "filename": "packaging/linux/dev.bistre.bistre_app.metainfo.xml",
                "patch": f'@@ -10,1 +10,2 @@\n+    <release version="{new_ver}" date="2026-12-23" />',
            },
        ]
        if extra_files:
            files.extend(extra_files)
        return files

    def test_stitch_automerge_allows_metadata_only_release_prs(self) -> None:
        validator_src = self._extract_stitch_automerge_validator()
        release_pr = {
            "state": "open",
            "draft": False,
            "title": "chore(release): release v2.7.1",
            "user": {"login": "google-labs-stitch[bot]"},
            "base": {"ref": "main"},
            "head": {"ref": "stitch/release-v2.7.1", "repo": {"full_name": "baros4294/bistre"}},
            "labels": [],
        }
        commits = [{"author": {"login": "google-labs-stitch[bot]"}}]

        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = pathlib.Path(tmpdir)
            files = self._make_release_files(
                extra_files=[
                    {"filename": "CONTRIBUTING.md", "patch": "+doc sync"},
                    {"filename": "docs/specs/10-silent-ota-and-distribution.md", "patch": "+note"},
                ]
            )
            self.assertEqual(
                self._run_stitch_automerge_validator(validator_src, tmp, release_pr, commits, files),
                f"ALLOW:verified Stitch release PR (v2.7.1, {len(files)} file(s))",
            )

            # Prerelease -> stable and numeric prerelease bumps follow SemVer 2.0.0 §11.
            for old_ver, new_ver in (("2.7.0-rc.1", "2.7.0"), ("2.7.0-rc.2", "2.7.0-rc.10")):
                with self.subTest(old_ver=old_ver, new_ver=new_ver):
                    pre_files = self._make_release_files(old_ver=old_ver, new_ver=new_ver)
                    self.assertEqual(
                        self._run_stitch_automerge_validator(validator_src, tmp, release_pr, commits, pre_files),
                        f"ALLOW:verified Stitch release PR (v{new_ver}, {len(pre_files)} file(s))",
                    )

    def test_stitch_automerge_rejects_mixed_scope_mismatched_downgraded_and_incomplete_release_prs(
        self,
    ) -> None:
        validator_src = self._extract_stitch_automerge_validator()
        release_pr = {
            "state": "open",
            "draft": False,
            "title": "chore(release): release v2.7.1",
            "user": {"login": "google-labs-stitch[bot]"},
            "base": {"ref": "main"},
            "head": {"ref": "stitch/release-v2.7.1", "repo": {"full_name": "baros4294/bistre"}},
            "labels": [],
        }
        commits = [{"author": {"login": "google-labs-stitch[bot]"}}]

        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = pathlib.Path(tmpdir)

            # Mixed-scope PRs touching files outside the strict release allowlist fail closed.
            for disallowed in (
                {"filename": "apps/bistre_app/lib/main.dart", "patch": "+// code"},
                {"filename": "crates/bistre-core/src/lib.rs", "patch": "+// rust"},
                {"filename": ".guard/policy.lock.json", "patch": "+{}"},
                {"filename": ".github/workflows/ci.yml", "patch": "+# wf"},
                {"filename": "justfile", "patch": "+# recipe"},
                {"filename": "SECURITY.md", "patch": "+# security"},
                {"filename": "AGENTS.md", "patch": "+# agents"},
                {"filename": "docs/diagram.png", "patch": "+binary"},
                {"filename": "docs/../README.md", "patch": "+escape"},
                {"filename": "docs/notes.md", "previous_filename": "crates/bistre-core/src/lib.rs", "patch": "+mv"},
                {"filename": "CONTRIBUTING.md", "previous_filename": "SECURITY.md", "patch": "+mv"},
            ):
                with self.subTest(disallowed=disallowed["filename"]):
                    files = self._make_release_files(extra_files=[disallowed])
                    verdict = self._run_stitch_automerge_validator(validator_src, tmp, release_pr, commits, files)
                    self.assertTrue(verdict.startswith("REJECT:"), msg=verdict)

            # Mismatched, malformed, downgraded, no-op, or single-manifest bumps fail closed.
            bad_version_cases = [
                ("mismatch", self._make_release_files(old_ver="2.7.0", new_ver="2.7.1", pubspec_new="2.7.2+32")),
                ("downgrade", self._make_release_files(old_ver="2.7.0", new_ver="2.6.9")),
                ("prerelease_downgrade", self._make_release_files(old_ver="2.7.0", new_ver="2.7.0-rc.1")),
                ("noop_same_semver", self._make_release_files(old_ver="2.7.0", new_ver="2.7.0")),
                ("invalid_semver", self._make_release_files(old_ver="2.7.0", new_ver="2.7")),
                ("leading_zero_pre", self._make_release_files(old_ver="2.7.0", new_ver="2.7.1-rc.01")),
                (
                    "missing_pubspec",
                    [f for f in self._make_release_files() if f["filename"] != "apps/bistre_app/pubspec.yaml"],
                ),
            ]
            for label, files in bad_version_cases:
                with self.subTest(case=label):
                    verdict = self._run_stitch_automerge_validator(validator_src, tmp, release_pr, commits, files)
                    self.assertTrue(verdict.startswith("REJECT:"), msg=f"{label}: {verdict}")

            # Missing CHANGELOG.md, wrong/missing heading, or omitted patches fail closed.
            no_changelog = [f for f in self._make_release_files() if f["filename"] != "CHANGELOG.md"]
            wrong_heading = self._make_release_files(changelog_heading="## v2.7.0")
            no_heading = self._make_release_files(changelog_heading="### Unreleased")
            for label, files in (
                ("missing_changelog", no_changelog),
                ("wrong_changelog_heading", wrong_heading),
                ("missing_changelog_heading", no_heading),
            ):
                with self.subTest(case=label):
                    verdict = self._run_stitch_automerge_validator(validator_src, tmp, release_pr, commits, files)
                    self.assertTrue(verdict.startswith("REJECT:"), msg=f"{label}: {verdict}")

            for uninspectable in ("Cargo.toml", "apps/bistre_app/pubspec.yaml", "CHANGELOG.md"):
                with self.subTest(uninspectable=uninspectable):
                    files = [
                        {k: v for k, v in f.items() if k != "patch"} if f["filename"] == uninspectable else f
                        for f in self._make_release_files()
                    ]
                    verdict = self._run_stitch_automerge_validator(validator_src, tmp, release_pr, commits, files)
                    self.assertTrue(verdict.startswith("REJECT:"), msg=f"{uninspectable}: {verdict}")

    def test_stitch_automerge_golden_sync_allowlist_and_fail_closed_rejections(self) -> None:
        validator_src = self._extract_stitch_automerge_validator()
        golden_pr = {
            "state": "open",
            "draft": False,
            "title": "chore(goldens): sync Linux UI gallery baselines (2 PNGs)",
            "user": {"login": "github-actions[bot]"},
            "base": {"ref": "main"},
            "head": {
                "ref": "chore/sync-linux-goldens-a1b2c3d",
                "repo": {"full_name": "baros4294/bistre"},
            },
            "labels": [],
        }
        golden_commits = [{"author": {"login": "github-actions[bot]"}}]
        golden_files = [
            {"filename": "apps/bistre_app/test/goldens/linux/chat_light_desktop.png"},
            {
                "filename": "apps/bistre_app/test/goldens/linux/settings_dark_phone.png",
                "previous_filename": "apps/bistre_app/test/goldens/linux/settings_old_phone.png",
            },
        ]

        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = pathlib.Path(tmpdir)

            # Valid golden-sync PR passes with github-actions[bot] commits (and optional repo owner update-branch commit).
            self.assertEqual(
                self._run_stitch_automerge_validator(validator_src, tmp, golden_pr, golden_commits, golden_files),
                "ALLOW:verified golden-sync PR (2 file(s))",
            )
            self.assertEqual(
                self._run_stitch_automerge_validator(
                    validator_src,
                    tmp,
                    golden_pr,
                    [*golden_commits, {"author": {"login": "baros4294"}}],
                    golden_files,
                ),
                "ALLOW:verified golden-sync PR (2 file(s))",
            )

            # Any non-matching branch name from github-actions[bot] fails closed.
            for bad_branch in (
                "chore/sync-linux-goldens-a1b2c3",
                "chore/sync-linux-goldens-a1b2c3de",
                "chore/sync-linux-goldens-A1B2C3D",
                "chore/sync-linux-goldens-a1b2c3d-extra",
                "chore/sync-linux-goldens-g1b2c3d",
                "chore/other-automation",
                "main",
                "",
            ):
                with self.subTest(bad_branch=bad_branch):
                    bad_pr = {**golden_pr, "head": {**golden_pr["head"], "ref": bad_branch}}
                    verdict = self._run_stitch_automerge_validator(
                        validator_src, tmp, bad_pr, golden_commits, golden_files
                    )
                    self.assertTrue(verdict.startswith("REJECT:"), msg=f"{bad_branch}: {verdict}")

            # Any file outside apps/bistre_app/test/goldens/linux/*.png (including previous_filename) fails closed.
            for disallowed in (
                {"filename": "apps/bistre_app/test/goldens/linux/notes.txt"},
                {"filename": "apps/bistre_app/test/goldens/linux/scene.PNG"},
                {"filename": "apps/bistre_app/test/goldens/linux/.png"},
                {"filename": "apps/bistre_app/test/goldens/linux/sub/scene.png"},
                {"filename": "apps/bistre_app/test/goldens/linux/../evil.png"},
                {"filename": "apps/bistre_app/test/goldens/linux\\evil.png"},
                {"filename": "apps/bistre_app/lib/main.dart"},
                {"filename": ".github/workflows/ci.yml"},
                {"filename": "Cargo.toml"},
                {
                    "filename": "apps/bistre_app/test/goldens/linux/scene.png",
                    "previous_filename": "apps/bistre_app/lib/main.dart",
                },
                {
                    "filename": "apps/bistre_app/test/goldens/linux/scene.png",
                    "previous_filename": "apps/bistre_app/test/goldens/linux/../old.png",
                },
            ):
                with self.subTest(disallowed=disallowed):
                    verdict = self._run_stitch_automerge_validator(
                        validator_src,
                        tmp,
                        golden_pr,
                        golden_commits,
                        [golden_files[0], disallowed],
                    )
                    self.assertTrue(verdict.startswith("REJECT:"), msg=f"{disallowed}: {verdict}")

            # Existing safety checks still apply to golden-sync PRs, and commit authors stay isolated per PR kind.
            safety_cases = [
                ("draft", {**golden_pr, "draft": True}, golden_commits),
                (
                    "fork",
                    {**golden_pr, "head": {**golden_pr["head"], "repo": {"full_name": "evil/bistre"}}},
                    golden_commits,
                ),
                ("wrong_base", {**golden_pr, "base": {"ref": "develop"}}, golden_commits),
                ("blocked_label", {**golden_pr, "labels": [{"name": "do-not-merge"}]}, golden_commits),
                ("outsider_commit", golden_pr, [{"author": {"login": "outsider"}}]),
                ("stitch_commit_on_golden_pr", golden_pr, [{"author": {"login": "google-labs-stitch[bot]"}}]),
                (
                    "actions_commit_on_stitch_pr",
                    {
                        **golden_pr,
                        "user": {"login": "google-labs-stitch[bot]"},
                        "head": {"ref": "stitch/fix-something", "repo": {"full_name": "baros4294/bistre"}},
                    },
                    golden_commits,
                ),
            ]
            for label, pr_obj, commit_list in safety_cases:
                with self.subTest(case=label):
                    verdict = self._run_stitch_automerge_validator(
                        validator_src, tmp, pr_obj, commit_list, golden_files
                    )
                    self.assertTrue(verdict.startswith("REJECT:"), msg=f"{label}: {verdict}")

            # Verify GraphQL pre-filter accepts only valid golden-sync PRs and isolates commit authors per PR kind.
            wf = (REPO_ROOT / ".github" / "workflows" / "stitch-automerge.yml").read_text(encoding="utf-8")
            gql_filter_src = self._extract_stitch_automerge_python(wf, 'cat <<\'PY\' > "$gql_filter_py"\n')

            def make_gql_node(
                number: int,
                *,
                author_login: str,
                head_ref: str,
                commit_authors: list[dict[str, object]],
            ) -> dict[str, object]:
                return {
                    "number": number,
                    "state": "OPEN",
                    "title": f"pr {number}",
                    "isDraft": False,
                    "baseRefName": "main",
                    "headRefName": head_ref,
                    "headRefOid": f"{number:040x}",
                    "headRepository": {"nameWithOwner": "baros4294/bistre"},
                    "author": {"__typename": "Bot", "login": author_login},
                    "labels": {"nodes": []},
                    "mergeable": "MERGEABLE",
                    "mergeStateStatus": "CLEAN",
                    "commits": {
                        "totalCount": len(commit_authors),
                        "nodes": [{"commit": {"author": author}} for author in commit_authors],
                    },
                    "headCommit": {
                        "nodes": [
                            {
                                "commit": {
                                    "statusCheckRollup": {
                                        "contexts": {
                                            "nodes": [
                                                {
                                                    "__typename": "CheckRun",
                                                    "name": "CI Gate",
                                                    "status": "COMPLETED",
                                                    "conclusion": "SUCCESS",
                                                    "startedAt": "2026-12-22T20:00:00Z",
                                                    "completedAt": "2026-12-22T20:05:00Z",
                                                    "checkSuite": {
                                                        "workflowRun": {
                                                            "event": "pull_request",
                                                            "workflow": {"name": "CI"},
                                                        }
                                                    },
                                                },
                                                {
                                                    "__typename": "CheckRun",
                                                    "name": "Analyze (rust)",
                                                    "status": "COMPLETED",
                                                    "conclusion": "SUCCESS",
                                                    "startedAt": "2026-12-22T20:00:00Z",
                                                    "completedAt": "2026-12-22T20:05:00Z",
                                                    "checkSuite": {
                                                        "workflowRun": {
                                                            "event": "pull_request",
                                                            "workflow": {"name": "CodeQL"},
                                                        }
                                                    },
                                                },
                                            ]
                                        }
                                    }
                                }
                            }
                        ]
                    },
                }

            actions_commit = {
                "name": "github-actions[bot]",
                "email": "41898282+github-actions[bot]@users.noreply.github.com",
                "user": None,
            }
            owner_commit = {"name": "baros4294", "email": "baros4294@users.noreply.github.com", "user": {"login": "baros4294"}}
            stitch_commit = {
                "name": "google-labs-stitch[bot]",
                "email": "315546542+google-labs-stitch[bot]@users.noreply.github.com",
                "user": None,
            }
            outsider_commit = {"name": "outsider", "email": "outsider@example.com", "user": {"login": "outsider"}}

            gql_payload = [
                {
                    "data": {
                        "repository": {
                            "pullRequests": {
                                "pageInfo": {"hasNextPage": False, "endCursor": None},
                                "nodes": [
                                    make_gql_node(
                                        201,
                                        author_login="github-actions",
                                        head_ref="chore/sync-linux-goldens-a1b2c3d",
                                        commit_authors=[actions_commit],
                                    ),
                                    make_gql_node(
                                        202,
                                        author_login="github-actions",
                                        head_ref="chore/sync-linux-goldens-0123456",
                                        commit_authors=[actions_commit, owner_commit],
                                    ),
                                    make_gql_node(
                                        203,
                                        author_login="github-actions",
                                        head_ref="chore/other-branch",
                                        commit_authors=[actions_commit],
                                    ),
                                    make_gql_node(
                                        204,
                                        author_login="github-actions",
                                        head_ref="chore/sync-linux-goldens-a1b2c3d",
                                        commit_authors=[stitch_commit],
                                    ),
                                    make_gql_node(
                                        205,
                                        author_login="github-actions",
                                        head_ref="chore/sync-linux-goldens-a1b2c3d",
                                        commit_authors=[outsider_commit],
                                    ),
                                    make_gql_node(
                                        206,
                                        author_login="google-labs-stitch",
                                        head_ref="stitch/fix-something",
                                        commit_authors=[actions_commit],
                                    ),
                                ],
                            }
                        }
                    }
                }
            ]
            gql_path = tmp / "gql-golden.json"
            gql_path.write_text(json.dumps(gql_payload), encoding="utf-8", newline="\n")
            gql_proc = subprocess.run(
                [sys.executable, "-c", gql_filter_src, "ready", str(gql_path)],
                env={**os.environ, "REPO": "baros4294/bistre"},
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(gql_proc.stdout.splitlines(), ["201", "202"])

    def _extract_stitch_automerge_python(self, wf: str, marker: str) -> str:
        start = wf.index(marker) + len(marker)
        end = wf.index("\n          PY\n", start)
        return "\n".join(ln[10:] if ln.startswith(" " * 10) else ln for ln in wf[start:end].splitlines())

    def test_stitch_automerge_gates_only_on_ci_and_stays_zero_checkout(self) -> None:
        wf = (REPO_ROOT / ".github" / "workflows" / "stitch-automerge.yml").read_text(encoding="utf-8")
        self.assertNotIn("actions/checkout", wf)
        self.assertNotIn('startswith("crates/bistre-storage/")', wf)
        self.assertNotIn("mutants.yml", wf)
        self.assertNotIn("codeql.yml", wf)
        self.assertNotIn("mutants_required", wf)
        self.assertIn('workflows: ["CI"]', wf)
        self.assertIn("workflows/ci.yml/runs", wf)

    def test_automerge_workflows_use_job_level_concurrency_and_strict_actor_branch_filters(self) -> None:
        workflows_dir = REPO_ROOT / ".github" / "workflows"
        stitch_wf = (workflows_dir / "stitch-automerge.yml").read_text(encoding="utf-8")
        dep_wf = (workflows_dir / "dependabot-automerge.yml").read_text(encoding="utf-8")

        for name, wf, group in (
            ("stitch-automerge.yml", stitch_wf, "stitch-automerge"),
            ("dependabot-automerge.yml", dep_wf, "dependabot-automerge"),
        ):
            top_block, _ = wf.split("\njobs:\n", 1)
            self.assertIn(
                f"\nconcurrency:\n  group: {group}-run-${{{{ github.run_id }}}}\n  cancel-in-progress: false\n",
                top_block,
                f"{name} must scope root-level concurrency per run_id so skipped runs never queue",
            )
            self.assertNotIn(
                f"\n  group: {group}\n",
                top_block,
                f"{name} must not share the serialized merge concurrency group at workflow root",
            )
            self.assertIn(
                f"\n    concurrency:\n      group: {group}\n      cancel-in-progress: false\n",
                wf,
                f"{name} must serialize active jobs via job-level concurrency",
            )
            self.assertNotIn("Policy Gate (Lane 2)", wf, f"{name} must not trigger on or branch on Policy Gate (Lane 2)")
            self.assertIn("permissions: {}", wf)

        self.assertIn('workflows: ["CI"]', stitch_wf)
        self.assertIn('branches: ["stitch/**"]', stitch_wf)
        self.assertNotIn("chore/sync-linux-goldens-*", stitch_wf.split("\njobs:\n", 1)[0])
        self.assertIn("github.event.workflow_run.event == 'workflow_dispatch'", stitch_wf)
        self.assertIn("startsWith(github.event.workflow_run.head_branch, 'stitch/')", stitch_wf)
        self.assertIn("github.event.workflow_run.actor.login == 'github-actions[bot]'", stitch_wf)
        self.assertNotIn("startsWith(github.event.workflow_run.head_branch, 'chore/sync-linux-goldens-')", stitch_wf)
        self.assertIn('workflows: ["CI"]', dep_wf)
        self.assertIn('branches: ["dependabot/**"]', dep_wf.split("\njobs:\n", 1)[0])
        self.assertNotIn("list_open_stitch_prs", stitch_wf)

        val_job, merge_job = dep_wf.split("\n  merge:\n", 1)
        for job_name, job_block in (("validate-metadata", val_job), ("merge", merge_job)):
            self.assertIn("github.event.workflow_run.conclusion == 'success'", job_block, job_name)
            self.assertIn("github.event.workflow_run.event == 'pull_request'", job_block, job_name)
            self.assertIn("github.event.workflow_run.head_repository.full_name == github.repository", job_block, job_name)
            self.assertIn("github.event.workflow_run.actor.login == 'dependabot[bot]'", job_block, job_name)
            self.assertIn("startsWith(github.event.workflow_run.head_branch, 'dependabot/')", job_block, job_name)
            self.assertIn("\n    concurrency:\n", job_block, job_name)

    def test_stitch_automerge_scopes_workflow_run_and_batches_schedule_via_graphql(self) -> None:
        if os.name == "nt":
            self.skipTest("bash workflow simulation runs on POSIX hosts")
        wf = (REPO_ROOT / ".github" / "workflows" / "stitch-automerge.yml").read_text(encoding="utf-8")
        marker = "        run: |\n"
        start = wf.index(marker) + len(marker)
        script_src = "\n".join(
            ln[10:] if ln.startswith(" " * 10) else ln for ln in wf[start:].splitlines()
        ) + "\n"

        def make_gql_pr(
            number: int,
            *,
            state: str = "OPEN",
            base_ref: str = "main",
            is_draft: bool = False,
            head_repo: str = "baros4294/bistre",
            author_login: str = "google-labs-stitch",
            author_type: str = "Bot",
            labels: list[str] | None = None,
            title: str = "fix: scoped change",
            head_ref: str = "stitch/scoped-change",
            mergeable: str = "MERGEABLE",
            commit_author_login: str | None = None,
            commit_author_name: str = "google-labs-stitch[bot]",
            commit_author_email: str = "315546542+google-labs-stitch[bot]@users.noreply.github.com",
            ci_status: str = "COMPLETED",
            ci_conclusion: str | None = "SUCCESS",
            codeql_status: str = "COMPLETED",
            codeql_conclusion: str | None = "SUCCESS",
            mutants_status: str | None = None,
            mutants_conclusion: str | None = None,
        ) -> dict:
            contexts: list[dict] = []
            if ci_status:
                contexts.append(
                    {
                        "__typename": "CheckRun",
                        "name": "CI Gate",
                        "status": ci_status,
                        "conclusion": ci_conclusion,
                        "startedAt": "2026-12-22T20:00:00Z",
                        "completedAt": "2026-12-22T20:05:00Z" if ci_status == "COMPLETED" else None,
                        "checkSuite": {"workflowRun": {"event": "pull_request", "workflow": {"name": "CI"}}},
                    }
                )
            if codeql_status:
                contexts.append(
                    {
                        "__typename": "CheckRun",
                        "name": "Analyze (rust)",
                        "status": codeql_status,
                        "conclusion": codeql_conclusion,
                        "startedAt": "2026-12-22T20:00:00Z",
                        "completedAt": "2026-12-22T20:05:00Z" if codeql_status == "COMPLETED" else None,
                        "checkSuite": {"workflowRun": {"event": "pull_request", "workflow": {"name": "CodeQL"}}},
                    }
                )
            if mutants_status is not None:
                contexts.append(
                    {
                        "__typename": "CheckRun",
                        "name": "Mutation Testing (Linux)",
                        "status": mutants_status,
                        "conclusion": mutants_conclusion,
                        "startedAt": "2026-12-22T20:00:00Z",
                        "completedAt": "2026-12-22T20:05:00Z" if mutants_status == "COMPLETED" else None,
                        "checkSuite": {
                            "workflowRun": {
                                "event": "pull_request",
                                "workflow": {"name": "Mutation Testing (Diff-Scoped)"},
                            }
                        },
                    }
                )
            return {
                "number": number,
                "state": state,
                "title": title,
                "isDraft": is_draft,
                "baseRefName": base_ref,
                "headRefName": head_ref,
                "headRefOid": f"{number:040x}",
                "headRepository": {"nameWithOwner": head_repo},
                "author": {"__typename": author_type, "login": author_login},
                "labels": {"nodes": [{"name": lbl} for lbl in (labels or [])]},
                "mergeable": mergeable,
                "mergeStateStatus": "CLEAN",
                "commits": {
                    "totalCount": 1,
                    "nodes": [
                        {
                            "commit": {
                                "author": {
                                    "name": commit_author_name,
                                    "email": commit_author_email,
                                    "user": {"login": commit_author_login} if commit_author_login else None,
                                }
                            }
                        }
                    ],
                },
                "headCommit": {"nodes": [{"commit": {"statusCheckRollup": {"contexts": {"nodes": contexts}}}}]},
            }

        gql_nodes = [
            make_gql_pr(101),  # green candidate
            make_gql_pr(102, is_draft=True),
            make_gql_pr(103, head_repo="evil/bistre"),
            make_gql_pr(104, labels=["hold"]),
            make_gql_pr(105, title="chore: release v2.8.0", head_ref="stitch/release-v2.8.0"),  # metadata-only release candidate
            make_gql_pr(106, commit_author_login="outsider"),
            make_gql_pr(107, author_login="someone-else", author_type="User"),
            make_gql_pr(108, ci_status="IN_PROGRESS", ci_conclusion=None),
            make_gql_pr(109, codeql_status="", codeql_conclusion=None),
            make_gql_pr(110, mutants_status="QUEUED", mutants_conclusion=None),
            make_gql_pr(111, mergeable="CONFLICTING"),
            make_gql_pr(
                157,
                title="chore(goldens): sync Linux UI gallery baselines (1 PNGs)",
                author_login="github-actions",
                author_type="Bot",
                head_ref="chore/sync-linux-goldens-a1b2c3d",
                commit_author_name="github-actions[bot]",
                commit_author_email="41898282+github-actions[bot]@users.noreply.github.com",
            ),
            make_gql_pr(
                158,
                title="chore: disallowed bot PR",
                author_login="github-actions",
                author_type="Bot",
                head_ref="chore/other-bot-branch",
                commit_author_name="github-actions[bot]",
                commit_author_email="41898282+github-actions[bot]@users.noreply.github.com",
            ),
            make_gql_pr(
                159,
                title="chore(goldens): tampered golden-sync PR",
                author_login="github-actions",
                author_type="Bot",
                head_ref="chore/sync-linux-goldens-1234567",
                commit_author_name="github-actions[bot]",
                commit_author_email="41898282+github-actions[bot]@users.noreply.github.com",
            ),
        ]
        # Pad to 58 open PRs with non-ready PRs (pending CI)
        for num in range(112, 156):
            gql_nodes.append(make_gql_pr(num, ci_status="IN_PROGRESS", ci_conclusion=None))
        self.assertEqual(len(gql_nodes), 58)

        def run_stitch(event_name: str, tested_sha: str = "") -> tuple[subprocess.CompletedProcess[str], list[str]]:
            with tempfile.TemporaryDirectory() as td:
                td_path = pathlib.Path(td)
                bin_dir = td_path / "bin"
                bin_dir.mkdir()
                calls_log = td_path / "gh_calls.log"
                (td_path / "gql.json").write_text(
                    json.dumps(
                        [
                            {
                                "data": {
                                    "repository": {
                                        "pullRequests": {
                                            "pageInfo": {"hasNextPage": False, "endCursor": None},
                                            "nodes": gql_nodes,
                                        }
                                    }
                                }
                            }
                        ]
                    ),
                    encoding="utf-8",
                )
                (td_path / "mutants.yml").write_text(
                    (REPO_ROOT / ".github" / "workflows" / "mutants.yml").read_text(encoding="utf-8"),
                    encoding="utf-8",
                )
                _write_sleep_stub(bin_dir)
                gh_stub_body = (
                    "args = sys.argv[1:]\n"
                    "td = os.environ['FAKE_GH_DIR']\n"
                    "_append_line(os.path.join(td, 'gh_calls.log'), ' '.join(args[:3]))\n"
                    "if args[:2] == ['api', 'graphql']:\n"
                    "    sys.stdout.write(pathlib.Path(td, 'gql.json').read_text(encoding='utf-8'))\n"
                    "elif args[0] == 'api':\n"
                    "    api_args = args[1:]\n"
                    "    i = 0\n"
                    "    ep = ''\n"
                    "    while i < len(api_args):\n"
                    "        if api_args[i] in ('-H', '--header', '--jq', '-f', '-F'):\n"
                    "            i += 2\n"
                    "            continue\n"
                    "        if api_args[i].startswith('-'):\n"
                    "            i += 1\n"
                    "            continue\n"
                    "        ep = api_args[i]\n"
                    "        break\n"
                    "    if '/contents/.github/workflows/mutants.yml?ref=main' in ep:\n"
                    "        sys.stdout.write(pathlib.Path(td, 'mutants.yml').read_text(encoding='utf-8'))\n"
                    "        sys.exit(0)\n"
                    "    sha101 = f'{101:040x}'\n"
                    "    sha105 = f'{105:040x}'\n"
                    "    sha108 = f'{108:040x}'\n"
                    "    sha157 = f'{157:040x}'\n"
                    "    sha158 = f'{158:040x}'\n"
                    "    sha159 = f'{159:040x}'\n"
                    "    if f'/commits/{sha101}/pulls' in ep:\n"
                    "        payload = [{'number': 101, 'state': 'open', 'draft': False, 'base': {'ref': 'main'}, 'user': {'login': 'google-labs-stitch[bot]'}, 'head': {'ref': 'stitch/scoped-change', 'sha': sha101, 'repo': {'full_name': 'baros4294/bistre'}}}]\n"
                    "    elif f'/commits/{sha105}/pulls' in ep:\n"
                    "        payload = [{'number': 105, 'state': 'open', 'draft': False, 'base': {'ref': 'main'}, 'user': {'login': 'google-labs-stitch[bot]'}, 'head': {'ref': 'stitch/release-v2.8.0', 'sha': sha105, 'repo': {'full_name': 'baros4294/bistre'}}}]\n"
                    "    elif f'/commits/{sha108}/pulls' in ep:\n"
                    "        payload = [{'number': 108, 'state': 'open', 'draft': False, 'base': {'ref': 'main'}, 'user': {'login': 'google-labs-stitch[bot]'}, 'head': {'ref': 'stitch/pending-ci', 'sha': sha108, 'repo': {'full_name': 'baros4294/bistre'}}}]\n"
                    "    elif f'/commits/{sha157}/pulls' in ep:\n"
                    "        payload = [{'number': 157, 'state': 'open', 'draft': False, 'base': {'ref': 'main'}, 'user': {'login': 'github-actions[bot]'}, 'head': {'ref': 'chore/sync-linux-goldens-a1b2c3d', 'sha': sha157, 'repo': {'full_name': 'baros4294/bistre'}}}]\n"
                    "    elif f'/commits/{sha158}/pulls' in ep:\n"
                    "        payload = [{'number': 158, 'state': 'open', 'draft': False, 'base': {'ref': 'main'}, 'user': {'login': 'github-actions[bot]'}, 'head': {'ref': 'chore/other-bot-branch', 'sha': sha158, 'repo': {'full_name': 'baros4294/bistre'}}}]\n"
                    "    elif f'/commits/{sha159}/pulls' in ep:\n"
                    "        payload = [{'number': 159, 'state': 'open', 'draft': False, 'base': {'ref': 'main'}, 'user': {'login': 'github-actions[bot]'}, 'head': {'ref': 'chore/sync-linux-goldens-1234567', 'sha': sha159, 'repo': {'full_name': 'baros4294/bistre'}}}]\n"
                    "    elif ep.endswith('/pulls/101'):\n"
                    "        payload = {'number': 101, 'state': 'open', 'draft': False, 'title': 'fix: scoped change', 'user': {'login': 'google-labs-stitch[bot]'}, 'base': {'ref': 'main'}, 'head': {'ref': 'stitch/scoped-change', 'sha': sha101, 'repo': {'full_name': 'baros4294/bistre'}}, 'labels': [], 'mergeable': True, 'mergeable_state': 'clean'}\n"
                    "    elif '/pulls/101/commits' in ep:\n"
                    "        payload = [{'author': {'login': 'google-labs-stitch[bot]'}}]\n"
                    "    elif '/pulls/101/files' in ep:\n"
                    "        payload = [{'filename': 'docs/notes.md', 'patch': '+ok'}]\n"
                    "    elif ep.endswith('/pulls/105'):\n"
                    "        payload = {'number': 105, 'state': 'open', 'draft': False, 'title': 'chore: release v2.8.0', 'user': {'login': 'google-labs-stitch[bot]'}, 'base': {'ref': 'main'}, 'head': {'ref': 'stitch/release-v2.8.0', 'sha': sha105, 'repo': {'full_name': 'baros4294/bistre'}}, 'labels': [], 'mergeable': True, 'mergeable_state': 'clean'}\n"
                    "    elif '/pulls/105/commits' in ep:\n"
                    "        payload = [{'author': {'login': 'google-labs-stitch[bot]'}}]\n"
                    "    elif '/pulls/105/files' in ep:\n"
                    "        payload = [{'filename': 'Cargo.toml', 'patch': '@@ -1,2 +1,2 @@\\n-version = \"2.7.0\"\\n+version = \"2.8.0\"'}, {'filename': 'apps/bistre_app/pubspec.yaml', 'patch': '@@ -1,2 +1,2 @@\\n-version: 2.7.0\\n+version: 2.8.0'}, {'filename': 'CHANGELOG.md', 'patch': '@@ -1 +1,3 @@\\n+## v2.8.0\\n+- Release notes'}]\n"
                    "    elif ep.endswith('/pulls/108'):\n"
                    "        payload = {'number': 108, 'state': 'open', 'draft': False, 'title': 'fix: pending ci', 'user': {'login': 'google-labs-stitch[bot]'}, 'base': {'ref': 'main'}, 'head': {'ref': 'stitch/pending-ci', 'sha': sha108, 'repo': {'full_name': 'baros4294/bistre'}}, 'labels': [], 'mergeable': True, 'mergeable_state': 'clean'}\n"
                    "    elif '/pulls/108/commits' in ep:\n"
                    "        payload = [{'author': {'login': 'google-labs-stitch[bot]'}}]\n"
                    "    elif '/pulls/108/files' in ep:\n"
                    "        payload = [{'filename': 'docs/pending.md', 'patch': '+pending'}]\n"
                    "    elif ep.endswith('/pulls/157'):\n"
                    "        payload = {'number': 157, 'state': 'open', 'draft': False, 'title': 'chore(goldens): sync Linux UI gallery baselines (1 PNGs)', 'user': {'login': 'github-actions[bot]'}, 'base': {'ref': 'main'}, 'head': {'ref': 'chore/sync-linux-goldens-a1b2c3d', 'sha': sha157, 'repo': {'full_name': 'baros4294/bistre'}}, 'labels': [], 'mergeable': True, 'mergeable_state': 'clean'}\n"
                    "    elif '/pulls/157/commits' in ep:\n"
                    "        payload = [{'author': {'login': 'github-actions[bot]'}}]\n"
                    "    elif '/pulls/157/files' in ep:\n"
                    "        payload = [{'filename': 'apps/bistre_app/test/goldens/linux/chat_light_desktop.png'}]\n"
                    "    elif ep.endswith('/pulls/159'):\n"
                    "        payload = {'number': 159, 'state': 'open', 'draft': False, 'title': 'chore(goldens): tampered golden-sync PR', 'user': {'login': 'github-actions[bot]'}, 'base': {'ref': 'main'}, 'head': {'ref': 'chore/sync-linux-goldens-1234567', 'sha': sha159, 'repo': {'full_name': 'baros4294/bistre'}}, 'labels': [], 'mergeable': True, 'mergeable_state': 'clean'}\n"
                    "    elif '/pulls/159/commits' in ep:\n"
                    "        payload = [{'author': {'login': 'github-actions[bot]'}}]\n"
                    "    elif '/pulls/159/files' in ep:\n"
                    "        payload = [{'filename': '.github/workflows/ci.yml', 'patch': '+bad'}]\n"
                    "    elif '/compare/main...' in ep:\n"
                    "        payload = {'behind_by': 0}\n"
                    "    elif ep == 'repos/baros4294/bistre/git/ref/heads/main':\n"
                    "        payload = {'object': {'sha': 'f' * 40}}\n"
                    "    elif '/actions/workflows/ci.yml/runs?branch=main' in ep:\n"
                    "        payload = {'workflow_runs': []}\n"
                    "    elif f'/actions/workflows/ci.yml/runs?head_sha={sha108}' in ep:\n"
                    "        payload = {'workflow_runs': [{'created_at': '2026-12-22T20:00:00Z', 'event': 'pull_request', 'status': 'in_progress', 'conclusion': None}]}\n"
                    "    elif '/actions/workflows/mutants.yml/runs' in ep:\n"
                    "        payload = {'workflow_runs': []}\n"
                    "    elif '/actions/workflows/' in ep:\n"
                    "        payload = {'workflow_runs': [{'created_at': '2026-12-22T20:00:00Z', 'event': 'pull_request', 'status': 'completed', 'conclusion': 'success'}]}\n"
                    "    else:\n"
                    "        raise SystemExit(f'unexpected gh api endpoint: {ep}')\n"
                    "    _emit(payload, args)\n"
                    "elif args[:2] == ['pr', 'merge'] or args[:2] == ['workflow', 'run']:\n"
                    "    sys.exit(0)\n"
                    "else:\n"
                    "    raise SystemExit(f'unexpected gh command: {args}')\n"
                )
                env = {
                    **os.environ,
                    "PATH": f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '')}",
                    "FAKE_GH_DIR": str(td_path),
                    "GH_TOKEN": "test-token",
                    "REPO": "baros4294/bistre",
                    "EVENT_NAME": event_name,
                    "TESTED_SHA": tested_sha,
                    "INPUT_PR_NUMBER": "",
                }
                with _fake_gh_server(bin_dir, gh_stub_body):
                    proc = subprocess.run(["bash", "-c", script_src], env=env, capture_output=True, text=True, check=False)
                calls = calls_log.read_text(encoding="utf-8").splitlines() if calls_log.exists() else []
                return proc, calls

        # Run all 7 independent scenarios in parallel and verify every assertion on the main thread.
        (
            (sched_proc, sched_calls),
            (wf_proc, wf_calls),
            (rel_proc, rel_calls),
            (gold_proc, gold_calls),
            (bad_branch_proc, bad_branch_calls),
            (bad_file_proc, bad_file_calls),
            (unready_proc, unready_calls),
        ) = _run_parallel(
            lambda spec: run_stitch(spec[0], tested_sha=spec[1]),
            [
                ("schedule", ""),
                ("workflow_run", f"{101:040x}"),
                ("workflow_run", f"{105:040x}"),
                ("workflow_run", f"{157:040x}"),
                ("workflow_run", f"{158:040x}"),
                ("workflow_run", f"{159:040x}"),
                ("workflow_run", f"{108:040x}"),
            ],
        )

        # 1. schedule sweep: 1 GraphQL query across 58 PRs; batches disjoint #101 + #157, defers solo-only #105, rejects #159, 1 CI dispatch
        self.assertEqual(sched_proc.returncode, 0, msg=sched_proc.stderr)
        self.assertEqual(sum(1 for c in sched_calls if c.startswith("api graphql")), 1)
        self.assertEqual(sum(1 for c in sched_calls if "/pulls/101/files" in c), 1)
        self.assertEqual(sum(1 for c in sched_calls if c.startswith("pr merge 101")), 1)
        self.assertEqual(sum(1 for c in sched_calls if c.startswith("pr merge 157")), 1)
        self.assertEqual(sum(1 for c in sched_calls if c.startswith("pr merge 105")), 0)
        self.assertEqual(sum(1 for c in sched_calls if c.startswith("pr merge 159")), 0)
        self.assertEqual(sum(1 for c in sched_calls if c.startswith("workflow run ci.yml")), 1)

        # 2. workflow_run: prioritizes TESTED_SHA (#101) without duplicates, sweeps via GraphQL once, batches disjoint #101 + #157, defers solo-only #105, dispatches CI once
        self.assertEqual(wf_proc.returncode, 0, msg=wf_proc.stderr)
        self.assertEqual(sum(1 for c in wf_calls if c.startswith("api graphql")), 1)
        self.assertEqual(sum(1 for c in wf_calls if f"/commits/{101:040x}/pulls" in c), 1)
        self.assertEqual(sum(1 for c in wf_calls if "/pulls/101/files" in c), 1)
        self.assertEqual(sum(1 for c in wf_calls if c.startswith("pr merge 101")), 1)
        self.assertEqual(sum(1 for c in wf_calls if c.startswith("pr merge 157")), 1)
        self.assertEqual(sum(1 for c in wf_calls if c.startswith("pr merge 105")), 0)
        self.assertEqual(sum(1 for c in wf_calls if c.startswith("workflow run ci.yml")), 1)

        # 3. workflow_run for metadata-only release PR #105: solo-only guardrail merges #105 alone and stops batching
        self.assertEqual(rel_proc.returncode, 0, msg=rel_proc.stderr)
        self.assertEqual(sum(1 for c in rel_calls if c.startswith("api graphql")), 1)
        self.assertEqual(sum(1 for c in rel_calls if f"/commits/{105:040x}/pulls" in c), 1)
        self.assertEqual(sum(1 for c in rel_calls if "/pulls/105/files" in c), 1)
        self.assertEqual(sum(1 for c in rel_calls if c.startswith("pr merge 105")), 1)
        self.assertEqual(sum(1 for c in rel_calls if c.startswith("pr merge 101")), 0)
        self.assertEqual(sum(1 for c in rel_calls if c.startswith("pr merge 157")), 0)
        self.assertEqual(sum(1 for c in rel_calls if c.startswith("workflow run ci.yml")), 1)

        # 4. workflow_run for valid github-actions[bot] golden-sync PR #157: prioritized first, batches with disjoint #101, defers solo-only #105
        self.assertEqual(gold_proc.returncode, 0, msg=gold_proc.stderr)
        self.assertEqual(sum(1 for c in gold_calls if c.startswith("api graphql")), 1)
        self.assertEqual(sum(1 for c in gold_calls if f"/commits/{157:040x}/pulls" in c), 1)
        self.assertEqual(sum(1 for c in gold_calls if c.startswith("pr merge 157")), 1)
        self.assertEqual(sum(1 for c in gold_calls if c.startswith("pr merge 101")), 1)
        self.assertEqual(sum(1 for c in gold_calls if c.startswith("pr merge 105")), 0)
        self.assertEqual(sum(1 for c in gold_calls if c.startswith("workflow run ci.yml")), 1)

        # 5. workflow_run for github-actions[bot] PR #158 on non-golden branch: #158 filtered out before REST fetch, fallback sweeps #101
        self.assertEqual(bad_branch_proc.returncode, 0, msg=bad_branch_proc.stderr)
        self.assertEqual(sum(1 for c in bad_branch_calls if "/pulls/158" in c), 0)
        self.assertEqual(sum(1 for c in bad_branch_calls if c.startswith("pr merge 101")), 1)
        self.assertEqual(sum(1 for c in bad_branch_calls if c.startswith("workflow run ci.yml")), 1)

        # 6. workflow_run for tampered golden-sync PR #159: rejected by REST validator, then sweep falls back and merges #101
        self.assertEqual(bad_file_proc.returncode, 0, msg=bad_file_proc.stderr)
        self.assertIn("REJECT:golden-sync PR modifies disallowed file '.github/workflows/ci.yml'", bad_file_proc.stdout)
        self.assertEqual(sum(1 for c in bad_file_calls if "/pulls/159/files" in c), 1)
        self.assertEqual(sum(1 for c in bad_file_calls if c.startswith("pr merge 159")), 0)
        self.assertEqual(sum(1 for c in bad_file_calls if c.startswith("pr merge 101")), 1)
        self.assertEqual(sum(1 for c in bad_file_calls if c.startswith("workflow run ci.yml")), 1)

        # 7. Surviving workflow_run on unready PR #108 (e.g. CodeQL completed while CI is in_progress) still merges green CLEAN PR #101
        self.assertEqual(unready_proc.returncode, 0, msg=unready_proc.stderr)
        self.assertIn("Waiting for ci.yml to succeed on PR #108", unready_proc.stdout)
        self.assertEqual(sum(1 for c in unready_calls if "/pulls/108/files" in c), 1)
        self.assertEqual(sum(1 for c in unready_calls if c.startswith("pr merge 108")), 0)
        self.assertEqual(sum(1 for c in unready_calls if c.startswith("pr merge 101")), 1)
        self.assertEqual(sum(1 for c in unready_calls if c.startswith("workflow run ci.yml")), 1)

    def test_stitch_automerge_enforces_freshness_serializes_merges_and_coalesces_main_ci(self) -> None:
        if os.name == "nt":
            self.skipTest("bash workflow simulation runs on POSIX hosts")
        wf = (REPO_ROOT / ".github" / "workflows" / "stitch-automerge.yml").read_text(encoding="utf-8")
        self.assertIn("environment: stitch-automerge", wf)
        self.assertIn("UPDATE_BRANCH_TOKEN: ${{ secrets.STITCH_AUTOMERGE_TOKEN }}", wf)
        marker = "        run: |\n"
        start = wf.index(marker) + len(marker)
        script_lines = [ln[10:] if ln.startswith(" " * 10) else ln for ln in wf[start:].splitlines()]
        script_src = "\n".join(script_lines) + "\n"

        def run_sweep(
            prs: list[dict[str, object]],
            *,
            update_token: str = "pat-update-token",
            main_active_runs: list[dict[str, object]] | None = None,
        ) -> tuple[subprocess.CompletedProcess[str], list[dict[str, object]]]:
            with tempfile.TemporaryDirectory() as td:
                td_path = pathlib.Path(td)
                bin_dir = td_path / "bin"
                bin_dir.mkdir()
                actions_log = td_path / "actions.jsonl"
                state_path = td_path / "state.json"
                state_path.write_text(
                    json.dumps(
                        {
                            "prs": prs,
                            "main_sha": "f" * 40,
                            "main_active_runs": main_active_runs or [],
                        }
                    ),
                    encoding="utf-8",
                    newline="\n",
                )

                (td_path / "mutants.yml").write_text(
                    (REPO_ROOT / ".github" / "workflows" / "mutants.yml").read_text(encoding="utf-8"),
                    encoding="utf-8",
                )

                _write_sleep_stub(bin_dir)

                gh_stub_body = (
                    "args = sys.argv[1:]\n"
                    "td = os.environ['FAKE_GH_DIR']\n"
                    "state_file = os.path.join(td, 'state.json')\n"
                    "state = _load_state(state_file)\n"
                    "log_path = os.path.join(td, 'actions.jsonl')\n"
                    "def log(entry):\n"
                    "    _append_line(log_path, json.dumps(entry))\n"
                    "def emit(obj):\n"
                    "    _emit(obj, args)\n"
                    "if args[:2] == ['pr', 'merge']:\n"
                    "    log({'op': 'merge', 'pr': int(args[2]), 'token': os.environ.get('GH_TOKEN', '')})\n"
                    "    sys.exit(0)\n"
                    "if args[:2] == ['workflow', 'run']:\n"
                    "    log({'op': 'workflow_run', 'args': args[2:]})\n"
                    "    sys.exit(0)\n"
                    "if args[:2] == ['api', 'graphql']:\n"
                    "    gql_nodes = []\n"
                    "    for p in state['prs']:\n"
                    "        gql_nodes.append({\n"
                    "            'number': p['number'],\n"
                    "            'state': 'OPEN',\n"
                    "            'title': p['title'],\n"
                    "            'isDraft': p['draft'],\n"
                    "            'baseRefName': p['base']['ref'],\n"
                    "            'headRefName': p['head']['ref'],\n"
                    "            'headRefOid': p['head']['sha'],\n"
                    "            'headRepository': {'nameWithOwner': p['head']['repo']['full_name']},\n"
                    "            'author': {'__typename': 'Bot', 'login': 'google-labs-stitch'},\n"
                    "            'labels': {'nodes': p['labels']},\n"
                    "            'mergeable': 'MERGEABLE' if p['mergeable'] else 'CONFLICTING',\n"
                    "            'mergeStateStatus': p['mergeable_state'].upper(),\n"
                    "            'commits': {'totalCount': 1, 'nodes': [{'commit': {'author': {'name': 'google-labs-stitch[bot]', 'email': '315546542+google-labs-stitch[bot]@users.noreply.github.com', 'user': None}}}]},\n"
                    "            'headCommit': {'nodes': [{'commit': {'statusCheckRollup': {'contexts': {'nodes': [\n"
                    "                {'__typename': 'CheckRun', 'name': 'CI Gate', 'status': 'COMPLETED', 'conclusion': 'SUCCESS', 'startedAt': '2026-12-22T20:00:00Z', 'completedAt': '2026-12-22T20:05:00Z', 'checkSuite': {'workflowRun': {'event': 'pull_request', 'workflow': {'name': 'CI'}}}},\n"
                    "                {'__typename': 'CheckRun', 'name': 'Analyze (rust)', 'status': 'COMPLETED', 'conclusion': 'SUCCESS', 'startedAt': '2026-12-22T20:00:00Z', 'completedAt': '2026-12-22T20:05:00Z', 'checkSuite': {'workflowRun': {'event': 'pull_request', 'workflow': {'name': 'CodeQL'}}}},\n"
                    "            ]}}}}]},\n"
                    "        })\n"
                    "    emit({'data': {'repository': {'pullRequests': {'pageInfo': {'hasNextPage': False, 'endCursor': None}, 'nodes': gql_nodes}}}})\n"
                    "    sys.exit(0)\n"
                    "assert args and args[0] == 'api', args\n"
                    "method = 'GET'\n"
                    "idx = 1\n"
                    "while idx < len(args):\n"
                    "    if args[idx] == '-X':\n"
                    "        method = args[idx + 1]\n"
                    "        idx += 2\n"
                    "    elif args[idx] in ('-H', '--header'):\n"
                    "        idx += 2\n"
                    "    else:\n"
                    "        break\n"
                    "endpoint = args[idx]\n"
                    "if '/contents/.github/workflows/mutants.yml?ref=main' in endpoint:\n"
                    "    sys.stdout.write(pathlib.Path(td, 'mutants.yml').read_text(encoding='utf-8'))\n"
                    "    sys.exit(0)\n"
                    "prs_by_num = {p['number']: p for p in state['prs']}\n"
                    "if re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)', endpoint):\n"
                    "    num = int(endpoint.rsplit('/', 1)[1])\n"
                    "    emit(prs_by_num[num])\n"
                    "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)/commits.*', endpoint):\n"
                    "    emit([{'author': {'login': 'google-labs-stitch[bot]'}}])\n"
                    "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)/files.*', endpoint):\n"
                    "    emit([{'filename': 'docs/example.md', 'patch': '+ok'}])\n"
                    "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)/update-branch', endpoint) and method == 'PUT':\n"
                    "    num = int(endpoint.split('/')[-2])\n"
                    "    fields = {}\n"
                    "    i = idx + 1\n"
                    "    while i < len(args):\n"
                    "        if args[i] == '-f' and i + 1 < len(args):\n"
                    "            k, v = args[i + 1].split('=', 1)\n"
                    "            fields[k] = v\n"
                    "            i += 2\n"
                    "        else:\n"
                    "            i += 1\n"
                    "    log({'op': 'update_branch', 'pr': num, 'token': os.environ.get('GH_TOKEN', ''), 'fields': fields})\n"
                    "    pr_entry = prs_by_num[num]\n"
                    "    new_sha = pr_entry.get('post_update_sha')\n"
                    "    if new_sha:\n"
                    "        def _upd(st):\n"
                    "            for p in st['prs']:\n"
                    "                if p['number'] == num:\n"
                    "                    p['head']['sha'] = new_sha\n"
                    "        _mutate_state(state_file, _upd)\n"
                    "elif '/actions/workflows/mutants.yml/runs?' in endpoint:\n"
                    "    emit({'workflow_runs': []})\n"
                    "elif '/actions/workflows/ci.yml/runs?branch=main' in endpoint:\n"
                    "    emit({'workflow_runs': state['main_active_runs']})\n"
                    "elif '/actions/workflows/' in endpoint and '/runs?' in endpoint:\n"
                    "    emit({'workflow_runs': [{'created_at': '2026-12-22T00:00:00Z', 'event': 'pull_request', 'status': 'completed', 'conclusion': 'success'}]})\n"
                    "elif '/compare/main...' in endpoint:\n"
                    "    sha = endpoint.split('...', 1)[1]\n"
                    "    pr = next(p for p in state['prs'] if p['head']['sha'] == sha)\n"
                    "    emit({'behind_by': pr['behind_by']})\n"
                    "elif endpoint == 'repos/baros4294/bistre/git/ref/heads/main':\n"
                    "    emit({'object': {'sha': state['main_sha']}})\n"
                    "else:\n"
                    "    raise SystemExit(f'unexpected gh api call: {method} {endpoint}')\n"
                )

                env = {
                    **os.environ,
                    "PATH": f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '')}",
                    "FAKE_GH_DIR": str(td_path),
                    "GH_TOKEN": "gh-default-token",
                    "UPDATE_BRANCH_TOKEN": update_token,
                    "REPO": "baros4294/bistre",
                    "EVENT_NAME": "schedule",
                    "TESTED_SHA": "",
                    "INPUT_PR_NUMBER": "",
                }
                with _fake_gh_server(bin_dir, gh_stub_body):
                    proc = subprocess.run(["bash", "-c", script_src], env=env, capture_output=True, text=True, check=False)
                actions = (
                    [json.loads(line) for line in actions_log.read_text(encoding="utf-8").splitlines() if line.strip()]
                    if actions_log.exists()
                    else []
                )
                return proc, actions

        def make_pr(
            number: int,
            sha_char: str,
            *,
            mergeable: bool,
            state: str,
            behind_by: int,
            post_update_sha: str | None = None,
        ) -> dict[str, object]:
            pr: dict[str, object] = {
                "number": number,
                "state": "open",
                "draft": False,
                "title": f"fix: stitch pr {number}",
                "user": {"login": "google-labs-stitch[bot]"},
                "base": {"ref": "main"},
                "head": {
                    "ref": f"stitch/pr-{number}",
                    "sha": sha_char * 40,
                    "repo": {"full_name": "baros4294/bistre"},
                },
                "labels": [],
                "mergeable": mergeable,
                "mergeable_state": state,
                "behind_by": behind_by,
            }
            if post_update_sha is not None:
                pr["post_update_sha"] = post_update_sha
            return pr

        (
            (proc1, actions1),
            (proc2, actions2),
            (proc3, actions3),
            (proc4, actions4),
        ) = _run_parallel(
            lambda fn: fn(),
            [
                lambda: run_sweep(
                    [
                        make_pr(101, "1", mergeable=True, state="blocked", behind_by=0),
                        make_pr(102, "2", mergeable=True, state="behind", behind_by=2),
                        make_pr(103, "3", mergeable=True, state="clean", behind_by=1),
                    ],
                    update_token="pat-update-token",
                ),
                lambda: run_sweep(
                    [make_pr(102, "2", mergeable=True, state="behind", behind_by=2, post_update_sha="a" * 40)],
                    update_token="",
                ),
                lambda: run_sweep(
                    [
                        make_pr(102, "2", mergeable=True, state="behind", behind_by=2),
                        make_pr(104, "4", mergeable=True, state="clean", behind_by=0),
                        make_pr(105, "5", mergeable=True, state="clean", behind_by=0),
                    ],
                    update_token="pat-update-token",
                    main_active_runs=[],
                ),
                lambda: run_sweep(
                    [make_pr(104, "4", mergeable=True, state="clean", behind_by=0)],
                    main_active_runs=[{"id": 999, "status": "queued"}],
                ),
            ],
        )

        # Case 1: Blocked/stale PRs never merge; non-BEHIND (#103) is evaluated ahead of BEHIND (#102),
        # and overlapping stale PR #102 (same file docs/example.md) is skipped so only #103 refreshes.
        self.assertEqual(proc1.returncode, 0, msg=proc1.stderr)
        self.assertEqual(
            actions1,
            [
                {
                    "op": "update_branch",
                    "pr": 103,
                    "token": "pat-update-token",
                    "fields": {"expected_head_sha": "3" * 40},
                }
            ],
        )

        # Case 2: Without UPDATE_BRANCH_TOKEN, stale PR refreshes via GITHUB_TOKEN and dispatches ci.yml only.
        self.assertEqual(proc2.returncode, 0, msg=proc2.stderr)
        self.assertEqual(
            actions2,
            [
                {
                    "op": "update_branch",
                    "pr": 102,
                    "token": "gh-default-token",
                    "fields": {"expected_head_sha": "2" * 40},
                },
                {"op": "workflow_run", "args": ["ci.yml", "--repo", "baros4294/bistre", "--ref", "stitch/pr-102"]},
            ],
        )

        # Case 3: Two clean PRs + one stale PR -> merge only the first clean PR, skip refresh, dispatch main CI once.
        self.assertEqual(proc3.returncode, 0, msg=proc3.stderr)
        self.assertEqual(
            actions3,
            [
                {"op": "merge", "pr": 104, "token": "gh-default-token"},
                {"op": "workflow_run", "args": ["ci.yml", "--repo", "baros4294/bistre", "--ref", "main"]},
            ],
        )

        # Case 4: Active main CI run for current main SHA coalesces duplicate workflow_dispatch.
        self.assertEqual(proc4.returncode, 0, msg=proc4.stderr)
        self.assertEqual(actions4, [{"op": "merge", "pr": 104, "token": "gh-default-token"}])
        self.assertIn("skipping duplicate workflow_dispatch", proc4.stdout)

    def test_stitch_automerge_workflow_dispatch_checks_and_queue_serialization(self) -> None:
        if os.name == "nt":
            self.skipTest("bash workflow simulation runs on POSIX hosts")
        wf = (REPO_ROOT / ".github" / "workflows" / "stitch-automerge.yml").read_text(encoding="utf-8")
        marker = "        run: |\n"
        start = wf.index(marker) + len(marker)
        script_src = "\n".join(
            ln[10:] if ln.startswith(" " * 10) else ln for ln in wf[start:].splitlines()
        ) + "\n"

        def run_scenario(
            prs: list[dict[str, object]],
            *,
            event_name: str = "workflow_run",
            tested_sha: str = "",
            update_token: str = "",
            advance_main_on_merge: bool = False,
        ) -> tuple[subprocess.CompletedProcess[str], list[dict[str, object]]]:
            with tempfile.TemporaryDirectory() as td:
                td_path = pathlib.Path(td)
                bin_dir = td_path / "bin"
                bin_dir.mkdir()
                actions_log = td_path / "actions.jsonl"
                state_path = td_path / "state.json"
                state_path.write_text(
                    json.dumps(
                        {
                            "prs": prs,
                            "main_sha": "f" * 40,
                            "advance_main_on_merge": advance_main_on_merge,
                        }
                    ),
                    encoding="utf-8",
                    newline="\n",
                )
                (td_path / "mutants.yml").write_text(
                    (REPO_ROOT / ".github" / "workflows" / "mutants.yml").read_text(encoding="utf-8"),
                    encoding="utf-8",
                )
                _write_sleep_stub(bin_dir)
                gh_stub_body = (
                    "args = sys.argv[1:]\n"
                    "td = os.environ['FAKE_GH_DIR']\n"
                    "state_file = os.path.join(td, 'state.json')\n"
                    "state = _load_state(state_file)\n"
                    "log_path = os.path.join(td, 'actions.jsonl')\n"
                    "def log(entry):\n"
                    "    _append_line(log_path, json.dumps(entry))\n"
                    "def emit(obj):\n"
                    "    _emit(obj, args)\n"
                    "if args[:2] == ['pr', 'merge']:\n"
                    "    merged_num = int(args[2])\n"
                    "    log({'op': 'merge', 'pr': merged_num, 'token': os.environ.get('GH_TOKEN', '')})\n"
                    "    if state.get('advance_main_on_merge'):\n"
                    "        def _adv(st):\n"
                    "            for p in st['prs']:\n"
                    "                if p['number'] != merged_num:\n"
                    "                    p['behind_by'] = p['behind_by'] + 1\n"
                    "        _mutate_state(state_file, _adv)\n"
                    "    sys.exit(0)\n"
                    "if args[:2] == ['workflow', 'run']:\n"
                    "    log({'op': 'workflow_run', 'args': args[2:]})\n"
                    "    sys.exit(0)\n"
                    "if args[:2] == ['api', 'graphql']:\n"
                    "    gql_nodes = []\n"
                    "    for p in state['prs']:\n"
                    "        gql_login = p['user']['login'].removesuffix('[bot]')\n"
                    "        commit_name = p['user']['login']\n"
                    "        commit_email = (\n"
                    "            '41898282+github-actions[bot]@users.noreply.github.com'\n"
                    "            if commit_name == 'github-actions[bot]'\n"
                    "            else '315546542+google-labs-stitch[bot]@users.noreply.github.com'\n"
                    "        )\n"
                    "        gql_nodes.append({\n"
                    "            'number': p['number'],\n"
                    "            'state': 'OPEN',\n"
                    "            'title': p['title'],\n"
                    "            'isDraft': p['draft'],\n"
                    "            'baseRefName': p['base']['ref'],\n"
                    "            'headRefName': p['head']['ref'],\n"
                    "            'headRefOid': p['head']['sha'],\n"
                    "            'headRepository': {'nameWithOwner': p['head']['repo']['full_name']},\n"
                    "            'author': {'__typename': 'Bot', 'login': gql_login},\n"
                    "            'labels': {'nodes': p['labels']},\n"
                    "            'mergeable': 'MERGEABLE' if p['mergeable'] else 'CONFLICTING',\n"
                    "            'mergeStateStatus': p['mergeable_state'].upper(),\n"
                    "            'commits': {'totalCount': 1, 'nodes': [{'commit': {'author': {'name': commit_name, 'email': commit_email, 'user': None}}}]},\n"
                    "            'headCommit': {'nodes': [{'commit': {'statusCheckRollup': {'contexts': {'nodes': p['gql_contexts']}}}}]},\n"
                    "        })\n"
                    "    emit({'data': {'repository': {'pullRequests': {'pageInfo': {'hasNextPage': False, 'endCursor': None}, 'nodes': gql_nodes}}}})\n"
                    "    sys.exit(0)\n"
                    "assert args and args[0] == 'api', args\n"
                    "method = 'GET'\n"
                    "idx = 1\n"
                    "while idx < len(args):\n"
                    "    if args[idx] == '-X':\n"
                    "        method = args[idx + 1]\n"
                    "        idx += 2\n"
                    "    elif args[idx] in ('-H', '--header'):\n"
                    "        idx += 2\n"
                    "    else:\n"
                    "        break\n"
                    "endpoint = args[idx]\n"
                    "if '/contents/.github/workflows/mutants.yml?ref=main' in endpoint:\n"
                    "    sys.stdout.write(pathlib.Path(td, 'mutants.yml').read_text(encoding='utf-8'))\n"
                    "    sys.exit(0)\n"
                    "prs_by_num = {p['number']: p for p in state['prs']}\n"
                    "prs_by_sha = {p['head']['sha']: p for p in state['prs']}\n"
                    "m_commits = re.fullmatch(r'repos/baros4294/bistre/commits/([0-9a-f]{40})/pulls', endpoint)\n"
                    "if m_commits:\n"
                    "    sha = m_commits.group(1)\n"
                    "    emit([p for p in state['prs'] if p['head']['sha'] == sha])\n"
                    "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)', endpoint):\n"
                    "    emit(prs_by_num[int(endpoint.rsplit('/', 1)[1])])\n"
                    "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)/commits.*', endpoint):\n"
                    "    num = int(endpoint.split('/')[-2])\n"
                    "    emit([{'author': {'login': prs_by_num[num]['user']['login']}}])\n"
                    "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)/files.*', endpoint):\n"
                    "    num = int(endpoint.split('/')[-2])\n"
                    "    emit(prs_by_num[num]['files'])\n"
                    "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)/update-branch', endpoint) and method == 'PUT':\n"
                    "    num = int(endpoint.split('/')[-2])\n"
                    "    fields = {}\n"
                    "    i = idx + 1\n"
                    "    while i < len(args):\n"
                    "        if args[i] == '-f' and i + 1 < len(args):\n"
                    "            k, v = args[i + 1].split('=', 1)\n"
                    "            fields[k] = v\n"
                    "            i += 2\n"
                    "        else:\n"
                    "            i += 1\n"
                    "    log({'op': 'update_branch', 'pr': num, 'token': os.environ.get('GH_TOKEN', ''), 'fields': fields})\n"
                    "    if prs_by_num[num].get('post_update_sha'):\n"
                    "        new_sha = prs_by_num[num]['post_update_sha']\n"
                    "        def _upd(st):\n"
                    "            for p in st['prs']:\n"
                    "                if p['number'] == num:\n"
                    "                    p['head']['sha'] = new_sha\n"
                    "        _mutate_state(state_file, _upd)\n"
                    "elif '/actions/workflows/ci.yml/runs?branch=main' in endpoint:\n"
                    "    emit({'workflow_runs': []})\n"
                    "elif '/actions/workflows/' in endpoint and '/runs?' in endpoint:\n"
                    "    wf_name = endpoint.split('/actions/workflows/', 1)[1].split('/runs?', 1)[0]\n"
                    "    sha = _qs_get(endpoint, 'head_sha')\n"
                    "    pr_entry = prs_by_sha.get(sha)\n"
                    "    runs = (pr_entry.get('workflow_runs') or {}).get(wf_name, []) if pr_entry else []\n"
                    "    emit({'workflow_runs': runs})\n"
                    "elif '/compare/main...' in endpoint:\n"
                    "    sha = endpoint.split('...', 1)[1]\n"
                    "    emit({'behind_by': prs_by_sha[sha]['behind_by']})\n"
                    "elif endpoint == 'repos/baros4294/bistre/git/ref/heads/main':\n"
                    "    emit({'object': {'sha': state['main_sha']}})\n"
                    "else:\n"
                    "    raise SystemExit(f'unexpected gh api call: {method} {endpoint}')\n"
                )
                env = {
                    **os.environ,
                    "PATH": f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '')}",
                    "FAKE_GH_DIR": str(td_path),
                    "GH_TOKEN": "gh-default-token",
                    "UPDATE_BRANCH_TOKEN": update_token,
                    "REPO": "baros4294/bistre",
                    "EVENT_NAME": event_name,
                    "TESTED_SHA": tested_sha,
                    "INPUT_PR_NUMBER": "",
                }
                with _fake_gh_server(bin_dir, gh_stub_body):
                    proc = subprocess.run(["bash", "-c", script_src], env=env, capture_output=True, text=True, check=False)
                actions = (
                    [json.loads(line) for line in actions_log.read_text(encoding="utf-8").splitlines() if line.strip()]
                    if actions_log.exists()
                    else []
                )
                return proc, actions

        def make_scenario_pr(
            number: int,
            sha_char: str,
            *,
            state: str = "clean",
            behind_by: int = 0,
            user_login: str = "google-labs-stitch[bot]",
            head_ref: str | None = None,
            files: list[dict[str, str]] | None = None,
            gql_contexts: list[dict[str, object]] | None = None,
            workflow_runs: dict[str, list[dict[str, object]]] | None = None,
            post_update_sha: str | None = None,
        ) -> dict[str, object]:
            default_contexts: list[dict[str, object]] = [
                {
                    "__typename": "CheckRun",
                    "name": "CI Gate",
                    "status": "COMPLETED",
                    "conclusion": "SUCCESS",
                    "startedAt": "2026-12-22T20:00:00Z",
                    "completedAt": "2026-12-22T20:05:00Z",
                    "checkSuite": {"workflowRun": {"event": "workflow_dispatch", "workflow": {"name": "CI"}}},
                },
                {
                    "__typename": "CheckRun",
                    "name": "Analyze (rust)",
                    "status": "COMPLETED",
                    "conclusion": "SUCCESS",
                    "startedAt": "2026-12-22T20:00:00Z",
                    "completedAt": "2026-12-22T20:05:00Z",
                    "checkSuite": {"workflowRun": {"event": "workflow_dispatch", "workflow": {"name": "CodeQL"}}},
                },
            ]
            default_runs: dict[str, list[dict[str, object]]] = {
                "ci.yml": [
                    {
                        "id": number * 10 + 1,
                        "created_at": "2026-12-22T20:05:00Z",
                        "event": "workflow_dispatch",
                        "status": "completed",
                        "conclusion": "success",
                    }
                ],
                "codeql.yml": [
                    {
                        "id": number * 10 + 2,
                        "created_at": "2026-12-22T20:05:00Z",
                        "event": "workflow_dispatch",
                        "status": "completed",
                        "conclusion": "success",
                    }
                ],
                "mutants.yml": [],
            }
            pr: dict[str, object] = {
                "number": number,
                "state": "open",
                "draft": False,
                "title": f"fix: stitch pr {number}",
                "user": {"login": user_login},
                "base": {"ref": "main"},
                "head": {
                    "ref": head_ref if head_ref is not None else f"stitch/pr-{number}",
                    "sha": sha_char * 40,
                    "repo": {"full_name": "baros4294/bistre"},
                },
                "labels": [],
                "mergeable": True,
                "mergeable_state": state,
                "behind_by": behind_by,
                "files": files or [{"filename": "docs/example.md", "patch": "+ok"}],
                "gql_contexts": default_contexts if gql_contexts is None else gql_contexts,
                "workflow_runs": default_runs if workflow_runs is None else workflow_runs,
            }
            if post_update_sha is not None:
                pr["post_update_sha"] = post_update_sha
            return pr

        golden_ci_only_contexts: list[dict[str, object]] = [
            {
                "__typename": "CheckRun",
                "name": "CI Gate",
                "status": "COMPLETED",
                "conclusion": "SUCCESS",
                "startedAt": "2026-12-22T20:00:00Z",
                "completedAt": "2026-12-22T20:05:00Z",
                "checkSuite": {"workflowRun": {"event": "workflow_dispatch", "workflow": {"name": "CI"}}},
            }
        ]
        golden_ci_only_runs: dict[str, list[dict[str, object]]] = {
            "ci.yml": [
                {
                    "id": 901,
                    "created_at": "2026-12-22T20:05:00Z",
                    "event": "workflow_dispatch",
                    "status": "completed",
                    "conclusion": "success",
                }
            ],
            "codeql.yml": [],
            "mutants.yml": [],
        }
        golden_pr = make_scenario_pr(
            209,
            "9",
            user_login="github-actions[bot]",
            head_ref="chore/sync-linux-goldens-a1b2c3d",
            files=[{"filename": "apps/bistre_app/test/goldens/linux/chat_dark.png"}],
            gql_contexts=golden_ci_only_contexts,
            workflow_runs=golden_ci_only_runs,
        )
        stitch_no_codeql = make_scenario_pr(
            210,
            "a",
            gql_contexts=golden_ci_only_contexts,
            workflow_runs=golden_ci_only_runs,
        )
        stale_golden_pr = make_scenario_pr(
            211,
            "e",
            state="behind",
            behind_by=1,
            user_login="github-actions[bot]",
            head_ref="chore/sync-linux-goldens-1234567",
            files=[{"filename": "apps/bistre_app/test/goldens/linux/chat_dark.png"}],
            gql_contexts=golden_ci_only_contexts,
            workflow_runs=golden_ci_only_runs,
            post_update_sha="0" * 40,
        )
        golden_failed_codeql_contexts = golden_ci_only_contexts + [
            {
                "__typename": "CheckRun",
                "name": "CodeQL",
                "status": "COMPLETED",
                "conclusion": "FAILURE",
                "startedAt": "2026-12-22T20:00:00Z",
                "completedAt": "2026-12-22T20:05:00Z",
                "checkSuite": {"workflowRun": {"event": "pull_request", "workflow": {"name": "CodeQL"}}},
            }
        ]
        golden_failed_codeql_runs: dict[str, list[dict[str, object]]] = {
            "ci.yml": golden_ci_only_runs["ci.yml"],
            "codeql.yml": [
                {
                    "id": 902,
                    "created_at": "2026-12-22T20:05:00Z",
                    "event": "pull_request",
                    "status": "completed",
                    "conclusion": "failure",
                }
            ],
            "mutants.yml": [],
        }
        golden_failed_codeql_pr = make_scenario_pr(
            212,
            "f",
            user_login="github-actions[bot]",
            head_ref="chore/sync-linux-goldens-fedcba9",
            files=[{"filename": "apps/bistre_app/test/goldens/linux/chat_dark.png"}],
            gql_contexts=golden_failed_codeql_contexts,
            workflow_runs=golden_failed_codeql_runs,
        )

        (
            (proc1, actions1),
            (proc2, actions2),
            (proc3, actions3),
            (proc4, actions4),
            (proc4b, actions4b),
            (proc4c, actions4c),
            (proc5, actions5),
            (proc6_sched, actions6_sched),
            (proc6_wf, actions6_wf),
            (proc7_sched, actions7_sched),
            (proc7_wf, actions7_wf),
            (proc8, actions8),
            (proc9_sched, actions9_sched),
            (proc9_wf, actions9_wf),
        ) = _run_parallel(
            lambda fn: fn(),
            [
                lambda: run_scenario([make_scenario_pr(201, "1")], event_name="schedule"),
                lambda: run_scenario(
                    [
                        make_scenario_pr(
                            202,
                            "2",
                            workflow_runs={
                                "ci.yml": [
                                    {
                                        "id": 1,
                                        "created_at": "2026-12-22T20:05:00Z",
                                        "event": "workflow_dispatch",
                                        "status": "completed",
                                        "conclusion": "success",
                                    },
                                    {
                                        "id": 2,
                                        "created_at": "2026-12-22T20:10:00Z",
                                        "event": "pull_request",
                                        "status": "completed",
                                        "conclusion": "failure",
                                    },
                                ],
                                "codeql.yml": [
                                    {
                                        "id": 3,
                                        "created_at": "2026-12-22T20:05:00Z",
                                        "event": "push",
                                        "status": "completed",
                                        "conclusion": "success",
                                    }
                                ],
                                "mutants.yml": [],
                            },
                        )
                    ],
                    event_name="workflow_run",
                    tested_sha="2" * 40,
                ),
                lambda: run_scenario(
                    [
                        make_scenario_pr(
                            203,
                            "3",
                            state="behind",
                            behind_by=2,
                            files=[{"filename": "crates/bistre-storage/src/schema.rs", "patch": "+// ok"}],
                            workflow_runs={
                                "ci.yml": [
                                    {
                                        "id": 31,
                                        "created_at": "2026-12-22T20:05:00Z",
                                        "event": "pull_request",
                                        "status": "completed",
                                        "conclusion": "success",
                                    }
                                ],
                                "codeql.yml": [
                                    {
                                        "id": 32,
                                        "created_at": "2026-12-22T20:05:00Z",
                                        "event": "pull_request",
                                        "status": "completed",
                                        "conclusion": "success",
                                    }
                                ],
                                "mutants.yml": [
                                    {
                                        "id": 33,
                                        "created_at": "2026-12-22T20:05:00Z",
                                        "event": "pull_request",
                                        "status": "completed",
                                        "conclusion": "success",
                                    }
                                ],
                            },
                            post_update_sha="b" * 40,
                        ),
                        make_scenario_pr(204, "4", state="behind", behind_by=3),
                    ],
                    event_name="workflow_run",
                    tested_sha="3" * 40,
                    update_token="",
                ),
                lambda: run_scenario(
                    [
                        make_scenario_pr(205, "5", state="behind", behind_by=2, post_update_sha="c" * 40),
                        make_scenario_pr(206, "6", state="clean", behind_by=0),
                    ],
                    event_name="workflow_run",
                    tested_sha="5" * 40,
                    update_token="pat-update-token",
                ),
                lambda: run_scenario(
                    [
                        make_scenario_pr(205, "5", state="behind", behind_by=2, post_update_sha="c" * 40),
                        make_scenario_pr(206, "6", state="clean", behind_by=0),
                        make_scenario_pr(213, "c", state="clean", behind_by=0),
                    ],
                    event_name="workflow_run",
                    tested_sha="5" * 40,
                    update_token="pat-update-token",
                ),
                lambda: run_scenario(
                    [
                        make_scenario_pr(214, "4", state="clean", behind_by=0),
                        make_scenario_pr(215, "5", state="clean", behind_by=0, post_update_sha="d" * 40),
                    ],
                    event_name="workflow_run",
                    tested_sha="4" * 40,
                    update_token="",
                    advance_main_on_merge=True,
                ),
                lambda: run_scenario(
                    [
                        make_scenario_pr(207, "7", state="behind", behind_by=2, post_update_sha="d" * 40),
                        make_scenario_pr(
                            208,
                            "8",
                            state="blocked",
                            behind_by=0,
                            gql_contexts=[],
                            workflow_runs={
                                "ci.yml": [
                                    {
                                        "id": 88,
                                        "created_at": "2026-12-22T20:10:00Z",
                                        "event": "workflow_dispatch",
                                        "status": "queued",
                                        "conclusion": None,
                                    }
                                ],
                                "codeql.yml": [],
                                "mutants.yml": [],
                            },
                        ),
                    ],
                    event_name="schedule",
                    update_token="",
                ),
                lambda: run_scenario([golden_pr], event_name="schedule", tested_sha=""),
                lambda: run_scenario([golden_pr], event_name="workflow_run", tested_sha="9" * 40),
                lambda: run_scenario([stitch_no_codeql], event_name="schedule", tested_sha=""),
                lambda: run_scenario([stitch_no_codeql], event_name="workflow_run", tested_sha="a" * 40),
                lambda: run_scenario(
                    [stale_golden_pr], event_name="workflow_run", tested_sha="e" * 40, update_token=""
                ),
                lambda: run_scenario([golden_failed_codeql_pr], event_name="schedule", tested_sha=""),
                lambda: run_scenario([golden_failed_codeql_pr], event_name="workflow_run", tested_sha="f" * 40),
            ],
        )

        # 1. Schedule sweep accepts passing workflow_dispatch checks on exact head_sha and merges.
        self.assertEqual(proc1.returncode, 0, msg=proc1.stderr)
        self.assertEqual(
            actions1,
            [
                {"op": "merge", "pr": 201, "token": "gh-default-token"},
                {"op": "workflow_run", "args": ["ci.yml", "--repo", "baros4294/bistre", "--ref", "main"]},
            ],
        )

        # 2. Newer failing pull_request run overrides older passing workflow_dispatch run; untrusted push runs are ignored.
        self.assertEqual(proc2.returncode, 0, msg=proc2.stderr)
        self.assertEqual(actions2, [])

        # 3. Disjoint stale PRs (#203 mutants-touching + #204 docs-only) refresh in parallel via GITHUB_TOKEN fallback;
        # #203 dispatches all 3 workflows (post_update_sha advances) while #204 updates branch (no post_update_sha).
        self.assertEqual(proc3.returncode, 0, msg=proc3.stderr)
        update_ops = sorted(
            (a["pr"], a["token"], a["fields"]["expected_head_sha"])
            for a in actions3
            if a["op"] == "update_branch"
        )
        self.assertEqual(
            update_ops,
            [
                (203, "gh-default-token", "3" * 40),
                (204, "gh-default-token", "4" * 40),
            ],
        )
        wf_ops = [a["args"] for a in actions3 if a["op"] == "workflow_run"]
        self.assertEqual(
            wf_ops,
            [
                ["ci.yml", "--repo", "baros4294/bistre", "--ref", "stitch/pr-203"],
            ],
        )

        # 4. workflow_run on stale PR #205 sweeps queue, merges clean PR #206, dispatches main CI, and hands off by refreshing #205.
        self.assertEqual(proc4.returncode, 0, msg=proc4.stderr)
        self.assertEqual(
            actions4,
            [
                {"op": "merge", "pr": 206, "token": "gh-default-token"},
                {"op": "workflow_run", "args": ["ci.yml", "--repo", "baros4294/bistre", "--ref", "main"]},
                {
                    "op": "update_branch",
                    "pr": 205,
                    "token": "pat-update-token",
                    "fields": {"expected_head_sha": "5" * 40},
                },
            ],
        )

        # 4b. Post-merge handoff skips refresh when another eligible PR (besides the merged PR) is already fresh or actively testing.
        self.assertEqual(proc4b.returncode, 0, msg=proc4b.stderr)
        self.assertEqual(
            actions4b,
            [
                {"op": "merge", "pr": 206, "token": "gh-default-token"},
                {"op": "workflow_run", "args": ["ci.yml", "--repo", "baros4294/bistre", "--ref", "main"]},
            ],
        )
        self.assertIn("Queue serialization: PR #213", proc4b.stdout)

        # 4c. Post-merge handoff scans remaining green PRs after merging the first clean PR and refreshes the next stale candidate via GITHUB_TOKEN fallback.
        self.assertEqual(proc4c.returncode, 0, msg=proc4c.stderr)
        self.assertEqual(
            actions4c,
            [
                {"op": "merge", "pr": 214, "token": "gh-default-token"},
                {"op": "workflow_run", "args": ["ci.yml", "--repo", "baros4294/bistre", "--ref", "main"]},
                {
                    "op": "update_branch",
                    "pr": 215,
                    "token": "gh-default-token",
                    "fields": {"expected_head_sha": "5" * 40},
                },
                {"op": "workflow_run", "args": ["ci.yml", "--repo", "baros4294/bistre", "--ref", "stitch/pr-215"]},
            ],
        )

        # 5. Queue serialization skips update-branch when another refreshed PR has an active workflow_dispatch run.
        self.assertEqual(proc5.returncode, 0, msg=proc5.stderr)
        self.assertEqual(actions5, [])
        self.assertIn("Queue serialization: PR #208", proc5.stdout)

        # 6. Verified golden_sync PR with workflow_dispatch CI and no CodeQL merges on both schedule and workflow_run.
        for ev, proc, actions in (("schedule", proc6_sched, actions6_sched), ("workflow_run", proc6_wf, actions6_wf)):
            with self.subTest(golden_sync_event=ev):
                self.assertEqual(proc.returncode, 0, msg=proc.stderr)
                self.assertEqual(
                    actions,
                    [
                        {"op": "merge", "pr": 209, "token": "gh-default-token"},
                        {"op": "workflow_run", "args": ["ci.yml", "--repo", "baros4294/bistre", "--ref", "main"]},
                    ],
                )

        # 7. Stitch PR with passing CI merges even without CodeQL (CI-only automerge gating).
        for ev, proc, actions in (("schedule", proc7_sched, actions7_sched), ("workflow_run", proc7_wf, actions7_wf)):
            with self.subTest(stitch_missing_codeql_event=ev):
                self.assertEqual(proc.returncode, 0, msg=proc.stderr)
                self.assertEqual(
                    actions,
                    [
                        {"op": "merge", "pr": 210, "token": "gh-default-token"},
                        {"op": "workflow_run", "args": ["ci.yml", "--repo", "baros4294/bistre", "--ref", "main"]},
                    ],
                )

        # 8. Stale golden_sync PR refreshed via GITHUB_TOKEN fallback dispatches only ci.yml (no codeql.yml).
        self.assertEqual(proc8.returncode, 0, msg=proc8.stderr)
        self.assertEqual(
            actions8,
            [
                {
                    "op": "update_branch",
                    "pr": 211,
                    "token": "gh-default-token",
                    "fields": {"expected_head_sha": "e" * 40},
                },
                {
                    "op": "workflow_run",
                    "args": ["ci.yml", "--repo", "baros4294/bistre", "--ref", "chore/sync-linux-goldens-1234567"],
                },
            ],
        )

        # 9. Verified golden_sync PR with passing CI merges regardless of CodeQL (CI-only automerge gating).
        for ev, proc, actions in (("schedule", proc9_sched, actions9_sched), ("workflow_run", proc9_wf, actions9_wf)):
            with self.subTest(golden_sync_failed_codeql_event=ev):
                self.assertEqual(proc.returncode, 0, msg=proc.stderr)
                self.assertEqual(
                    actions,
                    [
                        {"op": "merge", "pr": 212, "token": "gh-default-token"},
                        {"op": "workflow_run", "args": ["ci.yml", "--repo", "baros4294/bistre", "--ref", "main"]},
                    ],
                )

    def test_stitch_automerge_disjoint_file_batching_and_solo_guardrails(self) -> None:
        if os.name == "nt":
            self.skipTest("bash workflow simulation runs on POSIX hosts")
        wf = (REPO_ROOT / ".github" / "workflows" / "stitch-automerge.yml").read_text(encoding="utf-8")
        marker = "        run: |\n"
        start = wf.index(marker) + len(marker)
        script_src = "\n".join(
            ln[10:] if ln.startswith(" " * 10) else ln for ln in wf[start:].splitlines()
        ) + "\n"

        def run_batch(
            prs: list[dict[str, object]],
            *,
            event_name: str = "schedule",
            tested_sha: str = "",
            update_token: str = "pat-update-token",
            fail_merge_prs: list[int] | None = None,
            advance_main_on_merge: bool = True,
            main_active_runs_by_sha: dict[str, list[dict[str, object]]] | None = None,
        ) -> tuple[subprocess.CompletedProcess[str], list[dict[str, object]]]:
            with tempfile.TemporaryDirectory() as td:
                td_path = pathlib.Path(td)
                bin_dir = td_path / "bin"
                bin_dir.mkdir()
                actions_log = td_path / "actions.jsonl"
                state_path = td_path / "state.json"
                state_path.write_text(
                    json.dumps(
                        {
                            "prs": prs,
                            "main_sha": "0" * 40,
                            "merge_seq": 0,
                            "fail_merge_prs": fail_merge_prs or [],
                            "advance_main_on_merge": advance_main_on_merge,
                            "main_active_runs_by_sha": main_active_runs_by_sha or {},
                        }
                    ),
                    encoding="utf-8",
                    newline="\n",
                )
                (td_path / "mutants.yml").write_text(
                    (REPO_ROOT / ".github" / "workflows" / "mutants.yml").read_text(encoding="utf-8"),
                    encoding="utf-8",
                )
                _write_sleep_stub(bin_dir)
                gh_stub_body = (
                    "args = sys.argv[1:]\n"
                    "td = os.environ['FAKE_GH_DIR']\n"
                    "state_file = os.path.join(td, 'state.json')\n"
                    "state = _load_state(state_file)\n"
                    "log_path = os.path.join(td, 'actions.jsonl')\n"
                    "def log(entry):\n"
                    "    _append_line(log_path, json.dumps(entry))\n"
                    "def emit(obj):\n"
                    "    _emit(obj, args)\n"
                    "if args[:2] == ['pr', 'merge']:\n"
                    "    merged_num = int(args[2])\n"
                    "    head_sha = args[args.index('--match-head-commit') + 1] if '--match-head-commit' in args else ''\n"
                    "    if merged_num in state['fail_merge_prs']:\n"
                    "        log({'op': 'merge_failed', 'pr': merged_num, 'head_sha': head_sha})\n"
                    "        sys.exit(1)\n"
                    "    log({'op': 'merge', 'pr': merged_num, 'head_sha': head_sha})\n"
                    "    if state.get('advance_main_on_merge'):\n"
                    "        def _adv(st):\n"
                    "            st['merge_seq'] += 1\n"
                    "            st['main_sha'] = f\"{st['merge_seq']:040x}\"\n"
                    "            for p in st['prs']:\n"
                    "                if p['number'] != merged_num:\n"
                    "                    p['behind_by'] = p['behind_by'] + 1\n"
                    "        _mutate_state(state_file, _adv)\n"
                    "    sys.exit(0)\n"
                    "if args[:2] == ['workflow', 'run']:\n"
                    "    log({'op': 'workflow_run', 'args': args[2:], 'main_sha': state['main_sha']})\n"
                    "    sys.exit(0)\n"
                    "if args[:2] == ['api', 'graphql']:\n"
                    "    gql_nodes = []\n"
                    "    for p in state['prs']:\n"
                    "        gql_nodes.append({\n"
                    "            'number': p['number'],\n"
                    "            'state': 'OPEN',\n"
                    "            'title': p['title'],\n"
                    "            'isDraft': False,\n"
                    "            'baseRefName': 'main',\n"
                    "            'headRefName': p['head']['ref'],\n"
                    "            'headRefOid': p['head']['sha'],\n"
                    "            'headRepository': {'nameWithOwner': 'baros4294/bistre'},\n"
                    "            'author': {'__typename': 'Bot', 'login': 'google-labs-stitch'},\n"
                    "            'labels': {'nodes': []},\n"
                    "            'mergeable': 'MERGEABLE',\n"
                    "            'mergeStateStatus': p['mergeable_state'].upper(),\n"
                    "            'commits': {'totalCount': 1, 'nodes': [{'commit': {'author': {'name': 'google-labs-stitch[bot]', 'email': '315546542+google-labs-stitch[bot]@users.noreply.github.com', 'user': None}}}]},\n"
                    "            'headCommit': {'nodes': [{'commit': {'statusCheckRollup': {'contexts': {'nodes': [\n"
                    "                {'__typename': 'CheckRun', 'name': 'CI Gate', 'status': 'COMPLETED', 'conclusion': 'SUCCESS', 'startedAt': '2026-12-22T20:00:00Z', 'completedAt': '2026-12-22T20:05:00Z', 'checkSuite': {'workflowRun': {'event': 'pull_request', 'workflow': {'name': 'CI'}}}},\n"
                    "                {'__typename': 'CheckRun', 'name': 'Analyze (rust)', 'status': 'COMPLETED', 'conclusion': 'SUCCESS', 'startedAt': '2026-12-22T20:00:00Z', 'completedAt': '2026-12-22T20:05:00Z', 'checkSuite': {'workflowRun': {'event': 'pull_request', 'workflow': {'name': 'CodeQL'}}}},\n"
                    "            ]}}}}]},\n"
                    "        })\n"
                    "    emit({'data': {'repository': {'pullRequests': {'pageInfo': {'hasNextPage': False, 'endCursor': None}, 'nodes': gql_nodes}}}})\n"
                    "    sys.exit(0)\n"
                    "assert args and args[0] == 'api', args\n"
                    "method = 'GET'\n"
                    "idx = 1\n"
                    "while idx < len(args):\n"
                    "    if args[idx] == '-X':\n"
                    "        method = args[idx + 1]\n"
                    "        idx += 2\n"
                    "    elif args[idx] in ('-H', '--header'):\n"
                    "        idx += 2\n"
                    "    else:\n"
                    "        break\n"
                    "endpoint = args[idx]\n"
                    "if '/contents/.github/workflows/mutants.yml?ref=main' in endpoint:\n"
                    "    sys.stdout.write(pathlib.Path(td, 'mutants.yml').read_text(encoding='utf-8'))\n"
                    "    sys.exit(0)\n"
                    "prs_by_num = {p['number']: p for p in state['prs']}\n"
                    "prs_by_sha = {p['head']['sha']: p for p in state['prs']}\n"
                    "m_commits = re.fullmatch(r'repos/baros4294/bistre/commits/([0-9a-f]{40})/pulls', endpoint)\n"
                    "if m_commits:\n"
                    "    sha = m_commits.group(1)\n"
                    "    emit([p for p in state['prs'] if p['head']['sha'] == sha])\n"
                    "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)', endpoint):\n"
                    "    emit(prs_by_num[int(endpoint.rsplit('/', 1)[1])])\n"
                    "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)/commits.*', endpoint):\n"
                    "    emit([{'author': {'login': 'google-labs-stitch[bot]'}}])\n"
                    "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)/files.*', endpoint):\n"
                    "    num = int(endpoint.split('/')[-2])\n"
                    "    emit(prs_by_num[num]['files'])\n"
                    "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)/update-branch', endpoint) and method == 'PUT':\n"
                    "    num = int(endpoint.split('/')[-2])\n"
                    "    fields = {}\n"
                    "    i = idx + 1\n"
                    "    while i < len(args):\n"
                    "        if args[i] == '-f' and i + 1 < len(args):\n"
                    "            k, v = args[i + 1].split('=', 1)\n"
                    "            fields[k] = v\n"
                    "            i += 2\n"
                    "        else:\n"
                    "            i += 1\n"
                    "    log({'op': 'update_branch', 'pr': num, 'token': os.environ.get('GH_TOKEN', ''), 'fields': fields})\n"
                    "elif '/actions/workflows/ci.yml/runs?branch=main' in endpoint:\n"
                    "    sha = _qs_get(endpoint, 'head_sha')\n"
                    "    log({'op': 'check_main_ci', 'head_sha': sha})\n"
                    "    emit({'workflow_runs': state['main_active_runs_by_sha'].get(sha, [])})\n"
                    "elif '/actions/workflows/mutants.yml/runs?' in endpoint:\n"
                    "    emit({'workflow_runs': []})\n"
                    "elif '/actions/workflows/' in endpoint and '/runs?' in endpoint:\n"
                    "    emit({'workflow_runs': [{'created_at': '2026-12-22T20:05:00Z', 'event': 'pull_request', 'status': 'completed', 'conclusion': 'success'}]})\n"
                    "elif '/compare/main...' in endpoint:\n"
                    "    sha = endpoint.split('...', 1)[1]\n"
                    "    emit({'behind_by': prs_by_sha[sha]['behind_by']})\n"
                    "elif endpoint == 'repos/baros4294/bistre/git/ref/heads/main':\n"
                    "    emit({'object': {'sha': state['main_sha']}})\n"
                    "else:\n"
                    "    raise SystemExit(f'unexpected gh api call: {method} {endpoint}')\n"
                )
                env = {
                    **os.environ,
                    "PATH": f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '')}",
                    "FAKE_GH_DIR": str(td_path),
                    "GH_TOKEN": "gh-default-token",
                    "UPDATE_BRANCH_TOKEN": update_token,
                    "REPO": "baros4294/bistre",
                    "EVENT_NAME": event_name,
                    "TESTED_SHA": tested_sha,
                    "INPUT_PR_NUMBER": "",
                }
                with _fake_gh_server(bin_dir, gh_stub_body):
                    proc = subprocess.run(["bash", "-c", script_src], env=env, capture_output=True, text=True, check=False)
                actions = (
                    [json.loads(line) for line in actions_log.read_text(encoding="utf-8").splitlines() if line.strip()]
                    if actions_log.exists()
                    else []
                )
                return proc, actions

        def make_batch_pr(
            number: int,
            files: list[dict[str, str]],
            *,
            state: str = "clean",
            behind_by: int = 0,
            changed_files: int | None = None,
        ) -> dict[str, object]:
            pr: dict[str, object] = {
                "number": number,
                "state": "open",
                "draft": False,
                "title": f"fix: batch pr {number}",
                "user": {"login": "google-labs-stitch[bot]"},
                "base": {"ref": "main"},
                "head": {
                    "ref": f"stitch/pr-{number}",
                    "sha": f"{number:040x}",
                    "repo": {"full_name": "baros4294/bistre"},
                },
                "labels": [],
                "mergeable": True,
                "mergeable_state": state,
                "behind_by": behind_by,
                "changed_files": len(files) if changed_files is None else changed_files,
                "files": files,
            }
            return pr

        # 1-5. Run all independent e2e batching scenarios in parallel, and directly verify all 7 solo-only
        # classifier rules against the extracted workflow Python block.
        twenty_one_disjoint = [
            make_batch_pr(300 + i, [{"filename": f"docs/batch_{i}.md", "patch": "+ok"}])
            for i in range(1, 22)
        ]
        overlap_prs = [
            make_batch_pr(311, [{"filename": "docs/shared.md", "patch": "+a"}]),
            make_batch_pr(312, [{"filename": "docs/shared.md", "patch": "+b"}]),
            make_batch_pr(
                313,
                [
                    {
                        "filename": "docs/renamed.md",
                        "previous_filename": "docs/shared.md",
                        "status": "renamed",
                        "patch": "+c",
                    }
                ],
            ),
            make_batch_pr(314, [{"filename": "docs/independent.md", "patch": "+d"}]),
        ]
        solo_cases: list[tuple[str, list[dict[str, str]], int | None]] = [
            ("workflow", [{"filename": ".github/workflows/ci.yml", "patch": "+# ok"}], None),
            ("cargo_toml", [{"filename": "Cargo.toml", "patch": "+# dep comment"}], None),
            ("cargo_lock", [{"filename": "Cargo.lock", "patch": "+# lock"}], None),
            ("pubspec", [{"filename": "apps/bistre_app/pubspec.yaml", "patch": "+# dep"}], None),
            ("justfile", [{"filename": "justfile", "patch": "+# recipe"}], None),
            (
                "removed_shared_config",
                [{"filename": "clippy.toml", "status": "removed", "patch": "-x = 1"}],
                None,
            ),
            (
                "truncated_file_list",
                [{"filename": "docs/partial_1.md", "patch": "+ok"}],
                5,
            ),
        ]

        # Directly verify all 7 solo_cases (plus a non-solo control) against the extracted eval classifier block.
        eval_marker = 'python3 - "$pr_file" "$files_file" "$eval_file" "$eval_kind" "$number" "$head_sha" "$head_ref" "$is_golden_sync" <<\'PY\'\n'
        self.assertIn(eval_marker, script_src)
        eval_py_src = script_src.split(eval_marker, 1)[1].split("\nPY\n", 1)[0]
        eval_code = compile(eval_py_src, "<stitch-automerge-eval>", "exec")
        with tempfile.TemporaryDirectory() as eval_td:
            eval_td_path = pathlib.Path(eval_td)
            pr_json_path = eval_td_path / "pr.json"
            files_json_path = eval_td_path / "files.json"
            eval_out_path = eval_td_path / "eval.json"
            orig_argv = sys.argv
            try:
                for label, solo_files, changed_files_override in [
                    *solo_cases,
                    ("non_solo_control", [{"filename": "docs/other.md", "patch": "+ok"}], None),
                ]:
                    pr_obj = make_batch_pr(320, solo_files, changed_files=changed_files_override)
                    pr_json_path.write_text(json.dumps(pr_obj), encoding="utf-8")
                    files_json_path.write_text(json.dumps(solo_files), encoding="utf-8")
                    if eval_out_path.exists():
                        eval_out_path.unlink()
                    sys.argv = [
                        "<stitch-automerge-eval>",
                        str(pr_json_path),
                        str(files_json_path),
                        str(eval_out_path),
                        "ready",
                        "320",
                        f"{320:040x}",
                        "stitch/pr-320",
                        "0",
                    ]
                    exec(eval_code, {"__name__": "__main__"})
                    result_obj = json.loads(eval_out_path.read_text(encoding="utf-8"))
                    with self.subTest(solo_classifier=label):
                        if label == "non_solo_control":
                            self.assertEqual(result_obj["solo_reason"], "")
                        else:
                            self.assertTrue(result_obj["solo_reason"], f"expected solo_reason for {label}")
            finally:
                sys.argv = orig_argv

        # Run representative solo_first / solo_second e2e bash simulations alongside Cases 1, 2, 4, and 5 in parallel.
        e2e_solo_cases = [c for c in solo_cases if c[0] in {"workflow", "cargo_toml", "truncated_file_list"}]
        e2e_tasks: list[tuple[str, object]] = [
            ("case1_disjoint", lambda: run_batch(twenty_one_disjoint)),
            ("case2_overlap", lambda: run_batch(overlap_prs)),
            *[
                (
                    f"solo_first:{label}",
                    (
                        lambda sf=solo_files, cf=changed_files_override: run_batch(
                            [
                                make_batch_pr(321, sf, changed_files=cf),
                                make_batch_pr(322, [{"filename": "docs/other.md", "patch": "+ok"}]),
                            ]
                        )
                    ),
                )
                for label, solo_files, changed_files_override in e2e_solo_cases
            ],
            *[
                (
                    f"solo_second:{label}",
                    (
                        lambda sf=solo_files, cf=changed_files_override: run_batch(
                            [
                                make_batch_pr(323, [{"filename": "docs/first.md", "patch": "+ok"}]),
                                make_batch_pr(324, sf, changed_files=cf),
                                make_batch_pr(325, [{"filename": "docs/third.md", "patch": "+ok"}]),
                            ]
                        )
                    ),
                )
                for label, solo_files, changed_files_override in e2e_solo_cases
            ],
            (
                "case4_mid_batch_fail",
                lambda: run_batch(
                    [
                        make_batch_pr(331, [{"filename": "docs/m1.md", "patch": "+1"}]),
                        make_batch_pr(332, [{"filename": "docs/m2.md", "patch": "+2"}]),
                        make_batch_pr(333, [{"filename": "docs/m3.md", "patch": "+3"}]),
                        make_batch_pr(334, [{"filename": "docs/m4.md", "patch": "+4"}], state="behind", behind_by=2),
                    ],
                    fail_merge_prs=[332],
                ),
            ),
            (
                "case5_coalesce_main_ci",
                lambda: run_batch(
                    [
                        make_batch_pr(341, [{"filename": "docs/c1.md", "patch": "+1"}]),
                        make_batch_pr(342, [{"filename": "docs/c2.md", "patch": "+2"}]),
                        make_batch_pr(343, [{"filename": "docs/c3.md", "patch": "+3"}], state="behind", behind_by=2),
                    ],
                    advance_main_on_merge=False,
                    main_active_runs_by_sha={"0" * 40: [{"id": 777, "status": "in_progress"}]},
                ),
            ),
        ]
        e2e_results = dict(zip([name for name, _ in e2e_tasks], _run_parallel(lambda item: item[1](), e2e_tasks)))

        # 1. Disjoint-file batching merges up to cap of 20 PRs, dispatches main CI once at final main SHA, and refreshes #321.
        proc, actions = e2e_results["case1_disjoint"]
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertEqual(
            actions,
            [
                *[{"op": "merge", "pr": 300 + i, "head_sha": f"{300 + i:040x}"} for i in range(1, 21)],
                {"op": "check_main_ci", "head_sha": f"{20:040x}"},
                {
                    "op": "workflow_run",
                    "args": ["ci.yml", "--repo", "baros4294/bistre", "--ref", "main"],
                    "main_sha": f"{20:040x}",
                },
                {
                    "op": "update_branch",
                    "pr": 321,
                    "token": "pat-update-token",
                    "fields": {"expected_head_sha": f"{321:040x}"},
                },
            ],
        )

        # 2. Overlapping-file exclusion (direct filename and rename previous_filename) skips overlapping PRs while batching disjoint ones.
        proc, actions = e2e_results["case2_overlap"]
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertEqual(
            actions,
            [
                {"op": "merge", "pr": 311, "head_sha": f"{311:040x}"},
                {"op": "merge", "pr": 314, "head_sha": f"{314:040x}"},
                {"op": "check_main_ci", "head_sha": f"{2:040x}"},
                {
                    "op": "workflow_run",
                    "args": ["ci.yml", "--repo", "baros4294/bistre", "--ref", "main"],
                    "main_sha": f"{2:040x}",
                },
                {
                    "op": "update_branch",
                    "pr": 312,
                    "token": "pat-update-token",
                    "fields": {"expected_head_sha": f"{312:040x}"},
                },
            ],
        )

        # 3. Solo-only guardrails e2e: solo PR first stops batching; solo PR after non-solo PR is skipped and refreshed for next sweep.
        for label, _, _ in e2e_solo_cases:
            proc, actions = e2e_results[f"solo_first:{label}"]
            with self.subTest(solo_first=label):
                self.assertEqual(proc.returncode, 0, msg=proc.stderr)
                self.assertEqual(
                    actions,
                    [
                        {"op": "merge", "pr": 321, "head_sha": f"{321:040x}"},
                        {"op": "check_main_ci", "head_sha": f"{1:040x}"},
                        {
                            "op": "workflow_run",
                            "args": ["ci.yml", "--repo", "baros4294/bistre", "--ref", "main"],
                            "main_sha": f"{1:040x}",
                        },
                        {
                            "op": "update_branch",
                            "pr": 322,
                            "token": "pat-update-token",
                            "fields": {"expected_head_sha": f"{322:040x}"},
                        },
                    ],
                )
            proc, actions = e2e_results[f"solo_second:{label}"]
            with self.subTest(solo_second=label):
                self.assertEqual(proc.returncode, 0, msg=proc.stderr)
                if label == "workflow":
                    # Non-release .github/workflows/ PRs are prioritized ahead of regular feature PRs
                    # while strictly preserving solo-only merge isolation.
                    self.assertEqual(
                        actions[:3],
                        [
                            {"op": "merge", "pr": 324, "head_sha": f"{324:040x}"},
                            {"op": "check_main_ci", "head_sha": f"{1:040x}"},
                            {
                                "op": "workflow_run",
                                "args": ["ci.yml", "--repo", "baros4294/bistre", "--ref", "main"],
                                "main_sha": f"{1:040x}",
                            },
                        ],
                    )
                    self.assertEqual(
                        sorted(a["pr"] for a in actions[3:] if a["op"] == "update_branch"),
                        [323, 325],
                    )
                else:
                    self.assertEqual(
                        actions,
                        [
                            {"op": "merge", "pr": 323, "head_sha": f"{323:040x}"},
                            {"op": "merge", "pr": 325, "head_sha": f"{325:040x}"},
                            {"op": "check_main_ci", "head_sha": f"{2:040x}"},
                            {
                                "op": "workflow_run",
                                "args": ["ci.yml", "--repo", "baros4294/bistre", "--ref", "main"],
                                "main_sha": f"{2:040x}",
                            },
                            {
                                "op": "update_branch",
                                "pr": 324,
                                "token": "pat-update-token",
                                "fields": {"expected_head_sha": f"{324:040x}"},
                            },
                        ],
                    )

        # 4. Graceful stop on mid-batch merge failure: #331 merges, #332 fails, #333 is not attempted;
        # main CI dispatches once and all 3 disjoint remaining stale PRs (#332, #333, #334) refresh in parallel.
        proc, actions = e2e_results["case4_mid_batch_fail"]
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertEqual(
            actions[:4],
            [
                {"op": "merge", "pr": 331, "head_sha": f"{331:040x}"},
                {"op": "merge_failed", "pr": 332, "head_sha": f"{332:040x}"},
                {"op": "check_main_ci", "head_sha": f"{1:040x}"},
                {
                    "op": "workflow_run",
                    "args": ["ci.yml", "--repo", "baros4294/bistre", "--ref", "main"],
                    "main_sha": f"{1:040x}",
                },
            ],
        )
        refreshed = sorted(
            (a["pr"], a["token"], a["fields"]["expected_head_sha"])
            for a in actions[4:]
            if a["op"] == "update_branch"
        )
        self.assertEqual(
            refreshed,
            [
                (332, "pat-update-token", f"{332:040x}"),
                (333, "pat-update-token", f"{333:040x}"),
                (334, "pat-update-token", f"{334:040x}"),
            ],
        )

        # 5. queue_has_fresh_or_active_pr excludes ALL merged PRs even when cached GraphQL still lists them CLEAN,
        # and coalesces main CI against the final main SHA.
        proc, actions = e2e_results["case5_coalesce_main_ci"]
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertEqual(
            actions,
            [
                {"op": "merge", "pr": 341, "head_sha": f"{341:040x}"},
                {"op": "merge", "pr": 342, "head_sha": f"{342:040x}"},
                {"op": "check_main_ci", "head_sha": "0" * 40},
                {
                    "op": "update_branch",
                    "pr": 343,
                    "token": "pat-update-token",
                    "fields": {"expected_head_sha": f"{343:040x}"},
                },
            ],
        )
        self.assertIn("skipping duplicate workflow_dispatch", proc.stdout)

    def test_stitch_automerge_parallel_batch_refresh_coalescing_and_early_stop(self) -> None:
        if os.name == "nt":
            self.skipTest("bash workflow simulation runs on POSIX hosts")
        import datetime

        wf = (REPO_ROOT / ".github" / "workflows" / "stitch-automerge.yml").read_text(encoding="utf-8")
        marker = "        run: |\n"
        start = wf.index(marker) + len(marker)
        script_src = "\n".join(
            ln[10:] if ln.startswith(" " * 10) else ln for ln in wf[start:].splitlines()
        ) + "\n"

        def run_opt(
            prs: list[dict[str, object]],
            *,
            event_name: str = "schedule",
            tested_sha: str = "",
            wf_conclusion: str = "success",
            update_token: str = "pat-update-token",
        ) -> tuple[subprocess.CompletedProcess[str], list[dict[str, object]], list[str]]:
            with tempfile.TemporaryDirectory() as td:
                td_path = pathlib.Path(td)
                bin_dir = td_path / "bin"
                bin_dir.mkdir()
                actions_log = td_path / "actions.jsonl"
                api_log = td_path / "api_calls.log"
                state_path = td_path / "state.json"
                state_path.write_text(
                    json.dumps({"prs": prs, "main_sha": "f" * 40}),
                    encoding="utf-8",
                    newline="\n",
                )
                (td_path / "mutants.yml").write_text(
                    (REPO_ROOT / ".github" / "workflows" / "mutants.yml").read_text(encoding="utf-8"),
                    encoding="utf-8",
                )
                _write_sleep_stub(bin_dir)
                gh_stub_body = (
                    "args = sys.argv[1:]\n"
                    "td = os.environ['FAKE_GH_DIR']\n"
                    "state_file = os.path.join(td, 'state.json')\n"
                    "state = _load_state(state_file)\n"
                    "def log_action(entry):\n"
                    "    _append_line(os.path.join(td, 'actions.jsonl'), json.dumps(entry))\n"
                    "def log_api(line):\n"
                    "    _append_line(os.path.join(td, 'api_calls.log'), line)\n"
                    "def emit(obj):\n"
                    "    _emit(obj, args)\n"
                    "if args[:2] == ['pr', 'merge']:\n"
                    "    merged_num = int(args[2])\n"
                    "    log_action({'op': 'merge', 'pr': merged_num})\n"
                    "    def _adv(st):\n"
                    "        for p in st['prs']:\n"
                    "            if p['number'] != merged_num:\n"
                    "                p['behind_by'] = int(p.get('behind_by', 0)) + 1\n"
                    "    _mutate_state(state_file, _adv)\n"
                    "    sys.exit(0)\n"
                    "if args[:2] == ['workflow', 'run']:\n"
                    "    log_action({'op': 'workflow_run', 'args': args[2:]})\n"
                    "    sys.exit(0)\n"
                    "if args[:2] == ['api', 'graphql']:\n"
                    "    log_api('graphql')\n"
                    "    gql_nodes = []\n"
                    "    for p in state['prs']:\n"
                    "        gql_commits = p.get('gql_commits') or [{'commit': {'author': {'name': 'google-labs-stitch[bot]', 'email': '315546542+google-labs-stitch[bot]@users.noreply.github.com', 'user': None}}}]\n"
                    "        gql_nodes.append({\n"
                    "            'number': p['number'],\n"
                    "            'state': 'OPEN',\n"
                    "            'title': p['title'],\n"
                    "            'isDraft': False,\n"
                    "            'baseRefName': 'main',\n"
                    "            'headRefName': p['head']['ref'],\n"
                    "            'headRefOid': p['head']['sha'],\n"
                    "            'headRepository': {'nameWithOwner': 'baros4294/bistre'},\n"
                    "            'author': {'__typename': 'Bot', 'login': 'google-labs-stitch'},\n"
                    "            'labels': {'nodes': []},\n"
                    "            'mergeable': 'MERGEABLE',\n"
                    "            'mergeStateStatus': p['mergeable_state'].upper(),\n"
                    "            'commits': {'totalCount': len(gql_commits), 'nodes': gql_commits},\n"
                    "            'headCommit': {'nodes': [{'commit': {'statusCheckRollup': {'contexts': {'nodes': p['gql_contexts']}}}}]},\n"
                    "        })\n"
                    "    emit({'data': {'repository': {'pullRequests': {'pageInfo': {'hasNextPage': False, 'endCursor': None}, 'nodes': gql_nodes}}}})\n"
                    "    sys.exit(0)\n"
                    "method = 'GET'\n"
                    "idx = 1\n"
                    "while idx < len(args):\n"
                    "    if args[idx] == '-X':\n"
                    "        method = args[idx + 1]\n"
                    "        idx += 2\n"
                    "    elif args[idx] in ('-H', '--header'):\n"
                    "        idx += 2\n"
                    "    else:\n"
                    "        break\n"
                    "endpoint = args[idx]\n"
                    "log_api(f'{method} {endpoint}')\n"
                    "if '/contents/.github/workflows/mutants.yml?ref=main' in endpoint:\n"
                    "    sys.stdout.write(pathlib.Path(td, 'mutants.yml').read_text(encoding='utf-8'))\n"
                    "    sys.exit(0)\n"
                    "prs_by_num = {p['number']: p for p in state['prs']}\n"
                    "prs_by_sha = {p['head']['sha']: p for p in state['prs']}\n"
                    "m_commits = re.fullmatch(r'repos/baros4294/bistre/commits/([0-9a-f]{40})/pulls', endpoint)\n"
                    "if m_commits:\n"
                    "    sha = m_commits.group(1)\n"
                    "    emit([p for p in state['prs'] if p['head']['sha'] == sha])\n"
                    "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)', endpoint):\n"
                    "    emit(prs_by_num[int(endpoint.rsplit('/', 1)[1])])\n"
                    "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)/commits.*', endpoint):\n"
                    "    emit([{'author': {'login': 'google-labs-stitch[bot]'}}])\n"
                    "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)/files.*', endpoint):\n"
                    "    num = int(endpoint.split('/')[-2])\n"
                    "    emit(prs_by_num[num]['files'])\n"
                    "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)/update-branch', endpoint) and method == 'PUT':\n"
                    "    num = int(endpoint.split('/')[-2])\n"
                    "    log_action({'op': 'update_branch', 'pr': num, 'token': os.environ.get('GH_TOKEN', '')})\n"
                    "    if prs_by_num[num].get('post_update_sha'):\n"
                    "        new_sha = prs_by_num[num]['post_update_sha']\n"
                    "        def _upd(st):\n"
                    "            for p in st['prs']:\n"
                    "                if p['number'] == num:\n"
                    "                    p['head']['sha'] = new_sha\n"
                    "        _mutate_state(state_file, _upd)\n"
                    "elif '/actions/workflows/ci.yml/runs?branch=main' in endpoint:\n"
                    "    emit({'workflow_runs': []})\n"
                    "elif '/actions/workflows/' in endpoint and '/runs?' in endpoint:\n"
                    "    m_wf = re.search(r'/actions/workflows/([^/]+)/runs\\?head_sha=([0-9a-f]{40})', endpoint)\n"
                    "    if m_wf and m_wf.group(2) in prs_by_sha and 'workflow_runs' in prs_by_sha[m_wf.group(2)]:\n"
                    "        emit({'workflow_runs': prs_by_sha[m_wf.group(2)]['workflow_runs'].get(m_wf.group(1), [])})\n"
                    "    elif '/actions/workflows/mutants.yml/runs?' in endpoint:\n"
                    "        emit({'workflow_runs': []})\n"
                    "    else:\n"
                    "        emit({'workflow_runs': [{'created_at': '2026-12-22T20:05:00Z', 'event': 'pull_request', 'status': 'completed', 'conclusion': 'success'}]})\n"
                    "elif '/compare/main...' in endpoint:\n"
                    "    sha = endpoint.split('...', 1)[1]\n"
                    "    emit({'behind_by': prs_by_sha[sha]['behind_by']})\n"
                    "elif endpoint == 'repos/baros4294/bistre/git/ref/heads/main':\n"
                    "    emit({'object': {'sha': state['main_sha']}})\n"
                    "else:\n"
                    "    raise SystemExit(f'unexpected gh api call: {method} {endpoint}')\n"
                )
                env = {
                    **os.environ,
                    "PATH": f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '')}",
                    "FAKE_GH_DIR": str(td_path),
                    "GH_TOKEN": "gh-default-token",
                    "UPDATE_BRANCH_TOKEN": update_token,
                    "REPO": "baros4294/bistre",
                    "EVENT_NAME": event_name,
                    "TESTED_SHA": tested_sha,
                    "WORKFLOW_RUN_CONCLUSION": wf_conclusion,
                    "INPUT_PR_NUMBER": "",
                }
                with _fake_gh_server(bin_dir, gh_stub_body):
                    proc = subprocess.run(["bash", "-c", script_src], env=env, capture_output=True, text=True, check=False)
                actions = (
                    [json.loads(line) for line in actions_log.read_text(encoding="utf-8").splitlines() if line.strip()]
                    if actions_log.exists()
                    else []
                )
                api_calls = api_log.read_text(encoding="utf-8").splitlines() if api_log.exists() else []
                return proc, actions, api_calls

        def make_opt_pr(
            number: int,
            files: list[dict[str, str]],
            *,
            state: str = "behind",
            behind_by: int = 2,
            ci_status: str = "COMPLETED",
            ci_conclusion: str | None = "SUCCESS",
            started_at: str | None = "2026-12-22T20:00:00Z",
            post_update_sha: str | None = None,
            gql_commits: list[dict[str, object]] | None = None,
            workflow_runs: dict[str, list[dict[str, object]]] | None = None,
        ) -> dict[str, object]:
            contexts: list[dict[str, object]] = [
                {
                    "__typename": "CheckRun",
                    "name": "CI Gate",
                    "status": ci_status,
                    "conclusion": ci_conclusion,
                    "startedAt": started_at,
                    "completedAt": started_at if ci_status == "COMPLETED" else None,
                    "checkSuite": {"workflowRun": {"event": "pull_request", "workflow": {"name": "CI"}}},
                },
                {
                    "__typename": "CheckRun",
                    "name": "Analyze (rust)",
                    "status": "COMPLETED",
                    "conclusion": "SUCCESS",
                    "startedAt": started_at,
                    "completedAt": started_at,
                    "checkSuite": {"workflowRun": {"event": "pull_request", "workflow": {"name": "CodeQL"}}},
                },
            ]
            pr: dict[str, object] = {
                "number": number,
                "state": "open",
                "draft": False,
                "title": f"fix: pr {number}",
                "user": {"login": "google-labs-stitch[bot]"},
                "base": {"ref": "main"},
                "head": {
                    "ref": f"stitch/pr-{number}",
                    "sha": f"{number:040x}",
                    "repo": {"full_name": "baros4294/bistre"},
                },
                "labels": [],
                "mergeable": True,
                "mergeable_state": state,
                "behind_by": behind_by,
                "changed_files": len(files),
                "files": files,
                "gql_contexts": contexts,
            }
            if post_update_sha is not None:
                pr["post_update_sha"] = post_update_sha
            if gql_commits is not None:
                pr["gql_commits"] = gql_commits
            if workflow_runs is not None:
                pr["workflow_runs"] = workflow_runs
            return pr

        forty_five_stale = [
            make_opt_pr(400 + i, [{"filename": f"docs/stale_{i}.md", "patch": "+ok"}])
            for i in range(1, 46)
        ]
        solo_first = [
            make_opt_pr(451, [{"filename": "justfile", "patch": "+# solo"}]),
            make_opt_pr(452, [{"filename": "docs/a.md", "patch": "+a"}]),
            make_opt_pr(453, [{"filename": "docs/b.md", "patch": "+b"}]),
        ]
        solo_and_overlap = [
            make_opt_pr(461, [{"filename": "docs/shared.md", "patch": "+1"}]),
            make_opt_pr(462, [{"filename": "Cargo.toml", "patch": "+# solo"}]),
            make_opt_pr(463, [{"filename": "docs/shared.md", "patch": "+2"}]),
            make_opt_pr(464, [{"filename": "docs/unique.md", "patch": "+3"}]),
        ]
        mixed_queue = [
            make_opt_pr(500 + i, [{"filename": f"docs/old_{i}.md", "patch": "+ok"}], state="behind", behind_by=2)
            for i in range(1, 21)
        ] + [
            make_opt_pr(541, [{"filename": "docs/clean_1.md", "patch": "+ok"}], state="clean", behind_by=0),
            make_opt_pr(542, [{"filename": "docs/clean_2.md", "patch": "+ok"}], state="clean", behind_by=0),
        ]
        recent_ts = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(minutes=2)).strftime(
            "%Y-%m-%dT%H:%M:%SZ"
        )
        coalesce_prs = [
            make_opt_pr(601, [{"filename": "docs/c1.md", "patch": "+1"}], state="clean", behind_by=0),
            make_opt_pr(
                602,
                [{"filename": "docs/c2.md", "patch": "+2"}],
                state="blocked",
                behind_by=0,
                ci_status="IN_PROGRESS",
                ci_conclusion=None,
                started_at=recent_ts,
            ),
            make_opt_pr(611, [{"filename": "docs/s1.md", "patch": "+11"}], state="behind", behind_by=2),
            make_opt_pr(612, [{"filename": "docs/s2.md", "patch": "+12"}], state="behind", behind_by=2),
        ]
        failed_sibling_prs = [
            make_opt_pr(601, [{"filename": "docs/c1.md", "patch": "+1"}], state="clean", behind_by=0),
            make_opt_pr(
                602,
                [{"filename": "docs/c2.md", "patch": "+2"}],
                state="blocked",
                behind_by=0,
                ci_status="COMPLETED",
                ci_conclusion="FAILURE",
                started_at=recent_ts,
            ),
        ]
        fallback_refreshed_sibling_prs = [
            make_opt_pr(601, [{"filename": "docs/c1.md", "patch": "+1"}], state="clean", behind_by=0),
            make_opt_pr(
                603,
                [{"filename": "docs/c3.md", "patch": "+3"}],
                state="blocked",
                behind_by=0,
                ci_status="IN_PROGRESS",
                ci_conclusion=None,
                started_at=recent_ts,
                gql_commits=[
                    {
                        "commit": {
                            "parents": {"totalCount": 1},
                            "author": {
                                "name": "google-labs-stitch[bot]",
                                "email": "315546542+google-labs-stitch[bot]@users.noreply.github.com",
                                "user": None,
                            },
                            "committer": {"user": {"login": "web-flow"}},
                            "signature": {"isValid": True},
                        }
                    },
                    {
                        "commit": {
                            "parents": {"totalCount": 2},
                            "author": {
                                "name": "github-actions[bot]",
                                "email": "41898282+github-actions[bot]@users.noreply.github.com",
                                "user": {"login": "github-actions[bot]"},
                            },
                            "committer": {"user": {"login": "web-flow"}},
                            "signature": {"isValid": True},
                        }
                    },
                ],
            ),
        ]
        queued_null_start_prs = [
            make_opt_pr(601, [{"filename": "docs/c1.md", "patch": "+1"}], state="clean", behind_by=0),
            make_opt_pr(
                604,
                [{"filename": "docs/c4.md", "patch": "+4"}],
                state="blocked",
                behind_by=0,
                ci_status="QUEUED",
                ci_conclusion=None,
                started_at=None,
                workflow_runs={
                    "ci.yml": [
                        {
                            "id": 6041,
                            "created_at": recent_ts,
                            "event": "workflow_dispatch",
                            "status": "queued",
                            "conclusion": None,
                        }
                    ],
                    "codeql.yml": [],
                    "mutants.yml": [],
                },
            ),
        ]

        (
            (proc1, actions1, api_calls1),
            (proc2a, actions2a, _),
            (proc2b, actions2b, _),
            (proc3, actions3, _),
            (proc4a, actions4a, _),
            (proc4b, actions4b, _),
            (proc4c, actions4c, api_calls4c),
            (proc4d, actions4d, _),
            (proc4e, actions4e, _),
        ) = _run_parallel(
            lambda fn: fn(),
            [
                lambda: run_opt(forty_five_stale, event_name="schedule"),
                lambda: run_opt(solo_first, event_name="schedule"),
                lambda: run_opt(solo_and_overlap, event_name="schedule"),
                lambda: run_opt(mixed_queue, event_name="schedule"),
                lambda: run_opt(coalesce_prs, event_name="workflow_run", tested_sha=f"{601:040x}"),
                lambda: run_opt(coalesce_prs, event_name="schedule"),
                lambda: run_opt(
                    failed_sibling_prs,
                    event_name="workflow_run",
                    tested_sha=f"{602:040x}",
                    wf_conclusion="failure",
                ),
                lambda: run_opt(
                    fallback_refreshed_sibling_prs,
                    event_name="workflow_run",
                    tested_sha=f"{601:040x}",
                ),
                lambda: run_opt(
                    queued_null_start_prs,
                    event_name="workflow_run",
                    tested_sha=f"{601:040x}",
                ),
            ],
        )

        # 1. 45 disjoint stale PRs: Wave 1 evaluates only 12 PRs, batch-refreshes 4, and stops early without touching PRs #13..#45.
        self.assertEqual(proc1.returncode, 0, msg=proc1.stderr)
        refreshed_prs = sorted(a["pr"] for a in actions1 if a["op"] == "update_branch")
        self.assertEqual(refreshed_prs, list(range(401, 405)))
        fetched_pull_nums = {
            int(c.rsplit("/", 1)[1])
            for c in api_calls1
            if re.fullmatch(r"GET repos/baros4294/bistre/pulls/\d+", c)
        }
        self.assertEqual(fetched_pull_nums, set(range(401, 413)))
        self.assertIn("stopping sweep early", proc1.stdout)

        # 2. Solo-only stale PR first refreshes alone; solo-only stale PR second is skipped while disjoint PRs batch-refresh.
        self.assertEqual(proc2a.returncode, 0, msg=proc2a.stderr)
        self.assertEqual([a["pr"] for a in actions2a if a["op"] == "update_branch"], [451])

        self.assertEqual(proc2b.returncode, 0, msg=proc2b.stderr)
        self.assertEqual(sorted(a["pr"] for a in actions2b if a["op"] == "update_branch"), [461, 464])

        # 3. Priority ordering: CLEAN PRs (#541, #542) after 20 BEHIND PRs (#501..#520) are evaluated and merged first.
        self.assertEqual(proc3.returncode, 0, msg=proc3.stderr)
        self.assertEqual([a["pr"] for a in actions3 if a["op"] == "merge"], [541, 542])

        # 4a. No sibling coalesce stall: on workflow_run, ready PR #601 merges immediately even while
        # slow sibling #602 is still IN_PROGRESS, and post-merge handoff immediately refreshes stale #611/#612 in the same sweep.
        self.assertEqual(proc4a.returncode, 0, msg=proc4a.stderr)
        self.assertEqual([a["pr"] for a in actions4a if a["op"] == "merge"], [601])
        self.assertEqual(sorted(a["pr"] for a in actions4a if a["op"] == "update_branch"), [611, 612])

        # 4b. On schedule, same queue also merges #601 immediately and refreshes stale #611/#612 in the same sweep.
        self.assertEqual(proc4b.returncode, 0, msg=proc4b.stderr)
        self.assertEqual([a["pr"] for a in actions4b if a["op"] == "merge"], [601])
        self.assertEqual(sorted(a["pr"] for a in actions4b if a["op"] == "update_branch"), [611, 612])

        # 4c. On workflow_run failure completion (sibling #602 failed so no longer active), #601 merges immediately.
        self.assertEqual(proc4c.returncode, 0, msg=proc4c.stderr)
        self.assertEqual([a["pr"] for a in actions4c if a["op"] == "merge"], [601])
        self.assertFalse(any("/commits/" in c for c in api_calls4c))

        # 4d. Ready PR #601 merges immediately without waiting on fallback-refreshed active sibling #603.
        self.assertEqual(proc4d.returncode, 0, msg=proc4d.stderr)
        self.assertEqual([a["pr"] for a in actions4d if a["op"] == "merge"], [601])

        # 4e. Ready PR #601 merges immediately without waiting on queued sibling #604 with null startedAt.
        self.assertEqual(proc4e.returncode, 0, msg=proc4e.stderr)
        self.assertEqual([a["pr"] for a in actions4e if a["op"] == "merge"], [601])

    def test_stitch_automerge_active_ci_cap_and_workflow_pr_priority(self) -> None:
        if os.name == "nt":
            self.skipTest("bash workflow simulation runs on POSIX hosts")

        wf = (REPO_ROOT / ".github" / "workflows" / "stitch-automerge.yml").read_text(encoding="utf-8")
        marker = "        run: |\n"
        start = wf.index(marker) + len(marker)
        script_src = "\n".join(
            ln[10:] if ln.startswith(" " * 10) else ln for ln in wf[start:].splitlines()
        ) + "\n"

        def run_sim(
            prs: list[dict[str, object]],
            *,
            event_name: str = "schedule",
            tested_sha: str = "",
            active_ci_runs: list[dict[str, object]] | None = None,
        ) -> tuple[subprocess.CompletedProcess[str], list[dict[str, object]], list[str]]:
            with tempfile.TemporaryDirectory() as td:
                td_path = pathlib.Path(td)
                bin_dir = td_path / "bin"
                bin_dir.mkdir()
                actions_log = td_path / "actions.jsonl"
                api_log = td_path / "api_calls.log"
                state_path = td_path / "state.json"
                state_path.write_text(
                    json.dumps({"prs": prs, "main_sha": "f" * 40, "active_ci_runs": active_ci_runs or []}),
                    encoding="utf-8",
                    newline="\n",
                )
                (td_path / "mutants.yml").write_text(
                    (REPO_ROOT / ".github" / "workflows" / "mutants.yml").read_text(encoding="utf-8"),
                    encoding="utf-8",
                )
                _write_sleep_stub(bin_dir)
                gh_stub_body = (
                    "args = sys.argv[1:]\n"
                    "td = os.environ['FAKE_GH_DIR']\n"
                    "state_file = os.path.join(td, 'state.json')\n"
                    "state = _load_state(state_file)\n"
                    "def log_action(entry):\n"
                    "    _append_line(os.path.join(td, 'actions.jsonl'), json.dumps(entry))\n"
                    "def log_api(line):\n"
                    "    _append_line(os.path.join(td, 'api_calls.log'), line)\n"
                    "def emit(obj):\n"
                    "    _emit(obj, args)\n"
                    "if args[:2] == ['pr', 'merge']:\n"
                    "    merged_num = int(args[2])\n"
                    "    log_action({'op': 'merge', 'pr': merged_num})\n"
                    "    def _adv(st):\n"
                    "        for p in st['prs']:\n"
                    "            if p['number'] != merged_num:\n"
                    "                p['behind_by'] = int(p.get('behind_by', 0)) + 1\n"
                    "    _mutate_state(state_file, _adv)\n"
                    "    sys.exit(0)\n"
                    "if args[:2] == ['workflow', 'run']:\n"
                    "    log_action({'op': 'workflow_run', 'args': args[2:]})\n"
                    "    sys.exit(0)\n"
                    "if args[:2] == ['api', 'graphql']:\n"
                    "    log_api('graphql')\n"
                    "    gql_nodes = []\n"
                    "    for p in state['prs']:\n"
                    "        login = (p.get('user') or {}).get('login') or 'google-labs-stitch[bot]'\n"
                    "        gql_author = {'__typename': 'Bot', 'login': 'google-labs-stitch'} if login == 'google-labs-stitch[bot]' else {'__typename': 'User', 'login': login}\n"
                    "        gql_commits = [{'commit': {'author': {'name': login, 'email': '315546542+google-labs-stitch[bot]@users.noreply.github.com', 'user': None if login == 'google-labs-stitch[bot]' else {'login': login}}}}]\n"
                    "        gql_nodes.append({\n"
                    "            'number': p['number'], 'state': 'OPEN', 'title': p['title'], 'isDraft': False,\n"
                    "            'baseRefName': 'main', 'headRefName': p['head']['ref'], 'headRefOid': p['head']['sha'],\n"
                    "            'headRepository': {'nameWithOwner': 'baros4294/bistre'}, 'author': gql_author,\n"
                    "            'labels': {'nodes': []}, 'mergeable': 'MERGEABLE', 'mergeStateStatus': p['mergeable_state'].upper(),\n"
                    "            'files': {'nodes': [{'path': f['filename']} for f in p['files']]},\n"
                    "            'commits': {'totalCount': len(gql_commits), 'nodes': gql_commits},\n"
                    "            'headCommit': {'nodes': [{'commit': {'statusCheckRollup': {'contexts': {'nodes': p['gql_contexts']}}}}]},\n"
                    "        })\n"
                    "    emit({'data': {'repository': {'pullRequests': {'pageInfo': {'hasNextPage': False, 'endCursor': None}, 'nodes': gql_nodes}}}})\n"
                    "    sys.exit(0)\n"
                    "method = 'GET'\n"
                    "idx = 1\n"
                    "while idx < len(args):\n"
                    "    if args[idx] == '-X':\n"
                    "        method = args[idx + 1]; idx += 2\n"
                    "    elif args[idx] in ('-H', '--header'):\n"
                    "        idx += 2\n"
                    "    else:\n"
                    "        break\n"
                    "endpoint = args[idx]\n"
                    "log_api(f'{method} {endpoint}')\n"
                    "if '/contents/.github/workflows/mutants.yml?ref=main' in endpoint:\n"
                    "    sys.stdout.write(pathlib.Path(td, 'mutants.yml').read_text(encoding='utf-8'))\n"
                    "    sys.exit(0)\n"
                    "prs_by_num = {p['number']: p for p in state['prs']}\n"
                    "prs_by_sha = {p['head']['sha']: p for p in state['prs']}\n"
                    "m_commits = re.fullmatch(r'repos/baros4294/bistre/commits/([0-9a-f]{40})/pulls', endpoint)\n"
                    "if m_commits:\n"
                    "    sha = m_commits.group(1)\n"
                    "    emit([p for p in state['prs'] if p['head']['sha'] == sha])\n"
                    "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)', endpoint):\n"
                    "    emit(prs_by_num[int(endpoint.rsplit('/', 1)[1])])\n"
                    "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)/commits.*', endpoint):\n"
                    "    num = int(endpoint.split('/')[-2])\n"
                    "    login = prs_by_num[num]['user']['login']\n"
                    "    emit([{'author': {'login': login}}])\n"
                    "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)/files.*', endpoint):\n"
                    "    num = int(endpoint.split('/')[-2])\n"
                    "    emit(prs_by_num[num]['files'])\n"
                    "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)/update-branch', endpoint) and method == 'PUT':\n"
                    "    num = int(endpoint.split('/')[-2])\n"
                    "    log_action({'op': 'update_branch', 'pr': num})\n"
                    "elif '/actions/workflows/ci.yml/runs?branch=main' in endpoint:\n"
                    "    emit({'workflow_runs': []})\n"
                    "elif '/actions/workflows/ci.yml/runs?status=' in endpoint:\n"
                    "    st_q = _qs_get(endpoint, 'status')\n"
                    "    runs = [r for r in state['active_ci_runs'] if r.get('query_status', r.get('status')) == st_q]\n"
                    "    emit({'workflow_runs': runs})\n"
                    "elif '/actions/workflows/' in endpoint and '/runs?' in endpoint:\n"
                    "    if '/actions/workflows/mutants.yml/runs?' in endpoint:\n"
                    "        emit({'workflow_runs': []})\n"
                    "    else:\n"
                    "        emit({'workflow_runs': [{'created_at': '2026-12-22T20:05:00Z', 'event': 'pull_request', 'status': 'completed', 'conclusion': 'success'}]})\n"
                    "elif '/compare/main...' in endpoint:\n"
                    "    sha = endpoint.split('...', 1)[1]\n"
                    "    emit({'behind_by': prs_by_sha[sha]['behind_by']})\n"
                    "elif endpoint == 'repos/baros4294/bistre/git/ref/heads/main':\n"
                    "    emit({'object': {'sha': state['main_sha']}})\n"
                    "else:\n"
                    "    raise SystemExit(f'unexpected gh api call: {method} {endpoint}')\n"
                )
                env = {
                    **os.environ,
                    "PATH": f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '')}",
                    "FAKE_GH_DIR": str(td_path),
                    "GH_TOKEN": "gh-default-token",
                    "UPDATE_BRANCH_TOKEN": "pat-update-token",
                    "REPO": "baros4294/bistre",
                    "EVENT_NAME": event_name,
                    "TESTED_SHA": tested_sha,
                    "WORKFLOW_RUN_CONCLUSION": "success",
                    "INPUT_PR_NUMBER": "",
                }
                with _fake_gh_server(bin_dir, gh_stub_body):
                    proc = subprocess.run(["bash", "-c", script_src], env=env, capture_output=True, text=True, check=False)
                actions = (
                    [json.loads(line) for line in actions_log.read_text(encoding="utf-8").splitlines() if line.strip()]
                    if actions_log.exists()
                    else []
                )
                api_calls = api_log.read_text(encoding="utf-8").splitlines() if api_log.exists() else []
                return proc, actions, api_calls

        def make_pr(
            number: int,
            files: list[dict[str, str]],
            *,
            state: str = "behind",
            behind_by: int = 2,
            author_login: str = "google-labs-stitch[bot]",
        ) -> dict[str, object]:
            contexts = [
                {
                    "__typename": "CheckRun",
                    "name": "CI Gate",
                    "status": "COMPLETED",
                    "conclusion": "SUCCESS",
                    "startedAt": "2026-12-22T20:00:00Z",
                    "completedAt": "2026-12-22T20:05:00Z",
                    "checkSuite": {"workflowRun": {"event": "pull_request", "workflow": {"name": "CI"}}},
                },
                {
                    "__typename": "CheckRun",
                    "name": "Analyze (rust)",
                    "status": "COMPLETED",
                    "conclusion": "SUCCESS",
                    "startedAt": "2026-12-22T20:00:00Z",
                    "completedAt": "2026-12-22T20:05:00Z",
                    "checkSuite": {"workflowRun": {"event": "pull_request", "workflow": {"name": "CodeQL"}}},
                },
            ]
            return {
                "number": number,
                "state": "open",
                "draft": False,
                "title": f"fix: pr {number}",
                "user": {"login": author_login},
                "base": {"ref": "main"},
                "head": {
                    "ref": f"stitch/pr-{number}",
                    "sha": f"{number:040x}",
                    "repo": {"full_name": "baros4294/bistre"},
                },
                "labels": [],
                "mergeable": True,
                "mergeable_state": state,
                "behind_by": behind_by,
                "changed_files": len(files),
                "files": files,
                "gql_contexts": contexts,
            }

        stale_six = [make_pr(700 + i, [{"filename": f"docs/f_{i}.md", "patch": "+ok"}]) for i in range(1, 7)]
        four_active_runs = [
            {"id": 9001, "event": "pull_request", "head_branch": "stitch/a", "status": "in_progress"},
            {"id": 9002, "event": "workflow_dispatch", "head_branch": "stitch/b", "status": "in_progress"},
            {"id": 9003, "event": "pull_request", "head_branch": "stitch/c", "status": "queued"},
            {"id": 9004, "event": "workflow_dispatch", "head_branch": "stitch/d", "status": "queued"},
        ]
        # 2 unique PR runs (9101 duplicated across in_progress and queued + 9102 queued) plus 1 main run (excluded).
        two_active_plus_main = [
            {"id": 9101, "event": "pull_request", "head_branch": "stitch/x", "status": "in_progress", "query_status": "in_progress"},
            {"id": 9101, "event": "pull_request", "head_branch": "stitch/x", "status": "queued", "query_status": "queued"},
            {"id": 9102, "event": "workflow_dispatch", "head_branch": "stitch/y", "status": "queued", "query_status": "queued"},
            {"id": 9103, "event": "workflow_dispatch", "head_branch": "main", "status": "in_progress", "query_status": "in_progress"},
        ]
        # Post-merge thrashing prevention: 1 CLEAN PR merges while 4 other PRs are actively running CI (now behind_by=1).
        merge_with_full_ci = [
            make_pr(710, [{"filename": "docs/ready.md", "patch": "+ok"}], state="clean", behind_by=0),
            *stale_six,
        ]
        # 30 CLEAN feature PRs ahead of 1 CLEAN .github/workflows/ci.yml PR (#750).
        backlog_clean_with_wf = [
            make_pr(720 + i, [{"filename": f"docs/feat_{i}.md", "patch": "+ok"}], state="clean", behind_by=0)
            for i in range(1, 31)
        ] + [
            make_pr(755, [{"filename": ".github/workflows/ci.yml", "patch": "+# speedup"}], state="clean", behind_by=0),
        ]
        # 30 STALE feature PRs ahead of 1 STALE .github/workflows/codeql.yml PR (#760).
        backlog_stale_with_wf = [
            make_pr(760 + i, [{"filename": f"docs/sfeat_{i}.md", "patch": "+ok"}], state="behind", behind_by=3)
            for i in range(1, 31)
        ] + [
            make_pr(795, [{"filename": ".github/workflows/codeql.yml", "patch": "+# speedup"}], state="behind", behind_by=3),
        ]
        # workflow_run triggered for regular CLEAN PR #721 while CLEAN workflow PR #755 is also ready.
        wf_run_regular_with_wf = [
            make_pr(721, [{"filename": "docs/feat_1.md", "patch": "+ok"}], state="clean", behind_by=0),
            make_pr(755, [{"filename": ".github/workflows/ci.yml", "patch": "+# speedup"}], state="clean", behind_by=0),
        ]
        # Security fail-closed: unauthorized author workflow PR (#798) and stale workflow PR (#799) must not merge.
        wf_fail_closed = [
            make_pr(
                798,
                [{"filename": ".github/workflows/ci.yml", "patch": "+# bad"}],
                state="clean",
                behind_by=0,
                author_login="external-attacker",
            ),
            make_pr(
                799,
                [{"filename": ".github/workflows/ci.yml", "patch": "+# stale"}],
                state="behind",
                behind_by=1,
            ),
            make_pr(800, [{"filename": "docs/ok.md", "patch": "+ok"}], state="clean", behind_by=0),
        ]

        (
            (p_cap_full, a_cap_full, _),
            (p_cap_part, a_cap_part, _),
            (p_post_full, a_post_full, _),
            (p_wf_clean, a_wf_clean, _),
            (p_wf_stale, a_wf_stale, _),
            (p_wf_wfrun, a_wf_wfrun, _),
            (p_wf_guard, a_wf_guard, _),
        ) = _run_parallel(
            lambda fn: fn(),
            [
                lambda: run_sim(stale_six, active_ci_runs=four_active_runs),
                lambda: run_sim(stale_six, active_ci_runs=two_active_plus_main),
                lambda: run_sim(merge_with_full_ci, active_ci_runs=four_active_runs),
                lambda: run_sim(backlog_clean_with_wf),
                lambda: run_sim(backlog_stale_with_wf),
                lambda: run_sim(wf_run_regular_with_wf, event_name="workflow_run", tested_sha=f"{721:040x}"),
                lambda: run_sim(wf_fail_closed),
            ],
        )

        # 1. Global active PR CI cap reached (4/4): skips all stale refreshes with clear message.
        self.assertEqual(p_cap_full.returncode, 0, msg=p_cap_full.stderr)
        self.assertEqual([a["pr"] for a in a_cap_full if a["op"] == "update_branch"], [])
        self.assertIn("Active PR CI concurrency cap reached (4/4 active ci.yml runs)", p_cap_full.stdout)

        # 2. Partial active PR CI load (2 unique PR runs; main excluded, dup ID deduped): caps refreshes to 2.
        self.assertEqual(p_cap_part.returncode, 0, msg=p_cap_part.stderr)
        self.assertEqual(sorted(a["pr"] for a in a_cap_part if a["op"] == "update_branch"), [701, 702])
        self.assertIn("Capping stale branch refresh from 4 to 2 PR(s)", p_cap_part.stdout)

        # 3. Post-merge handoff with 4 active PR CI runs: merges ready PR #710, dispatches main CI, skips stale refreshes.
        self.assertEqual(p_post_full.returncode, 0, msg=p_post_full.stderr)
        self.assertEqual([a["pr"] for a in a_post_full if a["op"] == "merge"], [710])
        self.assertEqual([a["pr"] for a in a_post_full if a["op"] == "update_branch"], [])
        self.assertIn("Active PR CI concurrency cap reached (4/4 active ci.yml runs)", p_post_full.stdout)

        # 4. Ready green CLEAN .github/workflows/ PR behind 30 CLEAN feature PRs merges solo first.
        self.assertEqual(p_wf_clean.returncode, 0, msg=p_wf_clean.stderr)
        self.assertEqual([a["pr"] for a in a_wf_clean if a["op"] == "merge"], [755])

        # 5. Ready green STALE .github/workflows/ PR behind 30 STALE feature PRs refreshes solo first.
        self.assertEqual(p_wf_stale.returncode, 0, msg=p_wf_stale.stderr)
        self.assertEqual([a["pr"] for a in a_wf_stale if a["op"] == "update_branch"], [795])

        # 6. workflow_run for regular PR #721 still prioritizes ready CLEAN workflow PR #755 solo first.
        self.assertEqual(p_wf_wfrun.returncode, 0, msg=p_wf_wfrun.stderr)
        self.assertEqual([a["pr"] for a in a_wf_wfrun if a["op"] == "merge"], [755])

        # 7. Fail-closed security guards: unauthorized #798 and behind_by=1 #799 never merge; #800 merges and #799 refreshes solo.
        self.assertEqual(p_wf_guard.returncode, 0, msg=p_wf_guard.stderr)
        self.assertEqual([a["pr"] for a in a_wf_guard if a["op"] == "merge"], [800])
        self.assertEqual([a["pr"] for a in a_wf_guard if a["op"] == "update_branch"], [799])

    def test_sync_goldens_restricts_to_main_and_dispatches_pr_scoped_ci(self) -> None:
        wf = (REPO_ROOT / ".github" / "workflows" / "sync-goldens.yml").read_text(encoding="utf-8")
        self.assertIn("github.event_name == 'workflow_dispatch' ||", wf)
        self.assertIn("github.event_name == 'push' &&", wf)
        self.assertIn("contains(github.event.head_commit.message, 'Sync-Goldens: true')", wf)
        self.assertIn("Verify refs/heads/main target", wf)
        self.assertNotIn('git push origin "HEAD:refs/heads/${TARGET_BRANCH}"', wf)
        self.assertNotIn('gh workflow run ci.yml --repo "$REPO" --ref "$TARGET_BRANCH"', wf)
        self.assertIn(
            'gh workflow run ci.yml --repo "$REPO" --ref "$SYNC_BRANCH" -f "pr_number=${pr_number}" -f "base_ref=main"',
            wf,
        )

        # Verify the fail-fast target guard rejects non-main refs and accepts refs/heads/main.
        if os.name != "nt":
            guard_block = wf.split("- name: Verify refs/heads/main target\n", 1)[1].split(
                "- name: Checkout repository\n", 1
            )[0]
            marker = "        run: |\n"
            idx = guard_block.index(marker) + len(marker)
            guard_script = "\n".join(
                ln[10:] if ln.startswith(" " * 10) else ln
                for ln in guard_block[idx:].splitlines()
            ) + "\n"
            bad = subprocess.run(
                ["bash", "-c", guard_script],
                env={
                    **os.environ,
                    "CURRENT_REF": "refs/heads/stitch/feature-123",
                    "REF_TYPE": "branch",
                    "TARGET_BRANCH": "stitch/feature-123",
                },
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn("only supports refs/heads/main", bad.stderr)

            good = subprocess.run(
                ["bash", "-c", guard_script],
                env={
                    **os.environ,
                    "CURRENT_REF": "refs/heads/main",
                    "REF_TYPE": "branch",
                    "TARGET_BRANCH": "main",
                },
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(good.returncode, 0, msg=good.stderr)

    def test_mutants_windows_job_installs_unzip_shim_before_install_action(self) -> None:
        mutants_yml = (REPO_ROOT / ".github" / "workflows" / "mutants.yml").read_text(encoding="utf-8")
        setup_rust = (REPO_ROOT / ".github" / "actions" / "setup-rust" / "action.yml").read_text(encoding="utf-8")
        marker = "\n  cargo-mutants-windows:\n"
        self.assertIn(marker, mutants_yml)
        win_job = mutants_yml.split(marker, 1)[1]
        self.assertIn("runs-on: windows-2025", win_job)
        self.assertIn("uses: ./.github/actions/setup-rust", win_job)
        self.assertIn("install-tools: cargo-mutants@26.2.0,cargo-nextest@0.9.152", win_job)
        shim_idx = setup_rust.index("bash .github/scripts/ensure-windows-unzip.sh")
        install_idx = setup_rust.index("uses: taiki-e/install-action@")
        self.assertLess(shim_idx, install_idx)

    def test_mutants_windows_paths_cover_win32_modules_and_reject_dead_path(self) -> None:
        import tomllib

        mutants_yml = (REPO_ROOT / ".github" / "workflows" / "mutants.yml").read_text(encoding="utf-8")
        mutants_cfg = tomllib.loads((REPO_ROOT / ".cargo" / "mutants.toml").read_text(encoding="utf-8"))

        self.assertNotIn("pipe_identity_win32.rs", mutants_yml)
        self.assertNotIn("crates/bistre-crypto/src/*_win32.rs", mutants_cfg.get("exclude_globs", []))

        win32_files = sorted(
            path.relative_to(REPO_ROOT).as_posix()
            for path in (REPO_ROOT / "crates" / "bistre-crypto" / "src").glob("*_win32.rs")
        )
        self.assertIn("crates/bistre-crypto/src/fs_confinement_win32.rs", win32_files)

        manifest_script = REPO_ROOT / ".github" / "scripts" / "mutants_manifest.py"
        linux_proc = subprocess.run(
            [sys.executable, str(manifest_script), "--repo-root", str(REPO_ROOT), "list", "--platform", "linux"],
            capture_output=True,
            text=True,
            check=True,
        )
        win_proc = subprocess.run(
            [sys.executable, str(manifest_script), "--repo-root", str(REPO_ROOT), "list", "--platform", "windows"],
            capture_output=True,
            text=True,
            check=True,
        )
        linux_targets = linux_proc.stdout.splitlines()
        win_targets = win_proc.stdout.splitlines()
        self.assertEqual(len(linux_targets), 26)
        self.assertEqual(
            win_targets,
            [
                "crates/bistre-crypto/src/pipe_identity.rs",
                "crates/bistre-crypto/src/*_win32.rs",
            ],
        )
        for win_file in ["crates/bistre-crypto/src/pipe_identity.rs", *win32_files]:
            self.assertNotIn(win_file, linux_targets)

        self.assertNotIn("\n  pull_request:\n", mutants_yml)
        validate_job = mutants_yml.split("\n  validate-manifest:\n", 1)[1].split(
            "\n  cargo-mutants:\n", 1,
        )[0]
        win_job = mutants_yml.split("\n  cargo-mutants-windows:\n", 1)[1]

        for pathspec in win_targets:
            self.assertNotIn(pathspec, validate_job)
            self.assertNotIn(pathspec, win_job)

        self.assertIn("mutants_manifest.py list --platform windows", validate_job)
        self.assertIn("mutants_manifest.py list --platform windows", win_job)
        self.assertIn("--exclude-re 'pipe_identity\\.rs:.*current_uid'", win_job)

    def test_mutants_nightly_uses_eight_shards_and_manifest_validator(self) -> None:
        mutants_yml = (REPO_ROOT / ".github" / "workflows" / "mutants.yml").read_text(encoding="utf-8")
        nightly_job = mutants_yml.split("\n  cargo-mutants-nightly:\n", 1)[1].split(
            "\n  cargo-mutants-windows:\n", 1,
        )[0]
        self.assertIn("shard: [0, 1, 2, 3, 4, 5, 6, 7]", nightly_job)
        self.assertIn("timeout-minutes: 60", nightly_job)
        self.assertIn('SHARD_TOTAL: "8"', nightly_job)
        self.assertIn("mutants_manifest.py shard", nightly_job)

        manifest_script = REPO_ROOT / ".github" / "scripts" / "mutants_manifest.py"
        validate_proc = subprocess.run(
            [sys.executable, str(manifest_script), "--repo-root", str(REPO_ROOT), "validate"],
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertIn("26 linux and 2 windows", validate_proc.stdout)

        seen_targets: list[str] = []
        for idx in range(8):
            proc = subprocess.run(
                [
                    sys.executable,
                    str(manifest_script),
                    "--repo-root",
                    str(REPO_ROOT),
                    "shard",
                    "--platform",
                    "linux",
                    "--index",
                    str(idx),
                    "--total",
                    "8",
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            shard_items = proc.stdout.splitlines()
            self.assertIn(len(shard_items), (3, 4))
            seen_targets.extend(shard_items)
        self.assertEqual(len(seen_targets), 26)
        self.assertEqual(len(set(seen_targets)), 26)

        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = pathlib.Path(tmpdir)
            (tmp / ".github" / "workflows").mkdir(parents=True)
            (tmp / "crates" / "demo" / "src").mkdir(parents=True)
            (tmp / "crates" / "demo" / "src" / "a.rs").write_text("", encoding="utf-8")
            (tmp / "crates" / "demo" / "src" / "b_win32.rs").write_text("", encoding="utf-8")
            wf_path = tmp / ".github" / "workflows" / "mutants.yml"
            wf_path.write_text(
                "on:\n"
                "  pull_request:\n"
                "    paths:\n"
                '      - ".github/mutants-targets.txt"\n'
                '      - ".github/workflows/mutants.yml"\n'
                '      - "crates/demo/src/a.rs"\n'
                '      - "crates/demo/src/*_win32.rs"\n',
                encoding="utf-8",
            )
            manifest_path = tmp / ".github" / "mutants-targets.txt"
            manifest_path.write_text(
                "# [linux]\ncrates/demo/src/a.rs\n# [windows]\ncrates/demo/src/*_win32.rs\n",
                encoding="utf-8",
            )
            ok = subprocess.run(
                [sys.executable, str(manifest_script), "--repo-root", str(tmp), "validate"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(ok.returncode, 0, ok.stderr)

            manifest_path.write_text(
                "# [linux]\ncrates/demo/src/missing.rs\n# [windows]\ncrates/demo/src/*_win32.rs\n",
                encoding="utf-8",
            )
            missing_disk = subprocess.run(
                [sys.executable, str(manifest_script), "--repo-root", str(tmp), "validate"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(missing_disk.returncode, 0)
            self.assertIn("missing on disk", missing_disk.stderr)

            manifest_path.write_text(
                "# [linux]\ncrates/demo/src/a.rs\n# [windows]\ncrates/demo/src/*_nope.rs\n",
                encoding="utf-8",
            )
            missing_glob = subprocess.run(
                [sys.executable, str(manifest_script), "--repo-root", str(tmp), "validate"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(missing_glob.returncode, 0)
            self.assertIn("matches no files", missing_glob.stderr)

            manifest_path.write_text(
                "# [linux]\ncrates/demo/src/a.rs\n# [windows]\ncrates/demo/src/b_win32.rs\n",
                encoding="utf-8",
            )
            missing_pr = subprocess.run(
                [sys.executable, str(manifest_script), "--repo-root", str(tmp), "validate"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(missing_pr.returncode, 0)
            self.assertIn("on.pull_request.paths", missing_pr.stderr)

    def test_mutants_pr_diff_uses_sharded_matrix_and_linux_diff_gate(self) -> None:
        mutants_yml = (REPO_ROOT / ".github" / "workflows" / "mutants.yml").read_text(encoding="utf-8")
        validate_job = mutants_yml.split("\n  validate-manifest:\n", 1)[1].split(
            "\n  cargo-mutants:\n", 1
        )[0]
        pr_job = mutants_yml.split("\n  cargo-mutants:\n", 1)[1].split(
            "\n  cargo-mutants-nightly:\n", 1
        )[0]

        self.assertIn("run_linux: ${{ steps.detect-diff.outputs.run_linux }}", validate_job)
        self.assertIn("run_windows: ${{ steps.detect-diff.outputs.run_windows }}", validate_job)
        self.assertIn("linux_shards: ${{ steps.detect-diff.outputs.linux_shards }}", validate_job)
        self.assertIn("fetch-depth: 1", validate_job)
        self.assertNotIn("fetch-depth: 0", validate_job)
        self.assertIn("id: detect-diff", validate_job)
        self.assertIn('echo "run_linux=true"', validate_job)
        self.assertIn('echo "run_linux=false"', validate_job)

        self.assertIn("name: cargo-mutants (diff shard ${{ matrix.shard }})", pr_job)
        self.assertIn("github.event_name == 'workflow_dispatch' &&", pr_job)
        self.assertIn("inputs.base_sha != '' &&", pr_job)
        self.assertIn("inputs.head_sha != '' &&", pr_job)
        self.assertIn("needs.validate-manifest.outputs.run_linux == 'true'", pr_job)
        self.assertIn("fail-fast: false", pr_job)
        self.assertIn("shard: ${{ fromJSON(needs.validate-manifest.outputs.linux_shards) }}", pr_job)
        self.assertIn("timeout-minutes: 60", pr_job)
        self.assertIn("SHARD_INDEX: ${{ matrix.shard }}", pr_job)
        self.assertIn("SHARD_TOTAL: ${{ needs.validate-manifest.outputs.linux_shard_total }}", pr_job)
        self.assertIn('--shard "${SHARD_INDEX}/${SHARD_TOTAL}"', pr_job)

    def test_stitch_automerge_fallback_merge_commit_end_to_end_and_negative_guards(self) -> None:
        if os.name == "nt":
            self.skipTest("bash workflow simulation runs on POSIX hosts")
        wf = (REPO_ROOT / ".github" / "workflows" / "stitch-automerge.yml").read_text(encoding="utf-8")
        marker = "        run: |\n"
        start = wf.index(marker) + len(marker)
        script_src = "\n".join(
            ln[10:] if ln.startswith(" " * 10) else ln for ln in wf[start:].splitlines()
        ) + "\n"

        main_sha = "f" * 40
        old_sha = "1" * 40
        refreshed_sha = "2" * 40
        diverged_sha = "d" * 40

        def make_gql_stitch_commit() -> dict[str, object]:
            return {
                "commit": {
                    "parents": {"totalCount": 1},
                    "author": {
                        "name": "google-labs-stitch[bot]",
                        "email": "315546542+google-labs-stitch[bot]@users.noreply.github.com",
                        "user": None,
                    },
                    "committer": {"name": "GitHub", "email": "noreply@github.com", "user": {"login": "web-flow"}},
                    "signature": {"isValid": True},
                }
            }

        def make_gql_merge_commit(
            *,
            parent_count: int = 2,
            is_valid: bool = True,
            committer_login: str | None = "web-flow",
        ) -> dict[str, object]:
            return {
                "commit": {
                    "parents": {"totalCount": parent_count},
                    "author": {
                        "name": "github-actions[bot]",
                        "email": "41898282+github-actions[bot]@users.noreply.github.com",
                        "user": {"login": "github-actions[bot]"},
                    },
                    "committer": {
                        "name": "GitHub",
                        "email": "noreply@github.com",
                        "user": {"login": committer_login} if committer_login else None,
                    },
                    "signature": {"isValid": is_valid},
                }
            }

        def make_rest_merge_commit(
            *,
            parent2_sha: str = main_sha,
            parents: list[dict[str, str]] | None = None,
            verified: bool = True,
            committer_login: str = "web-flow",
        ) -> dict[str, object]:
            return {
                "author": {"login": "github-actions[bot]"},
                "committer": {"login": committer_login},
                "parents": parents if parents is not None else [{"sha": old_sha}, {"sha": parent2_sha}],
                "commit": {"verification": {"verified": verified}},
            }

        def build_gh_stub(bin_dir: pathlib.Path):
            _write_sleep_stub(bin_dir)
            gh_stub_body = (
                "args = sys.argv[1:]\n"
                "td = os.environ['FAKE_GH_DIR']\n"
                "state_file = os.path.join(td, 'state.json')\n"
                "state = _load_state(state_file)\n"
                "log_path = os.path.join(td, 'actions.jsonl')\n"
                "def log(entry):\n"
                "    _append_line(log_path, json.dumps(entry))\n"
                "def emit(obj):\n"
                "    _emit(obj, args)\n"
                "if args[:2] == ['pr', 'merge']:\n"
                "    log({'op': 'merge', 'pr': int(args[2]), 'token': os.environ.get('GH_TOKEN', '')})\n"
                "    sys.exit(0)\n"
                "if args[:2] == ['workflow', 'run']:\n"
                "    log({'op': 'workflow_run', 'args': args[2:]})\n"
                "    sys.exit(0)\n"
                "if args[:2] == ['api', 'graphql']:\n"
                "    gql_nodes = []\n"
                "    for p in state['prs']:\n"
                "        gql_nodes.append({\n"
                "            'number': p['number'],\n"
                "            'state': 'OPEN',\n"
                "            'title': p['title'],\n"
                "            'isDraft': p['draft'],\n"
                "            'baseRefName': p['base']['ref'],\n"
                "            'headRefName': p['head']['ref'],\n"
                "            'headRefOid': p['head']['sha'],\n"
                "            'headRepository': {'nameWithOwner': p['head']['repo']['full_name']},\n"
                "            'author': {'__typename': 'Bot', 'login': 'google-labs-stitch'},\n"
                "            'labels': {'nodes': p['labels']},\n"
                "            'mergeable': 'MERGEABLE' if p['mergeable'] else 'CONFLICTING',\n"
                "            'mergeStateStatus': p['mergeable_state'].upper(),\n"
                "            'commits': {'totalCount': len(p['gql_commits']), 'nodes': p['gql_commits']},\n"
                "            'headCommit': {'nodes': [{'commit': {'statusCheckRollup': {'contexts': {'nodes': p['gql_contexts']}}}}]},\n"
                "        })\n"
                "    emit({'data': {'repository': {'pullRequests': {'pageInfo': {'hasNextPage': False, 'endCursor': None}, 'nodes': gql_nodes}}}})\n"
                "    sys.exit(0)\n"
                "assert args and args[0] == 'api', args\n"
                "method = 'GET'\n"
                "idx = 1\n"
                "while idx < len(args):\n"
                "    if args[idx] == '-X':\n"
                "        method = args[idx + 1]\n"
                "        idx += 2\n"
                "    elif args[idx] in ('-H', '--header'):\n"
                "        idx += 2\n"
                "    else:\n"
                "        break\n"
                "endpoint = args[idx]\n"
                "if '/contents/.github/workflows/mutants.yml?ref=main' in endpoint:\n"
                "    sys.stdout.write(pathlib.Path(td, 'mutants.yml').read_text(encoding='utf-8'))\n"
                "    sys.exit(0)\n"
                "prs_by_num = {p['number']: p for p in state['prs']}\n"
                "prs_by_sha = {p['head']['sha']: p for p in state['prs']}\n"
                "if re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)', endpoint):\n"
                "    emit(prs_by_num[int(endpoint.rsplit('/', 1)[1])])\n"
                "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)/commits.*', endpoint):\n"
                "    num = int(endpoint.split('/')[-2])\n"
                "    emit(prs_by_num[num]['rest_commits'])\n"
                "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)/files.*', endpoint):\n"
                "    num = int(endpoint.split('/')[-2])\n"
                "    emit(prs_by_num[num]['files'])\n"
                "elif re.fullmatch(r'repos/baros4294/bistre/pulls/(\\d+)/update-branch', endpoint) and method == 'PUT':\n"
                "    num = int(endpoint.split('/')[-2])\n"
                "    fields = {}\n"
                "    i = idx + 1\n"
                "    while i < len(args):\n"
                "        if args[i] == '-f' and i + 1 < len(args):\n"
                "            k, v = args[i + 1].split('=', 1)\n"
                "            fields[k] = v\n"
                "            i += 2\n"
                "        else:\n"
                "            i += 1\n"
                "    log({'op': 'update_branch', 'pr': num, 'token': os.environ.get('GH_TOKEN', ''), 'fields': fields})\n"
                "    pr_entry = prs_by_num[num]\n"
                "    if pr_entry.get('post_update_sha'):\n"
                "        def _upd(st):\n"
                "            pe = next(p for p in st['prs'] if p['number'] == num)\n"
                "            old_head = pe['head']['sha']\n"
                "            pe['head']['sha'] = pe['post_update_sha']\n"
                "            pe['behind_by'] = 0\n"
                "            pe['mergeable_state'] = 'clean'\n"
                "            pe['gql_commits'].append({\n"
                "                'commit': {\n"
                "                    'parents': {'totalCount': 2},\n"
                "                    'author': {\n"
                "                        'name': 'github-actions[bot]',\n"
                "                        'email': '41898282+github-actions[bot]@users.noreply.github.com',\n"
                "                        'user': {'login': 'github-actions[bot]'},\n"
                "                    },\n"
                "                    'committer': {'name': 'GitHub', 'email': 'noreply@github.com', 'user': {'login': 'web-flow'}},\n"
                "                    'signature': {'isValid': True},\n"
                "                }\n"
                "            })\n"
                "            pe['rest_commits'].append({\n"
                "                'author': {'login': 'github-actions[bot]'},\n"
                "                'committer': {'login': 'web-flow'},\n"
                "                'parents': [{'sha': old_head}, {'sha': st['main_sha']}],\n"
                "                'commit': {'verification': {'verified': True}},\n"
                "            })\n"
                "        _mutate_state(state_file, _upd)\n"
                "elif '/actions/workflows/ci.yml/runs?branch=main' in endpoint:\n"
                "    emit({'workflow_runs': []})\n"
                "elif '/actions/workflows/' in endpoint and '/runs?' in endpoint:\n"
                "    wf_name = endpoint.split('/actions/workflows/', 1)[1].split('/runs?', 1)[0]\n"
                "    sha = _qs_get(endpoint, 'head_sha')\n"
                "    pr_entry = prs_by_sha.get(sha)\n"
                "    runs = (pr_entry.get('workflow_runs') or {}).get(wf_name, []) if pr_entry else []\n"
                "    emit({'workflow_runs': runs})\n"
                "elif '/compare/main...' in endpoint:\n"
                "    sha = endpoint.split('...', 1)[1]\n"
                "    emit({'behind_by': prs_by_sha[sha]['behind_by']})\n"
                "elif re.fullmatch(r'repos/baros4294/bistre/compare/([0-9a-f]{40})\\.\\.\\.main', endpoint):\n"
                "    p2 = endpoint.split('/compare/', 1)[1].split('...', 1)[0]\n"
                "    cmp_map = state.get('parent2_compare') or {}\n"
                "    if p2 in cmp_map:\n"
                "        emit(cmp_map[p2])\n"
                "    elif p2 == state['main_sha']:\n"
                "        emit({'behind_by': 0, 'status': 'identical'})\n"
                "    else:\n"
                "        emit({'behind_by': 1, 'status': 'diverged'})\n"
                "elif endpoint == 'repos/baros4294/bistre/git/ref/heads/main':\n"
                "    emit({'object': {'sha': state['main_sha']}})\n"
                "else:\n"
                "    raise SystemExit(f'unexpected gh api call: {method} {endpoint}')\n"
            )
            return _fake_gh_server(bin_dir, gh_stub_body)

        passing_contexts: list[dict[str, object]] = [
            {
                "__typename": "CheckRun",
                "name": "CI Gate",
                "status": "COMPLETED",
                "conclusion": "SUCCESS",
                "startedAt": "2026-12-22T20:00:00Z",
                "completedAt": "2026-12-22T20:05:00Z",
                "checkSuite": {"workflowRun": {"event": "workflow_dispatch", "workflow": {"name": "CI"}}},
            },
            {
                "__typename": "CheckRun",
                "name": "Analyze (rust)",
                "status": "COMPLETED",
                "conclusion": "SUCCESS",
                "startedAt": "2026-12-22T20:00:00Z",
                "completedAt": "2026-12-22T20:05:00Z",
                "checkSuite": {"workflowRun": {"event": "workflow_dispatch", "workflow": {"name": "CodeQL"}}},
            },
            {
                "__typename": "CheckRun",
                "name": "cargo-mutants (PR diff shard 0)",
                "status": "COMPLETED",
                "conclusion": "SUCCESS",
                "startedAt": "2026-12-22T20:00:00Z",
                "completedAt": "2026-12-22T20:05:00Z",
                "checkSuite": {
                    "workflowRun": {
                        "event": "workflow_dispatch",
                        "workflow": {"name": "Mutation Testing (Diff-Scoped)"},
                    }
                },
            },
        ]
        passing_runs: dict[str, list[dict[str, object]]] = {
            "ci.yml": [
                {
                    "id": 101,
                    "created_at": "2026-12-22T20:05:00Z",
                    "event": "workflow_dispatch",
                    "status": "completed",
                    "conclusion": "success",
                }
            ],
            "codeql.yml": [
                {
                    "id": 102,
                    "created_at": "2026-12-22T20:05:00Z",
                    "event": "workflow_dispatch",
                    "status": "completed",
                    "conclusion": "success",
                }
            ],
            "mutants.yml": [
                {
                    "id": 103,
                    "created_at": "2026-12-22T20:05:00Z",
                    "event": "workflow_dispatch",
                    "status": "completed",
                    "conclusion": "success",
                }
            ],
        }

        # 1. End-to-end two-sweep simulation: stale PR refreshes via GITHUB_TOKEN, appends verified
        # github-actions[bot] merge commit, dispatches scoped mutants.yml, and merges on next sweep.
        with tempfile.TemporaryDirectory() as td:
            td_path = pathlib.Path(td)
            bin_dir = td_path / "bin"
            bin_dir.mkdir()
            (td_path / "mutants.yml").write_text(
                (REPO_ROOT / ".github" / "workflows" / "mutants.yml").read_text(encoding="utf-8"),
                encoding="utf-8",
            )
            state_path = td_path / "state.json"
            actions_log = td_path / "actions.jsonl"
            state_path.write_text(
                json.dumps(
                    {
                        "main_sha": main_sha,
                        "prs": [
                            {
                                "number": 301,
                                "state": "open",
                                "draft": False,
                                "title": "fix: stale stitch pr",
                                "user": {"login": "google-labs-stitch[bot]"},
                                "base": {"ref": "main"},
                                "head": {
                                    "ref": "stitch/stale-fallback",
                                    "sha": old_sha,
                                    "repo": {"full_name": "baros4294/bistre"},
                                },
                                "labels": [],
                                "mergeable": True,
                                "mergeable_state": "behind",
                                "behind_by": 2,
                                "post_update_sha": refreshed_sha,
                                "files": [{"filename": "crates/bistre-storage/src/schema.rs", "patch": "+// ok"}],
                                "gql_commits": [make_gql_stitch_commit()],
                                "rest_commits": [{"author": {"login": "google-labs-stitch[bot]"}}],
                                "gql_contexts": passing_contexts,
                                "workflow_runs": passing_runs,
                            }
                        ],
                    }
                ),
                encoding="utf-8",
                newline="\n",
            )
            env = {
                **os.environ,
                "PATH": f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '')}",
                "FAKE_GH_DIR": str(td_path),
                "GH_TOKEN": "gh-default-token",
                "UPDATE_BRANCH_TOKEN": "",
                "REPO": "baros4294/bistre",
                "EVENT_NAME": "schedule",
                "TESTED_SHA": "",
                "INPUT_PR_NUMBER": "",
            }
            with build_gh_stub(bin_dir):
                sweep1 = subprocess.run(["bash", "-c", script_src], env=env, capture_output=True, text=True, check=False)
                self.assertEqual(sweep1.returncode, 0, msg=sweep1.stderr)
                sweep1_actions = [
                    json.loads(line) for line in actions_log.read_text(encoding="utf-8").splitlines() if line.strip()
                ]
                self.assertEqual(
                    sweep1_actions,
                    [
                        {
                            "op": "update_branch",
                            "pr": 301,
                            "token": "gh-default-token",
                            "fields": {"expected_head_sha": old_sha},
                        },
                        {"op": "workflow_run", "args": ["ci.yml", "--repo", "baros4294/bistre", "--ref", "stitch/stale-fallback"]},
                    ],
                )
                actions_log.unlink()

                sweep2 = subprocess.run(["bash", "-c", script_src], env=env, capture_output=True, text=True, check=False)
            self.assertEqual(sweep2.returncode, 0, msg=sweep2.stderr)
            sweep2_actions = [
                json.loads(line) for line in actions_log.read_text(encoding="utf-8").splitlines() if line.strip()
            ]
            self.assertEqual(
                sweep2_actions,
                [
                    {"op": "merge", "pr": 301, "token": "gh-default-token"},
                    {"op": "workflow_run", "args": ["ci.yml", "--repo", "baros4294/bistre", "--ref", "main"]},
                ],
            )

        # 2. Negative tests: both GraphQL prefilter and REST guard reject unauthorized github-actions[bot] commits.
        negative_cases = [
            (
                "single_parent",
                make_gql_merge_commit(parent_count=1),
                make_rest_merge_commit(parents=[{"sha": old_sha}]),
                "REJECT:disallowed non-merge commit from github-actions[bot]",
            ),
            (
                "unverified_signature",
                make_gql_merge_commit(is_valid=False),
                make_rest_merge_commit(verified=False),
                "REJECT:unverified or non-web-flow merge commit from github-actions[bot]",
            ),
            (
                "non_web_flow_committer",
                make_gql_merge_commit(committer_login="github-actions[bot]"),
                make_rest_merge_commit(committer_login="github-actions[bot]"),
                "REJECT:unverified or non-web-flow merge commit from github-actions[bot]",
            ),
            (
                "parent2_not_main_ancestor",
                make_gql_merge_commit(),
                make_rest_merge_commit(parent2_sha=diverged_sha),
                "REJECT:github-actions[bot] merge commit second parent is not an ancestor of main",
            ),
        ]
        mutants_yml_text = (REPO_ROOT / ".github" / "workflows" / "mutants.yml").read_text(encoding="utf-8")

        def run_negative_case(case: tuple[str, dict[str, object], dict[str, object], str]):
            label, bad_gql_commit, bad_rest_commit, _expected_rest_reject = case
            with tempfile.TemporaryDirectory() as td:
                td_path = pathlib.Path(td)
                bin_dir = td_path / "bin"
                bin_dir.mkdir()
                (td_path / "mutants.yml").write_text(mutants_yml_text, encoding="utf-8")
                state_path = td_path / "state.json"
                actions_log = td_path / "actions.jsonl"
                state_path.write_text(
                    json.dumps(
                        {
                            "main_sha": main_sha,
                            "parent2_compare": {diverged_sha: {"behind_by": 1, "status": "diverged"}},
                            "prs": [
                                {
                                    "number": 302,
                                    "state": "open",
                                    "draft": False,
                                    "title": f"fix: negative {label}",
                                    "user": {"login": "google-labs-stitch[bot]"},
                                    "base": {"ref": "main"},
                                    "head": {
                                        "ref": "stitch/negative-case",
                                        "sha": refreshed_sha,
                                        "repo": {"full_name": "baros4294/bistre"},
                                    },
                                    "labels": [],
                                    "mergeable": True,
                                    "mergeable_state": "clean",
                                    "behind_by": 0,
                                    "files": [{"filename": "docs/example.md", "patch": "+ok"}],
                                    "gql_commits": [make_gql_stitch_commit(), bad_gql_commit],
                                    "rest_commits": [
                                        {"author": {"login": "google-labs-stitch[bot]"}},
                                        bad_rest_commit,
                                    ],
                                    "gql_contexts": passing_contexts,
                                    "workflow_runs": passing_runs,
                                }
                            ],
                        }
                    ),
                    encoding="utf-8",
                    newline="\n",
                )
                base_env = {
                    **os.environ,
                    "PATH": f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '')}",
                    "FAKE_GH_DIR": str(td_path),
                    "GH_TOKEN": "gh-default-token",
                    "UPDATE_BRANCH_TOKEN": "",
                    "REPO": "baros4294/bistre",
                    "TESTED_SHA": "",
                }
                with build_gh_stub(bin_dir):
                    sched_proc = subprocess.run(
                        ["bash", "-c", script_src],
                        env={**base_env, "EVENT_NAME": "schedule", "INPUT_PR_NUMBER": ""},
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                    sched_actions_exists = actions_log.exists()
                    rest_proc = subprocess.run(
                        ["bash", "-c", script_src],
                        env={**base_env, "EVENT_NAME": "workflow_dispatch", "INPUT_PR_NUMBER": "302"},
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                    rest_actions_exists = actions_log.exists()
                return sched_proc, sched_actions_exists, rest_proc, rest_actions_exists

        negative_results = _run_parallel(run_negative_case, negative_cases)
        for (label, _, _, expected_rest_reject), (
            sched_proc,
            sched_actions_exists,
            rest_proc,
            rest_actions_exists,
        ) in zip(negative_cases, negative_results):
            with self.subTest(negative_case=label):
                self.assertEqual(sched_proc.returncode, 0, msg=sched_proc.stderr)
                self.assertFalse(sched_actions_exists, f"{label} must not merge on schedule")
                if label != "parent2_not_main_ancestor":
                    self.assertIn("No open Stitch PRs to process; skipping.", sched_proc.stdout)

                self.assertEqual(rest_proc.returncode, 0, msg=rest_proc.stderr)
                self.assertIn(expected_rest_reject, rest_proc.stdout)
                self.assertFalse(rest_actions_exists, f"{label} must not merge via REST guard")

    def test_mutants_workflow_dispatch_if_conditions_and_sha_validation(self) -> None:
        mutants_yml = (REPO_ROOT / ".github" / "workflows" / "mutants.yml").read_text(encoding="utf-8")

        # Verify workflow_dispatch inputs and safe concurrency grouping.
        dispatch_block = mutants_yml.split("\n  workflow_dispatch:\n", 1)[1].split("\npermissions:", 1)[0]
        self.assertIn("inputs:", dispatch_block)
        self.assertIn("base_sha:", dispatch_block)
        self.assertIn("head_sha:", dispatch_block)
        self.assertIn("group: mutants-${{ github.ref }}", mutants_yml)

        # Parse actual job-level `if:` expressions from mutants.yml without PyYAML.
        def extract_job_if(job_name: str) -> str:
            lines = mutants_yml.splitlines()
            in_job = False
            i = 0
            while i < len(lines):
                line = lines[i]
                if line == f"  {job_name}:":
                    in_job = True
                    i += 1
                    continue
                if in_job:
                    if re.match(r"^  [a-zA-Z0-9_-]+:", line):
                        break
                    if line.startswith("    if:"):
                        val = line.split("if:", 1)[1].strip()
                        if val in (">-", ">", "|", "|-"):
                            block: list[str] = []
                            i += 1
                            while i < len(lines) and (lines[i].startswith("      ") or not lines[i].strip()):
                                if lines[i].strip():
                                    block.append(lines[i].strip())
                                i += 1
                            return " ".join(block)
                        return val
                i += 1
            raise AssertionError(f"Missing if: expression for job {job_name}")

        def eval_gha_expr(expr: str, ctx: dict[str, object]) -> bool:
            tokens = re.findall(r"==|!=|&&|\|\||!|\(|\)|'[^']*'|[a-zA-Z_][a-zA-Z0-9_.-]*(?:\(\))?", expr)
            pos = 0

            def peek() -> str | None:
                return tokens[pos] if pos < len(tokens) else None

            def consume(expected: str | None = None) -> str:
                nonlocal pos
                tok = tokens[pos]
                if expected is not None and tok != expected:
                    raise AssertionError(f"Expected {expected}, got {tok}")
                pos += 1
                return tok

            def resolve(ident: str) -> object:
                if ident == "failure()":
                    return bool(ctx.get("failure", False))
                if ident == "cancelled()":
                    return bool(ctx.get("cancelled", False))
                cur: object = ctx
                for part in ident.split("."):
                    if isinstance(cur, dict):
                        cur = cur.get(part, "")
                    else:
                        return ""
                return cur

            def parse_or() -> object:
                left = parse_and()
                while peek() == "||":
                    consume("||")
                    right = parse_and()
                    left = bool(left) or bool(right)
                return left

            def parse_and() -> object:
                left = parse_eq()
                while peek() == "&&":
                    consume("&&")
                    right = parse_eq()
                    left = bool(left) and bool(right)
                return left

            def parse_eq() -> object:
                left = parse_unary()
                while peek() in ("==", "!="):
                    op = consume()
                    right = parse_unary()
                    left = (left == right) if op == "==" else (left != right)
                return left

            def parse_unary() -> object:
                if peek() == "!":
                    consume("!")
                    return not bool(parse_unary())
                if peek() == "(":
                    consume("(")
                    val = parse_or()
                    consume(")")
                    return val
                tok = consume()
                if tok.startswith("'") and tok.endswith("'"):
                    return tok[1:-1]
                return resolve(tok)

            result = bool(parse_or())
            self.assertEqual(pos, len(tokens), f"Unparsed tokens in expression: {tokens[pos:]}")
            return result

        job_ifs = {
            name: extract_job_if(name)
            for name in ("cargo-mutants", "cargo-mutants-nightly", "cargo-mutants-windows")
        }
        sha_a = "a" * 40
        sha_b = "b" * 40

        # Context 1: pull_request is no longer a trigger; diff and nightly jobs evaluate False.
        pr_ctx = {
            "github": {"event_name": "pull_request"},
            "inputs": {"base_sha": "", "head_sha": ""},
            "needs": {
                "validate-manifest": {"outputs": {"run_linux": "true", "run_windows": "true"}},
            },
        }
        self.assertFalse(eval_gha_expr(job_ifs["cargo-mutants"], pr_ctx))
        self.assertFalse(eval_gha_expr(job_ifs["cargo-mutants-nightly"], pr_ctx))
        self.assertFalse(eval_gha_expr(job_ifs["cargo-mutants-windows"], pr_ctx))

        pr_no_diff_ctx = {
            **pr_ctx,
            "needs": {
                "validate-manifest": {"outputs": {"run_linux": "false", "run_windows": "false"}},
            },
        }
        self.assertFalse(eval_gha_expr(job_ifs["cargo-mutants"], pr_no_diff_ctx))
        self.assertFalse(eval_gha_expr(job_ifs["cargo-mutants-windows"], pr_no_diff_ctx))

        # Context 2: parameterized workflow_dispatch with base_sha and head_sha
        param_wd_ctx = {
            "github": {"event_name": "workflow_dispatch"},
            "inputs": {"base_sha": sha_a, "head_sha": sha_b},
            "needs": {
                "validate-manifest": {"outputs": {"run_linux": "true", "run_windows": "false"}},
            },
        }
        self.assertTrue(eval_gha_expr(job_ifs["cargo-mutants"], param_wd_ctx))
        self.assertFalse(eval_gha_expr(job_ifs["cargo-mutants-nightly"], param_wd_ctx))
        self.assertFalse(eval_gha_expr(job_ifs["cargo-mutants-windows"], param_wd_ctx))

        param_wd_win_ctx = {
            **param_wd_ctx,
            "needs": {
                "validate-manifest": {"outputs": {"run_linux": "false", "run_windows": "true"}},
            },
        }
        self.assertFalse(eval_gha_expr(job_ifs["cargo-mutants"], param_wd_win_ctx))
        self.assertFalse(eval_gha_expr(job_ifs["cargo-mutants-nightly"], param_wd_win_ctx))
        self.assertTrue(eval_gha_expr(job_ifs["cargo-mutants-windows"], param_wd_win_ctx))

        # Context 3: unparameterized workflow_dispatch and schedule
        for ev in ("workflow_dispatch", "schedule"):
            full_ctx = {
                "github": {"event_name": ev},
                "inputs": {"base_sha": "", "head_sha": ""},
                "needs": {
                    "validate-manifest": {"outputs": {"run_linux": "", "run_windows": ""}},
                },
            }
            with self.subTest(full_event=ev):
                self.assertFalse(eval_gha_expr(job_ifs["cargo-mutants"], full_ctx))
                self.assertTrue(eval_gha_expr(job_ifs["cargo-mutants-nightly"], full_ctx))
                self.assertTrue(eval_gha_expr(job_ifs["cargo-mutants-windows"], full_ctx))

        # Context 4: half-parameterized workflow_dispatch never triggers nightly or full Windows
        partial_ctx = {
            "github": {"event_name": "workflow_dispatch"},
            "inputs": {"base_sha": sha_a, "head_sha": ""},
            "needs": {
                "validate-manifest": {"outputs": {"run_linux": "", "run_windows": ""}},
            },
        }
        self.assertFalse(eval_gha_expr(job_ifs["cargo-mutants"], partial_ctx))
        self.assertFalse(eval_gha_expr(job_ifs["cargo-mutants-nightly"], partial_ctx))
        self.assertFalse(eval_gha_expr(job_ifs["cargo-mutants-windows"], partial_ctx))

        # Verify fail-closed SHA validation in detect-diff when head_sha != github.sha or malformed
        if os.name != "nt":
            detect_marker = "      - name: Detect Linux and Windows manifest diffs\n"
            detect_block = mutants_yml.split(detect_marker, 1)[1].split("\n  cargo-mutants:\n", 1)[0]
            run_marker = "        run: |\n"
            detect_script = "\n".join(
                ln[10:] if ln.startswith(" " * 10) else ln
                for ln in detect_block.split(run_marker, 1)[1].splitlines()
            )
            mismatch_proc = subprocess.run(
                ["bash", "-c", detect_script],
                env={
                    **os.environ,
                    "EVENT_NAME": "workflow_dispatch",
                    "BASE_SHA": sha_a,
                    "HEAD_SHA": sha_b,
                    "GITHUB_SHA_ACTUAL": "c" * 40,
                },
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(mismatch_proc.returncode, 0)
            self.assertIn("does not match github.sha", mismatch_proc.stderr)

            bad_sha_proc = subprocess.run(
                ["bash", "-c", detect_script],
                env={
                    **os.environ,
                    "EVENT_NAME": "workflow_dispatch",
                    "BASE_SHA": "not-a-sha",
                    "HEAD_SHA": sha_b,
                    "GITHUB_SHA_ACTUAL": sha_b,
                },
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(bad_sha_proc.returncode, 0)
            self.assertIn("invalid workflow_dispatch base_sha or head_sha", bad_sha_proc.stderr)

    def test_android_unit_tests_retries_only_robolectric_maven_network_errors(self) -> None:
        ci_yml = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        step_marker = "      - name: Run Android Kotlin unit tests\n"
        next_step = "\n      - name: "
        step_block = ci_yml.split(step_marker, 1)[1].split(next_step, 1)[0]
        self.assertNotIn("with-download-retry.sh", step_block)
        self.assertIn("MavenArtifactFetcher", step_block)
        self.assertIn("HttpURLConnection", step_block)
        self.assertIn("SocketTimeoutException", step_block)
        self.assertIn("UnknownHostException", step_block)
        self.assertIn("max_attempts=3", step_block)

        loop_start = step_block.index("          max_attempts=3\n")
        loop_end = step_block.index('          echo "::endgroup::"\n', loop_start)
        loop_lines = [
            ln[10:] if ln.startswith(" " * 10) else ln
            for ln in step_block[loop_start:loop_end].splitlines()
        ]
        harness = (
            "set -euo pipefail\n"
            'log_tmp="$(mktemp)"\n'
            'trap \'rm -f "$log_tmp"\' EXIT\n'
            + "\n".join(loop_lines)
            + '\nexit "$rc"\n'
        )

        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = pathlib.Path(tmpdir)
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            sleep_stub = bin_dir / "sleep"
            sleep_stub.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8", newline="\n")
            sleep_stub.chmod(0o755)

            def run_case(mode: str) -> tuple[subprocess.CompletedProcess[str], int, list[str]]:
                attempts_file = tmp / f"attempts-{mode}.txt"
                attempts_file.write_text("0\n", encoding="utf-8", newline="\n")
                args_file = tmp / f"args-{mode}.log"
                args_file.write_text("", encoding="utf-8", newline="\n")
                gradlew = tmp / "gradlew"
                gradlew.write_text(
                    "#!/usr/bin/env bash\n"
                    f'n=$(( $(cat "{attempts_file}") + 1 ))\n'
                    f'echo "$n" > "{attempts_file}"\n'
                    f'printf "%s\\n" "$*" >> "{args_file}"\n'
                    f'if [ "{mode}" = "transient" ] && [ "$n" -eq 1 ]; then\n'
                    '  echo "org.robolectric.plugins.fetcher.MavenArtifactFetcher: java.io.IOException: HttpURLConnection failed" >&2\n'
                    "  exit 1\n"
                    f'elif [ "{mode}" = "transient" ]; then\n'
                    "  exit 0\n"
                    "else\n"
                    '  echo "SecurityStorageTest > fails FAILED" >&2\n'
                    "  exit 1\n"
                    "fi\n",
                    encoding="utf-8",
                    newline="\n",
                )
                gradlew.chmod(0o755)
                env = {**os.environ, "PATH": f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '')}"}
                proc = subprocess.run(
                    ["bash", "-c", harness],
                    cwd=tmp,
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                invocations = [
                    line for line in args_file.read_text(encoding="utf-8").splitlines() if line.strip()
                ]
                return proc, int(attempts_file.read_text(encoding="utf-8").strip()), invocations

            ok_proc, ok_attempts, ok_invocations = run_case("transient")
            self.assertEqual(ok_proc.returncode, 0, msg=ok_proc.stderr)
            self.assertEqual(ok_attempts, 2)
            self.assertIn(
                "-Probolectric.dependency.repo.url=https://maven-central.storage-download.googleapis.com/maven2",
                ok_invocations[0],
            )
            self.assertIn(
                "-Probolectric.dependency.repo.url=https://repo1.maven.org/maven2",
                ok_invocations[1],
            )

            fail_proc, fail_attempts, _ = run_case("assertion")
            self.assertEqual(fail_proc.returncode, 1)
            self.assertEqual(fail_attempts, 1)

    def test_android_gradle_prestages_robolectric_sdks_offline(self) -> None:
        root_gradle = (REPO_ROOT / "apps" / "bistre_app" / "android" / "build.gradle.kts").read_text(
            encoding="utf-8"
        )
        app_gradle = (
            REPO_ROOT / "apps" / "bistre_app" / "android" / "app" / "build.gradle.kts"
        ).read_text(encoding="utf-8")
        verification_xml = (
            REPO_ROOT / "apps" / "bistre_app" / "android" / "gradle" / "verification-metadata.xml"
        ).read_text(encoding="utf-8")

        google_mirror = "https://maven-central.storage-download.googleapis.com/maven2"
        self.assertIn(google_mirror, root_gradle)
        self.assertLess(root_gradle.index(google_mirror), root_gradle.index("mavenCentral"))
        self.assertNotIn('excludeGroup("org.robolectric")', root_gradle)
        self.assertIn("stageRobolectricSdks", app_gradle)
        self.assertIn('"robolectric.dependency.dir"', app_gradle)
        self.assertIn('"robolectric.offline"', app_gradle)
        self.assertIn("14-robolectric-10818077-i7", app_gradle)
        self.assertIn("15-robolectric-12650502-i7", app_gradle)
        self.assertIn(
            'group="org.robolectric" name="android-all-instrumented" version="14-robolectric-10818077-i7"',
            verification_xml,
        )
        self.assertIn(
            'group="org.robolectric" name="android-all-instrumented" version="15-robolectric-12650502-i7"',
            verification_xml,
        )

    def test_android_ci_installs_gradle_maven_mirror_init_script(self) -> None:
        init_script_path = SCRIPTS_DIR / "gradle-maven-mirror.init.gradle.kts"
        self.assertTrue(init_script_path.is_file())
        init_script = init_script_path.read_text(encoding="utf-8")
        self.assertIn("https://maven-central.storage-download.googleapis.com/maven2", init_script)
        self.assertIn('excludeGroup("io.flutter")', init_script)
        self.assertIn('excludeGroup("org.rustls")', init_script)
        self.assertIn("pluginManagement", init_script)
        self.assertIn("dependencyResolutionManagement", init_script)
        self.assertIn("buildscript.repositories", init_script)

        ci_yml = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        install_cmd = (
            'cp .github/scripts/gradle-maven-mirror.init.gradle.kts '
            '"${HOME}/.gradle/init.d/gradle-maven-mirror.init.gradle.kts"'
        )
        for marker, next_marker in (
            ("  android-apk-verify:\n", "\n  android-emulator-perf:\n"),
            ("  android-emulator-perf:\n", "\n  packaging-validate:\n"),
        ):
            self.assertIn(marker, ci_yml)
            android_job = ci_yml.split(marker, 1)[1].split(next_marker, 1)[0]
            self.assertIn(install_cmd, android_job)
            self.assertLess(android_job.index(install_cmd), android_job.index("flutter build apk"))

    def test_ci_cache_restore_and_save_pairs_match_paths_and_keys(self) -> None:
        ci_yml = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        lines = ci_yml.splitlines()

        def parse_step_cache_config(step_lines: list[str]) -> dict[str, object]:
            step_id = ""
            if_expr = ""
            uses = ""
            key = ""
            paths: list[str] = []
            idx = 0
            while idx < len(step_lines):
                stripped = step_lines[idx].strip()
                if stripped.startswith("id:"):
                    step_id = stripped.split(":", 1)[1].strip()
                elif stripped.startswith("if:"):
                    if_expr = stripped.split(":", 1)[1].strip()
                elif stripped.startswith("uses:"):
                    uses = stripped.split(":", 1)[1].strip()
                elif stripped.startswith("key:"):
                    key = stripped.split(":", 1)[1].strip()
                elif stripped.startswith("path:"):
                    val = stripped.split(":", 1)[1].strip()
                    if val == "|":
                        base_indent = len(step_lines[idx]) - len(step_lines[idx].lstrip(" "))
                        idx += 1
                        while idx < len(step_lines):
                            nxt = step_lines[idx]
                            if not nxt.strip():
                                idx += 1
                                continue
                            nxt_indent = len(nxt) - len(nxt.lstrip(" "))
                            if nxt_indent <= base_indent:
                                idx -= 1
                                break
                            paths.append(nxt.strip())
                            idx += 1
                    elif val:
                        paths.append(val)
                idx += 1
            return {"id": step_id, "if": if_expr, "uses": uses, "key": key, "paths": paths}

        restores_by_job: dict[tuple[str, str], dict[str, object]] = {}
        saves: list[tuple[str, dict[str, object]]] = []
        current_job = ""
        job_for_line: dict[int, str] = {}
        in_jobs = False
        for i, ln in enumerate(lines):
            if ln == "jobs:":
                in_jobs = True
                continue
            if in_jobs:
                job_match = re.match(r"^  ([a-zA-Z0-9_-]+):\s*$", ln)
                if job_match:
                    current_job = job_match.group(1)
            job_for_line[i] = current_job

        step_starts = [i for i, ln in enumerate(lines) if ln.startswith("      - name: ")]
        for pos, start in enumerate(step_starts):
            end = step_starts[pos + 1] if pos + 1 < len(step_starts) else len(lines)
            step_block = lines[start:end]
            cfg = parse_step_cache_config(step_block)
            uses = str(cfg["uses"])
            job_name = job_for_line[start]
            if uses.startswith("actions/cache/restore@"):
                self.assertTrue(cfg["id"], f"restore step at line {start + 1} missing id")
                pair_key = (job_name, str(cfg["id"]))
                self.assertNotIn(pair_key, restores_by_job, f"duplicate restore id {pair_key}")
                restores_by_job[pair_key] = cfg
            elif uses.startswith("actions/cache/save@"):
                saves.append((job_name, cfg))

        self.assertGreaterEqual(len(saves), 4)
        self.assertIn(("android-apk-verify", "gradle-cache"), restores_by_job)
        self.assertIn(("android-emulator-perf", "gradle-cache"), restores_by_job)
        saves_by_key: dict[str, dict[str, object]] = {}
        for job_name, save in saves:
            match = re.search(r"steps\.([A-Za-z0-9_-]+)\.outputs\.cache-hit", str(save["if"]))
            self.assertIsNotNone(match, f"save step missing restore cache-hit guard: {save}")
            assert match is not None
            restore_id = match.group(1)
            pair_key = (job_name, restore_id)
            self.assertIn(pair_key, restores_by_job)
            restore = restores_by_job[pair_key]
            self.assertEqual(restore["paths"], save["paths"], f"path mismatch for {pair_key}")
            self.assertEqual(restore["key"], save["key"], f"key mismatch for {pair_key}")
            saves_by_key[str(save["key"])] = save

        for pair_key, restore in restores_by_job.items():
            restore_key = str(restore["key"])
            self.assertIn(restore_key, saves_by_key, f"restore {pair_key} has no matching save key")
            self.assertEqual(
                restore["paths"],
                saves_by_key[restore_key]["paths"],
                f"cross-job path mismatch for {pair_key}",
            )

    def test_android_unit_tests_tries_offline_on_exact_gradle_cache_hit(self) -> None:
        ci_yml = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        step_marker = "      - name: Run Android Kotlin unit tests\n"
        step_block = ci_yml.split(step_marker, 1)[1].split("\n      - name: ", 1)[0]
        self.assertIn("GRADLE_CACHE_HIT: ${{ steps.gradle-cache.outputs.cache-hit }}", step_block)
        self.assertIn("./gradlew --offline testDebugUnitTest", step_block)

        loop_start = step_block.index("          max_attempts=3\n")
        loop_end = step_block.index('          echo "::endgroup::"\n', loop_start)
        loop_lines = [
            ln[10:] if ln.startswith(" " * 10) else ln
            for ln in step_block[loop_start:loop_end].splitlines()
        ]
        harness = (
            "set -euo pipefail\n"
            'log_tmp="$(mktemp)"\n'
            'trap \'rm -f "$log_tmp"\' EXIT\n'
            + "\n".join(loop_lines)
            + '\nexit "$rc"\n'
        )

        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = pathlib.Path(tmpdir)

            def run_case(mode: str) -> tuple[subprocess.CompletedProcess[str], list[str]]:
                args_file = tmp / f"args-{mode}.log"
                args_file.write_text("", encoding="utf-8", newline="\n")
                gradlew = tmp / "gradlew"
                gradlew.write_text(
                    "#!/usr/bin/env bash\n"
                    f'printf "%s\\n" "$*" >> "{args_file}"\n'
                    f'if [ "{mode}" = "offline-hit" ]; then\n'
                    "  exit 0\n"
                    f'elif [ "{mode}" = "offline-miss" ] && [[ "$*" == *"--offline"* ]]; then\n'
                    '  echo "No cached version of org.example:dep:1.0 available for offline mode." >&2\n'
                    "  exit 1\n"
                    f'elif [ "{mode}" = "offline-miss" ]; then\n'
                    "  exit 0\n"
                    "else\n"
                    '  echo "SecurityStorageTest > fails FAILED" >&2\n'
                    "  exit 1\n"
                    "fi\n",
                    encoding="utf-8",
                    newline="\n",
                )
                gradlew.chmod(0o755)
                env = {**os.environ, "GRADLE_CACHE_HIT": "true"}
                proc = subprocess.run(
                    ["bash", "-c", harness],
                    cwd=tmp,
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                invocations = [
                    ln for ln in args_file.read_text(encoding="utf-8").splitlines() if ln.strip()
                ]
                return proc, invocations

            hit_proc, hit_invocations = run_case("offline-hit")
            self.assertEqual(hit_proc.returncode, 0, msg=hit_proc.stderr)
            self.assertEqual(len(hit_invocations), 1)
            self.assertIn("--offline", hit_invocations[0])

            miss_proc, miss_invocations = run_case("offline-miss")
            self.assertEqual(miss_proc.returncode, 0, msg=miss_proc.stderr)
            self.assertEqual(len(miss_invocations), 2)
            self.assertIn("--offline", miss_invocations[0])
            self.assertNotIn("--offline", miss_invocations[1])

            fail_proc, fail_invocations = run_case("test-fail")
            self.assertEqual(fail_proc.returncode, 1)
            self.assertEqual(len(fail_invocations), 1)
            self.assertIn("--offline", fail_invocations[0])

    def test_release_workflow_restores_caches_on_tag_dispatch_and_installs_gradle_mirror(self) -> None:
        ci_yml = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        release_yml = (REPO_ROOT / ".github" / "workflows" / "release.yml").read_text(encoding="utf-8")

        desktop_job = release_yml.split("  build-desktop-and-attest:\n", 1)[1].split(
            "\n  verify-daemon-reproducible:\n", 1
        )[0]
        android_job = release_yml.split("  build-android:\n", 1)[1].split("\n  sign-android:\n", 1)[0]
        sign_job = release_yml.split("  sign-android:\n", 1)[1].split("\n  sbom-cyclonedx:\n", 1)[0]

        ci_android_apk_job = ci_yml.split("  android-apk-verify:\n", 1)[1].split(
            "\n  android-emulator-perf:\n", 1
        )[0]
        ci_android_perf_job = ci_yml.split("  android-emulator-perf:\n", 1)[1].split(
            "\n  packaging-validate:\n", 1
        )[0]
        gradle_key = (
            "key: setup-java-${{ runner.os }}-x64-gradle-v3-"
            "${{ hashFiles('apps/bistre_app/android/gradle/wrapper/gradle-wrapper.properties', "
            "'apps/bistre_app/android/gradle/verification-metadata.xml') }}"
        )
        gradle_restore_prefix = "setup-java-${{ runner.os }}-x64-gradle-v3-"
        self.assertIn(gradle_key, ci_android_apk_job)
        self.assertIn(gradle_key, ci_android_perf_job)
        self.assertIn(gradle_key, android_job)
        self.assertIn(f"restore-keys: |\n            {gradle_restore_prefix}", android_job)
        self.assertIn("~/.gradle/caches/modules-2\n            ~/.gradle/wrapper/dists", android_job)
        self.assertNotIn("cache-dependency-path:", android_job)
        self.assertNotIn("actions/cache/save@", release_yml)

        install_cmd = (
            'cp .github/scripts/gradle-maven-mirror.init.gradle.kts '
            '"${HOME}/.gradle/init.d/gradle-maven-mirror.init.gradle.kts"'
        )
        self.assertIn(install_cmd, android_job)
        self.assertLess(android_job.index(install_cmd), android_job.index("flutter build apk"))

        self.assertIn("pub-cache: ${{ github.ref_type == 'tag' }}", desktop_job)
        self.assertIn("pub-cache: ${{ github.ref_type == 'tag' }}", android_job)
        self.assertNotIn("github.event_name != 'workflow_dispatch'", desktop_job)
        self.assertNotIn("github.event_name != 'workflow_dispatch'", android_job)

        self.assertIn("cache: false", sign_job)
        self.assertIn("pub-cache: false", sign_job)
        self.assertNotIn("actions/cache/restore@", sign_job)
        self.assertNotIn("cache: gradle", sign_job)


class ReleaseOtaManifestVerifyTests(unittest.TestCase):
    SCRIPT_PATH = SCRIPTS_DIR / "verify_release_manifest.py"

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = pathlib.Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _make_valid_dist_and_manifest(
        self, tag: str = "v2.7.0", repo: str = "baros4294/bistre"
    ) -> tuple[pathlib.Path, dict]:
        dist = self.tmp / "dist"
        dist.mkdir(exist_ok=True)
        asset_files = {
            "windows-x64": f"bistre-{tag}-windows-x64-setup.exe",
            "linux-x64": f"bistre-{tag}-linux-x64.AppImage",
            "linux-x64-deb": f"bistre-{tag}-linux-x64.deb",
            "linux-x64-rpm": f"bistre-{tag}-linux-x64.rpm",
            "android-arm64": f"bistre-{tag}-android-arm64.apk",
        }
        targets: dict[str, dict[str, object]] = {}
        for target, fname in asset_files.items():
            payload = f"payload-{target}".encode("utf-8")
            (dist / fname).write_bytes(payload)
            targets[target] = {
                "url": f"https://github.com/{repo}/releases/download/{tag}/{fname}",
                "sha256": hashlib.sha256(payload).hexdigest(),
                "size_bytes": len(payload),
            }
        manifest: dict[str, object] = {
            "format": 2,
            "semver": tag.removeprefix("v"),
            "track": "track_b",
            "release_notes": f"# Bistre {tag}\nRelease notes.",
            "expires_at_unix_ms": int(time.time() * 1000) + 86_400_000,
            "targets": targets,
        }
        return dist, manifest

    def _run_pre_sign(
        self,
        manifest: dict,
        *,
        release_tag: str = "v2.7.0",
        repo: str = "baros4294/bistre",
    ) -> subprocess.CompletedProcess[str]:
        unsigned_dir = self.tmp / "unsigned-manifest"
        unsigned_dir.mkdir(exist_ok=True)
        manifest_path = unsigned_dir / "manifest.json"
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8", newline="\n")
        return subprocess.run(
            [
                sys.executable,
                str(self.SCRIPT_PATH),
                "pre-sign",
                "--manifest",
                str(manifest_path),
                "--dist-dir",
                str(self.tmp / "dist"),
                "--tag",
                release_tag,
                "--repo",
                repo,
            ],
            cwd=self.tmp,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_release_workflow_runs_presign_before_secrets_and_postsign_once(self) -> None:
        release_yml = (REPO_ROOT / ".github" / "workflows" / "release.yml").read_text(encoding="utf-8")
        job_marker = "  sign-and-publish:\n"
        self.assertIn(job_marker, release_yml)
        sign_job = release_yml.split(job_marker, 1)[1]

        presign_idx = sign_job.index("verify_release_manifest.py pre-sign")
        secret_idx = sign_job.index("MINISIGN_SECRET_KEY:")
        postsign_idx = sign_job.index("verify_release_manifest.py post-sign")
        self.assertLess(presign_idx, secret_idx)
        self.assertLess(secret_idx, postsign_idx)

        secret_step = sign_job[secret_idx:postsign_idx]
        self.assertNotIn("minisign -V", secret_step)
        self.assertNotIn('"$minisign_bin" -V', secret_step)
        self.assertNotIn("OFFICIAL_RELEASE_PUBKEY_B64", secret_step)
        self.assertIn("shred -u", secret_step)

        postsign_step = sign_job[postsign_idx : sign_job.index("Create or update draft GitHub Release", postsign_idx)]
        self.assertNotIn("MINISIGN_SECRET_KEY", postsign_step)
        self.assertNotIn("python3 - <<'PY'", sign_job[: sign_job.index("Create or update draft GitHub Release")])

    def test_release_verify_script_matches_rust_ota_manifest_schema_and_asset_names(self) -> None:
        rust_src = (REPO_ROOT / "crates/bistre-core/src/ota/ota_manifest.rs").read_text(encoding="utf-8")

        target_block = re.search(r"const fn name\(self\) -> &'static str \{(.*?)\n    \}", rust_src, re.S)
        self.assertIsNotNone(target_block)
        rust_target_map = dict(re.findall(r"Self::(\w+)\s*=>\s*\"([^\"]+)\"", target_block.group(1)))
        self.assertEqual(set(rust_target_map.values()), set(verify_release_manifest.REQUIRED_TARGETS))

        asset_name_block = re.search(
            r"fn asset_file_name\(self, tag: &str\) -> String \{(.*?)\n    \}", rust_src, re.S
        )
        self.assertIsNotNone(asset_name_block)
        rust_asset_patterns = dict(
            re.findall(r'Self::(\w+)\s*=>\s*format!\("([^"]+)"\)', asset_name_block.group(1))
        )
        self.assertEqual(set(rust_asset_patterns.keys()), set(rust_target_map.keys()))
        for variant, target_name in rust_target_map.items():
            expected_name = rust_asset_patterns[variant].replace("{tag}", "v2.7.0")
            self.assertEqual(
                verify_release_manifest.expected_asset_filename(target_name, "v2.7.0"),
                expected_name,
            )

        manifest_block = re.search(r"struct OtaManifestV2 \{(.*?)\n\}", rust_src, re.S)
        self.assertIsNotNone(manifest_block)
        rust_top_fields = set(re.findall(r"pub\(crate\)\s+(\w+):", manifest_block.group(1)))
        self.assertEqual(rust_top_fields, set(verify_release_manifest.ALLOWED_TOP_KEYS))

        asset_block = re.search(r"struct OtaAsset \{(.*?)\n\}", rust_src, re.S)
        self.assertIsNotNone(asset_block)
        rust_asset_fields = set(re.findall(r"pub\(crate\)\s+(\w+):", asset_block.group(1)))
        self.assertEqual(rust_asset_fields, set(verify_release_manifest.ALLOWED_ASSET_KEYS))

    def test_release_verify_accepts_valid_ota_manifest_v2(self) -> None:
        _, manifest = self._make_valid_dist_and_manifest("v2.7.0")
        proc = self._run_pre_sign(manifest, release_tag="v2.7.0")
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn("5 target asset digest(s) pinned to baros4294/bistre@v2.7.0", proc.stdout)

    def test_release_verify_rejects_schema_url_and_integrity_drift(self) -> None:
        cases: list[tuple[str, str]] = [
            ("legacy_platforms_key", "unknown top-level field"),
            ("missing_targets_map", "missing targets map"),
            ("wrong_format", "format must be 2"),
            ("semver_mismatch", "does not match RELEASE_TAG"),
            ("expired_manifest", "expires_at_unix_ms"),
            ("missing_target", "missing required target"),
            ("unknown_target", "unknown target"),
            ("unknown_top_field", "unknown top-level field"),
            ("zero_size_bytes", "invalid size_bytes"),
            ("sha256_mismatch", "sha256 mismatch"),
            ("size_mismatch", "size mismatch"),
            ("missing_asset_file", "manifest asset missing"),
            ("third_party_https_origin", "does not match pinned release URL"),
            ("wrong_repo_prefix", "does not match pinned release URL"),
            ("wrong_tag_prefix", "does not match pinned release URL"),
            ("cross_mapped_platform_asset", "does not match pinned release URL"),
        ]
        for case_name, expected_err in cases:
            with self.subTest(case=case_name):
                dist, manifest = self._make_valid_dist_and_manifest("v2.7.0")
                targets = manifest["targets"]
                assert isinstance(targets, dict)
                if case_name == "legacy_platforms_key":
                    manifest["platforms"] = manifest.pop("targets")
                elif case_name == "missing_targets_map":
                    manifest.pop("targets")
                elif case_name == "wrong_format":
                    manifest["format"] = 1
                elif case_name == "semver_mismatch":
                    manifest["semver"] = "2.6.9"
                elif case_name == "expired_manifest":
                    manifest["expires_at_unix_ms"] = int(time.time() * 1000) - 1000
                elif case_name == "missing_target":
                    del targets["android-arm64"]
                elif case_name == "unknown_target":
                    targets["plan9-x64"] = dict(targets["linux-x64"])
                elif case_name == "unknown_top_field":
                    manifest["unexpected"] = True
                elif case_name == "zero_size_bytes":
                    targets["linux-x64"]["size_bytes"] = 0
                elif case_name == "sha256_mismatch":
                    targets["linux-x64"]["sha256"] = "0" * 64
                elif case_name == "size_mismatch":
                    targets["linux-x64"]["size_bytes"] = 999999
                elif case_name == "missing_asset_file":
                    (dist / "bistre-v2.7.0-linux-x64.AppImage").unlink()
                elif case_name == "third_party_https_origin":
                    targets["linux-x64"]["url"] = (
                        "https://attacker.example/evil/bistre-v2.7.0-linux-x64.AppImage"
                    )
                elif case_name == "wrong_repo_prefix":
                    targets["linux-x64"]["url"] = (
                        "https://github.com/attacker/bistre/releases/download/v2.7.0/bistre-v2.7.0-linux-x64.AppImage"
                    )
                elif case_name == "wrong_tag_prefix":
                    targets["linux-x64"]["url"] = (
                        "https://github.com/baros4294/bistre/releases/download/v2.6.0/bistre-v2.7.0-linux-x64.AppImage"
                    )
                elif case_name == "cross_mapped_platform_asset":
                    targets["linux-x64"] = dict(targets["android-arm64"])
                proc = self._run_pre_sign(manifest, release_tag="v2.7.0")
                self.assertNotEqual(proc.returncode, 0, msg=f"{case_name} unexpectedly passed")
                self.assertIn(expected_err, proc.stderr)

    def test_post_sign_invokes_minisign_once_with_embedded_pubkey_and_fails_closed(self) -> None:
        manifest_path = self.tmp / "manifest.json"
        sig_path = self.tmp / "manifest.json.minisig"
        manifest_path.write_text('{"format":2}\n', encoding="utf-8", newline="\n")
        sig_path.write_text("untrusted comment: test\nRWQx\n", encoding="utf-8", newline="\n")
        updater_rs = REPO_ROOT / "crates/bistre-core/src/ota/updater.rs"
        expected_pubkey = verify_release_manifest.read_pinned_pubkey(updater_rs)
        self.assertTrue(expected_pubkey)

        log_path = self.tmp / "minisign_args.log"
        fake_minisign = self.tmp / "fake-minisign"
        fake_minisign.write_text(
            f"#!/bin/sh\nprintf '%s\\n' \"$@\" > {json.dumps(str(log_path))}\nexit \"${{FAKE_MINISIGN_RC:-0}}\"\n",
            encoding="utf-8",
            newline="\n",
        )
        fake_minisign.chmod(0o755)

        ok = subprocess.run(
            [
                sys.executable,
                str(self.SCRIPT_PATH),
                "post-sign",
                "--manifest",
                str(manifest_path),
                "--signature",
                str(sig_path),
                "--updater-rs",
                str(updater_rs),
                "--minisign-bin",
                str(fake_minisign),
            ],
            cwd=self.tmp,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(ok.returncode, 0, msg=ok.stderr)
        self.assertEqual(
            log_path.read_text(encoding="utf-8").splitlines(),
            ["-V", "-P", expected_pubkey, "-m", str(manifest_path), "-x", str(sig_path)],
        )

        bad = subprocess.run(
            [
                sys.executable,
                str(self.SCRIPT_PATH),
                "post-sign",
                "--manifest",
                str(manifest_path),
                "--signature",
                str(sig_path),
                "--updater-rs",
                str(updater_rs),
                "--minisign-bin",
                str(fake_minisign),
            ],
            cwd=self.tmp,
            env={**os.environ, "FAKE_MINISIGN_RC": "1"},
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("minisign verification failed", bad.stderr)


class CiTieringAndPlannerTests(unittest.TestCase):
    @staticmethod
    def _load_planner():
        planner_dir = REPO_ROOT / "tools" / "bistre_guard" / "scripts"
        if str(planner_dir) not in sys.path:
            sys.path.insert(0, str(planner_dir))
        import ci_planner  # noqa: E402

        return ci_planner

    def test_pub_edit_in_bistre_core_selects_only_fast_linux_jobs(self) -> None:
        ci_planner = self._load_planner()
        flags = {
            "touches_lockfile": False,
            "touches_ffi_abi": False,
            "touches_public_api": True,
            "touches_platform_cfg": False,
            "touches_android_cfg": False,
        }
        plan = ci_planner.plan_single_pr(["crates/bistre-core/src/lib.rs"], flags)
        self.assertEqual(plan["selected_jobs"], ["guard-and-lint", "rust-linux"])
        outputs = ci_planner.format_outputs(plan)
        self.assertEqual(outputs["rust_linux"], "true")
        self.assertEqual(outputs["rust_windows"], "false")
        self.assertEqual(outputs["desktop_linux"], "false")
        self.assertEqual(outputs["desktop_windows"], "false")
        self.assertEqual(outputs["android"], "false")
        self.assertEqual(outputs["ffi_roundtrip"], "false")

    def test_platform_path_edits_select_matching_heavy_jobs(self) -> None:
        ci_planner = self._load_planner()
        empty_flags = {
            "touches_lockfile": False,
            "touches_ffi_abi": False,
            "touches_public_api": False,
            "touches_platform_cfg": False,
            "touches_android_cfg": False,
        }
        pr_excluded = {
            "rust-windows",
            "flutter-desktop-linux",
            "flutter-desktop-windows",
            "android-arm64-16kb",
            "packaging-validate",
        }

        # On PRs (is_main_commit=False), heavy/non-Linux jobs never trigger even on platform/manifest edits;
        # ffi-roundtrip runs on PRs only when FFI/bridge/manifest paths change.
        for files, flags, expect_ffi in (
            (["apps/bistre_app/android/app/build.gradle.kts"], empty_flags, False),
            (["apps/bistre_app/windows/runner/main.cpp"], empty_flags, False),
            (["apps/bistre_app/linux/my_application.cc"], empty_flags, False),
            (["packaging/linux/build-packages.sh"], empty_flags, False),
            (["crates/bistre-ffi/src/lib.rs"], {**empty_flags, "touches_ffi_abi": True}, True),
            (["apps/bistre_app/lib/bridge/api.dart"], empty_flags, True),
            (["Cargo.toml"], {**empty_flags, "touches_lockfile": True}, True),
            (["apps/bistre_app/integration_test/streaming_perf_test.dart"], empty_flags, False),
            (["tools/bistre_guard/lib/perf_runner.dart"], empty_flags, False),
        ):
            pr_plan = ci_planner.plan_single_pr(files, flags)
            self.assertEqual(set(pr_plan["selected_jobs"]) & pr_excluded, set(), msg=f"files={files}")
            pr_out = ci_planner.format_outputs(pr_plan)
            for key in ("rust_windows", "desktop_linux", "desktop_windows", "android", "packaging"):
                self.assertEqual(pr_out[key], "false", msg=f"files={files} key={key}")
            self.assertEqual(
                pr_out["ffi_roundtrip"],
                "true" if expect_ffi else "false",
                msg=f"files={files} key=ffi_roundtrip",
            )

        ffi_pr_plan = ci_planner.plan_single_pr(
            ["crates/bistre-ffi/src/lib.rs"], {**empty_flags, "touches_ffi_abi": True}
        )
        self.assertEqual(
            ffi_pr_plan["selected_jobs"],
            ["guard-and-lint", "rust-linux", "ffi-roundtrip", "flutter-test-linux"],
        )

        # On main commits (is_main_commit=True), 100% of matching platform/heavy jobs trigger.
        android_main = ci_planner.plan_single_pr(
            ["apps/bistre_app/android/app/build.gradle.kts"], empty_flags, is_main_commit=True
        )
        self.assertEqual(android_main["selected_jobs"], ["guard-and-lint", "android-arm64-16kb"])

        windows_main = ci_planner.plan_single_pr(
            ["apps/bistre_app/windows/runner/main.cpp"], empty_flags, is_main_commit=True
        )
        self.assertEqual(windows_main["selected_jobs"], ["guard-and-lint", "flutter-desktop-windows"])

        linux_main = ci_planner.plan_single_pr(
            ["apps/bistre_app/linux/my_application.cc"], empty_flags, is_main_commit=True
        )
        self.assertEqual(linux_main["selected_jobs"], ["guard-and-lint", "flutter-desktop-linux"])

        pkg_main = ci_planner.plan_single_pr(
            ["packaging/linux/build-packages.sh"], empty_flags, is_main_commit=True
        )
        self.assertIn("packaging-validate", pkg_main["selected_jobs"])

        cfg_plan = ci_planner.plan_single_pr(
            ["crates/bistre-core/src/platform/vault_key.rs"], empty_flags
        )
        self.assertEqual(cfg_plan["selected_jobs"], ["guard-and-lint", "rust-linux"])
        self.assertNotIn("rust-windows", cfg_plan["selected_jobs"])
        self.assertNotIn("flutter-desktop-windows", cfg_plan["selected_jobs"])
        self.assertNotIn("android-arm64-16kb", cfg_plan["selected_jobs"])

        ffi_main = ci_planner.plan_single_pr(
            ["crates/bistre-ffi/src/lib.rs"],
            {**empty_flags, "touches_ffi_abi": True},
            is_main_commit=True,
        )
        for job in ("rust-linux", "rust-windows", "ffi-roundtrip", "flutter-desktop-windows", "android-arm64-16kb"):
            self.assertIn(job, ffi_main["selected_jobs"])

        cargo_main = ci_planner.plan_single_pr(
            ["Cargo.toml"], {**empty_flags, "touches_lockfile": True}, is_main_commit=True
        )
        for job in ("rust-linux", "rust-windows", "flutter-desktop-linux", "flutter-desktop-windows", "android-arm64-16kb", "packaging-validate", "ffi-roundtrip"):
            self.assertIn(job, cargo_main["selected_jobs"])

        dart_ui_plan = ci_planner.plan_single_pr(["apps/bistre_app/lib/features/chat/chat_view.dart"], empty_flags)
        self.assertEqual(dart_ui_plan["selected_jobs"], ["guard-and-lint", "flutter-test-linux"])
        self.assertNotIn("flutter-desktop-windows", dart_ui_plan["selected_jobs"])

        perf_main_plan = ci_planner.plan_single_pr(
            ["apps/bistre_app/integration_test/streaming_perf_test.dart"],
            empty_flags,
            is_main_commit=True,
        )
        self.assertIn("flutter-desktop-linux", perf_main_plan["selected_jobs"])
        self.assertIn("flutter-desktop-windows", perf_main_plan["selected_jobs"])

    def test_ci_workflow_tiers_callgrind_enables_flutter_cache_and_raises_prune_cap(self) -> None:
        ci_yml = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        self.assertIn("schedule:\n    - cron:", ci_yml)
        self.assertIn("format('{0}-{1}', github.event_name, github.ref)", ci_yml)
        self.assertIn("cancel-in-progress: ${{ github.ref != 'refs/heads/main' }}", ci_yml)

        plan_job = ci_yml.split("  plan:\n", 1)[1].split("\n  guard-and-lint:\n", 1)[0]
        self.assertIn("fetch-depth: 1", plan_job)
        self.assertNotIn("fetch-depth: 0", plan_job)

        guard_job = ci_yml.split("  guard-and-lint:\n", 1)[1].split("\n  dart-lint:\n", 1)[0]
        self.assertNotIn("\n  guard-dart:\n", ci_yml)
        self.assertIn("fetch-depth: 1", guard_job)
        self.assertNotIn("fetch-depth: 0", guard_job)
        self.assertIn("bistre-lint-ast-bin-v1-", guard_job)
        self.assertIn("hashFiles('tools/bistre-lint-ast/**', 'Cargo.lock')", guard_job)
        self.assertNotIn("rust-ast-lint-v2", guard_job)
        self.assertIn("bistre-guard-bin-v1-", guard_job)
        self.assertIn("assertion-delta", guard_job)
        self.assertIn("dead-code --strict", guard_job)

        dart_lint_job = ci_yml.split("  dart-lint:\n", 1)[1].split("\n  workflow-security:\n", 1)[0]
        self.assertIn("if: needs.plan.outputs.dart_guard == 'true'", dart_lint_job)
        self.assertIn("dart-analyzer-v1-", dart_lint_job)

        workflow_sec_job = ci_yml.split("  workflow-security:\n", 1)[1].split("\n  rust-lint:\n", 1)[0]
        self.assertIn("ci-security-tools-v1-", workflow_sec_job)
        self.assertIn("needs.plan.outputs.security == 'true'", workflow_sec_job)

        rust_lint_job = ci_yml.split("  rust-lint:\n", 1)[1].split("\n  rust-test:\n", 1)[0]
        self.assertIn('cache-workspace-crates: "true"', rust_lint_job)
        self.assertIn("cargo fmt --all -- --check", rust_lint_job)
        self.assertIn("ffi-isolation", rust_lint_job)
        self.assertNotIn("cargo test --doc", rust_lint_job)
        self.assertNotIn("valgrind --tool=callgrind", rust_lint_job)

        rust_test_job = ci_yml.split("  rust-test:\n", 1)[1].split("\n  ffi-roundtrip:\n", 1)[0]
        self.assertIn("if: needs.plan.outputs.rust_test == 'true'", rust_test_job)
        self.assertIn("cache-shared-key: rust-fortress-v4-${{ matrix.os }}", rust_test_job)
        self.assertIn('cache-workspace-crates: "true"', rust_test_job)
        self.assertIn("include: ${{ fromJSON(needs.plan.outputs.rust_test_matrix) }}", rust_test_job)
        self.assertIn("mold-debs-v1-${{ runner.os }}-ubuntu-24.04", rust_test_job)
        self.assertIn("github.event_name == 'schedule'", rust_test_job)
        self.assertIn('nextest_profile="ci-fast"', rust_test_job)
        self.assertIn('--profile "$nextest_profile"', rust_test_job)
        self.assertIn('cargo test --doc --locked "${doctest_args[@]}"', rust_test_job)
        self.assertIn('is_main_or_nightly="true"', rust_test_job)
        self.assertNotIn("setup-flutter", rust_test_job)
        self.assertNotIn("in-process-engine", rust_test_job)
        self.assertNotIn("ffi_roundtrip_test.dart", rust_test_job)
        self.assertNotIn("valgrind --tool=callgrind", rust_test_job)
        self.assertNotIn("Bounded-Memory Stress", rust_test_job)

        ffi_roundtrip_job = ci_yml.split("  ffi-roundtrip:\n", 1)[1].split("\n  flutter-test:\n", 1)[0]
        self.assertIn("if: needs.plan.outputs.ffi_roundtrip == 'true'", ffi_roundtrip_job)
        self.assertIn("cache-shared-key: rust-ffi-v1-${{ matrix.os }}", ffi_roundtrip_job)
        self.assertIn('cache-workspace-crates: "true"', ffi_roundtrip_job)
        self.assertIn("github.ref == 'refs/heads/main'", ffi_roundtrip_job)
        self.assertIn("mold-debs-v1-${{ runner.os }}-ubuntu-24.04", ffi_roundtrip_job)
        self.assertIn("ffi_roundtrip_test.dart", ffi_roundtrip_job)
        self.assertIn("-p bistre-ffi --features in-process-engine", ffi_roundtrip_job)
        self.assertNotIn("cargo test --doc", ffi_roundtrip_job)

        android_apk_job = ci_yml.split("  android-apk-verify:\n", 1)[1].split("\n  android-emulator-perf:\n", 1)[0]
        self.assertIn("github.event_name == 'schedule'", android_apk_job)
        self.assertIn("github.event_name == 'merge_group'", android_apk_job)
        self.assertIn(
            "(github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main')",
            android_apk_job,
        )
        self.assertIn("verify-android-apk.sh", android_apk_job)
        self.assertIn("Run Android Kotlin unit tests", android_apk_job)
        self.assertNotIn("run-android-emulator-perf.sh", android_apk_job)

        android_perf_job = ci_yml.split("  android-emulator-perf:\n", 1)[1].split("\n  packaging-validate:\n", 1)[0]
        self.assertIn("github.event_name == 'schedule'", android_perf_job)
        self.assertIn("github.event_name == 'merge_group'", android_perf_job)
        self.assertIn(
            "(github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main')",
            android_perf_job,
        )
        self.assertNotIn("github.event_name == 'push'", android_perf_job)
        self.assertIn("--target-platform android-x64", android_perf_job)
        self.assertIn("run-android-emulator-perf.sh", android_perf_job)
        self.assertNotIn("verify-android-apk.sh", android_perf_job)

        pkg_job = ci_yml.split("  packaging-validate:\n", 1)[1].split("\n  rust-bench-stress:\n", 1)[0]
        self.assertIn("github.event_name != 'pull_request'", pkg_job)

        bench_job = ci_yml.split("  rust-bench-stress:\n", 1)[1].split("\n  ci-gate:\n", 1)[0]
        self.assertNotIn("github.event_name == 'push'", bench_job)
        self.assertIn("github.event_name == 'merge_group'", bench_job)
        self.assertIn(
            "(github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main')",
            bench_job,
        )
        self.assertIn("github.event_name == 'schedule'", bench_job)
        self.assertIn("valgrind --tool=callgrind", bench_job)
        self.assertIn("Bounded-Memory Stress", bench_job)

        gate_job = ci_yml.split("  ci-gate:\n", 1)[1].split("\n  prune-caches:\n", 1)[0]
        for needed in (
            "- guard-and-lint",
            "- dart-lint",
            "- workflow-security",
            "- rust-lint",
            "- rust-test",
            "- ffi-roundtrip",
            "- rust-bench-stress",
            "- flutter-test",
            "- flutter-goldens",
            "- android-apk-verify",
            "- android-emulator-perf",
        ):
            self.assertIn(needed, gate_job)
        self.assertNotIn("- guard-dart", gate_job)
        self.assertIn(
            "(github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main')",
            gate_job,
        )
        self.assertIn("PLAN_RUST_TEST: ${{ needs.plan.outputs.rust_test }}", gate_job)
        self.assertIn("PLAN_ANDROID_PERF:", gate_job)
        self.assertIn('require guard-and-lint "$RES_GUARD"', gate_job)
        self.assertNotIn('require guard-dart', gate_job)
        self.assertIn('optional dart-lint "$PLAN_DART_LINT" "$RES_DART_LINT"', gate_job)
        self.assertIn('optional workflow-security "$PLAN_WORKFLOW_SECURITY" "$RES_WORKFLOW_SECURITY"', gate_job)
        self.assertIn('optional rust-lint "$PLAN_RUST" "$RES_RUST_LINT"', gate_job)
        self.assertIn('optional rust-test "$PLAN_RUST_TEST" "$RES_RUST_TEST"', gate_job)
        self.assertIn('optional ffi-roundtrip "$PLAN_FFI_ROUNDTRIP" "$RES_FFI_ROUNDTRIP"', gate_job)
        self.assertIn('optional rust-bench-stress "$PLAN_BENCH_STRESS" "$RES_BENCH_STRESS"', gate_job)
        self.assertIn('optional flutter-test "$PLAN_FLUTTER" "$RES_FLUTTER"', gate_job)
        self.assertIn('optional flutter-goldens "$PLAN_FLUTTER" "$RES_FLUTTER_GOLDENS"', gate_job)
        self.assertIn('optional android-apk-verify "$PLAN_ANDROID" "$RES_ANDROID_APK"', gate_job)
        self.assertIn('optional android-emulator-perf "$PLAN_ANDROID_PERF" "$RES_ANDROID_PERF"', gate_job)

        flutter_action_calls = re.findall(r"uses: \./\.github/actions/setup-flutter", ci_yml)
        self.assertEqual(len(flutter_action_calls), 9)
        setup_flutter_action = (REPO_ROOT / ".github" / "actions" / "setup-flutter" / "action.yml").read_text(
            encoding="utf-8"
        )
        self.assertIn("uses: subosito/flutter-action@", setup_flutter_action)
        self.assertIn("cache: true", setup_flutter_action)
        self.assertNotIn("cache: false", setup_flutter_action)

        prune_job = ci_yml.split("  prune-caches:\n", 1)[1].split("\n  trigger-release-tag:\n", 1)[0]
        prune_script = (SCRIPTS_DIR / "prune_caches.py").read_text(encoding="utf-8")
        self.assertNotIn("is_legacy_flutter_sdk", prune_job)
        self.assertNotIn("is_legacy_flutter_sdk", prune_script)
        self.assertIn("python3 .github/scripts/prune_caches.py", prune_job)
        self.assertIn("bistre-lint-ast-bin-v", prune_script)
        self.assertIn("bistre-guard-bin-v", prune_script)
        self.assertIn("bistre-desktop-rust-bin-v", prune_script)
        self.assertIn("9.5 * 1024 * 1024 * 1024", prune_job)
        self.assertIn("9.5 * 1024 * 1024 * 1024", prune_script)
        self.assertIn("9.50 GiB", prune_job)
        self.assertNotIn("7.5 * 1024 * 1024 * 1024", prune_job)
        self.assertNotIn("7.5 * 1024 * 1024 * 1024", prune_script)
        self.assertNotIn("2.2 * 1024 * 1024 * 1024", prune_job)
        self.assertNotIn("2.2 * 1024 * 1024 * 1024", prune_script)

    def test_pr_scoped_workflow_dispatch_plans_goldens_and_hands_off_to_automerge(self) -> None:
        ci_planner = self._load_planner()
        self.assertTrue(ci_planner.is_pr_scoped_dispatch("workflow_dispatch", "main", "123"))
        self.assertFalse(ci_planner.is_pr_scoped_dispatch("workflow_dispatch", "main", ""))
        self.assertFalse(ci_planner.is_pr_scoped_dispatch("workflow_dispatch", "main", "123;id"))
        self.assertFalse(ci_planner.is_pr_scoped_dispatch("workflow_dispatch", "dev", "123"))
        self.assertFalse(ci_planner.is_pr_scoped_dispatch("push", "main", "123"))

        with tempfile.TemporaryDirectory() as tmp:
            changed = pathlib.Path(tmp) / "changed.txt"
            changed.write_text("apps/bistre_app/test/goldens/linux/chat_dark.png\n", encoding="utf-8")

            scoped = subprocess.run(
                [
                    sys.executable,
                    str(REPO_ROOT / "tools" / "bistre_guard" / "scripts" / "ci_planner.py"),
                    "--event",
                    "workflow_dispatch",
                    "--base-ref",
                    "main",
                    "--pr-number",
                    "77",
                    "--changed-file",
                    str(changed),
                ],
                cwd=str(REPO_ROOT),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(scoped.returncode, 0, msg=scoped.stderr)
            scoped_data = json.loads(scoped.stdout)
            self.assertEqual(scoped_data["plan"]["selected_jobs"], ["guard-and-lint", "flutter-test-linux"])
            self.assertEqual(scoped_data["outputs"]["flutter"], "true")
            self.assertEqual(scoped_data["outputs"]["rust_linux"], "false")

            unscoped = subprocess.run(
                [
                    sys.executable,
                    str(REPO_ROOT / "tools" / "bistre_guard" / "scripts" / "ci_planner.py"),
                    "--event",
                    "workflow_dispatch",
                    "--changed-file",
                    str(changed),
                ],
                cwd=str(REPO_ROOT),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(unscoped.returncode, 0, msg=unscoped.stderr)
            unscoped_data = json.loads(unscoped.stdout)
            self.assertEqual(unscoped_data["plan"]["selected_jobs"], list(ci_planner.ALL_JOBS))

        ci_yml = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        top_block = ci_yml.split("\njobs:\n", 1)[0]
        self.assertIn("pr_number:", top_block)
        self.assertIn("base_ref:", top_block)

        bench_job = ci_yml.split("  rust-bench-stress:\n", 1)[1].split("\n  ci-gate:\n", 1)[0]
        self.assertIn(
            "(github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main')",
            bench_job,
        )
        gate_job = ci_yml.split("  ci-gate:\n", 1)[1].split("\n  prune-caches:\n", 1)[0]
        self.assertIn(
            "(github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main')",
            gate_job,
        )

        self.assertIn("\n  trigger-stitch-automerge:\n", ci_yml)
        handoff_job = ci_yml.split("\n  trigger-stitch-automerge:\n", 1)[1]
        self.assertIn("needs: [plan, ci-gate]", handoff_job)
        self.assertIn("needs.ci-gate.result == 'success'", handoff_job)
        self.assertIn("needs.plan.outputs.pr_scoped_dispatch == 'true'", handoff_job)
        self.assertIn("github.event_name == 'workflow_dispatch'", handoff_job)
        self.assertIn("github.ref != 'refs/heads/main'", handoff_job)
        self.assertIn("actions: write", handoff_job)
        self.assertNotIn("actions/checkout", handoff_job)

        if os.name != "nt":
            script = ReleaseTagWorkflowTests._extract_run_script(handoff_job)
            gh_mock = """#!/usr/bin/env python3
import json, os, sys
with open(os.environ["MOCK_GH_LOG"], "a", encoding="utf-8") as fh:
    fh.write(json.dumps(sys.argv[1:]) + "\\n")
sys.exit(0)
"""
            runner = ReleaseTagWorkflowTests()
            proc_ok, calls_ok = runner._run_with_mock_gh(
                script,
                gh_mock,
                {"REPO": "baros4294/bistre", "PR_NUMBER": "321", "BASE_REF": "main"},
            )
            self.assertEqual(proc_ok.returncode, 0, msg=proc_ok.stderr)
            self.assertEqual(
                calls_ok,
                [["workflow", "run", "stitch-automerge.yml", "--repo", "baros4294/bistre", "--ref", "main", "-f", "pr_number=321"]],
            )

            proc_bad_pr, calls_bad_pr = runner._run_with_mock_gh(
                script,
                gh_mock,
                {"REPO": "baros4294/bistre", "PR_NUMBER": "321;rm", "BASE_REF": "main"},
            )
            self.assertNotEqual(proc_bad_pr.returncode, 0)
            self.assertEqual(calls_bad_pr, [])

            proc_bad_base, calls_bad_base = runner._run_with_mock_gh(
                script,
                gh_mock,
                {"REPO": "baros4294/bistre", "PR_NUMBER": "321", "BASE_REF": "feature"},
            )
            self.assertNotEqual(proc_bad_base.returncode, 0)
            self.assertEqual(calls_bad_base, [])

    @staticmethod
    def _extract_step_run_script(workflow_text: str, step_name: str) -> str:
        marker = f"      - name: {step_name}\n"
        block = workflow_text.split(marker, 1)[1]
        run_marker = "        run: |\n"
        idx = block.index(run_marker) + len(run_marker)
        lines = []
        for ln in block[idx:].splitlines():
            if ln.startswith("          "):
                lines.append(ln[10:])
            elif ln == "":
                lines.append("")
            else:
                break
        return "\n".join(lines) + "\n"

    @staticmethod
    def _parse_github_output(path: pathlib.Path) -> dict[str, str]:
        parsed: dict[str, str] = {}
        for line in path.read_text(encoding="utf-8").splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                parsed[k] = v
        return parsed

    def test_ci_planner_scopes_main_commits_and_honors_full_and_manifest_fallbacks(self) -> None:
        ci_planner = self._load_planner()
        self.assertTrue(ci_planner.should_plan_selectively("pull_request", ""))
        self.assertTrue(
            ci_planner.should_plan_selectively(
                "workflow_dispatch", "refs/heads/chore/sync-linux-goldens-1234567"
            )
        )
        self.assertFalse(ci_planner.should_plan_selectively("workflow_dispatch", "refs/heads/main"))
        self.assertTrue(ci_planner.should_plan_selectively("push", "refs/heads/main"))
        self.assertFalse(
            ci_planner.should_plan_selectively("workflow_dispatch", "refs/heads/main", full=True)
        )
        self.assertFalse(ci_planner.should_plan_selectively("workflow_dispatch", ""))
        self.assertFalse(ci_planner.should_plan_selectively("push", "refs/heads/feature"))
        self.assertFalse(ci_planner.should_plan_selectively("schedule", "refs/heads/main"))
        self.assertFalse(ci_planner.should_plan_selectively("merge_group", "refs/heads/main"))

        with tempfile.TemporaryDirectory() as td:
            changed = pathlib.Path(td) / "changed.txt"
            changed.write_text(
                "apps/bistre_app/test/goldens/linux/matrix-chat-day-desktop-100-en.png\n",
                encoding="utf-8",
            )
            planner_path = REPO_ROOT / "tools" / "bistre_guard" / "scripts" / "ci_planner.py"

            non_main = subprocess.run(
                [
                    sys.executable,
                    str(planner_path),
                    "--event",
                    "workflow_dispatch",
                    "--ref",
                    "refs/heads/chore/sync-linux-goldens-1234567",
                    "--changed-file",
                    str(changed),
                ],
                cwd=REPO_ROOT,
                capture_output=True,
                text=True,
                check=True,
            )
            non_main_data = json.loads(non_main.stdout)
            self.assertEqual(
                non_main_data["plan"]["selected_jobs"],
                ["guard-and-lint", "flutter-test-linux"],
            )
            self.assertEqual(non_main_data["outputs"]["flutter"], "true")
            self.assertEqual(non_main_data["outputs"]["dart_guard"], "true")
            self.assertEqual(non_main_data["outputs"]["rust_linux"], "false")
            self.assertEqual(non_main_data["outputs"]["android"], "false")

            main_dispatch = subprocess.run(
                [
                    sys.executable,
                    str(planner_path),
                    "--event",
                    "workflow_dispatch",
                    "--ref",
                    "refs/heads/main",
                    "--changed-file",
                    str(changed),
                ],
                cwd=REPO_ROOT,
                capture_output=True,
                text=True,
                check=True,
            )
            main_data = json.loads(main_dispatch.stdout)
            self.assertEqual(main_data["plan"]["selected_jobs"], list(ci_planner.ALL_JOBS))
            self.assertEqual(len(json.loads(main_data["outputs"]["rust_test_matrix"])), 6)
            self.assertEqual(main_data["outputs"]["rust_test"], "true")

            schedule_main = subprocess.run(
                [
                    sys.executable,
                    str(planner_path),
                    "--event",
                    "schedule",
                    "--ref",
                    "refs/heads/main",
                ],
                cwd=REPO_ROOT,
                capture_output=True,
                text=True,
                check=True,
            )
            schedule_data = json.loads(schedule_main.stdout)
            self.assertEqual(schedule_data["plan"]["selected_jobs"], list(ci_planner.ALL_JOBS))
            self.assertEqual(len(json.loads(schedule_data["outputs"]["rust_test_matrix"])), 6)

            main_full = subprocess.run(
                [
                    sys.executable,
                    str(planner_path),
                    "--event",
                    "workflow_dispatch",
                    "--ref",
                    "refs/heads/main",
                    "--full",
                    "--changed-file",
                    str(changed),
                ],
                cwd=REPO_ROOT,
                capture_output=True,
                text=True,
                check=True,
            )
            main_full_data = json.loads(main_full.stdout)
            self.assertEqual(main_full_data["plan"]["selected_jobs"], list(ci_planner.ALL_JOBS))
            self.assertEqual(main_full_data["outputs"]["dart_guard"], "true")
            self.assertEqual(main_full_data["outputs"]["rust_full_workspace"], "true")
            self.assertEqual(len(json.loads(main_full_data["outputs"]["rust_test_matrix"])), 6)

            manifest_changed = pathlib.Path(td) / "manifest.txt"
            manifest_changed.write_text("pubspec.yaml\n", encoding="utf-8")
            main_manifest = subprocess.run(
                [
                    sys.executable,
                    str(planner_path),
                    "--event",
                    "push",
                    "--ref",
                    "refs/heads/main",
                    "--changed-file",
                    str(manifest_changed),
                ],
                cwd=REPO_ROOT,
                capture_output=True,
                text=True,
                check=True,
            )
            manifest_data = json.loads(main_manifest.stdout)
            self.assertEqual(manifest_data["plan"]["selected_jobs"], list(ci_planner.ALL_JOBS))
            self.assertEqual(manifest_data["outputs"]["rust_windows"], "true")
            self.assertEqual(manifest_data["outputs"]["rust_os_matrix"], '["ubuntu-24.04","windows-2025"]')
            self.assertEqual(manifest_data["outputs"]["rust_test"], "true")
            self.assertEqual(len(json.loads(manifest_data["outputs"]["rust_test_matrix"])), 6)

            win_script_changed = pathlib.Path(td) / "win_script.txt"
            win_script_changed.write_text(".github/scripts/ensure-windows-unzip.sh\n", encoding="utf-8")
            win_script_push = subprocess.run(
                [
                    sys.executable,
                    str(planner_path),
                    "--event",
                    "push",
                    "--ref",
                    "refs/heads/main",
                    "--changed-file",
                    str(win_script_changed),
                ],
                cwd=REPO_ROOT,
                capture_output=True,
                text=True,
                check=True,
            )
            win_script_data = json.loads(win_script_push.stdout)
            self.assertEqual(win_script_data["outputs"]["rust_linux"], "false")
            self.assertEqual(win_script_data["outputs"]["rust_windows"], "true")
            self.assertEqual(win_script_data["outputs"]["rust_os_matrix"], '["windows-2025"]')
            self.assertEqual(win_script_data["outputs"]["rust_test"], "true")
            self.assertEqual(len(json.loads(win_script_data["outputs"]["rust_test_matrix"])), 4)

            rust_changed = pathlib.Path(td) / "rust.txt"
            rust_changed.write_text("crates/bistre-daemon/src/main.rs\n", encoding="utf-8")
            rust_pr = subprocess.run(
                [
                    sys.executable,
                    str(planner_path),
                    "--event",
                    "pull_request",
                    "--changed-file",
                    str(rust_changed),
                ],
                cwd=REPO_ROOT,
                capture_output=True,
                text=True,
                check=True,
            )
            rust_pr_data = json.loads(rust_pr.stdout)
            self.assertEqual(rust_pr_data["outputs"]["dart_guard"], "false")
            self.assertEqual(rust_pr_data["outputs"]["rust_full_workspace"], "false")
            self.assertEqual(rust_pr_data["outputs"]["impacted_crates"], '["bistre-daemon"]')

            omitted_ref = subprocess.run(
                [
                    sys.executable,
                    str(planner_path),
                    "--event",
                    "workflow_dispatch",
                    "--changed-file",
                    str(changed),
                ],
                cwd=REPO_ROOT,
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(
                json.loads(omitted_ref.stdout)["plan"]["selected_jobs"],
                list(ci_planner.ALL_JOBS),
            )

    def test_rust_jobs_strip_cr_from_impacted_crates(self) -> None:
        ci_yml = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        rust_lint_job = ci_yml.split("  rust-lint:\n", 1)[1].split("\n  rust-test:\n", 1)[0]
        rust_test_job = ci_yml.split("  rust-test:\n", 1)[1].split("\n  ffi-roundtrip:\n", 1)[0]

        expected_loop = (
            "while IFS= read -r crate; do\n"
            "              crate=\"${crate%$'\\r'}\"\n"
            "              [ -n \"$crate\" ] && impacted_list+=(\"$crate\")\n"
            "            done < <(jq -r '.[]' <<<\"$IMPACTED_CRATES\")"
        )
        self.assertIn(expected_loop, rust_lint_job)
        self.assertIn(expected_loop, rust_test_job)

        bash_probe = (
            "set -euo pipefail\n"
            "impacted_list=()\n"
            "while IFS= read -r crate; do\n"
            "  crate=\"${crate%$'\\r'}\"\n"
            "  [ -n \"$crate\" ] && impacted_list+=(\"$crate\")\n"
            "done < <(printf 'bistre-core\\r\\nbistre-storage\\r\\n\\r\\n')\n"
            "printf '%s|' \"${impacted_list[@]}\"\n"
        )
        proc = subprocess.run(
            ["bash", "-c", bash_probe],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(proc.stdout, "bistre-core|bistre-storage|")

    def test_ci_workflow_duration_optimizations_and_main_diff_planning(self) -> None:
        ci_yml = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")

        guard_job = ci_yml.split("  guard-and-lint:\n", 1)[1].split("\n  dart-lint:\n", 1)[0]
        self.assertLess(
            guard_job.index("id: ast-bin-cache"),
            guard_job.index("name: Setup Rust toolchain (cache miss fallback)"),
        )
        self.assertLess(
            guard_job.index("id: guard-bin-cache"),
            guard_job.index("name: Setup Flutter SDK (cache miss fallback)"),
        )
        self.assertIn(
            "if: steps.ast-bin-cache.outputs.cache-hit != 'true'",
            guard_job,
        )
        self.assertIn(
            "if: steps.guard-bin-cache.outputs.cache-hit != 'true'",
            guard_job,
        )
        self.assertNotIn("|| needs.plan.outputs.rust_linux == 'true'", guard_job)
        self.assertNotIn("|| github.event_name != 'pull_request'", guard_job)
        self.assertNotIn("cargo fmt --all -- --check", guard_job)
        self.assertIn("bistre-guard-bin-v1-", guard_job)
        self.assertNotIn("dart analyze", guard_job)
        self.assertNotIn("\n  guard-dart:\n", ci_yml)

        dart_lint_job = ci_yml.split("  dart-lint:\n", 1)[1].split("\n  workflow-security:\n", 1)[0]
        self.assertIn("if: needs.plan.outputs.dart_guard == 'true'", dart_lint_job)
        self.assertIn("dart analyze --fatal-infos --fatal-warnings", dart_lint_job)
        self.assertIn("dart test tools/bistre_lints tools/bistre_i18n tools/bistre_guard", dart_lint_job)

        workflow_sec_job = ci_yml.split("  workflow-security:\n", 1)[1].split("\n  rust-lint:\n", 1)[0]
        self.assertIn('run_par_gate "actionlint"', workflow_sec_job)
        self.assertIn('run_par_gate "zizmor"', workflow_sec_job)
        self.assertIn('run_par_gate "ci_scripts"', workflow_sec_job)
        self.assertIn('run_par_gate "mutants_manifest"', workflow_sec_job)
        self.assertIn("id: security-tools-cache", workflow_sec_job)
        self.assertIn("ci-security-tools-v1-${{ runner.os }}-actionlint-1.7.12-zizmor-1.33.1", workflow_sec_job)

        top_env = ci_yml.split("\njobs:\n", 1)[0]
        self.assertIn('PROPTEST_CASES: "8"', top_env)
        self.assertNotIn('CARGO_PROFILE_TEST_DEBUG: "0"', top_env)
        rust_lint_section = ci_yml.split("  rust-lint:\n", 1)[1].split("\n  rust-test:\n", 1)[0]
        rust_test_section = ci_yml.split("  rust-test:\n", 1)[1].split("\n  ffi-roundtrip:\n", 1)[0]
        ffi_section = ci_yml.split("  ffi-roundtrip:\n", 1)[1].split("\n  flutter-test:\n", 1)[0]
        self.assertNotIn('CARGO_PROFILE_TEST_DEBUG: "0"', rust_lint_section)
        self.assertIn('CARGO_PROFILE_TEST_DEBUG: "0"', rust_test_section)
        self.assertIn('CARGO_PROFILE_TEST_DEBUG: "0"', ffi_section)
        nextest_toml = (REPO_ROOT / ".config" / "nextest.toml").read_text(encoding="utf-8")
        self.assertIn("[profile.fast]", nextest_toml)
        self.assertIn("[profile.ci-fast]", nextest_toml)
        for heavy_bin in (
            "office_text_alloc",
            "sandbox_confinement_redteam",
            "skill_zip_fuzz",
            "privacy_fail_closed_proptest",
            "storage_resilience_fuzz",
            "stress_contention",
            "perf_benchmarks",
            "callgrind_harness",
        ):
            self.assertIn(heavy_bin, nextest_toml)

        core_toml = (REPO_ROOT / "crates" / "bistre-core" / "Cargo.toml").read_text(encoding="utf-8")
        storage_toml = (REPO_ROOT / "crates" / "bistre-storage" / "Cargo.toml").read_text(encoding="utf-8")
        self.assertIn("heavy-tests = []", core_toml)
        self.assertIn("heavy-tests = []", storage_toml)
        self.assertIn('required-features = ["heavy-tests"]', core_toml)
        self.assertIn('required-features = ["heavy-tests"]', storage_toml)

        rust_lint_job = ci_yml.split("  rust-lint:\n", 1)[1].split("\n  rust-test:\n", 1)[0]
        self.assertNotIn("apt-get install -y --no-install-recommends mold", rust_lint_job)
        self.assertIn("cache-shared-key: rust-lint-v2-${{ matrix.os }}", rust_lint_job)
        self.assertIn("id: guard-bin-cache", rust_lint_job)
        self.assertIn("if: steps.guard-bin-cache.outputs.cache-hit != 'true'", rust_lint_job)
        self.assertIn("IMPACTED_CRATES: ${{ needs.plan.outputs.impacted_crates }}", rust_lint_job)
        self.assertIn("cargo fmt --all -- --check", rust_lint_job)
        self.assertNotIn("cargo test --doc", rust_lint_job)

        rust_test_job = ci_yml.split("  rust-test:\n", 1)[1].split("\n  ffi-roundtrip:\n", 1)[0]
        self.assertIn("RUST_FULL_WORKSPACE: ${{ needs.plan.outputs.rust_full_workspace }}", rust_test_job)
        self.assertIn("IMPACTED_CRATES: ${{ needs.plan.outputs.impacted_crates }}", rust_test_job)
        self.assertIn('--partition "count:${SHARD_INDEX}/${SHARD_TOTAL}"', rust_test_job)
        self.assertIn("sudo dpkg -i", rust_test_job)
        self.assertIn('need_daemon_before_nextest="true"', rust_test_job)
        self.assertLess(
            rust_test_job.index('run_gate "Build Daemon for FFI IPC Tests"'),
            rust_test_job.index('run_nextest "$nextest_label"'),
        )

        ffi_roundtrip_job = ci_yml.split("  ffi-roundtrip:\n", 1)[1].split("\n  flutter-test:\n", 1)[0]
        self.assertIn("cargo build --locked -p bistre-daemon -p bistre-ffi", ffi_roundtrip_job)
        self.assertIn("sudo dpkg -i", ffi_roundtrip_job)
        self.assertIn("ffi_roundtrip_test.dart", ffi_roundtrip_job)

        flutter_job = ci_yml.split("  flutter-test:\n", 1)[1].split("\n  flutter-goldens:\n", 1)[0]
        self.assertIn("id: guard-bin-cache", flutter_job)
        self.assertIn("shard: [0, 1]", flutter_job)
        self.assertIn('SHARD_TOTAL: "2"', flutter_job)
        self.assertIn("SHARD_INDEX: ${{ matrix.shard }}", flutter_job)
        self.assertIn(
            'flutter test --no-pub -j 2 --exclude-tags ffi "${shard_files[@]}" --reporter json',
            flutter_job,
        )
        self.assertIn('check-test-runtimes "$report_json"', flutter_job)
        self.assertNotIn("test/gallery_test.dart", flutter_job)

        goldens_job = ci_yml.split("  flutter-goldens:\n", 1)[1].split("\n  flutter-desktop:\n", 1)[0]
        self.assertIn("if: needs.plan.outputs.flutter == 'true'", goldens_job)
        self.assertIn("noto-arabic-font-ubuntu-24.04-v1", goldens_job)
        self.assertIn(
            "env BISTRE_GOLDENS=compare flutter test --no-pub -P gallery test/gallery_test.dart",
            goldens_job,
        )
        self.assertNotIn("test/shards/", goldens_job)

        desktop_job = ci_yml.split("  flutter-desktop:\n", 1)[1].split("\n  android-apk-verify:\n", 1)[0]
        self.assertIn("github.event_name == 'schedule'", desktop_job)
        self.assertIn("github.event_name == 'merge_group'", desktop_job)
        self.assertIn(
            "(github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main')",
            desktop_job,
        )
        self.assertIn("fetch-depth: 1", desktop_job)
        self.assertNotIn("fetch-depth: 0", desktop_job)
        self.assertIn("id: desktop-rust-bin-cache", desktop_job)
        self.assertIn(
            "bistre-desktop-rust-bin-v1-${{ runner.os }}-${{ env.RUST_VERSION }}-${{ hashFiles('crates/**', 'Cargo.toml', 'Cargo.lock') }}",
            desktop_job,
        )
        self.assertLess(
            desktop_job.index("id: desktop-rust-bin-cache"),
            desktop_job.index("name: Setup Rust toolchain and desktop release cache"),
        )
        self.assertIn("if: steps.desktop-rust-bin-cache.outputs.cache-hit != 'true'", desktop_job)
        self.assertIn("DESKTOP_RUST_BIN_CACHE_HIT: ${{ steps.desktop-rust-bin-cache.outputs.cache-hit }}", desktop_job)
        self.assertIn("Save cached desktop release Rust binaries on main", desktop_job)
        self.assertIn("./target/release/bistre-daemon --health-check", desktop_job)

        bench_job = ci_yml.split("  rust-bench-stress:\n", 1)[1].split("\n  ci-gate:\n", 1)[0]
        self.assertIn("needs.plan.outputs.rust_linux == 'true'", bench_job)

        ci_plan_script = self._extract_step_run_script(
            ci_yml, "Plan affected jobs from changed paths"
        )
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            repo = tmp / "repo"
            repo.mkdir()
            planner_dst = repo / "tools" / "bistre_guard" / "scripts" / "ci_planner.py"
            planner_dst.parent.mkdir(parents=True)
            planner_dst.write_bytes(
                (REPO_ROOT / "tools" / "bistre_guard" / "scripts" / "ci_planner.py").read_bytes()
            )
            (repo / "README.md").write_text("base\n", encoding="utf-8")

            def git(*args: str) -> str:
                res = subprocess.run(
                    ["git", *args],
                    cwd=repo,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                return res.stdout.strip()

            git("init", "-b", "main")
            git("config", "user.email", "test@example.com")
            git("config", "user.name", "Test")
            git("add", ".")
            git("commit", "-m", "init")
            first_sha = git("rev-parse", "HEAD")

            rs = repo / "crates" / "bistre-core" / "src" / "sample.rs"
            rs.parent.mkdir(parents=True)
            rs.write_text("fn sample() {}\n", encoding="utf-8")
            git("add", ".")
            git("commit", "-m", "core edit")
            second_sha = git("rev-parse", "HEAD")

            def run_plan(env_extra: dict[str, str]) -> dict[str, str]:
                out_file = tmp / f"out_{len(list(tmp.glob('out_*')))}.txt"
                out_file.write_text("", encoding="utf-8")
                runner_tmp = tmp / "runner_tmp"
                runner_tmp.mkdir(exist_ok=True)
                env = {
                    **os.environ,
                    "GITHUB_OUTPUT": str(out_file),
                    "RUNNER_TEMP": str(runner_tmp),
                    "REPO": "baros4294/bistre",
                    "GH_TOKEN": "",
                    "BASE_SHA": "",
                    "BEFORE_SHA": "",
                    "INPUT_FULL": "false",
                    **env_extra,
                }
                subprocess.run(
                    ["bash", "-c", ci_plan_script],
                    cwd=repo,
                    env=env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                return self._parse_github_output(out_file)

            scoped_main = run_plan(
                {
                    "EVENT_NAME": "push",
                    "GITHUB_REF": "refs/heads/main",
                    "BEFORE_SHA": first_sha,
                    "HEAD_SHA": second_sha,
                }
            )
            self.assertEqual(scoped_main["rust_linux"], "true")
            self.assertEqual(scoped_main["rust_windows"], "true")
            self.assertEqual(scoped_main["rust_test"], "true")
            self.assertEqual(len(json.loads(scoped_main["rust_test_matrix"])), 6)
            self.assertEqual(scoped_main["dart_guard"], "false")
            self.assertEqual(scoped_main["rust_full_workspace"], "false")
            self.assertEqual(scoped_main["flutter"], "false")
            self.assertEqual(scoped_main["android"], "false")
            self.assertEqual(
                json.loads(scoped_main["impacted_crates"]),
                ["bistre-core", "bistre-daemon", "bistre-ffi"],
            )

            # Multi-commit push on main diffs before..sha selectively across all pushed commits.
            ui_file = repo / "apps" / "bistre_app" / "lib" / "sample.dart"
            ui_file.parent.mkdir(parents=True)
            ui_file.write_text("void sample() {}\n", encoding="utf-8")
            git("add", ".")
            git("commit", "-m", "ui edit")
            third_sha = git("rev-parse", "HEAD")

            multi_commit_selective = run_plan(
                {
                    "EVENT_NAME": "push",
                    "GITHUB_REF": "refs/heads/main",
                    "BEFORE_SHA": first_sha,
                    "HEAD_SHA": third_sha,
                }
            )
            self.assertEqual(multi_commit_selective["rust_linux"], "true")
            self.assertEqual(multi_commit_selective["flutter"], "true")
            self.assertEqual(multi_commit_selective["dart_guard"], "true")
            self.assertEqual(multi_commit_selective["android"], "false")
            self.assertEqual(multi_commit_selective["rust_windows"], "true")
            self.assertEqual(len(json.loads(multi_commit_selective["rust_test_matrix"])), 6)

            # Release commit push on main triggers full push:main checks including 4-way Windows nextest.
            (repo / "Cargo.toml").write_text('[workspace.package]\nversion = "2.9.1"\n', encoding="utf-8")
            git("add", ".")
            git("commit", "-m", "chore(release): release v2.9.1")
            release_sha = git("rev-parse", "HEAD")

            release_push = run_plan(
                {
                    "EVENT_NAME": "push",
                    "GITHUB_REF": "refs/heads/main",
                    "BEFORE_SHA": third_sha,
                    "HEAD_SHA": release_sha,
                }
            )
            self.assertEqual(release_push["rust_windows"], "true")
            self.assertEqual(release_push["desktop_windows"], "true")
            self.assertEqual(release_push["desktop_linux"], "true")
            self.assertEqual(release_push["android"], "true")
            self.assertEqual(release_push["packaging"], "true")
            self.assertEqual(release_push["rust_test"], "true")
            self.assertEqual(len(json.loads(release_push["rust_test_matrix"])), 6)

            # workflow_dispatch on main and nightly schedule run the unconditional full matrix including 4-way Windows nextest.
            for event_name in ("workflow_dispatch", "schedule"):
                full_unconditional = run_plan(
                    {
                        "EVENT_NAME": event_name,
                        "GITHUB_REF": "refs/heads/main",
                        "HEAD_SHA": second_sha,
                    }
                )
                self.assertEqual(full_unconditional["rust_windows"], "true")
                self.assertEqual(full_unconditional["android"], "true")
                self.assertEqual(full_unconditional["dart_guard"], "true")
                self.assertEqual(full_unconditional["rust_full_workspace"], "true")
                self.assertEqual(full_unconditional["rust_test"], "true")
                self.assertEqual(len(json.loads(full_unconditional["rust_test_matrix"])), 6)

            # push: main falls back to full push:main matrix when before is zero, missing, or unreachable.
            for label, bad_before in (
                ("zero", "0" * 40),
                ("missing", ""),
                ("unreachable", "b" * 40),
            ):
                fallback_push = run_plan(
                    {
                        "EVENT_NAME": "push",
                        "GITHUB_REF": "refs/heads/main",
                        "BEFORE_SHA": bad_before,
                        "HEAD_SHA": third_sha,
                    }
                )
                self.assertEqual(fallback_push["rust_windows"], "true", msg=label)
                self.assertEqual(fallback_push["android"], "true", msg=label)
                self.assertEqual(fallback_push["rust_test"], "true", msg=label)
                self.assertEqual(len(json.loads(fallback_push["rust_test_matrix"])), 6, msg=label)

            pr_fallback = run_plan(
                {
                    "EVENT_NAME": "pull_request",
                    "GITHUB_REF": "refs/pull/42/merge",
                    "BASE_SHA": second_sha,
                    "HEAD_SHA": second_sha,
                }
            )
            self.assertEqual(pr_fallback["rust_linux"], "true")
            self.assertEqual(pr_fallback["flutter"], "true")
            self.assertEqual(pr_fallback["rust_windows"], "false")
            self.assertEqual(pr_fallback["desktop_linux"], "false")
            self.assertEqual(pr_fallback["desktop_windows"], "false")
            self.assertEqual(pr_fallback["android"], "false")
            self.assertEqual(pr_fallback["packaging"], "false")
            self.assertEqual(pr_fallback["ffi_roundtrip"], "false")
            self.assertEqual(len(json.loads(pr_fallback["rust_test_matrix"])), 2)

            pr_dispatch_fallback = run_plan(
                {
                    "EVENT_NAME": "workflow_dispatch",
                    "GITHUB_REF": "refs/heads/chore/pr-branch",
                    "INPUT_BASE_REF": "main",
                    "INPUT_PR_NUMBER": "42",
                    "HEAD_SHA": second_sha,
                }
            )
            self.assertEqual(pr_dispatch_fallback["pr_scoped_dispatch"], "true")
            self.assertEqual(pr_dispatch_fallback["rust_linux"], "true")
            self.assertEqual(pr_dispatch_fallback["rust_windows"], "false")
            self.assertEqual(pr_dispatch_fallback["android"], "false")
            self.assertEqual(pr_dispatch_fallback["packaging"], "false")
            self.assertEqual(pr_dispatch_fallback["ffi_roundtrip"], "false")

    def test_flutter_two_shard_matrix_partitions_all_shards_and_aligns_guard_cache_key(self) -> None:
        ci_yml = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")

        expected_guard_key = (
            "bistre-guard-bin-v1-${{ runner.os }}-${{ env.FLUTTER_VERSION }}-"
            "${{ hashFiles('tools/bistre_guard/bin/**', 'tools/bistre_guard/lib/**', "
            "'tools/bistre_guard/pubspec.yaml', 'tools/bistre_i18n/lib/**', "
            "'tools/bistre_i18n/pubspec.yaml', 'pubspec.lock') }}"
        )
        guard_keys = re.findall(r"key:\s*(bistre-guard-bin-v1-[^\n]+)", ci_yml)
        self.assertEqual(len(guard_keys), 5)
        for key in guard_keys:
            self.assertEqual(key.strip(), expected_guard_key)
            self.assertNotIn("tools/bistre_guard/**", key)
            self.assertNotIn("tools/bistre_i18n/**", key)

        flutter_job = ci_yml.split("  flutter-test:\n", 1)[1].split("\n  flutter-goldens:\n", 1)[0]
        self.assertIn("fail-fast: false", flutter_job)
        self.assertIn("shard: [0, 1]", flutter_job)
        gate_job = ci_yml.split("  ci-gate:\n", 1)[1].split("\n  prune-caches:\n", 1)[0]
        self.assertIn("- flutter-test", gate_job)
        self.assertIn('optional flutter-test "$PLAN_FLUTTER" "$RES_FLUTTER"', gate_job)

        shard_dir = REPO_ROOT / "apps" / "bistre_app" / "test" / "shards"
        all_shards = sorted(p.name for p in shard_dir.glob("*_test.dart"))
        self.assertEqual(len(all_shards), 4)

        assigned: dict[int, list[str]] = {}
        for shard_idx in (0, 1):
            proc = subprocess.run(
                [
                    "bash",
                    "-c",
                    (
                        "set -euo pipefail; "
                        "mapfile -t all_shards < <(find test/shards -maxdepth 1 -type f -name '*_test.dart' | LC_ALL=C sort); "
                        "for idx in \"${!all_shards[@]}\"; do "
                        "  if [ $((idx % SHARD_TOTAL)) -eq \"$SHARD_INDEX\" ]; then "
                        "    printf '%s\\n' \"${all_shards[$idx]}\"; "
                        "  fi; "
                        "done"
                    ),
                ],
                cwd=REPO_ROOT / "apps" / "bistre_app",
                env={**os.environ, "SHARD_INDEX": str(shard_idx), "SHARD_TOTAL": "2"},
                capture_output=True,
                text=True,
                check=True,
            )
            assigned[shard_idx] = [line.strip() for line in proc.stdout.splitlines() if line.strip()]

        self.assertEqual(len(assigned[0]), 2)
        self.assertEqual(len(assigned[1]), 2)
        self.assertEqual(set(assigned[0]) & set(assigned[1]), set())
        self.assertEqual(
            sorted(pathlib.Path(p).name for p in assigned[0] + assigned[1]),
            all_shards,
        )

    def test_discover_workspace_crates_uses_tomllib_and_matches_cargo_metadata(self) -> None:
        ci_planner = self._load_planner()
        planner_src = (REPO_ROOT / "tools" / "bistre_guard" / "scripts" / "ci_planner.py").read_text(
            encoding="utf-8"
        )
        self.assertNotIn('"cargo", "metadata"', planner_src)
        self.assertIn("tomllib", planner_src)

        discovered = ci_planner.discover_workspace_crates(REPO_ROOT)
        self.assertIn("bistre-core", discovered)
        self.assertIn("bistre-ffi", discovered)
        self.assertIn("bistre-daemon", discovered)
        self.assertIn("bistre-lint-ast", discovered)

        # Verify exact graph parity with `cargo metadata --no-deps --format-version 1` when cargo is available.
        cargo_proc = subprocess.run(
            ["cargo", "metadata", "--no-deps", "--format-version", "1", "--offline"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            check=False,
        )
        if cargo_proc.returncode == 0:
            meta = json.loads(cargo_proc.stdout)
            workspace_ids = set(meta.get("workspace_members", []))
            cargo_pkgs: dict[str, tuple[dict, str]] = {}
            for pkg in meta.get("packages", []):
                if pkg.get("id") not in workspace_ids:
                    continue
                rel_dir = pathlib.Path(pkg["manifest_path"]).parent.relative_to(REPO_ROOT).as_posix().rstrip("/")
                if rel_dir not in ("", "."):
                    cargo_pkgs[pkg["name"]] = (pkg, rel_dir)
            expected = {
                name: {
                    "rel_dir": rel_dir,
                    "workspace_deps": sorted(
                        {
                            dep["name"]
                            for dep in pkg.get("dependencies", [])
                            if dep["name"] in cargo_pkgs and dep.get("path")
                        }
                    ),
                    "platform_cfg_files": [],
                }
                for name, (pkg, rel_dir) in sorted(cargo_pkgs.items())
            }
            self.assertEqual(discovered, expected)

        # Verify glob members, exclude, target/dev/build deps, renamed path deps, and invalid TOML fallback.
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "Cargo.toml").write_text(
                '[workspace]\n'
                'members = ["crates/*"]\n'
                'exclude = ["crates/ignored"]\n'
                '[workspace.dependencies]\n'
                'alpha = { path = "crates/alpha" }\n',
                encoding="utf-8",
            )
            for crate_name, body in (
                ("alpha", '[package]\nname = "alpha"\n'),
                (
                    "beta",
                    '[package]\nname = "beta"\n'
                    '[dependencies]\nalpha.workspace = true\n'
                    '[target.\'cfg(unix)\'.dev-dependencies]\n'
                    'a_alias = { package = "alpha", path = "../alpha" }\n',
                ),
                ("ignored", '[package]\nname = "ignored"\n'),
            ):
                cdir = root / "crates" / crate_name
                cdir.mkdir(parents=True)
                (cdir / "Cargo.toml").write_text(body, encoding="utf-8")

            custom = ci_planner.discover_workspace_crates(root)
            self.assertEqual(sorted(custom.keys()), ["alpha", "beta"])
            self.assertEqual(custom["beta"]["workspace_deps"], ["alpha"])

            (root / "Cargo.toml").write_text("not valid toml === [\n", encoding="utf-8")
            self.assertEqual(ci_planner.discover_workspace_crates(root), ci_planner.DEFAULT_RUST_CRATES)

    def test_ci_workflow_analyzer_cache_gradle_trim_and_prearchived_stress(self) -> None:
        ci_yml = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")

        setup_flutter_action = (REPO_ROOT / ".github" / "actions" / "setup-flutter" / "action.yml").read_text(
            encoding="utf-8"
        )
        self.assertIn("flutter pub get --enforce-lockfile --offline", setup_flutter_action)

        dart_lint_job = ci_yml.split("  dart-lint:\n", 1)[1].split("\n  workflow-security:\n", 1)[0]
        self.assertIn("id: dart-analyzer-cache", dart_lint_job)
        self.assertIn("dart-analyzer-v1-${{ runner.os }}-${{ env.FLUTTER_VERSION }}-", dart_lint_job)
        self.assertIn('rm -rf "${HOME}/.dartServer/.plugin_manager"', dart_lint_job)
        self.assertIn("Save cached Dart analyzer driver on main", dart_lint_job)
        self.assertIn("uses: ./.github/actions/setup-flutter", dart_lint_job)

        flutter_job = ci_yml.split("  flutter-test:\n", 1)[1].split("\n  flutter-goldens:\n", 1)[0]
        self.assertIn("uses: ./.github/actions/setup-flutter", flutter_job)

        android_apk_job = ci_yml.split("  android-apk-verify:\n", 1)[1].split("\n  android-emulator-perf:\n", 1)[0]
        self.assertIn("setup-java-${{ runner.os }}-x64-gradle-v3-", android_apk_job)
        self.assertIn("~/.gradle/caches/modules-2", android_apk_job)
        self.assertIn("~/.gradle/wrapper/dists", android_apk_job)
        self.assertIn("Trim ephemeral Gradle caches before save", android_apk_job)
        self.assertIn("./gradlew --stop", android_apk_job)
        self.assertLess(
            android_apk_job.index("Trim ephemeral Gradle caches before save"),
            android_apk_job.index("Save Gradle cache on main"),
        )

        android_perf_job = ci_yml.split("  android-emulator-perf:\n", 1)[1].split("\n  packaging-validate:\n", 1)[0]
        self.assertIn("setup-java-${{ runner.os }}-x64-gradle-v3-", android_perf_job)
        self.assertIn("~/.gradle/caches/modules-2", android_perf_job)

        bench_job = ci_yml.split("  rust-bench-stress:\n", 1)[1].split("\n  ci-gate:\n", 1)[0]
        self.assertIn("cargo nextest archive --locked -p bistre-core --features heavy-tests --test stress_contention --test office_text_alloc", bench_job)
        self.assertIn("--features heavy-tests --test callgrind_harness", bench_job)
        self.assertIn('--archive-file "$stress_archive" --workspace-remap . --profile ci', bench_job)
        self.assertNotIn("sudo -n env BISTRE_STRESS_RUN=1 systemd-run --scope -p MemoryHigh=256M", bench_job)

    def test_planner_gates_docs_scripts_and_emits_sharded_rust_test_matrix(self) -> None:
        ci_planner = self._load_planner()
        empty_flags = {
            "touches_lockfile": False,
            "touches_ffi_abi": False,
            "touches_public_api": False,
            "touches_platform_cfg": False,
            "touches_android_cfg": False,
        }

        docs_plan = ci_planner.plan_single_pr(["CONTRIBUTING.md", "docs/specs/00-architecture.md"], empty_flags)
        self.assertEqual(docs_plan["selected_jobs"], ["guard-and-lint"])
        docs_out = ci_planner.format_outputs(docs_plan)
        self.assertEqual(docs_out["dart_guard"], "false")
        self.assertEqual(docs_out["security"], "false")
        self.assertEqual(docs_out["rust_test_matrix"], "[]")

        design_plan = ci_planner.plan_single_pr(["docs/DESIGN.md"], empty_flags)
        design_out = ci_planner.format_outputs(design_plan)
        self.assertEqual(design_out["dart_guard"], "true")
        self.assertEqual(design_out["flutter"], "true")

        script_plan = ci_planner.plan_single_pr(["tools/bistre_guard/scripts/ci_planner.py"], empty_flags)
        script_out = ci_planner.format_outputs(script_plan)
        self.assertEqual(script_out["security"], "true")
        self.assertEqual(script_out["dart_guard"], "false")
        self.assertEqual(script_out["flutter"], "false")

        rust_plan = ci_planner.plan_single_pr(["crates/bistre-storage/src/lib.rs"], empty_flags)
        rust_out = ci_planner.format_outputs(rust_plan)
        linux_matrix = json.loads(rust_out["rust_test_matrix"])
        self.assertEqual(
            linux_matrix,
            [
                {"os": "ubuntu-24.04", "shard": 1, "shards": 2, "label": "ubuntu-24.04, shard 1/2"},
                {"os": "ubuntu-24.04", "shard": 2, "shards": 2, "label": "ubuntu-24.04, shard 2/2"},
            ],
        )

        ffi_pr_plan = ci_planner.plan_single_pr(
            ["crates/bistre-ffi/src/lib.rs"], {**empty_flags, "touches_ffi_abi": True}
        )
        ffi_pr_matrix = json.loads(ci_planner.format_outputs(ffi_pr_plan)["rust_test_matrix"])
        self.assertEqual(len(ffi_pr_matrix), 2)
        self.assertTrue(all(entry["os"] == "ubuntu-24.04" for entry in ffi_pr_matrix))

        ffi_main_plan = ci_planner.plan_single_pr(
            ["crates/bistre-ffi/src/lib.rs"],
            {**empty_flags, "touches_ffi_abi": True},
            is_main_commit=True,
        )
        ffi_main_out = ci_planner.format_outputs(ffi_main_plan)
        self.assertEqual(ffi_main_out["rust_os_matrix"], '["ubuntu-24.04","windows-2025"]')
        self.assertEqual(ffi_main_out["rust_test"], "true")
        ffi_main_matrix = json.loads(ffi_main_out["rust_test_matrix"])
        self.assertEqual(len(ffi_main_matrix), 6)
        self.assertEqual(sum(1 for entry in ffi_main_matrix if entry["os"] == "ubuntu-24.04"), 2)
        self.assertEqual(sum(1 for entry in ffi_main_matrix if entry["os"] == "windows-2025"), 4)

        nightly_full_out = ci_planner.format_outputs(
            {
                "selected_jobs": list(ci_planner.ALL_JOBS),
                "impacted_crates": [],
                "dart_guard": True,
                "rust_full_workspace": True,
            }
        )
        nightly_matrix = json.loads(nightly_full_out["rust_test_matrix"])
        self.assertEqual(len(nightly_matrix), 6)
        self.assertEqual(
            nightly_matrix[2:],
            [
                {"os": "windows-2025", "shard": 1, "shards": 4, "label": "windows-2025, shard 1/4"},
                {"os": "windows-2025", "shard": 2, "shards": 4, "label": "windows-2025, shard 2/4"},
                {"os": "windows-2025", "shard": 3, "shards": 4, "label": "windows-2025, shard 3/4"},
                {"os": "windows-2025", "shard": 4, "shards": 4, "label": "windows-2025, shard 4/4"},
            ],
        )

    def test_ci_and_codeql_plan_steps_scope_non_main_workflow_dispatch_against_origin_main(
        self,
    ) -> None:
        ci_planner = self._load_planner()
        ci_yml = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        codeql_yml = (REPO_ROOT / ".github" / "workflows" / "codeql.yml").read_text(
            encoding="utf-8"
        )
        self.assertIn("GITHUB_REF: ${{ github.ref }}", ci_yml)
        self.assertIn("HEAD_SHA: ${{ github.event.pull_request.head.sha || github.sha }}", ci_yml)
        self.assertIn("GITHUB_REF: ${{ github.ref }}", codeql_yml)
        self.assertIn("HEAD_SHA: ${{ github.sha }}", codeql_yml)

        ci_plan_script = self._extract_step_run_script(
            ci_yml, "Plan affected jobs from changed paths"
        )
        codeql_plan_script = self._extract_step_run_script(
            codeql_yml, "Select CodeQL languages from changed paths"
        )

        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            repo = tmp / "repo"
            repo.mkdir()
            planner_dst = repo / "tools" / "bistre_guard" / "scripts" / "ci_planner.py"
            planner_dst.parent.mkdir(parents=True)
            planner_dst.write_bytes(
                (REPO_ROOT / "tools" / "bistre_guard" / "scripts" / "ci_planner.py").read_bytes()
            )
            (repo / "README.md").write_text("base\n", encoding="utf-8")

            def git(*args: str) -> str:
                res = subprocess.run(
                    ["git", *args],
                    cwd=repo,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                return res.stdout.strip()

            git("init", "-b", "main")
            git("config", "user.email", "test@example.com")
            git("config", "user.name", "Test")
            git("add", ".")
            git("commit", "-m", "init")
            main_sha = git("rev-parse", "HEAD")
            git("update-ref", "refs/remotes/origin/main", main_sha)

            def run_plan(script: str, env_extra: dict[str, str]) -> dict[str, str]:
                out_file = tmp / f"gh_out_{len(list(tmp.glob('gh_out_*')))}.txt"
                out_file.write_text("", encoding="utf-8")
                runner_tmp = tmp / "runner_tmp"
                runner_tmp.mkdir(exist_ok=True)
                env = {
                    **os.environ,
                    "GITHUB_OUTPUT": str(out_file),
                    "RUNNER_TEMP": str(runner_tmp),
                    "REPO": "baros4294/bistre",
                    "GH_TOKEN": "",
                    "BASE_SHA": "",
                    **env_extra,
                }
                subprocess.run(
                    ["bash", "-c", script],
                    cwd=repo,
                    env=env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                return self._parse_github_output(out_file)

            # 1. Non-main PNG-only golden-sync branch
            git("checkout", "-b", "chore/sync-linux-goldens-1234567")
            png = repo / "apps" / "bistre_app" / "test" / "goldens" / "linux" / "sample.png"
            png.parent.mkdir(parents=True)
            png.write_bytes(b"\x89PNG\r\n\x1a\n")
            git("add", ".")
            git("commit", "-m", "update golden")
            golden_sha = git("rev-parse", "HEAD")

            ci_golden = run_plan(
                ci_plan_script,
                {
                    "EVENT_NAME": "workflow_dispatch",
                    "GITHUB_REF": "refs/heads/chore/sync-linux-goldens-1234567",
                    "HEAD_SHA": golden_sha,
                },
            )
            self.assertEqual(ci_golden["flutter"], "true")
            self.assertEqual(ci_golden["rust_linux"], "false")
            self.assertEqual(ci_golden["rust_windows"], "false")
            self.assertEqual(ci_golden["desktop_linux"], "false")
            self.assertEqual(ci_golden["desktop_windows"], "false")
            self.assertEqual(ci_golden["android"], "false")
            self.assertEqual(ci_golden["packaging"], "false")
            self.assertEqual(ci_golden["security"], "false")

            codeql_golden = run_plan(
                codeql_plan_script,
                {
                    "EVENT_NAME": "workflow_dispatch",
                    "GITHUB_REF": "refs/heads/chore/sync-linux-goldens-1234567",
                    "HEAD_SHA": golden_sha,
                },
            )
            self.assertEqual(codeql_golden["languages"], "[]")

            # 2. Non-main Rust-only branch -> CodeQL selects only rust
            git("checkout", "main")
            git("checkout", "-b", "feat/rust-change")
            rs = repo / "crates" / "bistre-core" / "src" / "sample.rs"
            rs.parent.mkdir(parents=True)
            rs.write_text("pub fn sample() {}\n", encoding="utf-8")
            git("add", ".")
            git("commit", "-m", "rust change")
            rust_sha = git("rev-parse", "HEAD")

            codeql_rust = run_plan(
                codeql_plan_script,
                {
                    "EVENT_NAME": "workflow_dispatch",
                    "GITHUB_REF": "refs/heads/feat/rust-change",
                    "HEAD_SHA": rust_sha,
                },
            )
            self.assertEqual(codeql_rust["languages"], '["rust"]')

            # 3. refs/heads/main dispatch -> full matrix for both CI and CodeQL
            ci_main = run_plan(
                ci_plan_script,
                {
                    "EVENT_NAME": "workflow_dispatch",
                    "GITHUB_REF": "refs/heads/main",
                    "HEAD_SHA": main_sha,
                },
            )
            self.assertEqual(ci_main["rust_linux"], "true")
            self.assertEqual(ci_main["rust_windows"], "true")
            self.assertEqual(ci_main["android"], "true")
            plan_json = json.loads(
                (tmp / "runner_tmp" / "bistre-ci" / "plan.json").read_text(encoding="utf-8")
            )
            self.assertEqual(plan_json["plan"]["selected_jobs"], list(ci_planner.ALL_JOBS))

            codeql_main = run_plan(
                codeql_plan_script,
                {
                    "EVENT_NAME": "workflow_dispatch",
                    "GITHUB_REF": "refs/heads/main",
                    "HEAD_SHA": main_sha,
                },
            )
            self.assertEqual(codeql_main["languages"], '["rust","actions"]')

            # 4. Empty diff on non-main dispatch -> fail closed to full matrix
            ci_empty = run_plan(
                ci_plan_script,
                {
                    "EVENT_NAME": "workflow_dispatch",
                    "GITHUB_REF": "refs/heads/feat/no-diff",
                    "HEAD_SHA": main_sha,
                },
            )
            self.assertEqual(ci_empty["rust_windows"], "true")
            self.assertEqual(ci_empty["android"], "true")

            codeql_empty = run_plan(
                codeql_plan_script,
                {
                    "EVENT_NAME": "workflow_dispatch",
                    "GITHUB_REF": "refs/heads/feat/no-diff",
                    "HEAD_SHA": main_sha,
                },
            )
            self.assertEqual(codeql_empty["languages"], '["rust","actions"]')

            # 5. Missing origin/main -> fail closed to full matrix
            git("update-ref", "-d", "refs/remotes/origin/main")
            ci_no_base = run_plan(
                ci_plan_script,
                {
                    "EVENT_NAME": "workflow_dispatch",
                    "GITHUB_REF": "refs/heads/chore/sync-linux-goldens-1234567",
                    "HEAD_SHA": golden_sha,
                },
            )
            self.assertEqual(ci_no_base["rust_windows"], "true")
            self.assertEqual(ci_no_base["android"], "true")

            codeql_no_base = run_plan(
                codeql_plan_script,
                {
                    "EVENT_NAME": "workflow_dispatch",
                    "GITHUB_REF": "refs/heads/chore/sync-linux-goldens-1234567",
                    "HEAD_SHA": golden_sha,
                },
            )
            self.assertEqual(codeql_no_base["languages"], '["rust","actions"]')


class ReleaseTagWorkflowTests(unittest.TestCase):
    @staticmethod
    def _extract_run_script(block: str) -> str:
        marker = "        run: |\n"
        idx = block.index(marker) + len(marker)
        lines = []
        for ln in block[idx:].splitlines():
            if ln.startswith("          "):
                lines.append(ln[10:])
            elif ln == "":
                lines.append("")
            else:
                break
        return "\n".join(lines) + "\n"

    @staticmethod
    def _write_executable(path: pathlib.Path, content: str) -> None:
        path.write_text(content, encoding="utf-8", newline="\n")
        path.chmod(0o755)

    def _run_with_mock_gh(
        self,
        script: str,
        gh_body: str,
        env_extra: dict[str, str],
    ) -> tuple[subprocess.CompletedProcess[str], list[list[str]]]:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = pathlib.Path(tmp)
            bin_dir = tmp_path / "bin"
            bin_dir.mkdir()
            calls_log = tmp_path / "gh_calls.jsonl"
            state_dir = tmp_path / "state"
            state_dir.mkdir()
            self._write_executable(bin_dir / "gh", gh_body)
            self._write_executable(bin_dir / "sleep", "#!/usr/bin/env bash\nexit 0\n")
            env = {
                **os.environ,
                "PATH": f"{bin_dir}:{os.environ.get('PATH', '')}",
                "MOCK_GH_LOG": str(calls_log),
                "MOCK_GH_STATE": str(state_dir),
                **env_extra,
            }
            proc = subprocess.run(
                ["bash", "-c", script],
                capture_output=True,
                text=True,
                env=env,
                check=False,
            )
            calls = []
            if calls_log.exists():
                for ln in calls_log.read_text(encoding="utf-8").splitlines():
                    if ln.strip():
                        calls.append(json.loads(ln))
            return proc, calls

    def test_ci_trigger_release_tag_job_contract_and_dispatch_behavior(self) -> None:
        ci_yml = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        self.assertIn("\n  trigger-release-tag:\n", ci_yml)
        trigger_job = ci_yml.split("\n  trigger-release-tag:\n", 1)[1]
        self.assertIn("needs: [ci-gate, prune-caches]", trigger_job)
        self.assertIn("needs.ci-gate.result == 'success'", trigger_job)
        self.assertIn("needs.prune-caches.result == 'success'", trigger_job)
        self.assertIn("github.ref == 'refs/heads/main'", trigger_job)
        self.assertIn("github.event_name == 'workflow_dispatch'", trigger_job)
        self.assertNotIn("github.actor ==", trigger_job)
        self.assertIn("contents: read", trigger_job)
        self.assertIn("actions: write", trigger_job)
        self.assertNotIn("actions/checkout", trigger_job)

        script = self._extract_run_script(trigger_job)
        sha = "a" * 40
        cargo_b64 = "W3dvcmtzcGFjZS5wYWNrYWdlXQp2ZXJzaW9uID0gIjIuOS4wIgo="
        gh_mock = """#!/usr/bin/env python3
import json, os, pathlib, sys
args = sys.argv[1:]
with open(os.environ["MOCK_GH_LOG"], "a", encoding="utf-8") as fh:
    fh.write(json.dumps(args) + "\\n")
if args[:1] == ["api"]:
    endpoint = args[1]
    if endpoint.endswith("/commits/main"):
        print(os.environ["MOCK_MAIN_SHA"])
        sys.exit(0)
    if "/contents/Cargo.toml?ref=" in endpoint:
        print(os.environ["MOCK_CARGO_B64"])
        sys.exit(0)
    if "/git/ref/tags/v2.9.0" in endpoint:
        sys.exit(0 if os.environ.get("MOCK_TAG_EXISTS") == "1" else 1)
    if "/actions/workflows/release-tag.yml/runs?" in endpoint:
        print(os.environ.get("MOCK_ACTIVE_RUN", ""))
        sys.exit(0)
if args[:2] == ["workflow", "run"]:
    sys.exit(0)
sys.exit(2)
"""
        proc, calls = self._run_with_mock_gh(
            script,
            gh_mock,
            {
                "REPO": "baros4294/bistre",
                "TESTED_SHA": sha,
                "MOCK_MAIN_SHA": sha,
                "MOCK_CARGO_B64": cargo_b64,
                "MOCK_TAG_EXISTS": "0",
                "MOCK_ACTIVE_RUN": "",
            },
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn(
            f"repos/baros4294/bistre/actions/workflows/release-tag.yml/runs?branch=main&head_sha={sha}&per_page=10",
            [c[1] for c in calls if c[:1] == ["api"] and len(c) > 1],
        )
        self.assertIn(
            ["workflow", "run", "release-tag.yml", "--repo", "baros4294/bistre", "--ref", "main", "-f", f"tested_sha={sha}"],
            calls,
        )

        proc_tagged, calls_tagged = self._run_with_mock_gh(
            script,
            gh_mock,
            {
                "REPO": "baros4294/bistre",
                "TESTED_SHA": sha,
                "MOCK_MAIN_SHA": sha,
                "MOCK_CARGO_B64": cargo_b64,
                "MOCK_TAG_EXISTS": "1",
                "MOCK_ACTIVE_RUN": "",
            },
        )
        self.assertEqual(proc_tagged.returncode, 0, proc_tagged.stderr)
        self.assertFalse(any(c[:2] == ["workflow", "run"] for c in calls_tagged))

        proc_active, calls_active = self._run_with_mock_gh(
            script,
            gh_mock,
            {
                "REPO": "baros4294/bistre",
                "TESTED_SHA": sha,
                "MOCK_MAIN_SHA": sha,
                "MOCK_CARGO_B64": cargo_b64,
                "MOCK_TAG_EXISTS": "0",
                "MOCK_ACTIVE_RUN": "12345",
            },
        )
        self.assertEqual(proc_active.returncode, 0, proc_active.stderr)
        self.assertFalse(any(c[:2] == ["workflow", "run"] for c in calls_active))

    def test_release_tag_workflow_dispatch_and_workflow_run_behavior(self) -> None:
        wf = (REPO_ROOT / ".github" / "workflows" / "release-tag.yml").read_text(encoding="utf-8")
        self.assertIn("workflow_run:", wf)
        self.assertIn("workflow_dispatch:", wf)
        self.assertIn("tested_sha:", wf)
        self.assertIn("github.event_name == 'workflow_dispatch'", wf)
        self.assertIn("github.event.workflow_run.conclusion == 'success'", wf)

        script = self._extract_run_script(wf)
        sha = "b" * 40
        cargo_b64 = "W3dvcmtzcGFjZS5wYWNrYWdlXQp2ZXJzaW9uID0gIjIuOS4wIgo="
        gh_mock = """#!/usr/bin/env python3
import json, os, pathlib, sys
args = sys.argv[1:]
with open(os.environ["MOCK_GH_LOG"], "a", encoding="utf-8") as fh:
    fh.write(json.dumps(args) + "\\n")
state_dir = pathlib.Path(os.environ["MOCK_GH_STATE"])
if args[:1] == ["api"]:
    endpoint = args[1]
    if endpoint.endswith("/commits/main"):
        print(os.environ["MOCK_MAIN_SHA"])
        sys.exit(0)
    if "/actions/workflows/ci.yml/runs?" in endpoint:
        count_file = state_dir / "poll_count"
        n = int(count_file.read_text(encoding="utf-8")) if count_file.exists() else 0
        count_file.write_text(str(n + 1), encoding="utf-8")
        mode = os.environ["MOCK_CI_MODE"]
        if mode == "eventual_success":
            if n == 0:
                runs = [{"event": "workflow_dispatch", "status": "in_progress", "conclusion": None}]
            else:
                runs = [{"event": "workflow_dispatch", "status": "completed", "conclusion": "success"}]
        elif mode == "failed":
            runs = [{"event": "workflow_dispatch", "status": "completed", "conclusion": "failure"}]
        else:
            runs = []
        print(json.dumps({"workflow_runs": runs}))
        sys.exit(0)
    if "/contents/Cargo.toml?ref=" in endpoint:
        print(os.environ["MOCK_CARGO_B64"])
        sys.exit(0)
    if "/git/ref/tags/v2.9.0" in endpoint:
        sys.exit(0 if os.environ.get("MOCK_TAG_EXISTS") == "1" else 1)
    if endpoint.endswith("/git/refs"):
        sys.exit(0)
if args[:2] == ["workflow", "run"]:
    sys.exit(0)
sys.exit(2)
"""
        proc_wait, calls_wait = self._run_with_mock_gh(
            script,
            gh_mock,
            {
                "REPO": "baros4294/bistre",
                "EVENT_NAME": "workflow_dispatch",
                "WORKFLOW_RUN_SHA": "",
                "INPUT_TESTED_SHA": sha,
                "MOCK_MAIN_SHA": sha,
                "MOCK_CARGO_B64": cargo_b64,
                "MOCK_TAG_EXISTS": "0",
                "MOCK_CI_MODE": "eventual_success",
            },
        )
        self.assertEqual(proc_wait.returncode, 0, proc_wait.stderr)
        self.assertIn(
            ["api", "repos/baros4294/bistre/git/refs", "-f", "ref=refs/tags/v2.9.0", "-f", f"sha={sha}", "--silent"],
            calls_wait,
        )
        self.assertIn(
            ["workflow", "run", "release.yml", "--repo", "baros4294/bistre", "--ref", "v2.9.0"],
            calls_wait,
        )

        proc_fail, calls_fail = self._run_with_mock_gh(
            script,
            gh_mock,
            {
                "REPO": "baros4294/bistre",
                "EVENT_NAME": "workflow_dispatch",
                "WORKFLOW_RUN_SHA": "",
                "INPUT_TESTED_SHA": sha,
                "MOCK_MAIN_SHA": sha,
                "MOCK_CARGO_B64": cargo_b64,
                "MOCK_TAG_EXISTS": "0",
                "MOCK_CI_MODE": "failed",
            },
        )
        self.assertNotEqual(proc_fail.returncode, 0)
        self.assertFalse(any(c[:2] == ["api", "repos/baros4294/bistre/git/refs"] for c in calls_fail))
        self.assertFalse(any(c[:2] == ["workflow", "run"] for c in calls_fail))

        proc_wfr, calls_wfr = self._run_with_mock_gh(
            script,
            gh_mock,
            {
                "REPO": "baros4294/bistre",
                "EVENT_NAME": "workflow_run",
                "WORKFLOW_RUN_SHA": sha,
                "INPUT_TESTED_SHA": "",
                "MOCK_MAIN_SHA": sha,
                "MOCK_CARGO_B64": cargo_b64,
                "MOCK_TAG_EXISTS": "0",
                "MOCK_CI_MODE": "none",
            },
        )
        self.assertEqual(proc_wfr.returncode, 0, proc_wfr.stderr)
        self.assertIn(
            ["api", "repos/baros4294/bistre/git/refs", "-f", "ref=refs/tags/v2.9.0", "-f", f"sha={sha}", "--silent"],
            calls_wfr,
        )
        self.assertIn(
            ["workflow", "run", "release.yml", "--repo", "baros4294/bistre", "--ref", "v2.9.0"],
            calls_wfr,
        )

    def test_release_tag_retries_release_dispatch_on_transient_failure(self) -> None:
        wf = (REPO_ROOT / ".github" / "workflows" / "release-tag.yml").read_text(encoding="utf-8")
        script = self._extract_run_script(wf)
        sha = "c" * 40
        cargo_b64 = "W3dvcmtzcGFjZS5wYWNrYWdlXQp2ZXJzaW9uID0gIjIuOS4wIgo="
        gh_mock = """#!/usr/bin/env python3
import json, os, pathlib, sys
args = sys.argv[1:]
with open(os.environ["MOCK_GH_LOG"], "a", encoding="utf-8") as fh:
    fh.write(json.dumps(args) + "\\n")
state_dir = pathlib.Path(os.environ["MOCK_GH_STATE"])
if args[:1] == ["api"]:
    endpoint = args[1]
    if endpoint.endswith("/commits/main"):
        print(os.environ["MOCK_MAIN_SHA"])
        sys.exit(0)
    if "/contents/Cargo.toml?ref=" in endpoint:
        print(os.environ["MOCK_CARGO_B64"])
        sys.exit(0)
    if "/git/ref/tags/v2.9.0" in endpoint:
        sys.exit(1)
    if endpoint.endswith("/git/refs"):
        sys.exit(0)
if args[:2] == ["workflow", "run"]:
    count_file = state_dir / "dispatch_count"
    n = int(count_file.read_text(encoding="utf-8")) if count_file.exists() else 0
    count_file.write_text(str(n + 1), encoding="utf-8")
    fail_times = int(os.environ.get("MOCK_DISPATCH_FAILS", "0"))
    sys.exit(1 if n < fail_times else 0)
sys.exit(2)
"""
        proc_ok, calls_ok = self._run_with_mock_gh(
            script,
            gh_mock,
            {
                "REPO": "baros4294/bistre",
                "EVENT_NAME": "workflow_run",
                "WORKFLOW_RUN_SHA": sha,
                "INPUT_TESTED_SHA": "",
                "MOCK_MAIN_SHA": sha,
                "MOCK_CARGO_B64": cargo_b64,
                "MOCK_DISPATCH_FAILS": "2",
            },
        )
        self.assertEqual(proc_ok.returncode, 0, proc_ok.stderr)
        dispatch_calls = [c for c in calls_ok if c[:2] == ["workflow", "run"]]
        self.assertEqual(len(dispatch_calls), 3)

        proc_exhausted, calls_exhausted = self._run_with_mock_gh(
            script,
            gh_mock,
            {
                "REPO": "baros4294/bistre",
                "EVENT_NAME": "workflow_run",
                "WORKFLOW_RUN_SHA": sha,
                "INPUT_TESTED_SHA": "",
                "MOCK_MAIN_SHA": sha,
                "MOCK_CARGO_B64": cargo_b64,
                "MOCK_DISPATCH_FAILS": "10",
            },
        )
        self.assertNotEqual(proc_exhausted.returncode, 0)
        exhausted_calls = [c for c in calls_exhausted if c[:2] == ["workflow", "run"]]
        self.assertEqual(len(exhausted_calls), 5)


class PruneCachesTests(unittest.TestCase):
    def test_family_for_matches_lowercase_and_legacy_flutter_sdk_keys(self) -> None:
        self.assertEqual(
            prune_caches.family_for(
                "flutter-linux-stable-3.50.1-x64-ae9b586f34a8443573f82ef57c3bf914a908cbf7"
            ),
            "flutter-linux-stable",
        )
        self.assertEqual(
            prune_caches.family_for(
                "flutter-windows-stable-3.50.1-x64-ae9b586f34a8443573f82ef57c3bf914a908cbf7"
            ),
            "flutter-windows-stable",
        )
        self.assertEqual(
            prune_caches.family_for("flutter-macos-stable-3.50.1-arm64-deadbeef"),
            "flutter-macos-stable",
        )
        self.assertEqual(
            prune_caches.family_for("flutter-Linux-stable-3.49.0-x64-deadbeef"),
            "flutter-linux-stable",
        )
        self.assertEqual(
            prune_caches.family_for("flutter-Windows-stable-3.49.0-x64-deadbeef"),
            "flutter-windows-stable",
        )
        self.assertEqual(
            prune_caches.family_for("flutter-macOS-beta-3.50.1-arm64-deadbeef"),
            "flutter-macos-beta",
        )
        self.assertEqual(
            prune_caches.family_for("flutter-pub-Linux-abc123"),
            "flutter-pub-Linux",
        )
        self.assertEqual(
            prune_caches.family_for("v0-rust-rust-fortress-v2-12345678-89abcdef"),
            "v0-rust-rust-fortress",
        )
        self.assertEqual(
            prune_caches.family_for("setup-java-Linux-x64-gradle-abc123"),
            "setup-java-Linux-x64-gradle",
        )
        self.assertEqual(
            prune_caches.family_for("android-sdk-v3-Linux-abc123"),
            "android-sdk-v3-Linux",
        )
        self.assertEqual(
            prune_caches.family_for("bistre-lint-ast-bin-v1-Linux-abc123"),
            "bistre-lint-ast-bin-Linux",
        )
        self.assertEqual(
            prune_caches.family_for("bistre-guard-bin-v1-Linux-3.50.1-abc123"),
            "bistre-guard-bin-Linux",
        )
        self.assertEqual(
            prune_caches.family_for("bistre-desktop-rust-bin-v1-Linux-1.100.0-abc123"),
            "bistre-desktop-rust-bin-Linux",
        )
        self.assertEqual(
            prune_caches.family_for("bistre-desktop-rust-bin-v1-Windows-1.100.0-def456"),
            "bistre-desktop-rust-bin-Windows",
        )
        self.assertEqual(
            prune_caches.family_for("dart-analyzer-v1-Linux-3.50.1-abc123"),
            "dart-analyzer-Linux",
        )
        self.assertEqual(
            prune_caches.family_for("setup-java-Linux-x64-gradle-v3-abc123"),
            "setup-java-Linux-x64-gradle",
        )
        self.assertEqual(
            prune_caches.family_for("ci-security-tools-v1-Linux-actionlint-1.7.12-zizmor-1.33.1"),
            "ci-security-tools-Linux",
        )
        self.assertEqual(
            prune_caches.family_for("mold-debs-v1-Linux-ubuntu-24.04"),
            "mold-debs-Linux",
        )
        self.assertEqual(
            prune_caches.family_for("noto-arabic-font-v1"),
            "noto-arabic-font",
        )
        self.assertEqual(prune_caches.family_for("unclassified-custom-key"), "")

    def test_flutter_sdk_dedup_groups_lowercase_and_legacy_keys(self) -> None:
        now = datetime(2026, 12, 24, 12, 0, 0, tzinfo=timezone.utc)
        caches = [
            {
                "id": 101,
                "ref": "refs/heads/main",
                "key": "flutter-Linux-stable-3.49.0-x64-1111111111111111111111111111111111111111",
                "size_in_bytes": 1_675_000_000,
                "created_at": "2026-12-20T00:00:00Z",
                "last_accessed_at": "2026-12-23T00:00:00Z",
            },
            {
                "id": 102,
                "ref": "refs/heads/main",
                "key": "flutter-linux-stable-3.50.1-x64-ae9b586f34a8443573f82ef57c3bf914a908cbf7",
                "size_in_bytes": 1_675_037_245,
                "created_at": "2026-12-24T01:00:00Z",
                "last_accessed_at": "2026-12-24T02:00:00Z",
            },
            {
                "id": 201,
                "ref": "refs/heads/main",
                "key": "flutter-windows-stable-3.49.0-x64-2222222222222222222222222222222222222222",
                "size_in_bytes": 1_868_000_000,
                "created_at": "2026-12-21T00:00:00Z",
                "last_accessed_at": "2026-12-23T00:00:00Z",
            },
            {
                "id": 202,
                "ref": "refs/heads/main",
                "key": "flutter-windows-stable-3.50.1-x64-ae9b586f34a8443573f82ef57c3bf914a908cbf7",
                "size_in_bytes": 1_868_310_822,
                "created_at": "2026-12-24T01:30:00Z",
                "last_accessed_at": "2026-12-24T02:30:00Z",
            },
        ]
        plan = prune_caches.plan_prune(caches, now=now)
        self.assertEqual(plan["delete_ids"], [101, 201])
        self.assertEqual(plan["deleted_count"], 2)
        self.assertEqual(plan["total_after"], 1_675_037_245 + 1_868_310_822)

    def test_two_stage_cap_eviction_evicts_pr_before_main_and_caps_main_only(self) -> None:
        now = datetime(2026, 12, 24, 12, 0, 0, tzinfo=timezone.utc)
        gib = 1024 * 1024 * 1024

        # Main-only 13-entry inventory totaling 8,897,356,064 bytes (8.29 GiB), zero refs/pull/ caches.
        main_inventory = [
            ("flutter-linux-stable-3.50.1-x64-ae9b586f34a8443573f82ef57c3bf914a908cbf7", 1_675_037_245, "2026-12-24T08:00:00Z"),
            ("flutter-windows-stable-3.50.1-x64-ae9b586f34a8443573f82ef57c3bf914a908cbf7", 1_868_310_822, "2026-12-24T07:00:00Z"),
            ("v0-rust-rust-fortress-11111111-22222222", 1_100_000_000, "2026-12-24T06:00:00Z"),
            ("v0-rust-flutter-desktop-linux-11111111-22222222", 950_000_000, "2026-12-24T05:00:00Z"),
            ("v0-rust-flutter-desktop-windows-11111111-22222222", 900_000_000, "2026-12-24T04:00:00Z"),
            ("v0-rust-android-arm64-11111111-22222222", 750_000_000, "2026-12-24T03:00:00Z"),
            ("v0-rust-rust-ast-lint-11111111-22222222", 450_000_000, "2026-12-22T01:00:00Z"),
            ("android-sdk-v3-Linux-aaa111", 400_000_000, "2026-12-21T01:00:00Z"),
            ("setup-java-Linux-x64-gradle-aaa111", 320_000_000, "2026-12-24T02:00:00Z"),
            ("flutter-pub-Linux-aaa111", 210_000_000, "2026-12-24T01:30:00Z"),
            ("flutter-pub-Windows-aaa111", 190_000_000, "2026-12-24T01:00:00Z"),
            ("noto-arabic-font-v1", 50_000_000, "2026-12-20T01:00:00Z"),
            ("v0-rust-bench-stress-11111111-22222222", 34_007_997, "2026-12-24T00:30:00Z"),
        ]
        caches = [
            {
                "id": idx,
                "ref": "refs/heads/main",
                "key": key,
                "size_in_bytes": size,
                "created_at": "2026-12-20T00:00:00Z",
                "last_accessed_at": accessed,
            }
            for idx, (key, size, accessed) in enumerate(main_inventory, start=1)
        ]
        self.assertEqual(sum(c["size_in_bytes"] for c in caches), 8_897_356_064)
        for c in caches:
            self.assertNotEqual(prune_caches.family_for(c["key"]), "", c["key"])

        plan_under_cap = prune_caches.plan_prune(caches, now=now)
        self.assertEqual(plan_under_cap["delete_ids"], [])
        self.assertEqual(plan_under_cap["total_after"], 8_897_356_064)

        over_cap_caches = [dict(c) for c in caches]
        over_cap_caches[0]["size_in_bytes"] += 900_000_000
        over_cap_caches[1]["size_in_bytes"] += 900_000_000
        plan_main_only = prune_caches.plan_prune(over_cap_caches, now=now)
        self.assertLessEqual(plan_main_only["total_after"], prune_caches.CAP_BYTES)
        # Priority-tiered eviction protects noto-arabic-font-v1 (id 12) and evicts oldest large caches first:
        # id 8 (Dec 21, 400 MB) and id 7 (Dec 22, 450 MB).
        self.assertEqual(plan_main_only["delete_ids"], [7, 8])

        # Stage 1 evicts refs/pull/ before touching refs/heads/main.
        mixed = [
            {
                "id": 1,
                "ref": "refs/heads/main",
                "key": "flutter-linux-stable-3.50.1-x64-ae9b586f34a8443573f82ef57c3bf914a908cbf7",
                "size_in_bytes": 5 * gib,
                "created_at": "2026-12-24T00:00:00Z",
                "last_accessed_at": "2026-12-20T00:00:00Z",
            },
            {
                "id": 2,
                "ref": "refs/heads/main",
                "key": "flutter-windows-stable-3.50.1-x64-ae9b586f34a8443573f82ef57c3bf914a908cbf7",
                "size_in_bytes": 4 * gib,
                "created_at": "2026-12-24T00:00:00Z",
                "last_accessed_at": "2026-12-23T00:00:00Z",
            },
            {
                "id": 3,
                "ref": "refs/pull/42/merge",
                "key": "pr-cache-a",
                "size_in_bytes": 1 * gib,
                "created_at": "2026-12-23T00:00:00Z",
                "last_accessed_at": "2026-12-23T12:00:00Z",
            },
        ]
        plan_pr_first = prune_caches.plan_prune(mixed, now=now)
        self.assertEqual(plan_pr_first["delete_ids"], [3])
        self.assertLessEqual(plan_pr_first["total_after"], prune_caches.CAP_BYTES)

    def test_prune_caches_cli_and_ci_workflow_contract(self) -> None:
        sample = [
            {
                "id": 10,
                "ref": "refs/heads/main",
                "key": "flutter-linux-stable-3.49.0-x64-0000000000000000000000000000000000000000",
                "size_in_bytes": 1_500_000_000,
                "created_at": "2026-12-20T00:00:00Z",
                "last_accessed_at": "2026-12-20T00:00:00Z",
            },
            {
                "id": 11,
                "ref": "refs/heads/main",
                "key": "flutter-linux-stable-3.50.1-x64-ae9b586f34a8443573f82ef57c3bf914a908cbf7",
                "size_in_bytes": 1_675_037_245,
                "created_at": "2026-12-24T00:00:00Z",
                "last_accessed_at": "2026-12-24T01:00:00Z",
            },
        ]
        proc = subprocess.run(
            [sys.executable, str(SCRIPTS_DIR / "prune_caches.py")],
            env={**os.environ, "CACHES_JSON": json.dumps(sample) + "\n"},
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        plan = json.loads(proc.stdout)
        self.assertEqual(plan["delete_ids"], [10])
        self.assertEqual(plan["deleted_count"], 1)
        self.assertEqual(plan["total_after"], 1_675_037_245)

        ci_yml = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        prune_job = ci_yml.split("  prune-caches:\n", 1)[1].split("\n  trigger-release-tag:\n", 1)[0]
        self.assertIn("actions: write", prune_job)
        self.assertIn("contents: read", prune_job)
        self.assertIn("persist-credentials: false", prune_job)
        self.assertIn("sparse-checkout: .github/scripts", prune_job)
        self.assertIn("python3 .github/scripts/prune_caches.py", prune_job)

    def test_dedup_tie_break_and_non_main_branch_eviction_before_main(self) -> None:
        now = datetime(2026, 12, 24, 12, 0, 0, tzinfo=timezone.utc)
        gib = 1024 * 1024 * 1024
        caches = [
            {
                "id": 10,
                "ref": "refs/heads/main",
                "key": "bistre-desktop-rust-bin-v1-Linux-1.100.0-aaa",
                "size_in_bytes": 50_000_000,
                "created_at": "2026-12-24T10:00:00Z",
                "last_accessed_at": "2026-12-24T10:00:00Z",
            },
            {
                "id": 12,
                "ref": "refs/heads/main",
                "key": "bistre-desktop-rust-bin-v1-Linux-1.100.0-bbb",
                "size_in_bytes": 50_000_000,
                "created_at": "2026-12-24T10:00:00Z",
                "last_accessed_at": "2026-12-24T10:00:00Z",
            },
            {
                "id": 20,
                "ref": "refs/heads/main",
                "key": "flutter-linux-stable-3.50.1-x64-111",
                "size_in_bytes": 9 * gib,
                "created_at": "2026-12-24T09:00:00Z",
                "last_accessed_at": "2026-12-20T00:00:00Z",
            },
            {
                "id": 30,
                "ref": "refs/tags/v2.8.0",
                "key": "flutter-pub-Linux-tag-entry",
                "size_in_bytes": 1 * gib,
                "created_at": "2026-12-24T11:00:00Z",
                "last_accessed_at": "2026-12-24T11:00:00Z",
            },
        ]
        plan = prune_caches.plan_prune(caches, now=now)
        self.assertEqual(plan["delete_ids"], [10, 30])
        self.assertLessEqual(plan["total_after"], prune_caches.CAP_BYTES)

    def test_priority_tiered_eviction_and_obsolete_rust_ast_lint_cleanup(self) -> None:
        now = datetime(2026, 12, 24, 12, 0, 0, tzinfo=timezone.utc)
        gib = 1024 * 1024 * 1024
        caches = [
            {
                "id": 1,
                "ref": "refs/heads/main",
                "key": "bistre-lint-ast-bin-v1-Linux-1.100.0-abc",
                "size_in_bytes": 2 * 1024 * 1024,
                "created_at": "2026-12-20T00:00:00Z",
                "last_accessed_at": "2026-12-20T00:00:00Z",
            },
            {
                "id": 2,
                "ref": "refs/heads/main",
                "key": "v0-rust-rust-ast-lint-v2-ubuntu-24.04-11111111-22222222",
                "size_in_bytes": 104 * 1024 * 1024,
                "created_at": "2026-12-24T00:00:00Z",
                "last_accessed_at": "2026-12-24T11:00:00Z",
            },
            {
                "id": 3,
                "ref": "refs/heads/main",
                "key": "bistre-guard-bin-v1-Linux-3.50.1-abc",
                "size_in_bytes": 10 * 1024 * 1024,
                "created_at": "2026-12-20T00:00:00Z",
                "last_accessed_at": "2026-12-20T00:01:00Z",
            },
            {
                "id": 4,
                "ref": "refs/heads/main",
                "key": "dart-analyzer-v1-Linux-3.50.1-abc",
                "size_in_bytes": 120 * 1024 * 1024,
                "created_at": "2026-12-20T00:00:00Z",
                "last_accessed_at": "2026-12-20T00:02:00Z",
            },
            {
                "id": 5,
                "ref": "refs/heads/main",
                "key": "ci-security-tools-v1-Linux-actionlint-1.7.12-zizmor-1.33.1",
                "size_in_bytes": 10 * 1024 * 1024,
                "created_at": "2026-12-20T00:00:00Z",
                "last_accessed_at": "2026-12-20T00:03:00Z",
            },
            {
                "id": 6,
                "ref": "refs/heads/main",
                "key": "mold-debs-v1-Linux-ubuntu-24.04",
                "size_in_bytes": 3 * 1024 * 1024,
                "created_at": "2026-12-20T00:00:00Z",
                "last_accessed_at": "2026-12-20T00:04:00Z",
            },
            {
                "id": 7,
                "ref": "refs/heads/main",
                "key": "setup-java-Linux-x64-gradle-v3-abc",
                "size_in_bytes": 5 * gib,
                "created_at": "2026-12-24T00:00:00Z",
                "last_accessed_at": "2026-12-24T05:00:00Z",
            },
            {
                "id": 8,
                "ref": "refs/heads/main",
                "key": "flutter-windows-stable-3.50.1-x64-abc",
                "size_in_bytes": 5 * gib,
                "created_at": "2026-12-24T00:00:00Z",
                "last_accessed_at": "2026-12-24T06:00:00Z",
            },
        ]
        plan = prune_caches.plan_prune(caches, now=now)
        # id 2 (v0-rust-rust-ast-lint-v2) purged because bistre-lint-ast-bin is cached;
        # id 7 (gradle-v3, Tier 1) evicted to fit under 9.5 GiB while ALL small protected tool caches (1, 3, 4, 5, 6) survive.
        self.assertEqual(plan["delete_ids"], [2, 7])
        self.assertLessEqual(plan["total_after"], prune_caches.CAP_BYTES)


class TestWorkflowRunBlockSize(unittest.TestCase):
    def test_workflow_run_blocks_stay_below_actionlint_pipe_limit(self) -> None:
        # actionlint writes inline `run:` blocks (plus a short header) to shellcheck's
        # stdin pipe; exceeding Linux's 65,536-byte pipe buffer deadlocks actionlint
        # when shellcheck is present. Keep 1 KiB of headroom below 64 KiB.
        max_bytes = 64512
        workflows_dir = REPO_ROOT / ".github" / "workflows"
        actions_dir = REPO_ROOT / ".github" / "actions"
        yaml_paths = sorted(workflows_dir.glob("*.yml"))
        if actions_dir.exists():
            yaml_paths.extend(sorted(actions_dir.glob("*/action.yml")))
        for wf_path in yaml_paths:
            lines = wf_path.read_text(encoding="utf-8").splitlines()
            i = 0
            while i < len(lines):
                stripped = lines[i].lstrip()
                if stripped.startswith("run: |") or stripped.startswith("run: >"):
                    indent = len(lines[i]) - len(stripped)
                    start_line = i + 1
                    body_lines: list[str] = []
                    i += 1
                    while i < len(lines):
                        line = lines[i]
                        if line.strip() == "" or (len(line) - len(line.lstrip())) > indent:
                            body_lines.append(line[indent + 2 :] if len(line) >= indent + 2 else "")
                            i += 1
                        else:
                            break
                    size = len(("\n".join(body_lines) + "\n").encode("utf-8"))
                    self.assertLess(
                        size,
                        max_bytes,
                        f"{wf_path.name}:{start_line} run block is {size} bytes (>= {max_bytes} B Linux pipe buffer limit for actionlint+shellcheck)",
                    )
                else:
                    i += 1


if __name__ == "__main__":
    unittest.main()
