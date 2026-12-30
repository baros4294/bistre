//! Stable localization-keyed diagnostic codes, HTTP retry metadata, and structured domain errors.

use crate::ThinDeserialize;
use core::fmt;
use serde::{Deserialize, Serialize};

/// Stable, localization-keyed diagnostic codes emitted by pure Rust crates.
///
/// UI layers resolve each dot-key through the active ICU localization catalog.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
pub enum DiagnosticKey {
    #[serde(rename = "diag.ok")]
    Ok,
    #[serde(rename = "diag.storage.busy")]
    StorageBusy,
    #[serde(rename = "diag.storage.disk_full")]
    StorageDiskFull,
    #[serde(rename = "diag.storage.migration_failed")]
    StorageMigrationFailed,
    #[serde(rename = "diag.storage.not_found")]
    StorageNotFound,
    #[serde(rename = "diag.crypto.signature_invalid")]
    CryptoSignatureInvalid,
    #[serde(rename = "diag.crypto.vault_unavailable")]
    CryptoVaultUnavailable,
    #[serde(rename = "diag.network.captive_portal")]
    NetworkCaptivePortal,
    #[serde(rename = "diag.tool.edit_hash_mismatch")]
    ToolEditHashMismatch,
    #[serde(rename = "diag.wallet.ceiling_exceeded")]
    WalletCeilingExceeded,
    #[serde(rename = "diag.provider.not_configured")]
    ProviderNotConfigured,
    #[serde(rename = "diag.provider.model_required")]
    ProviderModelRequired,
    #[serde(rename = "diag.provider.auth_failed")]
    ProviderAuthFailed,
    #[serde(rename = "diag.provider.request_failed")]
    ProviderRequestFailed,
    #[serde(rename = "diag.ota.check_failed")]
    OtaCheckFailed,
    #[serde(rename = "diag.ota.active_runs_deferred")]
    OtaActiveRunsDeferred,
    #[serde(rename = "diag.ota.managed_externally")]
    OtaManagedExternally,
    /// The system installer did not install the update (password prompt dismissed, or the
    /// package tool failed or is missing).
    #[serde(rename = "diag.ota.install_failed")]
    OtaInstallFailed,
    #[serde(rename = "diag.export.failed")]
    ExportFailed,
    #[serde(rename = "diag.validation.invalid_input")]
    InvalidInput,
    #[serde(rename = "diag.runtime.already_running")]
    RuntimeAlreadyRunning,
    #[serde(rename = "diag.runtime.not_initialized")]
    RuntimeNotInitialized,
    #[serde(rename = "diag.run.indeterminate_halt")]
    RunIndeterminateHalt,
    #[serde(rename = "diag.run.interrupted")]
    RunInterrupted,
    #[serde(rename = "diag.run.backoff_waiting")]
    RunBackoffWaiting,
    #[serde(rename = "diag.power.guard_degraded")]
    PowerGuardDegraded,
    #[serde(rename = "diag.daemon.unavailable")]
    DaemonUnavailable,
    /// The desktop IPC event stream disconnected from `bistre-daemon` after reconnect exhaustion.
    #[serde(rename = "diag.daemon.disconnected")]
    DaemonDisconnected,
    #[serde(rename = "diag.network.destination_blocked")]
    NetworkDestinationBlocked,
    #[serde(rename = "diag.provider.rate_limited")]
    ProviderRateLimited,
    #[serde(rename = "diag.provider.quota_exhausted")]
    ProviderQuotaExhausted,
    #[serde(rename = "diag.provider.stream_interrupted")]
    ProviderStreamInterrupted,
    /// Persistent mode is automatically continuing an interrupted or incomplete reply.
    #[serde(rename = "diag.provider.auto_continuing")]
    ProviderAutoContinuing,
    #[serde(rename = "diag.provider.context_overflow")]
    ProviderContextOverflow,
    #[serde(rename = "diag.provider.request_healed")]
    ProviderRequestHealed,
    #[serde(rename = "diag.tool.stale_read")]
    ToolStaleRead,
    #[serde(rename = "diag.tool.approval_required")]
    ToolApprovalRequired,
    #[serde(rename = "diag.ota.integrity_failed")]
    OtaIntegrityFailed,
    #[serde(rename = "diag.ota.signing_key_missing")]
    OtaSigningKeyMissing,
    #[serde(rename = "diag.wallet.check_unavailable")]
    WalletCheckUnavailable,
    /// The model's price is unknown, so the request cannot be checked against an active cap.
    #[serde(rename = "diag.wallet.price_unknown")]
    WalletPriceUnknown,
    /// The provider reported no usage (stream stopped before its usage frame); the request was
    /// billed from the input estimate plus the output counted locally.
    #[serde(rename = "diag.wallet.usage_estimated")]
    WalletUsageEstimated,
    /// A disk read or write failed (for example after the computer woke from sleep). The
    /// database connection is reopened; trying again usually works.
    #[serde(rename = "diag.storage.io_error")]
    StorageIoError,
    /// A path outside what a tool or import may touch was refused.
    #[serde(rename = "diag.tool.path_denied")]
    ToolPathDenied,
    /// The run reached its step limit while the model still wanted to go on.
    #[serde(rename = "diag.run.step_limit_reached")]
    RunStepLimitReached,
    /// An attachment could not be sent (missing or too large); the model got a note instead.
    #[serde(rename = "diag.attachment.not_sent")]
    AttachmentNotSent,
    /// Live voice could not start the microphone, so the session was ended.
    #[serde(rename = "diag.voice.mic_unavailable")]
    VoiceMicUnavailable,
    /// The reply hit the model's output limit and stopped early; Continue asks for more.
    #[serde(rename = "diag.provider.reply_truncated")]
    ProviderReplyTruncated,
    /// The provider declined or filtered the reply.
    #[serde(rename = "diag.provider.reply_refused")]
    ProviderReplyRefused,
    /// The update manifest is in a format this version cannot read.
    #[serde(rename = "diag.ota.manifest_unsupported")]
    OtaManifestUnsupported,
    /// The release has no update file for this kind of device.
    #[serde(rename = "diag.ota.no_asset_for_platform")]
    OtaNoAssetForPlatform,
    /// The full-text search index is corrupt; search runs as a slower plain scan until rebuilt.
    #[serde(rename = "diag.storage.search_index_corrupt")]
    StorageSearchIndexCorrupt,
    /// A node's parent belongs to another thread (or does not exist).
    #[serde(rename = "diag.storage.parent_thread_mismatch")]
    StorageParentThreadMismatch,
    /// The workspace has hooks in `.bistre/hooks.json` that the user has not approved yet.
    #[serde(rename = "diag.hooks.approval_required")]
    HooksApprovalRequired,
    /// An imported settings file loosens trust or spend limits and requires confirmation.
    #[serde(rename = "diag.import.loosens_safety")]
    ImportLoosensSafety,
    /// The provider this chat or assistant is pinned to is turned off, missing, or has no key.
    #[serde(rename = "diag.provider.pinned_unavailable")]
    ProviderPinnedUnavailable,
    /// A custom provider header is not allowed (reserved, credential, or invalid).
    #[serde(rename = "diag.provider.headers_invalid")]
    ProviderHeadersInvalid,
    /// Saved custom headers were removed because the provider's server address changed.
    #[serde(rename = "diag.provider.headers_cleared")]
    ProviderHeadersCleared,
    /// The custom request body is not a JSON object.
    #[serde(rename = "diag.provider.body_invalid")]
    ProviderBodyInvalid,
    #[serde(rename = "diag.tool.tier_blocked")]
    ToolTierBlocked,
    /// The remote sync snapshot is newer than the local revision; pull first or confirm overwrite.
    #[serde(rename = "diag.sync.conflict")]
    SyncConflict,
    /// Snapshot sync transfer, authentication, or decryption failed.
    #[serde(rename = "diag.sync.failed")]
    SyncFailed,
    /// An MCP server connection, handshake, or JSON-RPC request failed.
    #[serde(rename = "diag.mcp.request_failed")]
    McpRequestFailed,
    #[serde(rename = "diag.internal.error")]
    InternalError,
    /// Unrecognized diagnostic key emitted by a newer protocol peer.
    #[serde(other)]
    Unknown,
}

impl fmt::Display for DiagnosticKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_key())
    }
}

impl std::error::Error for DiagnosticKey {}

impl DiagnosticKey {
    /// Returns the canonical ICU catalog lookup key.
    pub const fn as_key(self) -> &'static str {
        match self {
            Self::Ok => "diag.ok",
            Self::StorageBusy => "diag.storage.busy",
            Self::StorageDiskFull => "diag.storage.disk_full",
            Self::StorageMigrationFailed => "diag.storage.migration_failed",
            Self::StorageNotFound => "diag.storage.not_found",
            Self::CryptoSignatureInvalid => "diag.crypto.signature_invalid",
            Self::CryptoVaultUnavailable => "diag.crypto.vault_unavailable",
            Self::NetworkCaptivePortal => "diag.network.captive_portal",
            Self::ToolEditHashMismatch => "diag.tool.edit_hash_mismatch",
            Self::WalletCeilingExceeded => "diag.wallet.ceiling_exceeded",
            Self::ProviderNotConfigured => "diag.provider.not_configured",
            Self::ProviderModelRequired => "diag.provider.model_required",
            Self::ProviderAuthFailed => "diag.provider.auth_failed",
            Self::ProviderRequestFailed => "diag.provider.request_failed",
            Self::OtaCheckFailed => "diag.ota.check_failed",
            Self::OtaActiveRunsDeferred => "diag.ota.active_runs_deferred",
            Self::OtaManagedExternally => "diag.ota.managed_externally",
            Self::OtaInstallFailed => "diag.ota.install_failed",
            Self::ExportFailed => "diag.export.failed",
            Self::InvalidInput => "diag.validation.invalid_input",
            Self::RuntimeAlreadyRunning => "diag.runtime.already_running",
            Self::RuntimeNotInitialized => "diag.runtime.not_initialized",
            Self::RunIndeterminateHalt => "diag.run.indeterminate_halt",
            Self::RunInterrupted => "diag.run.interrupted",
            Self::RunBackoffWaiting => "diag.run.backoff_waiting",
            Self::PowerGuardDegraded => "diag.power.guard_degraded",
            Self::DaemonUnavailable => "diag.daemon.unavailable",
            Self::DaemonDisconnected => "diag.daemon.disconnected",
            Self::NetworkDestinationBlocked => "diag.network.destination_blocked",
            Self::ProviderRateLimited => "diag.provider.rate_limited",
            Self::ProviderQuotaExhausted => "diag.provider.quota_exhausted",
            Self::ProviderStreamInterrupted => "diag.provider.stream_interrupted",
            Self::ProviderAutoContinuing => "diag.provider.auto_continuing",
            Self::ProviderContextOverflow => "diag.provider.context_overflow",
            Self::ProviderRequestHealed => "diag.provider.request_healed",
            Self::ToolStaleRead => "diag.tool.stale_read",
            Self::ToolApprovalRequired => "diag.tool.approval_required",
            Self::OtaIntegrityFailed => "diag.ota.integrity_failed",
            Self::OtaSigningKeyMissing => "diag.ota.signing_key_missing",
            Self::WalletCheckUnavailable => "diag.wallet.check_unavailable",
            Self::WalletUsageEstimated => "diag.wallet.usage_estimated",
            Self::WalletPriceUnknown => "diag.wallet.price_unknown",
            Self::ToolPathDenied => "diag.tool.path_denied",
            Self::RunStepLimitReached => "diag.run.step_limit_reached",
            Self::AttachmentNotSent => "diag.attachment.not_sent",
            Self::VoiceMicUnavailable => "diag.voice.mic_unavailable",
            Self::ProviderReplyTruncated => "diag.provider.reply_truncated",
            Self::ProviderReplyRefused => "diag.provider.reply_refused",
            Self::OtaManifestUnsupported => "diag.ota.manifest_unsupported",
            Self::OtaNoAssetForPlatform => "diag.ota.no_asset_for_platform",
            Self::StorageIoError => "diag.storage.io_error",
            Self::StorageSearchIndexCorrupt => "diag.storage.search_index_corrupt",
            Self::StorageParentThreadMismatch => "diag.storage.parent_thread_mismatch",
            Self::HooksApprovalRequired => "diag.hooks.approval_required",
            Self::ImportLoosensSafety => "diag.import.loosens_safety",
            Self::ProviderPinnedUnavailable => "diag.provider.pinned_unavailable",
            Self::ProviderHeadersInvalid => "diag.provider.headers_invalid",
            Self::ProviderBodyInvalid => "diag.provider.body_invalid",
            Self::ProviderHeadersCleared => "diag.provider.headers_cleared",
            Self::ToolTierBlocked => "diag.tool.tier_blocked",
            Self::SyncConflict => "diag.sync.conflict",
            Self::SyncFailed => "diag.sync.failed",
            Self::McpRequestFailed => "diag.mcp.request_failed",
            Self::InternalError => "diag.internal.error",
            Self::Unknown => "diag.unknown",
        }
    }
}

/// Typed HTTP retry metadata carried on provider HTTP failure errors.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
pub struct HttpRetryMeta {
    pub status: u16,
    pub transient: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry_after_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

impl HttpRetryMeta {
    /// Formats a bounded diagnostic detail string for UI display and logs.
    #[must_use]
    pub fn format_detail(&self) -> String {
        let mut detail = format!("http_{}", self.status);
        if self.transient && self.status == 400 {
            detail.push_str(";transient");
        }
        if let Some(ms) = self.retry_after_ms {
            detail.push_str(";retry_after_ms=");
            detail.push_str(&ms.to_string());
        }
        if let Some(reason) = self.reason.as_deref().filter(|r| !r.is_empty()) {
            detail.push_str(";reason=");
            detail.push_str(reason);
        }
        detail
    }
}

/// Structured domain error pairing a typed `DiagnosticKey` with an optional non-localized technical code.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
pub struct BistreError {
    pub key: DiagnosticKey,
    pub detail_code: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry_meta: Option<HttpRetryMeta>,
}

impl BistreError {
    pub const fn new(key: DiagnosticKey) -> Self {
        Self {
            key,
            detail_code: None,
            retry_meta: None,
        }
    }

    pub fn with_detail(key: DiagnosticKey, detail_code: impl Into<String>) -> Self {
        Self {
            key,
            detail_code: Some(detail_code.into()),
            retry_meta: None,
        }
    }

    pub fn with_http_retry(key: DiagnosticKey, meta: HttpRetryMeta) -> Self {
        let detail_code = Some(meta.format_detail());
        Self {
            key,
            detail_code,
            retry_meta: Some(meta),
        }
    }
}

impl fmt::Display for BistreError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match &self.detail_code {
            Some(code) => write!(f, "{} ({code})", self.key.as_key()),
            None => f.write_str(self.key.as_key()),
        }
    }
}

impl std::error::Error for BistreError {}

impl From<DiagnosticKey> for BistreError {
    fn from(key: DiagnosticKey) -> Self {
        Self::new(key)
    }
}

/// Canonical result alias for Bistre pure-Rust APIs.
pub type BistreResult<T> = Result<T, BistreError>;
