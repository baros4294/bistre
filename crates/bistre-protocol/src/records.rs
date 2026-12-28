//! Stored records the crates share: providers, assistants, threads, nodes, runs, memory, schedules, and power state.

use super::{
    MemoryScopeKind, MoneyMicros, NodeRole, ProviderDialect, ThreadMode, UnattendedPolicy,
};
use bistre_protocol_macros::MapDeserialize;
use serde::{Deserialize, Serialize};

/// Exact integer token usage and estimated micro-USD spend captured from provider SSE streams.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Independent wire usage and service-tier flags serialized with serde defaults."
)]
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, MapDeserialize)]
#[serde(default)]
pub struct UsageMetrics {
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cached_input_tokens: u64,
    pub cache_creation_input_tokens: u64,
    /// The part of `cache_creation_input_tokens` written with the 1-hour TTL (Anthropic
    /// `usage.cache_creation.ephemeral_1h_input_tokens`); the rest used the default TTL.
    pub cache_creation_1h_input_tokens: u64,
    pub reasoning_tokens: u64,
    pub first_token_ms: u64,
    /// Latency from final HTTP attempt dispatch to the first visible text or tool-call delta (ms).
    pub first_visible_ms: u64,
    /// True when token counts were estimated locally because the provider omitted final usage.
    pub usage_estimated: bool,
    /// Provider confirmed accelerated fast-speed billing (for example Anthropic `speed: "fast"`).
    pub fast_speed: bool,
    /// Provider confirmed discounted flex service tier billing.
    pub flex_tier: bool,
    /// Provider confirmed accelerated priority service tier billing.
    pub priority_tier: bool,
    pub estimated_cost_micros: MoneyMicros,
    /// Provider web searches billed per search (Anthropic `server_tool_use.web_search_requests`,
    /// `OpenAI` Responses `web_search_call` items).
    pub web_searches: u64,
    /// Provider code sessions billed per session (`OpenAI` Responses `code_interpreter_call`
    /// containers).
    pub code_sessions: u64,
    /// The part of `output_tokens` that is a picture (Gemini `IMAGE` modality, `OpenAI`
    /// `image_tokens`), billed at its own rate when the catalog has one.
    pub output_image_tokens: u64,
    /// The part of `output_tokens` that is sound (`audio_tokens`, Gemini `AUDIO`).
    pub output_audio_tokens: u64,
    /// First-hop input tokens reported by Gemini Interactions long decode (`initial_input_tokens`),
    /// distinct from `input_tokens` (`total_input_tokens` summed across continuation hops).
    pub initial_input_tokens: u64,
}

impl UsageMetrics {
    /// True only when every billable token and per-call counter is zero.
    #[must_use]
    pub const fn is_zero(&self) -> bool {
        (self.input_tokens
            | self.output_tokens
            | self.cached_input_tokens
            | self.cache_creation_input_tokens
            | self.cache_creation_1h_input_tokens
            | self.reasoning_tokens
            | self.web_searches
            | self.code_sessions
            | self.output_image_tokens
            | self.output_audio_tokens)
            == 0
    }
}

/// Non-secret provider configuration persisted in SQLite (`providers` table).
/// Raw API keys are NEVER stored in this struct or in SQLite; they live exclusively in `SecretVault`.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Flat provider DTO mirroring independent SQLite boolean columns and vault key presence."
)]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct ProviderProfile {
    pub id: String,
    pub name: String,
    pub dialect: ProviderDialect,
    pub base_url: String,
    pub default_model: String,
    pub key_hint: String,
    pub has_api_key: bool,
    pub is_enabled: bool,
    pub is_builtin: bool,
    pub use_server_state_cache: bool,
    pub icon_slug: String,
    pub custom_icon_path: String,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
}

impl ProviderProfile {
    /// Whether requests need a key: always for the Big 3 and curated cloud presets (`OpenRouter`,
    /// `DeepSeek`, `Groq`, `xAI`, `Mistral`), while local loopback and generic custom endpoints
    /// may run without one.
    pub fn requires_api_key(&self) -> bool {
        crate::requires_api_key_for_endpoint(self.dialect, &self.base_url)
    }
}

/// Optional fields for atomically updating a provider profile.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct ProviderPatch {
    pub name: Option<String>,
    pub base_url: Option<String>,
    pub default_model: Option<String>,
    pub key_hint: Option<String>,
    pub is_enabled: Option<bool>,
    pub use_server_state_cache: Option<bool>,
    pub icon_slug: Option<String>,
    pub custom_icon_path: Option<String>,
}

pub use crate::generation::{ModelCatalogInfo, ProviderModelInfo};

/// Attachment selected by the user to be ingested into Bistre's content-addressed blob store.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct AttachmentInput {
    pub name: String,
    pub mime_type: String,
    pub local_path: String,
}

/// Canonical attachment stored inside `<data_dir>/attachments/` and linked from a user node.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct StoredAttachment {
    pub id: String,
    pub name: String,
    pub mime_type: String,
    pub blob_rel_path: String,
    pub size_bytes: u64,
    pub blake3_hex: String,
}

/// Closed storage category for files inside Bistre's data directory.
#[derive(
    Debug,
    Clone,
    Copy,
    PartialEq,
    Eq,
    Hash,
    Default,
    Serialize,
    bistre_protocol_macros::MapDeserialize,
)]
#[serde(rename_all = "snake_case")]
pub enum StorageFileCategory {
    Database,
    Attachments,
    Media,
    Updates,
    Cache,
    #[default]
    #[serde(other)]
    Other,
}

impl StorageFileCategory {
    /// Returns the canonical `snake_case` wire label for this storage category.
    pub const fn as_str(&self) -> &'static str {
        match self {
            Self::Database => "database",
            Self::Attachments => "attachments",
            Self::Media => "media",
            Self::Updates => "updates",
            Self::Cache => "cache",
            Self::Other => "other",
        }
    }

    /// Parses a wire category label, falling back to `Other` for unknown values.
    pub fn parse(raw: &str) -> Self {
        let s = raw.trim();
        if s.eq_ignore_ascii_case("database") {
            Self::Database
        } else if s.eq_ignore_ascii_case("attachments") {
            Self::Attachments
        } else if s.eq_ignore_ascii_case("media") {
            Self::Media
        } else if s.eq_ignore_ascii_case("updates") {
            Self::Updates
        } else if s.eq_ignore_ascii_case("cache") {
            Self::Cache
        } else {
            Self::Other
        }
    }
}

/// File entry reported by the Storage & File Manager inside Bistre's data directory.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct StorageFileEntry {
    pub rel_path: String,
    pub category: StorageFileCategory,
    pub size_bytes: u64,
    pub modified_ms: i64,
    pub deletable: bool,
}

/// Assistant persona persisted in SQLite (`default_assistant` created on fresh install if empty).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct AssistantRecord {
    pub id: String,
    pub name: String,
    pub role_subtitle: String,
    pub system_prompt: String,
    pub default_mode: ThreadMode,
    pub badge_code: String,
    pub icon_slug: String,
    pub default_provider_id: String,
    pub default_model_id: String,
    pub temperature_milli: Option<u32>,
    pub max_output_tokens: Option<u32>,
    pub top_p_milli: Option<u32>,
    pub is_builtin: bool,
    pub created_at_ms: i64,
}

#[expect(
    clippy::option_option,
    reason = "Tri-state JSON patch field: absent = keep, null = Some(None) clear, value = Some(Some(v))."
)]
fn deserialize_double_option<'de, T: Deserialize<'de>, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<Option<T>>, D::Error> {
    Deserialize::deserialize(deserializer).map(Some)
}

/// Optional fields for updating an assistant atomically.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct AssistantPatch {
    pub name: Option<String>,
    pub role_subtitle: Option<String>,
    pub system_prompt: Option<String>,
    pub default_mode: Option<ThreadMode>,
    pub badge_code: Option<String>,
    pub icon_slug: Option<String>,
    pub default_provider_id: Option<String>,
    pub default_model_id: Option<String>,
    /// `Some(Some(v))` sets temperature; `Some(None)` clears back to provider default.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_double_option"
    )]
    pub temperature_milli: Option<Option<u32>>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_double_option"
    )]
    pub max_output_tokens: Option<Option<u32>>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_double_option"
    )]
    pub top_p_milli: Option<Option<u32>>,
}

/// Summary row for a conversation thread.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct ThreadSummary {
    pub id: String,
    pub workspace_id: String,
    pub title: String,
    pub mode: ThreadMode,
    pub topic: String,
    pub assistant_id: String,
    pub is_pinned: bool,
    pub active_head_node_id: Option<String>,
    pub provider_id_override: Option<String>,
    pub model_id_override: Option<String>,
    pub system_prompt_override: Option<String>,
    pub temperature_milli: Option<u32>,
    pub max_output_tokens: Option<u32>,
    pub top_p_milli: Option<u32>,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
}

/// Optional fields for updating thread metadata atomically.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct ThreadPatch {
    #[serde(default)]
    pub workspace_id: Option<String>,
    pub title: Option<String>,
    pub is_pinned: Option<bool>,
    pub topic: Option<String>,
    pub mode: Option<ThreadMode>,
    pub assistant_id: Option<String>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_double_option"
    )]
    pub provider_id_override: Option<Option<String>>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_double_option"
    )]
    pub model_id_override: Option<Option<String>>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_double_option"
    )]
    pub system_prompt_override: Option<Option<String>>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_double_option"
    )]
    pub temperature_milli: Option<Option<u32>>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_double_option"
    )]
    pub max_output_tokens: Option<Option<u32>>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_double_option"
    )]
    pub top_p_milli: Option<Option<u32>>,
}

/// Detailed local storage and runtime diagnostics exposed to Storage & Updates UI.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct StorageStats {
    pub data_dir: String,
    pub db_size_bytes: u64,
    pub core_version: String,
    pub schema_version: u32,
    pub wal_mode_active: bool,
    pub thread_count: u64,
    pub node_count: u64,
    pub active_runs: u32,
}

/// Zero-telemetry Track-A / Track-B OTA update check snapshot.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct UpdateCheckResult {
    pub current_version: String,
    pub latest_version: String,
    pub update_available: bool,
    pub track: String,
    pub ownership_mode: String,
    pub signature_verified: bool,
    pub active_runs_blocking: bool,
    pub release_notes: String,
    pub download_url: String,
    pub sha256_hex: String,
    pub download_size_bytes: u64,
    pub checked_at_ms: i64,
}

/// Canonical DAG node stored in local SQLite history.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct NodeRecord {
    pub id: String,
    pub thread_id: String,
    pub parent_id: Option<String>,
    pub role: NodeRole,
    pub content: String,
    pub provider_meta_json: Option<String>,
    pub created_at_ms: i64,
}

/// Persistent unsent composer draft stored per thread.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct DraftRecord {
    pub thread_id: String,
    pub text: String,
    pub updated_at_ms: i64,
}

/// Full-text search hit across canonical history nodes.
/// Incremental streaming chunk coalesced across the FFI / IPC boundary.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct StreamChunk {
    pub node_id: String,
    pub text_delta: String,
}

/// Lifecycle status of a durable SQLite-journaled long-horizon agent run.
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, bistre_protocol_macros::MapDeserialize,
)]
#[serde(rename_all = "snake_case")]
pub enum RunStatus {
    Running,
    WaitingApproval,
    WaitingForTasks,
    BackoffWait,
    SleepPaused,
    IndeterminateHalt,
    Completed,
    Incomplete,
    Cancelled,
    Stopped,
    Interrupted,
    ReviewPending,
    ConflictPreserved,
    #[serde(other)]
    Failed,
}

impl RunStatus {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Running => "running",
            Self::WaitingApproval => "waiting_approval",
            Self::WaitingForTasks => "waiting_for_tasks",
            Self::BackoffWait => "backoff_wait",
            Self::SleepPaused => "sleep_paused",
            Self::IndeterminateHalt => "indeterminate_halt",
            Self::Completed => "completed",
            Self::Incomplete => "incomplete",
            Self::Failed => "failed",
            Self::Cancelled => "cancelled",
            Self::Stopped => "stopped",
            Self::Interrupted => "interrupted",
            Self::ReviewPending => "review_pending",
            Self::ConflictPreserved => "conflict_preserved",
        }
    }

    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "running" => Some(Self::Running),
            "waiting_approval" | "awaiting_approval" => Some(Self::WaitingApproval),
            "waiting_for_tasks" => Some(Self::WaitingForTasks),
            "backoff_wait" => Some(Self::BackoffWait),
            "sleep_paused" => Some(Self::SleepPaused),
            "indeterminate_halt" => Some(Self::IndeterminateHalt),
            "completed" => Some(Self::Completed),
            "incomplete" => Some(Self::Incomplete),
            "failed" => Some(Self::Failed),
            "cancelled" => Some(Self::Cancelled),
            "stopped" => Some(Self::Stopped),
            "interrupted" => Some(Self::Interrupted),
            "review_pending" => Some(Self::ReviewPending),
            "conflict_preserved" => Some(Self::ConflictPreserved),
            _ => None,
        }
    }
}

impl TryFrom<&str> for RunStatus {
    type Error = crate::BistreError;

    fn try_from(raw: &str) -> crate::BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            crate::BistreError::with_detail(
                crate::DiagnosticKey::InvalidInput,
                "invalid_run_status",
            )
        })
    }
}

/// Static + dynamic tool risk tier (Spec 06).
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, bistre_protocol_macros::MapDeserialize,
)]
#[serde(rename_all = "snake_case")]
pub enum ToolRiskTier {
    Tier0ReadOnly,
    Tier1ReversibleEdit,
    Tier2ExternalSideEffect,
    #[serde(other)]
    Tier3Blocked,
}

impl ToolRiskTier {
    pub const fn as_u8(self) -> u8 {
        self as u8
    }

    pub const fn from_u8(raw: u8) -> Self {
        match raw {
            0 => Self::Tier0ReadOnly,
            1 => Self::Tier1ReversibleEdit,
            2 => Self::Tier2ExternalSideEffect,
            _ => Self::Tier3Blocked,
        }
    }
}

/// Kind of journaled step inside an `agent_runs` execution trace.
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, bistre_protocol_macros::MapDeserialize,
)]
#[serde(rename_all = "snake_case")]
pub enum RunStepKind {
    LlmCall,
    ToolCall,
    ToolResult,
    Compaction,
    SteeringInjected,
    Checkpoint,
    #[serde(other)]
    Unknown,
}

impl RunStepKind {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::LlmCall => "llm_call",
            Self::ToolCall => "tool_call",
            Self::ToolResult => "tool_result",
            Self::Compaction => "compaction",
            Self::SteeringInjected => "steering_injected",
            Self::Checkpoint => "checkpoint",
            Self::Unknown => "unknown",
        }
    }

    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "llm_call" => Some(Self::LlmCall),
            "tool_call" => Some(Self::ToolCall),
            "tool_result" => Some(Self::ToolResult),
            "compaction" => Some(Self::Compaction),
            "steering_injected" => Some(Self::SteeringInjected),
            "checkpoint" => Some(Self::Checkpoint),
            _ => None,
        }
    }
}

impl TryFrom<&str> for RunStepKind {
    type Error = crate::BistreError;

    fn try_from(raw: &str) -> crate::BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            crate::BistreError::with_detail(
                crate::DiagnosticKey::InvalidInput,
                "invalid_run_step_kind",
            )
        })
    }
}

/// Individual step journaled inside `run_steps` with deterministic idempotency metadata.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct RunStepRecord {
    pub id: String,
    pub run_id: String,
    pub step_index: u32,
    pub kind: RunStepKind,
    pub tool_name: String,
    pub risk_tier: ToolRiskTier,
    pub idempotency_key: String,
    pub status: crate::RunStepStatus,
    pub input_json: String,
    pub output_json: String,
    pub duration_ms: i64,
    pub created_at_ms: i64,
    pub completed_at_ms: Option<i64>,
}

/// Pre-edit workspace file snapshot enabling instant 1-click Rewind.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct WorkspaceCheckpointRecord {
    pub id: String,
    pub thread_id: String,
    pub run_id: Option<String>,
    pub node_id: Option<String>,
    pub file_path: String,
    pub before_blake3: String,
    pub after_blake3: String,
    pub pre_image_blob: Vec<u8>,
    pub created_at_ms: i64,
}

/// Persistent cross-chat / workspace / assistant memory item (`memory_entries` table).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct MemoryEntryRecord {
    pub id: String,
    pub scope: MemoryScopeKind,
    pub scope_id: String,
    pub key: String,
    pub content: String,
    pub source_thread_id: Option<String>,
    pub pinned: bool,
    pub updated_at_ms: i64,
}

/// Scheduled recurring cron or one-shot automation record (`cron_jobs` table).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct CronJobRecord {
    pub id: String,
    pub name: String,
    pub workspace_id: String,
    pub assistant_id: String,
    pub schedule_expr: String,
    pub prompt: String,
    pub mode: ThreadMode,
    pub unattended_policy: UnattendedPolicy,
    pub use_worktree: bool,
    pub enabled: bool,
    pub next_run_ms: i64,
    pub last_run_id: Option<String>,
    pub last_status: crate::CronJobStatus,
}

/// Live OS power/sleep inhibition & background daemon health surfaced to the Runs Dock & Settings.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Cross-platform OS sleep/daemon status snapshot with independent runtime flags."
)]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, MapDeserialize)]
pub struct PowerGuardStatus {
    pub platform: String,
    pub keep_awake_active: bool,
    pub battery_override_active: bool,
    pub daemon_connected: bool,
    pub on_ac_power: bool,
    pub sleep_prevented_reason: String,
    pub android_fgs_active: bool,
    pub android_battery_unrestricted: bool,
    pub active_run_count: u32,
}

impl Default for PowerGuardStatus {
    fn default() -> Self {
        Self {
            platform: std::env::consts::OS.to_owned(),
            keep_awake_active: false,
            battery_override_active: false,
            daemon_connected: false,
            on_ac_power: true,
            sleep_prevented_reason: String::new(),
            android_fgs_active: false,
            android_battery_unrestricted: false,
            active_run_count: 0,
        }
    }
}

/// OS lifecycle and connectivity transition delivered from platform guards into `bistre-core`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(tag = "event", rename_all = "snake_case")]
pub enum SystemPowerEvent {
    WillSuspend,
    DidResume,
    NetworkLost,
    NetworkRestored,
    OsTimeoutImminent,
    PowerSourceChanged {
        on_ac: bool,
    },
    /// The app came back to the foreground: stalled streams end; runs are not touched.
    AppResumed,
}

crate::impl_tagged_deserialize!(
    SystemPowerEvent,
    tag = "event",
    variants = {
        WillSuspend => "will_suspend",
        DidResume => "did_resume",
        NetworkLost => "network_lost",
        NetworkRestored => "network_restored",
        OsTimeoutImminent => "os_timeout_imminent",
        PowerSourceChanged => "power_source_changed" { on_ac: bool },
        AppResumed => "app_resumed",
    }
);
