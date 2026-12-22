//! OS-agnostic Linux package selection (DNF4/DNF5, multiarch dpkg), POSIX-safe `.deb` staging,
//! `AppImage` rollback receipt state machine, and external handover command builders (`3B-P0-4`,
//! `A-031`, `A-104`). Factored outside Linux-only `#[cfg]` gates so unit tests execute on Windows.

use std::io::{Read as _, Seek as _};
use std::path::{Path, PathBuf};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

use super::semver_util::{
    is_same_semver, is_semver_newer, remove_file_with_sharing_retry_sync,
    rename_with_sharing_retry_sync,
};

#[cfg(any(not(any(windows, target_os = "android")), test))]
use super::semver_util::remove_dir_all_with_sharing_retry_sync;
#[cfg(any(not(any(windows, target_os = "android")), test))]
use std::ffi::OsString;

/// Rollback receipt file written under `<data_dir>/ota_staging/` during `AppImage` handover.
pub(crate) const ROLLBACK_RECEIPT_FILE: &str = "rollback.json";

/// Lifecycle state recorded in [`RollbackReceipt`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum RollbackState {
    HandedOver,
    RolledBack,
}

/// Persistent rollback metadata written before swapping `$APPIMAGE` and cleared on first healthy boot.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub(crate) struct RollbackReceipt {
    pub(crate) target_version: String,
    pub(crate) previous_version: String,
    pub(crate) backup_path: String,
    pub(crate) live_path: String,
    pub(crate) state: RollbackState,
}

/// Decision produced on startup when a [`RollbackReceipt`] is present.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum BootRollbackAction {
    /// New version booted cleanly: remove `$APPIMAGE.bak` and staging receipts.
    CommitAndCleanupBackup,
    /// Previous version booted while live image is missing: restore `$APPIMAGE.bak`.
    RestoreBackup,
    /// Previous version booted after rollback (or before swap): preserve evidence / clear only stale receipt.
    KeepBackupOrRetry,
}

/// Evaluates what startup housekeeping should do with a [`RollbackReceipt`] (`3B-P0-4`).
#[must_use]
pub(crate) fn evaluate_rollback_on_boot(
    receipt: &RollbackReceipt,
    running_version: &str,
    live_exists: bool,
    backup_exists: bool,
) -> BootRollbackAction {
    let reached_target = is_same_semver(running_version, &receipt.target_version)
        || is_semver_newer(running_version, &receipt.target_version);
    if reached_target && receipt.state == RollbackState::HandedOver {
        return BootRollbackAction::CommitAndCleanupBackup;
    }
    if !live_exists && backup_exists {
        return BootRollbackAction::RestoreBackup;
    }
    BootRollbackAction::KeepBackupOrRetry
}

/// Processes any pending `rollback.json` inside `staging_dir` on boot.
/// Returns `Ok(true)` when staging may proceed with normal cleanup, or `Ok(false)` when
/// rollback state should be preserved for inspection/retry.
pub(crate) fn reconcile_rollback_on_boot(staging_dir: &Path, running: &str) -> BistreResult<bool> {
    let receipt_path = staging_dir.join(ROLLBACK_RECEIPT_FILE);
    let bytes = match std::fs::read(&receipt_path) {
        Ok(bytes) => bytes,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(true),
        Err(_) => {
            return Err(BistreError::with_detail(
                DiagnosticKey::InternalError,
                "ota_rollback_read",
            ));
        }
    };
    let receipt: RollbackReceipt = serde_json::from_slice(&bytes).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::OtaIntegrityFailed, "ota_rollback_invalid")
    })?;
    let live = PathBuf::from(&receipt.live_path);
    let backup = PathBuf::from(&receipt.backup_path);
    let live_exists = std::fs::symlink_metadata(&live).is_ok_and(|m| m.is_file());
    let backup_exists = std::fs::symlink_metadata(&backup).is_ok_and(|m| m.is_file());
    match evaluate_rollback_on_boot(&receipt, running, live_exists, backup_exists) {
        BootRollbackAction::CommitAndCleanupBackup => {
            if backup_exists
                && matches!(
                    bistre_crypto::fs_confinement::is_path_reparse_or_symlink(&backup),
                    Ok(false)
                )
                && let Err(err) = remove_file_with_sharing_retry_sync(&backup)
            {
                tracing::warn!(error = %err, "could not remove AppImage .bak after healthy boot");
            }
            if let Err(err) = remove_file_with_sharing_retry_sync(&receipt_path) {
                tracing::warn!(error = %err, "could not remove rollback receipt after healthy boot");
            }
            Ok(true)
        }
        BootRollbackAction::RestoreBackup => {
            rename_with_sharing_retry_sync(&backup, &live).map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InternalError, "ota_rollback_restore")
            })?;
            let updated = RollbackReceipt {
                state: RollbackState::RolledBack,
                ..receipt
            };
            let encoded = serde_json::to_vec_pretty(&updated).map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InternalError, "ota_rollback_write")
            })?;
            bistre_protocol::atomic_write_bytes_private(&receipt_path, &encoded).map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InternalError, "ota_rollback_write")
            })?;
            Ok(false)
        }
        BootRollbackAction::KeepBackupOrRetry => Ok(false),
    }
}

/// Matches Debian/Ubuntu single-arch (`bistre.list`) or multiarch (`bistre:amd64.list`) dpkg list names.
#[must_use]
pub(crate) fn is_bistre_dpkg_list_filename(file_name: &str) -> bool {
    file_name == "bistre.list"
        || (file_name.starts_with("bistre:")
            && file_name.len() > "bistre:.list".len()
            && file_name
                .rsplit_once('.')
                .is_some_and(|(_, ext)| ext == "list"))
}

/// Detects whether Bistre was installed via Debian/Ubuntu `dpkg`, supporting both single-arch
/// `bistre.list` and multiarch `bistre:amd64.list` / `bistre:arm64.list` files (`A-104`).
pub(crate) fn detect_dpkg_installed_in(dpkg_info_dir: &Path) -> bool {
    for candidate in ["bistre.list", "bistre:amd64.list", "bistre:arm64.list"] {
        if std::fs::symlink_metadata(dpkg_info_dir.join(candidate)).is_ok_and(|m| m.is_file()) {
            return true;
        }
    }
    let Ok(entries) = std::fs::read_dir(dpkg_info_dir) else {
        return false;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        if is_bistre_dpkg_list_filename(&name.to_string_lossy())
            && std::fs::symlink_metadata(entry.path()).is_ok_and(|m| m.is_file())
        {
            return true;
        }
    }
    false
}

/// Detected DNF major generation for RPM flag compatibility (`3B-P0-4`).
#[cfg(any(not(any(windows, target_os = "android")), test))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum DnfFlavor {
    Dnf4,
    Dnf5,
}

/// Parses `dnf --version` stdout (plus whether `dnf5` exists) into [`DnfFlavor`].
#[cfg(any(not(any(windows, target_os = "android")), test))]
#[must_use]
pub(crate) fn detect_dnf_flavor(version_stdout: &str, has_dnf5_bin: bool) -> DnfFlavor {
    let lower = version_stdout.to_ascii_lowercase();
    if lower.contains("dnf5") {
        return DnfFlavor::Dnf5;
    }
    if let Some(first) = lower.lines().find(|line| !line.trim().is_empty()) {
        let trimmed = first.trim();
        if trimmed.starts_with("5.") {
            return DnfFlavor::Dnf5;
        }
        if trimmed.starts_with("4.") {
            return DnfFlavor::Dnf4;
        }
    }
    if has_dnf5_bin {
        DnfFlavor::Dnf5
    } else {
        DnfFlavor::Dnf4
    }
}

/// Builds the `pkexec` inner package-manager command after Ed25519 + SHA-256 verification.
/// Supports both DNF4 (`--nogpgcheck`) and DNF5 (`--no-gpgchecks --setopt=gpgcheck=0`),
/// removing unsafe `--allow-unsigned-rpm` and `--force` switches (`3B-P0-4`).
#[cfg(any(not(any(windows, target_os = "android")), test))]
pub(crate) fn package_command_for(
    target: super::ota_manifest::OtaTarget,
    package: &Path,
    has_tool: impl Fn(&str) -> bool,
    dnf_flavor: Option<DnfFlavor>,
) -> Option<Vec<OsString>> {
    use super::ota_manifest::OtaTarget;
    let tool: &[&str] = match target {
        OtaTarget::LinuxX64Deb if has_tool("apt-get") => &["apt-get", "install", "-y"],
        OtaTarget::LinuxX64Rpm if has_tool("dnf5") => &[
            "dnf5",
            "install",
            "-y",
            "--no-gpgchecks",
            "--setopt=gpgcheck=0",
        ],
        OtaTarget::LinuxX64Rpm if has_tool("dnf") => match dnf_flavor {
            Some(DnfFlavor::Dnf5) => &[
                "dnf",
                "install",
                "-y",
                "--no-gpgchecks",
                "--setopt=gpgcheck=0",
            ],
            Some(DnfFlavor::Dnf4) | None => &["dnf", "install", "-y", "--nogpgcheck"],
        },
        OtaTarget::LinuxX64Rpm if has_tool("zypper") => {
            &["zypper", "--non-interactive", "--no-gpg-checks", "install"]
        }
        OtaTarget::LinuxX64Rpm if has_tool("rpm") => {
            &["rpm", "-U", "--nosignature", "--replacepkgs"]
        }
        _ => return None,
    };
    let mut args: Vec<OsString> = tool.iter().map(OsString::from).collect();
    args.push(package.as_os_str().to_owned());
    Some(args)
}

/// POSIX shell helper waiting for old app/daemon PIDs (sending `SIGTERM` after 5 s grace so
/// `bistre-daemon` drains IPC and SQLite WAL cleanly), then atomically swapping `$APPIMAGE`
/// with `$APPIMAGE.bak` preservation and automatic rollback if launching the new image fails.
#[cfg(any(not(any(windows, target_os = "android")), test))]
const APPIMAGE_HANDOVER_SCRIPT: &str = r#"set -eu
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

/// POSIX shell helper waiting for old app/daemon PIDs (with `SIGTERM` drain after 5 s grace)
/// before launching the freshly installed `/opt/bistre/bistre_app`, preventing
/// `daemon_version_mismatch` deadlocks (`3B-P0-4`).
#[cfg(any(not(any(windows, target_os = "android")), test))]
const PACKAGE_RELAUNCH_HANDOVER_SCRIPT: &str = r#"set -eu
pids="$1"; app="$2"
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
exec "$app" >/dev/null 2>&1
"#;

#[cfg(any(not(any(windows, target_os = "android")), test))]
fn format_wait_pids(pids: &[u32]) -> String {
    pids.iter()
        .filter(|&&p| p > 0)
        .map(u32::to_string)
        .collect::<Vec<_>>()
        .join(" ")
}

/// Builds `/bin/sh` positional arguments for `AppImage` atomic handover + rollback (`3B-P0-4`).
/// All paths are passed strictly as positional arguments (never interpolated into shell code).
#[cfg(any(not(any(windows, target_os = "android")), test))]
pub(crate) fn build_appimage_handover_args(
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

/// Builds `/bin/sh` positional arguments for post-package-install handover relaunch (`3B-P0-4`).
#[cfg(any(not(any(windows, target_os = "android")), test))]
pub(crate) fn build_package_relaunch_handover_args(
    wait_pids: &[u32],
    relaunch_exe: &Path,
) -> Vec<OsString> {
    vec![
        OsString::from("-c"),
        OsString::from(PACKAGE_RELAUNCH_HANDOVER_SCRIPT),
        OsString::from("bistre-ota-pkg-handover"),
        OsString::from(format_wait_pids(wait_pids)),
        relaunch_exe.as_os_str().to_owned(),
    ]
}

/// RAII owner of a freshly staged randomized `.deb` directory (`3B-P0-4`, `A-031`).
#[cfg(any(not(any(windows, target_os = "android")), test))]
#[derive(Debug)]
pub(crate) struct StagedDebDir {
    dir: PathBuf,
    deb_path: PathBuf,
}

#[cfg(any(not(any(windows, target_os = "android")), test))]
impl StagedDebDir {
    /// Absolute path of the verified `0644` staged `.deb` inside the `0755` traversal dir.
    pub(crate) fn deb_path(&self) -> &Path {
        &self.deb_path
    }

    #[cfg(test)]
    pub(crate) fn dir_path(&self) -> &Path {
        &self.dir
    }
}

#[cfg(any(not(any(windows, target_os = "android")), test))]
impl Drop for StagedDebDir {
    fn drop(&mut self) {
        if let Err(err) = remove_dir_all_with_sharing_retry_sync(&self.dir) {
            tracing::debug!(error = %err, "could not remove temporary apt staging dir");
        }
    }
}

/// Computes `(lowercase_sha256_hex, size_bytes)` directly from an already-opened `File` handle,
/// rewinding to byte 0 first so there is zero path-reopen TOCTOU (`A-031`).
pub(crate) fn sha256_open_file(file: &mut std::fs::File) -> BistreResult<(String, u64)> {
    file.rewind()
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ota_payload_read"))?;
    let mut hasher = bistre_crypto::Sha256Stream::new();
    let mut buf = vec![0_u8; 64 * 1024];
    let mut size = 0_u64;
    loop {
        let n = file.read(&mut buf).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "ota_payload_read")
        })?;
        if n == 0 {
            return Ok((hasher.finalize_hex(), size));
        }
        if let Some(chunk) = buf.get(..n) {
            hasher.update(chunk);
        }
        size = size.saturating_add(u64::try_from(n).unwrap_or(u64::MAX));
    }
}

/// Stages a verified `.deb` payload into a freshly created randomized directory under `parent_tmp`:
/// 1. `mkdir` randomized directory at `0700` (fails if pre-existing).
/// 2. Create `bistre.deb` with `O_CREAT | O_EXCL` (`create_new`) at mode `0644`.
/// 3. Copy bytes directly from the verified open `source_file` FD and `sync_all`.
/// 4. Re-open staged `.deb` via `O_NOFOLLOW`, verify link count == 1 and post-copy SHA-256 + size.
/// 5. Explicitly `chmod 0755` the randomized directory so `_apt` can traverse without `EACCES`.
#[cfg(any(not(any(windows, target_os = "android")), test))]
pub(crate) fn stage_deb_for_apt(
    source_file: &mut std::fs::File,
    expected_sha256: &str,
    expected_size: u64,
    parent_tmp: &Path,
) -> BistreResult<StagedDebDir> {
    use std::io::Write as _;
    let io_err = |d: &'static str| BistreError::with_detail(DiagnosticKey::InternalError, d);
    let integrity =
        |d: &'static str| BistreError::with_detail(DiagnosticKey::OtaIntegrityFailed, d);

    let rand =
        bistre_crypto::fs_confinement::random_hex(16).map_err(|_| io_err("ota_deb_stage_rand"))?;
    let dir = parent_tmp.join(format!("bistre-apt-{rand}"));
    let builder = {
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt as _;
            let mut b = std::fs::DirBuilder::new();
            b.mode(0o700);
            b
        }
        #[cfg(not(unix))]
        {
            std::fs::DirBuilder::new()
        }
    };
    builder
        .create(&dir)
        .map_err(|_| io_err("ota_deb_stage_dir"))?;
    let deb_path = dir.join("bistre.deb");
    let staged = StagedDebDir {
        dir: dir.clone(),
        deb_path: deb_path.clone(),
    };

    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt as _;
        opts.mode(0o644);
    }
    let mut dst = opts
        .open(&deb_path)
        .map_err(|_| io_err("ota_deb_stage_create"))?;
    source_file
        .rewind()
        .map_err(|_| io_err("ota_deb_stage_copy"))?;
    let mut buf = vec![0_u8; 64 * 1024];
    loop {
        let n = source_file
            .read(&mut buf)
            .map_err(|_| io_err("ota_deb_stage_copy"))?;
        if n == 0 {
            break;
        }
        if let Some(chunk) = buf.get(..n) {
            dst.write_all(chunk)
                .map_err(|_| io_err("ota_deb_stage_copy"))?;
        }
    }
    dst.sync_all().map_err(|_| io_err("ota_deb_stage_sync"))?;
    drop(dst);

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::set_permissions(&deb_path, std::fs::Permissions::from_mode(0o644))
            .map_err(|_| io_err("ota_deb_stage_chmod"))?;
    }

    // Re-open with O_NOFOLLOW and verify post-copy digest, size, and single link before chmod 0755.
    let mut check_fd = bistre_crypto::fs_confinement::open_file_nofollow(&deb_path, false)
        .map_err(|_| integrity("ota_deb_stage_reopen"))?;
    match bistre_crypto::fs_confinement::file_link_count(&check_fd) {
        Ok(1) => {}
        _ => return Err(integrity("ota_deb_stage_hardlink")),
    }
    let (actual_sha, actual_size) = sha256_open_file(&mut check_fd)?;
    drop(check_fd);
    if actual_sha != expected_sha256 || actual_size != expected_size {
        return Err(integrity("ota_deb_stage_digest"));
    }

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o755))
            .map_err(|_| io_err("ota_deb_dir_chmod"))?;
    }
    Ok(staged)
}
