#!/usr/bin/env bash
# Boot a headless x86_64 Android emulator on Linux CI, install the built x86_64 release APK,
# and measure cold start TotalTime and 10s idle TOTAL PSS directly via adb.
# Usage: run-android-emulator-perf.sh [--prepare-only | <apk-path>]
set -euo pipefail

prepare_only=false
apk=""
if [ "${1:-}" = "--prepare-only" ]; then
  prepare_only=true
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
emu_log="$(mktemp)"
emu_pid=""
cleanup() {
  if [ "$prepare_only" != true ]; then
    "$adb_bin" emu kill >/dev/null 2>&1 || true
  fi
  if [ -n "$emu_pid" ] && kill -0 "$emu_pid" 2>/dev/null; then
    kill "$emu_pid" 2>/dev/null || true
    wait "$emu_pid" 2>/dev/null || true
  fi
  rm -f "$emu_log" "$avd_log"
}
trap cleanup EXIT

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

if [ "$prepare_only" = true ]; then
  echo "Prepared Android emulator image and AVD '${avd_name}' (${sys_image})."
  exit 0
fi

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
  -no-metrics >"$emu_log" 2>&1 &
emu_pid=$!

elapsed=0
booted=false
while [ "$elapsed" -lt "$boot_timeout_s" ]; do
  if ! kill -0 "$emu_pid" 2>/dev/null; then
    echo "ERROR: Android emulator exited unexpectedly before completing boot." >&2
    tail -n 60 "$emu_log" >&2 || true
    exit 1
  fi
  sys_boot="$("$adb_bin" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r\n' || true)"
  dev_boot="$("$adb_bin" shell getprop dev.bootcomplete 2>/dev/null | tr -d '\r\n' || true)"
  if [ "$sys_boot" = "1" ] && [ "$dev_boot" = "1" ]; then
    booted=true
    break
  fi
  sleep 2
  elapsed=$((elapsed + 2))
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

perf_runs="${ANDROID_PERF_RUNS:-3}"
settle_secs="${ANDROID_PERF_SETTLE_S:-10}"
default_boot_settle=$(( settle_secs > 5 ? 5 : settle_secs ))
boot_settle_secs="${ANDROID_PERF_BOOT_SETTLE_S:-$default_boot_settle}"
cold_start_budget_ms="${ANDROID_COLD_START_BUDGET_MS:-650}"
cold_start_hard_fail_ms="${ANDROID_COLD_START_HARD_FAIL_MS:-750}"
display_gap_hard_fail_ms="${ANDROID_DISPLAY_GAP_HARD_FAIL_MS:-150}"
idle_pss_budget_mib="${ANDROID_IDLE_PSS_BUDGET_MIB:-65}"
idle_pss_hard_fail_mib="${ANDROID_IDLE_PSS_HARD_FAIL_MIB:-75}"

if ! [[ "$perf_runs" =~ ^[0-9]+$ ]] || [ "$perf_runs" -lt 1 ]; then
  echo "ERROR: ANDROID_PERF_RUNS must be a positive integer (got '${perf_runs}')" >&2
  exit 2
fi

if [ "$boot_settle_secs" -gt 0 ]; then
  sleep "$boot_settle_secs"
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
  perf_trace="$(printf '%s\n' "$raw_logcat" | grep -E '\[BISTRE_PERF\]|Displayed dev\.bistre\.app/' | tail -n 6 || true)"
  if [ -n "$perf_trace" ]; then
    printf '[run %s/%s] trace:\n%s\n' "$run" "$perf_runs" "$perf_trace"
    run_gap_ms="$(printf '%s\n' "$perf_trace" | extract_display_gap_ms)"
    if [ -n "$run_gap_ms" ] && [[ "$run_gap_ms" =~ ^[0-9]+$ ]]; then
      display_gap_samples+=("$run_gap_ms")
    fi
  fi
  diag_trace="$(printf '%s\n' "$raw_logcat" | grep -E 'flutter|Impeller|Vulkan|EGL|SurfaceControl|Bistre|Displayed|BISTRE_PERF' | tail -n 60 || true)"
  diag_log_traces+=("$diag_trace")

  sleep "$settle_secs"
  mem_out="$("$adb_bin" shell dumpsys meminfo dev.bistre.app 2>&1 || true)"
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

compute_median() {
  local sorted=()
  while IFS= read -r val; do
    sorted+=("$val")
  done < <(printf '%s\n' "$@" | sort -n)
  local n="${#sorted[@]}"
  local mid=$((n / 2))
  if [ $((n % 2)) -eq 1 ]; then
    printf '%s\n' "${sorted[$mid]}"
  else
    printf '%s\n' $(( (sorted[mid - 1] + sorted[mid]) / 2 ))
  fi
}

median_cold_start_ms="$(compute_median "${cold_start_samples[@]}")"
median_pss_kb="$(compute_median "${pss_kb_samples[@]}")"
median_pss_mib=$(( (median_pss_kb + 512) / 1024 ))
idle_pss_hard_fail_kb=$((idle_pss_hard_fail_mib * 1024))

if [ "${#display_gap_samples[@]}" -eq 0 ]; then
  echo "ERROR: Android runs did not emit both [BISTRE_PERF] first_frame_ms and ActivityTaskManager: Displayed timestamps" >&2
  exit 1
fi
median_display_gap_ms="$(compute_median "${display_gap_samples[@]}")"

echo "Android emulator perf (median of ${perf_runs} runs): cold_start=${median_cold_start_ms}ms (budget ${cold_start_budget_ms}ms, hard-fail ${cold_start_hard_fail_ms}ms) display_gap=${median_display_gap_ms}ms (hard-fail ${display_gap_hard_fail_ms}ms) idle_total_pss=${median_pss_kb}KB/${median_pss_mib}MiB (budget ${idle_pss_budget_mib}MiB, hard-fail ${idle_pss_hard_fail_mib}MiB)"
echo "  cold_start_runs_ms=[${cold_start_samples[*]}] display_gap_runs_ms=[${display_gap_samples[*]}] idle_total_pss_runs_kb=[${pss_kb_samples[*]}]"

failures=0
if [ "$median_cold_start_ms" -gt "$cold_start_hard_fail_ms" ]; then
  echo "FAIL: Android median cold_start ${median_cold_start_ms}ms exceeds hard-fail threshold ${cold_start_hard_fail_ms}ms" >&2
  failures=$((failures + 1))
fi
if [ "$median_display_gap_ms" -gt "$display_gap_hard_fail_ms" ]; then
  echo "FAIL: Android median display_gap ${median_display_gap_ms}ms exceeds hard-fail threshold ${display_gap_hard_fail_ms}ms" >&2
  failures=$((failures + 1))
fi
if [ "$median_pss_kb" -gt "$idle_pss_hard_fail_kb" ]; then
  echo "FAIL: Android median idle_total_pss ${median_pss_kb}KB (${median_pss_mib}MiB) exceeds hard-fail threshold ${idle_pss_hard_fail_mib}MiB (${idle_pss_hard_fail_kb}KB)" >&2
  failures=$((failures + 1))
fi
if [ "$failures" -gt 0 ]; then
  echo "Diagnostic Android logcat (flutter|Impeller|Vulkan|EGL|SurfaceControl|Bistre|Displayed|BISTRE_PERF):" >&2
  for ((idx = 0; idx < ${#diag_log_traces[@]}; idx++)); do
    if [ -n "${diag_log_traces[$idx]}" ]; then
      printf '[run %s/%s] diagnostic logcat:\n%s\n' "$((idx + 1))" "$perf_runs" "${diag_log_traces[$idx]}" >&2
    fi
  done
  exit 1
fi
