//! Durable agent run, checkpoint, memory, schedule, and OS power records.

use crate::ThinDeserialize;
use serde::{Deserialize, Serialize};

use crate::{
    BistreError, BistreResult, DiagnosticKey, MemoryScopeKind, ThreadMode, UnattendedPolicy,
};

/// Lifecycle status of a durable SQLite-journaled long-horizon agent run.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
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
    type Error = BistreError;

    fn try_from(raw: &str) -> BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_run_status")
        })
    }
}

/// Static + dynamic tool risk tier (Spec 06).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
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

    /// Parses a wire byte strictly, returning `None` for out-of-range discriminants.
    #[must_use]
    pub const fn try_from_u8(raw: u8) -> Option<Self> {
        match raw {
            0 => Some(Self::Tier0ReadOnly),
            1 => Some(Self::Tier1ReversibleEdit),
            2 => Some(Self::Tier2ExternalSideEffect),
            3 => Some(Self::Tier3Blocked),
            _ => None,
        }
    }

    /// Converts a persisted byte, failing closed to `Tier3Blocked` for unknown discriminants.
    pub const fn from_u8(raw: u8) -> Self {
        match Self::try_from_u8(raw) {
            Some(tier) => tier,
            None => Self::Tier3Blocked,
        }
    }
}

impl TryFrom<u8> for ToolRiskTier {
    type Error = BistreError;

    fn try_from(raw: u8) -> BistreResult<Self> {
        Self::try_from_u8(raw).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_tool_risk_tier")
        })
    }
}

/// Kind of journaled step inside an `agent_runs` execution trace.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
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
    type Error = BistreError;

    fn try_from(raw: &str) -> BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_run_step_kind")
        })
    }
}

/// Individual step journaled inside `run_steps` with deterministic idempotency metadata.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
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
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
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
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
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
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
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
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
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
