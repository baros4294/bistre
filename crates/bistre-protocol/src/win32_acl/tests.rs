use super::*;
use crate::atomic_io::{
    atomic_write_bytes, atomic_write_bytes_private, ensure_private_dir, restrict_file_permissions,
};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn assert_owner_only_protected_dacl(
    sddl: &str,
    user_sid: &str,
    expect_oici: bool,
) -> io::Result<()> {
    assert!(
        sddl.starts_with("D:P"),
        "expected protected DACL (D:P), got: {sddl}"
    );
    let aces: Vec<&str> = sddl
        .split('(')
        .skip(1)
        .filter_map(|part| part.strip_suffix(')'))
        .collect();
    if expect_oici {
        // NTFS may store `(A;OICI;GA;;;SID)` as a single `(A;OICI;FA;;;SID)` ACE or split it
        // into `(A;;FA;;;SID)` + `(A;OICIIO;GA;;;SID)`, yielding 2 or 4 ACEs for 2 trustees.
        assert!(
            aces.len() == 2 || aces.len() == 4,
            "expected 2 or 4 directory ACEs, got {}: {sddl}",
            aces.len()
        );
    } else {
        assert_eq!(aces.len(), 2, "expected exactly 2 file ACEs, got: {sddl}");
    }
    let mut saw_user = false;
    let mut saw_system = false;
    let mut saw_user_oici = false;
    let mut saw_system_oici = false;
    for ace in aces {
        let fields: Vec<&str> = ace.split(';').collect();
        assert_eq!(fields.len(), 6, "unexpected ACE format: {ace}");
        assert_eq!(
            fields.first().copied(),
            Some("A"),
            "expected allow ACE: {ace}"
        );
        let flags = fields.get(1).copied().unwrap_or("");
        let has_oici = flags.contains("OI") && flags.contains("CI");
        let trustee = fields.get(5).copied();
        let is_system = trustee == Some("SY");
        let canonical_trustee = match trustee {
            Some(raw) if !is_system && raw != user_sid => Some(canonicalize_sddl_trustee(raw)?),
            _ => None,
        };
        let is_user = trustee == Some(user_sid) || canonical_trustee.as_deref() == Some(user_sid);
        assert!(
            is_user || is_system,
            "unexpected trustee SID {trustee:?} (resolved {canonical_trustee:?}, expected {user_sid} or SY) in {sddl}"
        );
        if is_user {
            saw_user = true;
            saw_user_oici |= has_oici;
        } else {
            saw_system = true;
            saw_system_oici |= has_oici;
        }
    }
    assert!(saw_user, "missing current user SID {user_sid} in {sddl}");
    assert!(saw_system, "missing SYSTEM (SY) ACE in {sddl}");
    if expect_oici {
        assert!(
            saw_user_oici,
            "missing OICI inheritance flags for user SID {user_sid} in {sddl}"
        );
        assert!(
            saw_system_oici,
            "missing OICI inheritance flags for SYSTEM (SY) in {sddl}"
        );
    }
    Ok(())
}

#[test]
fn ensure_private_dir_and_file_helpers_apply_protected_owner_only_dacl() -> TestResult {
    let tmp = tempfile::tempdir()?;
    let sid = current_user_sid_string()?;

    let priv_dir = tmp.path().join("private_dir");
    ensure_private_dir(&priv_dir)?;
    let dir_sddl = read_dacl_sddl(&priv_dir)?;
    assert_owner_only_protected_dacl(&dir_sddl, &sid, true)?;

    let plain_file = priv_dir.join("plain.dat");
    atomic_write_bytes(&plain_file, b"hello")?;
    restrict_file_permissions(&plain_file)?;
    let file_sddl = read_dacl_sddl(&plain_file)?;
    assert_owner_only_protected_dacl(&file_sddl, &sid, false)?;

    let atomic_priv = priv_dir.join("secret.dat");
    atomic_write_bytes_private(&atomic_priv, b"secret")?;
    let atomic_sddl = read_dacl_sddl(&atomic_priv)?;
    assert_owner_only_protected_dacl(&atomic_sddl, &sid, false)?;
    Ok(())
}

#[test]
fn acl_helpers_reject_reparse_points_without_following() -> TestResult {
    let tmp = tempfile::tempdir()?;
    let real_dir = tmp.path().join("real_dir");
    std::fs::create_dir_all(&real_dir)?;
    let real_file = tmp.path().join("real_file.txt");
    atomic_write_bytes(&real_file, b"target")?;

    let dir_link = tmp.path().join("dir_link");
    match std::os::windows::fs::symlink_dir(&real_dir, &dir_link) {
        Ok(()) => {
            let err = ensure_private_dir(&dir_link).err();
            assert_eq!(
                err.as_ref().map(io::Error::kind),
                Some(io::ErrorKind::PermissionDenied)
            );
        }
        Err(err)
            if err.kind() == io::ErrorKind::PermissionDenied
                || err.raw_os_error() == Some(1314) => {}
        Err(err) => return Err(err.into()),
    }

    let file_link = tmp.path().join("file_link.txt");
    match std::os::windows::fs::symlink_file(&real_file, &file_link) {
        Ok(()) => {
            let err = restrict_file_permissions(&file_link).err();
            assert_eq!(
                err.as_ref().map(io::Error::kind),
                Some(io::ErrorKind::PermissionDenied)
            );
        }
        Err(err)
            if err.kind() == io::ErrorKind::PermissionDenied
                || err.raw_os_error() == Some(1314) => {}
        Err(err) => return Err(err.into()),
    }
    Ok(())
}

#[test]
fn sddl_and_path_helpers_reject_malformed_inputs() {
    let bad_flags = OwnerOnlySecurityDescriptor::from_sddl_flags("OICI;GA;;;WD)");
    assert_eq!(
        bad_flags.err().map(|e| e.kind()),
        Some(io::ErrorKind::InvalidInput)
    );

    let nul_sddl = OwnerOnlySecurityDescriptor::from_sddl("D:P\0(A;;GA;;;SY)");
    assert_eq!(
        nul_sddl.err().map(|e| e.kind()),
        Some(io::ErrorKind::InvalidInput)
    );

    let empty_sddl = OwnerOnlySecurityDescriptor::from_sddl("");
    assert_eq!(
        empty_sddl.err().map(|e| e.kind()),
        Some(io::ErrorKind::InvalidInput)
    );

    let empty_path = restrict_path_owner_only(Path::new(""));
    assert_eq!(
        empty_path.err().map(|e| e.kind()),
        Some(io::ErrorKind::InvalidInput)
    );
}
