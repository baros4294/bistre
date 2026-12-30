#!/usr/bin/env python3
"""Unit tests for Android emulator perf reporting and gating."""

from __future__ import annotations

import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS_DIR))

import android_perf_report as apr  # noqa: E402

SAMPLE_MEMINFO = """
Applications Memory Usage (in Kilobytes):
Uptime: 10000 Realtime: 10000

                   Pss  Private  Private  SwapPss
                 Total    Dirty    Clean    Dirty
                ------   ------   ------   ------
  Native Heap    12000    11000        0        0
  Dalvik Heap     3000     2800        0        0
 Dalvik Other     1000      900        0        0
        Stack      400      400        0        0
       Ashmem      200      100        0        0
      Gfx dev     1500     1500        0        0
   EGL mtrack     2500     2500        0        0
    GL mtrack     1000     1000        0        0
      .so mmap    8000     1000     7000        0
     .dex mmap     600        0      600        0
     .oat mmap     400        0      400        0
     .apk mmap    1200        0     1200        0
     .ttf mmap     300        0      300        0
     .art mmap     500        0      500        0
   Other mmap      700        0      700        0
      Unknown      900      900        0        0
   Cursor Foo      100      100        0        0
        TOTAL    34300    21200    10700        0

 App Summary
                       Pss(KB)
                        ------
     Graphics:     5000
    TOTAL PSS:    34300
"""

SAMPLE_TRACE = """
01-01 23:59:59.700  1000  1000 I BistrePerf: [BISTRE_PERF] phase=process_start epoch_ms=1000
01-01 23:59:59.780  1000  1000 I BistrePerf: [BISTRE_PERF] phase=dart_isolate_ready epoch_ms=1080
01-01 23:59:59.900  1000  1000 I flutter : [BISTRE_PERF] phase=first_frame epoch_ms=1200 first_frame_ms=120
01-01 23:59:59.950  1000  1000 I BistrePerf: [BISTRE_PERF] phase=ffi_dlopen epoch_ms=1250 dur_ms=14
01-02 00:00:00.050   500   500 I ActivityTaskManager: Displayed dev.bistre.app/.MainActivity for user 0: +350ms
"""


def _bash() -> str:
    found = shutil.which("bash")
    if found:
        return found
    for candidate in (r"C:\Program Files\Git\bin\bash.exe", r"C:\Program Files\Git\usr\bin\bash.exe"):
        if pathlib.Path(candidate).is_file():
            return candidate
    raise unittest.SkipTest("bash not available on this host")


class AndroidPerfTests(unittest.TestCase):
    def test_parse_meminfo_table_fallback_formatting(self) -> None:
        parsed = apr.parse_meminfo_pss(SAMPLE_MEMINFO)
        self.assertEqual(parsed["native_heap_kb"], 12000)
        self.assertEqual(parsed["dex_oat_mmap_kb"], 1000)
        self.assertEqual(parsed["graphics_egl_gl_kb"], 5000)
        self.assertEqual(parsed["other_kb"], 100)
        self.assertEqual(parsed["total_pss_kb"], 34300)

        no_gfx = "\n".join(ln for ln in SAMPLE_MEMINFO.splitlines() if not any(t in ln for t in ("Gfx dev", "EGL mtrack", "GL mtrack")))
        self.assertEqual(apr.parse_meminfo_pss(no_gfx)["graphics_egl_gl_kb"], 5000)

        minimal = apr.parse_meminfo_pss("TOTAL PSS: 40960\n")
        self.assertEqual(minimal["total_pss_kb"], 40960)
        self.assertIsNone(minimal["native_heap_kb"])

        med = apr.summarize_meminfo_runs([parsed, parsed])
        self.assertIn("Total PSS=34300KB (33.5MiB)", apr.format_meminfo_stdout(med))
        md = apr.format_meminfo_markdown(med, baseline_kb=med)
        self.assertIn("| `Total PSS` | `34300` | `33.5` | `34300` | `+0` |", md)

    def test_display_gap_midnight_wrap_lazy_ffi_phases(self) -> None:
        self.assertEqual(apr.extract_display_gap_ms(SAMPLE_TRACE), 150)
        self.assertIsNone(apr.extract_display_gap_ms("no perf markers\n"))
        phases = apr.parse_phase_log(SAMPLE_TRACE)
        self.assertEqual(phases["process_start_ms"], 0)
        self.assertEqual(phases["dart_isolate_ready_ms"], 80)
        self.assertEqual(phases["first_frame_ms"], 200)
        self.assertEqual(phases["ffi_dlopen_dur_ms"], 14)
        self.assertEqual(phases["deltas_ms"]["ffi_dlopen_to_dart_isolate_ready_ms"], -170)

    def test_evaluate_perf_thresholds_bottleneck_impeller(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            pdir = pathlib.Path(td)
            for i in (1, 2, 3):
                (pdir / f"run_{i}.log").write_text(SAMPLE_TRACE, encoding="utf-8")
                (pdir / f"meminfo_run_{i}.txt").write_text(SAMPLE_MEMINFO, encoding="utf-8")
            (pdir / "impeller_run_1.log").write_text("impeller compile 1\nimpeller compile 2\n", encoding="utf-8")
            (pdir / "impeller_run_2.log").write_text("impeller cached\n", encoding="utf-8")

            ok_payload, ok_fail, summary = apr.evaluate_perf(
                cold_start_samples=[650, 650, 650], pss_kb_samples=[81920, 81920, 81920],
                phase_dir=pdir, coloredbox_floor_samples=[500, 500, 500],
            )
            self.assertTrue(ok_payload["passed"])
            self.assertEqual(ok_fail, [])
            self.assertEqual(ok_payload["coloredbox_delta_ms"], 150)
            self.assertEqual(ok_payload["bottleneck_phase"], {"stage": "first_frame->displayed", "delta_ms": 150})
            self.assertEqual(ok_payload["impeller_diagnostic"]["impeller_log_count_delta"], -1)
            self.assertIn("coloredbox_delta_150ms", summary)

            bad_payload, bad_fail, _ = apr.evaluate_perf(
                cold_start_samples=[651, 651, 651], pss_kb_samples=[82944, 82944, 82944],
                phase_dir=pdir, coloredbox_floor_ms_env=500,
            )
            self.assertFalse(bad_payload["passed"])
            self.assertEqual(len(bad_fail), 2)
            self.assertIn("151ms", bad_fail[0])
            self.assertIn("80MiB", bad_fail[1])

            with self.assertRaises(ValueError):
                apr.evaluate_perf(cold_start_samples=[600], pss_kb_samples=[40000], phase_dir=pdir)

    def test_report_cli_shell_harness_defaults(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            pdir = pathlib.Path(td)
            (pdir / "run_1.log").write_text(SAMPLE_TRACE, encoding="utf-8")
            (pdir / "meminfo_run_1.txt").write_text(SAMPLE_MEMINFO, encoding="utf-8")
            json_out = pdir / "perf.json"
            summary_out = pdir / "summary.md"
            env = {
                **os.environ, "PHASE_DIR": str(pdir), "COLD_START_SAMPLES": "620",
                "PSS_KB_SAMPLES": "34300", "COLOREDBOX_FLOOR_SAMPLES": "500",
                "JSON_OUT": str(json_out), "SUMMARY_OUT": str(summary_out),
            }
            proc = subprocess.run([sys.executable, str(SCRIPTS_DIR / "android_perf_report.py")], env=env, capture_output=True, text=True)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertTrue(json.loads(json_out.read_text(encoding="utf-8"))["passed"])
            self.assertIn("Android x86_64 Emulator Perf", summary_out.read_text(encoding="utf-8"))

        harness = SCRIPTS_DIR / "run-android-emulator-perf.sh"
        harness_text = harness.read_text(encoding="utf-8")
        self.assertIn("ANDROID_COLOREDBOX_DELTA_HARD_FAIL_MS:-150", harness_text)
        self.assertIn("ANDROID_IDLE_PSS_BUDGET_MIB:-65", harness_text)
        self.assertIn("ANDROID_IDLE_PSS_HARD_FAIL_MIB:-80", harness_text)
        no_arg = subprocess.run([_bash(), harness.as_posix()], capture_output=True, text=True)
        self.assertEqual(no_arg.returncode, 2)
        self.assertIn("Usage:", no_arg.stderr)
        bad_arg = subprocess.run([_bash(), harness.as_posix(), "missing.apk"], capture_output=True, text=True)
        self.assertEqual(bad_arg.returncode, 1)
        self.assertIn("APK not found", bad_arg.stderr)


if __name__ == "__main__":
    unittest.main()
