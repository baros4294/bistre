use super::*;

const LOW_IL: u32 = 0x1000;
const MEDIUM_IL: u32 = 0x2000;
const HIGH_IL: u32 = 0x3000;

#[test]
fn owner_pipe_sddl_dacl_medium_sacl() {
    let pipe_sddl = owner_only_pipe_sddl("S-1-5-21-100-200-300-1001", "", true);
    assert!(pipe_sddl.starts_with("D:P(A;;GA;;;S-1-5-21-100-200-300-1001)(A;;GA;;;SY)"));
    assert!(pipe_sddl.ends_with("S:(ML;;NW;;;ME)"));

    let dir_sddl = owner_only_pipe_sddl("S-1-5-21-100-200-300-1001", "OICI", false);
    assert_eq!(
        dir_sddl,
        "D:P(A;OICI;GA;;;S-1-5-21-100-200-300-1001)(A;OICI;GA;;;SY)"
    );
}

#[test]
fn checked_owner_pipe_sddl_rejects_malformed_sid_and_injection() {
    assert!(is_valid_windows_sid("S-1-5-21-100-200-300-1001"));
    assert!(!is_valid_windows_sid("S-1-5-21)(A;;GA;;;WD"));
    assert!(!is_valid_windows_sid(""));
    assert!(!is_valid_windows_sid("S-1-"));
    assert!(checked_owner_only_pipe_sddl("S-1-5-21-1001", "", true).is_ok());
    assert!(checked_owner_only_pipe_sddl("S-1-5-21)(A;;GA;;;WD", "", true).is_err());
    assert!(checked_owner_only_pipe_sddl("S-1-5-21-1001", "OI;CI", false).is_err());
}

#[test]
fn peer_identity_policy_enforces_integrity_levels() {
    // Same-user Medium and High peers (including Medium-vs-High elevation pairs) are allowed.
    assert!(peer_identity_allowed(
        true,
        false,
        MEDIUM_IL,
        MIN_REQUIRED_INTEGRITY_RID
    ));
    assert!(peer_identity_allowed(
        true,
        false,
        HIGH_IL,
        MIN_REQUIRED_INTEGRITY_RID
    ));
    // Low integrity, AppContainer, and different-user peers are rejected.
    assert!(!peer_identity_allowed(
        true,
        false,
        LOW_IL,
        MIN_REQUIRED_INTEGRITY_RID
    ));
    assert!(!peer_identity_allowed(
        true,
        true,
        MEDIUM_IL,
        MIN_REQUIRED_INTEGRITY_RID
    ));
    assert!(!peer_identity_allowed(
        true,
        true,
        HIGH_IL,
        MIN_REQUIRED_INTEGRITY_RID
    ));
    assert!(!peer_identity_allowed(
        false,
        false,
        HIGH_IL,
        MIN_REQUIRED_INTEGRITY_RID
    ));
}

#[test]
fn token_info_buffer_layout_checks_bounds() -> BistreResult<()> {
    assert!(token_info_buffer_layout(0).is_err());
    assert_eq!(token_info_buffer_layout(1)?, (1, 8));
    assert_eq!(token_info_buffer_layout(8)?, (1, 8));
    assert_eq!(token_info_buffer_layout(9)?, (2, 16));
    assert_eq!(token_info_buffer_layout(MAX_TOKEN_INFO_BYTES)?, (512, 4096));
    assert!(token_info_buffer_layout(MAX_TOKEN_INFO_BYTES + 1).is_err());
    Ok(())
}

#[cfg(unix)]
#[test]
fn restrict_path_owner_only_enforces_modes_and_rejects_symlinks() -> std::io::Result<()> {
    use std::io::Write as _;
    use std::os::unix::fs::{PermissionsExt as _, symlink};

    let dir = tempfile::tempdir()?;
    let file = dir.path().join("secret.bin");
    std::fs::File::create(&file)?.write_all(b"top-secret")?;
    std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o644))?;

    let sub = dir.path().join("vault_dir");
    std::fs::create_dir(&sub)?;
    std::fs::set_permissions(&sub, std::fs::Permissions::from_mode(0o755))?;

    let target = dir.path().join("outside.txt");
    std::fs::File::create(&target)?.write_all(b"keep-perms")?;
    std::fs::set_permissions(&target, std::fs::Permissions::from_mode(0o644))?;
    let link = dir.path().join("sym.txt");
    symlink(&target, &link)?;

    assert!(restrict_path_owner_only(&file).is_ok());
    assert_eq!(
        std::fs::metadata(&file)?.permissions().mode() & 0o777,
        0o600
    );

    assert!(restrict_path_owner_only(&sub).is_ok());
    assert_eq!(std::fs::metadata(&sub)?.permissions().mode() & 0o777, 0o700);

    let sym_err = restrict_path_owner_only(&link);
    assert!(sym_err.is_err());
    assert_eq!(
        sym_err
            .as_ref()
            .err()
            .and_then(|e| e.detail_code.as_deref()),
        Some("acl_symlink_rejected")
    );
    assert_eq!(
        std::fs::metadata(&target)?.permissions().mode() & 0o777,
        0o644
    );
    Ok(())
}

#[cfg(target_os = "linux")]
#[test]
fn scm_rights_round_trip_transfers_fd_and_bounds_excess() -> std::io::Result<()> {
    use std::io::{Read as _, Seek as _, SeekFrom, Write as _};
    use std::os::fd::AsFd;
    use std::os::unix::net::UnixStream;

    let (tx, rx) = UnixStream::pair()?;
    let mut tmp = tempfile::tempfile()?;
    tmp.write_all(b"fd-payload")?;
    tmp.seek(SeekFrom::Start(0))?;

    let sent = send_unix_with_fds(tx.as_fd(), b"hi", &[tmp.as_fd()])?;
    assert_eq!(sent, 2);

    let mut buf = [0_u8; 8];
    let (n, mut fds) = recv_unix_with_fds(rx.as_fd(), &mut buf)?;
    assert_eq!(n, 2);
    assert_eq!(buf.get(..2), Some(b"hi".as_slice()));
    assert_eq!(fds.len(), 1);

    let mut received = std::fs::File::from(fds.remove(0));
    let mut payload = [0_u8; 16];
    let read_n = received.read(&mut payload)?;
    assert_eq!(payload.get(..read_n), Some(b"fd-payload".as_slice()));
    Ok(())
}
