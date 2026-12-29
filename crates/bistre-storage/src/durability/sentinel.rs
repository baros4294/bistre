//! Clean-shutdown `.clean` sidecar sentinel codec, SQLite header verification,
//! and sidecar permission hardening.

use std::ffi::OsString;
use std::io::Read as _;
use std::path::{Path, PathBuf};

use bistre_protocol::{
    BistreResult, DiagnosticKey, STORAGE_DETAIL_CORRUPT, atomic_write_bytes_private,
    restrict_file_permissions,
};

use super::{append_os_suffix, err_detail};

/// Suffix for the private clean-shutdown sidecar sentinel (`<db_path>.clean`).
pub const CLEAN_SHUTDOWN_SENTINEL_SUFFIX: &str = ".clean";
const CLEAN_SENTINEL_MAGIC: &[u8; 4] = b"BCN3";
const CLEAN_SENTINEL_LEN: usize = 37;
const SQLITE_HEADER_MAGIC: &[u8; 16] = b"SQLite format 3\0";
const SQLITE_HEADER_LEN: usize = 100;

/// Returns the path to the private clean-shutdown sidecar sentinel (`<db_path>.clean`).
#[must_use]
pub fn clean_shutdown_sentinel_path(db_path: &Path) -> PathBuf {
    append_os_suffix(db_path, CLEAN_SHUTDOWN_SENTINEL_SUFFIX)
}

/// Verified metadata extracted from `<db_path>.clean` and the 100-byte SQLite file header.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct CleanBootSentinel {
    pub(crate) latest_cursor: u64,
    pub(crate) fts_stale: bool,
    pub(crate) wal_mode: bool,
    pub(crate) user_version: u32,
}

/// Fingerprint of SQLite header fields that change on writes, checkpoints, or schema edits:
/// bytes 24..44 (`change_counter`, `db_size_pages`, freelist trunk/count, `schema_cookie`)
/// plus bytes 92..96 (`version_valid_for`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct DbHeaderStamp {
    header_fields: [u8; 20],
    version_valid_for: [u8; 4],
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
        out[4..24].copy_from_slice(&self.stamp.header_fields);
        out[24..28].copy_from_slice(&self.stamp.version_valid_for);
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
        let mut header_fields = [0_u8; 20];
        header_fields.copy_from_slice(&arr[4..24]);
        Some(Self {
            stamp: DbHeaderStamp {
                header_fields,
                version_valid_for: [arr[24], arr[25], arr[26], arr[27]],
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
    let mut hdr = [0_u8; SQLITE_HEADER_LEN];
    if let Err(err) = file.read_exact(&mut hdr) {
        if err.kind() == std::io::ErrorKind::UnexpectedEof {
            return Ok(None);
        }
        return Err(err);
    }
    if &hdr[..16] != SQLITE_HEADER_MAGIC {
        return Ok(None);
    }
    let mut header_fields = [0_u8; 20];
    header_fields.copy_from_slice(&hdr[24..44]);
    let stamp = DbHeaderStamp {
        header_fields,
        version_valid_for: [hdr[92], hdr[93], hdr[94], hdr[95]],
    };
    let wal_mode = hdr[18] == 2 && hdr[19] == 2;
    let user_version = u32::from_be_bytes([hdr[60], hdr[61], hdr[62], hdr[63]]);
    Ok(Some((stamp, wal_mode, user_version)))
}

/// Reads the 4-byte SQLite file change counter (bytes 24..28) from `db_path`, verifying the
/// 16-byte SQLite header magic.
#[cfg(test)]
pub(crate) fn read_sqlite_change_counter(db_path: &Path) -> std::io::Result<Option<[u8; 4]>> {
    Ok(read_db_header_info(db_path)?.map(|(stamp, _, _)| {
        [
            stamp.header_fields[0],
            stamp.header_fields[1],
            stamp.header_fields[2],
            stamp.header_fields[3],
        ]
    }))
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
    let mut buf = [0_u8; CLEAN_SENTINEL_LEN + 1];
    let n = loop {
        match file.read(&mut buf) {
            Ok(read_len) => break read_len,
            Err(err) if err.kind() == std::io::ErrorKind::Interrupted => {}
            Err(err) => {
                tracing::debug!(error = %err, "clean sentinel read failed; failing closed");
                return SentinelReadOutcome::Invalid;
            }
        }
    };
    if n != CLEAN_SENTINEL_LEN {
        return SentinelReadOutcome::Invalid;
    }
    let mut out = [0_u8; CLEAN_SENTINEL_LEN];
    out.copy_from_slice(&buf[..CLEAN_SENTINEL_LEN]);
    SentinelReadOutcome::Valid(out)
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

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    #[test]
    fn sentinel_rejects_oversized_legacy_and_truncated_files() -> TestResult {
        let dir = tempdir()?;
        let db_path = dir.path().join("sentinel_unit.sqlite");
        let sentinel = clean_shutdown_sentinel_path(&db_path);

        let mut hdr = [0_u8; SQLITE_HEADER_LEN];
        hdr[..16].copy_from_slice(SQLITE_HEADER_MAGIC);
        hdr[18] = 2;
        hdr[19] = 2;
        hdr[24..28].copy_from_slice(&42_u32.to_be_bytes());
        hdr[60..64].copy_from_slice(&1_u32.to_be_bytes());
        hdr[92..96].copy_from_slice(&42_u32.to_be_bytes());
        bistre_protocol::atomic_write_bytes(&db_path, &hdr)?;

        write_clean_shutdown_sentinel(&db_path, 77, true)?;
        let consumed = consume_clean_shutdown_sentinel(&db_path)
            .ok_or("expected valid BCN3 sentinel to be consumed")?;
        assert_eq!(consumed.latest_cursor, 77);
        assert!(consumed.fts_stale);
        assert!(consumed.wal_mode);
        assert_eq!(consumed.user_version, 1);

        // Oversized sentinel (38 bytes) must fail closed and be unlinked.
        let mut oversized = [0_u8; CLEAN_SENTINEL_LEN + 1];
        oversized[..4].copy_from_slice(CLEAN_SENTINEL_MAGIC);
        bistre_protocol::atomic_write_bytes(&sentinel, &oversized)?;
        assert!(consume_clean_shutdown_sentinel(&db_path).is_none());
        assert!(matches!(
            std::fs::symlink_metadata(&sentinel),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound
        ));

        // Legacy BCN2 magic must fail closed and be unlinked.
        let mut legacy = [0_u8; CLEAN_SENTINEL_LEN];
        legacy[..4].copy_from_slice(b"BCN2");
        bistre_protocol::atomic_write_bytes(&sentinel, &legacy)?;
        assert!(consume_clean_shutdown_sentinel(&db_path).is_none());

        // Truncated DB (< 100 bytes) must fail closed even with a sentinel present.
        write_clean_shutdown_sentinel(&db_path, 5, false)?;
        bistre_protocol::atomic_write_bytes(&db_path, &hdr[..64])?;
        assert!(consume_clean_shutdown_sentinel(&db_path).is_none());
        Ok(())
    }
}
