#!/usr/bin/env bash
# Boot a headless x86_64 Android emulator on Linux CI, install the built x86_64 release APK,
# and measure cold start TotalTime and 10s idle TOTAL PSS directly via adb.
# Usage: run-android-emulator-perf.sh [--prepare-only | --boot-only | <apk-path>]
set -euo pipefail

prepare_only=false
boot_only=false
apk=""
if [ "${1:-}" = "--prepare-only" ]; then
  prepare_only=true
elif [ "${1:-}" = "--boot-only" ]; then
  boot_only=true
else
  apk="${1:?APK path required}"
  test -f "$apk"
fi

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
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
  if [ ! -x "$adb_bin" ]; then
    packages+=("platform-tools")
  fi
  if [ ! -x "$emulator_bin" ]; then
    packages+=("emulator")
  fi
  if [ ! -d "${sdk_root}/system-images/android-${api_level}/${img_tag}/${emu_arch}" ]; then
    packages+=("$sys_image")
  fi

  if [ "${#packages[@]}" -gt 0 ]; then
    sudo mkdir -p "${sdk_root}/system-images" "${sdk_root}/emulator" "${sdk_root}/platform-tools" "${sdk_root}/licenses"
    sudo chown -R "$(id -u):$(id -g)" "$sdk_root"
    set +o pipefail
    yes | "$sdkmanager_bin" --sdk_root="$sdk_root" --licenses >/dev/null
    set -o pipefail
    bash "${script_dir}/with-download-retry.sh" "$sdkmanager_bin" --sdk_root="$sdk_root" --install "${packages[@]}"
  fi

  test -x "$adb_bin"
  test -x "$emulator_bin"
  test -x "$avdmanager_bin"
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
default_emu_cores="$host_cpus"
if [ "$default_emu_cores" -gt 4 ]; then
  default_emu_cores=4
elif [ "$default_emu_cores" -lt 2 ]; then
  default_emu_cores=2
fi
emu_cores="${ANDROID_EMU_CORES:-$default_emu_cores}"

echo "Android emulator perf environment: api=${api_level} tag=${img_tag} arch=${emu_arch} kvm=${kvm_status} cores=${emu_cores}"

avd_log="$(mktemp)"
emu_log_owned=true
if [ -n "$emu_log_override" ]; then
  emu_log="$emu_log_override"
  emu_log_owned=false
else
  emu_log="$(mktemp)"
fi
phase_dir="$(mktemp -d)"
emu_pid=""
boot_ready_epoch=""
coloredbox_preinstalled=0
boot_only_ready=false
cleanup() {
  if [ "$prepare_only" != true ] && [ "$boot_only_ready" != true ]; then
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
        echo "ERROR: avdmanager failed to create AVD '${avd_name}' in '${ANDROID_AVD_HOME}'." >&2
        cat "$avd_log" >&2 || true
        exit 1
      fi
    fi
    set -o pipefail
  fi

  if ! test -f "${ANDROID_AVD_HOME}/${avd_name}.ini"; then
    echo "ERROR: Expected AVD config '${ANDROID_AVD_HOME}/${avd_name}.ini' was not created." >&2
    echo "ANDROID_USER_HOME=${ANDROID_USER_HOME} ANDROID_AVD_HOME=${ANDROID_AVD_HOME}" >&2
    ls -la "$ANDROID_AVD_HOME" >&2 || true
    cat "$avd_log" >&2 || true
    exit 1
  fi
fi

if [ "$prepare_only" = true ]; then
  echo "Prepared Android emulator image and AVD '${avd_name}' (${sys_image})."
  exit 0
fi

boot_and_configure_emulator() {
  "$adb_bin" start-server >/dev/null
  "$emulator_bin" \
    -avd "$avd_name" \
    -no-window \
    -no-audio \
    -no-boot-anim \
    -no-snapshot \
    -gpu swiftshader_indirect \
    "${accel_args[@]}" \
    -memory 2048 \
    -cores "$emu_cores" \
    -camera-back none \
    -camera-front none \
    -no-metrics </dev/null >"$emu_log" 2>&1 &
  emu_pid=$!

  local elapsed=0 booted=false sys_boot="" dev_boot=""
  while [ "$elapsed" -lt "$boot_timeout_s" ]; do
    if ! kill -0 "$emu_pid" 2>/dev/null; then
      echo "ERROR: Android emulator exited unexpectedly before completing boot." >&2
      tail -n 60 "$emu_log" >&2 || true
      exit 1
    fi
    sys_boot="$("$adb_bin" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r\n' || true)"
    if [ "$sys_boot" = "1" ]; then
      dev_boot="$("$adb_bin" shell getprop dev.bootcomplete 2>/dev/null | tr -d '\r\n' || true)"
      if [ "$dev_boot" = "1" ]; then
        booted=true
        break
      fi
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

if [ "$boot_only" = true ]; then
  boot_and_configure_emulator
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
    {
      printf 'emu_pid=%s\n' "$emu_pid"
      printf 'boot_ready_epoch=%s\n' "$boot_ready_epoch"
      printf 'emu_log=%s\n' "$emu_log"
      printf 'coloredbox_preinstalled=%s\n' "$coloredbox_preinstalled"
    } > "$emu_state_file"
  fi
  boot_only_ready=true
  echo "Booted Android emulator '${avd_name}' (pid=${emu_pid}, coloredbox_preinstalled=${coloredbox_preinstalled})."
  exit 0
fi

perf_runs="${ANDROID_PERF_RUNS:-5}"
settle_secs="${ANDROID_PERF_SETTLE_S:-10}"
default_boot_settle=$(( settle_secs > 5 ? 5 : settle_secs ))
boot_settle_secs="${ANDROID_PERF_BOOT_SETTLE_S:-$default_boot_settle}"
cold_start_budget_ms="${ANDROID_COLD_START_BUDGET_MS:-650}"
coloredbox_floor_ms_env="${ANDROID_COLOREDBOX_FLOOR_MS:-}"
coloredbox_floor_apk="${ANDROID_COLOREDBOX_FLOOR_APK:-}"
coloredbox_floor_component="${ANDROID_COLOREDBOX_FLOOR_COMPONENT:-dev.bistre.coloredbox_floor/dev.bistre.coloredbox_floor.MainActivity}"
coloredbox_floor_runs="${ANDROID_COLOREDBOX_FLOOR_RUNS:-$perf_runs}"
coloredbox_delta_hard_fail_ms="${ANDROID_COLOREDBOX_DELTA_HARD_FAIL_MS:-150}"
idle_pss_budget_mib="${ANDROID_IDLE_PSS_BUDGET_MIB:-65}"
idle_pss_hard_fail_mib="${ANDROID_IDLE_PSS_HARD_FAIL_MIB:-80}"
perf_mode="${ANDROID_PERF_MODE:-strict}"
ratchet_pct="${ANDROID_PERF_RATCHET_PCT:-5}"
ratchet_min_threshold_ms="${ANDROID_PERF_RATCHET_MIN_THRESHOLD_MS:-75}"
main_best_delta_ms_env="${ANDROID_MAIN_BEST_DELTA_MS:-}"
baseline_file="${ANDROID_PERF_BASELINE_FILE:-}"
update_baseline_file="${ANDROID_PERF_UPDATE_BASELINE_FILE:-}"
fallback_main_best_delta_ms="${ANDROID_PERF_FALLBACK_MAIN_BEST_DELTA_MS:-$coloredbox_delta_hard_fail_ms}"
json_out="${ANDROID_PERF_JSON_OUT:-}"
summary_out="${ANDROID_PERF_SUMMARY_OUT:-}"

if ! [[ "$perf_runs" =~ ^[0-9]+$ ]] || [ "$perf_runs" -lt 1 ]; then
  echo "ERROR: ANDROID_PERF_RUNS must be a positive integer (got '${perf_runs}')" >&2
  exit 2
fi
if ! [[ "$coloredbox_floor_runs" =~ ^[0-9]+$ ]] || [ "$coloredbox_floor_runs" -lt 1 ]; then
  echo "ERROR: ANDROID_COLOREDBOX_FLOOR_RUNS must be a positive integer (got '${coloredbox_floor_runs}')" >&2
  exit 2
fi
if [ "$perf_mode" != "strict" ] && [ "$perf_mode" != "pr_ratchet" ]; then
  echo "ERROR: ANDROID_PERF_MODE must be 'strict' or 'pr_ratchet' (got '${perf_mode}')" >&2
  exit 2
fi
if ! [[ "$ratchet_pct" =~ ^[0-9]+$ ]]; then
  echo "ERROR: ANDROID_PERF_RATCHET_PCT must be a non-negative integer (got '${ratchet_pct}')" >&2
  exit 2
fi
if ! [[ "$ratchet_min_threshold_ms" =~ ^[0-9]+$ ]]; then
  echo "ERROR: ANDROID_PERF_RATCHET_MIN_THRESHOLD_MS must be a non-negative integer (got '${ratchet_min_threshold_ms}')" >&2
  exit 2
fi
if ! [[ "$coloredbox_delta_hard_fail_ms" =~ ^[0-9]+$ ]]; then
  echo "ERROR: ANDROID_COLOREDBOX_DELTA_HARD_FAIL_MS must be a non-negative integer (got '${coloredbox_delta_hard_fail_ms}')" >&2
  exit 2
fi
if [ -n "$coloredbox_floor_ms_env" ]; then
  if ! [[ "$coloredbox_floor_ms_env" =~ ^[0-9]+$ ]] || [ "$coloredbox_floor_ms_env" -le 0 ]; then
    echo "ERROR: ANDROID_COLOREDBOX_FLOOR_MS must be a positive integer (got '${coloredbox_floor_ms_env}')" >&2
    exit 2
  fi
elif [ -n "$coloredbox_floor_apk" ]; then
  if [ ! -f "$coloredbox_floor_apk" ]; then
    echo "ERROR: ANDROID_COLOREDBOX_FLOOR_APK does not exist: '${coloredbox_floor_apk}'" >&2
    exit 2
  fi
  if [[ "$coloredbox_floor_component" != */* ]]; then
    echo "ERROR: ANDROID_COLOREDBOX_FLOOR_COMPONENT must be '<package>/<activity>' (got '${coloredbox_floor_component}')" >&2
    exit 2
  fi
else
  echo "ERROR: ColoredBox floor calibration required: set ANDROID_COLOREDBOX_FLOOR_APK or ANDROID_COLOREDBOX_FLOOR_MS." >&2
  exit 2
fi

if [ "$use_running_emu" = "1" ]; then
  if [ -n "$emu_state_file" ] && [ -f "$emu_state_file" ]; then
    while IFS='=' read -r state_key state_val; do
      case "$state_key" in
        emu_pid) emu_pid="$state_val" ;;
        boot_ready_epoch) boot_ready_epoch="$state_val" ;;
        emu_log)
          if [ -n "$state_val" ]; then
            if [ "$emu_log_owned" = true ] && [ "$emu_log" != "$state_val" ]; then
              rm -f "$emu_log"
            fi
            emu_log="$state_val"
            emu_log_owned=false
          fi
          ;;
        coloredbox_preinstalled) coloredbox_preinstalled="$state_val" ;;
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
    echo "ERROR: Pre-booted Android emulator is not ready (sys.boot_completed='${sys_boot}', dev.bootcomplete='${dev_boot}')." >&2
    tail -n 60 "$emu_log" >&2 || true
    exit 1
  fi
else
  boot_and_configure_emulator
fi

if command -v unzip >/dev/null 2>&1; then
  if ! apk_entries="$(unzip -l "$apk")" || [[ "$apk_entries" != *'assets/dexopt/baseline.prof'* ]]; then
    echo "ERROR: APK '${apk}' is missing assets/dexopt/baseline.prof" >&2
    exit 1
  fi
fi

"$adb_bin" install -r -g "$apk"

# Install the APK's bundled Baseline Profile and run ART speed-profile AOT compilation,
# matching real user installs (Play Store cloud profile / bg-dexopt) instead of measuring
# uncompiled ART interpreter (`verify`) overhead on a fresh `adb install`.
"$adb_bin" shell am broadcast \
  -a androidx.profileinstaller.action.INSTALL_PROFILE \
  dev.bistre.app/androidx.profileinstaller.ProfileInstallReceiver || true
"$adb_bin" shell cmd package compile -m speed-profile -f dev.bistre.app
"$adb_bin" shell dumpsys package dexopt | grep -A 3 'dev.bistre.app' || true
"$adb_bin" shell am force-stop dev.bistre.app || true

if [ "$boot_settle_secs" -gt 0 ]; then
  remaining_boot_settle="$boot_settle_secs"
  if [[ "$boot_ready_epoch" =~ ^[0-9]+$ ]] && [ "$boot_ready_epoch" -gt 0 ]; then
    now_epoch="$(date +%s)"
    elapsed_since_boot=$((now_epoch - boot_ready_epoch))
    if [ "$elapsed_since_boot" -ge "$boot_settle_secs" ]; then
      remaining_boot_settle=0
    elif [ "$elapsed_since_boot" -gt 0 ]; then
      remaining_boot_settle=$((boot_settle_secs - elapsed_since_boot))
    fi
  fi
  if [ "$remaining_boot_settle" -gt 0 ]; then
    sleep "$remaining_boot_settle"
  fi
fi

coloredbox_floor_samples=()
coloredbox_pss_kb_samples=()
if [ -z "$coloredbox_floor_ms_env" ]; then
  floor_pkg="${coloredbox_floor_component%%/*}"
  if [ "$coloredbox_preinstalled" != "1" ]; then
    "$adb_bin" install -r -g "$coloredbox_floor_apk"
    "$adb_bin" shell cmd package compile -m speed-profile -f "$floor_pkg" >/dev/null 2>&1 || true
  fi
  "$adb_bin" shell am force-stop "$floor_pkg" || true
  for ((run = 1; run <= coloredbox_floor_runs; run++)); do
    if [ "$run" -eq 1 ]; then
      "$adb_bin" shell pm clear "$floor_pkg" >/dev/null 2>&1 || true
    fi
    "$adb_bin" shell am force-stop "$floor_pkg" || true
    floor_rc=0
    floor_out="$("$adb_bin" shell am start -W -S -n "$coloredbox_floor_component" 2>&1)" || floor_rc=$?
    echo "[coloredbox floor ${run}/${coloredbox_floor_runs}] ${floor_out}"
    floor_ms="$(printf '%s\n' "$floor_out" | sed -nE 's/^TotalTime:[[:space:]]*([0-9]+).*/\1/p' | head -n 1)"
    if [ "$floor_rc" -ne 0 ] || [ -z "$floor_ms" ] || [ "$floor_ms" -le 0 ]; then
      echo "ERROR: ColoredBox floor launch ${run}/${coloredbox_floor_runs} failed (exit=${floor_rc}, total_ms=${floor_ms:-missing})" >&2
      "$adb_bin" logcat -b crash -d -t 80 >&2 || true
      exit 1
    fi
    coloredbox_floor_samples+=("$floor_ms")
    sleep "$settle_secs"
    cb_mem_out="$("$adb_bin" shell dumpsys meminfo "$floor_pkg" 2>&1 || true)"
    printf '%s\n' "$cb_mem_out" > "${phase_dir}/coloredbox_meminfo_${run}.txt"
    cb_pss_kb="$(printf '%s\n' "$cb_mem_out" | awk '/TOTAL PSS:/ {print $3; exit} /TOTAL[[:space:]]+[0-9]+/ {print $2; exit}')"
    if [ -n "$cb_pss_kb" ] && [[ "$cb_pss_kb" =~ ^[0-9]+$ ]] && [ "$cb_pss_kb" -gt 0 ]; then
      coloredbox_pss_kb_samples+=("$cb_pss_kb")
    fi
  done
  "$adb_bin" shell am force-stop "$floor_pkg" || true
  "$adb_bin" uninstall "$floor_pkg" >/dev/null 2>&1 || true
fi

extract_display_gap_ms() {
  awk '
    function ts_to_ms(t,    parts, sec_ms) {
      split(t, parts, ":")
      split(parts[3], sec_ms, ".")
      return ((parts[1] + 0) * 3600 + (parts[2] + 0) * 60 + (sec_ms[1] + 0)) * 1000 + (sec_ms[2] + 0)
    }
    /\[BISTRE_PERF\].*first_frame_ms=/ && first_ms == "" {
      if ($2 ~ /^[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\.[0-9][0-9][0-9]$/) {
        first_ms = ts_to_ms($2)
      }
    }
    /Displayed dev\.bistre\.app\// && disp_ms == "" {
      if ($2 ~ /^[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\.[0-9][0-9][0-9]$/) {
        disp_ms = ts_to_ms($2)
      }
    }
    END {
      if (first_ms != "" && disp_ms != "") {
        gap = disp_ms - first_ms
        if (gap < -43200000) gap += 86400000
        if (gap < 0) gap = 0
        print gap
      }
    }
  '
}

cold_start_samples=()
display_gap_samples=()
pss_kb_samples=()
diag_log_traces=()
for ((run = 1; run <= perf_runs; run++)); do
  # Run 1 clears app data/code_cache (pm clear) while keeping ART speed-profile dexopt;
  # Run 2+ retain code_cache (force-stop only) so Impeller/shader cache impact can be isolated.
  if [ "$run" -eq 1 ]; then
    "$adb_bin" shell pm clear dev.bistre.app >/dev/null 2>&1 || true
  fi
  "$adb_bin" shell am force-stop dev.bistre.app || true
  "$adb_bin" logcat -c >/dev/null 2>&1 || true
  launch_rc=0
  launch_out="$("$adb_bin" shell am start -W -S -n dev.bistre.app/dev.bistre.bistre_app.MainActivity 2>&1)" || launch_rc=$?
  echo "[run ${run}/${perf_runs}] ${launch_out}"
  total_ms="$(printf '%s\n' "$launch_out" | sed -nE 's/^TotalTime:[[:space:]]*([0-9]+).*/\1/p' | head -n 1)"
  if [ "$launch_rc" -ne 0 ] || [ -z "$total_ms" ]; then
    echo "ERROR: Android launch ${run}/${perf_runs} failed (exit=${launch_rc}, total_ms=${total_ms:-missing}); recent crash and main logcat:" >&2
    "$adb_bin" logcat -b crash -d -t 80 >&2 || true
    "$adb_bin" logcat -d -t 120 >&2 || true
    exit 1
  fi
  cold_start_samples+=("$total_ms")
  raw_logcat="$("$adb_bin" logcat -d 2>/dev/null || true)"
  perf_trace="$(printf '%s\n' "$raw_logcat" | grep -E '\[BISTRE_PERF\]|Displayed dev\.bistre\.app/' | tail -n 20 || true)"

  sleep "$settle_secs"
  if [ "$settle_secs" -gt 0 ] && [[ "$perf_trace" != *'phase=ffi_dlopen'* ]]; then
    settled_logcat="$("$adb_bin" logcat -d 2>/dev/null || true)"
    settled_trace="$(printf '%s\n' "$settled_logcat" | grep -E '\[BISTRE_PERF\]|Displayed dev\.bistre\.app/' | tail -n 20 || true)"
    if [ -n "$settled_logcat" ]; then
      raw_logcat="$settled_logcat"
    fi
    if [ -n "$settled_trace" ]; then
      perf_trace="$settled_trace"
    fi
  fi
  printf '%s\n' "$perf_trace" > "${phase_dir}/run_${run}.log"
  if [ "$run" -eq 1 ] || [ "$run" -eq 2 ]; then
    printf '%s\n' "$raw_logcat" | grep -iE 'impeller|shader' | head -n 200 > "${phase_dir}/impeller_run_${run}.log" || true
  fi
  if [ -n "$perf_trace" ]; then
    printf '[run %s/%s] trace:\n%s\n' "$run" "$perf_runs" "$perf_trace"
    run_gap_ms="$(printf '%s\n' "$perf_trace" | extract_display_gap_ms)"
    if [ -n "$run_gap_ms" ] && [[ "$run_gap_ms" =~ ^[0-9]+$ ]]; then
      display_gap_samples+=("$run_gap_ms")
    fi
  fi
  diag_trace="$(printf '%s\n' "$raw_logcat" | grep -E 'flutter|Impeller|Vulkan|EGL|SurfaceControl|Bistre|Displayed|BISTRE_PERF' | tail -n 60 || true)"
  diag_log_traces+=("$diag_trace")

  mem_out="$("$adb_bin" shell dumpsys meminfo dev.bistre.app 2>&1 || true)"
  printf '%s\n' "$mem_out" > "${phase_dir}/meminfo_run_${run}.txt"
  pss_kb="$(printf '%s\n' "$mem_out" | awk '/TOTAL PSS:/ {print $3; exit} /TOTAL[[:space:]]+[0-9]+/ {print $2; exit}')"
  if [ -z "$pss_kb" ] || ! [[ "$pss_kb" =~ ^[0-9]+$ ]] || [ "$pss_kb" -le 0 ]; then
    echo "ERROR: Android run ${run}/${perf_runs} did not report valid TOTAL PSS" >&2
    printf '%s\n' "$mem_out" | tail -n 40 >&2 || true
    echo "Recent Android crash logcat (logcat -b crash -d -t 80):" >&2
    "$adb_bin" logcat -b crash -d -t 80 >&2 || true
    echo "Recent Android main logcat (logcat -d -t 120):" >&2
    "$adb_bin" logcat -d -t 120 >&2 || true
    exit 1
  fi
  pss_kb_samples+=("$pss_kb")
done

py_rc=0
set +e
COLD_START_SAMPLES="${cold_start_samples[*]}" \
COLOREDBOX_FLOOR_SAMPLES="${coloredbox_floor_samples[*]}" \
COLOREDBOX_PSS_KB_SAMPLES="${coloredbox_pss_kb_samples[*]}" \
DISPLAY_GAP_SAMPLES="${display_gap_samples[*]}" \
PSS_KB_SAMPLES="${pss_kb_samples[*]}" \
PERF_RUNS="$perf_runs" \
PERF_MODE="$perf_mode" \
RATCHET_PCT="$ratchet_pct" \
RATCHET_MIN_THRESHOLD_MS="$ratchet_min_threshold_ms" \
COLD_START_BUDGET_MS="$cold_start_budget_ms" \
COLOREDBOX_FLOOR_MS_ENV="$coloredbox_floor_ms_env" \
COLOREDBOX_DELTA_HARD_FAIL_MS="$coloredbox_delta_hard_fail_ms" \
IDLE_PSS_BUDGET_MIB="$idle_pss_budget_mib" \
IDLE_PSS_HARD_FAIL_MIB="$idle_pss_hard_fail_mib" \
MAIN_BEST_DELTA_MS_ENV="$main_best_delta_ms_env" \
BASELINE_FILE="$baseline_file" \
UPDATE_BASELINE_FILE="$update_baseline_file" \
FALLBACK_MAIN_BEST_DELTA_MS="$fallback_main_best_delta_ms" \
PHASE_DIR="$phase_dir" \
SCRIPT_DIR="$script_dir" \
JSON_OUT="$json_out" \
SUMMARY_OUT="$summary_out" \
python3 - <<'PY'
import json
import os
import pathlib
import re
import sys

sys.path.insert(0, os.environ["SCRIPT_DIR"])
from android_meminfo_parser import (
    format_meminfo_markdown,
    format_meminfo_stdout,
    parse_meminfo_pss,
    summarize_meminfo_runs,
)


def median_int(values: list[int]) -> int:
    s = sorted(values)
    n = len(s)
    mid = n // 2
    if n % 2 == 1:
        return s[mid]
    return (s[mid - 1] + s[mid]) // 2


def parse_positive_int(raw: str) -> int | None:
    raw = (raw or "").strip()
    if raw.isdigit() and int(raw) > 0:
        return int(raw)
    return None


def parse_non_negative_int(raw: str) -> int | None:
    raw = (raw or "").strip()
    if raw.isdigit() and int(raw) >= 0:
        return int(raw)
    return None


def read_baseline_field(path_str: str, key: str, *, allow_zero: bool = False) -> int | None:
    if not path_str:
        return None
    p = pathlib.Path(path_str)
    if not p.is_file():
        return None
    try:
        data = json.loads(p.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError, ValueError):
        return None
    val = data.get(key)
    min_val = 0 if allow_zero else 1
    if isinstance(val, int) and not isinstance(val, bool) and val >= min_val:
        return val
    return None


def parse_phase_log(text: str) -> dict[str, object]:
    epochs: dict[str, int] = {}
    ffi_dlopen_dur_ms: int | None = None
    first_frame_clock_ms: int | None = None
    phase_re = re.compile(r"\[BISTRE_PERF\].*\bphase=([a-z0-9_]+)\b.*\bepoch_ms=(\d+)")
    dur_re = re.compile(r"\bdur_ms=(\d+)")
    ff_re = re.compile(r"\[BISTRE_PERF\].*\bfirst_frame_ms=(\d+)")

    for line in text.splitlines():
        m = phase_re.search(line)
        if m:
            phase = m.group(1)
            epoch = int(m.group(2))
            if phase not in epochs:
                epochs[phase] = epoch
                if phase == "ffi_dlopen":
                    dm = dur_re.search(line)
                    if dm:
                        ffi_dlopen_dur_ms = int(dm.group(1))
        if first_frame_clock_ms is None:
            fm = ff_re.search(line)
            if fm:
                first_frame_clock_ms = int(fm.group(1))

    t0 = epochs.get("process_start")
    result: dict[str, object] = {
        "process_start_ms": 0 if t0 is not None else None,
        "ffi_dlopen_ms": None,
        "ffi_dlopen_dur_ms": ffi_dlopen_dur_ms,
        "dart_isolate_ready_ms": None,
        "first_frame_ms": None,
        "first_frame_from_dart_ms": first_frame_clock_ms,
    }
    if t0 is not None:
        for phase in ("ffi_dlopen", "dart_isolate_ready", "first_frame"):
            if phase in epochs:
                result[f"{phase}_ms"] = max(0, epochs[phase] - t0)
    elif first_frame_clock_ms is not None:
        result["first_frame_ms"] = first_frame_clock_ms

    def delta(a: str, b: str) -> int | None:
        if a in epochs and b in epochs:
            return epochs[b] - epochs[a]
        return None

    dart_to_first = delta("dart_isolate_ready", "first_frame")
    if dart_to_first is None and first_frame_clock_ms is not None:
        dart_to_first = first_frame_clock_ms

    result["deltas_ms"] = {
        "process_start_to_ffi_dlopen_ms": delta("process_start", "ffi_dlopen"),
        "ffi_dlopen_to_dart_isolate_ready_ms": delta("ffi_dlopen", "dart_isolate_ready"),
        "dart_isolate_ready_to_first_frame_ms": dart_to_first,
        "process_start_to_dart_isolate_ready_ms": delta("process_start", "dart_isolate_ready"),
        "process_start_to_first_frame_ms": delta("process_start", "first_frame"),
        "ffi_dlopen_dur_ms": ffi_dlopen_dur_ms,
    }
    return result


cold_start_samples = [int(x) for x in os.environ["COLD_START_SAMPLES"].split()]
coloredbox_floor_samples = [
    int(x) for x in os.environ.get("COLOREDBOX_FLOOR_SAMPLES", "").split() if x.strip()
]
coloredbox_pss_kb_samples = [
    int(x) for x in os.environ.get("COLOREDBOX_PSS_KB_SAMPLES", "").split() if x.strip()
]
display_gap_samples = [int(x) for x in os.environ.get("DISPLAY_GAP_SAMPLES", "").split()]
pss_kb_samples = [int(x) for x in os.environ["PSS_KB_SAMPLES"].split()]
perf_runs = int(os.environ["PERF_RUNS"])
perf_mode = os.environ["PERF_MODE"]
ratchet_pct = int(os.environ["RATCHET_PCT"])
ratchet_min_threshold_ms = int(os.environ["RATCHET_MIN_THRESHOLD_MS"])
cold_start_budget_ms = int(os.environ["COLD_START_BUDGET_MS"])
coloredbox_floor_ms = parse_positive_int(os.environ.get("COLOREDBOX_FLOOR_MS_ENV", ""))
coloredbox_floor_source = "env" if coloredbox_floor_ms is not None else "measured"
if coloredbox_floor_ms is None and coloredbox_floor_samples:
    coloredbox_floor_ms = median_int(coloredbox_floor_samples)
if coloredbox_floor_ms is None or coloredbox_floor_ms <= 0:
    sys.stderr.write(
        "ERROR: ColoredBox floor calibration missing or invalid (must provide ANDROID_COLOREDBOX_FLOOR_APK or positive ANDROID_COLOREDBOX_FLOOR_MS)\n"
    )
    raise SystemExit(1)
coloredbox_delta_hard_fail_ms = int(os.environ["COLOREDBOX_DELTA_HARD_FAIL_MS"])
idle_pss_budget_mib = int(os.environ["IDLE_PSS_BUDGET_MIB"])
idle_pss_hard_fail_mib = int(os.environ["IDLE_PSS_HARD_FAIL_MIB"])
idle_pss_hard_fail_kb = idle_pss_hard_fail_mib * 1024
phase_dir = pathlib.Path(os.environ["PHASE_DIR"])

if not display_gap_samples:
    sys.stderr.write(
        "ERROR: Android runs did not emit both [BISTRE_PERF] first_frame_ms and ActivityTaskManager: Displayed timestamps\n"
    )
    raise SystemExit(1)

median_cold_start_ms = median_int(cold_start_samples)
median_display_gap_ms = median_int(display_gap_samples)
median_pss_kb = median_int(pss_kb_samples)
median_pss_mib = (median_pss_kb + 512) // 1024

coloredbox_meminfo_runs: list[dict[str, int | None]] = []
for idx in range(1, max(perf_runs, len(coloredbox_floor_samples)) + 1):
    cb_mem_path = phase_dir / f"coloredbox_meminfo_{idx}.txt"
    if cb_mem_path.is_file():
        coloredbox_meminfo_runs.append(
            parse_meminfo_pss(cb_mem_path.read_text(encoding="utf-8", errors="replace"))
        )
coloredbox_idle_pss_breakdown_median_kb = (
    summarize_meminfo_runs(coloredbox_meminfo_runs) if coloredbox_meminfo_runs else None
)
coloredbox_idle_pss_floor_kb: int | None = (
    median_int(coloredbox_pss_kb_samples) if coloredbox_pss_kb_samples else None
)
if (
    coloredbox_idle_pss_breakdown_median_kb is not None
    and coloredbox_idle_pss_breakdown_median_kb.get("total_pss_kb") is None
    and coloredbox_idle_pss_floor_kb is not None
):
    coloredbox_idle_pss_breakdown_median_kb["total_pss_kb"] = coloredbox_idle_pss_floor_kb
coloredbox_idle_pss_floor_mib: int | None = (
    (coloredbox_idle_pss_floor_kb + 512) // 1024 if coloredbox_idle_pss_floor_kb is not None else None
)
coloredbox_idle_pss_delta_kb: int | None = (
    median_pss_kb - coloredbox_idle_pss_floor_kb if coloredbox_idle_pss_floor_kb is not None else None
)
coloredbox_idle_pss_delta_mib: float | None = (
    round(coloredbox_idle_pss_delta_kb / 1024.0, 2) if coloredbox_idle_pss_delta_kb is not None else None
)

phase_runs: list[dict[str, object]] = []
meminfo_runs: list[dict[str, int | None]] = []
for idx in range(1, perf_runs + 1):
    log_path = phase_dir / f"run_{idx}.log"
    text = log_path.read_text(encoding="utf-8", errors="replace") if log_path.is_file() else ""
    phase_runs.append(parse_phase_log(text))
    mem_path = phase_dir / f"meminfo_run_{idx}.txt"
    mem_text = mem_path.read_text(encoding="utf-8", errors="replace") if mem_path.is_file() else ""
    meminfo_runs.append(parse_meminfo_pss(mem_text))
idle_pss_breakdown_median_kb = summarize_meminfo_runs(meminfo_runs)
if idle_pss_breakdown_median_kb.get("total_pss_kb") is None:
    idle_pss_breakdown_median_kb["total_pss_kb"] = median_pss_kb
idle_pss_breakdown_line = format_meminfo_stdout(idle_pss_breakdown_median_kb)

phase_keys = (
    "process_start_ms",
    "ffi_dlopen_ms",
    "ffi_dlopen_dur_ms",
    "dart_isolate_ready_ms",
    "first_frame_ms",
    "first_frame_from_dart_ms",
)
phases_median: dict[str, int | None] = {}
for key in phase_keys:
    vals = [r[key] for r in phase_runs if isinstance(r.get(key), int)]
    phases_median[key] = median_int(vals) if vals else None

delta_keys = (
    "process_start_to_ffi_dlopen_ms",
    "ffi_dlopen_to_dart_isolate_ready_ms",
    "dart_isolate_ready_to_first_frame_ms",
    "process_start_to_dart_isolate_ready_ms",
    "process_start_to_first_frame_ms",
    "ffi_dlopen_dur_ms",
)
phase_deltas_median: dict[str, int | None] = {}
for key in delta_keys:
    vals = [
        r["deltas_ms"][key]
        for r in phase_runs
        if isinstance(r.get("deltas_ms"), dict) and isinstance(r["deltas_ms"].get(key), int)
    ]
    phase_deltas_median[key] = median_int(vals) if vals else None
phase_deltas_median["first_frame_to_displayed_ms"] = median_display_gap_ms

# Identify the largest positive pre-display stage delta as the bottleneck phase.
ffi_to_dart = phase_deltas_median["ffi_dlopen_to_dart_isolate_ready_ms"]
if isinstance(ffi_to_dart, int) and ffi_to_dart < 0:
    # Lazy FFI ran after dart_isolate_ready; use process_start -> dart_isolate_ready as stage 1.
    stage_candidates = [
        ("process_start->dart_isolate_ready", phase_deltas_median["process_start_to_dart_isolate_ready_ms"]),
        ("dart_isolate_ready->first_frame", phase_deltas_median["dart_isolate_ready_to_first_frame_ms"]),
        ("first_frame->displayed", phase_deltas_median["first_frame_to_displayed_ms"]),
    ]
else:
    stage_candidates = [
        ("process_start->ffi_dlopen", phase_deltas_median["process_start_to_ffi_dlopen_ms"]),
        ("ffi_dlopen->dart_isolate_ready", phase_deltas_median["ffi_dlopen_to_dart_isolate_ready_ms"]),
        ("dart_isolate_ready->first_frame", phase_deltas_median["dart_isolate_ready_to_first_frame_ms"]),
        ("first_frame->displayed", phase_deltas_median["first_frame_to_displayed_ms"]),
    ]
positive_stages = [(name, val) for name, val in stage_candidates if isinstance(val, int) and val >= 0]
bottleneck_phase: dict[str, object] | None = None
if positive_stages:
    top_name, top_ms = max(positive_stages, key=lambda item: item[1])
    bottleneck_phase = {"stage": top_name, "delta_ms": top_ms}

def read_nonempty_lines(path: pathlib.Path) -> list[str]:
    if not path.is_file():
        return []
    return [line.strip() for line in path.read_text(encoding="utf-8", errors="replace").splitlines() if line.strip()]


run1_impeller_lines = read_nonempty_lines(phase_dir / "impeller_run_1.log")
run2_impeller_lines = read_nonempty_lines(phase_dir / "impeller_run_2.log") if len(cold_start_samples) >= 2 else []
impeller_diagnostic: dict[str, object] = {
    "run1_post_pm_clear": {
        "cold_start_ms": cold_start_samples[0],
        "impeller_log_count": len(run1_impeller_lines),
        "impeller_log_lines": run1_impeller_lines[:20],
    },
    "run2_retained_code_cache": (
        {
            "cold_start_ms": cold_start_samples[1],
            "impeller_log_count": len(run2_impeller_lines),
            "impeller_log_lines": run2_impeller_lines[:20],
        }
        if len(cold_start_samples) >= 2
        else None
    ),
    "cold_start_delta_ms": (
        cold_start_samples[1] - cold_start_samples[0]
        if len(cold_start_samples) >= 2
        else None
    ),
    "impeller_log_count_delta": (
        len(run2_impeller_lines) - len(run1_impeller_lines)
        if len(cold_start_samples) >= 2
        else None
    ),
}

coloredbox_delta_ms = median_cold_start_ms - coloredbox_floor_ms
clamped_delta_for_baseline = max(0, coloredbox_delta_ms)

main_best_delta_ms: int | None = None
main_best_ms: int | None = None
baseline_source = "none"
if perf_mode == "pr_ratchet":
    env_best_delta = parse_non_negative_int(os.environ.get("MAIN_BEST_DELTA_MS_ENV", ""))
    file_best_delta = read_baseline_field(
        os.environ.get("BASELINE_FILE", ""), "main_best_delta_ms", allow_zero=True
    )
    fallback_best_delta = parse_non_negative_int(os.environ.get("FALLBACK_MAIN_BEST_DELTA_MS", ""))
    if fallback_best_delta is None:
        fallback_best_delta = coloredbox_delta_hard_fail_ms
    if env_best_delta is not None:
        main_best_delta_ms = env_best_delta
        baseline_source = "env"
        effective_delta_threshold_ms = max(
            (main_best_delta_ms * (100 + ratchet_pct) + 99) // 100,
            ratchet_min_threshold_ms,
        )
    elif file_best_delta is not None:
        main_best_delta_ms = file_best_delta
        baseline_source = "baseline_file"
        effective_delta_threshold_ms = max(
            (main_best_delta_ms * (100 + ratchet_pct) + 99) // 100,
            ratchet_min_threshold_ms,
        )
    else:
        main_best_delta_ms = fallback_best_delta
        baseline_source = "fallback"
        effective_delta_threshold_ms = main_best_delta_ms
    main_best_ms = read_baseline_field(os.environ.get("BASELINE_FILE", ""), "main_best_ms")
    gate_kind = "pr_ratchet"
else:
    prior_best_delta = read_baseline_field(
        os.environ.get("BASELINE_FILE", ""), "main_best_delta_ms", allow_zero=True
    )
    main_best_delta_ms = (
        min(prior_best_delta, clamped_delta_for_baseline)
        if prior_best_delta is not None
        else clamped_delta_for_baseline
    )
    prior_best_ms = read_baseline_field(os.environ.get("BASELINE_FILE", ""), "main_best_ms")
    main_best_ms = min(prior_best_ms, median_cold_start_ms) if prior_best_ms is not None else median_cold_start_ms
    baseline_source = "main_measured"
    effective_delta_threshold_ms = coloredbox_delta_hard_fail_ms
    gate_kind = f"coloredbox_delta_main_{coloredbox_delta_hard_fail_ms}ms"

update_path_str = os.environ.get("UPDATE_BASELINE_FILE", "").strip()
if update_path_str:
    update_path = pathlib.Path(update_path_str)
    existing_best_delta = read_baseline_field(
        update_path_str, "main_best_delta_ms", allow_zero=True
    )
    if existing_best_delta is None:
        existing_best_delta = read_baseline_field(
            os.environ.get("BASELINE_FILE", ""), "main_best_delta_ms", allow_zero=True
        )
    new_best_delta = (
        min(existing_best_delta, clamped_delta_for_baseline)
        if existing_best_delta is not None
        else clamped_delta_for_baseline
    )
    existing_best_ms = read_baseline_field(update_path_str, "main_best_ms") or read_baseline_field(
        os.environ.get("BASELINE_FILE", ""), "main_best_ms"
    )
    new_best_ms = (
        min(existing_best_ms, median_cold_start_ms)
        if existing_best_ms is not None
        else median_cold_start_ms
    )
    update_path.parent.mkdir(parents=True, exist_ok=True)
    update_path.write_text(
        json.dumps(
            {
                "main_best_delta_ms": new_best_delta,
                "last_delta_ms": coloredbox_delta_ms,
                "last_coloredbox_floor_ms": coloredbox_floor_ms,
                "main_best_ms": new_best_ms,
                "last_median_ms": median_cold_start_ms,
                "sha": os.environ.get("GITHUB_SHA", ""),
            },
            indent=2,
        )
        + "\n",
        encoding="utf-8",
    )
    main_best_delta_ms = new_best_delta
    main_best_ms = new_best_ms

coloredbox_delta_passed = coloredbox_delta_ms <= effective_delta_threshold_ms
pss_passed = median_pss_kb <= idle_pss_hard_fail_kb
overall_passed = coloredbox_delta_passed and pss_passed

fmt_phase = lambda v: f"{v}ms" if isinstance(v, int) else "n/a"
phase_line = (
    f"process_start={fmt_phase(phases_median['process_start_ms'])} -> "
    f"ffi_dlopen={fmt_phase(phases_median['ffi_dlopen_ms'])} -> "
    f"dart_isolate_ready={fmt_phase(phases_median['dart_isolate_ready_ms'])} -> "
    f"first_frame={fmt_phase(phases_median['first_frame_ms'])}"
)
if isinstance(phases_median["ffi_dlopen_dur_ms"], int):
    phase_line += f" (ffi_dlopen_dur={phases_median['ffi_dlopen_dur_ms']}ms)"

delta_line = (
    f"process_start->ffi_dlopen={fmt_phase(phase_deltas_median['process_start_to_ffi_dlopen_ms'])} | "
    f"ffi_dlopen->dart_isolate_ready={fmt_phase(phase_deltas_median['ffi_dlopen_to_dart_isolate_ready_ms'])} | "
    f"dart_isolate_ready->first_frame={fmt_phase(phase_deltas_median['dart_isolate_ready_to_first_frame_ms'])} | "
    f"first_frame->displayed={fmt_phase(phase_deltas_median['first_frame_to_displayed_ms'])}"
)
if bottleneck_phase is not None:
    delta_line += f" (bottleneck={bottleneck_phase['stage']}:{bottleneck_phase['delta_ms']}ms)"

if len(cold_start_samples) >= 2:
    impeller_line = (
        f"run1(pm_clear)={cold_start_samples[0]}ms (impeller_lines={len(run1_impeller_lines)}) vs "
        f"run2(code_cache)={cold_start_samples[1]}ms (impeller_lines={len(run2_impeller_lines)}) "
        f"delta={cold_start_samples[1] - cold_start_samples[0]:+d}ms "
        f"impeller_lines_delta={len(run2_impeller_lines) - len(run1_impeller_lines):+d}"
    )
else:
    impeller_line = (
        f"run1(pm_clear)={cold_start_samples[0]}ms (impeller_lines={len(run1_impeller_lines)}) vs "
        f"run2(code_cache)=n/a"
    )

print(
    f"Android emulator perf (median of {perf_runs} runs): "
    f"cold_start={median_cold_start_ms}ms (hardware target <=900ms, budget {cold_start_budget_ms}ms) "
    f"coloredbox_delta={coloredbox_delta_ms}ms (floor {coloredbox_floor_ms}ms [{coloredbox_floor_source}], threshold {effective_delta_threshold_ms}ms) "
    f"display_gap={median_display_gap_ms}ms (diagnostic) "
    f"idle_total_pss={median_pss_kb}KB/{median_pss_mib}MiB (budget {idle_pss_budget_mib}MiB, hard-fail {idle_pss_hard_fail_mib}MiB)"
)
print(
    f"  cold_start_runs_ms=[{' '.join(str(x) for x in cold_start_samples)}] "
    f"coloredbox_floor_runs_ms=[{' '.join(str(x) for x in coloredbox_floor_samples)}] "
    f"display_gap_runs_ms=[{' '.join(str(x) for x in display_gap_samples)}] "
    f"idle_total_pss_runs_kb=[{' '.join(str(x) for x in pss_kb_samples)}]"
)
print(
    f"  mode={perf_mode} gate={gate_kind} effective_delta_threshold_ms={effective_delta_threshold_ms} "
    f"ratchet_min_threshold_ms={ratchet_min_threshold_ms} "
    f"main_best_delta_ms={main_best_delta_ms if main_best_delta_ms is not None else 'n/a'} "
    f"baseline_source={baseline_source}"
)
print(
    f"  coloredbox_delta_ms={coloredbox_delta_ms}ms "
    f"(coloredbox_floor={coloredbox_floor_ms}ms, hard-fail={coloredbox_delta_hard_fail_ms}ms)"
)
print(f"  idle_pss_breakdown: {idle_pss_breakdown_line}")
print(f"  phases_median_ms: {phase_line}")
print(f"  phase_deltas_median_ms: {delta_line}")
if coloredbox_idle_pss_floor_kb is not None and coloredbox_idle_pss_delta_kb is not None:
    print(
        f"  coloredbox_idle_pss_floor={coloredbox_idle_pss_floor_kb}KB/{coloredbox_idle_pss_floor_mib}MiB "
        f"bistre_over_floor_delta={coloredbox_idle_pss_delta_kb:+d}KB/{coloredbox_idle_pss_delta_mib:+.2f}MiB"
    )
    print(f"  coloredbox_idle_pss_runs_kb=[{' '.join(str(x) for x in coloredbox_pss_kb_samples)}]")
    if coloredbox_idle_pss_breakdown_median_kb is not None:
        print(
            f"  coloredbox_idle_pss_breakdown: {format_meminfo_stdout(coloredbox_idle_pss_breakdown_median_kb)}"
        )
print(f"  impeller_run1_vs_run2: {impeller_line}")
for sample_line in run1_impeller_lines[:5]:
    print(f"    impeller[run1]: {sample_line}")
for sample_line in run2_impeller_lines[:5]:
    print(f"    impeller[run2]: {sample_line}")

payload = {
    "mode": perf_mode,
    "gate": gate_kind,
    "release_promotion_blocker": "v3.0.0",
    "hardware_arm64_hard_target_ms": 900,
    "hardware_arm64_stretch_target_ms": 350,
    "perf_runs": perf_runs,
    "cold_start_runs_ms": cold_start_samples,
    "median_cold_start_ms": median_cold_start_ms,
    "cold_start_budget_ms": cold_start_budget_ms,
    "effective_delta_threshold_ms": effective_delta_threshold_ms,
    "main_best_delta_ms": main_best_delta_ms,
    "main_best_ms": main_best_ms,
    "baseline_source": baseline_source,
    "ratchet_pct": ratchet_pct,
    "ratchet_min_threshold_ms": ratchet_min_threshold_ms,
    "coloredbox_floor_runs_ms": coloredbox_floor_samples,
    "coloredbox_floor_source": coloredbox_floor_source,
    "coloredbox_floor_ms": coloredbox_floor_ms,
    "coloredbox_delta_ms": coloredbox_delta_ms,
    "coloredbox_delta_hard_fail_ms": coloredbox_delta_hard_fail_ms,
    "display_gap_runs_ms": display_gap_samples,
    "median_display_gap_ms": median_display_gap_ms,
    "idle_pss_runs_kb": pss_kb_samples,
    "median_pss_kb": median_pss_kb,
    "median_pss_mib": median_pss_mib,
    "coloredbox_idle_pss_runs_kb": coloredbox_pss_kb_samples,
    "coloredbox_idle_pss_floor_kb": coloredbox_idle_pss_floor_kb,
    "coloredbox_idle_pss_floor_mib": coloredbox_idle_pss_floor_mib,
    "coloredbox_idle_pss_delta_kb": coloredbox_idle_pss_delta_kb,
    "coloredbox_idle_pss_delta_mib": coloredbox_idle_pss_delta_mib,
    "coloredbox_idle_pss_breakdown_median_kb": coloredbox_idle_pss_breakdown_median_kb,
    "idle_pss_budget_mib": idle_pss_budget_mib,
    "idle_pss_hard_fail_mib": idle_pss_hard_fail_mib,
    "idle_pss_breakdown_median_kb": idle_pss_breakdown_median_kb,
    "idle_pss_breakdown_runs_kb": meminfo_runs,
    "phases_median_ms": phases_median,
    "phase_deltas_median_ms": phase_deltas_median,
    "bottleneck_phase": bottleneck_phase,
    "phase_runs": phase_runs,
    "impeller_diagnostic": impeller_diagnostic,
    "passed": overall_passed,
}

json_out_str = os.environ.get("JSON_OUT", "").strip()
if json_out_str:
    jp = pathlib.Path(json_out_str)
    jp.parent.mkdir(parents=True, exist_ok=True)
    jp.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")

summary_out_str = os.environ.get("SUMMARY_OUT", "").strip()
if summary_out_str:
    sp = pathlib.Path(summary_out_str)
    with sp.open("a", encoding="utf-8") as fh:
        fh.write("### Android x86_64 Emulator Perf\n\n")
        fh.write(
            f"- **Mode:** `{perf_mode}` (`{gate_kind}`; headless SwiftShader `ColoredBox` delta ratchet "
            f"`<= {effective_delta_threshold_ms} ms` for `v3.0.0` CI, physical `arm64-v8a` hardware targets `<= 900 ms` hard / `350 ms` stretch)\n"
        )
        fh.write(
            f"- **ColoredBox baseline delta:** `{coloredbox_delta_ms} ms` "
            f"(median `{median_cold_start_ms} ms` - floor `{coloredbox_floor_ms} ms` [{coloredbox_floor_source}], "
            f"threshold `<= {effective_delta_threshold_ms} ms`, main_best_delta `{main_best_delta_ms} ms` from `{baseline_source}`)\n"
        )
        fh.write(
            f"- **Cold start (median of {perf_runs}):** `{median_cold_start_ms} ms` "
            f"(telemetry on headless SwiftShader; physical `arm64-v8a` targets `<= 900 ms` hard / `350 ms` stretch)\n"
        )
        fh.write(
            f"- **Display gap (median of {perf_runs}):** `{median_display_gap_ms} ms` "
            f"(telemetry/diagnostic; not hard-failed on SwiftShader)\n"
        )
        fh.write(
            f"- **Idle TOTAL PSS (median of {perf_runs}):** `{median_pss_kb} KB` / `{median_pss_mib} MiB` "
            f"(hard-fail `{idle_pss_hard_fail_mib} MiB`)\n"
        )
        if coloredbox_idle_pss_floor_kb is not None and coloredbox_idle_pss_delta_kb is not None:
            fh.write(
                f"- **ColoredBox idle PSS floor (median of {perf_runs}):** `{coloredbox_idle_pss_floor_kb} KB` / `{coloredbox_idle_pss_floor_mib} MiB` "
                f"(Bistre delta `{coloredbox_idle_pss_delta_kb:+d} KB` / `{coloredbox_idle_pss_delta_mib:+.2f} MiB`)\n"
            )
        fh.write(f"- **Impeller Run 1 (`pm clear`) vs Run 2 (retained `code_cache`):** `{impeller_line}`\n")
        fh.write(f"- **Phase timeline (median):** `{phase_line}`\n")
        if bottleneck_phase is not None:
            fh.write(
                f"- **Primary bottleneck stage:** `{bottleneck_phase['stage']}` (`{bottleneck_phase['delta_ms']} ms`)\n"
            )
        fh.write("\n| Phase / Transition | Median (ms) |\n")
        fh.write("| --- | ---: |\n")
        fh.write(f"| `process_start -> ffi_dlopen` | `{fmt_phase(phase_deltas_median['process_start_to_ffi_dlopen_ms'])}` |\n")
        fh.write(f"| `ffi_dlopen -> dart_isolate_ready` | `{fmt_phase(phase_deltas_median['ffi_dlopen_to_dart_isolate_ready_ms'])}` |\n")
        fh.write(f"| `dart_isolate_ready -> first_frame` | `{fmt_phase(phase_deltas_median['dart_isolate_ready_to_first_frame_ms'])}` |\n")
        fh.write(f"| `process_start -> dart_isolate_ready` | `{fmt_phase(phase_deltas_median['process_start_to_dart_isolate_ready_ms'])}` |\n")
        fh.write(f"| `process_start -> first_frame` | `{fmt_phase(phase_deltas_median['process_start_to_first_frame_ms'])}` |\n")
        fh.write(f"| `ffi_dlopen` self-time (`dur_ms`) | `{fmt_phase(phase_deltas_median['ffi_dlopen_dur_ms'])}` |\n")
        fh.write(f"| `first_frame -> Displayed` (`display_gap`) | `{fmt_phase(phase_deltas_median['first_frame_to_displayed_ms'])}` |\n")
        fh.write(f"| `ColoredBox` floor (`{coloredbox_floor_source}`) | `{coloredbox_floor_ms}ms` |\n")
        fh.write(f"| `TotalTime` (`am start -W`) | `{median_cold_start_ms}ms` |\n")
        fh.write(f"| `ColoredBox` delta (`TotalTime - floor`) | `{coloredbox_delta_ms}ms` |\n\n")
        fh.write("#### Idle PSS Breakdown (Median)\n\n")
        fh.write(
            format_meminfo_markdown(
                idle_pss_breakdown_median_kb,
                baseline_median_kb=coloredbox_idle_pss_breakdown_median_kb,
            )
        )
        fh.write("\n")

failures = 0
if not coloredbox_delta_passed:
    sys.stderr.write(
        f"FAIL: Android ColoredBox baseline delta {coloredbox_delta_ms}ms "
        f"(median {median_cold_start_ms}ms - floor {coloredbox_floor_ms}ms) exceeds "
        f"{gate_kind} threshold {effective_delta_threshold_ms}ms\n"
    )
    failures += 1
if not pss_passed:
    sys.stderr.write(
        f"FAIL: Android median idle_total_pss {median_pss_kb}KB ({median_pss_mib}MiB) exceeds "
        f"hard-fail threshold {idle_pss_hard_fail_mib}MiB ({idle_pss_hard_fail_kb}KB)\n"
    )
    failures += 1
if failures > 0:
    raise SystemExit(1)
PY
py_rc=$?
set -e
if [ "$py_rc" -ne 0 ]; then
  echo "Diagnostic Android logcat (flutter|Impeller|Vulkan|EGL|SurfaceControl|Bistre|Displayed|BISTRE_PERF):" >&2
  for ((idx = 0; idx < ${#diag_log_traces[@]}; idx++)); do
    if [ -n "${diag_log_traces[$idx]}" ]; then
      printf '[run %s/%s] diagnostic logcat:\n%s\n' "$((idx + 1))" "$perf_runs" "${diag_log_traces[$idx]}" >&2
    fi
  done
  exit "$py_rc"
fi
