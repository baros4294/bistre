//! Versioned sync archive packaging and bounded, path-confined unpacking.
//!
//! Archive layout (ZIP):
//! - `archive_meta.json`: format version, schema version, timestamp, provider flag.
//! - `database.sqlite3`: WAL-consistent SQLite snapshot via `StorageHandle::backup_database`.
//! - `attachments/<rel_path>`: live referenced attachment blobs under `<data_dir>/attachments/`.
//! - `providers.json` (optional, opt-in only): provider IDs + vault API keys.

use std::collections::BTreeSet;
use std::io::{Cursor, Read as _, Write as _};
use std::path::{Component, Path, PathBuf};

use bistre_crypto::LocalSecretVault;
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, RestoreDatabaseResult, TempFileGuard,
    atomic_write_bytes_private, ensure_private_dir, restrict_file_permissions, unique_sibling_tmp,
};
use bistre_storage::StorageHandle;
use serde::{Deserialize, Serialize};
use zeroize::Zeroizing;

use crate::InProcessEngine;
use crate::attachments::parse_node_attachments;
use crate::sync::SYNC_FORMAT_VERSION;

const ARCHIVE_META_NAME: &str = "archive_meta.json";
const ARCHIVE_DB_NAME: &str = "database.sqlite3";
const ARCHIVE_PROVIDERS_NAME: &str = "providers.json";
const MAX_ARCHIVE_ENTRIES: usize = 2_048;
const MAX_SINGLE_ATTACHMENT_BYTES: usize = 50 * 1024 * 1024;
const MAX_TOTAL_UNPACK_BYTES: u64 = 512 * 1024 * 1024;
const MAX_PROVIDER_BUNDLE_BYTES: usize = 1024 * 1024;

#[derive(Debug, Clone, Serialize, Deserialize)]
struct SyncArchiveMeta {
    format_version: u32,
    schema_version: u32,
    created_at_ms: i64,
    includes_providers: bool,
}

#[derive(Clone, Serialize, Deserialize)]
struct ProviderSecretEntry {
    provider_id: String,
    api_keys_text: String,
}

#[derive(Clone, Default, Serialize, Deserialize)]
struct SyncProviderBundle {
    format_version: u32,
    secrets: Vec<ProviderSecretEntry>,
}

/// Packages the live SQLite snapshot, live referenced attachment blobs, and optional encrypted
/// provider API key bundle into a versioned ZIP byte buffer.
pub(crate) fn package_sync_archive(
    data_dir: &Path,
    storage: &StorageHandle,
    vault: &LocalSecretVault,
    include_providers: bool,
    now_ms: i64,
) -> BistreResult<(Vec<u8>, u32)> {
    let health = storage.health()?;
    let tmp_db = unique_sibling_tmp(&data_dir.join("sync-stage.sqlite3"));
    let _tmp_guard = TempFileGuard::new(tmp_db.clone());
    storage.backup_database(&tmp_db)?;
    let db_bytes = std::fs::read(&tmp_db)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_stage_read"))?;

    let mut out = Cursor::new(Vec::new());
    let mut zip = zip::ZipWriter::new(&mut out);
    let opts = zip::write::SimpleFileOptions::default()
        .compression_method(zip::CompressionMethod::Deflated);

    let meta = SyncArchiveMeta {
        format_version: SYNC_FORMAT_VERSION,
        schema_version: health.schema_version,
        created_at_ms: now_ms,
        includes_providers: include_providers,
    };
    let meta_bytes = serde_json::to_vec(&meta)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_meta_encode"))?;
    write_zip_entry(&mut zip, ARCHIVE_META_NAME, &meta_bytes, opts)?;
    write_zip_entry(&mut zip, ARCHIVE_DB_NAME, &db_bytes, opts)?;

    write_referenced_attachments(&mut zip, data_dir, storage, opts)?;

    if include_providers {
        let providers_json = Zeroizing::new(collect_provider_secrets_json(storage, vault)?);
        write_zip_entry(&mut zip, ARCHIVE_PROVIDERS_NAME, &providers_json, opts)?;
    }

    zip.finish()
        .map_err(|_| BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_zip_finish"))?;
    Ok((out.into_inner(), health.schema_version))
}

/// Unpacks a decrypted sync ZIP archive with strict path confinement and size bounds, restores
/// the SQLite database (with pre-restore safety snapshot), restores attachments, and optionally
/// imports provider API keys into the vault.
pub(crate) fn unpack_sync_archive(
    data_dir: &Path,
    storage: &StorageHandle,
    vault: &LocalSecretVault,
    archive_bytes: &[u8],
    allow_provider_restore: bool,
) -> BistreResult<RestoreDatabaseResult> {
    let mut zip = zip::ZipArchive::new(Cursor::new(archive_bytes))
        .map_err(|_| BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_zip_invalid"))?;
    if zip.len() > MAX_ARCHIVE_ENTRIES {
        return Err(BistreError::with_detail(
            DiagnosticKey::SyncFailed,
            "sync_zip_too_many_entries",
        ));
    }

    let meta = read_archive_meta(&mut zip)?;
    if meta.format_version > SYNC_FORMAT_VERSION {
        return Err(BistreError::with_detail(
            DiagnosticKey::SyncFailed,
            "sync_archive_unsupported_version",
        ));
    }

    let tmp_db = unique_sibling_tmp(&data_dir.join("sync-pull.sqlite3"));
    let _tmp_guard = TempFileGuard::new(tmp_db.clone());
    let mut total_bytes = 0_u64;
    extract_entry_to_file(&mut zip, ARCHIVE_DB_NAME, &tmp_db, &mut total_bytes)?;

    let mut report = storage.restore_database(&tmp_db)?;
    report.restored_attachments = extract_attachments(&mut zip, data_dir, &mut total_bytes)?;

    if allow_provider_restore && meta.includes_providers {
        report.restored_providers = restore_provider_secrets(&mut zip, vault, &mut total_bytes)?;
    }
    Ok(report)
}

fn write_zip_entry(
    zip: &mut zip::ZipWriter<&mut Cursor<Vec<u8>>>,
    name: &str,
    data: &[u8],
    opts: zip::write::SimpleFileOptions,
) -> BistreResult<()> {
    zip.start_file(name, opts)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_zip_write"))?;
    zip.write_all(data)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_zip_write"))?;
    Ok(())
}

fn write_referenced_attachments(
    zip: &mut zip::ZipWriter<&mut Cursor<Vec<u8>>>,
    data_dir: &Path,
    storage: &StorageHandle,
    opts: zip::write::SimpleFileOptions,
) -> BistreResult<()> {
    let snap = storage.collect_live_storage_refs()?;
    let mut rel_paths = BTreeSet::new();
    for rel in snap.attachment_rel_paths {
        if let Some(clean) = sanitize_attachment_rel_path(&rel) {
            rel_paths.insert(clean);
        }
    }
    for meta in &snap.node_meta_jsons {
        for att in parse_node_attachments(Some(meta.as_str())) {
            if let Some(clean) = sanitize_attachment_rel_path(&att.blob_rel_path) {
                rel_paths.insert(clean);
            }
        }
    }

    let mut total_bytes = 0_u64;
    for rel in rel_paths.into_iter().take(MAX_ARCHIVE_ENTRIES - 4) {
        let full = data_dir.join(&rel);
        let Ok(file) = bistre_crypto::fs_confinement::open_file_nofollow(&full, false) else {
            continue;
        };
        let Ok(meta) = file.metadata() else {
            continue;
        };
        if !meta.is_file() || meta.len() > MAX_SINGLE_ATTACHMENT_BYTES as u64 {
            continue;
        }
        total_bytes = total_bytes.saturating_add(meta.len());
        if total_bytes > MAX_TOTAL_UNPACK_BYTES {
            break;
        }
        let mut buf = Vec::new();
        let cap = u64::try_from(MAX_SINGLE_ATTACHMENT_BYTES).unwrap_or(u64::MAX);
        if file.take(cap).read_to_end(&mut buf).is_ok() {
            write_zip_entry(zip, &rel, &buf, opts)?;
        }
    }
    Ok(())
}

fn collect_provider_secrets_json(
    storage: &StorageHandle,
    vault: &LocalSecretVault,
) -> BistreResult<Vec<u8>> {
    let mut secrets = Vec::new();
    for provider in storage.list_providers()? {
        let vkey = InProcessEngine::vault_key(&provider.id);
        if let Some(raw) = vault.get(&vkey)?
            && let Ok(text) = String::from_utf8(raw.to_vec())
            && !text.trim().is_empty()
        {
            secrets.push(ProviderSecretEntry {
                provider_id: provider.id,
                api_keys_text: text,
            });
        }
    }
    let bundle = SyncProviderBundle {
        format_version: SYNC_FORMAT_VERSION,
        secrets,
    };
    serde_json::to_vec(&bundle)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_providers_encode"))
}

fn read_archive_meta(zip: &mut zip::ZipArchive<Cursor<&[u8]>>) -> BistreResult<SyncArchiveMeta> {
    let file = zip
        .by_name(ARCHIVE_META_NAME)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_meta_missing"))?;
    let mut buf = Vec::new();
    file.take(64 * 1024)
        .read_to_end(&mut buf)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_meta_read"))?;
    serde_json::from_slice(&buf)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_meta_invalid"))
}

fn extract_entry_to_file(
    zip: &mut zip::ZipArchive<Cursor<&[u8]>>,
    entry_name: &str,
    dest_path: &Path,
    total_bytes: &mut u64,
) -> BistreResult<()> {
    let entry = zip
        .by_name(entry_name)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_db_missing"))?;
    let mut dst = std::fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .open(dest_path)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::StorageIoError, "sync_stage_open"))?;
    restrict_file_permissions(dest_path)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::StorageIoError, "sync_stage_perms"))?;

    let remaining = MAX_TOTAL_UNPACK_BYTES.saturating_sub(*total_bytes);
    let mut bounded = entry.take(remaining.saturating_add(1));
    let copied = std::io::copy(&mut bounded, &mut dst)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_db_extract"))?;
    if copied > remaining {
        return Err(BistreError::with_detail(
            DiagnosticKey::SyncFailed,
            "sync_archive_too_large",
        ));
    }
    *total_bytes = total_bytes.saturating_add(copied);
    dst.sync_all()
        .map_err(|_| BistreError::with_detail(DiagnosticKey::StorageIoError, "sync_stage_sync"))?;
    Ok(())
}

fn extract_attachments(
    zip: &mut zip::ZipArchive<Cursor<&[u8]>>,
    data_dir: &Path,
    total_bytes: &mut u64,
) -> BistreResult<u32> {
    let mut restored = 0_u32;
    let count = zip.len();
    for idx in 0..count {
        let entry = zip
            .by_index(idx)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_zip_entry"))?;
        let name = entry
            .name()
            .map_err(|_| BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_zip_entry"))?
            .into_owned();
        let Some(clean_rel) = sanitize_attachment_rel_path(&name) else {
            continue;
        };
        let remaining = MAX_TOTAL_UNPACK_BYTES.saturating_sub(*total_bytes);
        let cap = remaining.min(MAX_SINGLE_ATTACHMENT_BYTES as u64);
        let mut buf = Vec::new();
        let read_n = entry
            .take(cap.saturating_add(1))
            .read_to_end(&mut buf)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_att_read"))?;
        let read_u64 = u64::try_from(read_n).unwrap_or(u64::MAX);
        if read_u64 > cap {
            return Err(BistreError::with_detail(
                DiagnosticKey::SyncFailed,
                "sync_archive_too_large",
            ));
        }
        *total_bytes = total_bytes.saturating_add(read_u64);
        let dest = confined_attachment_path(data_dir, &clean_rel)?;
        if let Some(parent) = dest.parent() {
            ensure_private_dir(parent).map_err(|_| {
                BistreError::with_detail(DiagnosticKey::StorageIoError, "sync_att_dir")
            })?;
        }
        atomic_write_bytes_private(&dest, &buf).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::StorageIoError, "sync_att_write")
        })?;
        restored = restored.saturating_add(1);
    }
    Ok(restored)
}

fn restore_provider_secrets(
    zip: &mut zip::ZipArchive<Cursor<&[u8]>>,
    vault: &LocalSecretVault,
    total_bytes: &mut u64,
) -> BistreResult<u32> {
    let Ok(entry) = zip.by_name(ARCHIVE_PROVIDERS_NAME) else {
        return Ok(0);
    };
    let cap = MAX_PROVIDER_BUNDLE_BYTES as u64;
    let mut buf = Zeroizing::new(Vec::new());
    let read_n = entry
        .take(cap.saturating_add(1))
        .read_to_end(&mut buf)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_providers_read"))?;
    let read_u64 = u64::try_from(read_n).unwrap_or(u64::MAX);
    if read_u64 > cap {
        return Err(BistreError::with_detail(
            DiagnosticKey::SyncFailed,
            "sync_providers_too_large",
        ));
    }
    *total_bytes = total_bytes.saturating_add(read_u64);
    let bundle: SyncProviderBundle = serde_json::from_slice(&buf).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_providers_invalid")
    })?;
    let mut restored = 0_u32;
    for entry in bundle.secrets {
        let id = entry.provider_id.trim();
        let keys = Zeroizing::new(entry.api_keys_text.trim().to_owned());
        if id.is_empty() || keys.is_empty() {
            continue;
        }
        vault.put(&InProcessEngine::vault_key(id), keys.as_bytes())?;
        restored = restored.saturating_add(1);
    }
    Ok(restored)
}

/// Validates that `raw` is a clean relative path strictly under `attachments/` with zero traversal.
pub(crate) fn sanitize_attachment_rel_path(raw: &str) -> Option<String> {
    let normalized = raw.trim().replace('\\', "/");
    let stripped = normalized.strip_prefix("attachments/")?;
    if stripped.is_empty() || stripped.contains(':') || stripped.chars().any(char::is_control) {
        return None;
    }
    let mut parts = Vec::new();
    for comp in Path::new(stripped).components() {
        match comp {
            Component::Normal(seg) => {
                let s = seg.to_str()?;
                if s.is_empty() {
                    return None;
                }
                parts.push(s);
            }
            _ => return None,
        }
    }
    if parts.is_empty() {
        return None;
    }
    Some(format!("attachments/{}", parts.join("/")))
}

fn confined_attachment_path(data_dir: &Path, clean_rel: &str) -> BistreResult<PathBuf> {
    let dest = data_dir.join(clean_rel);
    if bistre_crypto::fs_confinement::is_path_reparse_or_symlink(&dest).unwrap_or(false) {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolPathDenied,
            "sync_att_symlink",
        ));
    }
    Ok(dest)
}

#[cfg(test)]
#[path = "archive_fuzz_tests.rs"]
mod fuzz_tests;
