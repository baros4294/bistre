mod batch_import_tests;
mod core_tests;
mod dag_tests;
mod durability_tests;
mod export_tests;
mod fts_repair_tests;
mod grounding_query_tests;
mod pool_v16_tests;
mod post_boot_tests;
mod query_plan_tests;
mod restore_tests;
mod schema_v19_tests;
mod schema_v20_tests;
mod schema_v21_tests;
mod schema_v22_tests;
mod schema_v23_tests;
mod search_filter_tests;
mod storage_invariants_tests;
mod thread_batch_tests;
mod thread_tests;
mod tool_commit_tests;
mod v19_evo01_r2_tests;
mod wallet_breakdown_tests;

use bistre_protocol::BistreResult;
use rusqlite::params;
use uuid::Uuid;

use crate::{StorageHandle, map_sqlite_err, now_unix_ms};

/// Seeds a legacy `attachments` table row directly via SQL for storage tests.
pub(super) fn seed_attachment_row(
    storage: &StorageHandle,
    thread_id: &str,
    node_id: Option<&str>,
    sha256: &str,
    storage_rel_path: &str,
    extracted_text: &str,
) -> BistreResult<String> {
    let id = Uuid::now_v7().to_string();
    let id_clone = id.clone();
    let thread_id = thread_id.to_owned();
    let node_id = node_id.map(str::to_owned);
    let sha256 = sha256.to_owned();
    let storage_rel_path = storage_rel_path.to_owned();
    let extracted_text = extracted_text.to_owned();
    let byte_len = i64::try_from(extracted_text.len()).unwrap_or(i64::MAX);
    let now = now_unix_ms();
    storage.write(move |conn| {
        conn.execute(
            "INSERT INTO attachments (
                id, thread_id, node_id, kind, filename, mime_type, byte_len, sha256, storage_rel_path, extracted_text, created_at_ms
             ) VALUES (?1, ?2, ?3, 'file', 'attachment.bin', 'application/octet-stream', ?4, ?5, ?6, ?7, ?8)",
            params![id_clone, thread_id, node_id, byte_len, sha256, storage_rel_path, extracted_text, now],
        )
        .map_err(map_sqlite_err)?;
        Ok(())
    })?;
    Ok(id)
}

/// Queries `(id, node_id)` pairs from the legacy `attachments` table for fork/cascade tests.
pub(super) fn list_attachment_ids_and_nodes(
    storage: &StorageHandle,
    thread_id: &str,
) -> BistreResult<Vec<(String, Option<String>)>> {
    let conn = storage.open_reader()?;
    crate::query_all(
        &conn,
        "SELECT id, node_id FROM attachments WHERE thread_id = ?1 ORDER BY created_at_ms ASC",
        [thread_id],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )
}
