#!/usr/bin/env bash
# Boot a headless x86_64 Android emulator on Linux CI, install the built x86_64 release APK,
# and measure cold start TotalTime and 10s idle TOTAL PSS directly via adb.
# Usage: run-android-emulator-perf.sh [--prepare-only | --boot-only | --build-floor-apk <out> | <apk-path>]
set -euo pipefail

mode="measure"
arg="${1:-}"
case "$arg" in
  --prepare-only) mode="prepare" ;;
  --boot-only) mode="boot" ;;
  --build-floor-apk) mode="build-floor"; floor_out="${2:?floor APK output path required}" ;;
  "") echo "Usage: $0 [--prepare-only | --boot-only | --build-floor-apk <out> | <apk-path>]" >&2; exit 2 ;;
  *) apk="$arg"; [ -f "$apk" ] || { echo "ERROR: APK not found: $apk" >&2; exit 1; } ;;
esac

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ "$mode" = "build-floor" ]; then
  : "${ANDROID_COMPILE_SDK:?}" "${ANDROID_NDK_VERSION:?}"
  floor_dir="$(dirname "$floor_out")/coloredbox-floor"
  rm -rf "$floor_dir"
  flutter create --no-pub --platforms=android --org dev.bistre --project-name coloredbox_floor "$floor_dir"
  printf '%s\n' \
    'name: coloredbox_floor' \
    'description: Bare ColoredBox floor probe for Android emulator perf calibration.' \
    'publish_to: none' 'version: 1.0.0+1' 'environment:' '  sdk: ">=3.0.0 <4.0.0"' \
    'dependencies:' '  flutter:' '    sdk: flutter' > "${floor_dir}/pubspec.yaml"
  printf '%s\n' \
    "import 'package:flutter/widgets.dart';" '' \
    'void main() => runApp(const ColoredBox(color: Color(0xFFFAF6EE)));' > "${floor_dir}/lib/main.dart"
  cp -f apps/bistre_app/android/gradle/wrapper/gradle-wrapper.properties "${floor_dir}/android/gradle/wrapper/gradle-wrapper.properties"
  sed -i \
    -e "s/compileSdk = flutter.compileSdkVersion/compileSdk = ${ANDROID_COMPILE_SDK}/" \
    -e "s/ndkVersion = flutter.ndkVersion/ndkVersion = \"${ANDROID_NDK_VERSION}\"/" \
    -e "s/minSdk = flutter.minSdkVersion/minSdk = 29/" \
    -e "s/targetSdk = flutter.targetSdkVersion/targetSdk = ${ANDROID_COMPILE_SDK}/" \
    "${floor_dir}/android/app/build.gradle.kts"
  (
    cd "$floor_dir"
    flutter pub get --offline || bash "${script_dir}/with-download-retry.sh" flutter pub get
    bash "${script_dir}/with-download-retry.sh" flutter build apk --release --target-platform android-x64
  )
  cp -f "${floor_dir}/build/app/outputs/flutter-apk/app-release.apk" "$floor_out"
  exit 0
fi

sdk_root="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-/usr/local/lib/android/sdk}}"
sdkmanager_bin="${sdk_root}/cmdline-tools/latest/bin/sdkmanager"
avdmanager_bin="${sdk_root}/cmdline-tools/latest/bin/avdmanager"
emulator_bin="${sdk_root}/emulator/emulator"
adb_bin="${sdk_root}/platform-tools/adb"

api_level="${ANDROID_EMU_API_LEVEL:-35}"
img_tag="${ANDROID_EMU_TAG:-default}"
emu_arch="${ANDROID_EMU_ARCH:-x86_64}"
boot_timeout_s="${ANDROID_EMU_BOOT_TIMEOUT_S:-240}"
sys_image="system-images;android-${api_level};${img_tag};${emu_arch}"
avd_name="bistre_ci_perf"
use_running_emu="${ANDROID_EMU_USE_RUNNING:-0}"
emu_state_file="${ANDROID_EMU_STATE_FILE:-}"
emu_log_override="${ANDROID_EMU_LOG_FILE:-}"

if [ "$use_running_emu" != "1" ]; then
  packages=()
  [ -x "$adb_bin" ] || packages+=("platform-tools")
  [ -x "$emulator_bin" ] || packages+=("emulator")
  [ -d "${sdk_root}/system-images/android-${api_level}/${img_tag}/${emu_arch}" ] || packages+=("$sys_image")
  if [ "${#packages[@]}" -gt 0 ]; then
    sudo mkdir -p "${sdk_root}/system-images" "${sdk_root}/emulator" "${sdk_root}/platform-tools" "${sdk_root}/licenses"
    sudo chown -R "$(id -u):$(id -g)" "$sdk_root"
    set +o pipefail
    yes | "$sdkmanager_bin" --sdk_root="$sdk_root" --licenses >/dev/null
    set -o pipefail
    bash "${script_dir}/with-download-retry.sh" "$sdkmanager_bin" --sdk_root="$sdk_root" --install "${packages[@]}"
  fi
  test -x "$adb_bin" && test -x "$emulator_bin" && test -x "$avdmanager_bin"
else
  test -x "$adb_bin"
fi

kvm_status="unavailable"
accel_args=(-accel off)
if [ -e /dev/kvm ]; then
  sudo chmod a+rw /dev/kvm || true
  if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    kvm_status="enabled"
    accel_args=(-accel on)
  fi
fi

export PATH="${sdk_root}/platform-tools:${sdk_root}/emulator:${PATH}"
export ANDROID_USER_HOME="${ANDROID_USER_HOME:-${HOME}/.android}"
export ANDROID_AVD_HOME="${ANDROID_AVD_HOME:-${ANDROID_USER_HOME}/avd}"
mkdir -p "$ANDROID_AVD_HOME"

host_cpus="$(nproc 2>/dev/null || echo 2)"
default_cores=$(( host_cpus > 4 ? 4 : (host_cpus < 2 ? 2 : host_cpus) ))
emu_cores="${ANDROID_EMU_CORES:-$default_cores}"
echo "Android emulator perf environment: api=${api_level} tag=${img_tag} arch=${emu_arch} kvm=${kvm_status} cores=${emu_cores}"

avd_log="$(mktemp)"
emu_log_owned=true
if [ -n "$emu_log_override" ]; then
  emu_log="$emu_log_override"; emu_log_owned=false
else
  emu_log="$(mktemp)"
fi
phase_dir="$(mktemp -d)"
emu_pid=""
boot_ready_epoch=""
coloredbox_preinstalled=0
boot_only_ready=false

cleanup() {
  if [ "$mode" != "prepare" ] && [ "$boot_only_ready" != true ]; then
    if [ -n "$emu_pid" ] || [ "$use_running_emu" = "1" ]; then
      "$adb_bin" emu kill >/dev/null 2>&1 || true
    fi
    if [ -n "$emu_pid" ] && kill -0 "$emu_pid" 2>/dev/null; then
      kill "$emu_pid" 2>/dev/null || true
      wait "$emu_pid" 2>/dev/null || true
    fi
  fi
  rm -rf "$phase_dir"
  rm -f "$avd_log"
  if [ "$emu_log_owned" = true ] && [ "$boot_only_ready" != true ]; then
    rm -f "$emu_log"
  fi
}
trap cleanup EXIT

if [ "$use_running_emu" != "1" ]; then
  if [ ! -f "${ANDROID_AVD_HOME}/${avd_name}.ini" ] || [ "${ANDROID_EMU_RECREATE_AVD:-0}" = "1" ]; then
    set +o pipefail
    if ! echo "no" | "$avdmanager_bin" create avd --force -n "$avd_name" -k "$sys_image" --device "pixel_6" >"$avd_log" 2>&1; then
      if ! echo "no" | "$avdmanager_bin" create avd --force -n "$avd_name" -k "$sys_image" >"$avd_log" 2>&1; then
        set -o pipefail
        echo "ERROR: avdmanager failed to create AVD '${avd_name}'." >&2
        cat "$avd_log" >&2 || true
        exit 1
      fi
    fi
    set -o pipefail
  fi
  test -f "${ANDROID_AVD_HOME}/${avd_name}.ini" || { echo "ERROR: Missing AVD config '${ANDROID_AVD_HOME}/${avd_name}.ini'." >&2; exit 1; }
fi

if [ "$mode" = "prepare" ]; then
  echo "Prepared Android emulator image and AVD '${avd_name}' (${sys_image})."
  exit 0
fi

boot_emulator() {
  "$adb_bin" start-server >/dev/null
  "$emulator_bin" -avd "$avd_name" -no-window -no-audio -no-boot-anim -no-snapshot \
    -gpu swiftshader_indirect "${accel_args[@]}" -memory 2048 -cores "$emu_cores" \
    -camera-back none -camera-front none -no-metrics </dev/null >"$emu_log" 2>&1 &
  emu_pid=$!
  local elapsed=0 booted=false sys_boot="" dev_boot=""
  while [ "$elapsed" -lt "$boot_timeout_s" ]; do
    if ! kill -0 "$emu_pid" 2>/dev/null; then
      echo "ERROR: Android emulator exited unexpectedly before completing boot." >&2
      tail -n 60 "$emu_log" >&2 || true
      exit 1
    fi
    sys_boot="$("$adb_bin" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r\n' || true)"
    dev_boot="$("$adb_bin" shell getprop dev.bootcomplete 2>/dev/null | tr -d '\r\n' || true)"
    if [ "$sys_boot" = "1" ] && [ "$dev_boot" = "1" ]; then
      booted=true; break
    fi
    sleep 1
    elapsed=$((elapsed + 1))
  done
  if [ "$booted" != true ]; then
    echo "ERROR: Android emulator did not finish booting within ${boot_timeout_s}s." >&2
    tail -n 60 "$emu_log" >&2 || true
    exit 1
  fi
  "$adb_bin" shell wm dismiss-keyguard >/dev/null 2>&1 || true
  "$adb_bin" shell settings put global window_animation_scale 0 >/dev/null 2>&1 || true
  "$adb_bin" shell settings put global transition_animation_scale 0 >/dev/null 2>&1 || true
  "$adb_bin" shell settings put global animator_duration_scale 0 >/dev/null 2>&1 || true
  boot_ready_epoch="$(date +%s)"
}

if [ "$mode" = "boot" ]; then
  boot_emulator
  floor_apk_pre="${ANDROID_COLOREDBOX_FLOOR_APK:-}"
  floor_comp_pre="${ANDROID_COLOREDBOX_FLOOR_COMPONENT:-dev.bistre.coloredbox_floor/dev.bistre.coloredbox_floor.MainActivity}"
  if [ -n "$floor_apk_pre" ] && [ -s "$floor_apk_pre" ] && [[ "$floor_comp_pre" == */* ]]; then
    floor_pkg_pre="${floor_comp_pre%%/*}"
    "$adb_bin" install -r -g "$floor_apk_pre"
    "$adb_bin" shell cmd package compile -m speed-profile -f "$floor_pkg_pre" >/dev/null 2>&1 || true
    "$adb_bin" shell am force-stop "$floor_pkg_pre" || true
    coloredbox_preinstalled=1
  fi
  if [ -n "$emu_state_file" ]; then
    mkdir -p "$(dirname "$emu_state_file")"
    printf 'emu_pid=%s\nboot_ready_epoch=%s\nemu_log=%s\ncoloredbox_preinstalled=%s\n' \
      "$emu_pid" "$boot_ready_epoch" "$emu_log" "$coloredbox_preinstalled" > "$emu_state_file"
  fi
  boot_only_ready=true
  echo "Booted Android emulator '${avd_name}' (pid=${emu_pid}, coloredbox_preinstalled=${coloredbox_preinstalled})."
  exit 0
fi

perf_runs="${ANDROID_PERF_RUNS:-5}"
settle_secs="${ANDROID_PERF_SETTLE_S:-10}"
boot_settle_secs="${ANDROID_PERF_BOOT_SETTLE_S:-$(( settle_secs > 5 ? 5 : settle_secs ))}"
cold_start_budget_ms="${ANDROID_COLD_START_BUDGET_MS:-650}"
coloredbox_floor_ms_env="${ANDROID_COLOREDBOX_FLOOR_MS:-}"
coloredbox_floor_apk="${ANDROID_COLOREDBOX_FLOOR_APK:-}"
coloredbox_floor_component="${ANDROID_COLOREDBOX_FLOOR_COMPONENT:-dev.bistre.coloredbox_floor/dev.bistre.coloredbox_floor.MainActivity}"
coloredbox_floor_runs="${ANDROID_COLOREDBOX_FLOOR_RUNS:-$perf_runs}"
coloredbox_delta_hard_fail_ms="${ANDROID_COLOREDBOX_DELTA_HARD_FAIL_MS:-150}"
idle_pss_budget_mib="${ANDROID_IDLE_PSS_BUDGET_MIB:-65}"
idle_pss_hard_fail_mib="${ANDROID_IDLE_PSS_HARD_FAIL_MIB:-80}"

[[ "$perf_runs" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: ANDROID_PERF_RUNS must be a positive integer" >&2; exit 2; }
[[ "$coloredbox_floor_runs" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: ANDROID_COLOREDBOX_FLOOR_RUNS must be a positive integer" >&2; exit 2; }
[[ "$coloredbox_delta_hard_fail_ms" =~ ^[0-9]+$ ]] || { echo "ERROR: ANDROID_COLOREDBOX_DELTA_HARD_FAIL_MS must be a non-negative integer" >&2; exit 2; }
if [ -n "$coloredbox_floor_ms_env" ]; then
  [[ "$coloredbox_floor_ms_env" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: ANDROID_COLOREDBOX_FLOOR_MS must be a positive integer" >&2; exit 2; }
elif [ -n "$coloredbox_floor_apk" ]; then
  [ -f "$coloredbox_floor_apk" ] || { echo "ERROR: ANDROID_COLOREDBOX_FLOOR_APK does not exist: '${coloredbox_floor_apk}'" >&2; exit 2; }
  [[ "$coloredbox_floor_component" == */* ]] || { echo "ERROR: ANDROID_COLOREDBOX_FLOOR_COMPONENT must be '<pkg>/<activity>'" >&2; exit 2; }
else
  echo "ERROR: ColoredBox floor calibration required: set ANDROID_COLOREDBOX_FLOOR_APK or ANDROID_COLOREDBOX_FLOOR_MS." >&2
  exit 2
fi

if [ "$use_running_emu" = "1" ]; then
  if [ -n "$emu_state_file" ] && [ -f "$emu_state_file" ]; then
    while IFS='=' read -r k v; do
      case "$k" in
        emu_pid) emu_pid="$v" ;;
        boot_ready_epoch) boot_ready_epoch="$v" ;;
        emu_log)
          if [ -n "$v" ]; then
            [ "$emu_log_owned" = true ] && [ "$emu_log" != "$v" ] && rm -f "$emu_log"
            emu_log="$v"; emu_log_owned=false
          fi ;;
        coloredbox_preinstalled) coloredbox_preinstalled="$v" ;;
      esac
    done < "$emu_state_file"
  fi
  if [ -n "$emu_pid" ] && ! kill -0 "$emu_pid" 2>/dev/null; then
    echo "ERROR: Pre-booted Android emulator (pid=${emu_pid}) exited before measurement started." >&2
    tail -n 60 "$emu_log" >&2 || true
    exit 1
  fi
  sys_boot="$("$adb_bin" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r\n' || true)"
  dev_boot="$("$adb_bin" shell getprop dev.bootcomplete 2>/dev/null | tr -d '\r\n' || true)"
  if [ "$sys_boot" != "1" ] || [ "$dev_boot" != "1" ]; then
    echo "ERROR: Pre-booted Android emulator is not ready." >&2
    exit 1
  fi
else
  boot_emulator
fi

if command -v unzip >/dev/null 2>&1; then
  if ! apk_entries="$(unzip -l "$apk")" || [[ "$apk_entries" != *'assets/dexopt/baseline.prof'* ]]; then
    echo "ERROR: APK '${apk}' is missing assets/dexopt/baseline.prof" >&2
    exit 1
  fi
fi

"$adb_bin" install -r -g "$apk"
"$adb_bin" shell am broadcast -a androidx.profileinstaller.action.INSTALL_PROFILE dev.bistre.app/androidx.profileinstaller.ProfileInstallReceiver || true
"$adb_bin" shell cmd package compile -m speed-profile -f dev.bistre.app
"$adb_bin" shell dumpsys package dexopt | grep -A 3 'dev.bistre.app' || true
"$adb_bin" shell am force-stop dev.bistre.app || true

if [ "$boot_settle_secs" -gt 0 ]; then
  rem="$boot_settle_secs"
  if [[ "$boot_ready_epoch" =~ ^[0-9]+$ ]] && [ "$boot_ready_epoch" -gt 0 ]; then
    elapsed=$(( $(date +%s) - boot_ready_epoch ))
    rem=$(( elapsed >= boot_settle_secs ? 0 : (elapsed > 0 ? boot_settle_secs - elapsed : boot_settle_secs) ))
  fi
  [ "$rem" -gt 0 ] && sleep "$rem"
fi

coloredbox_floor_samples=()
coloredbox_pss_kb_samples=()
if [ -z "$coloredbox_floor_ms_env" ]; then
  floor_pkg="${coloredbox_floor_component%%/*}"
  if [ "$coloredbox_preinstalled" != "1" ]; then
    "$adb_bin" install -r -g "$coloredbox_floor_apk"
    "$adb_bin" shell cmd package compile -m speed-profile -f "$floor_pkg" >/dev/null 2>&1 || true
  fi
  for ((run = 1; run <= coloredbox_floor_runs; run++)); do
    [ "$run" -eq 1 ] && "$adb_bin" shell pm clear "$floor_pkg" >/dev/null 2>&1 || true
    "$adb_bin" shell am force-stop "$floor_pkg" || true
    floor_rc=0
    floor_out="$("$adb_bin" shell am start -W -S -n "$coloredbox_floor_component" 2>&1)" || floor_rc=$?
    echo "[coloredbox floor ${run}/${coloredbox_floor_runs}] ${floor_out}"
    floor_ms="$(printf '%s\n' "$floor_out" | sed -nE 's/^TotalTime:[[:space:]]*([0-9]+).*/\1/p' | head -n 1)"
    if [ "$floor_rc" -ne 0 ] || [ -z "$floor_ms" ] || [ "$floor_ms" -le 0 ]; then
      echo "ERROR: ColoredBox floor launch ${run}/${coloredbox_floor_runs} failed" >&2
      "$adb_bin" logcat -b crash -d -t 80 >&2 || true
      exit 1
    fi
    coloredbox_floor_samples+=("$floor_ms")
    sleep "$settle_secs"
    cb_mem="$("$adb_bin" shell dumpsys meminfo "$floor_pkg" 2>&1 || true)"
    printf '%s\n' "$cb_mem" > "${phase_dir}/coloredbox_meminfo_${run}.txt"
    cb_pss="$(printf '%s\n' "$cb_mem" | awk '/TOTAL PSS:/ {print $3; exit} /TOTAL[[:space:]]+[0-9]+/ {print $2; exit}')"
    [[ "$cb_pss" =~ ^[1-9][0-9]*$ ]] && coloredbox_pss_kb_samples+=("$cb_pss")
  done
  "$adb_bin" shell am force-stop "$floor_pkg" || true
  "$adb_bin" uninstall "$floor_pkg" >/dev/null 2>&1 || true
fi

cold_start_samples=()
pss_kb_samples=()
diag_log_traces=()
for ((run = 1; run <= perf_runs; run++)); do
  [ "$run" -eq 1 ] && "$adb_bin" shell pm clear dev.bistre.app >/dev/null 2>&1 || true
  "$adb_bin" shell am force-stop dev.bistre.app || true
  "$adb_bin" logcat -c >/dev/null 2>&1 || true
  launch_rc=0
  launch_out="$("$adb_bin" shell am start -W -S -n dev.bistre.app/dev.bistre.bistre_app.MainActivity 2>&1)" || launch_rc=$?
  echo "[run ${run}/${perf_runs}] ${launch_out}"
  total_ms="$(printf '%s\n' "$launch_out" | sed -nE 's/^TotalTime:[[:space:]]*([0-9]+).*/\1/p' | head -n 1)"
  if [ "$launch_rc" -ne 0 ] || [ -z "$total_ms" ]; then
    echo "ERROR: Android launch ${run}/${perf_runs} failed" >&2
    "$adb_bin" logcat -b crash -d -t 80 >&2 || true
    "$adb_bin" logcat -d -t 120 >&2 || true
    exit 1
  fi
  cold_start_samples+=("$total_ms")
  raw_logcat="$("$adb_bin" logcat -d 2>/dev/null || true)"
  perf_trace="$(printf '%s\n' "$raw_logcat" | grep -E '\[BISTRE_PERF\]|Displayed dev\.bistre\.app/' | tail -n 20 || true)"
  sleep "$settle_secs"
  if [ "$settle_secs" -gt 0 ] && [[ "$perf_trace" != *'phase=ffi_dlopen'* ]]; then
    settled="$("$adb_bin" logcat -d 2>/dev/null || true)"
    [ -n "$settled" ] && raw_logcat="$settled"
    settled_trace="$(printf '%s\n' "$raw_logcat" | grep -E '\[BISTRE_PERF\]|Displayed dev\.bistre\.app/' | tail -n 20 || true)"
    [ -n "$settled_trace" ] && perf_trace="$settled_trace"
  fi
  printf '%s\n' "$perf_trace" > "${phase_dir}/run_${run}.log"
  if [ "$run" -eq 1 ] || [ "$run" -eq 2 ]; then
    printf '%s\n' "$raw_logcat" | grep -iE 'impeller|shader' | head -n 200 > "${phase_dir}/impeller_run_${run}.log" || true
  fi
  [ -n "$perf_trace" ] && printf '[run %s/%s] trace:\n%s\n' "$run" "$perf_runs" "$perf_trace"
  diag_log_traces+=("$(printf '%s\n' "$raw_logcat" | grep -E 'flutter|Impeller|Vulkan|EGL|SurfaceControl|Bistre|Displayed|BISTRE_PERF' | tail -n 60 || true)")

  mem_out="$("$adb_bin" shell dumpsys meminfo dev.bistre.app 2>&1 || true)"
  printf '%s\n' "$mem_out" > "${phase_dir}/meminfo_run_${run}.txt"
  pss_kb="$(printf '%s\n' "$mem_out" | awk '/TOTAL PSS:/ {print $3; exit} /TOTAL[[:space:]]+[0-9]+/ {print $2; exit}')"
  if ! [[ "$pss_kb" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: Android run ${run}/${perf_runs} did not report valid TOTAL PSS" >&2
    printf '%s\n' "$mem_out" | tail -n 40 >&2 || true
    "$adb_bin" logcat -b crash -d -t 80 >&2 || true
    "$adb_bin" logcat -d -t 120 >&2 || true
    exit 1
  fi
  pss_kb_samples+=("$pss_kb")
done

py_rc=0
COLD_START_SAMPLES="${cold_start_samples[*]}" \
COLOREDBOX_FLOOR_SAMPLES="${coloredbox_floor_samples[*]}" \
COLOREDBOX_PSS_KB_SAMPLES="${coloredbox_pss_kb_samples[*]}" \
PSS_KB_SAMPLES="${pss_kb_samples[*]}" \
PERF_RUNS="$perf_runs" \
COLD_START_BUDGET_MS="$cold_start_budget_ms" \
COLOREDBOX_FLOOR_MS_ENV="$coloredbox_floor_ms_env" \
COLOREDBOX_DELTA_HARD_FAIL_MS="$coloredbox_delta_hard_fail_ms" \
IDLE_PSS_BUDGET_MIB="$idle_pss_budget_mib" \
IDLE_PSS_HARD_FAIL_MIB="$idle_pss_hard_fail_mib" \
PHASE_DIR="$phase_dir" \
JSON_OUT="${ANDROID_PERF_JSON_OUT:-}" \
SUMMARY_OUT="${ANDROID_PERF_SUMMARY_OUT:-}" \
python3 "${script_dir}/android_perf_report.py" || py_rc=$?

if [ "$py_rc" -ne 0 ]; then
  echo "Diagnostic Android logcat (flutter|Impeller|Vulkan|EGL|SurfaceControl|Bistre|Displayed|BISTRE_PERF):" >&2
  for ((idx = 0; idx < ${#diag_log_traces[@]}; idx++)); do
    [ -n "${diag_log_traces[$idx]}" ] && printf '[run %s/%s] diagnostic logcat:\n%s\n' "$((idx + 1))" "$perf_runs" "${diag_log_traces[$idx]}" >&2
  done
  exit "$py_rc"
fi
