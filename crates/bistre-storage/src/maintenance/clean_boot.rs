//! Header-and-leaf-page-bound clean-shutdown stamp for sub-millisecond verified cold starts.

use std::fs::{File, OpenOptions};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use bistre_protocol::{BistreResult, DiagnosticKey, restrict_file_permissions};
use rusqlite::Connection;

use crate::CURRENT_SCHEMA_VERSION;
use crate::boot_snapshot::{StartupMeta, load_startup_meta};
use crate::durability::{
    FtsSecureDeleteStatus, STORAGE_DETAIL_CORRUPT, append_os_suffix, err_detail, exec_batch,
    map_sqlite_err, open_configured_writer, storage_downgrade_error,
};
use crate::maintenance::fts_repair::FtsRepairContext;
use crate::maintenance::post_boot::{
    PERIODIC_INTEGRITY_CHECK_INTERVAL_MS, StartupCheckOutcome, StartupIntegrityMode,
    is_wal_absent_or_empty,
};

const STAMP_MAGIC: u64 = 0x4249_5354_4342_0200;

/// Authoritative post-shutdown snapshot: `(startup_meta, [kv_root, events_root], kv_inline)`.
pub(crate) type CleanShutdownSnapshot = (StartupMeta, [u32; 2], bool);

struct DbHdr(File, u64, u64, u64, u32, bool);

pub(crate) fn stamp_path(db_path: &Path) -> PathBuf {
    append_os_suffix(db_path, ".clean-boot")
}

impl DbHdr {
    fn open(db_path: &Path, write: bool) -> Option<Self> {
        let Ok(mut f) = OpenOptions::new().read(true).write(write).open(db_path) else {
            return None;
        };
        let Ok(meta) = f.metadata() else { return None };
        let mut h = [0_u8; 100];
        if f.read_exact(&mut h).is_err() || &h[0..16] != b"SQLite format 3\0" {
            return None;
        }
        let ps = match u16::from_be_bytes([h[16], h[17]]) {
            1 => 65_536_u32,
            n if n >= 512 && n.is_power_of_two() => u32::from(n),
            _ => return None,
        };
        let be = |o: usize| match h.get(o..o + 4).map(TryInto::try_into) {
            Some(Ok(b)) => u64::from(u32::from_be_bytes(b)),
            _ => 0,
        };
        Some(Self(
            f,
            (be(24) << 32) | be(28),
            (be(40) << 32) | be(60),
            meta.len(),
            ps,
            h[18] == 2 && h[19] == 2,
        ))
    }

    fn hash_leaves(&mut self, roots: [u64; 2]) -> Option<u64> {
        let (pc, ps64) = (self.1 & 0xFFFF_FFFF, u64::from(self.4));
        let mut buf = vec![0_u8; usize::try_from(self.4).unwrap_or(0)];
        let mut h = 0xcbf2_9ce4_8422_2325_u64;
        for page in roots {
            let off = page.checked_sub(1)?.checked_mul(ps64)?;
            let bad = page <= 1 || page > pc || buf.is_empty() || off.checked_add(ps64)? > self.3;
            if bad
                || self.0.seek(SeekFrom::Start(off)).is_err()
                || self.0.read_exact(&mut buf).is_err()
                || buf.first() != Some(&0x0d)
            {
                return None;
            }
            h = buf
                .iter()
                .fold(h, |a, &b| (a ^ u64::from(b)).wrapping_mul(0x0100_0000_01b3));
        }
        Some(h)
    }
}

/// Captures startup metadata and `kv_meta` / `engine_events_log` root pages before closing writer.
pub(crate) fn capture_shutdown_snapshot(conn: &Connection) -> BistreResult<CleanShutdownSnapshot> {
    const SQL: &str = "SELECT (SELECT rootpage FROM sqlite_master WHERE type = 'table' AND name = 'kv_meta'), (SELECT rootpage FROM sqlite_master WHERE type = 'table' AND name = 'engine_events_log'), (SELECT COALESCE(SUM(LENGTH(key) + LENGTH(value)), 0) FROM kv_meta)";
    let meta = load_startup_meta(conn)?;
    let (kv, ev, bytes): (Option<i64>, Option<i64>, i64) = conn
        .query_row(SQL, [], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
        .map_err(map_sqlite_err)?;
    let u = |o: Option<i64>| match o.map(u32::try_from) {
        Some(Ok(n)) => n,
        _ => 0,
    };
    Ok((meta, [u(kv), u(ev)], bytes < 3_000))
}

/// Verifies header, clean-shutdown stamp, and single-leaf digests without opening SQLite.
pub(crate) fn try_verify_clean_boot(
    db_path: &Path,
    wal_clean: bool,
) -> BistreResult<Option<(StartupCheckOutcome, FtsRepairContext, u64)>> {
    let Some(mut hdr) = wal_clean.then(|| DbHdr::open(db_path, true)).flatten() else {
        return Ok(None);
    };
    let uv = u32::try_from(hdr.2 & 0xFFFF_FFFF).unwrap_or(0);
    if uv > CURRENT_SCHEMA_VERSION {
        return Err(storage_downgrade_error(uv, CURRENT_SCHEMA_VERSION));
    }
    let expected = (hdr.1 & 0xFFFF_FFFF).saturating_mul(u64::from(hdr.4));
    if expected == 0 || hdr.3 < expected {
        return Err(err_detail(
            DiagnosticKey::StorageIoError,
            format!("{STORAGE_DETAIL_CORRUPT}_truncated"),
        ));
    }
    let ok = hdr.5 && uv == CURRENT_SCHEMA_VERSION;
    Ok(verify_stamp(db_path, &mut hdr, ok))
}

fn verify_stamp(
    db_path: &Path,
    hdr: &mut DbHdr,
    ok: bool,
) -> Option<(StartupCheckOutcome, FtsRepairContext, u64)> {
    let Ok(bytes) = ok.then(|| std::fs::read(stamp_path(db_path)))? else {
        return None;
    };
    let Ok(raw): Result<[u8; 64], _> = bytes.try_into() else {
        return None;
    };
    let mut w = [0_u64; 8];
    for (dst, &chunk) in w.iter_mut().zip(raw.as_chunks::<8>().0) {
        *dst = u64::from_le_bytes(chunk);
    }
    let bits = u8::try_from(w[0] & 0xFF).unwrap_or(u8::MAX);
    if (w[0] & !0xFF) != STAMP_MAGIC
        || bits > 7
        || [w[1], w[2], w[3]] != [hdr.1, hdr.2, hdr.3]
        || hdr.hash_leaves([w[6] >> 32, w[6] & 0xFFFF_FFFF])? != w[7]
    {
        return None;
    }
    let lc = i64::from_le_bytes(w[5].to_le_bytes());
    let need_deferred_integrity = lc == i64::MIN
        || crate::now_unix_ms().saturating_sub(lc) >= PERIODIC_INTEGRITY_CHECK_INTERVAL_MS;
    Some((
        StartupCheckOutcome {
            mode: StartupIntegrityMode::CleanFastPath,
            integrity_verified: false,
            need_deferred_integrity,
            clean_shutdown_active: true,
        },
        FtsRepairContext::new(false, FtsSecureDeleteStatus::from_bits(bits)),
        w[4],
    ))
}

/// Writes the clean-shutdown stamp after `writer_conn` closes cleanly and WAL is empty.
pub(crate) fn write_clean_boot_stamp(
    db_path: &Path,
    (meta, roots, kv_inline): &CleanShutdownSnapshot,
) {
    let ok = meta.clean_shutdown
        && !meta.fts_stale
        && !meta.forensic_scrub_pending
        && *kv_inline
        && is_wal_absent_or_empty(db_path);
    let wrote = meta.cached_fts_status.filter(|_| ok).and_then(|fts| {
        let mut hdr = DbHdr::open(db_path, false)
            .filter(|h| h.5 && (h.2 & 0xFFFF_FFFF) == u64::from(CURRENT_SCHEMA_VERSION))?;
        let h = hdr.hash_leaves([u64::from(roots[0]), u64::from(roots[1])])?;
        let lc = meta.last_full_integrity_check_ms.unwrap_or(i64::MIN);
        let words = [
            STAMP_MAGIC | u64::from(fts.to_bits()),
            hdr.1,
            hdr.2,
            hdr.3,
            meta.latest_cursor,
            u64::from_le_bytes(lc.to_le_bytes()),
            (u64::from(roots[0]) << 32) | u64::from(roots[1]),
            h,
        ];
        let raw = words.map(u64::to_le_bytes);
        let path = stamp_path(db_path);
        bistre_protocol::atomic_write_bytes(&path, raw.as_flattened())
            .and_then(|()| restrict_file_permissions(&path))
            .is_ok()
            .then_some(())
    });
    if wrote.is_none() {
        remove_clean_boot_stamp(db_path);
    }
}

/// Removes `<db_path>.clean-boot` if present.
pub(crate) fn remove_clean_boot_stamp(db_path: &Path) {
    crate::maintenance::backup::remove_file_if_exists(&stamp_path(db_path), "clean_boot_stamp");
}

/// Lazily initialized writer connection slot owned by the single-writer actor.
pub(crate) struct WriterSlot {
    pub(crate) conn: Option<Connection>,
    pub(crate) lazy_sync: Option<bool>,
}

impl WriterSlot {
    pub(crate) fn ensure_open(&mut self, db_path: &Path) -> BistreResult<()> {
        if self.conn.is_none() {
            let fast = self
                .lazy_sync
                .take()
                .ok_or_else(crate::writer_poisoned_error)?;
            let conn = open_configured_writer(db_path, false)?;
            if fast {
                exec_batch(
                    &conn,
                    "PRAGMA synchronous = OFF; PRAGMA temp_store = MEMORY;",
                )?;
            }
            self.conn = Some(conn);
        }
        Ok(())
    }
}
