//! Data-directory Storage & File Manager plus safe Export/Import for chats and settings.
//!
//! Invariants:
//! - Every path stays strictly inside `data_dir` (zero path traversal, zero UNC paths).
//! - Live SQLite files (`bistre.db*`) and vault key material (`vault*`) are marked non-deletable.
//! - Imported settings pass through fail-closed sanitization (never smuggling workspace/shell/MCP
//!   or UNC paths from untrusted exports).

use std::collections::HashSet;
use std::path::Path;
use std::time::UNIX_EPOCH;

use bistre_protocol::{
    AppSettings, BistreError, BistreResult, DiagnosticKey, NodeRole, StorageFileEntry, ThreadMode,
};
use bistre_storage::{
    ImportedNodeInput, ImportedThreadInput, StorageHandle, sanitize_portable_meta,
};
use serde::{Deserialize, Serialize};

use crate::attachments::parse_node_attachments;
use crate::net::is_windows_unc_path;

/// Maximum files listed in the Storage File Manager to keep UI snappy.
const MAX_LISTED_FILES: usize = 512;
/// Maximum JSON size accepted when importing chats or settings (`32 MiB`).
pub(crate) const MAX_IMPORT_JSON_BYTES: usize = 32 * 1024 * 1024;
/// Maximum threads accepted in a single JSON chat import (explicitly enforced; never silently truncated).
const MAX_IMPORT_THREADS: usize = 500;
/// Maximum messages per thread accepted in a single JSON chat import (never silently truncated).
const MAX_IMPORT_NODES_PER_THREAD: usize = 2_000;
/// Maximum threads emitted by a single JSON chat export.
const MAX_EXPORT_THREADS: usize = 2_000;
/// Maximum messages per thread emitted by a single JSON chat export.
const MAX_EXPORT_NODES_PER_THREAD: usize = 10_000;

fn is_protected_file(rel_path: &str) -> bool {
    let lower = rel_path.to_ascii_lowercase();
    let file_name = Path::new(&lower)
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or(&lower);
    lower == "bistre.sqlite"
        || lower == "bistre.sqlite-wal"
        || lower == "bistre.sqlite-shm"
        || lower == "bistre.sqlite-journal"
        || lower == "bistre.db"
        || lower == "bistre.db-wal"
        || lower == "bistre.db-shm"
        || file_name.starts_with("vault")
        || file_name.starts_with("bistre_vault")
        || Path::new(&lower)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("lock"))
}

fn categorize_rel_path(rel_path: &str) -> &'static str {
    let lower = rel_path.to_ascii_lowercase();
    let file_name = Path::new(&lower)
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or(&lower);
    if lower.starts_with("bistre.sqlite")
        || lower.starts_with("bistre.db")
        || file_name.starts_with("vault")
        || file_name.starts_with("bistre_vault")
    {
        "database"
    } else if lower.starts_with("attachments/") {
        "attachments"
    } else if lower.starts_with("media/") {
        "media"
    } else if lower.starts_with("updates/") || lower.starts_with("ota") {
        "updates"
    } else if lower.contains("cache")
        || lower.starts_with("tmp")
        || Path::new(&lower)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("tmp"))
    {
        "cache"
    } else {
        "other"
    }
}

/// Walks `data_dir` (bounded depth <= 3, <= 512 entries) and returns file entries sorted by size desc.
pub(crate) fn list_storage_files(data_dir: &Path) -> Vec<StorageFileEntry> {
    let mut entries = Vec::new();
    walk_bounded(data_dir, data_dir, 0, &mut entries);
    entries.sort_by(|a, b| {
        b.size_bytes
            .cmp(&a.size_bytes)
            .then_with(|| a.rel_path.cmp(&b.rel_path))
    });
    entries
}

fn walk_bounded(root: &Path, dir: &Path, depth: u8, out: &mut Vec<StorageFileEntry>) {
    if depth > 3 || out.len() >= MAX_LISTED_FILES {
        return;
    }
    let Ok(read_dir) = std::fs::read_dir(dir) else {
        return;
    };
    for item in read_dir.flatten() {
        if out.len() >= MAX_LISTED_FILES {
            break;
        }
        let path = item.path();
        let Ok(meta) = item.metadata() else {
            continue;
        };
        if meta.is_dir() {
            walk_bounded(root, &path, depth + 1, out);
            continue;
        }
        if !meta.is_file() {
            continue;
        }
        let Ok(rel) = path.strip_prefix(root) else {
            continue;
        };
        let rel_str = rel.to_string_lossy().replace('\\', "/");
        let modified_ms = meta
            .modified()
            .and_then(|t| t.duration_since(UNIX_EPOCH).map_err(std::io::Error::other))
            .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX));
        out.push(StorageFileEntry {
            category: categorize_rel_path(&rel_str).to_owned(),
            deletable: !is_protected_file(&rel_str),
            rel_path: rel_str,
            size_bytes: meta.len(),
            modified_ms,
        });
    }
}

/// Deletes a single non-protected file strictly inside `data_dir`.
pub(crate) fn delete_storage_file(data_dir: &Path, rel_path: &str) -> BistreResult<bool> {
    let raw = rel_path.trim().replace('\\', "/");
    if raw.is_empty() || raw.starts_with('/') || raw.contains(':') || is_windows_unc_path(&raw) {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "storage_file_protected",
        ));
    }
    let mut parts = Vec::new();
    for comp in Path::new(&raw).components() {
        match comp {
            std::path::Component::Normal(seg) => {
                let s = seg.to_str().ok_or_else(|| {
                    BistreError::with_detail(DiagnosticKey::InvalidInput, "storage_file_protected")
                })?;
                if s.is_empty() {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::InvalidInput,
                        "storage_file_protected",
                    ));
                }
                parts.push(s);
            }
            _ => {
                return Err(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    "storage_file_protected",
                ));
            }
        }
    }
    let clean = parts.join("/");
    if clean.is_empty() || is_protected_file(&clean) {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "storage_file_protected",
        ));
    }
    let full = data_dir.join(&clean);
    let Ok(meta) = std::fs::symlink_metadata(&full) else {
        return Ok(false);
    };
    if meta.file_type().is_symlink() {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "storage_file_protected",
        ));
    }
    if !meta.is_file() {
        return Ok(false);
    }
    std::fs::remove_file(&full).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InternalError, "storage_delete_file")
    })?;
    Ok(true)
}

/// An update slot (`ota_staging/<version>/`) is stale only once that version is no
/// longer newer than the running one; a staged, newer update is kept for install.
fn is_stale_update(rel_path: &str) -> bool {
    let mut parts = rel_path.split('/');
    match (parts.next(), parts.next(), parts.next()) {
        (Some("ota_staging"), Some(version), Some(_)) => {
            !crate::ota::is_semver_newer(version, crate::CORE_VERSION)
        }
        _ => false,
    }
}

/// Removes unreferenced attachment blobs and stale temporary/staged files, returning bytes freed.
pub(crate) fn clean_unused_storage_files(
    data_dir: &Path,
    storage: &StorageHandle,
) -> BistreResult<u64> {
    let mut referenced_attachments: HashSet<String> = HashSet::new();
    let threads = storage.list_threads(None)?;
    for thread in threads {
        let nodes = storage.list_nodes(&thread.id)?;
        for node in nodes {
            for att in parse_node_attachments(node.provider_meta_json.as_deref()) {
                referenced_attachments.insert(att.blob_rel_path.replace('\\', "/"));
            }
        }
    }

    let mut freed = 0_u64;
    let files = list_storage_files(data_dir);
    for entry in files {
        if !entry.deletable {
            continue;
        }
        let is_orphan_attachment =
            entry.category == "attachments" && !referenced_attachments.contains(&entry.rel_path);
        let is_temp = Path::new(&entry.rel_path).extension().is_some_and(|ext| {
            ext.eq_ignore_ascii_case("tmp") || ext.eq_ignore_ascii_case("partial")
        }) || entry.rel_path.contains("/.tmp-");
        if is_orphan_attachment || is_temp || is_stale_update(&entry.rel_path) {
            let full = data_dir.join(&entry.rel_path);
            if std::fs::remove_file(&full).is_ok() {
                freed = freed.saturating_add(entry.size_bytes);
            }
        }
    }
    storage.reclaim_storage()?;
    Ok(freed)
}

#[derive(Debug, Serialize, Deserialize)]
struct ChatArchiveBundle {
    format_version: u32,
    exported_at_ms: i64,
    threads: Vec<ExportedThreadBundle>,
}

#[derive(Debug, Serialize, Deserialize)]
struct ExportedThreadBundle {
    title: String,
    mode: ThreadMode,
    topic: String,
    is_pinned: bool,
    nodes: Vec<ExportedNodeBundle>,
}

#[derive(Debug, Serialize, Deserialize)]
struct ExportedNodeBundle {
    id: String,
    parent_id: Option<String>,
    role: NodeRole,
    content: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    provider_meta_json: Option<String>,
}

use crate::platform::archive_validate::validate_imported_attachments_meta;

/// Exports every thread and its message tree as a portable JSON archive.
pub(crate) fn export_all_threads_json(storage: &StorageHandle) -> BistreResult<String> {
    let threads = storage.list_threads(None)?;
    if threads.len() > MAX_EXPORT_THREADS {
        return Err(BistreError::with_detail(
            DiagnosticKey::ExportFailed,
            "export_thread_cap_exceeded",
        ));
    }
    let mut exported = Vec::with_capacity(threads.len());
    for thread in threads {
        let nodes = storage.list_nodes(&thread.id)?;
        if nodes.len() > MAX_EXPORT_NODES_PER_THREAD {
            return Err(BistreError::with_detail(
                DiagnosticKey::ExportFailed,
                "export_node_cap_exceeded",
            ));
        }
        exported.push(ExportedThreadBundle {
            title: thread.title,
            mode: thread.mode,
            topic: thread.topic,
            is_pinned: thread.is_pinned,
            nodes: nodes
                .into_iter()
                .map(|n| ExportedNodeBundle {
                    id: n.id,
                    parent_id: n.parent_id,
                    role: n.role,
                    content: n.content,
                    provider_meta_json: sanitize_portable_meta(n.provider_meta_json.as_deref()),
                })
                .collect(),
        });
    }
    let now_ms = std::time::SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX));
    let bundle = ChatArchiveBundle {
        format_version: 2,
        exported_at_ms: now_ms,
        threads: exported,
    };
    serde_json::to_string_pretty(&bundle)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "export_threads_json"))
}

/// Imports threads from either a `ChatArchiveBundle` JSON (all chats) or a single-thread export JSON
/// inside one atomic SQLite transaction with explicit cap enforcement and attachment confinement (`D3-05`).
pub(crate) fn import_threads_json(storage: &StorageHandle, raw_json: &str) -> BistreResult<u32> {
    if raw_json.len() > MAX_IMPORT_JSON_BYTES {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "import_too_large",
        ));
    }
    let bundles: Vec<ExportedThreadBundle> =
        if let Ok(multi) = serde_json::from_str::<ChatArchiveBundle>(raw_json) {
            multi.threads
        } else if let Ok(single) = serde_json::from_str::<ExportedThreadBundle>(raw_json) {
            vec![single]
        } else {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "import_threads_invalid_json",
            ));
        };

    if bundles.len() > MAX_IMPORT_THREADS {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "import_thread_cap_exceeded",
        ));
    }

    let data_dir = storage.db_path().parent();
    let mut prepared = Vec::with_capacity(bundles.len());
    for bundle in bundles {
        if bundle.nodes.len() > MAX_IMPORT_NODES_PER_THREAD {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "import_node_cap_exceeded",
            ));
        }
        let mut nodes = Vec::with_capacity(bundle.nodes.len());
        for node in bundle.nodes {
            validate_imported_attachments_meta(data_dir, node.provider_meta_json.as_deref())?;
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
            nodes,
        });
    }
    storage.import_threads_atomic(prepared)
}

/// Exports all non-provider user settings as a portable v2 JSON bundle (excluding provider
/// rows, API keys, URLs, and vault secrets).
pub(crate) fn export_settings_json(storage: &StorageHandle) -> BistreResult<String> {
    crate::settings_bundle::export_settings_json(storage)
}

/// Imports user settings JSON safely (supports v2 bundles and legacy v1 flat `AppSettings`).
pub(crate) fn import_settings_json(
    storage: &StorageHandle,
    raw_json: &str,
    allow_loosening: bool,
) -> BistreResult<AppSettings> {
    crate::settings_bundle::import_settings_json(storage, raw_json, allow_loosening)
}

/// Resets all non-provider user settings and app skills to defaults while keeping chats and
/// configured providers intact.
pub(crate) fn reset_user_settings(
    storage: &StorageHandle,
    data_dir: &Path,
) -> BistreResult<AppSettings> {
    crate::settings_bundle::reset_user_settings(storage, data_dir)
}
#[cfg(test)]
mod tests {
    use super::*;

    /// Cleaning never deletes an update that is staged to install; it removes only
    /// unfinished downloads and slots for versions already installed.
    #[test]
    fn cleaning_keeps_a_staged_update() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
        let staged = dir.path().join("ota_staging").join("999.0.0");
        std::fs::create_dir_all(&staged)?;
        bistre_protocol::atomic_write_bytes(&staged.join("payload.bin"), b"signed payload")?;
        bistre_protocol::atomic_write_bytes(&staged.join("payload.bin.partial"), b"half")?;
        let old = dir.path().join("ota_staging").join("0.0.1");
        std::fs::create_dir_all(&old)?;
        bistre_protocol::atomic_write_bytes(&old.join("payload.bin"), b"installed long ago")?;
        clean_unused_storage_files(dir.path(), &storage)?;
        let exists = |p: &Path| std::fs::symlink_metadata(p).is_ok();
        assert!(
            exists(&staged.join("payload.bin")),
            "the staged update stays"
        );
        assert!(!exists(&staged.join("payload.bin.partial")));
        assert!(
            !exists(&old.join("payload.bin")),
            "an installed version's slot goes"
        );
        Ok(())
    }

    #[test]
    fn live_sqlite_db_is_never_deletable() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        for (name, body) in [
            ("bistre.sqlite", b"sqlite".as_slice()),
            ("bistre.sqlite-wal", b"wal"),
            ("bistre.sqlite-shm", b"shm"),
            ("vault.bin", b"secret"),
            ("cache.tmp", b"temp"),
        ] {
            bistre_protocol::atomic_write_bytes(&dir.path().join(name), body)?;
        }

        let files = list_storage_files(dir.path());
        for protected in [
            "bistre.sqlite",
            "bistre.sqlite-wal",
            "bistre.sqlite-shm",
            "vault.bin",
        ] {
            let entry = files
                .iter()
                .find(|f| f.rel_path == protected)
                .ok_or("missing")?;
            assert!(!entry.deletable, "{protected} must NOT be deletable");
            assert!(delete_storage_file(dir.path(), protected).is_err());
        }
        let tmp = files
            .iter()
            .find(|f| f.rel_path == "cache.tmp")
            .ok_or("missing tmp")?;
        assert!(tmp.deletable);
        Ok(())
    }

    #[test]
    fn export_import_preserves_sanitized_metadata() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
        let thread = storage.create_thread(None, "Meta", ThreadMode::Act, None, None)?;
        let meta = serde_json::json!({
            "thinking_text": "step 1",
            "signature": "opaque_sig_must_not_export",
            "encrypted_content": "enc_must_not_export",
            "input_tokens": 42,
            "tool_calls": [{ "call_id": "c1", "name": "read", "arguments_json": "{}", "thought_signature": "call_sig_must_not_export" }]
        })
        .to_string();
        storage.append_node(
            thread.id.clone(),
            None,
            NodeRole::Assistant,
            "Answer".to_owned(),
            Some(meta),
        )?;
        let exported = export_all_threads_json(&storage)?;
        assert!(exported.contains("thinking_text"));
        assert!(!exported.contains("opaque_sig_must_not_export"));
        assert!(!exported.contains("enc_must_not_export"));
        assert!(!exported.contains("call_sig_must_not_export"), "{exported}");
        assert!(exported.contains("call_id"), "the call itself stays");

        let imported_count = import_threads_json(&storage, &exported)?;
        assert_eq!(imported_count, 1);
        let all = storage.list_threads(None)?;
        let imported = all
            .iter()
            .find(|t| t.id != thread.id)
            .ok_or("no imported")?;
        let nodes = storage.list_nodes(&imported.id)?;
        let first = nodes.first().and_then(|n| n.provider_meta_json.as_deref());
        assert!(first.unwrap_or("").contains("thinking_text"));
        Ok(())
    }

    fn engine_storage()
    -> Result<(tempfile::TempDir, std::sync::Arc<StorageHandle>), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("s.sqlite"))?;
        Ok((dir, storage))
    }

    /// An imported settings file can never loosen trust or the spending limit unless the
    /// user confirms, and unknown fields are refused.
    #[test]
    fn settings_import_never_loosens_safety_without_confirmation()
    -> Result<(), Box<dyn std::error::Error>> {
        use bistre_protocol::TrustPreset as P;
        let (_dir, storage) = engine_storage()?;
        let mut current = storage.load_settings()?;
        current.trust_preset = P::Strict;
        current.wallet_daily_ceiling_micros =
            Some(bistre_protocol::MoneyMicros::from_micros(1_000_000));
        storage.save_settings(current.clone())?;

        let mut looser = current.clone();
        looser.trust_preset = P::UnchainedSandbox;
        let raw = serde_json::to_string(&looser)?;
        let res = import_settings_json(&storage, &raw, false);
        assert_eq!(
            res.err().map(|e| e.key),
            Some(DiagnosticKey::ImportLoosensSafety)
        );
        assert_eq!(storage.load_settings()?.trust_preset, P::Strict);

        let mut uncapped = current.clone();
        uncapped.wallet_daily_ceiling_micros = None;
        let raw_uncapped = serde_json::to_string(&uncapped)?;
        assert!(import_settings_json(&storage, &raw_uncapped, false).is_err());

        let mut stricter = current.clone();
        stricter.trust_preset = P::Off;
        assert!(import_settings_json(&storage, &serde_json::to_string(&stricter)?, false).is_ok());

        assert!(import_settings_json(&storage, &raw, true).is_ok());
        assert_eq!(storage.load_settings()?.trust_preset, P::UnchainedSandbox);

        let mut extra: serde_json::Value = serde_json::to_value(&current)?;
        if let Some(obj) = extra.as_object_mut() {
            obj.insert("unknown_switch".to_owned(), serde_json::Value::Bool(true));
        }
        let res = import_settings_json(&storage, &extra.to_string(), true);
        let code = res.err().and_then(|e| e.detail_code);
        assert_eq!(code.as_deref(), Some("import_unknown_field"));
        Ok(())
    }
}
