//! Cross-crate test-support fixtures and seeders gated behind `cfg(feature = "test-support")`.

use std::path::Path;
use std::sync::mpsc;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, lock_or_recover};
use rusqlite::params;
use uuid::Uuid;

use crate::thread_repo::exec_cached;
use crate::{CURRENT_SCHEMA_VERSION, StorageHandle, WriterLifecycle, WriterMessage, now_unix_ms};

/// Test-only snapshot of the lazy SQLite writer lifecycle.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WriterLifecycleState {
    /// No writer thread has been spawned yet.
    Pending { conn_open: bool },
    /// Writer thread is running; `deferred_open` is `true` when the idle connection was closed.
    Running { deferred_open: bool },
    /// Writer has shut down.
    Stopped,
}

/// Builds a genuine historical SQLite database at `target_version` (`1..CURRENT_SCHEMA_VERSION`).
///
/// Under unified Schema v1 (`CURRENT_SCHEMA_VERSION == 1`), no historical schema versions exist,
/// so any request returns `InvalidInput(invalid_fixture_version)`.
pub fn build_legacy_schema_fixture(_db_path: &Path, target_version: u32) -> BistreResult<()> {
    if target_version == 0 || target_version >= CURRENT_SCHEMA_VERSION {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "invalid_fixture_version",
        ));
    }
    Err(BistreError::with_detail(
        DiagnosticKey::InvalidInput,
        "invalid_fixture_version",
    ))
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

    /// Pauses the single-writer SQLite actor thread until `wait_release` returns, invoking
    /// `on_enter` once the writer thread is parked so tests can deterministically hold a
    /// SQLite write barrier during run teardown.
    pub fn hold_write_barrier_for_test(
        &self,
        on_enter: impl FnOnce() + Send + 'static,
        wait_release: impl FnOnce() + Send + 'static,
    ) -> BistreResult<()> {
        self.write(move |_conn| {
            on_enter();
            wait_release();
            Ok(())
        })
    }

    /// Returns the current lazy writer lifecycle state for regression and memory-reclaim tests.
    #[must_use]
    pub fn writer_lifecycle_state(&self) -> WriterLifecycleState {
        let running_tx = {
            let guard = lock_or_recover(&self.writer, "writer");
            match &*guard {
                WriterLifecycle::Pending { conn, .. } => {
                    return WriterLifecycleState::Pending {
                        conn_open: conn.is_some(),
                    };
                }
                WriterLifecycle::Running { tx, .. } => tx.clone(),
                WriterLifecycle::Stopped => return WriterLifecycleState::Stopped,
            }
        };
        let (reply_tx, reply_rx) = mpsc::sync_channel(1);
        if running_tx
            .send(WriterMessage::InspectDeferredOpen { reply: reply_tx })
            .is_err()
        {
            return WriterLifecycleState::Stopped;
        }
        match reply_rx.recv() {
            Ok(deferred_open) => WriterLifecycleState::Running { deferred_open },
            Err(_) => WriterLifecycleState::Stopped,
        }
    }
}
