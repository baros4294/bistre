//! Pure POSIX `/bin/sh` handover argument builders for Linux `AppImage` and `.deb`/`.rpm` OTA
//! installs. All paths and command arguments are passed strictly as positional arguments without
//! shell interpolation.

use std::ffi::OsString;
use std::path::Path;

/// What happens after OTA hands an update over to the platform installer.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, crate::ThinDeserialize)]
pub struct StagedInstall {
    pub version: String,
    /// Android: the verified APK the app hands to the system installer. Empty on desktop,
    /// where core already started the installer and the app quits.
    pub android_apk_path: String,
}

/// POSIX shell helper waiting for old app/daemon PIDs (sending `SIGTERM` after 5 s grace so
/// `bistre-daemon` drains IPC and SQLite WAL cleanly), then atomically swapping `$APPIMAGE`
/// with `$APPIMAGE.bak` preservation and automatic rollback if launching the new image fails.
pub const APPIMAGE_HANDOVER_SCRIPT: &str = r#"set -eu
pids="$1"; next="$2"; target="$3"; backup="$4"; receipt="$5"
i=0
while [ "$i" -lt 75 ]; do
  alive=0
  for p in $pids; do
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
      alive=1
      if [ "$i" -eq 25 ]; then kill -TERM "$p" 2>/dev/null || true; fi
    fi
  done
  [ "$alive" -eq 0 ] && break
  sleep 0.2
  i=$((i + 1))
done
mv -f -- "$target" "$backup"
if ! mv -f -- "$next" "$target"; then
  mv -f -- "$backup" "$target" || true
  exit 1
fi
chmod 0755 -- "$target" || true
"$target" >/dev/null 2>&1 &
new_pid=$!
sleep 2
if ! kill -0 "$new_pid" 2>/dev/null; then
  if ! wait "$new_pid"; then
    mv -f -- "$backup" "$target" || true
    rm -f -- "$receipt" || true
    "$target" >/dev/null 2>&1 &
    exit 1
  fi
fi
"#;

/// POSIX shell helper waiting for old app/daemon PIDs (sending `SIGTERM` after 5 s grace) before
/// running privileged `pkexec` package installation, removing `staged.json` only on exit 0,
/// cleaning up the temporary staging directory on every exit path, and relaunching Bistre.
pub const PACKAGE_INSTALL_HANDOVER_SCRIPT: &str = r#"set -eu
pids="$1"; stage_dir="$2"; receipt="$3"; app="$4"
shift 4
cleanup() { [ -n "$stage_dir" ] && rm -rf -- "$stage_dir" 2>/dev/null || true; }
trap cleanup EXIT
trap 'cleanup; exit 129' HUP
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM
i=0
while [ "$i" -lt 75 ]; do
  alive=0
  for p in $pids; do
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
      alive=1
      if [ "$i" -eq 25 ]; then kill -TERM "$p" 2>/dev/null || true; fi
    fi
  done
  [ "$alive" -eq 0 ] && break
  sleep 0.2
  i=$((i + 1))
done
if [ "$#" -gt 0 ] && "$@"; then
  [ -n "$receipt" ] && rm -f -- "$receipt" || true
fi
cleanup
trap - EXIT HUP INT TERM
exec "$app" >/dev/null 2>&1
"#;

fn format_wait_pids(pids: &[u32]) -> String {
    pids.iter()
        .filter(|&&p| p > 0)
        .map(u32::to_string)
        .collect::<Vec<_>>()
        .join(" ")
}

/// Builds `/bin/sh` positional arguments for `AppImage` atomic handover + rollback.
/// All paths are passed strictly as positional arguments (never interpolated into shell code).
#[must_use]
pub fn build_appimage_handover_args(
    wait_pids: &[u32],
    next_path: &Path,
    target_path: &Path,
    backup_path: &Path,
    rollback_receipt: &Path,
) -> Vec<OsString> {
    vec![
        OsString::from("-c"),
        OsString::from(APPIMAGE_HANDOVER_SCRIPT),
        OsString::from("bistre-ota-appimage-handover"),
        OsString::from(format_wait_pids(wait_pids)),
        next_path.as_os_str().to_owned(),
        target_path.as_os_str().to_owned(),
        backup_path.as_os_str().to_owned(),
        rollback_receipt.as_os_str().to_owned(),
    ]
}

/// Builds `/bin/sh` positional arguments for detached Linux `.deb`/`.rpm` installation, staging
/// directory cleanup, conditional `staged.json` removal, and app relaunch.
/// All paths and package-manager arguments are passed strictly as positional arguments.
#[must_use]
pub fn build_package_install_handover_args(
    wait_pids: &[u32],
    staging_dir: &Path,
    receipt_path: &Path,
    relaunch_exe: &Path,
    install_cmd: &[OsString],
) -> Vec<OsString> {
    let mut args = Vec::with_capacity(install_cmd.len().saturating_add(7));
    args.push(OsString::from("-c"));
    args.push(OsString::from(PACKAGE_INSTALL_HANDOVER_SCRIPT));
    args.push(OsString::from("bistre-ota-pkg-handover"));
    args.push(OsString::from(format_wait_pids(wait_pids)));
    args.push(staging_dir.as_os_str().to_owned());
    args.push(receipt_path.as_os_str().to_owned());
    args.push(relaunch_exe.as_os_str().to_owned());
    args.extend(install_cmd.iter().cloned());
    args
}

#[cfg(test)]
#[path = "ota_handover_tests.rs"]
mod tests;
