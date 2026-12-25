//! Versioned sync archive packaging and bounded, path-confined two-phase unpacking.
//!
//! Archive layout (ZIP):
//! - `archive_meta.json`: format version, schema version, timestamp, provider flag.
//! - `database.sqlite3`: WAL-consistent SQLite snapshot via `StorageHandle::backup_database`.
//! - `attachments/<rel_path>`: live referenced attachment blobs under `<data_dir>/attachments/`.
//! - `providers.json` (optional, opt-in only): provider IDs + vault API keys and MCP secrets.

use std::collections::{BTreeSet, HashMap};
use std::io::{Cursor, Read as _, Write as _};
use std::path::{Path, PathBuf};

use bistre_crypto::LocalSecretVault;
pub(super) use bistre_protocol::read_bounded_sync_entry as read_bounded_zip_entry;
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, ProviderSecretEntry, RestoreDatabaseResult,
    SyncArchiveBudget as ArchiveBudget, SyncArchiveMeta, SyncProviderBundle, TempDirGuard,
    TempFileGuard, VaultSecretEntry, ensure_private_dir, open_private_new_file,
    sanitize_attachment_rel_path, unique_sibling_tmp,
};
use bistre_storage::StorageHandle;
use serde::{Deserialize, Serialize};
use zeroize::Zeroizing;

#[derive(Debug, Serialize, Deserialize)]
struct ArchiveMetaWire {
    #[serde(flatten)]
    meta: SyncArchiveMeta,
    #[serde(default, skip_serializing_if = "HashMap::is_empty")]
    attachment_sha256s: HashMap<String, String>,
}

use super::archive_staging::{
    commit_staged_attachments, rollback_attachments, stage_verified_attachments,
};
use crate::InProcessEngine;
use crate::attachments::parse_node_attachments;
use crate::sync::SYNC_FORMAT_VERSION;

const ARCHIVE_META_NAME: &str = "archive_meta.json";
const ARCHIVE_DB_NAME: &str = "database.sqlite3";
const ARCHIVE_PROVIDERS_NAME: &str = "providers.json";
const MCP_SECRET_PREFIXES: &[&str] = &["mcp_env:", "mcp_bearer:", "mcp_oauth:"];
const MAX_ARCHIVE_ENTRIES: usize = 2_048;
pub(super) const MAX_SINGLE_ATTACHMENT_BYTES: usize = 50 * 1024 * 1024;
pub(super) const MAX_TOTAL_UNPACK_BYTES: u64 = 512 * 1024 * 1024;
const MAX_PROVIDER_BUNDLE_BYTES: usize = 1024 * 1024;
const DEFAULT_ARCHIVE_BUDGET: ArchiveBudget = ArchiveBudget {
    entries_left: MAX_ARCHIVE_ENTRIES,
    bytes_left: MAX_TOTAL_UNPACK_BYTES,
    single_cap: MAX_SINGLE_ATTACHMENT_BYTES as u64,
};

pub(super) fn sync_err(detail: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::SyncFailed, detail)
}

pub(super) fn io_err(detail: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::StorageIoError, detail)
}

/// Packages the live SQLite snapshot, live referenced attachment blobs, and optional encrypted
/// provider and MCP secret bundle into a versioned ZIP byte buffer.
pub(crate) fn package_sync_archive(
    data_dir: &Path,
    storage: &StorageHandle,
    vault: &LocalSecretVault,
    include_providers: bool,
    now_ms: i64,
) -> BistreResult<(Vec<u8>, u32)> {
    package_sync_archive_with_budget(
        data_dir,
        storage,
        vault,
        include_providers,
        now_ms,
        DEFAULT_ARCHIVE_BUDGET,
    )
}

fn package_sync_archive_with_budget(
    data_dir: &Path,
    storage: &StorageHandle,
    vault: &LocalSecretVault,
    include_providers: bool,
    now_ms: i64,
    mut budget: ArchiveBudget,
) -> BistreResult<(Vec<u8>, u32)> {
    let health = storage.health()?;
    let tmp_db = unique_sibling_tmp(&data_dir.join("sync-stage.sqlite3"));
    let _tmp_guard = TempFileGuard::new(tmp_db.clone());
    storage.backup_database(&tmp_db)?;
    let db_bytes = std::fs::read(&tmp_db).map_err(|_| sync_err("sync_stage_read"))?;

    let meta = SyncArchiveMeta {
        format_version: SYNC_FORMAT_VERSION,
        schema_version: health.schema_version,
        created_at_ms: now_ms,
        includes_providers: include_providers,
    };
    let providers_json = if include_providers {
        let encoded = Zeroizing::new(collect_provider_secrets_json(storage, vault)?);
        if encoded.len() > MAX_PROVIDER_BUNDLE_BYTES {
            return Err(sync_err("sync_providers_too_large"));
        }
        Some(encoded)
    } else {
        None
    };

    budget.consume_entries(2 + usize::from(providers_json.is_some()))?;
    budget.consume_bytes(u64::try_from(db_bytes.len()).unwrap_or(u64::MAX))?;
    if let Some(ref encoded) = providers_json {
        budget.consume_bytes(u64::try_from(encoded.len()).unwrap_or(u64::MAX))?;
    }

    let mut out = Cursor::new(Vec::new());
    let mut zip = zip::ZipWriter::new(&mut out);
    let opts = zip::write::SimpleFileOptions::default()
        .compression_method(zip::CompressionMethod::Deflated);
    write_zip_entry(&mut zip, ARCHIVE_DB_NAME, &db_bytes, opts)?;
    let attachment_sha256s =
        write_referenced_attachments(&mut zip, data_dir, storage, opts, &mut budget)?;
    let meta_bytes = serde_json::to_vec(&ArchiveMetaWire {
        meta,
        attachment_sha256s,
    })
    .map_err(|_| sync_err("sync_meta_encode"))?;
    budget.consume_bytes(u64::try_from(meta_bytes.len()).unwrap_or(u64::MAX))?;
    write_zip_entry(&mut zip, ARCHIVE_META_NAME, &meta_bytes, opts)?;
    if let Some(ref encoded) = providers_json {
        write_zip_entry(&mut zip, ARCHIVE_PROVIDERS_NAME, encoded, opts)?;
    }

    zip.finish().map_err(|_| sync_err("sync_zip_finish"))?;
    Ok((out.into_inner(), health.schema_version))
}

/// Verified Phase 1 sync archive payload held by RAII temp guards until Phase 2 commit or drop.
pub(crate) struct StagedSyncArchive {
    staged_db: bistre_storage::StagedDatabaseRestore,
    stage_dir: PathBuf,
    _stage_dir_guard: TempDirGuard,
    staged_attachments: Vec<(String, PathBuf)>,
    staged_secrets: Vec<(String, Zeroizing<Vec<u8>>)>,
    provider_count: u32,
}

/// Phase 1: Stage and verify the database (applying `kv_overrides`), verify every attachment blob
/// against `attachments.sha256`, and parse/validate the secret bundle + vault writability without
/// mutating live state.
pub(crate) fn stage_sync_archive(
    data_dir: &Path,
    storage: &StorageHandle,
    vault: &LocalSecretVault,
    archive_bytes: &[u8],
    allow_provider_restore: bool,
    kv_overrides: &[(&str, &str)],
) -> BistreResult<StagedSyncArchive> {
    let mut zip = zip::ZipArchive::new(Cursor::new(archive_bytes))
        .map_err(|_| sync_err("sync_zip_invalid"))?;
    if zip.len() > MAX_ARCHIVE_ENTRIES {
        return Err(sync_err("sync_zip_too_many_entries"));
    }
    let meta_wire = read_archive_meta(&mut zip)?;
    let meta = meta_wire.meta;
    if meta.format_version > SYNC_FORMAT_VERSION {
        return Err(sync_err("sync_archive_unsupported_version"));
    }

    let tmp_db = unique_sibling_tmp(&data_dir.join("sync-pull.sqlite3"));
    let _tmp_guard = TempFileGuard::new(tmp_db.clone());
    let mut total_bytes = 0_u64;
    extract_entry_to_file(&mut zip, ARCHIVE_DB_NAME, &tmp_db, &mut total_bytes)?;
    let staged_db = storage.stage_restore_database(&tmp_db, kv_overrides)?;

    let mut expected_digests: HashMap<String, String> = staged_db
        .attachment_digests()
        .iter()
        .filter_map(|(rel, sha)| sanitize_attachment_rel_path(rel).map(|c| (c, sha.clone())))
        .collect();
    for (rel, sha) in meta_wire.attachment_sha256s {
        if let Some(clean) = sanitize_attachment_rel_path(&rel) {
            expected_digests.entry(clean).or_insert(sha);
        }
    }

    let stage_dir = unique_sibling_tmp(&data_dir.join("sync-att-stage"));
    ensure_private_dir(&stage_dir).map_err(|_| io_err("sync_stage_dir"))?;
    let stage_dir_guard = TempDirGuard::new(stage_dir.clone());
    let staged_attachments = stage_verified_attachments(
        &mut zip,
        data_dir,
        &stage_dir,
        &expected_digests,
        &mut total_bytes,
    )?;

    let (staged_secrets, provider_count) = if allow_provider_restore && meta.includes_providers {
        let parsed = parse_staged_secrets(&mut zip, &mut total_bytes)?;
        vault.ensure_writable()?;
        parsed
    } else {
        (Vec::new(), 0)
    };

    Ok(StagedSyncArchive {
        staged_db,
        stage_dir,
        _stage_dir_guard: stage_dir_guard,
        staged_attachments,
        staged_secrets,
        provider_count,
    })
}

/// Phase 2: Atomically commit staged SQLite, attachments, and vault entries, rolling back all
/// stores on failure. Callers must hold the engine's exclusive maintenance barrier.
pub(crate) fn commit_staged_sync_archive(
    data_dir: &Path,
    storage: &StorageHandle,
    vault: &LocalSecretVault,
    staged: StagedSyncArchive,
) -> BistreResult<RestoreDatabaseResult> {
    let StagedSyncArchive {
        staged_db,
        stage_dir,
        _stage_dir_guard,
        staged_attachments,
        staged_secrets,
        provider_count,
    } = staged;

    let prior_vault = (!staged_secrets.is_empty())
        .then(|| vault.snapshot_raw())
        .transpose()?;
    let mut report = storage.commit_staged_restore(staged_db)?;

    let committed_attachments =
        commit_staged_attachments(data_dir, &stage_dir, &staged_attachments)
            .inspect_err(|_| rollback_database(storage, &report.safety_backup_path))?;

    if !staged_secrets.is_empty() {
        let batch: Vec<_> = staged_secrets
            .iter()
            .map(|(k, v)| (k.as_str(), v.as_slice()))
            .collect();
        if let Err(err) = vault.put_batch(&batch) {
            if let Some(snap) = &prior_vault
                && let Err(rb_err) = vault.restore_snapshot(snap)
            {
                tracing::error!(key = rb_err.key.as_key(), "sync vault rollback failed");
            }
            rollback_attachments(&committed_attachments);
            rollback_database(storage, &report.safety_backup_path);
            return Err(err);
        }
    }

    report.restored_attachments = u32::try_from(committed_attachments.len()).unwrap_or(u32::MAX);
    report.restored_providers = provider_count;
    Ok(report)
}

/// Unpacks a decrypted sync ZIP archive in two phases (used by archive unit tests).
#[cfg(test)]
pub(crate) fn unpack_sync_archive(
    data_dir: &Path,
    storage: &StorageHandle,
    vault: &LocalSecretVault,
    archive_bytes: &[u8],
    allow_provider_restore: bool,
    kv_overrides: &[(&str, &str)],
) -> BistreResult<RestoreDatabaseResult> {
    let staged = stage_sync_archive(
        data_dir,
        storage,
        vault,
        archive_bytes,
        allow_provider_restore,
        kv_overrides,
    )?;
    commit_staged_sync_archive(data_dir, storage, vault, staged)
}

fn write_zip_entry(
    zip: &mut zip::ZipWriter<&mut Cursor<Vec<u8>>>,
    name: &str,
    data: &[u8],
    opts: zip::write::SimpleFileOptions,
) -> BistreResult<()> {
    zip.start_file(name, opts)
        .map_err(|_| sync_err("sync_zip_write"))?;
    zip.write_all(data)
        .map_err(|_| sync_err("sync_zip_write"))?;
    Ok(())
}

fn write_referenced_attachments(
    zip: &mut zip::ZipWriter<&mut Cursor<Vec<u8>>>,
    data_dir: &Path,
    storage: &StorageHandle,
    opts: zip::write::SimpleFileOptions,
    budget: &mut ArchiveBudget,
) -> BistreResult<HashMap<String, String>> {
    let snap = storage.collect_live_storage_refs()?;
    let rel_paths: BTreeSet<String> = snap
        .attachment_rel_paths
        .into_iter()
        .chain(snap.node_meta_jsons.iter().flat_map(|meta| {
            parse_node_attachments(Some(meta.as_str()))
                .into_iter()
                .map(|att| att.blob_rel_path)
        }))
        .filter_map(|rel| sanitize_attachment_rel_path(&rel))
        .collect();
    budget.consume_entries(rel_paths.len())?;

    let mut digests = HashMap::with_capacity(rel_paths.len());
    for rel in rel_paths {
        let (file, file_len) =
            bistre_crypto::fs_confinement::open_regular_file_nofollow(&data_dir.join(&rel))?;
        if file_len > budget.single_cap {
            return Err(sync_err("sync_att_too_large"));
        }
        if file_len > budget.bytes_left {
            return Err(sync_err("sync_archive_too_large"));
        }
        let buf = read_bounded_zip_entry(
            file,
            budget.single_cap,
            "sync_att_read",
            "sync_att_too_large",
        )?;
        budget.consume_bytes(u64::try_from(buf.len()).unwrap_or(u64::MAX))?;
        digests.insert(rel.clone(), bistre_crypto::sha256_hex(&buf));
        write_zip_entry(zip, &rel, &buf, opts)?;
    }
    Ok(digests)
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
    let mut mcp_secrets = Vec::new();
    for vkey in vault.list_keys_with_prefixes(MCP_SECRET_PREFIXES)? {
        if let Some(raw) = vault.get(&vkey)?
            && let Ok(value) = String::from_utf8(raw.to_vec())
            && !value.is_empty()
        {
            mcp_secrets.push(VaultSecretEntry {
                vault_key: vkey,
                value,
            });
        }
    }
    let bundle = SyncProviderBundle {
        format_version: SYNC_FORMAT_VERSION,
        secrets,
        mcp_secrets,
    };
    serde_json::to_vec(&bundle).map_err(|_| sync_err("sync_providers_encode"))
}

fn read_archive_meta(zip: &mut zip::ZipArchive<Cursor<&[u8]>>) -> BistreResult<ArchiveMetaWire> {
    let file = zip
        .by_name(ARCHIVE_META_NAME)
        .map_err(|_| sync_err("sync_meta_missing"))?;
    let buf = read_bounded_zip_entry(file, 64 * 1024, "sync_meta_read", "sync_meta_read")?;
    serde_json::from_slice(&buf).map_err(|_| sync_err("sync_meta_invalid"))
}

fn extract_entry_to_file(
    zip: &mut zip::ZipArchive<Cursor<&[u8]>>,
    entry_name: &str,
    dest_path: &Path,
    total_bytes: &mut u64,
) -> BistreResult<()> {
    let entry = zip
        .by_name(entry_name)
        .map_err(|_| sync_err("sync_db_missing"))?;
    let mut dst = open_private_new_file(dest_path).map_err(|_| io_err("sync_stage_open"))?;

    let remaining = MAX_TOTAL_UNPACK_BYTES.saturating_sub(*total_bytes);
    let mut bounded = entry.take(remaining.saturating_add(1));
    let copied = std::io::copy(&mut bounded, &mut dst).map_err(|_| sync_err("sync_db_extract"))?;
    if copied > remaining {
        return Err(sync_err("sync_archive_too_large"));
    }
    *total_bytes = total_bytes.saturating_add(copied);
    dst.sync_all().map_err(|_| io_err("sync_stage_sync"))?;
    Ok(())
}

fn rollback_database(storage: &StorageHandle, safety_backup_path: &str) {
    if let Err(err) = storage.restore_database(Path::new(safety_backup_path)) {
        tracing::error!(key = err.key.as_key(), "sync database rollback failed");
    }
}

type StagedVaultEntries = (Vec<(String, Zeroizing<Vec<u8>>)>, u32);

fn parse_staged_secrets(
    zip: &mut zip::ZipArchive<Cursor<&[u8]>>,
    total_bytes: &mut u64,
) -> BistreResult<StagedVaultEntries> {
    let Ok(entry) = zip.by_name(ARCHIVE_PROVIDERS_NAME) else {
        return Ok((Vec::new(), 0));
    };
    let buf = Zeroizing::new(read_bounded_zip_entry(
        entry,
        MAX_PROVIDER_BUNDLE_BYTES as u64,
        "sync_providers_read",
        "sync_providers_too_large",
    )?);
    *total_bytes = total_bytes.saturating_add(u64::try_from(buf.len()).unwrap_or(u64::MAX));
    let bundle: SyncProviderBundle =
        serde_json::from_slice(&buf).map_err(|_| sync_err("sync_providers_invalid"))?;
    let mut entries = Vec::new();
    let mut provider_count = 0_u32;
    for item in bundle.secrets {
        let id = item.provider_id.trim();
        let keys = Zeroizing::new(item.api_keys_text.trim().to_owned());
        if id.is_empty() || keys.is_empty() {
            continue;
        }
        entries.push((
            InProcessEngine::vault_key(id),
            Zeroizing::new(keys.as_bytes().to_vec()),
        ));
        provider_count = provider_count.saturating_add(1);
    }
    for item in bundle.mcp_secrets {
        let key = item.vault_key.trim();
        let val = Zeroizing::new(item.value);
        if !MCP_SECRET_PREFIXES.iter().any(|p| key.starts_with(p)) || val.is_empty() {
            continue;
        }
        entries.push((key.to_owned(), Zeroizing::new(val.as_bytes().to_vec())));
    }
    Ok((entries, provider_count))
}

pub(super) fn confined_attachment_path(data_dir: &Path, clean_rel: &str) -> BistreResult<PathBuf> {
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
