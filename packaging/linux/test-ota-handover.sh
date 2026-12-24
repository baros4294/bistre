#!/usr/bin/env bash
# End-to-end integration test for Linux .deb/.rpm detached OTA handover and package maintainer
# scripts (prerm / %preun). Verifies:
#   1. Extracted DEBIAN/prerm from packaging/linux/build-packages.sh does not call pkill on
#      `upgrade`, and still calls `pkill -TERM -x bistre-daemon` on `remove`.
#   2. Generated RPM %preun scriptlet guards `pkill` with `[ "$1" -eq 0 ]`.
#   3. Real bistre-daemon exits cleanly before mock pkexec runs.
#   4. Detached handover helper removes staged.json and temp staging dir on pkexec exit 0,
#      preserves staged.json and removes temp staging dir on pkexec exit 126, and launches
#      the relaunch target binary in both cases.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$REPO_ROOT"

DAEMON_BIN="${BISTRE_DAEMON_BIN:-${REPO_ROOT}/target/debug/bistre-daemon}"
if [ ! -x "$DAEMON_BIN" ]; then
  echo "Building bistre-daemon..."
  CARGO_PROFILE_DEV_DEBUG=0 cargo build --locked -p bistre-daemon
fi

WORK_DIR="$(mktemp -d)"
cleanup_work() {
  if [ -n "${DAEMON_PID:-}" ] && kill -0 "$DAEMON_PID" 2>/dev/null; then
    kill -TERM "$DAEMON_PID" 2>/dev/null || true
    wait "$DAEMON_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup_work EXIT

# 1. Build a real .deb via packaging/linux/build-packages.sh (stub curl so AppImage download
#    fails fast without network retries right after dpkg-deb builds the .deb).
STAGE_DIR="${WORK_DIR}/stage"
DIST_DIR="${WORK_DIR}/dist"
STUB_BIN="${WORK_DIR}/stub-bin"
mkdir -p "$STAGE_DIR" "$DIST_DIR" "$STUB_BIN"
cp "$DAEMON_BIN" "${STAGE_DIR}/bistre-daemon"
printf '#!/bin/sh\nexit 0\n' > "${STAGE_DIR}/bistre_app"
chmod 0755 "${STAGE_DIR}/bistre_app" "${STAGE_DIR}/bistre-daemon"

cat > "${STUB_BIN}/curl" <<'STUBCURL'
#!/bin/sh
echo "FAILED: offline deb-only integration test" >&2
exit 1
STUBCURL
chmod 0755 "${STUB_BIN}/curl"

PATH="${STUB_BIN}:${PATH}" bash packaging/linux/build-packages.sh "v2.99.0" "2.99.0" "$STAGE_DIR" "$DIST_DIR" >/dev/null 2>&1 || true

DEB_FILE="${DIST_DIR}/bistre-v2.99.0-linux-x64.deb"
if [ ! -f "$DEB_FILE" ]; then
  echo "FAIL: packaging/linux/build-packages.sh did not produce ${DEB_FILE}" >&2
  exit 1
fi

# 2. Extract DEBIAN/prerm from the built .deb and verify upgrade vs remove behavior.
DEB_CTRL="${WORK_DIR}/deb-control"
dpkg-deb -e "$DEB_FILE" "$DEB_CTRL"
PRERM="${DEB_CTRL}/prerm"
test -x "$PRERM"

PKILL_LOG="${WORK_DIR}/pkill.log"
MOCK_PKILL_BIN="${WORK_DIR}/mock-pkill"
mkdir -p "$MOCK_PKILL_BIN"
cat > "${MOCK_PKILL_BIN}/pkill" <<MOCKPKILL
#!/bin/sh
printf '%s\n' "\$*" >> "${PKILL_LOG}"
exit 0
MOCKPKILL
chmod 0755 "${MOCK_PKILL_BIN}/pkill"

: > "$PKILL_LOG"
PATH="${MOCK_PKILL_BIN}:${PATH}" /bin/sh "$PRERM" upgrade
if [ -s "$PKILL_LOG" ]; then
  echo "FAIL: DEBIAN/prerm upgrade unexpectedly invoked pkill: $(cat "$PKILL_LOG")" >&2
  exit 1
fi

: > "$PKILL_LOG"
PATH="${MOCK_PKILL_BIN}:${PATH}" /bin/sh "$PRERM" remove
if ! grep -qx -- "-TERM -x bistre-daemon" "$PKILL_LOG"; then
  echo "FAIL: DEBIAN/prerm remove did not invoke 'pkill -TERM -x bistre-daemon' (got: $(cat "$PKILL_LOG"))" >&2
  exit 1
fi
echo "PASS: extracted DEBIAN/prerm skips pkill on upgrade and stops daemon on remove."

# 3. Verify generated RPM %preun scriptlet guards pkill with [ "$1" -eq 0 ].
RPM_PREUN="${WORK_DIR}/rpm-preun.sh"
python3 - <<'PY' > "$RPM_PREUN"
import pathlib, re, sys
src = pathlib.Path("packaging/linux/build-packages.sh").read_text(encoding="utf-8")
m = re.search(r"%preun\n(.*?)\n\n%post\n", src, re.S)
if not m:
    sys.exit("Could not locate %preun block in packaging/linux/build-packages.sh")
# Simulate unquoted heredoc expansion of \$1 -> $1.
body = m.group(1).replace(r"\$1", "$1")
if 'if [ "$1" -eq 0 ]' not in body:
    sys.exit('RPM %preun missing [ "$1" -eq 0 ] guard:\n' + body)
print("#!/bin/sh\nset -e\n" + body)
PY
chmod 0755 "$RPM_PREUN"

: > "$PKILL_LOG"
PATH="${MOCK_PKILL_BIN}:${PATH}" /bin/sh "$RPM_PREUN" 1
if [ -s "$PKILL_LOG" ]; then
  echo "FAIL: RPM %preun (upgrade, \$1=1) unexpectedly invoked pkill: $(cat "$PKILL_LOG")" >&2
  exit 1
fi

: > "$PKILL_LOG"
PATH="${MOCK_PKILL_BIN}:${PATH}" /bin/sh "$RPM_PREUN" 0
if ! grep -qx -- "-TERM -x bistre-daemon" "$PKILL_LOG"; then
  echo "FAIL: RPM %preun (uninstall, \$1=0) did not invoke pkill (got: $(cat "$PKILL_LOG"))" >&2
  exit 1
fi
echo "PASS: RPM %preun skips pkill on upgrade (\$1=1) and stops daemon on uninstall (\$1=0)."

# 4. Extract the exact production PACKAGE_INSTALL_HANDOVER_SCRIPT from bistre-protocol.
HELPER_SCRIPT="$(python3 - <<'PY'
import pathlib, re, sys
src = pathlib.Path("crates/bistre-protocol/src/ota_handover/mod.rs").read_text(encoding="utf-8")
m = re.search(r'pub const PACKAGE_INSTALL_HANDOVER_SCRIPT: &str = r#"(.*?)"#;', src, re.S)
if not m:
    sys.exit("Could not extract PACKAGE_INSTALL_HANDOVER_SCRIPT")
print(m.group(1), end="")
PY
)"

run_handover_scenario() {
  local label="$1"
  local pkexec_exit="$2"
  local expect_receipt="$3"

  local case_dir="${WORK_DIR}/case-${label}"
  local data_dir="${case_dir}/data"
  local stage_dir="${case_dir}/bistre-apt-test"
  local receipt="${data_dir}/ota_staging/staged.json"
  local pkexec_log="${case_dir}/pkexec.log"
  local relaunch_log="${case_dir}/relaunch.log"
  local mock_pkexec="${case_dir}/mock-pkexec"
  local mock_app="${case_dir}/mock-bistre-app"

  mkdir -p "${data_dir}/ota_staging" "$stage_dir"
  chmod 0700 "${data_dir}/ota_staging"
  cp "$DEB_FILE" "${stage_dir}/bistre.deb"
  printf '{"version":"2.99.0"}\n' > "$receipt"

  # Start a real bistre-daemon for this data_dir.
  "$DAEMON_BIN" --data-dir "$data_dir" >"${case_dir}/daemon.log" 2>&1 &
  DAEMON_PID=$!

  local tries=0
  while [ "$tries" -lt 100 ]; do
    if [ -f "${data_dir}/daemon.pid" ] && kill -0 "$DAEMON_PID" 2>/dev/null; then
      break
    fi
    sleep 0.1
    tries=$((tries + 1))
  done
  if ! kill -0 "$DAEMON_PID" 2>/dev/null; then
    echo "FAIL [${label}]: bistre-daemon failed to start" >&2
    cat "${case_dir}/daemon.log" >&2
    exit 1
  fi

  cat > "$mock_pkexec" <<MOCKPKEXEC
#!/bin/sh
set -eu
if kill -0 "${DAEMON_PID}" 2>/dev/null; then
  echo "DAEMON_STILL_ALIVE" > "${pkexec_log}"
  exit 99
fi
echo "DAEMON_EXITED_BEFORE_PKEXEC" > "${pkexec_log}"
/bin/sh "${PRERM}" upgrade
exit ${pkexec_exit}
MOCKPKEXEC
  chmod 0755 "$mock_pkexec"

  cat > "$mock_app" <<MOCKAPP
#!/bin/sh
echo "RELAUNCHED" > "${relaunch_log}"
exit 0
MOCKAPP
  chmod 0755 "$mock_app"

  # Spawn detached handover helper just like bistre-core does.
  /bin/sh -c "$HELPER_SCRIPT" \
    bistre-ota-pkg-handover \
    "$DAEMON_PID" \
    "$stage_dir" \
    "$receipt" \
    "$mock_app" \
    "$mock_pkexec" apt-get install -y "${stage_dir}/bistre.deb" &
  local helper_pid=$!

  # Simulate clean daemon exit after handover reply returns to bistre_app.
  "$DAEMON_BIN" --stop --data-dir "$data_dir" >/dev/null 2>&1
  local daemon_status=0
  wait "$DAEMON_PID" || daemon_status=$?
  DAEMON_PID=""
  if [ "$daemon_status" -ne 0 ]; then
    echo "FAIL [${label}]: bistre-daemon exited with non-zero status ${daemon_status}" >&2
    exit 1
  fi

  wait "$helper_pid"

  if [ ! -f "$pkexec_log" ] || ! grep -qx "DAEMON_EXITED_BEFORE_PKEXEC" "$pkexec_log"; then
    echo "FAIL [${label}]: mock pkexec did not observe clean daemon exit first ($(cat "$pkexec_log" 2>/dev/null || echo missing))" >&2
    exit 1
  fi

  if [ -e "$stage_dir" ]; then
    echo "FAIL [${label}]: temp staging directory ${stage_dir} was not removed" >&2
    exit 1
  fi

  if [ "$expect_receipt" = "removed" ]; then
    if [ -e "$receipt" ]; then
      echo "FAIL [${label}]: staged.json was not removed after pkexec exit 0" >&2
      exit 1
    fi
  else
    if [ ! -f "$receipt" ]; then
      echo "FAIL [${label}]: staged.json was not preserved after pkexec exit ${pkexec_exit}" >&2
      exit 1
    fi
  fi

  if [ ! -f "$relaunch_log" ] || ! grep -qx "RELAUNCHED" "$relaunch_log"; then
    echo "FAIL [${label}]: relaunch target binary was not invoked" >&2
    exit 1
  fi
  echo "PASS [${label}]: daemon exited cleanly before pkexec, staging dir removed, staged.json ${expect_receipt}, app relaunched."
}

run_handover_scenario "success-exit-0" 0 "removed"
run_handover_scenario "cancelled-exit-126" 126 "preserved"

echo "ALL Linux package OTA detached handover checks passed."
