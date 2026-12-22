//! Orchestration for snapshot sync configuration, vault credential storage, conflict detection,
//! encrypted push, and verified pull/restore.

use std::path::Path;
use std::sync::Arc;

use bistre_crypto::LocalSecretVault;
use bistre_crypto::snapshot_cipher::{decrypt_snapshot, encrypt_snapshot};
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, RemoteSyncManifest, SyncBackendKind, SyncConfigInput,
    SyncConfigView, SyncPullResult, SyncPushResult, SyncTestResult,
};
use bistre_storage::StorageHandle;
use serde::{Deserialize, Serialize};
use uuid::Uuid;
use zeroize::Zeroizing;

use crate::sync::archive::{package_sync_archive, unpack_sync_archive};
use crate::sync::backend::{SyncBackend, normalize_remote_prefix, validate_sync_endpoint};
use crate::sync::s3::S3Backend;
use crate::sync::webdav::WebDavBackend;
use crate::sync::{MAX_SNAPSHOT_BYTES, SYNC_FORMAT_VERSION};

const KV_SYNC_CONFIG_KEY: &str = "sync.snapshot_config_v1";
const VAULT_SYNC_SECRET_KEY: &str = "sync:backend_secret";
const VAULT_SYNC_PASSPHRASE_KEY: &str = "sync:cached_passphrase";

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
struct StoredSyncConfig {
    backend: SyncBackendKind,
    endpoint: String,
    remote_prefix: String,
    username: String,
    bucket: String,
    region: String,
    include_providers: bool,
    remember_passphrase: bool,
    device_id: String,
    last_synced_revision: u64,
    last_synced_at_ms: i64,
    last_synced_hash: String,
}

fn load_stored_config(storage: &StorageHandle) -> BistreResult<StoredSyncConfig> {
    let mut cfg = match storage.get_kv_meta(KV_SYNC_CONFIG_KEY)? {
        Some(raw) if !raw.trim().is_empty() => serde_json::from_str::<StoredSyncConfig>(&raw)
            .map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InternalError, "sync_cfg_decode")
            })?,
        _ => StoredSyncConfig::default(),
    };
    if cfg.device_id.trim().is_empty() {
        cfg.device_id = Uuid::now_v7().to_string();
        save_stored_config(storage, &cfg)?;
    }
    Ok(cfg)
}

fn save_stored_config(storage: &StorageHandle, cfg: &StoredSyncConfig) -> BistreResult<()> {
    let encoded = serde_json::to_string(cfg)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "sync_cfg_encode"))?;
    storage.set_kv_meta(KV_SYNC_CONFIG_KEY.to_owned(), encoded)
}

fn to_config_view(
    cfg: &StoredSyncConfig,
    vault: &LocalSecretVault,
) -> BistreResult<SyncConfigView> {
    let has_credentials = vault.contains(VAULT_SYNC_SECRET_KEY)?;
    let has_cached_passphrase = vault.contains(VAULT_SYNC_PASSPHRASE_KEY)?;
    Ok(SyncConfigView {
        backend: cfg.backend,
        endpoint: cfg.endpoint.clone(),
        remote_prefix: cfg.remote_prefix.clone(),
        username: cfg.username.clone(),
        bucket: cfg.bucket.clone(),
        region: cfg.region.clone(),
        include_providers: cfg.include_providers,
        remember_passphrase: cfg.remember_passphrase,
        has_credentials,
        has_cached_passphrase,
        device_id: cfg.device_id.clone(),
        last_synced_revision: cfg.last_synced_revision,
        last_synced_at_ms: cfg.last_synced_at_ms,
        last_synced_hash: cfg.last_synced_hash.clone(),
    })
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
    cfg.backend = input.backend;
    input.endpoint.trim().clone_into(&mut cfg.endpoint);
    cfg.remote_prefix = clean_prefix;
    input.username.trim().clone_into(&mut cfg.username);
    input.bucket.trim().clone_into(&mut cfg.bucket);
    input.region.trim().clone_into(&mut cfg.region);
    cfg.include_providers = input.include_providers;
    cfg.remember_passphrase = input.remember_passphrase;

    if input.clear_secret {
        vault.delete(VAULT_SYNC_SECRET_KEY)?;
    } else if let Some(secret) = input.secret {
        let clean = Zeroizing::new(secret.trim().to_owned());
        if !clean.is_empty() {
            vault.put(VAULT_SYNC_SECRET_KEY, clean.as_bytes())?;
        }
    }

    if input.clear_cached_passphrase || !input.remember_passphrase {
        vault.delete(VAULT_SYNC_PASSPHRASE_KEY)?;
    } else if let Some(pass) = input.cached_passphrase {
        let clean = Zeroizing::new(pass);
        if !clean.is_empty() {
            vault.put(VAULT_SYNC_PASSPHRASE_KEY, clean.as_bytes())?;
        }
    }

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
    read_vault_string(vault, VAULT_SYNC_PASSPHRASE_KEY)?.ok_or_else(|| {
        BistreError::with_detail(DiagnosticKey::InvalidInput, "sync_passphrase_required")
    })
}

fn build_backend(
    cfg: &StoredSyncConfig,
    vault: &LocalSecretVault,
) -> BistreResult<Box<dyn SyncBackend>> {
    let secret = read_vault_string(vault, VAULT_SYNC_SECRET_KEY)?;
    match cfg.backend {
        SyncBackendKind::Disabled => Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "sync_backend_disabled",
        )),
        SyncBackendKind::WebDav => {
            let backend = WebDavBackend::new(
                &cfg.endpoint,
                &cfg.remote_prefix,
                &cfg.username,
                secret.as_deref().map(String::as_str),
            )?;
            Ok(Box::new(backend))
        }
        SyncBackendKind::S3 => {
            let secret_str = secret.as_deref().map_or("", String::as_str);
            let backend = S3Backend::new(
                &cfg.endpoint,
                &cfg.bucket,
                &cfg.region,
                &cfg.remote_prefix,
                &cfg.username,
                secret_str,
            )?;
            Ok(Box::new(backend))
        }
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
    let remote_manifest = backend.get_manifest().await?;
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
    if let Some(ref remote_manifest) = remote
        && !force_overwrite
        && is_remote_conflict(cfg, remote_manifest)
    {
        return Ok(SyncPushResult {
            status: "conflict".to_owned(),
            manifest: None,
            remote_manifest: Some(remote_manifest.clone()),
        });
    }

    let now_ms = crate::turn_context::utc_now_unix_ms();
    let (archive_plain, schema_version) =
        package_sync_archive(data_dir, storage, vault, cfg.include_providers, now_ms)?;
    let ciphertext = encrypt_snapshot(passphrase, &archive_plain)?;
    let content_hash = blake3::hash(&ciphertext).to_hex().to_string();
    let next_revision = remote
        .as_ref()
        .map_or(cfg.last_synced_revision, |m| {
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
        .put_object(&object_name, ciphertext, "application/octet-stream")
        .await?;
    backend.put_manifest(&manifest).await?;

    cfg.last_synced_revision = manifest.revision;
    cfg.last_synced_at_ms = manifest.timestamp_ms;
    cfg.last_synced_hash = content_hash;
    save_stored_config(storage, cfg)?;

    Ok(SyncPushResult {
        status: "pushed".to_owned(),
        manifest: Some(manifest),
        remote_manifest: remote,
    })
}

/// Downloads the remote manifest and encrypted snapshot, verifies integrity and decrypts, then
/// restores the workspace while preserving the local device's sync configuration.
pub(crate) async fn pull_sync_snapshot(
    data_dir: &Path,
    storage: &Arc<StorageHandle>,
    vault: &Arc<LocalSecretVault>,
    passphrase: Option<String>,
) -> BistreResult<SyncPullResult> {
    let cfg = load_stored_config(storage)?;
    let backend = build_backend(&cfg, vault)?;
    let pass = resolve_passphrase(vault, passphrase)?;
    pull_with_backend(
        data_dir,
        storage,
        vault,
        backend.as_ref(),
        cfg,
        pass.as_bytes(),
    )
    .await
}

async fn pull_with_backend(
    data_dir: &Path,
    storage: &StorageHandle,
    vault: &LocalSecretVault,
    backend: &dyn SyncBackend,
    mut local_cfg: StoredSyncConfig,
    passphrase: &[u8],
) -> BistreResult<SyncPullResult> {
    let manifest = backend.get_manifest().await?.ok_or_else(|| {
        BistreError::with_detail(DiagnosticKey::StorageNotFound, "sync_remote_empty")
    })?;
    if manifest.format_version > SYNC_FORMAT_VERSION {
        return Err(BistreError::with_detail(
            DiagnosticKey::SyncFailed,
            "sync_manifest_unsupported_version",
        ));
    }
    let ciphertext = backend
        .get_object(&manifest.snapshot_object, MAX_SNAPSHOT_BYTES)
        .await?
        .ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "sync_snapshot_missing")
        })?;
    let actual_hash = blake3::hash(&ciphertext).to_hex().to_string();
    if actual_hash != manifest.content_hash {
        return Err(BistreError::with_detail(
            DiagnosticKey::SyncFailed,
            "sync_ciphertext_hash_mismatch",
        ));
    }
    let plaintext = decrypt_snapshot(passphrase, &ciphertext)?;

    // Preserve this device's sync endpoint/device_id and advance its synced revision
    // inside the staged DB before live swap so failed pulls never clobber local identity.
    local_cfg.last_synced_revision = manifest.revision;
    local_cfg.last_synced_at_ms = crate::turn_context::utc_now_unix_ms();
    local_cfg.last_synced_hash = manifest.content_hash.clone();
    let encoded_cfg = serde_json::to_string(&local_cfg)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "sync_cfg_encode"))?;
    let restore = unpack_sync_archive(
        data_dir,
        storage,
        vault,
        plaintext.as_slice(),
        local_cfg.include_providers,
        &[(KV_SYNC_CONFIG_KEY, encoded_cfg.as_str())],
    )?;

    Ok(SyncPullResult { manifest, restore })
}

fn is_remote_conflict(local: &StoredSyncConfig, remote: &RemoteSyncManifest) -> bool {
    if remote.revision > local.last_synced_revision {
        return true;
    }
    if remote.revision == local.last_synced_revision
        && !local.last_synced_hash.is_empty()
        && remote.content_hash != local.last_synced_hash
    {
        return true;
    }
    false
}
