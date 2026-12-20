//! Installs a verified staged update (Spec 10 section 3).
//!
//! Security & handover invariants (`3B-P0-4`, `A-031`, `A-104`):
//! - Delegates all pre-install signature, expiry, seal, and FD-pinned SHA-256 verification to
//!   [`super::ota_verify::verify_staged_artifact`].
//! - On Linux `AppImage`: writes `rollback.json`, keeps `$APPIMAGE.bak`, and launches a detached
//!   handover helper waiting for old app + daemon PIDs (`SIGTERM` drain) with automatic rollback
//!   on failed launch; `.bak` + receipts clear on first verified healthy boot.
//! - On Linux `.deb`: stages into randomized `0700` dir -> `O_CREAT|O_EXCL` `0644` file ->
//!   post-copy FD SHA-256 verification -> explicit `chmod 0755` for `_apt` traversal.
//! - On Linux `.rpm`: supports both DNF4 and DNF5 without `--allow-unsigned-rpm` or `--force`.

use std::path::Path;

use bistre_crypto::fs_confinement::is_path_reparse_or_symlink;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

use crate::ota::linux_pkg::reconcile_rollback_on_boot;
use crate::ota::semver_util::remove_dir_all_with_sharing_retry_sync;
use crate::ota::{OFFICIAL_RELEASE_PUBKEY_B64, detect_ownership_mode};
use crate::ota_manifest::OtaTarget;

#[cfg(not(target_os = "android"))]
use super::ota_verify::RECEIPT_FILE;
pub(crate) use super::ota_verify::pending_staged_update;
use super::ota_verify::{
    VerifiedStagedArtifact, integrity, io_error, staging_dir, verify_staged_artifact,
};

#[cfg(not(windows))]
use crate::ota::ota_stage::write_staged_receipt_record;
#[cfg(not(target_os = "android"))]
use crate::ota::semver_util::remove_file_with_sharing_retry_sync;
#[cfg(any(windows, target_os = "android"))]
use crate::ota::semver_util::rename_with_sharing_retry_sync;

#[cfg(not(any(windows, target_os = "android")))]
use crate::ota::linux_pkg::{
    DnfFlavor, ROLLBACK_RECEIPT_FILE, RollbackReceipt, RollbackState, build_appimage_handover_args,
    build_package_relaunch_handover_args, detect_dnf_flavor, package_command_for, sha256_open_file,
    stage_deb_for_apt,
};
#[cfg(not(any(windows, target_os = "android")))]
use std::path::PathBuf;

/// What happens after core hands an update over.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct StagedInstall {
    pub version: String,
    /// Android: the verified APK the app hands to the system installer. Empty on desktop,
    /// where core already started the installer and the app quits.
    pub android_apk_path: String,
}

#[cfg(windows)]
/// The Windows installer's switches: no window or prompts, close Bistre if it still runs,
/// never restart the computer, and opt into silent relaunch (`bistre.iss` gates silent relaunch
/// on `/RELAUNCH` so headless CI/enterprise installs never launch a GUI window).
const WINDOWS_SETUP_ARGS: [&str; 5] = [
    "/VERYSILENT",
    "/SUPPRESSMSGBOXES",
    "/NORESTART",
    "/FORCECLOSEAPPLICATIONS",
    "/RELAUNCH",
];

/// Removes staged files and `AppImage` `.bak` backups once the new version completes a verified
/// healthy boot (`3B-P0-4`).
pub(crate) fn clear_finished_updates(data_dir: &Path, running: &str) -> BistreResult<()> {
    let dir = staging_dir(data_dir);
    if !reconcile_rollback_on_boot(&dir, running)? {
        return Ok(());
    }
    if pending_staged_update(data_dir, running)?.is_some() {
        return Ok(());
    }
    remove_dir_all_with_sharing_retry_sync(&dir).map_err(|_| io_error("ota_staging_clear"))
}

/// Checks the staged payload again (Ed25519 + expiry + FD-pinned SHA-256) and hands it to the
/// platform installer. Blocking file work: call it off async workers. Refused while runs are active.
pub(crate) fn install_staged_update(
    data_dir: &Path,
    running: &str,
    active_runs: u32,
) -> BistreResult<StagedInstall> {
    if detect_ownership_mode() != "self_managed" {
        return Err(BistreError::new(DiagnosticKey::OtaManagedExternally));
    }
    install_staged_update_with_key(
        data_dir,
        running,
        active_runs,
        OFFICIAL_RELEASE_PUBKEY_B64,
        OtaTarget::current(),
    )
}

pub(crate) fn install_staged_update_with_key(
    data_dir: &Path,
    running: &str,
    active_runs: u32,
    release_pubkey: &str,
    target: Option<OtaTarget>,
) -> BistreResult<StagedInstall> {
    if active_runs > 0 {
        return Err(BistreError::new(DiagnosticKey::OtaActiveRunsDeferred));
    }
    let verified = verify_staged_artifact(data_dir, running, release_pubkey, target)?;
    #[cfg(target_os = "android")]
    {
        finish_android_install(data_dir, verified)
    }
    #[cfg(windows)]
    {
        finish_windows_install(data_dir, verified)
    }
    #[cfg(not(any(windows, target_os = "android")))]
    {
        finish_linux_install(data_dir, running, target, verified)
    }
}

#[cfg(target_os = "android")]
fn finish_android_install(
    data_dir: &Path,
    verified: VerifiedStagedArtifact,
) -> BistreResult<StagedInstall> {
    let VerifiedStagedArtifact {
        mut receipt,
        canon_payload,
        file,
        expected_sha,
        ..
    } = verified;
    drop(file);
    let installer = canon_payload.with_file_name("bistre.apk");
    if matches!(is_path_reparse_or_symlink(&installer), Ok(true)) {
        return Err(integrity("ota_installer_symlink"));
    }
    rename_with_sharing_retry_sync(&canon_payload, &installer)
        .map_err(|_| io_error("ota_installer_rename"))?;
    let apk = installer.to_string_lossy().into_owned();
    receipt.payload_path.clone_from(&apk);
    receipt.sha256 = expected_sha;
    receipt.reinstall = false;
    write_staged_receipt_record(data_dir, &receipt)?;
    Ok(StagedInstall {
        version: receipt.version,
        android_apk_path: apk,
    })
}

#[cfg(windows)]
fn finish_windows_install(
    data_dir: &Path,
    verified: VerifiedStagedArtifact,
) -> BistreResult<StagedInstall> {
    let VerifiedStagedArtifact {
        receipt,
        canon_payload,
        file,
    } = verified;
    drop(file);
    let installer = canon_payload.with_file_name("bistre-setup.exe");
    if matches!(is_path_reparse_or_symlink(&installer), Ok(true)) {
        return Err(integrity("ota_installer_symlink"));
    }
    rename_with_sharing_retry_sync(&canon_payload, &installer)
        .map_err(|_| io_error("ota_installer_rename"))?;
    let args: Vec<&std::ffi::OsStr> = WINDOWS_SETUP_ARGS
        .iter()
        .map(std::ffi::OsStr::new)
        .collect();
    if let Err(err) = crate::process_util::spawn_detached(&installer, &args)
        .map_err(|_| io_error("ota_installer_start"))
    {
        return match rename_with_sharing_retry_sync(&installer, &canon_payload) {
            Ok(()) => Err(err),
            Err(_) => Err(io_error("ota_installer_restore")),
        };
    }
    remove_file_with_sharing_retry_sync(&staging_dir(data_dir).join(RECEIPT_FILE))
        .map_err(|_| io_error("ota_receipt_remove"))?;
    Ok(StagedInstall {
        version: receipt.version,
        android_apk_path: String::new(),
    })
}

#[cfg(not(any(windows, target_os = "android")))]
fn collect_handover_pids(data_dir: &Path) -> Vec<u32> {
    let mut pids = vec![std::process::id()];
    if let Ok(raw) = std::fs::read_to_string(data_dir.join("daemon.pid"))
        && let Ok(pid) = raw.trim().parse::<u32>()
        && pid > 1
        && !pids.contains(&pid)
    {
        pids.push(pid);
    }
    pids
}

#[cfg(not(any(windows, target_os = "android")))]
fn finish_linux_install(
    data_dir: &Path,
    running: &str,
    target: Option<OtaTarget>,
    mut verified: VerifiedStagedArtifact,
) -> BistreResult<StagedInstall> {
    use crate::ota_manifest::LINUX_PACKAGE_DIR;
    let version = verified.receipt.version.clone();
    match target {
        Some(OtaTarget::LinuxX64) => {
            handover_linux_appimage(data_dir, running, &mut verified)?;
            Ok(StagedInstall {
                version,
                android_apk_path: String::new(),
            })
        }
        Some(OtaTarget::LinuxX64Deb) => {
            let staged_deb = stage_deb_for_apt(
                &mut verified.file,
                &verified.expected_sha,
                verified.expected_size,
                Path::new("/tmp"),
            )?;
            let install_res = install_package_pkexec(OtaTarget::LinuxX64Deb, staged_deb.deb_path());
            drop(staged_deb);
            install_res?;
            remove_file_with_sharing_retry_sync(&staging_dir(data_dir).join(RECEIPT_FILE))
                .map_err(|_| io_error("ota_receipt_remove"))?;
            spawn_linux_package_relaunch(
                data_dir,
                &Path::new(LINUX_PACKAGE_DIR).join("bistre_app"),
            )?;
            Ok(StagedInstall {
                version,
                android_apk_path: String::new(),
            })
        }
        Some(OtaTarget::LinuxX64Rpm) => {
            let staged_rpm = stage_sealed_rpm(data_dir, &mut verified)?;
            let install_res = install_package_pkexec(OtaTarget::LinuxX64Rpm, &staged_rpm);
            if let Some(parent) = staged_rpm.parent()
                && remove_dir_all_with_sharing_retry_sync(parent).is_err()
            {
                tracing::debug!("could not clean up sealed rpm staging dir");
            }
            install_res?;
            remove_file_with_sharing_retry_sync(&staging_dir(data_dir).join(RECEIPT_FILE))
                .map_err(|_| io_error("ota_receipt_remove"))?;
            spawn_linux_package_relaunch(
                data_dir,
                &Path::new(LINUX_PACKAGE_DIR).join("bistre_app"),
            )?;
            Ok(StagedInstall {
                version,
                android_apk_path: String::new(),
            })
        }
        _ => Err(BistreError::new(DiagnosticKey::OtaManagedExternally)),
    }
}

#[cfg(not(any(windows, target_os = "android")))]
fn copy_verified_fd_to_new(
    src: &mut std::fs::File,
    dst_path: &Path,
    mode: u32,
    expected_sha: &str,
    expected_size: u64,
) -> BistreResult<()> {
    use std::io::{Read as _, Seek as _, Write as _};
    use std::os::unix::fs::{OpenOptionsExt as _, PermissionsExt as _};
    if matches!(is_path_reparse_or_symlink(dst_path), Ok(true)) {
        return Err(integrity("ota_target_symlink"));
    }
    if let Err(err) = remove_file_with_sharing_retry_sync(dst_path) {
        tracing::debug!(error = %err, "could not clear previous staging target");
    }
    let mut dst = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(mode)
        .open(dst_path)
        .map_err(|_| io_error("ota_copy_create"))?;
    src.rewind().map_err(|_| io_error("ota_copy_read"))?;
    let mut buf = vec![0_u8; 64 * 1024];
    loop {
        let n = src.read(&mut buf).map_err(|_| io_error("ota_copy_read"))?;
        if n == 0 {
            break;
        }
        if let Some(chunk) = buf.get(..n) {
            dst.write_all(chunk)
                .map_err(|_| io_error("ota_copy_write"))?;
        }
    }
    dst.sync_all().map_err(|_| io_error("ota_copy_sync"))?;
    drop(dst);
    std::fs::set_permissions(dst_path, std::fs::Permissions::from_mode(mode))
        .map_err(|_| io_error("ota_copy_mode"))?;
    let mut check_fd = bistre_crypto::fs_confinement::open_file_nofollow(dst_path, false)
        .map_err(|_| integrity("ota_copy_reopen"))?;
    let (sha, size) = sha256_open_file(&mut check_fd)?;
    if sha != expected_sha || size != expected_size {
        return Err(integrity("ota_copy_digest"));
    }
    Ok(())
}

#[cfg(not(any(windows, target_os = "android")))]
fn handover_linux_appimage(
    data_dir: &Path,
    running: &str,
    verified: &mut VerifiedStagedArtifact,
) -> BistreResult<()> {
    let target = std::env::var_os("APPIMAGE")
        .map(PathBuf::from)
        .filter(|p| {
            p.is_absolute()
                && matches!(is_path_reparse_or_symlink(p), Ok(false))
                && std::fs::symlink_metadata(p).is_ok_and(|m| m.is_file())
        })
        .ok_or_else(|| BistreError::new(DiagnosticKey::OtaManagedExternally))?;
    let mut next_os = target.clone().into_os_string();
    next_os.push(".new");
    let next = PathBuf::from(next_os);
    let mut bak_os = target.clone().into_os_string();
    bak_os.push(".bak");
    let backup = PathBuf::from(bak_os);

    copy_verified_fd_to_new(
        &mut verified.file,
        &next,
        0o755,
        &verified.expected_sha,
        verified.expected_size,
    )?;

    let rollback_path = staging_dir(data_dir).join(ROLLBACK_RECEIPT_FILE);
    let rollback = RollbackReceipt {
        target_version: verified.receipt.version.clone(),
        previous_version: running.to_owned(),
        backup_path: backup.to_string_lossy().into_owned(),
        live_path: target.to_string_lossy().into_owned(),
        state: RollbackState::HandedOver,
    };
    let rollback_bytes =
        serde_json::to_vec_pretty(&rollback).map_err(|_| io_error("ota_rollback_write"))?;
    bistre_protocol::atomic_write_bytes_private(&rollback_path, &rollback_bytes)
        .map_err(|_| io_error("ota_rollback_write"))?;

    // Preserve staged.json (with reinstall=false) until first verified healthy boot.
    let mut kept = verified.receipt.clone();
    kept.reinstall = false;
    write_staged_receipt_record(data_dir, &kept)?;

    let sh = crate::process_util::resolve_trusted_system_exe("sh")
        .unwrap_or_else(|| PathBuf::from("/bin/sh"));
    let pids = collect_handover_pids(data_dir);
    let owned_args = build_appimage_handover_args(&pids, &next, &target, &backup, &rollback_path);
    let refs: Vec<&std::ffi::OsStr> = owned_args
        .iter()
        .map(std::ffi::OsString::as_os_str)
        .collect();
    crate::process_util::spawn_detached(&sh, &refs).map_err(|_| io_error("ota_relaunch"))
}

#[cfg(not(any(windows, target_os = "android")))]
fn stage_sealed_rpm(
    data_dir: &Path,
    verified: &mut VerifiedStagedArtifact,
) -> BistreResult<PathBuf> {
    let rand = bistre_crypto::fs_confinement::random_hex(16)
        .map_err(|_| io_error("ota_rpm_stage_rand"))?;
    let dir = staging_dir(data_dir).join(format!("rpm-{rand}"));
    bistre_protocol::ensure_private_dir(&dir).map_err(|_| io_error("ota_rpm_stage_dir"))?;
    let rpm_path = dir.join("bistre.rpm");
    copy_verified_fd_to_new(
        &mut verified.file,
        &rpm_path,
        0o600,
        &verified.expected_sha,
        verified.expected_size,
    )?;
    Ok(rpm_path)
}

#[cfg(not(any(windows, target_os = "android")))]
fn spawn_linux_package_relaunch(data_dir: &Path, app: &Path) -> BistreResult<()> {
    let sh = crate::process_util::resolve_trusted_system_exe("sh")
        .unwrap_or_else(|| PathBuf::from("/bin/sh"));
    let pids = collect_handover_pids(data_dir);
    let owned_args = build_package_relaunch_handover_args(&pids, app);
    let refs: Vec<&std::ffi::OsStr> = owned_args
        .iter()
        .map(std::ffi::OsString::as_os_str)
        .collect();
    crate::process_util::spawn_detached(&sh, &refs).map_err(|_| io_error("ota_relaunch"))
}

/// How long the password prompt and the package install may take together.
#[cfg(not(any(windows, target_os = "android")))]
const PACKAGE_INSTALL_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(600);

#[cfg(not(any(windows, target_os = "android")))]
fn probe_host_dnf_flavor(has_tool: impl Fn(&str) -> bool) -> Option<DnfFlavor> {
    if !has_tool("dnf") {
        return None;
    }
    let has_dnf5 = has_tool("dnf5");
    let mut cmd = crate::process_util::no_window_command("dnf");
    cmd.arg("--version");
    let out = match tokio::runtime::Handle::try_current() {
        Ok(handle) => handle.block_on(crate::process_util::run_bounded(
            cmd,
            std::time::Duration::from_secs(5),
        )),
        Err(_) => {
            return Some(if has_dnf5 {
                DnfFlavor::Dnf5
            } else {
                DnfFlavor::Dnf4
            });
        }
    };
    let stdout = match out {
        Ok(res) => String::from_utf8_lossy(&res.stdout).into_owned(),
        Err(_) => String::new(),
    };
    Some(detect_dnf_flavor(&stdout, has_dnf5))
}

#[cfg(not(any(windows, target_os = "android")))]
fn install_package_pkexec(target: OtaTarget, package: &Path) -> BistreResult<()> {
    let has_tool = |name: &str| crate::process_util::find_on_path(name).is_some();
    if !has_tool("pkexec") {
        return Err(BistreError::with_detail(
            DiagnosticKey::OtaInstallFailed,
            "pkexec_missing",
        ));
    }
    let dnf_flavor = (target == OtaTarget::LinuxX64Rpm)
        .then(|| probe_host_dnf_flavor(has_tool))
        .flatten();
    let args = package_command_for(target, package, has_tool, dnf_flavor).ok_or_else(|| {
        BistreError::with_detail(DiagnosticKey::OtaInstallFailed, "package_tool_missing")
    })?;
    let mut cmd = crate::process_util::desktop_host_command("pkexec");
    cmd.args(&args);
    let out = tokio::runtime::Handle::current().block_on(crate::process_util::run_bounded(
        cmd,
        PACKAGE_INSTALL_TIMEOUT,
    ))?;
    if out.status.success() {
        Ok(())
    } else {
        // pkexec exits 126 when the user dismissed the password prompt.
        let detail = if out.status.code() == Some(126) {
            "install_cancelled"
        } else {
            "install_failed"
        };
        Err(BistreError::with_detail(
            DiagnosticKey::OtaInstallFailed,
            detail,
        ))
    }
}

#[cfg(test)]
#[path = "ota_install_tests.rs"]
mod tests;
