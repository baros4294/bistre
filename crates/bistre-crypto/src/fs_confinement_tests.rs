//! Red-team filesystem confinement and no-follow regression tests.

use std::io::{self, Write as _};
use std::path::Path;

use super::{ConfinedOpen, open_confined, rename_noreplace};
#[cfg(unix)]
use super::{open_regular_file_nofollow, resolve_confined_dir, unlink_confined_file};

fn write_test_file(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let mut file = std::fs::File::create(path)?;
    file.write_all(bytes)
}

#[test]
fn open_confined_rejects_traversal_nul_components() -> io::Result<()> {
    let dir = tempfile::tempdir()?;
    write_test_file(&dir.path().join("ok.txt"), b"ok")?;

    for bad in [
        "",
        ".",
        "../ok.txt",
        "sub/../../ok.txt",
        "/etc/passwd",
        "a\0b",
    ] {
        let err = open_confined(dir.path(), Path::new(bad), ConfinedOpen::Read);
        assert!(err.is_err(), "expected rejection for {bad:?}");
    }
    let (_file, verified) = open_confined(dir.path(), Path::new("./ok.txt"), ConfinedOpen::Read)?;
    assert_eq!(verified, Path::new("ok.txt"));
    Ok(())
}

#[cfg(unix)]
#[test]
fn unlink_confined_file_rejects_symlinks_directories() -> io::Result<()> {
    use std::os::unix::fs::symlink;

    let root = tempfile::tempdir()?;
    let outside = tempfile::tempdir()?;
    let secret = outside.path().join("secret.txt");
    write_test_file(&secret, b"keep")?;

    let link_file = root.path().join("link.txt");
    symlink(&secret, &link_file)?;
    let link_dir = root.path().join("escape_dir");
    symlink(outside.path(), &link_dir)?;
    let sub = root.path().join("sub");
    std::fs::create_dir(&sub)?;
    write_test_file(&sub.join("target.txt"), b"remove-me")?;

    assert!(unlink_confined_file(root.path(), Path::new("link.txt")).is_err());
    assert!(unlink_confined_file(root.path(), Path::new("escape_dir/secret.txt")).is_err());
    assert!(unlink_confined_file(root.path(), Path::new("sub")).is_err());
    assert!(std::fs::symlink_metadata(&secret).is_ok());

    unlink_confined_file(root.path(), Path::new("sub/target.txt"))?;
    assert!(std::fs::symlink_metadata(sub.join("target.txt")).is_err());
    Ok(())
}

#[test]
fn rename_noreplace_refuses_overwrite_preserves_destination() -> io::Result<()> {
    let dir = tempfile::tempdir()?;
    let src = dir.path().join("src.txt");
    let dst = dir.path().join("dst.txt");
    let fresh = dir.path().join("fresh.txt");
    write_test_file(&src, b"new-data")?;
    write_test_file(&dst, b"existing-data")?;

    assert!(rename_noreplace(&src, &dst).is_err());
    assert_eq!(
        bistre_protocol::read_bounded_bytes(&dst, 16 * 1024 * 1024)?,
        b"existing-data"
    );
    assert!(std::fs::symlink_metadata(&src).is_ok());

    rename_noreplace(&src, &fresh)?;
    assert!(std::fs::symlink_metadata(&src).is_err());
    assert_eq!(
        bistre_protocol::read_bounded_bytes(&fresh, 16 * 1024 * 1024)?,
        b"new-data"
    );
    Ok(())
}

#[cfg(unix)]
#[test]
fn open_regular_file_nofollow_rejects_symlink_directory_without() -> io::Result<()> {
    use std::os::unix::fs::symlink;

    let dir = tempfile::tempdir()?;
    let real = dir.path().join("real.bin");
    write_test_file(&real, b"hello")?;
    let link = dir.path().join("link.bin");
    symlink(&real, &link)?;
    let sub = dir.path().join("subdir");
    std::fs::create_dir(&sub)?;

    let sym_err = open_regular_file_nofollow(&link);
    assert!(sym_err.is_err());
    assert_eq!(
        sym_err
            .as_ref()
            .err()
            .and_then(|e| e.detail_code.as_deref()),
        Some("sync_att_symlink")
    );

    let dir_err = open_regular_file_nofollow(&sub);
    assert!(dir_err.is_err());
    assert_eq!(
        dir_err
            .as_ref()
            .err()
            .and_then(|e| e.detail_code.as_deref()),
        Some("sync_att_not_file")
    );

    let (_f, len) =
        open_regular_file_nofollow(&real).map_err(|e| io::Error::other(e.to_string()))?;
    assert_eq!(len, 5);
    Ok(())
}

#[cfg(unix)]
#[test]
fn resolve_confined_dir_rejects_parent_escape_internal_symlink() -> io::Result<()> {
    use std::os::unix::fs::symlink;

    let root = tempfile::tempdir()?;
    let sub = root.path().join("sub");
    std::fs::create_dir(&sub)?;
    symlink(&sub, root.path().join("alias"))?;

    assert!(resolve_confined_dir(root.path(), Path::new("alias")).is_err());
    assert!(resolve_confined_dir(root.path(), Path::new("../")).is_err());
    let same = resolve_confined_dir(root.path(), Path::new("."))?;
    assert_eq!(same, std::fs::canonicalize(root.path())?);
    Ok(())
}

#[test]
fn open_confined_rejects_unc_device_backslash_ads_paths() -> io::Result<()> {
    let dir = tempfile::tempdir()?;
    write_test_file(&dir.path().join("ok.txt"), b"ok")?;

    for bad_rel in [
        r"..\ok.txt",
        r"sub\..\..\ok.txt",
        r"\\server\share\file.txt",
        "//server/share/file.txt",
        r"\\.\PhysicalDrive0",
        r"\\?\UNC\server\share\file.txt",
        "ok.txt:hidden_stream",
        "C:ok.txt",
    ] {
        let err = open_confined(dir.path(), Path::new(bad_rel), ConfinedOpen::Read);
        assert!(err.is_err(), "expected rejection for rel {bad_rel:?}");
    }

    for bad_root in [
        "//server/share",
        r"\\server\share",
        r"\\.\PhysicalDrive0",
        r"\\?\UNC\server\share",
    ] {
        let err = open_confined(Path::new(bad_root), Path::new("ok.txt"), ConfinedOpen::Read);
        assert!(err.is_err(), "expected rejection for root {bad_root:?}");
    }
    Ok(())
}

#[cfg(unix)]
#[test]
fn open_confined_rejects_symlink_leaf_symlink_parent_escape() -> io::Result<()> {
    use std::os::unix::fs::symlink;

    let root = tempfile::tempdir()?;
    let outside = tempfile::tempdir()?;
    let secret = outside.path().join("secret.txt");
    write_test_file(&secret, b"classified")?;

    symlink(&secret, root.path().join("leaf_link.txt"))?;
    symlink(outside.path(), root.path().join("dir_link"))?;

    assert!(open_confined(root.path(), Path::new("leaf_link.txt"), ConfinedOpen::Read).is_err());
    assert!(
        open_confined(
            root.path(),
            Path::new("dir_link/secret.txt"),
            ConfinedOpen::Read
        )
        .is_err()
    );
    assert!(
        open_confined(
            root.path(),
            Path::new("dir_link/new.txt"),
            ConfinedOpen::CreateNew { private: true }
        )
        .is_err()
    );
    assert!(std::fs::symlink_metadata(outside.path().join("new.txt")).is_err());
    Ok(())
}

#[test]
fn normalize_windows_verbatim_handles_drive_unc_unix_paths() {
    use std::path::PathBuf;

    let unix = PathBuf::from("/tmp/bistre/workspace");
    assert_eq!(super::normalize_windows_verbatim(unix.clone()), unix);

    let verbatim_drive = PathBuf::from(r"\\?\C:\Users\bistre\vault");
    let norm_drive = super::normalize_windows_verbatim(verbatim_drive);
    if cfg!(windows) {
        assert_eq!(norm_drive, PathBuf::from(r"C:\Users\bistre\vault"));
    } else {
        assert_eq!(norm_drive, PathBuf::from(r"\\?\C:\Users\bistre\vault"));
    }
}
