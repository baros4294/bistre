//! Shared protocol types, typed diagnostic keys, exact fixed-point money accounting,
//! and engine DTOs shared across pure Rust core, storage, crypto, FFI, and daemon.
//!
//! Invariants:
//! - Zero English UI sentences; all user-facing diagnostics flow as stable `DiagnosticKey` codes.
//! - Zero floating-point monetary arithmetic; all financial amounts use `MoneyMicros(i64)`.

use core::fmt;
use serde::{Deserialize, Serialize};

pub mod dialect;
pub use dialect::ProviderDialect;
mod records;
mod settings;
pub mod spend;
pub use records::{
    AgentRunRecord, AssistantPatch, AssistantRecord, AttachmentInput, AttachmentRecord,
    BackgroundTaskRecord, BackgroundTaskStatus, CronJobRecord, DraftRecord, GoalStatus,
    MemoryEntryRecord, ModelCatalogInfo, NodeRecord, PowerGuardStatus, ProviderModelInfo,
    ProviderPatch, ProviderProfile, RunStatus, RunStepKind, RunStepRecord, SearchHit,
    SignedPackManifest, SteeringMessage, StorageFileEntry, StorageStats, StoredAttachment,
    StreamChunk, SystemPowerEvent, ThreadPatch, ThreadSummary, ToolRiskTier, UpdateCheckResult,
    UsageMetrics, WorkspaceCheckpointRecord,
};
pub use settings::{AppSettings, DEFAULT_OTA_MANIFEST_URL, UnattendedPolicy};
pub use spend::{PurposeUsage, SpendPurpose};

/// Exact fixed-point currency amount in micro-USD (`1 USD = 1_000_000` micros).
///
/// Guarantees deterministic, lossless accounting for Wallet Shield budgets and ledgers.
#[must_use]
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Default, Serialize, Deserialize,
)]
#[serde(transparent)]
pub struct MoneyMicros(pub i64);

impl MoneyMicros {
    /// Zero micro-USD.
    pub const ZERO: Self = Self(0);

    /// Constructs a monetary value from exact micro-USD.
    pub const fn from_micros(micros: i64) -> Self {
        Self(micros)
    }

    /// Returns the raw integer micro-USD count.
    pub const fn as_micros(self) -> i64 {
        self.0
    }

    /// Saturating addition guaranteed never to wrap or panic.
    pub const fn saturating_add(self, rhs: Self) -> Self {
        Self(self.0.saturating_add(rhs.0))
    }
}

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
    #[serde(rename = "diag.internal.error")]
    InternalError,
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
            Self::InternalError => "diag.internal.error",
        }
    }
}

/// Structured domain error pairing a typed `DiagnosticKey` with an optional non-localized technical code.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BistreError {
    pub key: DiagnosticKey,
    pub detail_code: Option<String>,
}

impl BistreError {
    pub const fn new(key: DiagnosticKey) -> Self {
        Self {
            key,
            detail_code: None,
        }
    }

    pub fn with_detail(key: DiagnosticKey, detail_code: impl Into<String>) -> Self {
        Self {
            key,
            detail_code: Some(detail_code.into()),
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

/// Universal conversation interaction mode for a thread: `Act` (full replies and tool
/// execution) or `Plan` (read-only analysis, research, and planning).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ThreadMode {
    Act,
    Plan,
}

impl ThreadMode {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Act => "act",
            Self::Plan => "plan",
        }
    }

    pub fn parse(raw: &str) -> Self {
        match raw {
            "plan" => Self::Plan,
            _ => Self::Act,
        }
    }
}

/// Role of a canonical DAG node in local conversation history.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NodeRole {
    System,
    User,
    Assistant,
    Tool,
    CompactionSummary,
}

impl NodeRole {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::System => "system",
            Self::User => "user",
            Self::Assistant => "assistant",
            Self::Tool => "tool",
            Self::CompactionSummary => "compaction_summary",
        }
    }

    pub fn parse(raw: &str) -> Self {
        match raw {
            "system" => Self::System,
            "assistant" => Self::Assistant,
            "tool" => Self::Tool,
            "compaction_summary" => Self::CompactionSummary,
            _ => Self::User,
        }
    }
}

/// Live health and telemetry-free diagnostic snapshot of the Rust engine & SQLite WAL store.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppHealthSnapshot {
    pub core_version: String,
    pub schema_version: u32,
    pub wal_mode_active: bool,
    pub thread_count: u64,
    pub node_count: u64,
    pub active_runs: u32,
    pub status_key: DiagnosticKey,
}

/// A project: a named group of chats with a folder they work in and instructions every
/// reply in them reads (a row of `workspaces`; `ThreadSummary::workspace_id` names it). An
/// empty `folder_path` keeps the app's open folders.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProjectRecord {
    #[serde(default)]
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub folder_path: String,
    #[serde(default)]
    pub instructions: String,
    #[serde(default)]
    pub created_at_ms: i64,
}

/// Trust preset governing automatic tool execution tiers (Spec 06).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TrustPreset {
    Off,
    #[serde(alias = "parchment", alias = "parchment_safe")]
    Strict,
    GuidedCraft,
    UnchainedSandbox,
}

impl TrustPreset {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::Strict => "strict",
            Self::GuidedCraft => "guided_craft",
            Self::UnchainedSandbox => "unchained_sandbox",
        }
    }

    pub fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "off" => Self::Off,
            "unchained_sandbox" | "sandbox" => Self::UnchainedSandbox,
            "guided_craft" | "guided" => Self::GuidedCraft,
            // "strict", "parchment", "parchment_safe", and any unknown text: unknown text
            // never loosens trust.
            _ => Self::Strict,
        }
    }
}

/// Exact integer generation parameters forwarded cleanly to any LLM wire dialect (zero floats).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct GenerationParams {
    /// Fixed-point temperature in thousandths (`0..=2000`, e.g., `700` = `0.7`).
    pub temperature_milli: Option<u32>,
    /// Maximum output tokens (`1..=1_000_000`).
    pub max_output_tokens: Option<u32>,
    /// Fixed-point nucleus sampling top-p in thousandths (`0..=1000`, e.g., `950` = `0.95`).
    pub top_p_milli: Option<u32>,
    /// Thinking effort to request; [`ReasoningEffort::Adaptive`] lets the model decide dynamically,
    /// and [`ReasoningEffort::Off`] omits thinking fields on the wire.
    pub reasoning_effort: ReasoningEffort,
}

/// How hard a reasoning model should think. Parsed once from the stored setting; providers
/// map it to their own wire field (`OpenAI` `reasoning.effort`, Anthropic `output_config.effort`
/// or `thinking.budget_tokens`, Gemini `thinking_level` or `thinkingBudget`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub enum ReasoningEffort {
    /// Let the provider/model decide thinking depth dynamically (`"adaptive"`, legacy `"default"`).
    #[default]
    Adaptive,
    /// Omit thinking parameters on the wire so always-thinking models never reject with HTTP 400.
    Off,
    Minimal,
    Low,
    Medium,
    High,
    ExtraHigh,
    Max,
    /// User-supplied custom level string (e.g. `"none"`, `"turbo"`) or positive token budget
    /// (e.g. `"16384"`), forwarded without silent clamping.
    Custom(String),
}

impl ReasoningEffort {
    /// Maximum UTF-8 characters kept for a custom thinking effort or budget string.
    const MAX_CUSTOM_CHARS: usize = 64;

    /// Stable setting key (also the OpenAI/Anthropic wire value where one exists).
    #[must_use]
    pub fn as_str(&self) -> &str {
        match self {
            Self::Adaptive => "adaptive",
            Self::Off => "off",
            Self::Minimal => "minimal",
            Self::Low => "low",
            Self::Medium => "medium",
            Self::High => "high",
            Self::ExtraHigh => "xhigh",
            Self::Max => "max",
            Self::Custom(raw) => raw.as_str(),
        }
    }

    /// Positive integer token budget when this is a numeric [`Self::Custom`] value (e.g. `"16384"`).
    #[must_use]
    pub fn budget_tokens(&self) -> Option<u32> {
        let Self::Custom(raw) = self else {
            return None;
        };
        raw.parse::<u32>().ok().filter(|&n| n > 0)
    }

    /// Lenient parse of a stored setting value. Legacy `"default"` and `"auto"` map to
    /// [`Self::Adaptive`]; non-empty custom values are preserved verbatim in [`Self::Custom`].
    #[must_use]
    pub fn parse(raw: &str) -> Self {
        let cleaned: String = raw
            .trim()
            .chars()
            .filter(|c| !c.is_control())
            .take(Self::MAX_CUSTOM_CHARS)
            .collect();
        if cleaned.is_empty() {
            return Self::Adaptive;
        }
        let norm = cleaned.to_ascii_lowercase();
        match norm.as_str() {
            "adaptive" | "default" | "auto" => Self::Adaptive,
            "off" => Self::Off,
            "minimal" => Self::Minimal,
            "low" => Self::Low,
            "medium" => Self::Medium,
            "high" => Self::High,
            "xhigh" | "extra" | "extra_high" => Self::ExtraHigh,
            "max" => Self::Max,
            _ => Self::Custom(cleaned),
        }
    }
}

/// Interactive provider service tier (`Auto` omits the field and leaves the provider default).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ServiceTier {
    #[default]
    Auto,
    Standard,
    Flex,
    Priority,
    Fast,
}

impl ServiceTier {
    /// Stable persisted key.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::Standard => "standard",
            Self::Flex => "flex",
            Self::Priority => "priority",
            Self::Fast => "fast",
        }
    }

    /// Lenient parse; unknown text defaults to `Auto`.
    #[must_use]
    pub fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "standard" | "default" | "standard_only" => Self::Standard,
            "flex" => Self::Flex,
            "priority" => Self::Priority,
            "fast" => Self::Fast,
            _ => Self::Auto,
        }
    }

    /// Conservative cost multiplier in permille (`1000` = 1.0x) for Wallet Shield pre-flight
    /// reservation headroom when an accelerated or discounted tier is explicitly requested.
    #[must_use]
    pub const fn cost_multiplier_permille(self) -> i64 {
        match self {
            Self::Flex => 500,
            Self::Priority | Self::Fast => 2_000,
            Self::Auto | Self::Standard => 1_000,
        }
    }
}

pub mod events;
pub use events::{
    CursorEventRecord, DaemonEventFrame, DaemonRpcRequest, DaemonRpcResponse, EngineEvent,
    ToolApprovalDecision,
};

/// Locks `mutex`, recovering the inner value if a previous holder panicked.
///
/// The one sanctioned `Mutex::lock` call site (`clippy.toml` bans the raw method). Bistre's
/// mutexes guard plain data that stays valid after a panic, so recovery is correct; it is logged
/// with `what` so a poisoned lock is never silent, and callers never lose a write (such as a
/// Stop request) because of an old panic.
pub fn lock_or_recover<'a, T>(
    mutex: &'a std::sync::Mutex<T>,
    what: &'static str,
) -> std::sync::MutexGuard<'a, T> {
    #[expect(clippy::disallowed_methods, reason = "the single sanctioned lock site")]
    let result = mutex.lock();
    result.unwrap_or_else(|poisoned| {
        tracing::error!(lock = what, "mutex poisoned; recovering its data");
        poisoned.into_inner()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    #[test]
    fn money_micros_saturating_math() {
        let one_dollar = MoneyMicros::from_micros(1_000_000);
        assert_eq!(one_dollar.as_micros(), 1_000_000);
        assert_eq!(
            MoneyMicros(i64::MAX).saturating_add(MoneyMicros(1)),
            MoneyMicros(i64::MAX)
        );
    }

    #[test]
    fn diagnostic_key_serializes_and_displays_stable_dot_key() -> TestResult {
        let json = serde_json::to_string(&DiagnosticKey::StorageDiskFull)?;
        assert_eq!(json, "\"diag.storage.disk_full\"");
        assert_eq!(
            DiagnosticKey::CryptoSignatureInvalid.to_string(),
            "diag.crypto.signature_invalid"
        );
        Ok(())
    }
}
