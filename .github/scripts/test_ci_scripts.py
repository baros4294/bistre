#!/usr/bin/env python3
"""Unit tests for `.github/scripts/ci_summary.py` and `render_release_notes.py`."""

from __future__ import annotations

import hashlib
import io
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stderr, redirect_stdout

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
REPO_ROOT = SCRIPTS_DIR.parent.parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import ci_summary  # noqa: E402
import render_release_notes  # noqa: E402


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
        and_fail_log.write_text("SecurityAndStorageTest > fails FAILED\n", encoding="utf-8", newline="\n")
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
                "--approved",
                "false",
                "--protected-file",
                ".github/workflows/ci.yml",
            ]
        )
        self.assertIn("\u2717 FAIL", md_pol)
        self.assertIn("> [!CAUTION]", md_pol)
        self.assertIn("`.github/workflows/ci.yml`", md_pol)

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

    def _run_retry(self, messages: list[str], exit_code: int = 1, succeed_after: int | None = None) -> tuple[subprocess.CompletedProcess[str], int, list[str]]:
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
        proc, attempts, sleeps = self._run_retry(transient_errors, exit_code=1, succeed_after=3)
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertEqual(attempts, 4)
        self.assertEqual(sleeps, ["10", "20", "30"])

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
        for script_name in ("ci_summary.py", "render_release_notes.py", "test_ci_scripts.py"):
            raw = (SCRIPTS_DIR / script_name).read_bytes()
            self.assertNotIn(b"\r\n", raw, f"{script_name} must use LF line endings")
            text = raw.decode("utf-8")
            for ch in text:
                cp = ord(ch)
                forbidden = (0x2600 <= cp <= 0x27BF) or (0x1F300 <= cp <= 0x1FAFF)
                self.assertFalse(forbidden, f"{script_name} contains forbidden rune U+{cp:04X}")

    def test_windows_unzip_shim_matches_unconditional_flutter_setup_in_rust_and_ffi(self) -> None:
        ci_yml = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        marker = "  rust-and-ffi:\n"
        self.assertIn(marker, ci_yml)
        rust_job = ci_yml.split(marker, 1)[1].split("\n  flutter-test:\n", 1)[0]
        shim_idx = rust_job.index("bash .github/scripts/ensure-windows-unzip.sh")
        flutter_idx = rust_job.index("uses: subosito/flutter-action@")
        self.assertLess(shim_idx, flutter_idx)
        shim_block = rust_job[rust_job.rfind("- name: Ensure unzip shim", 0, shim_idx) : shim_idx]
        self.assertIn("if: runner.os == 'Windows'\n", shim_block)
        self.assertNotIn("ffi_roundtrip", shim_block)


class PolicyGateWorkflowContractTests(unittest.TestCase):
    def test_policy_gate_publishes_sha_bound_status_and_automerge_enforces_it(self) -> None:
        workflows_dir = REPO_ROOT / ".github" / "workflows"
        policy_wf = (workflows_dir / "policy-gate.yml").read_text(encoding="utf-8")
        automerge_wf = (workflows_dir / "dependabot-automerge.yml").read_text(encoding="utf-8")

        self.assertNotIn("actions/checkout", policy_wf)
        self.assertNotIn("actions/checkout", automerge_wf)
        self.assertNotIn("pull_request_target", policy_wf)
        self.assertNotIn("pull_request_target", automerge_wf)

        self.assertIn("workflow_run:", policy_wf)
        self.assertIn('workflows: ["CI"]', policy_wf)
        self.assertIn("types: [requested, completed]", policy_wf)
        self.assertIn("workflow_dispatch:", policy_wf)
        self.assertIn("pr_number:", policy_wf)
        self.assertIn("statuses: write", policy_wf)
        for prefix in (".githooks/*", "tools/bistre_i18n/*", "tools/cli_ui/*"):
            self.assertIn(prefix, policy_wf)
        self.assertIn('gh api "repos/${REPO}/statuses/${HEAD_SHA}"', policy_wf)
        self.assertIn('context="bistre/policy-gate"', policy_wf)

        self.assertIn('workflows: ["CI", "CodeQL", "Policy Gate (Lane 2)"]', automerge_wf)
        self.assertIn("needs: [validate-metadata]", automerge_wf)
        self.assertIn('context="bistre/dependabot-metadata"', automerge_wf)
        self.assertIn('select(.context == "bistre/dependabot-metadata")', automerge_wf)
        self.assertIn('select(.context == "bistre/policy-gate")', automerge_wf)
        self.assertNotIn("pubspec.lock", automerge_wf)
        self.assertNotIn(".github/workflows/*", automerge_wf)

    def test_stitch_automerge_gates_on_policy_codeql_and_diff_scoped_mutants(self) -> None:
        workflows_dir = REPO_ROOT / ".github" / "workflows"
        stitch_wf = (workflows_dir / "stitch-automerge.yml").read_text(encoding="utf-8")
        mutants_wf = (workflows_dir / "mutants.yml").read_text(encoding="utf-8")
        sync_wf = (workflows_dir / "sync-goldens.yml").read_text(encoding="utf-8")

        self.assertNotIn("actions/checkout", stitch_wf)
        self.assertNotIn("pull_request_target", stitch_wf)
        self.assertIn(
            'workflows: ["CI", "Policy Gate (Lane 2)", "CodeQL", "Mutation Testing (Diff-Scoped)"]',
            stitch_wf,
        )
        self.assertIn("statuses: read", stitch_wf)
        self.assertIn("github.event.workflow_run.name == 'Policy Gate (Lane 2)'", stitch_wf)
        self.assertIn('select(.context == "bistre/policy-gate")', stitch_wf)
        self.assertIn("for wf in ci.yml codeql.yml; do", stitch_wf)
        self.assertIn("actions/workflows/mutants.yml/runs", stitch_wf)

        mutants_paths = re.findall(r'^\s+-\s+"([^"]+)"', mutants_wf.split("paths:", 1)[1].split("schedule:", 1)[0], re.M)
        self.assertGreaterEqual(len(mutants_paths), 5)
        for pattern in mutants_paths:
            expected_token = pattern[:-2] if pattern.endswith("/**") else pattern
            self.assertIn(expected_token, stitch_wf)

        self.assertIn('gh workflow run ci.yml --repo "$REPO" --ref "$SYNC_BRANCH"', sync_wf)
        self.assertIn('gh workflow run policy-gate.yml --repo "$REPO" --ref main -f "pr_number=${pr_number}"', sync_wf)

    def _run_stitch_automerge_script(
        self,
        *,
        event_name: str,
        workflow_name: str,
        tested_sha: str,
        head_sha: str,
        files: list[dict],
        policy_state: str | None,
        ci_run: dict | None,
        codeql_run: dict | None,
        mutants_run: dict | None,
    ) -> tuple[subprocess.CompletedProcess[str], list[str]]:
        stitch_wf = (REPO_ROOT / ".github" / "workflows" / "stitch-automerge.yml").read_text(encoding="utf-8")
        marker = "        run: |\n"
        start = stitch_wf.index(marker) + len(marker)
        raw_lines = stitch_wf[start:].splitlines()
        script = "\n".join(ln[10:] if ln.startswith(" " * 10) else ln for ln in raw_lines)

        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            log_path = tmp / "gh.log"
            fixture = {
                "head_sha": head_sha,
                "files": files,
                "policy_state": policy_state,
                "ci_run": ci_run,
                "codeql_run": codeql_run,
                "mutants_run": mutants_run,
            }
            (tmp / "fixture.json").write_text(json.dumps(fixture), encoding="utf-8")
            fake_gh = tmp / "gh"
            fake_gh.write_text(
                f"""#!{sys.executable}
import json, pathlib, subprocess, sys

args = sys.argv[1:]
log = pathlib.Path({str(log_path)!r})
with log.open("a", encoding="utf-8") as fh:
    fh.write(" ".join(args) + "\\n")
fx = json.loads(pathlib.Path({str(tmp / "fixture.json")!r}).read_text(encoding="utf-8"))
head_sha = fx["head_sha"]

def emit(obj, jq_expr=None, slurp=False):
    raw = json.dumps([obj] if slurp else obj)
    if jq_expr:
        p = subprocess.run(["jq", "-r", jq_expr], input=raw, text=True, capture_output=True, check=True)
        sys.stdout.write(p.stdout)
    else:
        sys.stdout.write(raw + "\\n")

if args[:1] == ["api"]:
    endpoint = args[1]
    jq_expr = args[args.index("--jq") + 1] if "--jq" in args else None
    slurp = "--slurp" in args
    pr_obj = {{
        "number": 42,
        "state": "open",
        "draft": False,
        "title": "Fix widget layout",
        "labels": [],
        "user": {{"login": "google-labs-stitch[bot]"}},
        "base": {{"ref": "main"}},
        "head": {{"sha": head_sha, "ref": "stitch/fix", "repo": {{"full_name": "baros4294/bistre"}}}},
        "mergeable": True,
        "mergeable_state": "clean",
    }}
    if endpoint.startswith("repos/baros4294/bistre/pulls?"):
        emit([pr_obj], jq_expr, slurp)
    elif endpoint == f"repos/baros4294/bistre/commits/{{head_sha}}/pulls":
        emit([pr_obj], jq_expr, slurp)
    elif endpoint == "repos/baros4294/bistre/pulls/42":
        emit(pr_obj, jq_expr, slurp)
    elif endpoint.startswith("repos/baros4294/bistre/pulls/42/commits"):
        emit([{{"author": {{"login": "google-labs-stitch[bot]"}}}}], jq_expr, slurp)
    elif endpoint.startswith("repos/baros4294/bistre/pulls/42/files"):
        emit(fx["files"], jq_expr, slurp)
    elif endpoint == f"repos/baros4294/bistre/commits/{{head_sha}}/status":
        statuses = [] if fx["policy_state"] is None else [{{"context": "bistre/policy-gate", "state": fx["policy_state"]}}]
        emit({{"statuses": statuses}}, jq_expr, slurp)
    elif "workflows/ci.yml/runs" in endpoint:
        emit({{"workflow_runs": [] if fx["ci_run"] is None else [fx["ci_run"]]}}, jq_expr, slurp)
    elif "workflows/codeql.yml/runs" in endpoint:
        emit({{"workflow_runs": [] if fx["codeql_run"] is None else [fx["codeql_run"]]}}, jq_expr, slurp)
    elif "workflows/mutants.yml/runs" in endpoint:
        emit({{"workflow_runs": [] if fx["mutants_run"] is None else [fx["mutants_run"]]}}, jq_expr, slurp)
    else:
        raise SystemExit(f"unexpected endpoint: {{endpoint}}")
elif args[:2] == ["pr", "merge"] or args[:2] == ["workflow", "run"]:
    sys.exit(0)
else:
    raise SystemExit(f"unexpected gh args: {{args}}")
""",
                encoding="utf-8",
            )
            fake_gh.chmod(0o755)
            env = {
                **os.environ,
                "PATH": f"{tmp}:{os.environ.get('PATH', '')}",
                "GH_TOKEN": "test-token",
                "REPO": "baros4294/bistre",
                "EVENT_NAME": event_name,
                "WORKFLOW_NAME": workflow_name,
                "TESTED_SHA": tested_sha,
                "INPUT_PR_NUMBER": "",
            }
            proc = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True, check=False)
            calls = log_path.read_text(encoding="utf-8").splitlines() if log_path.exists() else []
            return proc, calls

    def test_stitch_automerge_runtime_gates_enforce_policy_codeql_and_mutants(self) -> None:
        head_sha = "a" * 40
        main_sha = "b" * 40
        ok_run = {"created_at": "2026-01-01T00:00:00Z", "status": "completed", "conclusion": "success"}
        pending_run = {"created_at": "2026-01-01T00:00:00Z", "status": "in_progress", "conclusion": None}
        docs_files = [{"filename": "docs/STACK.md"}]
        storage_files = [{"filename": "crates/bistre-storage/src/lib.rs"}]

        cases = [
            ("policy_failed_blocks", "workflow_run", "CI", head_sha, docs_files, "failure", ok_run, ok_run, None, False, "policy gate status is 'failure'"),
            ("codeql_pending_blocks", "workflow_run", "CI", head_sha, docs_files, "success", ok_run, pending_run, None, False, "Waiting for codeql.yml to succeed"),
            ("mutants_scoped_missing_blocks", "workflow_run", "CodeQL", head_sha, storage_files, "success", ok_run, ok_run, None, False, "Waiting for mutants.yml to succeed"),
            ("mutants_scoped_success_merges", "workflow_run", "Mutation Testing (Diff-Scoped)", head_sha, storage_files, "success", ok_run, ok_run, ok_run, True, "Squash-merged PR #42"),
            ("docs_only_no_mutants_merges", "workflow_run", "CodeQL", head_sha, docs_files, "success", ok_run, ok_run, None, True, "Squash-merged PR #42"),
            ("unscoped_existing_mutants_pending_blocks", "workflow_run", "CI", head_sha, docs_files, "success", ok_run, ok_run, pending_run, False, "Waiting for mutants.yml to succeed"),
            ("policy_gate_trigger_scans_open_prs", "workflow_run", "Policy Gate (Lane 2)", main_sha, docs_files, "success", ok_run, ok_run, None, True, "Squash-merged PR #42"),
        ]
        for name, ev, wf, tested, files, pol, ci, cql, mut, expect_merge, expect_log in cases:
            with self.subTest(case=name):
                proc, calls = self._run_stitch_automerge_script(
                    event_name=ev,
                    workflow_name=wf,
                    tested_sha=tested,
                    head_sha=head_sha,
                    files=files,
                    policy_state=pol,
                    ci_run=ci,
                    codeql_run=cql,
                    mutants_run=mut,
                )
                self.assertEqual(proc.returncode, 0, msg=proc.stderr)
                self.assertIn(expect_log, proc.stdout)
                merged = any(c.startswith("pr merge 42 ") for c in calls)
                self.assertEqual(merged, expect_merge, msg=f"{name}: stdout={proc.stdout}")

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


class ReleaseOtaManifestVerifyTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = pathlib.Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _extract_verify_script(self) -> str:
        release_yml = (REPO_ROOT / ".github" / "workflows" / "release.yml").read_text(encoding="utf-8")
        step_marker = "- name: Verify signed OTA manifest offline against embedded pubkey and asset digests (secret-free)"
        step_idx = release_yml.index(step_marker)
        py_marker = "          python3 - <<'PY'\n"
        start = release_yml.index(py_marker, step_idx) + len(py_marker)
        end = release_yml.index("\n          PY\n", start)
        raw_lines = release_yml[start:end].splitlines()
        return "\n".join(ln[10:] if ln.startswith(" " * 10) else ln for ln in raw_lines)

    def _make_valid_dist_and_manifest(self, tag: str = "v2.7.0") -> tuple[pathlib.Path, dict]:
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
                "url": f"https://github.com/baros4294/bistre/releases/download/{tag}/{fname}",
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

    def _run_verify(self, manifest: dict, *, release_tag: str = "v2.7.0") -> subprocess.CompletedProcess[str]:
        dist = self.tmp / "dist"
        (dist / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8", newline="\n")
        env = {**os.environ, "RELEASE_TAG": release_tag}
        return subprocess.run(
            [sys.executable, "-c", self._extract_verify_script()],
            cwd=self.tmp,
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_release_verify_script_matches_rust_ota_manifest_schema(self) -> None:
        script = self._extract_verify_script()
        rust_src = (REPO_ROOT / "crates/bistre-core/src/ota/ota_manifest.rs").read_text(encoding="utf-8")

        target_block = re.search(r"const fn name\(self\) -> &'static str \{(.*?)\n    \}", rust_src, re.S)
        self.assertIsNotNone(target_block)
        rust_targets = re.findall(r'Self::\w+\s*=>\s*"([^"]+)"', target_block.group(1))
        self.assertGreaterEqual(len(rust_targets), 5)
        for target in rust_targets:
            self.assertIn(f'"{target}"', script)

        manifest_block = re.search(r"struct OtaManifestV2 \{(.*?)\n\}", rust_src, re.S)
        self.assertIsNotNone(manifest_block)
        rust_top_fields = re.findall(r"pub\(crate\)\s+(\w+):", manifest_block.group(1))
        for field in rust_top_fields:
            self.assertIn(f'"{field}"', script)

        asset_block = re.search(r"struct OtaAsset \{(.*?)\n\}", rust_src, re.S)
        self.assertIsNotNone(asset_block)
        rust_asset_fields = re.findall(r"pub\(crate\)\s+(\w+):", asset_block.group(1))
        for field in rust_asset_fields:
            self.assertIn(f'"{field}"', script)

        self.assertNotIn('manifest.get("platforms")', script)

    def test_release_verify_accepts_valid_ota_manifest_v2(self) -> None:
        _, manifest = self._make_valid_dist_and_manifest("v2.7.0")
        proc = self._run_verify(manifest, release_tag="v2.7.0")
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn("Verified manifest.json signature and 5 target asset digest(s).", proc.stdout)

    def test_release_verify_rejects_schema_and_integrity_drift(self) -> None:
        cases: list[tuple[str, str]] = [
            ("legacy_platforms_key", "unknown top-level field"),
            ("missing_targets_map", "missing targets map"),
            ("wrong_format", "format must be 2"),
            ("semver_mismatch", "does not match RELEASE_TAG"),
            ("expired_manifest", "expires_at_unix_ms"),
            ("missing_target", "missing required target"),
            ("unknown_top_field", "unknown top-level field"),
            ("zero_size_bytes", "invalid size_bytes"),
            ("sha256_mismatch", "sha256 mismatch"),
            ("size_mismatch", "size mismatch"),
            ("missing_asset_file", "manifest asset missing"),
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
                proc = self._run_verify(manifest, release_tag="v2.7.0")
                self.assertNotEqual(proc.returncode, 0, msg=f"{case_name} unexpectedly passed")
                self.assertIn(expected_err, proc.stderr)


if __name__ == "__main__":
    unittest.main()
