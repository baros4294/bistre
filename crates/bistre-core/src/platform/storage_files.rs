//! Data-directory Storage & File Manager plus safe Export/Import for chats and settings.
//!
//! Invariants:
//! - Every path stays strictly inside `data_dir` (zero path traversal, zero UNC paths).
//! - Live SQLite files (`bistre.db*`) and vault key material (`vault*`) are marked non-deletable.
//! - Imported settings pass through fail-closed sanitization (never smuggling workspace/shell/MCP
//!   or UNC paths from untrusted exports).

use std::path::Path;
use std::time::UNIX_EPOCH;

use bistre_protocol::{BistreResult, NodeRole, StorageFileEntry, ThreadMode};
use bistre_storage::{
    ImportedNodeInput, ImportedThreadInput, StorageHandle, sanitize_portable_meta,
};
use serde_json::{Map, Value, json};

pub(crate) use super::storage_gc::clean_unused_storage_files;
use crate::net::is_windows_unc_path;
pub(crate) use crate::settings_bundle::{
    export_settings_json, import_settings_json, reset_user_settings,
};
use crate::{internal_err, invalid_input};

/// Maximum files listed in the Storage File Manager to keep UI snappy.
const MAX_LISTED_FILES: usize = 512;
/// Highest supported `ChatArchiveBundle.format_version`.
const SUPPORTED_CHAT_ARCHIVE_MAX_VERSION: u32 = 2;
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

fn is_vault_or_db_file(lower: &str) -> bool {
    let rel = lower.strip_prefix('.').unwrap_or(lower);
    let name = Path::new(lower)
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or(lower);
    let stem = name.strip_prefix('.').unwrap_or(name);
    rel.starts_with("bistre.sqlite")
        || rel.starts_with("bistre.db")
        || stem.starts_with("vault")
        || stem.starts_with("bistre_vault")
}

pub(super) fn has_ext_ci(path: &str, ext: &str) -> bool {
    Path::new(path)
        .extension()
        .is_some_and(|e| e.eq_ignore_ascii_case(ext))
}

pub(super) fn is_protected_file(rel_path: &str) -> bool {
    let lower = rel_path.to_ascii_lowercase();
    is_vault_or_db_file(&lower) || has_ext_ci(&lower, "lock")
}

pub(super) fn categorize_rel_path(rel_path: &str) -> &'static str {
    let lower = rel_path.to_ascii_lowercase();
    if is_vault_or_db_file(&lower) {
        "database"
    } else if lower.starts_with("attachments/") {
        "attachments"
    } else if lower.starts_with("media/") {
        "media"
    } else if lower.starts_with("updates/") || lower.starts_with("ota") {
        "updates"
    } else if lower.contains("cache") || lower.starts_with("tmp") || has_ext_ci(&lower, "tmp") {
        "cache"
    } else {
        "other"
    }
}

pub(super) fn walk_confined_files(
    root: &Path,
    max_depth: u8,
    max_files: usize,
    mut on_file: impl FnMut(String, &std::fs::Metadata),
) {
    let mut stack = vec![(root.to_path_buf(), 0_u8)];
    let mut visited = 0_usize;
    while let Some((dir, depth)) = stack.pop() {
        if depth > max_depth || visited >= max_files {
            continue;
        }
        let Ok(read_dir) = std::fs::read_dir(&dir) else {
            continue;
        };
        for item in read_dir.flatten() {
            if visited >= max_files {
                break;
            }
            let path = item.path();
            if bistre_crypto::fs_confinement::is_path_reparse_or_symlink(&path).unwrap_or(true) {
                continue;
            }
            let Ok(meta) = std::fs::symlink_metadata(&path) else {
                continue;
            };
            if meta.is_dir() {
                stack.push((path, depth + 1));
                continue;
            }
            if !meta.is_file() {
                continue;
            }
            visited += 1;
            let Ok(rel) = path.strip_prefix(root) else {
                continue;
            };
            on_file(rel.to_string_lossy().replace('\\', "/"), &meta);
        }
    }
}

/// Walks `data_dir` (bounded depth <= 3, <= 512 entries) and returns file entries sorted by size desc.
pub(crate) fn list_storage_files(data_dir: &Path) -> Vec<StorageFileEntry> {
    let mut entries = Vec::new();
    walk_confined_files(data_dir, 3, MAX_LISTED_FILES, |rel_str, meta| {
        let modified_ms = meta
            .modified()
            .and_then(|t| t.duration_since(UNIX_EPOCH).map_err(std::io::Error::other))
            .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX));
        entries.push(StorageFileEntry {
            category: categorize_rel_path(&rel_str).to_owned(),
            deletable: !is_protected_file(&rel_str),
            rel_path: rel_str,
            size_bytes: meta.len(),
            modified_ms,
        });
    });
    bistre_protocol::sort_by_thin(&mut entries, &mut |a, b| {
        b.size_bytes
            .cmp(&a.size_bytes)
            .then_with(|| a.rel_path.cmp(&b.rel_path))
    });
    entries
}

/// Deletes a single non-protected file strictly inside `data_dir`.
pub(crate) fn delete_storage_file(data_dir: &Path, rel_path: &str) -> BistreResult<bool> {
    let protected = || invalid_input("storage_file_protected");
    let raw = rel_path.trim().replace('\\', "/");
    if raw.is_empty() || raw.starts_with('/') || raw.contains(':') || is_windows_unc_path(&raw) {
        return Err(protected());
    }
    let parts = Path::new(&raw)
        .components()
        .map(|c| match c {
            std::path::Component::Normal(seg) => seg.to_str().filter(|s| !s.is_empty()),
            _ => None,
        })
        .collect::<Option<Vec<_>>>()
        .ok_or_else(protected)?;
    let clean = parts.join("/");
    if clean.is_empty() || is_protected_file(&clean) {
        return Err(protected());
    }
    match bistre_crypto::fs_confinement::unlink_confined_file(data_dir, Path::new(&clean)) {
        Ok(()) => Ok(true),
        Err(e)
            if matches!(
                e.kind(),
                std::io::ErrorKind::NotFound | std::io::ErrorKind::InvalidInput
            ) =>
        {
            Ok(false)
        }
        Err(e) if e.kind() == std::io::ErrorKind::PermissionDenied => Err(protected()),
        Err(_) => Err(internal_err("storage_delete_file")),
    }
}

/// An update slot (`ota_staging/<version>/`) is stale only once that version is no
/// longer newer than the running one; a staged, newer update is kept for install.
#[cfg(feature = "desktop-host")]
pub(super) fn is_stale_update(rel_path: &str) -> bool {
    let mut parts = rel_path.split('/');
    match (parts.next(), parts.next(), parts.next()) {
        (Some("ota_staging"), Some(version), Some(_)) => {
            !crate::ota::is_semver_newer(version, crate::CORE_VERSION)
        }
        _ => false,
    }
}

#[cfg(not(feature = "desktop-host"))]
pub(super) fn is_stale_update(_rel_path: &str) -> bool {
    false
}

/// Portable JSON chat archive (v2).
///
/// Included: thread title, mode, topic, pin state, full DAG `nodes` (`id`, `parent_id`, `role`,
/// `content`, and sanitized portable `provider_meta_json` with attachment references).
/// Intentionally excluded local/ephemeral tables (schemas v6..v16): `agent_runs`, `run_steps`,
/// `agent_run_chunks`, `steering_queue`, `workspace_checkpoints`, `background_tasks`,
/// `engine_events_log`, `wallet_ledger`, `ota_state`, `nodes_fts*`, and opaque provider signatures.
#[derive(Debug)]
struct ExportedThreadMeta {
    title: String,
    mode: ThreadMode,
    topic: String,
    is_pinned: bool,
    active_head_node_id: Option<String>,
}

#[derive(Debug)]
struct ExportedThreadBundle {
    meta: ExportedThreadMeta,
    nodes: Vec<ExportedNodeBundle>,
}

#[derive(Debug)]
struct ExportedNodeBundle {
    id: String,
    parent_id: Option<String>,
    role: NodeRole,
    content: String,
    provider_meta_json: Option<String>,
}

fn parse_thread_mode(v: &Value) -> Option<ThreadMode> {
    let Ok(raw) = serde_json::to_string(v) else {
        return None;
    };
    match serde_json::from_str(&raw) {
        Ok(val) => Some(val),
        Err(_) => None,
    }
}

fn parse_node_role(v: &Value) -> Option<NodeRole> {
    let Ok(raw) = serde_json::to_string(v) else {
        return None;
    };
    match serde_json::from_str(&raw) {
        Ok(val) => Some(val),
        Err(_) => None,
    }
}

fn parse_opt_str(m: &Map<String, Value>, k: &str) -> Result<Option<String>, ()> {
    match m.get(k) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(s.clone())),
        Some(_) => Err(()),
    }
}

fn parse_exported_meta(m: &Map<String, Value>) -> Option<ExportedThreadMeta> {
    let title = m.get("title")?.as_str()?.to_owned();
    let mode = parse_thread_mode(m.get("mode")?)?;
    let topic = match m.get("topic") {
        None => String::new(),
        Some(Value::String(s)) => s.clone(),
        Some(_) => return None,
    };
    let is_pinned = match m.get("is_pinned") {
        None => false,
        Some(Value::Bool(b)) => *b,
        Some(_) => return None,
    };
    let Ok(active_head_node_id) = parse_opt_str(m, "active_head_node_id") else {
        return None;
    };
    Some(ExportedThreadMeta {
        title,
        mode,
        topic,
        is_pinned,
        active_head_node_id,
    })
}

fn parse_exported_nodes(v: &Value) -> Option<Vec<ExportedNodeBundle>> {
    let arr = v.as_array()?;
    let mut out = Vec::with_capacity(arr.len());
    for item in arr {
        let m = item.as_object()?;
        let Ok(parent_id) = parse_opt_str(m, "parent_id") else {
            return None;
        };
        let Ok(provider_meta_json) = parse_opt_str(m, "provider_meta_json") else {
            return None;
        };
        out.push(ExportedNodeBundle {
            id: m.get("id")?.as_str()?.to_owned(),
            parent_id,
            role: parse_node_role(m.get("role")?)?,
            content: m.get("content")?.as_str()?.to_owned(),
            provider_meta_json,
        });
    }
    Some(out)
}

fn parse_exported_thread_bundle(v: &Value) -> Option<ExportedThreadBundle> {
    let m = v.as_object()?;
    Some(ExportedThreadBundle {
        meta: parse_exported_meta(m)?,
        nodes: parse_exported_nodes(m.get("nodes")?)?,
    })
}

fn exported_thread_to_value(b: &ExportedThreadBundle) -> BistreResult<Value> {
    let mode_raw =
        serde_json::to_string(&b.meta.mode).map_err(|_| internal_err("export_threads_json"))?;
    let mode_val: Value =
        serde_json::from_str(&mode_raw).map_err(|_| internal_err("export_threads_json"))?;
    let mut nodes = Vec::with_capacity(b.nodes.len());
    for n in &b.nodes {
        let role_raw =
            serde_json::to_string(&n.role).map_err(|_| internal_err("export_threads_json"))?;
        let role_val: Value =
            serde_json::from_str(&role_raw).map_err(|_| internal_err("export_threads_json"))?;
        let mut nm = Map::new();
        nm.insert("id".to_owned(), Value::String(n.id.clone()));
        nm.insert(
            "parent_id".to_owned(),
            n.parent_id.clone().map_or(Value::Null, Value::String),
        );
        nm.insert("role".to_owned(), role_val);
        nm.insert("content".to_owned(), Value::String(n.content.clone()));
        if let Some(meta) = &n.provider_meta_json {
            nm.insert("provider_meta_json".to_owned(), Value::String(meta.clone()));
        }
        nodes.push(Value::Object(nm));
    }
    let mut tm = Map::new();
    tm.insert("title".to_owned(), Value::String(b.meta.title.clone()));
    tm.insert("mode".to_owned(), mode_val);
    tm.insert("topic".to_owned(), Value::String(b.meta.topic.clone()));
    tm.insert("is_pinned".to_owned(), Value::Bool(b.meta.is_pinned));
    if let Some(head) = &b.meta.active_head_node_id {
        tm.insert(
            "active_head_node_id".to_owned(),
            Value::String(head.clone()),
        );
    }
    tm.insert("nodes".to_owned(), Value::Array(nodes));
    Ok(Value::Object(tm))
}

use crate::platform::archive_validate::validate_imported_attachments_meta;

/// Exports every thread and its message tree as a portable JSON archive.
pub(crate) fn export_all_threads_json(storage: &StorageHandle) -> BistreResult<String> {
    let threads = storage.list_threads(None)?;
    if threads.len() > MAX_EXPORT_THREADS {
        return Err(crate::tool_spill::err_export("export_thread_cap_exceeded"));
    }
    let mut exported = Vec::with_capacity(threads.len());
    for thread in threads {
        let nodes = storage.list_nodes(&thread.id)?;
        if nodes.len() > MAX_EXPORT_NODES_PER_THREAD {
            return Err(crate::tool_spill::err_export("export_node_cap_exceeded"));
        }
        exported.push(ExportedThreadBundle {
            meta: ExportedThreadMeta {
                title: thread.title,
                mode: thread.mode,
                topic: thread.topic,
                is_pinned: thread.is_pinned,
                active_head_node_id: thread.active_head_node_id,
            },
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
    let threads_val: Vec<Value> = exported
        .iter()
        .map(exported_thread_to_value)
        .collect::<BistreResult<_>>()?;
    let bundle = json!({
        "format_version": SUPPORTED_CHAT_ARCHIVE_MAX_VERSION,
        "exported_at_ms": crate::engine_runs::utc_now_unix_ms(),
        "threads": threads_val,
    });
    serde_json::to_string_pretty(&bundle).map_err(|_| internal_err("export_threads_json"))
}

/// Imports threads from either a `ChatArchiveBundle` JSON (all chats) or a single-thread export JSON
/// inside one atomic SQLite transaction with explicit cap enforcement, version checking,
/// and attachment confinement (`D3-05`).
pub(crate) fn import_threads_json(storage: &StorageHandle, raw_json: &str) -> BistreResult<u32> {
    if raw_json.len() > MAX_IMPORT_JSON_BYTES {
        return Err(invalid_input("import_too_large"));
    }
    let parsed: Value =
        serde_json::from_str(raw_json).map_err(|_| invalid_input("import_threads_invalid_json"))?;
    let Some(root) = parsed.as_object() else {
        return Err(invalid_input("import_threads_invalid_json"));
    };
    let bundles: Vec<ExportedThreadBundle> = if let Some(fv_val) = root.get("format_version")
        && let Some(fv_u64) = fv_val.as_u64()
        && let Ok(format_version) = u32::try_from(fv_u64)
        && root.get("exported_at_ms").and_then(Value::as_i64).is_some()
        && let Some(threads_arr) = root.get("threads").and_then(Value::as_array)
    {
        if format_version == 0 || format_version > SUPPORTED_CHAT_ARCHIVE_MAX_VERSION {
            return Err(invalid_input(format!(
                "import_unsupported_version:v{format_version}"
            )));
        }
        threads_arr
            .iter()
            .map(|t| {
                parse_exported_thread_bundle(t)
                    .ok_or_else(|| invalid_input("import_threads_invalid_json"))
            })
            .collect::<BistreResult<_>>()?
    } else if let Some(single) = parse_exported_thread_bundle(&parsed) {
        vec![single]
    } else if let Some(thread_obj) = root.get("thread").and_then(Value::as_object)
        && let Some(meta) = parse_exported_meta(thread_obj)
        && let Some(nodes) = root.get("nodes").and_then(parse_exported_nodes)
    {
        vec![ExportedThreadBundle { meta, nodes }]
    } else {
        return Err(invalid_input("import_threads_invalid_json"));
    };
    if bundles.len() > MAX_IMPORT_THREADS {
        return Err(invalid_input("import_thread_cap_exceeded"));
    }

    let data_dir = storage.db_path().parent();
    let mut prepared = Vec::with_capacity(bundles.len());
    for bundle in bundles {
        if bundle.nodes.len() > MAX_IMPORT_NODES_PER_THREAD {
            return Err(invalid_input("import_node_cap_exceeded"));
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
            title: bundle.meta.title,
            mode: bundle.meta.mode,
            topic: bundle.meta.topic,
            is_pinned: bundle.meta.is_pinned,
            active_head_old_id: bundle.meta.active_head_node_id,
            nodes,
        });
    }
    storage.import_threads_atomic(prepared)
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
        assert!(exists(&staged.join("payload.bin")), "staged update stays");
        assert!(
            exists(&staged.join("payload.bin.partial")),
            "fresh partial stays"
        );
        assert!(!exists(&old.join("payload.bin")), "installed slot goes");
        crate::platform::storage_gc::clean_unused_storage_files_at(
            dir.path(),
            &storage,
            std::time::SystemTime::now(),
            std::time::Duration::ZERO,
        )?;
        assert!(exists(&staged.join("payload.bin")));
        assert!(!exists(&staged.join("payload.bin.partial")));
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

        let v2 = |s: &bistre_protocol::AppSettings| {
            serde_json::json!({ "version": 2, "settings": s }).to_string()
        };

        let mut looser = current.clone();
        looser.trust_preset = P::UnchainedSandbox;
        let raw = v2(&looser);
        let res = import_settings_json(&storage, &raw, false);
        assert_eq!(
            res.err().map(|e| e.key),
            Some(bistre_protocol::DiagnosticKey::ImportLoosensSafety)
        );
        assert_eq!(storage.load_settings()?.trust_preset, P::Strict);

        let mut uncapped = current.clone();
        uncapped.wallet_daily_ceiling_micros = None;
        let raw_uncapped = v2(&uncapped);
        assert!(import_settings_json(&storage, &raw_uncapped, false).is_err());

        let mut stricter = current.clone();
        stricter.trust_preset = P::Off;
        assert!(import_settings_json(&storage, &v2(&stricter), false).is_ok());

        assert!(import_settings_json(&storage, &raw, true).is_ok());
        assert_eq!(storage.load_settings()?.trust_preset, P::UnchainedSandbox);

        let unsupported = serde_json::json!({ "version": 99, "settings": &current });
        let res = import_settings_json(&storage, &unsupported.to_string(), true);
        let code = res.err().and_then(|e| e.detail_code);
        assert_eq!(code.as_deref(), Some("import_unsupported_version"));
        Ok(())
    }
}
