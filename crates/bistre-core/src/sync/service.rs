//! Orchestration for snapshot sync configuration, vault credential storage, conflict detection,
//! encrypted push, and verified pull/restore.

use std::{path::Path, sync::Arc};

use bistre_crypto::LocalSecretVault;
use bistre_crypto::snapshot_cipher::{decrypt_snapshot, encrypt_snapshot};
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, RemoteSyncManifest, StoredSyncConfig,
    SyncBackendKind, SyncConfigInput, SyncConfigView, SyncPullResult, SyncPushResult,
    SyncTestResult,
};
use bistre_storage::StorageHandle;
use uuid::Uuid;
use zeroize::Zeroizing;

use crate::{
    sync::archive::{
        StagedSyncArchive, commit_staged_sync_archive, package_sync_archive, stage_sync_archive,
        sync_err,
    },
    sync::backend::{
        PutOutcome, PutPrecondition, SyncBackend, normalize_remote_prefix, validate_sync_endpoint,
    },
    sync::s3::S3Backend,
    sync::webdav::WebDavBackend,
    sync::{MAX_SNAPSHOT_BYTES, SYNC_FORMAT_VERSION},
};

const KV_SYNC_CONFIG_KEY: &str = "sync.snapshot_config_v1";
const VAULT_SYNC_SECRET_KEY: &str = "sync:backend_secret";
const VAULT_SYNC_PASSPHRASE_KEY: &str = "sync:cached_passphrase";

pub(crate) fn load_stored_config(storage: &StorageHandle) -> BistreResult<StoredSyncConfig> {
    let mut cfg = match storage.get_kv_meta(KV_SYNC_CONFIG_KEY)? {
        Some(raw) if !raw.trim().is_empty() => serde_json::from_str::<StoredSyncConfig>(&raw)
            .map_err(|_| crate::tool_spill::err_internal("sync_cfg_decode"))?,
        _ => StoredSyncConfig::default(),
    };
    if cfg.device_id.trim().is_empty() {
        cfg.device_id = Uuid::now_v7().to_string();
        save_stored_config(storage, &cfg)?;
    }
    Ok(cfg)
}

fn encode_stored_config(cfg: &StoredSyncConfig) -> BistreResult<String> {
    serde_json::to_string(cfg).map_err(|_| crate::tool_spill::err_internal("sync_cfg_encode"))
}

fn save_stored_config(storage: &StorageHandle, cfg: &StoredSyncConfig) -> BistreResult<()> {
    storage.set_kv_meta(KV_SYNC_CONFIG_KEY.to_owned(), encode_stored_config(cfg)?)
}

fn to_config_view(
    cfg: &StoredSyncConfig,
    vault: &LocalSecretVault,
) -> BistreResult<SyncConfigView> {
    Ok(cfg.to_view(
        vault.contains(VAULT_SYNC_SECRET_KEY)?,
        vault.contains(VAULT_SYNC_PASSPHRASE_KEY)?,
    ))
}

fn update_vault_secret(
    vault: &LocalSecretVault,
    key: &str,
    clear: bool,
    value: Option<String>,
    trim: bool,
) -> BistreResult<()> {
    if clear {
        return vault.delete(key);
    }
    if let Some(raw) = value {
        let normalized = Zeroizing::new(if trim { raw.trim().to_owned() } else { raw });
        if !normalized.is_empty() {
            vault.put(key, normalized.as_bytes())?;
        }
    }
    Ok(())
}

/// Returns the current non-secret sync configuration and vault presence flags.
pub(crate) fn get_sync_config(
    storage: &StorageHandle,
    vault: &LocalSecretVault,
) -> BistreResult<SyncConfigView> {
    let cfg = load_stored_config(storage)?;
    to_config_view(&cfg, vault)
}

/// Validates and persists non-secret sync config in `kv_meta` and credentials strictly in `vault`.
pub(crate) fn save_sync_config(
    storage: &StorageHandle,
    vault: &LocalSecretVault,
    input: SyncConfigInput,
) -> BistreResult<SyncConfigView> {
    let mut cfg = load_stored_config(storage)?;
    if input.backend != SyncBackendKind::Disabled {
        validate_sync_endpoint(&input.endpoint)?;
    }
    let clean_prefix = normalize_remote_prefix(&input.remote_prefix)?;
    cfg.apply_input(&input, clean_prefix);

    update_vault_secret(
        vault,
        VAULT_SYNC_SECRET_KEY,
        input.clear_secret,
        input.secret,
        true,
    )?;
    update_vault_secret(
        vault,
        VAULT_SYNC_PASSPHRASE_KEY,
        input.clear_cached_passphrase || !input.remember_passphrase,
        input.cached_passphrase,
        false,
    )?;

    save_stored_config(storage, &cfg)?;
    to_config_view(&cfg, vault)
}

fn read_vault_string(
    vault: &LocalSecretVault,
    key: &str,
) -> BistreResult<Option<Zeroizing<String>>> {
    match vault.get(key)? {
        Some(bytes) => {
            let s = String::from_utf8(bytes.to_vec())
                .map_err(|_| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?;
            Ok((!s.is_empty()).then_some(Zeroizing::new(s)))
        }
        None => Ok(None),
    }
}

fn resolve_passphrase(
    vault: &LocalSecretVault,
    explicit: Option<String>,
) -> BistreResult<Zeroizing<String>> {
    if let Some(raw) = explicit
        && !raw.is_empty()
    {
        return Ok(Zeroizing::new(raw));
    }
    read_vault_string(vault, VAULT_SYNC_PASSPHRASE_KEY)?
        .ok_or_else(|| crate::tool_spill::err_invalid("sync_passphrase_required"))
}

fn build_backend(
    cfg: &StoredSyncConfig,
    vault: &LocalSecretVault,
) -> BistreResult<Box<dyn SyncBackend>> {
    let secret = read_vault_string(vault, VAULT_SYNC_SECRET_KEY)?;
    match cfg.backend {
        SyncBackendKind::Disabled => Err(crate::tool_spill::err_invalid("sync_backend_disabled")),
        SyncBackendKind::WebDav => Ok(Box::new(WebDavBackend::new(
            &cfg.endpoint,
            &cfg.remote_prefix,
            &cfg.username,
            secret.as_deref().map(String::as_str),
        )?)),
        SyncBackendKind::S3 => Ok(Box::new(S3Backend::new(
            &cfg.endpoint,
            &cfg.bucket,
            &cfg.region,
            &cfg.remote_prefix,
            &cfg.username,
            secret.as_deref().map_or("", String::as_str),
        )?)),
    }
}

/// Tests connectivity to the configured `WebDAV` or S3 backend and checks for an existing manifest.
pub(crate) async fn test_sync_connection(
    storage: &StorageHandle,
    vault: &LocalSecretVault,
) -> BistreResult<SyncTestResult> {
    let cfg = load_stored_config(storage)?;
    let backend = build_backend(&cfg, vault)?;
    backend.test_connection().await?;
    let remote_manifest = backend.get_manifest().await?.map(|(m, _)| m);
    Ok(SyncTestResult {
        reachable: true,
        has_remote_snapshot: remote_manifest.is_some(),
        remote_manifest,
    })
}

struct SyncContext<'a> {
    data_dir: &'a Path,
    storage: &'a StorageHandle,
    vault: &'a LocalSecretVault,
}

/// Checks for remote conflicts, packages and encrypts a snapshot archive, and uploads it.
pub(crate) async fn push_sync_snapshot(
    data_dir: &Path,
    storage: &Arc<StorageHandle>,
    vault: &Arc<LocalSecretVault>,
    passphrase: Option<String>,
    force_overwrite: bool,
) -> BistreResult<SyncPushResult> {
    let mut cfg = load_stored_config(storage)?;
    let backend = build_backend(&cfg, vault)?;
    let pass = resolve_passphrase(vault, passphrase)?;
    let ctx = SyncContext {
        data_dir,
        storage,
        vault,
    };
    push_with_backend(
        &ctx,
        backend.as_ref(),
        &mut cfg,
        pass.as_bytes(),
        force_overwrite,
    )
    .await
}

async fn push_with_backend(
    ctx: &SyncContext<'_>,
    backend: &dyn SyncBackend,
    cfg: &mut StoredSyncConfig,
    passphrase: &[u8],
    force_overwrite: bool,
) -> BistreResult<SyncPushResult> {
    let SyncContext {
        data_dir,
        storage,
        vault,
    } = *ctx;
    let remote = backend.get_manifest().await?;
    if let Some((ref remote_manifest, _)) = remote
        && !force_overwrite
        && cfg.is_remote_conflict(remote_manifest)
    {
        return Ok(SyncPushResult {
            status: "conflict".to_owned(),
            manifest: None,
            remote_manifest: Some(remote_manifest.clone()),
        });
    }
    let manifest_precondition = PutPrecondition::for_manifest(
        remote.is_some(),
        remote.as_ref().and_then(|(_, etag)| etag.as_deref()),
        force_overwrite,
    )?;

    let now_ms = crate::turn_context::utc_now_unix_ms();
    let (archive_plain, schema_version) =
        package_sync_archive(data_dir, storage, vault, cfg.include_providers, now_ms)?;
    let ciphertext = encrypt_snapshot(passphrase, &archive_plain)?;
    if ciphertext.len() > MAX_SNAPSHOT_BYTES {
        return Err(sync_err("sync_snapshot_too_large"));
    }
    let content_hash = blake3::hash(&ciphertext).to_hex().to_string();
    let next_revision = remote
        .as_ref()
        .map_or(cfg.last_synced_revision, |(m, _)| {
            m.revision.max(cfg.last_synced_revision)
        })
        .saturating_add(1);
    let object_name = format!(
        "snapshots/rev-{next_revision:08}-{}.bsync",
        content_hash.get(..12).unwrap_or("snap")
    );

    let manifest = RemoteSyncManifest {
        format_version: SYNC_FORMAT_VERSION,
        revision: next_revision,
        device_id: cfg.device_id.clone(),
        timestamp_ms: now_ms,
        schema_version,
        snapshot_object: object_name.clone(),
        content_hash: content_hash.clone(),
        ciphertext_bytes: u64::try_from(ciphertext.len()).unwrap_or(u64::MAX),
        includes_providers: cfg.include_providers,
    };

    backend
        .put_object(
            &object_name,
            ciphertext,
            "application/octet-stream",
            PutPrecondition::Unconditional,
        )
        .await?;
    if matches!(
        backend
            .put_manifest(&manifest, manifest_precondition)
            .await?,
        PutOutcome::PreconditionFailed
    ) {
        let latest = backend.get_manifest().await?.map(|(m, _)| m);
        return Ok(SyncPushResult {
            status: "conflict".to_owned(),
            manifest: None,
            remote_manifest: latest,
        });
    }

    cfg.record_synced(manifest.revision, manifest.timestamp_ms, content_hash);
    save_stored_config(storage, cfg)?;

    Ok(SyncPushResult {
        status: "pushed".to_owned(),
        manifest: Some(manifest),
        remote_manifest: remote.map(|(m, _)| m),
    })
}

/// Downloaded, verified, decrypted, and staged sync pull ready for Phase 2 live commit.
pub(crate) struct StagedSyncPull {
    manifest: RemoteSyncManifest,
    staged: StagedSyncArchive,
}

/// Phase 1: Downloads the remote manifest and encrypted snapshot, verifies integrity, decrypts,
/// and stages all stores without acquiring the exclusive maintenance barrier.
pub(crate) async fn stage_sync_pull(
    data_dir: &Path,
    storage: &Arc<StorageHandle>,
    vault: &Arc<LocalSecretVault>,
    passphrase: Option<String>,
) -> BistreResult<StagedSyncPull> {
    let cfg = load_stored_config(storage)?;
    let backend = build_backend(&cfg, vault)?;
    let pass = resolve_passphrase(vault, passphrase)?;
    let ctx = SyncContext {
        data_dir,
        storage,
        vault,
    };
    stage_pull_with_backend(&ctx, backend.as_ref(), cfg, pass.as_bytes()).await
}

async fn stage_pull_with_backend(
    ctx: &SyncContext<'_>,
    backend: &dyn SyncBackend,
    mut local_cfg: StoredSyncConfig,
    passphrase: &[u8],
) -> BistreResult<StagedSyncPull> {
    let (manifest, _) = backend
        .get_manifest()
        .await?
        .ok_or_else(|| crate::tool_spill::err_not_found("sync_remote_empty"))?;
    if manifest.format_version > SYNC_FORMAT_VERSION {
        return Err(sync_err("sync_manifest_unsupported_version"));
    }
    let ciphertext = backend
        .get_object(&manifest.snapshot_object, MAX_SNAPSHOT_BYTES)
        .await?
        .ok_or_else(|| crate::tool_spill::err_not_found("sync_snapshot_missing"))?
        .bytes;
    if blake3::hash(&ciphertext).to_hex().as_str() != manifest.content_hash {
        return Err(sync_err("sync_ciphertext_hash_mismatch"));
    }
    let plaintext = decrypt_snapshot(passphrase, &ciphertext)?;

    // Preserve this device's sync endpoint/device_id and advance its synced revision
    // inside the staged DB before live swap so failed pulls never clobber local identity.
    local_cfg.record_synced(
        manifest.revision,
        crate::turn_context::utc_now_unix_ms(),
        manifest.content_hash.clone(),
    );
    let encoded_cfg = encode_stored_config(&local_cfg)?;
    let staged = stage_sync_archive(
        ctx.data_dir,
        ctx.storage,
        ctx.vault,
        plaintext.as_slice(),
        local_cfg.include_providers,
        &[(KV_SYNC_CONFIG_KEY, encoded_cfg.as_str())],
    )?;

    Ok(StagedSyncPull { manifest, staged })
}

/// Phase 2: Commits a previously staged sync pull onto live SQLite, attachments, and vault.
pub(crate) fn commit_sync_pull(
    data_dir: &Path,
    storage: &StorageHandle,
    vault: &LocalSecretVault,
    staged_pull: StagedSyncPull,
) -> BistreResult<SyncPullResult> {
    let restore = commit_staged_sync_archive(data_dir, storage, vault, staged_pull.staged)?;
    Ok(SyncPullResult {
        manifest: staged_pull.manifest,
        restore,
    })
}
