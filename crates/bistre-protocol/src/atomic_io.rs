//! Shared crash-safe atomic file writer (unique sibling temp file + `sync_all` + drop-guard
//! cleanup + rename).

use std::io::{Read as _, Write as _};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

/// Bounded retry delays for transient Windows `ERROR_SHARING_VIOLATION` / AV scan locks (`D5-8`).
const SHARING_RETRY_DELAYS_MS: [u64; 5] = [20, 40, 80, 160, 320];

/// Returns `true` when `err` is a transient Windows file-sharing or pending-delete lock error.
pub fn is_transient_sharing_error(err: &std::io::Error) -> bool {
    // Win32 ERROR_SHARING_VIOLATION (32), ERROR_LOCK_VIOLATION (33), ERROR_ACCESS_DENIED (5).
    matches!(err.raw_os_error(), Some(32 | 33)) || (cfg!(windows) && err.raw_os_error() == Some(5))
}

/// Renames `src` to `dst`, retrying transient Windows sharing violations with bounded backoff.
pub fn rename_with_sharing_retry_sync(src: &Path, dst: &Path) -> std::io::Result<()> {
    let mut attempt = 0_usize;
    loop {
        match std::fs::rename(src, dst) {
            Ok(()) => return Ok(()),
            Err(err) if is_transient_sharing_error(&err) => {
                let Some(&delay_ms) = SHARING_RETRY_DELAYS_MS.get(attempt) else {
                    return Err(err);
                };
                attempt += 1;
                std::thread::park_timeout(Duration::from_millis(delay_ms));
            }
            Err(err) => return Err(err),
        }
    }
}

/// Returns a unique sibling temporary path in the same directory as `dest` so `rename` stays on
/// one filesystem and concurrent writers never collide on a fixed `.tmp` name.
pub fn unique_sibling_tmp(dest: &Path) -> PathBuf {
    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let stem = dest
        .file_name()
        .map_or_else(|| "file".into(), |n| n.to_string_lossy());
    let name = format!(".{stem}.{pid}.{seq}.tmp");
    match dest.parent() {
        Some(parent) if !parent.as_os_str().is_empty() => parent.join(name),
        _ => PathBuf::from(name),
    }
}

/// Removes a temporary file on drop unless explicitly disarmed after a successful rename.
#[derive(Debug)]
pub struct TempFileGuard {
    path: Option<PathBuf>,
}

impl TempFileGuard {
    pub const fn new(path: PathBuf) -> Self {
        Self { path: Some(path) }
    }

    pub fn disarm(&mut self) {
        self.path = None;
    }
}

impl Drop for TempFileGuard {
    fn drop(&mut self) {
        if let Some(path) = self.path.take()
            && let Err(err) = std::fs::remove_file(&path)
            && err.kind() != std::io::ErrorKind::NotFound
        {
            tracing::debug!(error = %err, "could not remove temporary file");
        }
    }
}

/// Removes a temporary directory recursively on drop.
#[derive(Debug)]
pub struct TempDirGuard(PathBuf);

impl TempDirGuard {
    pub const fn new(path: PathBuf) -> Self {
        Self(path)
    }
}

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        if let Err(err) = std::fs::remove_dir_all(&self.0)
            && err.kind() != std::io::ErrorKind::NotFound
        {
            tracing::debug!(error = %err, "could not remove temporary directory");
        }
    }
}

/// Creates a brand-new owner-only (`0o600` on Unix) file for writing (`create_new(true)`).
pub fn open_private_new_file(path: &Path) -> std::io::Result<std::fs::File> {
    let mut opts = std::fs::OpenOptions::new();
    opts.create_new(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt as _;
        opts.mode(0o600);
    }
    let file = opts.open(path)?;
    restrict_file_permissions(path)?;
    Ok(file)
}

/// Creates `dir` (and missing parents) and enforces owner-only permissions (`0o700` on Unix,
/// protected `OICI` DACL on Windows).
pub fn ensure_private_dir(dir: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    }
    #[cfg(windows)]
    {
        crate::win32_acl::restrict_path_owner_only(dir)?;
    }
    Ok(())
}

/// Enforces owner-only `0o600` file permissions on Unix.
#[cfg(unix)]
pub fn restrict_file_permissions(path: &Path) -> std::io::Result<()> {
    use std::os::unix::fs::PermissionsExt as _;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))
}

/// Enforces an owner-only protected DACL (rejecting symlinks/reparse points) on Windows.
#[cfg(windows)]
pub fn restrict_file_permissions(path: &Path) -> std::io::Result<()> {
    crate::win32_acl::restrict_path_owner_only(path)
}

/// No-op permission hook on non-Unix, non-Windows platforms.
#[cfg(not(any(unix, windows)))]
pub fn restrict_file_permissions(_path: &Path) -> std::io::Result<()> {
    Ok(())
}

/// Flushes the parent directory entry of `path` to stable storage on Unix after an atomic rename.
#[cfg(unix)]
pub fn sync_parent_dir(path: &Path) -> std::io::Result<()> {
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    std::fs::File::open(parent)?.sync_all()
}

/// No-op directory sync on non-Unix platforms (Windows NTFS rename handles directory metadata).
#[cfg(not(unix))]
pub fn sync_parent_dir(_path: &Path) -> std::io::Result<()> {
    Ok(())
}

/// Opens `path` for writing and flushes its data and metadata to stable storage (`sync_all`).
pub fn sync_file(path: &Path) -> std::io::Result<()> {
    std::fs::OpenOptions::new()
        .write(true)
        .open(path)?
        .sync_all()
}

fn write_atomic_inner(dest: &Path, bytes: &[u8], private_mode: bool) -> std::io::Result<()> {
    if let Some(parent) = dest.parent()
        && !parent.as_os_str().is_empty()
    {
        if private_mode {
            ensure_private_dir(parent)?;
        } else {
            std::fs::create_dir_all(parent)?;
        }
    }
    let tmp = unique_sibling_tmp(dest);
    let mut guard = TempFileGuard::new(tmp.clone());

    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    if private_mode {
        use std::os::unix::fs::OpenOptionsExt as _;
        opts.mode(0o600);
    }

    let mut file = opts.open(&tmp)?;
    if private_mode {
        restrict_file_permissions(&tmp)?;
    }
    file.write_all(bytes)?;
    file.sync_all()?;
    drop(file);

    rename_with_sharing_retry_sync(&tmp, dest)?;
    guard.disarm();
    sync_parent_dir(dest)?;
    Ok(())
}

/// Atomically writes `bytes` to `dest` via a unique sibling temp file, `sync_all`, and rename.
pub fn atomic_write_bytes(dest: &Path, bytes: &[u8]) -> std::io::Result<()> {
    write_atomic_inner(dest, bytes, false)
}

/// Same as [`atomic_write_bytes`], additionally restricting permissions to owner-only (`0o600` on
/// Unix, protected owner-only DACL on Windows).
pub fn atomic_write_bytes_private(dest: &Path, bytes: &[u8]) -> std::io::Result<()> {
    write_atomic_inner(dest, bytes, true)
}

/// Reads at most `max_bytes` from `path` using `File::open` and `Read::take(max_bytes + 1)` so
/// oversized, racing, or lying-metadata files (such as sysfs/procfs) cannot trigger unbounded
/// allocations. Returns `ErrorKind::InvalidData` when the file exceeds `max_bytes`.
pub fn read_bounded_bytes(path: &Path, max_bytes: usize) -> std::io::Result<Vec<u8>> {
    let file = std::fs::File::open(path)?;
    let cap = u64::try_from(max_bytes).unwrap_or(u64::MAX);
    let mut out = Vec::new();
    file.take(cap.saturating_add(1)).read_to_end(&mut out)?;
    if out.len() > max_bytes {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            format!("file exceeds {max_bytes}-byte read limit"),
        ));
    }
    Ok(out)
}

/// Reads at most `max_bytes` UTF-8 bytes from `path` via [`read_bounded_bytes`].
/// Returns `ErrorKind::InvalidData` when the file exceeds `max_bytes` or is not valid UTF-8.
pub fn read_bounded_to_string(path: &Path, max_bytes: usize) -> std::io::Result<String> {
    let bytes = read_bounded_bytes(path, max_bytes)?;
    String::from_utf8(bytes)
        .map_err(|err| std::io::Error::new(std::io::ErrorKind::InvalidData, err))
}

#[cfg(test)]
mod tests {
    use super::*;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    #[test]
    fn atomic_write_replaces_file_leaves_no_temp_sibling() -> TestResult {
        let dir = tempfile::tempdir()?;
        let dest = dir.path().join("state.json");
        atomic_write_bytes(&dest, b"v1")?;
        assert_eq!(read_bounded_bytes(&dest, 64)?, b"v1");
        atomic_write_bytes(&dest, b"v2-longer")?;
        assert_eq!(read_bounded_bytes(&dest, 64)?, b"v2-longer");
        let leftovers: Vec<_> = std::fs::read_dir(dir.path())?
            .flatten()
            .filter(|e| e.file_name().to_string_lossy().ends_with(".tmp"))
            .collect();
        assert!(leftovers.is_empty());
        sync_parent_dir(&dest)?;
        Ok(())
    }

    #[test]
    fn is_transient_sharing_error_matches_expected_os_codes() {
        assert!(is_transient_sharing_error(
            &std::io::Error::from_raw_os_error(32)
        ));
        assert!(is_transient_sharing_error(
            &std::io::Error::from_raw_os_error(33)
        ));
        assert_eq!(
            is_transient_sharing_error(&std::io::Error::from_raw_os_error(5)),
            cfg!(windows)
        );
        assert!(!is_transient_sharing_error(
            &std::io::Error::from_raw_os_error(2)
        ));
        assert!(!is_transient_sharing_error(&std::io::Error::new(
            std::io::ErrorKind::NotFound,
            "missing"
        )));
    }

    #[test]
    fn rename_sharing_retry_sync_renames_propagates_non_transient() -> TestResult {
        let dir = tempfile::tempdir()?;
        let src = dir.path().join("src.bin");
        let dst = dir.path().join("dst.bin");
        atomic_write_bytes(&src, b"payload")?;
        rename_with_sharing_retry_sync(&src, &dst)?;
        assert_eq!(read_bounded_bytes(&dst, 64)?, b"payload");
        assert_eq!(
            std::fs::metadata(&src).err().map(|e| e.kind()),
            Some(std::io::ErrorKind::NotFound)
        );

        let missing = dir.path().join("does-not-exist.bin");
        let err = rename_with_sharing_retry_sync(&missing, &dst).err();
        assert_eq!(err.map(|e| e.kind()), Some(std::io::ErrorKind::NotFound));
        Ok(())
    }

    #[test]
    fn read_bounded_enforces_exact_cap_utf8() -> TestResult {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("sample.txt");
        atomic_write_bytes(&path, b"hello")?;

        assert_eq!(read_bounded_bytes(&path, 5)?, b"hello");
        assert_eq!(read_bounded_to_string(&path, 5)?, "hello");

        let over_bytes = read_bounded_bytes(&path, 4).err();
        assert_eq!(
            over_bytes.map(|e| e.kind()),
            Some(std::io::ErrorKind::InvalidData)
        );
        let over_str = read_bounded_to_string(&path, 4).err();
        assert_eq!(
            over_str.map(|e| e.kind()),
            Some(std::io::ErrorKind::InvalidData)
        );

        let invalid_utf8 = dir.path().join("bad.bin");
        atomic_write_bytes(&invalid_utf8, &[0xff, 0xfe])?;
        assert_eq!(read_bounded_bytes(&invalid_utf8, 8)?, vec![0xff, 0xfe]);
        let bad_utf8 = read_bounded_to_string(&invalid_utf8, 8).err();
        assert_eq!(
            bad_utf8.map(|e| e.kind()),
            Some(std::io::ErrorKind::InvalidData)
        );

        let missing = dir.path().join("missing.txt");
        assert_eq!(
            read_bounded_bytes(&missing, 16).err().map(|e| e.kind()),
            Some(std::io::ErrorKind::NotFound)
        );
        Ok(())
    }
}
