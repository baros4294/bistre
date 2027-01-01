//! Unit tests for `ota_install.rs` and `linux_pkg.rs` (OS-agnostic so they run on Windows & Linux).

use std::path::PathBuf;

use super::*;
use crate::StagedUpdateReceipt;
use crate::linux_pkg::{
    BootRollbackAction, DnfFlavor, ROLLBACK_RECEIPT_FILE, RollbackReceipt, RollbackState,
    detect_dnf_flavor, detect_dpkg_installed_in, evaluate_rollback_on_boot,
    is_bistre_dpkg_list_filename, package_command_for, stage_deb_for_apt,
};
use crate::ota_verify::RECEIPT_FILE;
use crate::test_fixtures::FIXTURE_PK;
use bistre_protocol::ota_handover::{
    build_appimage_handover_args, build_package_install_handover_args,
};

struct NoopHost;
impl OtaProcessHost for NoopHost {
    fn spawn_detached(&self, _: &Path, _: &[&std::ffi::OsStr]) -> std::io::Result<()> {
        Ok(())
    }
    fn resolve_trusted_system_exe(&self, _: &str) -> Option<PathBuf> {
        None
    }
    fn find_on_path(&self, _: &str) -> Option<PathBuf> {
        None
    }
    fn probe_dnf_version(&self) -> Option<String> {
        None
    }
}

type TestResult<T = ()> = Result<T, Box<dyn std::error::Error>>;

const INSTALL_PAYLOAD: &[u8] = b"signed bytes";
const FIXTURE_INSTALL_V2: &str = r#"{"format":2,"semver":"2.0.0","track":"track_b","release_notes":"Install test","expires_at_unix_ms":4102444800000,"targets":{"android-arm64":{"url":"https://example.invalid/bistre-v2.0.0-android-arm64.bin","sha256":"d6eade346b42f707c1684aa3d3c029ab0809164b8b878fcccf56fe1d83b3dc1d","size_bytes":12},"linux-x64":{"url":"https://example.invalid/bistre-v2.0.0-linux-x64.bin","sha256":"d6eade346b42f707c1684aa3d3c029ab0809164b8b878fcccf56fe1d83b3dc1d","size_bytes":12},"linux-x64-deb":{"url":"https://example.invalid/bistre-v2.0.0-linux-x64-deb.bin","sha256":"d6eade346b42f707c1684aa3d3c029ab0809164b8b878fcccf56fe1d83b3dc1d","size_bytes":12},"linux-x64-rpm":{"url":"https://example.invalid/bistre-v2.0.0-linux-x64-rpm.bin","sha256":"d6eade346b42f707c1684aa3d3c029ab0809164b8b878fcccf56fe1d83b3dc1d","size_bytes":12},"windows-x64":{"url":"https://example.invalid/bistre-v2.0.0-windows-x64.bin","sha256":"d6eade346b42f707c1684aa3d3c029ab0809164b8b878fcccf56fe1d83b3dc1d","size_bytes":12}}}"#;
const FIXTURE_INSTALL_V2_SIG: &str = "untrusted comment: bistre test fixture\n\
RURCGXoOUYgzzeZqSQFGXi8SYHm8ZS1LjRPcjdbRE98oWwmfF7d/lpWzwx6dr+pQw9i37F840j9RTrj0ZGSxJfY8vShFYFHh1Ao=\n\
trusted comment: timestamp:0\tfile:manifest.json\tprehashed\n\
yTiJ1cajPxCZoOtd9veFhmGMi7Cnkii7Yk9rkSs/0nLQwgrw7S+QdqGLOt3O7Vd8sWuyLUK8EvNLnP0UJwlZBA==\n";
const FIXTURE_INSTALL_V2_EXPIRED: &str = r#"{"format":2,"semver":"2.0.0","track":"track_b","release_notes":"Expired install test","expires_at_unix_ms":1000000000000,"targets":{"android-arm64":{"url":"https://example.invalid/bistre-v2.0.0-android-arm64.bin","sha256":"d6eade346b42f707c1684aa3d3c029ab0809164b8b878fcccf56fe1d83b3dc1d","size_bytes":12},"linux-x64":{"url":"https://example.invalid/bistre-v2.0.0-linux-x64.bin","sha256":"d6eade346b42f707c1684aa3d3c029ab0809164b8b878fcccf56fe1d83b3dc1d","size_bytes":12},"linux-x64-deb":{"url":"https://example.invalid/bistre-v2.0.0-linux-x64-deb.bin","sha256":"d6eade346b42f707c1684aa3d3c029ab0809164b8b878fcccf56fe1d83b3dc1d","size_bytes":12},"linux-x64-rpm":{"url":"https://example.invalid/bistre-v2.0.0-linux-x64-rpm.bin","sha256":"d6eade346b42f707c1684aa3d3c029ab0809164b8b878fcccf56fe1d83b3dc1d","size_bytes":12},"windows-x64":{"url":"https://example.invalid/bistre-v2.0.0-windows-x64.bin","sha256":"d6eade346b42f707c1684aa3d3c029ab0809164b8b878fcccf56fe1d83b3dc1d","size_bytes":12}}}"#;
const FIXTURE_INSTALL_V2_EXPIRED_SIG: &str = "untrusted comment: bistre test fixture\n\
RURCGXoOUYgzzUUno6O9Pl6g+MJmwQujpeCCFifQJ5LdoRVfqpyZbkgR8W3c8a0TOFyEdWVpSN3bzcH42f36Q4Nh9g2QOWW0sA4=\n\
trusted comment: timestamp:0\tfile:manifest.json\tprehashed\n\
gJX2PyahlBuo2l1xDASOJm3QNKqBsbFwkx3WxXeDfguEEixJI7lhbBbDTGuvxSFhHYq2rfDWLHx9WC6cZ2dsAg==\n";

fn stage_with_manifest(
    dir: &Path,
    version: &str,
    reinstall: bool,
    body: &[u8],
    manifest_json: &str,
    manifest_sig: &str,
) -> TestResult<PathBuf> {
    let root = staging_dir(dir);
    bistre_protocol::ensure_private_dir(&root)?;
    let slot = root.join(version);
    bistre_protocol::ensure_private_dir(&slot)?;
    let payload = slot.join("payload.bin");
    bistre_protocol::atomic_write_bytes_private(&payload, body)?;
    let receipt = StagedUpdateReceipt {
        version: version.to_owned(),
        payload_path: payload.to_string_lossy().into_owned(),
        sha256: bistre_crypto::sha256_hex(body),
        reinstall,
        manifest_json: manifest_json.to_owned(),
        manifest_sig: manifest_sig.to_owned(),
    };
    bistre_protocol::atomic_write_bytes_private(
        &root.join(RECEIPT_FILE),
        &serde_json::to_vec(&receipt)?,
    )?;
    Ok(payload)
}

#[test]
fn only_a_newer_or_reinstall_receipt_is_pending() -> TestResult {
    let dir = tempfile::tempdir()?;
    assert_eq!(pending_staged_update(dir.path(), "1.0.0")?, None);
    stage_with_manifest(dir.path(), "1.1.0", false, b"new", "", "")?;
    assert!(pending_staged_update(dir.path(), "1.0.0")?.is_some());
    assert_eq!(pending_staged_update(dir.path(), "1.1.0")?, None);
    stage_with_manifest(dir.path(), "1.1.0", true, b"same", "", "")?;
    assert!(pending_staged_update(dir.path(), "1.1.0")?.is_some());
    clear_finished_updates(dir.path(), "1.2.0")?;
    assert!(std::fs::symlink_metadata(staging_dir(dir.path())).is_err());
    Ok(())
}

#[test]
fn unsigned_or_tampered_staged_receipt_payload_fail_closed() -> TestResult {
    let dir = tempfile::tempdir()?;
    // 1. Unsigned staged.json must never be trusted before privileged install.
    stage_with_manifest(dir.path(), "2.0.0", false, INSTALL_PAYLOAD, "", "")?;
    let unsigned = verify_staged_artifact(
        dir.path(),
        "1.0.0",
        FIXTURE_PK,
        Some(OtaTarget::LinuxX64Deb),
    );
    assert_eq!(
        unsigned.err().map(|e| e.key),
        Some(DiagnosticKey::CryptoSignatureInvalid)
    );

    // 2. Signed manifest + active runs must defer.
    let payload = stage_with_manifest(
        dir.path(),
        "2.0.0",
        false,
        INSTALL_PAYLOAD,
        FIXTURE_INSTALL_V2,
        FIXTURE_INSTALL_V2_SIG,
    )?;
    assert_eq!(
        install_staged_update_with_key(
            &NoopHost,
            dir.path(),
            "1.0.0",
            1,
            FIXTURE_PK,
            Some(OtaTarget::LinuxX64Deb)
        )
        .err()
        .map(|e| e.key),
        Some(DiagnosticKey::OtaActiveRunsDeferred)
    );

    // 3. Valid signed manifest + genuine payload verifies cleanly over open FD.
    let verified = verify_staged_artifact(
        dir.path(),
        "1.0.0",
        FIXTURE_PK,
        Some(OtaTarget::LinuxX64Deb),
    )?;
    assert_eq!(verified.receipt.version, "2.0.0");
    drop(verified);

    // 4. Tampered payload after staging is rejected.
    bistre_protocol::atomic_write_bytes_private(&payload, b"tampered-bin")?;
    let err = verify_staged_artifact(
        dir.path(),
        "1.0.0",
        FIXTURE_PK,
        Some(OtaTarget::LinuxX64Deb),
    )
    .err()
    .ok_or("tampered payload must fail")?;
    assert_eq!(err.key, DiagnosticKey::OtaIntegrityFailed);
    assert_eq!(err.detail_code.as_deref(), Some("ota_payload_changed"));
    Ok(())
}

#[test]
fn expired_signed_manifest_is_rejected_at_install_time() -> TestResult {
    let dir = tempfile::tempdir()?;
    stage_with_manifest(
        dir.path(),
        "2.0.0",
        false,
        INSTALL_PAYLOAD,
        FIXTURE_INSTALL_V2_EXPIRED,
        FIXTURE_INSTALL_V2_EXPIRED_SIG,
    )?;
    let err = verify_staged_artifact(
        dir.path(),
        "1.0.0",
        FIXTURE_PK,
        Some(OtaTarget::LinuxX64Deb),
    )
    .err()
    .ok_or("expired manifest must be rejected at install time")?;
    assert_eq!(err.key, DiagnosticKey::OtaIntegrityFailed);
    assert_eq!(err.detail_code.as_deref(), Some("ota_manifest_expired"));
    Ok(())
}

#[test]
fn dnf4_dnf5_zypper_rpm_apt_commands_omit_unsafe_flags() {
    let pkg = Path::new("/tmp/bistre-apt-123/bistre.rpm");
    let strings = |target, tools: &[&str], flavor| -> Vec<String> {
        package_command_for(target, pkg, |t| tools.contains(&t), flavor)
            .unwrap_or_default()
            .into_iter()
            .map(|s| s.to_string_lossy().into_owned())
            .collect()
    };

    assert_eq!(
        detect_dnf_flavor("dnf5 version 5.2.8.1\n", false),
        DnfFlavor::Dnf5
    );
    assert_eq!(detect_dnf_flavor("5.2.6.2\n", false), DnfFlavor::Dnf5);
    assert_eq!(
        detect_dnf_flavor("4.19.2\n  Installed: dnf-0:4.19.2\n", false),
        DnfFlavor::Dnf4
    );

    let apt = strings(OtaTarget::LinuxX64Deb, &["apt-get", "rpm"], None);
    assert_eq!(apt.first().map(String::as_str), Some("apt-get"));
    assert_eq!(
        apt.last().map(String::as_str),
        Some("/tmp/bistre-apt-123/bistre.rpm")
    );

    let dnf4 = strings(
        OtaTarget::LinuxX64Rpm,
        &["dnf", "rpm"],
        Some(DnfFlavor::Dnf4),
    );
    assert!(dnf4.iter().any(|a| a == "--nogpgcheck"));

    let dnf5 = strings(
        OtaTarget::LinuxX64Rpm,
        &["dnf", "rpm"],
        Some(DnfFlavor::Dnf5),
    );
    assert!(dnf5.iter().any(|a| a == "--no-gpgchecks"));
    assert!(dnf5.iter().any(|a| a == "--setopt=gpgcheck=0"));

    let dnf5_bin = strings(OtaTarget::LinuxX64Rpm, &["dnf5", "dnf"], None);
    assert_eq!(dnf5_bin.first().map(String::as_str), Some("dnf5"));

    let zypper = strings(OtaTarget::LinuxX64Rpm, &["zypper", "rpm"], None);
    assert_eq!(zypper.first().map(String::as_str), Some("zypper"));
    assert!(!zypper.iter().any(|a| a == "--allow-unsigned-rpm"));

    let rpm = strings(OtaTarget::LinuxX64Rpm, &["rpm"], None);
    assert_eq!(rpm.first().map(String::as_str), Some("rpm"));
    assert!(!rpm.iter().any(|a| a == "--force"));
    assert!(package_command_for(OtaTarget::LinuxX64, pkg, |_| true, None).is_none());
}

#[test]
fn multiarch_dpkg_detection_finds_arch_qualified_list_files() -> TestResult {
    assert!(is_bistre_dpkg_list_filename("bistre.list"));
    assert!(is_bistre_dpkg_list_filename("bistre:amd64.list"));
    assert!(is_bistre_dpkg_list_filename("bistre:arm64.list"));
    assert!(!is_bistre_dpkg_list_filename("bistre:.list"));
    assert!(!is_bistre_dpkg_list_filename("other.list"));
    assert!(!is_bistre_dpkg_list_filename("bistre-extra.list"));

    let dir = tempfile::tempdir()?;
    assert!(!detect_dpkg_installed_in(dir.path()));
    bistre_protocol::atomic_write_bytes(&dir.path().join("other.list"), b"/usr/bin/other\n")?;
    assert!(!detect_dpkg_installed_in(dir.path()));
    bistre_protocol::atomic_write_bytes(
        &dir.path().join("bistre.list"),
        b"/opt/bistre/bistre_app\n",
    )?;
    assert!(detect_dpkg_installed_in(dir.path()));
    std::fs::remove_file(dir.path().join("bistre.list"))?;

    // Windows NTFS forbids `:` in filenames, so colon-qualified multiarch fs checks run on Unix.
    #[cfg(unix)]
    {
        bistre_protocol::atomic_write_bytes(
            &dir.path().join("bistre:amd64.list"),
            b"/opt/bistre/bistre_app\n",
        )?;
        assert!(detect_dpkg_installed_in(dir.path()));
        std::fs::remove_file(dir.path().join("bistre:amd64.list"))?;
        bistre_protocol::atomic_write_bytes(
            &dir.path().join("bistre:arm64.list"),
            b"/opt/bistre/bistre_app\n",
        )?;
        assert!(detect_dpkg_installed_in(dir.path()));
    }
    Ok(())
}

#[test]
fn rollback_receipt_state_machine_healthy_boot_cleanup() -> TestResult {
    let dir = tempfile::tempdir()?;
    let live = dir.path().join("Bistre.AppImage");
    let bak = dir.path().join("Bistre.AppImage.bak");
    bistre_protocol::atomic_write_bytes(&live, b"v2-image")?;
    bistre_protocol::atomic_write_bytes(&bak, b"v1-image")?;

    let receipt = RollbackReceipt {
        target_version: "2.0.0".to_owned(),
        previous_version: "1.0.0".to_owned(),
        backup_path: bak.to_string_lossy().into_owned(),
        live_path: live.to_string_lossy().into_owned(),
        state: RollbackState::HandedOver,
    };
    assert_eq!(
        evaluate_rollback_on_boot(&receipt, "2.0.0", true, true),
        BootRollbackAction::CommitAndCleanupBackup
    );
    assert_eq!(
        evaluate_rollback_on_boot(&receipt, "1.0.0", false, true),
        BootRollbackAction::RestoreBackup
    );
    assert_eq!(
        evaluate_rollback_on_boot(&receipt, "1.0.0", true, true),
        BootRollbackAction::KeepBackupOrRetry
    );

    let stage_root = staging_dir(dir.path());
    bistre_protocol::ensure_private_dir(&stage_root)?;
    bistre_protocol::atomic_write_bytes_private(
        &stage_root.join(ROLLBACK_RECEIPT_FILE),
        &serde_json::to_vec(&receipt)?,
    )?;
    // Booting as 1.0.0 preserves the rollback receipt and .bak.
    clear_finished_updates(dir.path(), "1.0.0")?;
    assert!(std::fs::symlink_metadata(&bak).is_ok());
    // Booting cleanly as 2.0.0 removes .bak and staging directory.
    clear_finished_updates(dir.path(), "2.0.0")?;
    assert!(std::fs::symlink_metadata(&bak).is_err());
    assert!(std::fs::symlink_metadata(&stage_root).is_err());
    Ok(())
}

#[test]
fn deb_staging_verifies_digest_cleans_up_on_drop() -> TestResult {
    let dir = tempfile::tempdir()?;
    let src_path = dir.path().join("payload.bin");
    bistre_protocol::atomic_write_bytes(&src_path, INSTALL_PAYLOAD)?;
    let expected_sha = bistre_crypto::sha256_hex(INSTALL_PAYLOAD);

    let mut src = std::fs::File::open(&src_path)?;
    let staged = stage_deb_for_apt(
        &mut src,
        &expected_sha,
        INSTALL_PAYLOAD.len() as u64,
        dir.path(),
    )?;
    let staged_dir = staged.dir_path().to_path_buf();
    assert!(std::fs::symlink_metadata(staged.deb_path())?.is_file());
    assert_eq!(
        bistre_protocol::read_bounded_bytes(staged.deb_path(), 16 * 1024 * 1024)?,
        INSTALL_PAYLOAD
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        assert_eq!(
            std::fs::symlink_metadata(&staged_dir)?.permissions().mode() & 0o777,
            0o755
        );
        assert_eq!(
            std::fs::symlink_metadata(staged.deb_path())?
                .permissions()
                .mode()
                & 0o777,
            0o644
        );
    }

    // Mismatched digest fails closed and cleans up the randomized directory.
    let bad = stage_deb_for_apt(
        &mut src,
        &"0".repeat(64),
        INSTALL_PAYLOAD.len() as u64,
        dir.path(),
    );
    assert_eq!(
        bad.err().map(|e| e.key),
        Some(DiagnosticKey::OtaIntegrityFailed)
    );

    drop(staged);
    assert!(std::fs::symlink_metadata(&staged_dir).is_err());

    // Disarming transfers cleanup ownership to the detached handover helper.
    let disarmed = stage_deb_for_apt(
        &mut src,
        &expected_sha,
        INSTALL_PAYLOAD.len() as u64,
        dir.path(),
    )?;
    let disarmed_dir = disarmed.dir_path().to_path_buf();
    disarmed.disarm_cleanup();
    assert!(std::fs::symlink_metadata(&disarmed_dir)?.is_dir());
    Ok(())
}

#[test]
fn handover_scripts_pass_paths_strictly_as_positional_args() {
    let app_args = build_appimage_handover_args(
        &[101, 202],
        Path::new("/opt/app with spaces/Bistre.AppImage.new"),
        Path::new("/opt/app with spaces/Bistre.AppImage"),
        Path::new("/opt/app with spaces/Bistre.AppImage.bak"),
        Path::new("/tmp/rollback.json"),
    );
    assert_eq!(app_args.first().and_then(|s| s.to_str()), Some("-c"));
    assert_eq!(app_args.get(3).and_then(|s| s.to_str()), Some("101 202"));
    assert!(
        app_args
            .get(1)
            .and_then(|s| s.to_str())
            .is_some_and(|script| script.contains("kill -TERM") && script.contains("\"$backup\""))
    );
    let cmd = vec![
        std::ffi::OsString::from("/usr/bin/pkexec"),
        std::ffi::OsString::from("apt-get"),
        std::ffi::OsString::from("install"),
        std::ffi::OsString::from("-y"),
        std::ffi::OsString::from("/tmp/bistre-apt-123/bistre.deb"),
    ];
    let pkg_args = build_package_install_handover_args(
        &[303],
        Path::new("/tmp/bistre-apt-123"),
        Path::new("/data/ota_staging/staged.json"),
        Path::new("/opt/bistre/bistre_app"),
        &cmd,
    );
    assert_eq!(pkg_args.get(3).and_then(|s| s.to_str()), Some("303"));
    assert_eq!(
        pkg_args.get(4).and_then(|s| s.to_str()),
        Some("/tmp/bistre-apt-123")
    );
    assert_eq!(
        pkg_args.get(5).and_then(|s| s.to_str()),
        Some("/data/ota_staging/staged.json")
    );
    assert_eq!(
        pkg_args.get(6).and_then(|s| s.to_str()),
        Some("/opt/bistre/bistre_app")
    );
    assert_eq!(
        pkg_args.get(7).and_then(|s| s.to_str()),
        Some("/usr/bin/pkexec")
    );
}

#[cfg(not(any(windows, target_os = "android")))]
#[test]
fn copy_verified_fd_to_new_removes_dst_on_digest_mismatch() -> TestResult {
    let dir = tempfile::tempdir()?;
    let src_path = dir.path().join("src.bin");
    let dst_path = dir.path().join("dst.new");
    bistre_protocol::atomic_write_bytes(&src_path, INSTALL_PAYLOAD)?;
    let mut src = std::fs::File::open(&src_path)?;

    let err = copy_verified_fd_to_new(
        &mut src,
        &dst_path,
        0o600,
        &"0".repeat(64),
        INSTALL_PAYLOAD.len() as u64,
    )
    .err()
    .ok_or("digest mismatch must fail closed")?;
    assert_eq!(err.key, DiagnosticKey::OtaIntegrityFailed);
    assert_eq!(err.detail_code.as_deref(), Some("ota_copy_digest"));
    assert!(std::fs::symlink_metadata(&dst_path).is_err());
    Ok(())
}

#[cfg(windows)]
#[test]
fn windows_ota_setup_args_opt_into_silent_relaunch() {
    assert!(WINDOWS_SETUP_ARGS.contains(&"/VERYSILENT"));
    assert!(WINDOWS_SETUP_ARGS.contains(&"/NORESTART"));
    assert!(WINDOWS_SETUP_ARGS.contains(&"/RELAUNCH"));
}

#[test]
fn android_ota_finish_install_renames_to_apk_and_supports_permission_retry() -> TestResult {
    let dir = tempfile::tempdir()?;
    stage_with_manifest(
        dir.path(),
        "2.0.0",
        false,
        INSTALL_PAYLOAD,
        FIXTURE_INSTALL_V2,
        FIXTURE_INSTALL_V2_SIG,
    )?;

    let verified_first = verify_staged_artifact(
        dir.path(),
        "1.0.0",
        FIXTURE_PK,
        Some(OtaTarget::AndroidArm64),
    )?;
    let first = finish_android_install(&NoopHost, dir.path(), verified_first)?;
    assert_eq!(first.version, "2.0.0");
    assert!(first.android_apk_path.ends_with("bistre.apk"));
    assert_eq!(
        bistre_protocol::read_bounded_bytes(Path::new(&first.android_apk_path), 1024)?,
        INSTALL_PAYLOAD
    );

    // Retry install tap after granting Android unknown-sources permission must re-verify
    // the already-renamed `bistre.apk` without failing on self-rename.
    let verified_retry = verify_staged_artifact(
        dir.path(),
        "1.0.0",
        FIXTURE_PK,
        Some(OtaTarget::AndroidArm64),
    )?;
    let retry = finish_android_install(&NoopHost, dir.path(), verified_retry)?;
    assert_eq!(retry, first);
    Ok(())
}
