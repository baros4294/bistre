//! Protocol DTOs for local database restore and encrypted WebDAV/S3 snapshot sync.

use serde::{Deserialize, Serialize};

/// Supported remote snapshot sync backend types.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SyncBackendKind {
    #[default]
    Disabled,
    WebDav,
    S3,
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
