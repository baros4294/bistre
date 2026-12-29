#!/usr/bin/env python3
"""Unit tests for Android emulator performance scripts and packaging invariants."""

from __future__ import annotations

import json
import os
import pathlib
import stat
import subprocess
import sys
import tempfile
import unittest

from _ci_test_helpers import REPO_ROOT, SCRIPTS_DIR


class AndroidEmulatorPerfTests(unittest.TestCase):
    def test_emulator_perf_dumps_crash_and_main_logcat_on_missing_process(self) -> None:
        import zipfile

        script = SCRIPTS_DIR / "run-android-emulator-perf.sh"
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            sdk_root = root / "android-sdk"
            avd_home = root / "avd"
            adb_log = root / "adb_calls.jsonl"
            apk_path = root / "app-release.apk"

            with zipfile.ZipFile(apk_path, "w") as zf:
                zf.writestr("assets/dexopt/baseline.prof", b"stub-prof")

            (sdk_root / "system-images/android-35/default/x86_64").mkdir(parents=True)
            sdkmanager = sdk_root / "cmdline-tools/latest/bin/sdkmanager"
            avdmanager = sdk_root / "cmdline-tools/latest/bin/avdmanager"
            emulator = sdk_root / "emulator/emulator"
            adb = sdk_root / "platform-tools/adb"
            for tool in (sdkmanager, avdmanager, emulator, adb):
                tool.parent.mkdir(parents=True, exist_ok=True)

            sdkmanager.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            avdmanager.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                "mkdir -p \"${ANDROID_AVD_HOME}\"\n"
                "printf 'avd.ini.encoding=UTF-8\\n' > \"${ANDROID_AVD_HOME}/bistre_ci_perf.ini\"\n",
                encoding="utf-8",
            )
            emulator.write_text(
                "#!/usr/bin/env bash\n"
                "exec sleep 30\n",
                encoding="utf-8",
            )
            adb.write_text(
                "#!/usr/bin/env python3\n"
                "import json, pathlib, sys\n"
                f"log = pathlib.Path({str(adb_log)!r})\n"
                "args = sys.argv[1:]\n"
                "with log.open('a', encoding='utf-8') as f:\n"
                "    f.write(json.dumps(args) + '\\n')\n"
                "if args[:3] == ['shell', 'getprop', 'sys.boot_completed']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'getprop', 'dev.bootcomplete']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'am', 'start']:\n"
                "    print('Starting: Intent { cmp=dev.bistre.app/dev.bistre.bistre_app.MainActivity }')\n"
                "    print('Status: ok')\n"
                "    print('LaunchState: COLD')\n"
                "    print('TotalTime: 420')\n"
                "    print('Complete')\n"
                "elif args[:3] == ['shell', 'dumpsys', 'meminfo']:\n"
                "    print('No process found for: dev.bistre.app')\n"
                "elif args == ['logcat', '-b', 'crash', '-d', '-t', '80']:\n"
                "    print('FATAL EXCEPTION: main (Process: dev.bistre.app)')\n"
                "elif args == ['logcat', '-d', '-t', '120']:\n"
                "    print('E/AndroidRuntime: java.lang.NoSuchMethodError: asyncWaitForVsync')\n",
                encoding="utf-8",
            )
            for tool in (sdkmanager, avdmanager, emulator, adb):
                os.chmod(tool, stat.S_IRWXU)

            env = {
                **os.environ,
                "ANDROID_HOME": str(sdk_root),
                "ANDROID_SDK_ROOT": str(sdk_root),
                "ANDROID_USER_HOME": str(root / "dot-android"),
                "ANDROID_AVD_HOME": str(avd_home),
                "ANDROID_PERF_RUNS": "1",
                "ANDROID_PERF_SETTLE_S": "0",
                "ANDROID_COLOREDBOX_FLOOR_MS": "400",
            }
            proc = subprocess.run(
                ["bash", str(script), str(apk_path)],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("did not report valid TOTAL PSS", proc.stderr)
            self.assertIn("No process found for: dev.bistre.app", proc.stderr)
            self.assertIn("FATAL EXCEPTION: main (Process: dev.bistre.app)", proc.stderr)
            self.assertIn("java.lang.NoSuchMethodError: asyncWaitForVsync", proc.stderr)

            adb_calls = [
                json.loads(line)
                for line in adb_log.read_text(encoding="utf-8").splitlines()
            ]
            self.assertIn(["logcat", "-b", "crash", "-d", "-t", "80"], adb_calls)
            self.assertIn(["logcat", "-d", "-t", "120"], adb_calls)

    def test_emulator_perf_prepare_only_skips_emulator_boot_and_adb(self) -> None:
        script = SCRIPTS_DIR / "run-android-emulator-perf.sh"
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            sdk_root = root / "android-sdk"
            avd_home = root / "avd"
            calls_log = root / "tool_calls.log"

            (sdk_root / "system-images/android-35/default/x86_64").mkdir(parents=True)
            sdkmanager = sdk_root / "cmdline-tools/latest/bin/sdkmanager"
            avdmanager = sdk_root / "cmdline-tools/latest/bin/avdmanager"
            emulator = sdk_root / "emulator/emulator"
            adb = sdk_root / "platform-tools/adb"
            for tool in (sdkmanager, avdmanager, emulator, adb):
                tool.parent.mkdir(parents=True, exist_ok=True)

            sdkmanager.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            avdmanager.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                f"echo avdmanager >> {str(calls_log)!r}\n"
                "mkdir -p \"${ANDROID_AVD_HOME}\"\n"
                "printf 'avd.ini.encoding=UTF-8\\n' > \"${ANDROID_AVD_HOME}/bistre_ci_perf.ini\"\n",
                encoding="utf-8",
            )
            emulator.write_text(
                "#!/usr/bin/env bash\n"
                f"echo emulator >> {str(calls_log)!r}\n"
                "exit 99\n",
                encoding="utf-8",
            )
            adb.write_text(
                "#!/usr/bin/env bash\n"
                f"echo adb >> {str(calls_log)!r}\n"
                "exit 99\n",
                encoding="utf-8",
            )
            for tool in (sdkmanager, avdmanager, emulator, adb):
                os.chmod(tool, stat.S_IRWXU)

            env = {
                **os.environ,
                "ANDROID_HOME": str(sdk_root),
                "ANDROID_SDK_ROOT": str(sdk_root),
                "ANDROID_USER_HOME": str(root / "dot-android"),
                "ANDROID_AVD_HOME": str(avd_home),
            }
            proc = subprocess.run(
                ["bash", str(script), "--prepare-only"],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("Prepared Android emulator image and AVD", proc.stdout)
            self.assertTrue((avd_home / "bistre_ci_perf.ini").is_file())
            self.assertEqual(calls_log.read_text(encoding="utf-8").splitlines(), ["avdmanager"])

    def test_emulator_perf_boot_only_and_reuse_running_emulator_handoff(self) -> None:
        import signal
        import zipfile

        script = SCRIPTS_DIR / "run-android-emulator-perf.sh"
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            sdk_root = root / "android-sdk"
            avd_home = root / "avd"
            adb_log = root / "adb_calls.jsonl"
            emu_calls_log = root / "emu_calls.log"
            state_file = root / "emu-state.env"
            emu_daemon_log = root / "emu-daemon.log"
            apk_path = root / "app-x86_64-release.apk"
            floor_apk_path = root / "coloredbox-floor-x86_64-release.apk"
            json_out = root / "perf.json"

            with zipfile.ZipFile(apk_path, "w") as zf:
                zf.writestr("assets/dexopt/baseline.prof", b"stub-prof")
            floor_apk_path.write_bytes(b"stub-floor-apk")

            (sdk_root / "system-images/android-35/default/x86_64").mkdir(parents=True)
            sdkmanager = sdk_root / "cmdline-tools/latest/bin/sdkmanager"
            avdmanager = sdk_root / "cmdline-tools/latest/bin/avdmanager"
            emulator = sdk_root / "emulator/emulator"
            adb = sdk_root / "platform-tools/adb"
            for tool in (sdkmanager, avdmanager, emulator, adb):
                tool.parent.mkdir(parents=True, exist_ok=True)

            sdkmanager.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            avdmanager.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                "mkdir -p \"${ANDROID_AVD_HOME}\"\n"
                "printf 'avd.ini.encoding=UTF-8\\n' > \"${ANDROID_AVD_HOME}/bistre_ci_perf.ini\"\n",
                encoding="utf-8",
            )
            emulator.write_text(
                "#!/usr/bin/env bash\n"
                f"echo emulator >> {str(emu_calls_log)!r}\n"
                "exec sleep 60\n",
                encoding="utf-8",
            )
            adb.write_text(
                "#!/usr/bin/env python3\n"
                "import json, pathlib, sys\n"
                f"log = pathlib.Path({str(adb_log)!r})\n"
                "args = sys.argv[1:]\n"
                "with log.open('a', encoding='utf-8') as f:\n"
                "    f.write(json.dumps(args) + '\\n')\n"
                "if args[:3] == ['shell', 'getprop', 'sys.boot_completed']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'getprop', 'dev.bootcomplete']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'am', 'start']:\n"
                "    print('Status: ok')\n"
                "    print('LaunchState: COLD')\n"
                "    print('TotalTime: 900' if 'coloredbox_floor' in args[-1] else 'TotalTime: 940')\n"
                "elif args == ['logcat', '-d']:\n"
                "    print('12-25 08:09:09.590  1234  1256 I BistrePerf: [BISTRE_PERF] phase=process_start epoch_ms=100000')\n"
                "    print('12-25 08:09:09.770  1234  1256 I BistrePerf: [BISTRE_PERF] phase=ffi_dlopen epoch_ms=100180 dur_ms=45')\n"
                "    print('12-25 08:09:09.880  1234  1256 I flutter : [BISTRE_PERF] phase=dart_isolate_ready epoch_ms=100290')\n"
                "    print('12-25 08:09:10.100  1234  1256 I flutter : [BISTRE_PERF] phase=first_frame epoch_ms=100510 first_frame_ms=220 rss_bytes=10485760')\n"
                "    print('12-25 08:09:10.145   567   612 I ActivityTaskManager: Displayed dev.bistre.app/dev.bistre.bistre_app.MainActivity: +510ms')\n"
                "elif args[:3] == ['shell', 'dumpsys', 'meminfo']:\n"
                "    print('TOTAL PSS:   55296')\n",
                encoding="utf-8",
            )
            for tool in (sdkmanager, avdmanager, emulator, adb):
                os.chmod(tool, stat.S_IRWXU)

            base_env = {
                **os.environ,
                "ANDROID_HOME": str(sdk_root),
                "ANDROID_SDK_ROOT": str(sdk_root),
                "ANDROID_USER_HOME": str(root / "dot-android"),
                "ANDROID_AVD_HOME": str(avd_home),
                "ANDROID_EMU_STATE_FILE": str(state_file),
                "ANDROID_EMU_LOG_FILE": str(emu_daemon_log),
                "ANDROID_COLOREDBOX_FLOOR_APK": str(floor_apk_path),
            }
            emu_pid: int | None = None
            try:
                boot_proc = subprocess.run(
                    ["bash", str(script), "--boot-only"],
                    env=base_env,
                    capture_output=True,
                    text=True,
                    timeout=30,
                    check=False,
                )
                self.assertEqual(boot_proc.returncode, 0, boot_proc.stderr)
                self.assertIn("Booted Android emulator 'bistre_ci_perf'", boot_proc.stdout)
                self.assertTrue(state_file.is_file())

                state = dict(
                    line.split("=", 1)
                    for line in state_file.read_text(encoding="utf-8").splitlines()
                    if "=" in line
                )
                self.assertEqual(state["coloredbox_preinstalled"], "1")
                emu_pid = int(state["emu_pid"])
                os.kill(emu_pid, 0)

                measure_env = {
                    **base_env,
                    "ANDROID_EMU_USE_RUNNING": "1",
                    "ANDROID_PERF_RUNS": "2",
                    "ANDROID_PERF_SETTLE_S": "0",
                    "ANDROID_PERF_JSON_OUT": str(json_out),
                }
                measure_proc = subprocess.run(
                    ["bash", str(script), str(apk_path)],
                    env=measure_env,
                    capture_output=True,
                    text=True,
                    timeout=30,
                    check=False,
                )
                self.assertEqual(measure_proc.returncode, 0, measure_proc.stderr)
                self.assertEqual(emu_calls_log.read_text(encoding="utf-8").splitlines(), ["emulator"])

                adb_calls = [
                    json.loads(line)
                    for line in adb_log.read_text(encoding="utf-8").splitlines()
                ]
                floor_installs = [
                    cmd for cmd in adb_calls if cmd == ["install", "-r", "-g", str(floor_apk_path)]
                ]
                self.assertEqual(len(floor_installs), 1)
                self.assertIn(["emu", "kill"], adb_calls)

                data = json.loads(json_out.read_text(encoding="utf-8"))
                self.assertEqual(data["coloredbox_floor_ms"], 900)
                self.assertEqual(data["median_cold_start_ms"], 940)
                self.assertEqual(data["coloredbox_delta_ms"], 40)

                # Fail closed when ANDROID_EMU_USE_RUNNING=1 points at an exited emulator PID.
                dead_proc = subprocess.run(
                    ["bash", str(script), str(apk_path)],
                    env=measure_env,
                    capture_output=True,
                    text=True,
                    timeout=30,
                    check=False,
                )
                self.assertNotEqual(dead_proc.returncode, 0)
                self.assertIn("exited before measurement started", dead_proc.stderr)
            finally:
                if emu_pid is not None:
                    try:
                        os.kill(emu_pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass

    def test_build_android_ffi_uses_thin_lto_for_x86_64_and_fat_lto_for_arm64(self) -> None:
        script_text = (SCRIPTS_DIR / "build-android-ffi.sh").read_text(encoding="utf-8")
        self.assertIn('if [ "$abi" = "x86_64" ]; then', script_text)
        self.assertIn('export CARGO_PROFILE_RELEASE_LTO="thin"', script_text)
        self.assertIn('export CARGO_PROFILE_RELEASE_CODEGEN_UNITS="16"', script_text)
        self.assertIn('export CARGO_PROFILE_RELEASE_LTO="fat"', script_text)
        self.assertIn('export CARGO_PROFILE_RELEASE_CODEGEN_UNITS="1"', script_text)

    def test_emulator_perf_reports_startup_trace_and_enforces_thresholds(self) -> None:
        import zipfile

        script = SCRIPTS_DIR / "run-android-emulator-perf.sh"
        script_text = script.read_text(encoding="utf-8")
        self.assertIn('cold_start_budget_ms="${ANDROID_COLD_START_BUDGET_MS:-650}"', script_text)
        self.assertNotIn("cold_start_hard_fail_ms", script_text)
        self.assertNotIn("ANDROID_COLD_START_HARD_FAIL_MS", script_text)
        self.assertIn('coloredbox_delta_hard_fail_ms="${ANDROID_COLOREDBOX_DELTA_HARD_FAIL_MS:-150}"', script_text)
        self.assertNotIn("display_gap_hard_fail_ms", script_text)
        self.assertIn('idle_pss_budget_mib="${ANDROID_IDLE_PSS_BUDGET_MIB:-65}"', script_text)
        self.assertIn('idle_pss_hard_fail_mib="${ANDROID_IDLE_PSS_HARD_FAIL_MIB:-80}"', script_text)
        self.assertNotIn('unzip -l "$apk" | grep', script_text)

        startup_prof = (
            REPO_ROOT / "apps/bistre_app/android/app/src/main/startup-prof.txt"
        ).read_text(encoding="utf-8")
        self.assertIn(
            "PLdev/bistre/bistre_app/MainActivity;->onFlutterUiDisplayed()V",
            startup_prof,
        )
        manifest_xml = (
            REPO_ROOT / "apps/bistre_app/android/app/src/main/AndroidManifest.xml"
        ).read_text(encoding="utf-8")
        self.assertNotIn("ImpellerLazyShaderInitialization", manifest_xml)

        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            sdk_root = root / "android-sdk"
            avd_home = root / "avd"
            emu_args_log = root / "emu_args.txt"
            apk_path = root / "app-release.apk"

            with zipfile.ZipFile(apk_path, "w") as zf:
                zf.writestr("assets/dexopt/baseline.prof", b"stub-prof")

            (sdk_root / "system-images/android-35/default/x86_64").mkdir(parents=True)
            sdkmanager = sdk_root / "cmdline-tools/latest/bin/sdkmanager"
            avdmanager = sdk_root / "cmdline-tools/latest/bin/avdmanager"
            emulator = sdk_root / "emulator/emulator"
            adb = sdk_root / "platform-tools/adb"
            for tool in (sdkmanager, avdmanager, emulator, adb):
                tool.parent.mkdir(parents=True, exist_ok=True)

            sdkmanager.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            avdmanager.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                "mkdir -p \"${ANDROID_AVD_HOME}\"\n"
                "printf 'avd.ini.encoding=UTF-8\\n' > \"${ANDROID_AVD_HOME}/bistre_ci_perf.ini\"\n",
                encoding="utf-8",
            )
            emulator.write_text(
                "#!/usr/bin/env bash\n"
                f"printf '%s\\n' \"$*\" > {str(emu_args_log)!r}\n"
                "exec sleep 30\n",
                encoding="utf-8",
            )
            adb.write_text(
                "#!/usr/bin/env python3\n"
                "import os, sys\n"
                "args = sys.argv[1:]\n"
                "disp_ts = os.environ.get('TEST_DISPLAYED_TS', '08:09:10.145')\n"
                "pss_kb = os.environ.get('TEST_PSS_KB', '61440')\n"
                "if args[:3] == ['shell', 'getprop', 'sys.boot_completed']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'getprop', 'dev.bootcomplete']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'am', 'start']:\n"
                "    print('Status: ok')\n"
                "    print('LaunchState: COLD')\n"
                "    print('TotalTime: 510')\n"
                "elif args == ['logcat', '-d']:\n"
                "    print('I/EGL     : eglInitialize complete')\n"
                "    print('I/Impeller: Using the Impeller rendering backend (OpenGLES).')\n"
                "    print('12-25 08:09:10.100  1234  1256 I flutter : [BISTRE_PERF] first_frame_ms=42 rss_bytes=10485760')\n"
                "    print(f'12-25 {disp_ts}   567   612 I ActivityTaskManager: Displayed dev.bistre.app/dev.bistre.bistre_app.MainActivity: +510ms')\n"
                "elif args[:3] == ['shell', 'dumpsys', 'meminfo']:\n"
                "    print(f'TOTAL PSS:   {pss_kb}')\n",
                encoding="utf-8",
            )
            for tool in (sdkmanager, avdmanager, emulator, adb):
                os.chmod(tool, stat.S_IRWXU)

            env = {
                **os.environ,
                "ANDROID_HOME": str(sdk_root),
                "ANDROID_SDK_ROOT": str(sdk_root),
                "ANDROID_USER_HOME": str(root / "dot-android"),
                "ANDROID_AVD_HOME": str(avd_home),
                "ANDROID_EMU_CORES": "4",
                "ANDROID_PERF_RUNS": "1",
                "ANDROID_PERF_SETTLE_S": "0",
                "ANDROID_COLOREDBOX_FLOOR_MS": "450",
            }
            proc = subprocess.run(
                ["bash", str(script), str(apk_path)],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("-cores 4", emu_args_log.read_text(encoding="utf-8"))
            self.assertIn("first_frame_ms=42", proc.stdout)
            self.assertIn("Displayed dev.bistre.app/", proc.stdout)
            self.assertIn("cold_start=510ms", proc.stdout)
            self.assertNotIn("Diagnostic Android logcat", proc.stderr)
            self.assertIn("display_gap=45ms (diagnostic)", proc.stdout)
            self.assertIn("idle_total_pss=61440KB/60MiB (budget 65MiB, hard-fail 80MiB)", proc.stdout)

            fail_env = {**env, "ANDROID_COLOREDBOX_DELTA_HARD_FAIL_MS": "50"}
            fail_proc = subprocess.run(
                ["bash", str(script), str(apk_path)],
                env=fail_env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertNotEqual(fail_proc.returncode, 0)
            self.assertIn("Diagnostic Android logcat", fail_proc.stderr)
            self.assertIn("eglInitialize complete", fail_proc.stderr)
            self.assertIn("Impeller rendering backend", fail_proc.stderr)

            # High SwiftShader display_gap (e.g. 1311ms) is reported as diagnostic telemetry and does not hard-fail.
            slow_gap = subprocess.run(
                ["bash", str(script), str(apk_path)],
                env={**env, "TEST_DISPLAYED_TS": "08:09:11.411"},
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertEqual(slow_gap.returncode, 0, slow_gap.stderr)
            self.assertIn("display_gap=1311ms (diagnostic)", slow_gap.stdout)

            # Idle PSS above 80 MiB still hard-fails.
            high_pss = subprocess.run(
                ["bash", str(script), str(apk_path)],
                env={**env, "TEST_PSS_KB": "88064"},
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertNotEqual(high_pss.returncode, 0)
            self.assertIn("idle_total_pss 88064KB (86MiB) exceeds hard-fail threshold 80MiB", high_pss.stderr)

    def test_emulator_perf_speed_profile_phase_telemetry_and_stable_ceiling(self) -> None:
        import zipfile

        script = SCRIPTS_DIR / "run-android-emulator-perf.sh"

        def run_stub(
            *,
            total_times: list[int],
            extra_env: dict[str, str],
            floor_times: list[int] | None = None,
            provide_floor_apk: bool = False,
        ) -> tuple[subprocess.CompletedProcess[str], list[list[str]], pathlib.Path]:
            td_obj = tempfile.TemporaryDirectory()
            self.addCleanup(td_obj.cleanup)
            root = pathlib.Path(td_obj.name)
            sdk_root = root / "android-sdk"
            avd_home = root / "avd"
            adb_log = root / "adb_calls.jsonl"
            run_counter = root / "run_idx.txt"
            run_counter.write_text("0", encoding="utf-8")
            floor_counter = root / "floor_idx.txt"
            floor_counter.write_text("0", encoding="utf-8")
            apk_path = root / "app-release.apk"
            with zipfile.ZipFile(apk_path, "w") as zf:
                zf.writestr("assets/dexopt/baseline.prof", b"stub-prof")

            floor_apk_path = root / "coloredbox-floor.apk"
            if provide_floor_apk:
                with zipfile.ZipFile(floor_apk_path, "w") as zf:
                    zf.writestr("AndroidManifest.xml", b"stub-manifest")

            (sdk_root / "system-images/android-35/default/x86_64").mkdir(parents=True)
            sdkmanager = sdk_root / "cmdline-tools/latest/bin/sdkmanager"
            avdmanager = sdk_root / "cmdline-tools/latest/bin/avdmanager"
            emulator = sdk_root / "emulator/emulator"
            adb = sdk_root / "platform-tools/adb"
            for tool in (sdkmanager, avdmanager, emulator, adb):
                tool.parent.mkdir(parents=True, exist_ok=True)

            sdkmanager.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            avdmanager.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                "mkdir -p \"${ANDROID_AVD_HOME}\"\n"
                "printf 'avd.ini.encoding=UTF-8\\n' > \"${ANDROID_AVD_HOME}/bistre_ci_perf.ini\"\n",
                encoding="utf-8",
            )
            emulator.write_text("#!/usr/bin/env bash\nexec sleep 30\n", encoding="utf-8")
            adb.write_text(
                "#!/usr/bin/env python3\n"
                "import json, pathlib, sys\n"
                f"log = pathlib.Path({str(adb_log)!r})\n"
                f"counter = pathlib.Path({str(run_counter)!r})\n"
                f"floor_counter = pathlib.Path({str(floor_counter)!r})\n"
                f"totals = {total_times!r}\n"
                f"floors = {floor_times!r}\n"
                "args = sys.argv[1:]\n"
                "with log.open('a', encoding='utf-8') as f:\n"
                "    f.write(json.dumps(args) + '\\n')\n"
                "if args[:3] == ['shell', 'getprop', 'sys.boot_completed']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'getprop', 'dev.bootcomplete']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'am', 'start']:\n"
                "    comp = args[-1]\n"
                "    if 'coloredbox_floor' in comp:\n"
                "        idx = int(floor_counter.read_text(encoding='utf-8'))\n"
                "        floor_counter.write_text(str(idx + 1), encoding='utf-8')\n"
                "        t = floors[min(idx, len(floors) - 1)] if floors else 1000\n"
                "    else:\n"
                "        idx = int(counter.read_text(encoding='utf-8'))\n"
                "        counter.write_text(str(idx + 1), encoding='utf-8')\n"
                "        t = totals[min(idx, len(totals) - 1)]\n"
                "    print('Status: ok')\n"
                "    print('LaunchState: COLD')\n"
                "    print(f'TotalTime: {t}')\n"
                "elif args == ['logcat', '-d']:\n"
                "    run_num = int(counter.read_text(encoding='utf-8'))\n"
                "    if run_num == 1:\n"
                "        print('12-25 08:09:09.610  1234  1260 I impeller: Compiling SwiftShader pipeline shader cache (cold)')\n"
                "        print('12-25 08:09:09.680  1234  1260 I impeller: Built 12 Vulkan shaders for SwiftShader')\n"
                "    elif run_num == 2:\n"
                "        print('12-25 08:09:09.615  1234  1260 I impeller: Loaded Vulkan pipeline cache from code_cache')\n"
                "    print('12-25 08:09:09.590  1234  1256 I BistrePerf: [BISTRE_PERF] phase=process_start epoch_ms=100000')\n"
                "    print('12-25 08:09:09.770  1234  1256 I BistrePerf: [BISTRE_PERF] phase=ffi_dlopen epoch_ms=100180 dur_ms=45')\n"
                "    print('12-25 08:09:09.880  1234  1256 I flutter : [BISTRE_PERF] phase=dart_isolate_ready epoch_ms=100290')\n"
                "    print('12-25 08:09:10.100  1234  1256 I flutter : [BISTRE_PERF] phase=first_frame epoch_ms=100510 first_frame_ms=220 rss_bytes=10485760')\n"
                "    print('12-25 08:09:10.145   567   612 I ActivityTaskManager: Displayed dev.bistre.app/dev.bistre.bistre_app.MainActivity: +510ms')\n"
                "elif args[:3] == ['shell', 'dumpsys', 'meminfo']:\n"
                "    print('TOTAL PSS:   61440')\n",
                encoding="utf-8",
            )
            for tool in (sdkmanager, avdmanager, emulator, adb):
                os.chmod(tool, stat.S_IRWXU)

            env = {
                **os.environ,
                "ANDROID_HOME": str(sdk_root),
                "ANDROID_SDK_ROOT": str(sdk_root),
                "ANDROID_USER_HOME": str(root / "dot-android"),
                "ANDROID_AVD_HOME": str(avd_home),
                "ANDROID_PERF_SETTLE_S": "0",
                **extra_env,
            }
            if provide_floor_apk and "ANDROID_COLOREDBOX_FLOOR_APK" not in env:
                env["ANDROID_COLOREDBOX_FLOOR_APK"] = str(floor_apk_path)
            proc = subprocess.run(
                ["bash", str(script), str(apk_path)],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            adb_calls = (
                [json.loads(line) for line in adb_log.read_text(encoding="utf-8").splitlines()]
                if adb_log.is_file()
                else []
            )
            return proc, adb_calls, root

        with tempfile.TemporaryDirectory() as out_td:
            out_dir = pathlib.Path(out_td)

            # 0) Fail fast when ColoredBox floor calibration is missing.
            proc_missing_floor, adb_missing, _ = run_stub(
                total_times=[1100, 1100, 1100, 1100, 1100],
                extra_env={},
            )
            self.assertNotEqual(proc_missing_floor.returncode, 0)
            self.assertIn("ColoredBox floor calibration required", proc_missing_floor.stderr)
            self.assertEqual(adb_missing, [])

            # 1) Unified stable 150ms ColoredBox delta ceiling: 5-run default, same-runner floor APK
            #    calibration, speed-profile before am start, pm clear before Run 1 only, Impeller
            #    Run 1 vs Run 2, fails when delta == 151ms (1651 - 1500), and emits full telemetry
            #    JSON and step summary without stale v3.0.0 blocker or PR ratchet fields.
            json_path = out_dir / "ceiling_fail.json"
            summary_path = out_dir / "summary.md"
            proc_ceiling_fail, adb_calls, _ = run_stub(
                total_times=[1720, 1645, 1651, 1655, 1649],
                floor_times=[1520, 1495, 1500, 1510, 1498],
                provide_floor_apk=True,
                extra_env={
                    "ANDROID_PERF_JSON_OUT": str(json_path),
                    "ANDROID_PERF_SUMMARY_OUT": str(summary_path),
                },
            )
            self.assertNotEqual(proc_ceiling_fail.returncode, 0)
            self.assertIn("ColoredBox baseline delta 151ms", proc_ceiling_fail.stderr)
            self.assertIn("coloredbox_delta_150ms threshold 150ms", proc_ceiling_fail.stderr)
            self.assertIn(
                "process_start=0ms -> ffi_dlopen=180ms -> dart_isolate_ready=290ms -> first_frame=510ms (ffi_dlopen_dur=45ms)",
                proc_ceiling_fail.stdout,
            )
            self.assertIn(
                "process_start->ffi_dlopen=180ms | ffi_dlopen->dart_isolate_ready=110ms | dart_isolate_ready->first_frame=220ms | first_frame->displayed=45ms (bottleneck=dart_isolate_ready->first_frame:220ms)",
                proc_ceiling_fail.stdout,
            )
            self.assertIn(
                "impeller_run1_vs_run2: run1(pm_clear)=1720ms (impeller_lines=2) vs run2(code_cache)=1645ms (impeller_lines=1) delta=-75ms impeller_lines_delta=-1",
                proc_ceiling_fail.stdout,
            )

            compile_cmd = ["shell", "cmd", "package", "compile", "-m", "speed-profile", "-f", "dev.bistre.app"]
            pm_clear_cmd = ["shell", "pm", "clear", "dev.bistre.app"]
            uninstall_floor_cmd = ["uninstall", "dev.bistre.coloredbox_floor"]
            self.assertIn(compile_cmd, adb_calls)
            self.assertIn(uninstall_floor_cmd, adb_calls)
            self.assertEqual(adb_calls.count(pm_clear_cmd), 1)
            bistre_start_indices = [
                i
                for i, cmd in enumerate(adb_calls)
                if cmd[:3] == ["shell", "am", "start"] and "dev.bistre.app" in cmd[-1]
            ]
            floor_start_indices = [
                i
                for i, cmd in enumerate(adb_calls)
                if cmd[:3] == ["shell", "am", "start"] and "coloredbox_floor" in cmd[-1]
            ]
            self.assertEqual(len(bistre_start_indices), 5)
            self.assertEqual(len(floor_start_indices), 5)
            self.assertLess(adb_calls.index(compile_cmd), adb_calls.index(pm_clear_cmd))
            self.assertLess(adb_calls.index(pm_clear_cmd), bistre_start_indices[0])

            data = json.loads(json_path.read_text(encoding="utf-8"))
            self.assertEqual(data["gate"], "coloredbox_delta_150ms")
            self.assertNotIn("release_promotion_blocker", data)
            self.assertNotIn("mode", data)
            self.assertNotIn("main_best_delta_ms", data)
            self.assertNotIn("ratchet_pct", data)
            self.assertNotIn("ratchet_min_threshold_ms", data)
            self.assertEqual(data["hardware_arm64_hard_target_ms"], 900)
            self.assertEqual(data["hardware_arm64_stretch_target_ms"], 350)
            self.assertEqual(data["median_cold_start_ms"], 1651)
            self.assertEqual(data["coloredbox_floor_ms"], 1500)
            self.assertEqual(data["coloredbox_floor_source"], "measured")
            self.assertEqual(data["coloredbox_delta_ms"], 151)
            self.assertEqual(data["effective_delta_threshold_ms"], 150)
            self.assertNotIn("cold_start_hard_fail_ms", data)
            self.assertEqual(data["median_display_gap_ms"], 45)
            self.assertNotIn("display_gap_hard_fail_ms", data)
            self.assertEqual(data["idle_pss_hard_fail_mib"], 80)
            self.assertEqual(data["phases_median_ms"]["process_start_ms"], 0)
            self.assertEqual(data["phases_median_ms"]["ffi_dlopen_ms"], 180)
            self.assertEqual(data["phases_median_ms"]["ffi_dlopen_dur_ms"], 45)
            self.assertEqual(data["phases_median_ms"]["dart_isolate_ready_ms"], 290)
            self.assertEqual(data["phases_median_ms"]["first_frame_ms"], 510)
            self.assertEqual(data["phase_deltas_median_ms"]["process_start_to_ffi_dlopen_ms"], 180)
            self.assertEqual(data["phase_deltas_median_ms"]["ffi_dlopen_to_dart_isolate_ready_ms"], 110)
            self.assertEqual(data["phase_deltas_median_ms"]["dart_isolate_ready_to_first_frame_ms"], 220)
            self.assertEqual(data["phase_deltas_median_ms"]["process_start_to_dart_isolate_ready_ms"], 290)
            self.assertEqual(data["phase_deltas_median_ms"]["process_start_to_first_frame_ms"], 510)
            self.assertEqual(data["phase_deltas_median_ms"]["first_frame_to_displayed_ms"], 45)
            self.assertEqual(
                data["bottleneck_phase"],
                {"stage": "dart_isolate_ready->first_frame", "delta_ms": 220},
            )
            impeller_diag = data["impeller_diagnostic"]
            self.assertEqual(impeller_diag["run1_post_pm_clear"]["cold_start_ms"], 1720)
            self.assertEqual(impeller_diag["run1_post_pm_clear"]["impeller_log_count"], 2)
            self.assertEqual(impeller_diag["run2_retained_code_cache"]["cold_start_ms"], 1645)
            self.assertEqual(impeller_diag["run2_retained_code_cache"]["impeller_log_count"], 1)
            self.assertEqual(impeller_diag["cold_start_delta_ms"], -75)
            self.assertEqual(impeller_diag["impeller_log_count_delta"], -1)
            self.assertFalse(data["passed"])
            summary_text = summary_path.read_text(encoding="utf-8")
            self.assertIn("process_start=0ms -> ffi_dlopen=180ms", summary_text)
            self.assertIn("headless SwiftShader `ColoredBox` delta ceiling `<= 150 ms`", summary_text)
            self.assertNotIn("v3.0.0", summary_text)
            self.assertIn("physical `arm64-v8a` hardware targets `<= 900 ms` hard / `350 ms` stretch", summary_text)
            self.assertIn("Impeller Run 1 (`pm clear`) vs Run 2 (retained `code_cache`)", summary_text)
            self.assertIn("| `process_start -> ffi_dlopen` | `180ms` |", summary_text)
            self.assertIn("| `ffi_dlopen -> dart_isolate_ready` | `110ms` |", summary_text)
            self.assertIn("| `dart_isolate_ready -> first_frame` | `220ms` |", summary_text)
            self.assertIn("| `first_frame -> Displayed` (`display_gap`) | `45ms` |", summary_text)
            self.assertIn("| `ColoredBox` floor (`measured`) | `1500ms` |", summary_text)
            self.assertIn("| `ColoredBox` delta (`TotalTime - floor`) | `151ms` |", summary_text)
            self.assertIn("telemetry/diagnostic; not hard-failed on SwiftShader", summary_text)
            self.assertIn("`dart_isolate_ready->first_frame` (`220 ms`)", summary_text)

            ci_doc = (REPO_ROOT / "docs/CI_AND_RELEASE.md").read_text(encoding="utf-8")
            self.assertIn("coloredbox_delta_hard_fail_ms = 150", ci_doc)
            self.assertNotIn("max(ceil(main_best_delta_ms * 1.05), 75 ms)", ci_doc)
            self.assertIn("<= 900 ms", ci_doc)
            self.assertIn("350 ms", ci_doc)
            self.assertNotIn("\u2014", ci_doc)

            # 2) Stable 150ms ceiling passes at exact boundary (150ms) and at 93ms even when
            #    absolute SwiftShader median is high (1743ms - 1650ms = 93ms).
            pass_exact_json = out_dir / "ceiling_exact_150.json"
            proc_exact_150, _, _ = run_stub(
                total_times=[1750, 1750, 1750, 1750, 1750],
                extra_env={
                    "ANDROID_COLOREDBOX_FLOOR_MS": "1600",
                    "ANDROID_PERF_JSON_OUT": str(pass_exact_json),
                },
            )
            self.assertEqual(proc_exact_150.returncode, 0, proc_exact_150.stderr)
            exact_data = json.loads(pass_exact_json.read_text(encoding="utf-8"))
            self.assertEqual(exact_data["effective_delta_threshold_ms"], 150)
            self.assertEqual(exact_data["coloredbox_delta_ms"], 150)
            self.assertTrue(exact_data["passed"])

            proc_93_pass, _, _ = run_stub(
                total_times=[1780, 1740, 1743, 1750, 1738],
                extra_env={
                    "ANDROID_COLOREDBOX_FLOOR_MS": "1650",
                },
            )
            self.assertEqual(proc_93_pass.returncode, 0, proc_93_pass.stderr)

            # 3) Explicit ANDROID_COLOREDBOX_DELTA_HARD_FAIL_MS override and invalid input check.
            override_json = out_dir / "override_ok.json"
            proc_override_ok, _, _ = run_stub(
                total_times=[1680, 1680, 1680, 1680, 1680],
                extra_env={
                    "ANDROID_COLOREDBOX_FLOOR_MS": "1600",
                    "ANDROID_COLOREDBOX_DELTA_HARD_FAIL_MS": "80",
                    "ANDROID_PERF_JSON_OUT": str(override_json),
                },
            )
            self.assertEqual(proc_override_ok.returncode, 0, proc_override_ok.stderr)
            override_data = json.loads(override_json.read_text(encoding="utf-8"))
            self.assertEqual(override_data["gate"], "coloredbox_delta_80ms")
            self.assertEqual(override_data["effective_delta_threshold_ms"], 80)

            proc_override_fail, _, _ = run_stub(
                total_times=[1681, 1681, 1681, 1681, 1681],
                extra_env={
                    "ANDROID_COLOREDBOX_FLOOR_MS": "1600",
                    "ANDROID_COLOREDBOX_DELTA_HARD_FAIL_MS": "80",
                },
            )
            self.assertNotEqual(proc_override_fail.returncode, 0)
            self.assertIn("coloredbox_delta_80ms threshold 80ms", proc_override_fail.stderr)

            proc_invalid_cap, adb_invalid_cap, _ = run_stub(
                total_times=[1600, 1600, 1600, 1600, 1600],
                extra_env={
                    "ANDROID_COLOREDBOX_FLOOR_MS": "1600",
                    "ANDROID_COLOREDBOX_DELTA_HARD_FAIL_MS": "-5",
                },
            )
            self.assertEqual(proc_invalid_cap.returncode, 2)
            self.assertIn("ANDROID_COLOREDBOX_DELTA_HARD_FAIL_MS must be a non-negative integer", proc_invalid_cap.stderr)
            self.assertEqual(adb_invalid_cap, [])

    def test_emulator_perf_parses_meminfo_categories_and_coloredbox_idle_pss_delta(self) -> None:
        import zipfile

        script = SCRIPTS_DIR / "run-android-emulator-perf.sh"
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            sdk_root = root / "android-sdk"
            avd_home = root / "avd"
            state_file = root / "adb_state.json"
            state_file.write_text(json.dumps({"cb_mem": 0, "app_mem": 0}), encoding="utf-8")
            baseline_apk = root / "coloredbox-floor-x86_64-release.apk"
            app_apk = root / "app-x86_64-release.apk"
            for apk_file in (baseline_apk, app_apk):
                with zipfile.ZipFile(apk_file, "w") as zf:
                    zf.writestr("assets/dexopt/baseline.prof", b"stub-prof")

            (sdk_root / "system-images/android-35/default/x86_64").mkdir(parents=True)
            sdkmanager = sdk_root / "cmdline-tools/latest/bin/sdkmanager"
            avdmanager = sdk_root / "cmdline-tools/latest/bin/avdmanager"
            emulator = sdk_root / "emulator/emulator"
            adb = sdk_root / "platform-tools/adb"
            for tool in (sdkmanager, avdmanager, emulator, adb):
                tool.parent.mkdir(parents=True, exist_ok=True)

            sdkmanager.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            avdmanager.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                "mkdir -p \"${ANDROID_AVD_HOME}\"\n"
                "printf 'avd.ini.encoding=UTF-8\\n' > \"${ANDROID_AVD_HOME}/bistre_ci_perf.ini\"\n",
                encoding="utf-8",
            )
            emulator.write_text("#!/usr/bin/env bash\nexec sleep 30\n", encoding="utf-8")
            adb.write_text(
                "#!/usr/bin/env python3\n"
                "import json, pathlib, sys\n"
                f"state_p = pathlib.Path({str(state_file)!r})\n"
                "args = sys.argv[1:]\n"
                "state = json.loads(state_p.read_text(encoding='utf-8'))\n"
                "if args[:3] == ['shell', 'getprop', 'sys.boot_completed']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'getprop', 'dev.bootcomplete']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'am', 'start']:\n"
                "    print('Status: ok')\n"
                "    print('LaunchState: COLD')\n"
                "    print('TotalTime: 900' if 'coloredbox_floor' in args[-1] else 'TotalTime: 960')\n"
                "elif args == ['logcat', '-d']:\n"
                "    print('12-25 08:09:09.590  1234  1256 I BistrePerf: [BISTRE_PERF] phase=process_start epoch_ms=100000')\n"
                "    print('12-25 08:09:10.041  1234  1256 I flutter : [BISTRE_PERF] phase=first_frame epoch_ms=100451 first_frame_ms=220')\n"
                "    print('12-25 08:09:10.500   567   612 I ActivityTaskManager: Displayed dev.bistre.app/dev.bistre.bistre_app.MainActivity: +960ms')\n"
                "elif args[:3] == ['shell', 'dumpsys', 'meminfo']:\n"
                "    is_floor = len(args) >= 4 and args[3] == 'dev.bistre.coloredbox_floor'\n"
                "    if is_floor:\n"
                "        idx = state['cb_mem']\n"
                "        state['cb_mem'] = idx + 1\n"
                "        off = [0, 100, -100][idx % 3]\n"
                "        nh, dh, st, so, apk, dex, egl, gl, gr, tot = 9000+off, 2500+off, 320, 8000, 3000, 1800, 11000, 7000, 18000, 52000+off\n"
                "    else:\n"
                "        idx = state['app_mem']\n"
                "        state['app_mem'] = idx + 1\n"
                "        off = [200, 0, -200][idx % 3]\n"
                "        nh, dh, st, so, apk, dex, egl, gl, gr, tot = 16000+off, 3600+off, 512, 12000, 5400, 3100, 11200, 7200, 18400, 60000+off\n"
                "    state_p.write_text(json.dumps(state), encoding='utf-8')\n"
                "    pkg = args[3] if len(args) >= 4 else 'dev.bistre.app'\n"
                "    print(f'** MEMINFO in pid 1234 [{pkg}] **')\n"
                "    print(f'  Native Heap    {nh}    {nh}        0        0    {nh}')\n"
                "    print(f'  Dalvik Heap     {dh}     {dh}        0        0     {dh}')\n"
                "    print(f'        Stack      {st}      {st}        0        0      {st}')\n"
                "    print(f'     .so mmap    {so}     1000    10000        0    20000')\n"
                "    print(f'    .apk mmap     {apk}        0     5000        0     9000')\n"
                "    print(f'    .dex mmap     {dex}      100     2800        0     6000')\n"
                "    print(f'   EGL mtrack    {egl}    {egl}        0        0    {egl}')\n"
                "    print(f'    GL mtrack     {gl}     {gl}        0        0     {gl}')\n"
                "    print(f'        TOTAL    {tot}    40000    18000        0   100000')\n"
                "    print('')\n"
                "    print(' App Summary')\n"
                "    print(f'         Native Heap:    {nh}')\n"
                "    print(f'            Graphics:    {gr}')\n"
                "    print(f'               Stack:      {st}')\n"
                "    print(f'           TOTAL PSS:    {tot}            TOTAL RSS:   100000')\n",
                encoding="utf-8",
            )
            for tool in (sdkmanager, avdmanager, emulator, adb):
                os.chmod(tool, stat.S_IRWXU)

            json_out = root / "meminfo.json"
            summary_out = root / "meminfo.md"
            env = {
                **os.environ,
                "ANDROID_HOME": str(sdk_root),
                "ANDROID_SDK_ROOT": str(sdk_root),
                "ANDROID_USER_HOME": str(root / "dot-android"),
                "ANDROID_AVD_HOME": str(avd_home),
                "ANDROID_PERF_RUNS": "3",
                "ANDROID_PERF_SETTLE_S": "0",
                "ANDROID_COLOREDBOX_FLOOR_APK": str(baseline_apk),
                "ANDROID_PERF_JSON_OUT": str(json_out),
                "ANDROID_PERF_SUMMARY_OUT": str(summary_out),
            }
            proc = subprocess.run(
                ["bash", str(script), str(app_apk)],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            data = json.loads(json_out.read_text(encoding="utf-8"))
            self.assertEqual(data["idle_pss_breakdown_median_kb"]["native_heap_kb"], 16000)
            self.assertEqual(data["idle_pss_breakdown_median_kb"]["dalvik_heap_kb"], 3600)
            self.assertEqual(data["idle_pss_breakdown_median_kb"]["graphics_egl_gl_kb"], 18400)
            self.assertEqual(data["idle_pss_breakdown_median_kb"]["so_mmap_kb"], 12000)
            self.assertEqual(data["idle_pss_breakdown_median_kb"]["dex_oat_mmap_kb"], 3100)
            self.assertEqual(data["idle_pss_breakdown_median_kb"]["stack_kb"], 512)
            self.assertEqual(data["idle_pss_breakdown_median_kb"]["total_pss_kb"], 60000)
            self.assertEqual(
                data["coloredbox_idle_pss_breakdown_median_kb"]["native_heap_kb"], 9000
            )
            self.assertEqual(
                data["coloredbox_idle_pss_breakdown_median_kb"]["graphics_egl_gl_kb"], 18000
            )
            self.assertEqual(data["coloredbox_idle_pss_floor_kb"], 52000)
            self.assertEqual(data["coloredbox_idle_pss_delta_kb"], 8000)
            self.assertEqual(data["coloredbox_idle_pss_runs_kb"], [52000, 52100, 51900])
            self.assertIn("idle_pss_breakdown: Native Heap=16000KB (15.6MiB)", proc.stdout)
            self.assertIn("Graphics/EGL/GL=18400KB (18.0MiB)", proc.stdout)
            self.assertIn(
                "coloredbox_idle_pss_floor=52000KB/51MiB bistre_over_floor_delta=+8000KB/+7.81MiB",
                proc.stdout,
            )
            self.assertIn(
                "coloredbox_idle_pss_breakdown: Native Heap=9000KB (8.8MiB)", proc.stdout
            )
            summary_text = summary_out.read_text(encoding="utf-8")
            self.assertIn(
                "| `Native Heap` | `16000` | `15.6` | `9000` | `+7000` |", summary_text
            )
            self.assertIn(
                "| `Graphics/EGL/GL` | `18400` | `18.0` | `18000` | `+400` |", summary_text
            )
            self.assertIn(
                "ColoredBox idle PSS floor (median of 3):** `52000 KB` / `51 MiB`", summary_text
            )

    def test_android_meminfo_parser_extracts_categories_and_medians(self) -> None:
        if str(SCRIPTS_DIR) not in sys.path:
            sys.path.insert(0, str(SCRIPTS_DIR))
        import android_meminfo_parser as parser

        sample_full = """Applications Memory Usage (in Kilobytes):
Uptime: 123456 Realtime: 123456

** MEMINFO in pid 4321 [dev.bistre.app] **
                   Pss  Private  Private  SwapPss      Rss     Heap     Heap     Heap
                 Total    Dirty    Clean    Dirty    Total     Size    Alloc     Free
                ------   ------   ------   ------   ------   ------   ------   ------
  Native Heap    15234    15100       12      120    16200    24576    18432     6144
  Dalvik Heap     4312     4200        0       40     5100     8192     4312     3880
 Dalvik Other     1240     1180        0        0     1300
        Stack      620      620        0        0      620
       Ashmem      412      120      292        0     1024
    Other dev       12        0       12        0      256
     .so mmap    28450     1020    14200        0    48900
    .jar mmap        0        0        0        0        0
    .apk mmap     1840        0      920        0     3200
    .ttf mmap      520        0      480        0      900
    .dex mmap     2110       40     1920        0     2800
    .oat mmap     3420        0     2800        0     4500
    .art mmap     1650      980      320        0     3100
   Other mmap      310        4      180        0      800
      Gfx dev      500      500        0        0      500
   EGL mtrack     6400     6400        0        0     6400
    GL mtrack     3200     3200        0        0     3200
      Unknown     4850     4800        0       20     4900
        TOTAL    75080    38164    20936      180   102800    32768    22744    10024

 App Summary
                       Pss(KB)                        Rss(KB)
                        ------                         ------
           Java Heap:     5962                          8200
         Native Heap:    15234                         16200
                Code:    36340                         60300
               Stack:      620                           620
            Graphics:    10100                         10100
       Private Other:     6424
              System:      400
             Unknown:

           TOTAL PSS:    75080            TOTAL RSS:   102800       TOTAL SWAP PSS:      180
"""
        parsed = parser.parse_meminfo_pss(sample_full)
        self.assertEqual(parsed["native_heap_kb"], 15234)
        self.assertEqual(parsed["dalvik_heap_kb"], 4312)
        self.assertEqual(parsed["dalvik_other_kb"], 1240)
        self.assertEqual(parsed["so_mmap_kb"], 28450)
        self.assertEqual(parsed["dex_oat_mmap_kb"], 5530)
        self.assertEqual(parsed["apk_mmap_kb"], 1840)
        self.assertEqual(parsed["ttf_mmap_kb"], 520)
        self.assertEqual(parsed["art_mmap_kb"], 1650)
        self.assertEqual(parsed["other_mmap_kb"], 310)
        self.assertEqual(parsed["graphics_egl_gl_kb"], 10100)
        self.assertEqual(parsed["stack_kb"], 620)
        self.assertEqual(parsed["ashmem_kb"], 412)
        self.assertEqual(parsed["unknown_kb"], 4850)
        self.assertEqual(parsed["other_kb"], 12)
        self.assertEqual(parsed["total_pss_kb"], 75080)

        # App Summary Graphics fallback when Gfx/EGL/GL mtrack rows are absent
        sample_summary_gfx = """
  Native Heap    10000    10000        0        0    10000
  Dalvik Heap     2000     2000        0        0     2000
        TOTAL    20000    12000        0        0    20000

 App Summary
            Graphics:     3500
           TOTAL PSS:    20000
"""
        parsed_gfx = parser.parse_meminfo_pss(sample_summary_gfx)
        self.assertEqual(parsed_gfx["graphics_egl_gl_kb"], 3500)
        self.assertEqual(parsed_gfx["total_pss_kb"], 20000)

        # Minimal TOTAL PSS stub preserves total_pss_kb without fabricating zeroes
        parsed_stub = parser.parse_meminfo_pss("TOTAL PSS:   78615\n")
        self.assertEqual(parsed_stub["total_pss_kb"], 78615)
        self.assertIsNone(parsed_stub["native_heap_kb"])
        self.assertIsNone(parsed_stub["so_mmap_kb"])

        # Multi-run median and formatting
        run2 = dict(parsed)
        run2["native_heap_kb"] = 17234
        run2["total_pss_kb"] = 77080
        run3 = dict(parsed)
        run3["native_heap_kb"] = 16234
        run3["total_pss_kb"] = 76080
        med = parser.summarize_meminfo_runs([parsed, run2, run3])
        self.assertEqual(med["native_heap_kb"], 16234)
        self.assertEqual(med["total_pss_kb"], 76080)

        stdout_line = parser.format_meminfo_stdout(med)
        self.assertIn("Native Heap=16234KB (15.9MiB)", stdout_line)
        self.assertIn("Dalvik Other=1240KB (1.2MiB)", stdout_line)
        self.assertIn(".dex/.oat mmap=5530KB (5.4MiB)", stdout_line)
        self.assertIn(".apk mmap=1840KB (1.8MiB)", stdout_line)
        self.assertIn(".ttf mmap=520KB (0.5MiB)", stdout_line)
        self.assertIn(".art mmap=1650KB (1.6MiB)", stdout_line)
        self.assertIn("Other mmap=310KB (0.3MiB)", stdout_line)
        self.assertIn("Graphics/EGL/GL=10100KB (9.9MiB)", stdout_line)
        self.assertIn("Total PSS=76080KB (74.3MiB)", stdout_line)

        md_table = parser.format_meminfo_markdown(med)
        self.assertIn("| `Native Heap` | `16234` | `15.9` |", md_table)
        self.assertIn("| `Dalvik Other` | `1240` | `1.2` |", md_table)
        self.assertIn("| `.apk mmap` | `1840` | `1.8` |", md_table)
        self.assertIn("| `.ttf mmap` | `520` | `0.5` |", md_table)
        self.assertIn("| `.art mmap` | `1650` | `1.6` |", md_table)
        self.assertIn("| `Other mmap` | `310` | `0.3` |", md_table)
        self.assertIn("| `Total PSS` | `76080` | `74.3` |", md_table)

    def test_emulator_perf_emits_meminfo_category_breakdown(self) -> None:
        import zipfile

        script = SCRIPTS_DIR / "run-android-emulator-perf.sh"
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            sdk_root = root / "android-sdk"
            avd_home = root / "avd"
            apk_path = root / "app-x86_64-release.apk"
            json_out = root / "android-perf.json"
            summary_out = root / "summary.md"

            with zipfile.ZipFile(apk_path, "w") as zf:
                zf.writestr("assets/dexopt/baseline.prof", b"stub-prof")

            (sdk_root / "system-images/android-35/default/x86_64").mkdir(parents=True)
            sdkmanager = sdk_root / "cmdline-tools/latest/bin/sdkmanager"
            avdmanager = sdk_root / "cmdline-tools/latest/bin/avdmanager"
            emulator = sdk_root / "emulator/emulator"
            adb = sdk_root / "platform-tools/adb"
            for tool in (sdkmanager, avdmanager, emulator, adb):
                tool.parent.mkdir(parents=True, exist_ok=True)

            sdkmanager.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            avdmanager.write_text(
                "#!/usr/bin/env bash\nset -euo pipefail\n"
                "mkdir -p \"${ANDROID_AVD_HOME}\"\n"
                "printf 'avd.ini.encoding=UTF-8\\n' > \"${ANDROID_AVD_HOME}/bistre_ci_perf.ini\"\n",
                encoding="utf-8",
            )
            emulator.write_text("#!/usr/bin/env bash\nexec sleep 30\n", encoding="utf-8")
            adb.write_text(
                "#!/usr/bin/env python3\n"
                "import sys\n"
                "args = sys.argv[1:]\n"
                "if args[:3] == ['shell', 'getprop', 'sys.boot_completed']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'getprop', 'dev.bootcomplete']:\n"
                "    print('1')\n"
                "elif args[:3] == ['shell', 'am', 'start']:\n"
                "    print('Status: ok\\nLaunchState: COLD\\nTotalTime: 510')\n"
                "elif args == ['logcat', '-d']:\n"
                "    print('12-25 08:09:10.100  1234  1256 I flutter : [BISTRE_PERF] first_frame_ms=42 rss_bytes=10485760')\n"
                "    print('12-25 08:09:10.145   567   612 I ActivityTaskManager: Displayed dev.bistre.app/dev.bistre.bistre_app.MainActivity: +510ms')\n"
                "elif args[:3] == ['shell', 'dumpsys', 'meminfo']:\n"
                "    print('  Native Heap    14000    14000        0        0    15000')\n"
                "    print('  Dalvik Heap     3200     3200        0        0     4000')\n"
                "    print('        Stack      512      512        0        0      512')\n"
                "    print('       Ashmem      256      128      128        0      512')\n"
                "    print('     .so mmap    24000      500    12000        0    40000')\n"
                "    print('    .dex mmap     1800       20     1600        0     2400')\n"
                "    print('    .oat mmap     2200        0     2000        0     3000')\n"
                "    print('   EGL mtrack     5000     5000        0        0     5000')\n"
                "    print('    GL mtrack     2000     2000        0        0     2000')\n"
                "    print('      Unknown     4000     4000        0        0     4000')\n"
                "    print('        TOTAL    56968    29360    15728        0    76424')\n"
                "    print('           TOTAL PSS:    56968')\n",
                encoding="utf-8",
            )
            for tool in (sdkmanager, avdmanager, emulator, adb):
                os.chmod(tool, stat.S_IRWXU)

            env = {
                **os.environ,
                "ANDROID_HOME": str(sdk_root),
                "ANDROID_SDK_ROOT": str(sdk_root),
                "ANDROID_USER_HOME": str(root / "dot-android"),
                "ANDROID_AVD_HOME": str(avd_home),
                "ANDROID_PERF_RUNS": "1",
                "ANDROID_PERF_SETTLE_S": "0",
                "ANDROID_COLOREDBOX_FLOOR_MS": "450",
                "ANDROID_PERF_JSON_OUT": str(json_out),
                "ANDROID_PERF_SUMMARY_OUT": str(summary_out),
            }
            proc = subprocess.run(
                ["bash", str(script), str(apk_path)],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("idle_pss_breakdown: Native Heap=14000KB (13.7MiB)", proc.stdout)
            self.assertIn(".dex/.oat mmap=4000KB (3.9MiB)", proc.stdout)
            self.assertIn("Graphics/EGL/GL=7000KB (6.8MiB)", proc.stdout)

            data = json.loads(json_out.read_text(encoding="utf-8"))
            bd = data["idle_pss_breakdown_median_kb"]
            self.assertEqual(bd["native_heap_kb"], 14000)
            self.assertEqual(bd["dalvik_heap_kb"], 3200)
            self.assertEqual(bd["so_mmap_kb"], 24000)
            self.assertEqual(bd["dex_oat_mmap_kb"], 4000)
            self.assertEqual(bd["graphics_egl_gl_kb"], 7000)
            self.assertEqual(bd["stack_kb"], 512)
            self.assertEqual(bd["ashmem_kb"], 256)
            self.assertEqual(bd["unknown_kb"], 4000)
            self.assertEqual(bd["total_pss_kb"], 56968)
            self.assertEqual(len(data["idle_pss_breakdown_runs_kb"]), 1)

            summary_text = summary_out.read_text(encoding="utf-8")
            self.assertIn("#### Idle PSS Breakdown (Median)", summary_text)
            self.assertIn("| `Native Heap` | `14000` | `13.7` |", summary_text)
            self.assertIn("| `.dex/.oat mmap` | `4000` | `3.9` |", summary_text)
            self.assertIn("| `Total PSS` | `56968` | `55.6` |", summary_text)

    def test_android_proguard_rules_preserve_jni_and_flutter_entrypoints(self) -> None:
        rules = (
            REPO_ROOT / "apps/bistre_app/android/app/proguard-rules.pro"
        ).read_text(encoding="utf-8")
        self.assertNotIn("\u2014", rules)
        required_snippets = [
            "-keep class dev.bistre.bistre_app.AndroidHttpBridge { *; }",
            "-keep class dev.bistre.bistre_app.AndroidHttpResponseHandle { *; }",
            "-keep class dev.bistre.bistre_app.AndroidTlsSocketHandle { *; }",
            "-keepclassmembers class dev.bistre.bistre_app.BistreAgentService",
            "private static native boolean nativeFlushWalCheckpoint(long);",
            "private static native int nativeCancelActiveRuns(long);",
            "-keep class dev.bistre.bistre_app.SafWorkspaceMirror",
            "private static native boolean nativeIsForbiddenSecretPath(java.lang.String);",
            "-keep class io.flutter.embedding.engine.FlutterJNI { *; }",
            "-keep class io.flutter.embedding.engine.FlutterOverlaySurface { *; }",
            "-keep class io.flutter.embedding.engine.mutatorsstack.FlutterMutatorsStack { *; }",
            "-keep class io.flutter.embedding.engine.renderer.SurfaceTextureWrapper { *; }",
            "-keep class io.flutter.view.FlutterCallbackInformation { *; }",
            "-keep class io.flutter.view.TextureRegistry$ImageConsumer { *; }",
            "-keep class io.flutter.plugins.GeneratedPluginRegistrant",
        ]
        for snippet in required_snippets:
            self.assertIn(snippet, rules, f"Missing required ProGuard rule: {snippet}")
        self.assertNotIn("org.rustls.platformverifier", rules)


if __name__ == "__main__":
    unittest.main()
