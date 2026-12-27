//! Clean-shutdown `.clean` sidecar sentinel codec, SQLite header verification,
//! and sidecar permission hardening.

use std::ffi::OsString;
use std::io::Read as _;
use std::path::{Path, PathBuf};
use std::time::Duration;

use bistre_protocol::{
    BistreResult, DiagnosticKey, STORAGE_DETAIL_CORRUPT, atomic_write_bytes_private,
    restrict_file_permissions,
};

use super::{append_os_suffix, err_detail};

/// Suffix for the private clean-shutdown sidecar sentinel (`<db_path>.clean`).
pub const CLEAN_SHUTDOWN_SENTINEL_SUFFIX: &str = ".clean";
const CLEAN_SENTINEL_MAGIC: &[u8; 4] = b"BCN2";
const CLEAN_SENTINEL_LEN: usize = 37;
const SQLITE_HEADER_MAGIC: &[u8; 16] = b"SQLite format 3\0";

/// Returns the path to the private clean-shutdown sidecar sentinel (`<db_path>.clean`).
#[must_use]
pub fn clean_shutdown_sentinel_path(db_path: &Path) -> PathBuf {
    append_os_suffix(db_path, CLEAN_SHUTDOWN_SENTINEL_SUFFIX)
}

/// Verified metadata extracted from `<db_path>.clean` and the 64-byte SQLite file header.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct CleanBootSentinel {
    pub(crate) latest_cursor: u64,
    pub(crate) fts_stale: bool,
    pub(crate) wal_mode: bool,
    pub(crate) user_version: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct DbHeaderStamp {
    change_counter: [u8; 4],
    file_len: u64,
    mtime_secs: u64,
    mtime_nanos: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct CleanSentinelRecord {
    stamp: DbHeaderStamp,
    latest_cursor: u64,
    fts_stale: bool,
}

impl CleanSentinelRecord {
    fn encode(self) -> [u8; CLEAN_SENTINEL_LEN] {
        let mut out = [0_u8; CLEAN_SENTINEL_LEN];
        out[0..4].copy_from_slice(CLEAN_SENTINEL_MAGIC);
        out[4..8].copy_from_slice(&self.stamp.change_counter);
        out[8..16].copy_from_slice(&self.stamp.file_len.to_be_bytes());
        out[16..24].copy_from_slice(&self.stamp.mtime_secs.to_be_bytes());
        out[24..28].copy_from_slice(&self.stamp.mtime_nanos.to_be_bytes());
        out[28..36].copy_from_slice(&self.latest_cursor.to_be_bytes());
        out[36] = u8::from(self.fts_stale);
        out
    }

    fn decode(bytes: &[u8]) -> Option<Self> {
        let arr: &[u8; CLEAN_SENTINEL_LEN] = match bytes.try_into() {
            Ok(a) => a,
            Err(_) => return None,
        };
        if &arr[0..4] != CLEAN_SENTINEL_MAGIC || arr[36] > 1 {
            return None;
        }
        Some(Self {
            stamp: DbHeaderStamp {
                change_counter: [arr[4], arr[5], arr[6], arr[7]],
                file_len: u64::from_be_bytes([
                    arr[8], arr[9], arr[10], arr[11], arr[12], arr[13], arr[14], arr[15],
                ]),
                mtime_secs: u64::from_be_bytes([
                    arr[16], arr[17], arr[18], arr[19], arr[20], arr[21], arr[22], arr[23],
                ]),
                mtime_nanos: u32::from_be_bytes([arr[24], arr[25], arr[26], arr[27]]),
            },
            latest_cursor: u64::from_be_bytes([
                arr[28], arr[29], arr[30], arr[31], arr[32], arr[33], arr[34], arr[35],
            ]),
            fts_stale: arr[36] == 1,
        })
    }
}

fn read_db_header_info(db_path: &Path) -> std::io::Result<Option<(DbHeaderStamp, bool, u32)>> {
    let mut file = std::fs::File::open(db_path)?;
    let meta = file.metadata()?;
    let mut hdr = [0_u8; 64];
    if let Err(err) = file.read_exact(&mut hdr) {
        if err.kind() == std::io::ErrorKind::UnexpectedEof {
            return Ok(None);
        }
        return Err(err);
    }
    if &hdr[..16] != SQLITE_HEADER_MAGIC {
        return Ok(None);
    }
    let mtime = match meta.modified()?.duration_since(std::time::UNIX_EPOCH) {
        Ok(d) => d,
        Err(_) => Duration::ZERO,
    };
    let stamp = DbHeaderStamp {
        change_counter: [hdr[24], hdr[25], hdr[26], hdr[27]],
        file_len: meta.len(),
        mtime_secs: mtime.as_secs(),
        mtime_nanos: mtime.subsec_nanos(),
    };
    let wal_mode = hdr[18] == 2 && hdr[19] == 2;
    let user_version = u32::from_be_bytes([hdr[60], hdr[61], hdr[62], hdr[63]]);
    Ok(Some((stamp, wal_mode, user_version)))
}

/// Reads the 4-byte SQLite file change counter (bytes 24..28) from `db_path`, verifying the
/// 16-byte SQLite header magic.
#[cfg(test)]
pub(crate) fn read_sqlite_change_counter(db_path: &Path) -> std::io::Result<Option<[u8; 4]>> {
    Ok(read_db_header_info(db_path)?.map(|(stamp, _, _)| stamp.change_counter))
}

fn wal_path_is_absent_or_empty(wal_path: &Path) -> bool {
    match std::fs::metadata(wal_path) {
        Ok(meta) => meta.is_file() && meta.len() == 0,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => true,
        Err(err) => {
            tracing::debug!(error = %err, "wal stat failed during clean sentinel check");
            false
        }
    }
}

pub(crate) fn wal_is_absent_or_empty(db_path: &Path) -> bool {
    wal_path_is_absent_or_empty(&append_os_suffix(db_path, "-wal"))
}

/// Writes a private `0o600` `<db_path>.clean` sentinel recording the current 4-byte SQLite
/// file change counter (bytes 24..28), file metadata stamp, event cursor, and FTS stale flag.
pub(crate) fn write_clean_shutdown_sentinel(
    db_path: &Path,
    latest_cursor: u64,
    fts_stale: bool,
) -> BistreResult<()> {
    let (stamp, _, _) = read_db_header_info(db_path)
        .map_err(|_| err_detail(DiagnosticKey::StorageIoError, "clean_sentinel_read_header"))?
        .ok_or_else(|| err_detail(DiagnosticKey::StorageIoError, STORAGE_DETAIL_CORRUPT))?;
    let payload = CleanSentinelRecord {
        stamp,
        latest_cursor,
        fts_stale,
    }
    .encode();
    let sentinel = clean_shutdown_sentinel_path(db_path);
    atomic_write_bytes_private(&sentinel, &payload)
        .map_err(|_| err_detail(DiagnosticKey::StorageIoError, "clean_sentinel_write"))
}

/// Removes `<db_path>.clean` if present.
pub(crate) fn remove_clean_shutdown_sentinel(db_path: &Path) {
    let sentinel = clean_shutdown_sentinel_path(db_path);
    if let Err(err) = std::fs::remove_file(&sentinel)
        && err.kind() != std::io::ErrorKind::NotFound
    {
        tracing::debug!(error = %err, "clean sentinel removal skipped");
    }
}

enum SentinelReadOutcome {
    NotFound,
    Invalid,
    Valid([u8; CLEAN_SENTINEL_LEN]),
}

#[cfg(unix)]
fn read_clean_sentinel_bytes(sentinel_path: &Path) -> SentinelReadOutcome {
    use std::os::unix::fs::OpenOptionsExt as _;

    let mut file = match std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC | libc::O_NONBLOCK)
        .open(sentinel_path)
    {
        Ok(f) => f,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return SentinelReadOutcome::NotFound;
        }
        Err(err) => {
            tracing::debug!(error = %err, "clean sentinel open failed; failing closed");
            return SentinelReadOutcome::Invalid;
        }
    };
    let expected_len = u64::try_from(CLEAN_SENTINEL_LEN).unwrap_or(0);
    let meta = match file.metadata() {
        Ok(m) => m,
        Err(err) => {
            tracing::debug!(error = %err, "clean sentinel fstat failed; failing closed");
            return SentinelReadOutcome::Invalid;
        }
    };
    if !meta.is_file() || meta.len() != expected_len {
        return SentinelReadOutcome::Invalid;
    }
    let mut buf = [0_u8; CLEAN_SENTINEL_LEN];
    match file.read_exact(&mut buf) {
        Ok(()) => SentinelReadOutcome::Valid(buf),
        Err(err) => {
            tracing::debug!(error = %err, "clean sentinel read failed; failing closed");
            SentinelReadOutcome::Invalid
        }
    }
}

#[cfg(not(unix))]
fn read_clean_sentinel_bytes(sentinel_path: &Path) -> SentinelReadOutcome {
    let meta = match std::fs::symlink_metadata(sentinel_path) {
        Ok(m) => m,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return SentinelReadOutcome::NotFound;
        }
        Err(err) => {
            tracing::debug!(error = %err, "clean sentinel stat failed; failing closed");
            return SentinelReadOutcome::Invalid;
        }
    };
    let expected_len = u64::try_from(CLEAN_SENTINEL_LEN).unwrap_or(0);
    if meta.file_type().is_symlink() || !meta.is_file() || meta.len() != expected_len {
        return SentinelReadOutcome::Invalid;
    }
    let mut buf = [0_u8; CLEAN_SENTINEL_LEN];
    match std::fs::File::open(sentinel_path).and_then(|mut f| f.read_exact(&mut buf)) {
        Ok(()) => SentinelReadOutcome::Valid(buf),
        Err(err) => {
            tracing::debug!(error = %err, "clean sentinel read failed; failing closed");
            SentinelReadOutcome::Invalid
        }
    }
}

/// Reads and unlinks `<db_path>.clean` before returning, returning `Some` only when the sentinel
/// is a valid regular file, unlinking succeeds, no non-empty `-wal` file exists, and the recorded
/// SQLite header change counter and file stamp match `db_path`. Fails closed on any error.
pub(crate) fn consume_clean_shutdown_sentinel(db_path: &Path) -> Option<CleanBootSentinel> {
    let base = db_path.as_os_str();
    let mut sidecar = OsString::with_capacity(base.len() + CLEAN_SHUTDOWN_SENTINEL_SUFFIX.len());
    sidecar.push(base);
    sidecar.push(CLEAN_SHUTDOWN_SENTINEL_SUFFIX);

    let raw = match read_clean_sentinel_bytes(Path::new(&sidecar)) {
        SentinelReadOutcome::NotFound => return None,
        SentinelReadOutcome::Invalid => None,
        SentinelReadOutcome::Valid(buf) => Some(buf),
    };
    if let Err(err) = std::fs::remove_file(Path::new(&sidecar)) {
        tracing::debug!(error = %err, "clean sentinel unlink failed; failing closed");
        return None;
    }
    let expected = raw.as_ref().and_then(|b| CleanSentinelRecord::decode(b))?;

    sidecar.clear();
    sidecar.push(base);
    sidecar.push("-wal");
    if !wal_path_is_absent_or_empty(Path::new(&sidecar)) {
        return None;
    }
    match read_db_header_info(db_path) {
        Ok(Some((actual, wal_mode, user_version))) if actual == expected.stamp => {
            Some(CleanBootSentinel {
                latest_cursor: expected.latest_cursor,
                fts_stale: expected.fts_stale,
                wal_mode,
                user_version,
            })
        }
        Ok(_) => None,
        Err(err) => {
            tracing::debug!(error = %err, "sqlite header change counter read failed");
            None
        }
    }
}

/// Enforces `0o600` permissions on the SQLite DB file and its `-wal`/`-shm` sidecars.
pub(crate) fn harden_sqlite_sidecars(db_path: &Path) {
    for suffix in ["", "-wal", "-shm"] {
        if let Err(err) = restrict_file_permissions(&append_os_suffix(db_path, suffix))
            && err.kind() != std::io::ErrorKind::NotFound
        {
            tracing::warn!(error = %err, "could not harden sqlite sidecar permissions");
        }
    }
}

/// Test-only helper injecting a dangling `nodes` row with `foreign_keys = OFF` to simulate
/// latent on-disk corruption while keeping any existing `.clean` sentinel synchronized.
#[cfg(any(test, feature = "test-support"))]
pub fn inject_orphan_node_for_test(db_path: &Path) -> BistreResult<()> {
    let had_sentinel = match std::fs::symlink_metadata(clean_shutdown_sentinel_path(db_path)) {
        Ok(meta) => !meta.file_type().is_symlink() && meta.is_file(),
        Err(_) => false,
    };
    {
        let conn = super::open_writer_connection(db_path, false)?;
        conn.pragma_update(None, "foreign_keys", "OFF")
            .map_err(super::map_sqlite_err)?;
        conn.execute(
            "INSERT INTO nodes (id, thread_id, parent_id, role, content, payload_json, created_at_ms)
             VALUES ('orphan-bg', 'missing-thread', NULL, 'user', 'latent', '{\"kind\":\"message\",\"role\":\"user\",\"content\":\"latent\"}', 1)",
            [],
        )
        .map_err(super::map_sqlite_err)?;
        let _stats = super::checkpoint_truncate_checked_with_pool(&conn, 4, None)?;
    }
    if had_sentinel {
        write_clean_shutdown_sentinel(db_path, 0, false)?;
    }
    Ok(())
}
