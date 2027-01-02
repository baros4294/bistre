//! Typed portable JSON chat archive (v1) serialization and single-pass import/export.
//!
//! Included: thread title, mode, topic, pin state, full DAG `nodes` (`id`, `parent_id`, `role`,
//! `content`, and sanitized portable `provider_meta_json` with attachment references).
//! Intentionally excluded local/ephemeral tables: `agent_runs`, `run_steps`,
//! `agent_run_chunks`, `steering_queue`, `workspace_checkpoints`, `background_tasks`,
//! `engine_events_log`, `wallet_ledger`, `ota_state`, `nodes_fts*`, and opaque provider signatures.

use bistre_protocol::ThinDeserialize;
use std::collections::HashSet;
use std::path::Path;

use bistre_protocol::{BistreResult, NodeRole, ThreadMode};
use bistre_storage::{
    ImportedNodeInput, ImportedThreadInput, StorageHandle, sanitize_portable_meta,
};
use serde::Serialize;

use crate::{internal_err, invalid_input};
use bistre_platform::archive_validate::validate_collect_files_meta;

/// Permanent `ChatArchiveBundle.format_version` (locked at v1).
const CHAT_ARCHIVE_VERSION: u32 = 1;
/// Maximum JSON size accepted when importing chats or settings (`32 MiB`).
pub(crate) const MAX_IMPORT_JSON_BYTES: usize = 32 * 1024 * 1024;
/// Maximum threads accepted in a single JSON chat import (explicitly enforced; never silently truncated).
const MAX_IMPORT_THREADS: usize = 500;
/// Maximum messages per thread accepted in a single JSON chat import (never silently truncated).
const MAX_IMPORT_NODES_PER_THREAD: usize = 2_000;
/// Maximum total messages accepted across all threads in a single chat import.
const MAX_IMPORT_TOTAL_NODES: usize = 250_000;
/// Maximum threads emitted by a single JSON chat export.
const MAX_EXPORT_THREADS: usize = 2_000;
/// Maximum messages per thread emitted by a single JSON chat export.
const MAX_EXPORT_NODES_PER_THREAD: usize = 10_000;

#[derive(Debug, Serialize)]
struct ChatArchiveBundle {
    format_version: u32,
    exported_at_ms: i64,
    threads: Vec<ExportedThreadBundle>,
}

#[derive(Debug, Serialize, ThinDeserialize)]
struct ExportedThreadBundle {
    title: String,
    mode: ThreadMode,
    #[serde(default)]
    topic: String,
    #[serde(default)]
    is_pinned: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    active_head_node_id: Option<String>,
    nodes: Vec<ExportedNodeBundle>,
}

#[derive(Debug, Serialize, ThinDeserialize)]
struct ExportedNodeBundle {
    id: String,
    #[serde(default)]
    parent_id: Option<String>,
    role: NodeRole,
    content: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    provider_meta_json: Option<String>,
}

/// Strict v1 chat archive envelope parsed without DOM buffering (`format_version == 1`).
#[derive(Debug, ThinDeserialize)]
struct RawChatArchiveEnvelope {
    format_version: Option<u32>,
    exported_at_ms: Option<i64>,
    threads: Option<Vec<ExportedThreadBundle>>,
}

#[derive(ThinDeserialize)]
struct AttachmentBlobRef {
    blob_rel_path: String,
}

#[derive(ThinDeserialize)]
struct NodeMetaAttachments {
    #[thin_serde(default)]
    attachments: Vec<AttachmentBlobRef>,
}

/// Output of single-pass chat export: the serialized JSON archive and the deduplicated
/// attachment `blob_rel_path`s in deterministic encounter order.
pub(crate) struct ExportedChatsArchive {
    pub(crate) json: String,
    pub(crate) attachment_rel_paths: Vec<String>,
}

/// Output of single-pass chat archive parsing and validation, ready to stage/promote blobs
/// and commit atomically to SQLite without re-parsing `chats.json`.
pub(crate) struct PreparedChatImport {
    pub(crate) threads: Vec<ImportedThreadInput>,
    pub(crate) referenced_blobs: HashSet<String>,
}

fn collect_export_blob_paths(
    meta: Option<&str>,
    seen: &mut HashSet<String>,
    out: &mut Vec<String>,
) {
    let Some(raw) = meta else {
        return;
    };
    let Ok(parsed) = serde_json::from_str::<NodeMetaAttachments>(raw) else {
        return;
    };
    for att in parsed.attachments {
        if seen.insert(att.blob_rel_path.clone()) {
            out.push(att.blob_rel_path);
        }
    }
}

/// Exports every thread and its message tree as a portable JSON archive alongside the
/// deduplicated attachment blob paths in deterministic encounter order.
pub(crate) fn export_all_threads_with_blobs(
    storage: &StorageHandle,
) -> BistreResult<ExportedChatsArchive> {
    let threads = storage.list_threads(None)?;
    if threads.len() > MAX_EXPORT_THREADS {
        return Err(crate::tool_spill::err_export("export_thread_cap_exceeded"));
    }
    let mut exported = Vec::with_capacity(threads.len());
    let mut seen_blobs = HashSet::new();
    let mut attachment_rel_paths = Vec::new();
    for thread in threads {
        let nodes = storage.list_nodes(&thread.id)?;
        if nodes.len() > MAX_EXPORT_NODES_PER_THREAD {
            return Err(crate::tool_spill::err_export("export_node_cap_exceeded"));
        }
        let mut exported_nodes = Vec::with_capacity(nodes.len());
        for node in nodes {
            let sanitized = sanitize_portable_meta(node.provider_meta_json.as_deref());
            collect_export_blob_paths(
                sanitized.as_deref(),
                &mut seen_blobs,
                &mut attachment_rel_paths,
            );
            exported_nodes.push(ExportedNodeBundle {
                id: node.id,
                parent_id: node.parent_id,
                role: node.role,
                content: node.content,
                provider_meta_json: sanitized,
            });
        }
        exported.push(ExportedThreadBundle {
            title: thread.title,
            mode: thread.mode,
            topic: thread.topic,
            is_pinned: thread.is_pinned,
            active_head_node_id: thread.active_head_node_id,
            nodes: exported_nodes,
        });
    }
    let bundle = ChatArchiveBundle {
        format_version: CHAT_ARCHIVE_VERSION,
        exported_at_ms: crate::engine_runs::utc_now_unix_ms(),
        threads: exported,
    };
    let compact = serde_json::to_vec(&bundle).map_err(|_| internal_err("export_threads_json"))?;
    let json = bistre_protocol::indent_compact_json(&compact);
    Ok(ExportedChatsArchive {
        json,
        attachment_rel_paths,
    })
}

/// Exports every thread and its message tree as a portable JSON archive string.
#[cfg(test)]
pub(crate) fn export_all_threads_json(storage: &StorageHandle) -> BistreResult<String> {
    Ok(export_all_threads_with_blobs(storage)?.json)
}

fn parse_archive_bundles(raw_json: &str) -> BistreResult<Vec<ExportedThreadBundle>> {
    let envelope: RawChatArchiveEnvelope =
        serde_json::from_str(raw_json).map_err(|_| invalid_input("import_threads_invalid_json"))?;
    let (Some(format_version), Some(_exported_at_ms), Some(threads)) = (
        envelope.format_version,
        envelope.exported_at_ms,
        envelope.threads,
    ) else {
        return Err(invalid_input("import_threads_invalid_json"));
    };
    if format_version != CHAT_ARCHIVE_VERSION {
        return Err(invalid_input(format!(
            "import_unsupported_version:v{format_version}"
        )));
    }
    Ok(threads)
}

/// Parses and validates a chat archive JSON string in a single pass, enforcing size/count caps,
/// format version, and attachment path confinement (`D3-05`), and returning both the prepared
/// SQLite thread inputs and the set of referenced attachment blob paths.
pub(crate) fn prepare_chat_import(
    raw_json: &str,
    data_dir: Option<&Path>,
) -> BistreResult<PreparedChatImport> {
    if raw_json.len() > MAX_IMPORT_JSON_BYTES {
        return Err(invalid_input("import_too_large"));
    }
    let bundles = parse_archive_bundles(raw_json)?;
    if bundles.len() > MAX_IMPORT_THREADS {
        return Err(invalid_input("import_thread_cap_exceeded"));
    }
    let mut prepared = Vec::with_capacity(bundles.len());
    let mut referenced_blobs = HashSet::new();
    let mut total_nodes = 0_usize;
    for bundle in bundles {
        if bundle.nodes.len() > MAX_IMPORT_NODES_PER_THREAD {
            return Err(invalid_input("import_node_cap_exceeded"));
        }
        total_nodes = total_nodes.saturating_add(bundle.nodes.len());
        if total_nodes > MAX_IMPORT_TOTAL_NODES {
            return Err(invalid_input("import_too_large"));
        }
        let mut nodes = Vec::with_capacity(bundle.nodes.len());
        for node in bundle.nodes {
            validate_collect_files_meta(
                data_dir,
                node.provider_meta_json.as_deref(),
                &mut referenced_blobs,
            )?;
            nodes.push(ImportedNodeInput {
                old_id: node.id,
                parent_old_id: node.parent_id,
                role: node.role,
                content: node.content,
                provider_meta_json: sanitize_portable_meta(node.provider_meta_json.as_deref()),
            });
        }
        prepared.push(ImportedThreadInput {
            title: bundle.title,
            mode: bundle.mode,
            topic: bundle.topic,
            is_pinned: bundle.is_pinned,
            active_head_old_id: bundle.active_head_node_id,
            nodes,
        });
    }
    Ok(PreparedChatImport {
        threads: prepared,
        referenced_blobs,
    })
}

/// Commits an already-parsed and validated [`PreparedChatImport`] atomically to SQLite.
pub(crate) fn commit_prepared_chat_import(
    storage: &StorageHandle,
    prepared: PreparedChatImport,
) -> BistreResult<u32> {
    storage.import_threads_atomic(prepared.threads)
}

/// Imports threads from a `ChatArchiveBundle`, single-thread bundle, or `{thread, nodes}` JSON
/// inside one atomic SQLite transaction with explicit cap enforcement, version checking,
/// and attachment confinement (`D3-05`).
pub(crate) fn import_threads_json(storage: &StorageHandle, raw_json: &str) -> BistreResult<u32> {
    let prepared = prepare_chat_import(raw_json, storage.db_path().parent())?;
    commit_prepared_chat_import(storage, prepared)
}

#[cfg(test)]
#[path = "chat_archive_tests.rs"]
mod tests;
