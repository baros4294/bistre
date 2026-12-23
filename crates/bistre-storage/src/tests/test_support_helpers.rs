//! Cross-crate test-support fixtures and seeders gated behind `cfg(any(test, feature = "test-support"))`.

use std::path::Path;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use rusqlite::params;
use uuid::Uuid;

use crate::schema::{apply_migration_step, ensure_default_workspace};
use crate::thread_repo::exec_cached;
use crate::{CURRENT_SCHEMA_VERSION, StorageHandle, durability, map_sqlite_err, now_unix_ms};

/// Builds a genuine historical SQLite database at `target_version` (`1..CURRENT_SCHEMA_VERSION`)
/// by running the real Expand-Contract steps `0..target_version` and stamping `PRAGMA user_version`.
pub fn build_legacy_schema_fixture(db_path: &Path, target_version: u32) -> BistreResult<()> {
    if target_version == 0 || target_version >= CURRENT_SCHEMA_VERSION {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "invalid_fixture_version",
        ));
    }
    let mut conn = durability::open_configured_writer(db_path, true)?;
    let tx = durability::immediate_tx(&mut conn)?;
    for from_version in 0..target_version {
        apply_migration_step(&tx, from_version)?;
    }
    tx.pragma_update(None, "user_version", target_version)
        .map_err(map_sqlite_err)?;
    tx.commit().map_err(map_sqlite_err)?;
    ensure_default_workspace(&conn)?;
    Ok(())
}

impl StorageHandle {
    /// Seeds a legacy `attachments` table row directly via SQL for cross-crate storage tests.
    pub fn seed_legacy_attachment_for_test(
        &self,
        thread_id: &str,
        sha256: &str,
        storage_rel_path: &str,
        extracted_text: &str,
    ) -> BistreResult<()> {
        let id = Uuid::now_v7().to_string();
        let thread_id = thread_id.to_owned();
        let sha256 = sha256.to_owned();
        let storage_rel_path = storage_rel_path.to_owned();
        let extracted_text = extracted_text.to_owned();
        let byte_len = i64::try_from(extracted_text.len()).unwrap_or(i64::MAX);
        let now = now_unix_ms();
        self.write(move |conn| {
            exec_cached(
                conn,
                "INSERT INTO attachments (id, thread_id, node_id, kind, filename, mime_type, byte_len, sha256, storage_rel_path, extracted_text, created_at_ms) VALUES (?1, ?2, NULL, 'file', 'attachment.bin', 'application/octet-stream', ?3, ?4, ?5, ?6, ?7)",
                params![id, thread_id, byte_len, sha256, storage_rel_path, extracted_text, now],
            )
            .map(|_| ())
        })
    }

    /// Reads full legacy `attachments` rows (`(count, total_bytes)`) via SQL for projection benchmarks.
    pub fn read_legacy_attachments_bytes_for_test(
        &self,
        thread_id: &str,
    ) -> BistreResult<(usize, usize)> {
        let rows = crate::query_all(
            &*self.open_reader()?,
            "SELECT id, thread_id, node_id, kind, filename, mime_type, byte_len, sha256, storage_rel_path, extracted_text, created_at_ms FROM attachments WHERE thread_id = ?1 ORDER BY created_at_ms ASC",
            [thread_id],
            |r| {
                Ok(r.get::<_, String>(7)?.len()
                    + r.get::<_, String>(8)?.len()
                    + r.get::<_, String>(9)?.len())
            },
        )?;
        Ok((rows.len(), rows.into_iter().sum()))
    }
}
