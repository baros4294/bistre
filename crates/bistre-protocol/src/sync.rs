//! Protocol DTOs for local database restore and encrypted WebDAV/S3 snapshot sync.

use serde::{Deserialize, Serialize};

/// Supported remote snapshot sync backend types.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SyncBackendKind {
    WebDav,
    S3,
    #[default]
    #[serde(other)]
    Disabled,
}

impl SyncBackendKind {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Disabled => "disabled",
            Self::WebDav => "webdav",
            Self::S3 => "s3",
        }
    }
}

/// Non-secret snapshot sync configuration and status exposed to the UI.
///
/// Passwords, S3 secret keys, and cached sync passphrases live strictly in the OS vault and are
/// never returned in plaintext here.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Independent sync preference and credential-presence flags serialized for the settings UI."
)]
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct SyncConfigView {
    pub backend: SyncBackendKind,
    pub endpoint: String,
    pub remote_prefix: String,
    pub username: String,
    pub bucket: String,
    pub region: String,
    pub include_providers: bool,
    pub remember_passphrase: bool,
    pub has_credentials: bool,
    pub has_cached_passphrase: bool,
    pub device_id: String,
    pub last_synced_revision: u64,
    pub last_synced_at_ms: i64,
    pub last_synced_hash: String,
}

/// Input payload for updating snapshot sync settings and optional vault-stored credentials.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Independent sync preference and credential-clear flags serialized for RPC input."
)]
#[derive(Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct SyncConfigInput {
    pub backend: SyncBackendKind,
    pub endpoint: String,
    pub remote_prefix: String,
    pub username: String,
    pub bucket: String,
    pub region: String,
    pub include_providers: bool,
    pub remember_passphrase: bool,
    /// Optional `WebDAV` password or S3 secret access key; when `Some`, replaces the vault entry.
    pub secret: Option<String>,
    /// Clears the stored `WebDAV` password / S3 secret key when true.
    pub clear_secret: bool,
    /// Optional sync encryption passphrase to cache in the OS vault when `remember_passphrase` is true.
    pub cached_passphrase: Option<String>,
    /// Clears any cached sync encryption passphrase from the OS vault when true.
    pub clear_cached_passphrase: bool,
}

impl core::fmt::Debug for SyncConfigInput {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("SyncConfigInput")
            .field("backend", &self.backend)
            .field("endpoint", &self.endpoint)
            .field("remote_prefix", &self.remote_prefix)
            .field("username", &self.username)
            .field("bucket", &self.bucket)
            .field("region", &self.region)
            .field("include_providers", &self.include_providers)
            .field("remember_passphrase", &self.remember_passphrase)
            .field("secret", &self.secret.as_ref().map(|_| "[REDACTED]"))
            .field("clear_secret", &self.clear_secret)
            .field(
                "cached_passphrase",
                &self.cached_passphrase.as_ref().map(|_| "[REDACTED]"),
            )
            .field("clear_cached_passphrase", &self.clear_cached_passphrase)
            .finish()
    }
}

/// Remote manifest JSON written beside encrypted snapshot objects for conflict detection.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RemoteSyncManifest {
    pub format_version: u32,
    pub revision: u64,
    pub device_id: String,
    pub timestamp_ms: i64,
    pub schema_version: u32,
    pub snapshot_object: String,
    pub content_hash: String,
    pub ciphertext_bytes: u64,
    pub includes_providers: bool,
}

/// Summary returned after restoring a local SQLite backup or unpacked sync snapshot.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RestoreDatabaseResult {
    pub safety_backup_path: String,
    pub schema_version: u32,
    pub thread_count: u64,
    pub node_count: u64,
    pub restored_attachments: u32,
    pub restored_providers: u32,
}

/// Result of testing connectivity to the configured `WebDAV` or S3 sync backend.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SyncTestResult {
    pub reachable: bool,
    pub has_remote_snapshot: bool,
    pub remote_manifest: Option<RemoteSyncManifest>,
}

/// Outcome of pushing an encrypted workspace snapshot to the remote backend.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SyncPushResult {
    /// `"pushed"` when uploaded cleanly, or `"conflict"` when a newer/divergent remote snapshot exists.
    pub status: String,
    pub manifest: Option<RemoteSyncManifest>,
    pub remote_manifest: Option<RemoteSyncManifest>,
}

/// Outcome of pulling and restoring an encrypted workspace snapshot from the remote backend.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SyncPullResult {
    pub manifest: RemoteSyncManifest,
    pub restore: RestoreDatabaseResult,
}

/// Persisted non-secret sync configuration stored under `kv_meta["sync.snapshot_config_v1"]`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct StoredSyncConfig {
    pub backend: SyncBackendKind,
    pub endpoint: String,
    pub remote_prefix: String,
    pub username: String,
    pub bucket: String,
    pub region: String,
    pub include_providers: bool,
    pub remember_passphrase: bool,
    pub device_id: String,
    pub last_synced_revision: u64,
    pub last_synced_at_ms: i64,
    pub last_synced_hash: String,
}

impl StoredSyncConfig {
    /// Projects persisted sync settings and vault credential presence into a UI-safe view.
    #[must_use]
    pub fn to_view(&self, has_credentials: bool, has_cached_passphrase: bool) -> SyncConfigView {
        SyncConfigView {
            backend: self.backend,
            endpoint: self.endpoint.clone(),
            remote_prefix: self.remote_prefix.clone(),
            username: self.username.clone(),
            bucket: self.bucket.clone(),
            region: self.region.clone(),
            include_providers: self.include_providers,
            remember_passphrase: self.remember_passphrase,
            has_credentials,
            has_cached_passphrase,
            device_id: self.device_id.clone(),
            last_synced_revision: self.last_synced_revision,
            last_synced_at_ms: self.last_synced_at_ms,
            last_synced_hash: self.last_synced_hash.clone(),
        }
    }

    /// Returns true if a remote manifest is newer or diverges from our last synced revision.
    #[must_use]
    pub fn is_remote_conflict(&self, remote: &RemoteSyncManifest) -> bool {
        remote.revision > self.last_synced_revision
            || (remote.revision == self.last_synced_revision
                && !self.last_synced_hash.is_empty()
                && remote.content_hash != self.last_synced_hash)
    }

    /// Applies non-secret user configuration fields from a [`SyncConfigInput`].
    pub fn apply_input(&mut self, input: &SyncConfigInput, clean_prefix: String) {
        self.backend = input.backend;
        input.endpoint.trim().clone_into(&mut self.endpoint);
        self.remote_prefix = clean_prefix;
        input.username.trim().clone_into(&mut self.username);
        input.bucket.trim().clone_into(&mut self.bucket);
        input.region.trim().clone_into(&mut self.region);
        self.include_providers = input.include_providers;
        self.remember_passphrase = input.remember_passphrase;
    }

    /// Records the latest synced revision, timestamp, and ciphertext content hash.
    pub fn record_synced(&mut self, revision: u64, at_ms: i64, content_hash: String) {
        self.last_synced_revision = revision;
        self.last_synced_at_ms = at_ms;
        self.last_synced_hash = content_hash;
    }
}

/// Metadata header stored inside encrypted sync ZIP archives (`archive_meta.json`).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SyncArchiveMeta {
    pub format_version: u32,
    pub schema_version: u32,
    pub created_at_ms: i64,
    pub includes_providers: bool,
}

/// Provider API key payload inside `providers.json` in a sync archive.
#[derive(Clone, Serialize, Deserialize)]
pub struct ProviderSecretEntry {
    pub provider_id: String,
    pub api_keys_text: String,
}

impl std::fmt::Debug for ProviderSecretEntry {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ProviderSecretEntry")
            .field("provider_id", &self.provider_id)
            .field("api_keys_text", &"[REDACTED]")
            .finish()
    }
}

/// Named vault secret payload (e.g. MCP credentials) inside `providers.json` in a sync archive.
#[derive(Clone, Serialize, Deserialize)]
pub struct VaultSecretEntry {
    pub vault_key: String,
    pub value: String,
}

impl std::fmt::Debug for VaultSecretEntry {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("VaultSecretEntry")
            .field("vault_key", &self.vault_key)
            .field("value", &"[REDACTED]")
            .finish()
    }
}

/// Optional encrypted secret bundle (`providers.json`) packaged inside a sync archive.
#[derive(Clone, Default, Serialize, Deserialize)]
pub struct SyncProviderBundle {
    pub format_version: u32,
    pub secrets: Vec<ProviderSecretEntry>,
    #[serde(default)]
    pub mcp_secrets: Vec<VaultSecretEntry>,
}

impl std::fmt::Debug for SyncProviderBundle {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SyncProviderBundle")
            .field("format_version", &self.format_version)
            .field("secrets", &"[REDACTED]")
            .field("mcp_secrets", &"[REDACTED]")
            .finish()
    }
}

/// Validates that `raw` is a clean relative path strictly under `attachments/` with zero traversal.
#[must_use]
pub fn sanitize_attachment_rel_path(raw: &str) -> Option<String> {
    let normalized = raw.trim().replace('\\', "/");
    let stripped = normalized.strip_prefix("attachments/")?;
    if stripped.is_empty() || stripped.contains(':') || stripped.chars().any(char::is_control) {
        return None;
    }
    let mut parts = Vec::new();
    for comp in std::path::Path::new(stripped).components() {
        match comp {
            std::path::Component::Normal(seg) => {
                let s = seg.to_str()?;
                if s.is_empty() {
                    return None;
                }
                parts.push(s);
            }
            _ => return None,
        }
    }
    (!parts.is_empty()).then(|| format!("attachments/{}", parts.join("/")))
}

/// Normalizes a relative remote prefix (e.g. `"/bistre/sync/"` -> `"bistre/sync"`), rejecting
/// traversal segments (`..`) or control characters.
pub fn normalize_remote_prefix(raw: &str) -> crate::BistreResult<String> {
    let trimmed = raw.trim().replace('\\', "/");
    let mut parts = Vec::new();
    for seg in trimmed.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." || seg.chars().any(char::is_control) {
            return Err(crate::BistreError::with_detail(
                crate::DiagnosticKey::InvalidInput,
                "sync_prefix_invalid",
            ));
        }
        parts.push(seg);
    }
    Ok(parts.join("/"))
}

/// Joins an optional normalized prefix and a validated relative key (`manifest.json`, `snapshots/...`).
pub fn join_remote_key(prefix: &str, rel_key: &str) -> crate::BistreResult<String> {
    let clean_rel = normalize_remote_prefix(rel_key)?;
    if clean_rel.is_empty() {
        return Err(crate::BistreError::with_detail(
            crate::DiagnosticKey::InvalidInput,
            "sync_key_empty",
        ));
    }
    if prefix.is_empty() {
        Ok(clean_rel)
    } else {
        Ok(format!("{prefix}/{clean_rel}"))
    }
}

/// Downloaded remote object bytes alongside its optional HTTP `ETag` validator.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteObject {
    pub bytes: Vec<u8>,
    pub etag: Option<String>,
}

/// Conditional write precondition applied to remote `PUT` requests.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PutPrecondition {
    Unconditional,
    IfNoneMatch,
    IfMatch(String),
}

impl PutPrecondition {
    /// Returns the conditional HTTP header `(name, value)` pair, or `None` when unconditional.
    #[must_use]
    pub fn header_pair(&self) -> Option<(&'static str, &str)> {
        match self {
            Self::Unconditional => None,
            Self::IfNoneMatch => Some(("if-none-match", "*")),
            Self::IfMatch(etag) => Some(("if-match", etag.as_str())),
        }
    }

    /// Resolves the CAS write precondition for `manifest.json` from the fetched remote state.
    pub fn for_manifest(
        has_remote: bool,
        etag: Option<&str>,
        force_overwrite: bool,
    ) -> crate::BistreResult<Self> {
        match (has_remote, etag) {
            (false, _) | (true, None) if force_overwrite => Ok(Self::Unconditional),
            (false, _) => Ok(Self::IfNoneMatch),
            (true, Some(tag)) => Ok(Self::IfMatch(tag.to_owned())),
            (true, None) => Err(crate::BistreError::with_detail(
                crate::DiagnosticKey::SyncFailed,
                "sync_manifest_etag_missing",
            )),
        }
    }
}

/// Reads from `entry` up to `cap + 1` bytes, failing closed with `large_detail` if `cap` is
/// exceeded so growing files or oversized archive entries are never silently truncated.
pub fn read_bounded_sync_entry(
    entry: impl std::io::Read,
    cap: u64,
    read_detail: &'static str,
    large_detail: &'static str,
) -> crate::BistreResult<Vec<u8>> {
    use std::io::Read as _;
    let err = |detail: &'static str| {
        crate::BistreError::with_detail(crate::DiagnosticKey::SyncFailed, detail)
    };
    let mut buf = Vec::new();
    let read_n = entry
        .take(cap.saturating_add(1))
        .read_to_end(&mut buf)
        .map_err(|_| err(read_detail))?;
    if u64::try_from(read_n).unwrap_or(u64::MAX) > cap {
        return Err(err(large_detail));
    }
    Ok(buf)
}

/// Outcome of a remote object `PUT` operation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PutOutcome {
    Written,
    PreconditionFailed,
}

/// Remaining entry count, total byte budget, and per-attachment cap for sync archive packaging.
#[derive(Debug, Clone, Copy)]
pub struct SyncArchiveBudget {
    pub entries_left: usize,
    pub bytes_left: u64,
    pub single_cap: u64,
}

impl SyncArchiveBudget {
    /// Consumes `count` entries from the remaining archive entry budget.
    pub fn consume_entries(&mut self, count: usize) -> crate::BistreResult<()> {
        self.entries_left = self.entries_left.checked_sub(count).ok_or_else(|| {
            crate::BistreError::with_detail(
                crate::DiagnosticKey::SyncFailed,
                "sync_zip_too_many_entries",
            )
        })?;
        Ok(())
    }

    /// Consumes `added` bytes from the remaining uncompressed archive byte budget.
    pub fn consume_bytes(&mut self, added: u64) -> crate::BistreResult<()> {
        self.bytes_left = self.bytes_left.checked_sub(added).ok_or_else(|| {
            crate::BistreError::with_detail(
                crate::DiagnosticKey::SyncFailed,
                "sync_archive_too_large",
            )
        })?;
        Ok(())
    }
}
