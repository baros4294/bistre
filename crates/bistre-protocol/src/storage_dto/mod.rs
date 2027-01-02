//! Pure, storage-independent DTOs and patch/spill helpers shared between `bistre-storage` and `bistre-core`.

pub mod wal;

use std::collections::VecDeque;
use std::sync::Mutex;

use crate::{
    AgentRunRecord, CursorEventRecord, MoneyMicros, NodeRecord, RunStatus, RunStepStatus,
    SpendPurpose, ThreadMode, ToolRiskTier, UnattendedPolicy, WalletLedgerStatus, lock_or_recover,
};

/// Step output above this size is spilled to `run_steps.result_overflow`; `output_json` keeps a
/// small JSON preview so lists never load large tool results.
pub const MAX_INLINE_STEP_OUTPUT_BYTES: usize = 64 * 1024;
const STEP_OUTPUT_PREVIEW_CHARS: usize = 4 * 1024;
const LIVE_EVENT_RING_CAP: usize = 2_048;
const LIVE_EVENT_RING_MAX_BYTES: usize = 2 * 1024 * 1024;
const LIVE_EVENT_RING_IDLE_TAIL: usize = 64;

#[derive(serde::Serialize)]
struct SpilledStepPreview<'a> {
    overflow: bool,
    bytes: usize,
    preview: &'a str,
}

/// Splits an oversized output into `(inline preview JSON, overflow blob)`.
#[must_use]
pub fn spill_step_output(output_json: String) -> (String, Option<Vec<u8>>) {
    if output_json.len() <= MAX_INLINE_STEP_OUTPUT_BYTES {
        return (output_json, None);
    }
    let preview_end = output_json
        .char_indices()
        .nth(STEP_OUTPUT_PREVIEW_CHARS)
        .map_or(output_json.len(), |(idx, _)| idx);
    let preview = output_json.get(..preview_end).unwrap_or("");
    let inline = match serde_json::to_string(&SpilledStepPreview {
        overflow: true,
        bytes: output_json.len(),
        preview,
    }) {
        Ok(json) => json,
        Err(err) => {
            tracing::warn!(%err, "failed to serialize spilled step preview");
            format!(r#"{{"overflow":true,"bytes":{}}}"#, output_json.len())
        }
    };
    (inline, Some(output_json.into_bytes()))
}

/// Input parameters for creating a durable `agent_runs` record.
#[derive(Debug, Clone)]
pub struct CreateAgentRunParams {
    pub thread_id: String,
    pub parent_run_id: Option<String>,
    pub root_node_id: Option<String>,
    pub mode: ThreadMode,
    pub max_steps: u32,
    pub unattended_policy: UnattendedPolicy,
    pub worktree_path: Option<String>,
}

/// Optional patch for atomically updating an `agent_runs` record.
#[derive(Debug, Clone, Default)]
pub struct AgentRunUpdate {
    pub status: Option<RunStatus>,
    pub step_index: Option<u32>,
    pub retry_after_ms: Option<Option<i64>>,
    pub partial_text_buffer: Option<String>,
    pub partial_thinking_buffer: Option<String>,
    pub cost_micros: Option<MoneyMicros>,
    pub error_key: Option<Option<String>>,
    pub worktree_path: Option<Option<String>>,
    pub spawn_depth: Option<u32>,
    pub worktree_owner: Option<Option<String>>,
    pub held_by: Option<Option<String>>,
    pub stop_reason: Option<Option<String>>,
    pub base_commit_sha: Option<Option<String>>,
    pub conflict_diff: Option<Option<String>>,
    pub profile_name: Option<Option<String>>,
}

/// Applies an [`AgentRunUpdate`] patch onto an existing [`AgentRunRecord`].
#[must_use]
pub fn apply_agent_run_patch(
    existing: AgentRunRecord,
    patch: AgentRunUpdate,
    now: i64,
) -> AgentRunRecord {
    AgentRunRecord {
        status: patch.status.unwrap_or(existing.status),
        step_index: patch.step_index.unwrap_or(existing.step_index),
        worktree_path: patch.worktree_path.unwrap_or(existing.worktree_path),
        retry_after_ms: patch.retry_after_ms.unwrap_or(existing.retry_after_ms),
        last_heartbeat_ms: now,
        partial_text_buffer: patch
            .partial_text_buffer
            .unwrap_or(existing.partial_text_buffer),
        partial_thinking_buffer: patch
            .partial_thinking_buffer
            .unwrap_or(existing.partial_thinking_buffer),
        cost_micros: patch.cost_micros.unwrap_or(existing.cost_micros),
        error_key: patch.error_key.unwrap_or(existing.error_key),
        updated_at_ms: now,
        spawn_depth: patch.spawn_depth.unwrap_or(existing.spawn_depth),
        worktree_owner: patch.worktree_owner.unwrap_or(existing.worktree_owner),
        held_by: patch.held_by.unwrap_or(existing.held_by),
        stop_reason: patch.stop_reason.unwrap_or(existing.stop_reason),
        base_commit_sha: patch.base_commit_sha.unwrap_or(existing.base_commit_sha),
        conflict_diff: patch.conflict_diff.unwrap_or(existing.conflict_diff),
        profile_name: patch.profile_name.unwrap_or(existing.profile_name),
        ..existing
    }
}

#[derive(Debug, Default)]
struct ReplayRingState {
    entries: VecDeque<CursorEventRecord>,
    total_bytes: usize,
}

fn record_ring_bytes(rec: &CursorEventRecord) -> usize {
    rec.event
        .get()
        .len()
        .saturating_add(rec.thread_id.as_ref().map_or(0, String::len))
        .saturating_add(64)
}

/// Bounded in-memory ring buffer of full (unstripped) events paired with exact SQLite cursors.
#[derive(Debug, Default)]
pub struct EventReplayRing {
    state: Mutex<ReplayRingState>,
}

impl EventReplayRing {
    pub fn push(&self, record: CursorEventRecord) {
        let mut st = lock_or_recover(&self.state, "event_replay_ring");
        st.total_bytes = st.total_bytes.saturating_add(record_ring_bytes(&record));
        st.entries.push_back(record);
        while st.entries.len() > LIVE_EVENT_RING_CAP
            || (st.entries.len() > 1 && st.total_bytes > LIVE_EVENT_RING_MAX_BYTES)
        {
            if let Some(evicted) = st.entries.pop_front() {
                st.total_bytes = st.total_bytes.saturating_sub(record_ring_bytes(&evicted));
            }
        }
    }

    pub fn purge_thread(&self, thread_id: &str) {
        let mut st = lock_or_recover(&self.state, "event_replay_ring");
        st.entries
            .retain(|rec| rec.thread_id.as_deref() != Some(thread_id));
        st.total_bytes = st.entries.iter().map(record_ring_bytes).sum();
    }

    pub fn clear(&self) {
        let mut st = lock_or_recover(&self.state, "event_replay_ring");
        st.entries.clear();
        st.entries.shrink_to_fit();
        st.total_bytes = 0;
    }

    /// Trims older entries on idle while keeping a small tail for brief IPC reconnects.
    pub fn trim_for_idle(&self) {
        let mut st = lock_or_recover(&self.state, "event_replay_ring");
        while st.entries.len() > LIVE_EVENT_RING_IDLE_TAIL {
            if let Some(evicted) = st.entries.pop_front() {
                st.total_bytes = st.total_bytes.saturating_sub(record_ring_bytes(&evicted));
            }
        }
        st.entries.shrink_to_fit();
    }

    #[must_use]
    pub fn read_after(&self, after_cursor: u64, limit: usize) -> Option<Vec<CursorEventRecord>> {
        let st = lock_or_recover(&self.state, "event_replay_ring");
        if after_cursor.saturating_add(1) < st.entries.front()?.cursor {
            return None;
        }
        Some(
            st.entries
                .iter()
                .filter(|rec| rec.cursor > after_cursor)
                .take(limit)
                .cloned()
                .collect(),
        )
    }
}

/// Durable row representing a provider-side ephemeral upload awaiting remote `DELETE`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PendingRemoteDeletion {
    pub id: String,
    pub provider_id: String,
    pub file_id: String,
    pub attempts: u32,
    pub next_retry_at_ms: i64,
    pub created_at_ms: i64,
}

/// Lifecycle state of one persisted tool-execution intent row (`v18`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ToolIntentState {
    Pending,
    Executing,
    Completed,
    Failed,
    Indeterminate,
}

impl ToolIntentState {
    /// Canonical lowercase SQLite representation of this intent state.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Pending => "pending",
            Self::Executing => "executing",
            Self::Completed => "completed",
            Self::Failed => "failed",
            Self::Indeterminate => "indeterminate",
        }
    }

    /// Parses a persisted SQLite state string into a typed [`ToolIntentState`].
    #[must_use]
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "pending" => Some(Self::Pending),
            "executing" => Some(Self::Executing),
            "completed" => Some(Self::Completed),
            "failed" => Some(Self::Failed),
            "indeterminate" => Some(Self::Indeterminate),
            _ => None,
        }
    }
}

/// Persisted durable tool-execution intent record (`tool_execution_intents`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToolExecutionIntent {
    pub run_id: String,
    pub tool_call_id: String,
    pub idempotency_key: String,
    pub replay_safe: bool,
    pub state: ToolIntentState,
    pub updated_at_ms: i64,
}

/// Outcome of one atomic boot-time recovery sweep.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct InterruptedRecoveryBatch {
    pub recovered_runs: Vec<AgentRunRecord>,
    pub actions: Vec<crate::run_machine::RecoveryAction>,
    pub diagnostics: Vec<(crate::DiagnosticKey, Option<String>)>,
    pub interrupted_non_idempotent_steps: u32,
    pub interrupted_replay_safe_steps: u32,
    pub recovered_cron_jobs: u32,
    pub indeterminate_tool_intents: u32,
    pub replayable_tool_intents: Vec<ToolExecutionIntent>,
}

/// Terminal `agent_runs` state update executed inside the atomic turn-commit transaction.
#[derive(Debug, Clone)]
pub struct AtomicRunCompletion {
    pub status: RunStatus,
    pub step_index: u32,
    pub cost_micros: MoneyMicros,
    pub error_key: Option<String>,
}

/// Wallet spend settlement executed inside the atomic turn-commit transaction.
#[derive(Debug, Clone)]
pub enum AtomicWalletSettlement {
    /// Settles an existing `reserved` row with exact usage and request-id deduplication.
    SettleReservation {
        reservation_id: String,
        request_id: Option<String>,
        cost: MoneyMicros,
        input_tokens: u64,
        output_tokens: u64,
        status: WalletLedgerStatus,
    },
    /// Records a direct ledger entry when no reservation was held (e.g., loopback/free models).
    RecordEntry {
        thread_id: Option<String>,
        provider_id: String,
        model_id: String,
        cost: MoneyMicros,
        input_tokens: u64,
        output_tokens: u64,
        status: WalletLedgerStatus,
        purpose: SpendPurpose,
    },
}

/// Optional run-completion, wallet-settlement, and event-log work folded into the turn commit TX.
#[derive(Debug, Clone, Default)]
pub struct AtomicTurnFinalization {
    pub run_completion: Option<AtomicRunCompletion>,
    pub wallet_settlement: Option<AtomicWalletSettlement>,
    pub log_events: bool,
}

/// Result of a unified atomic assistant turn commit.
#[derive(Debug, Clone)]
pub struct AtomicCommitResult {
    pub node: NodeRecord,
    pub run: Option<AgentRunRecord>,
    pub node_cursor: Option<u64>,
    pub run_cursor: Option<u64>,
}

/// Owned payload for atomic assistant turn commit.
#[derive(Debug, Clone)]
pub struct AtomicAssistantCommit {
    pub run_id: String,
    pub thread_id: String,
    pub parent_id: Option<String>,
    pub source_node_id: Option<String>,
    pub content: String,
    pub provider_meta_json: Option<String>,
    pub created_at_ms: i64,
    pub finalization: AtomicTurnFinalization,
}

/// Owned payload for atomic tool pre-dispatch commit.
#[derive(Debug, Clone)]
pub struct AtomicToolPreDispatch {
    pub run_id: String,
    pub step_index: u32,
    pub tool_call_id: String,
    pub tool_name: String,
    pub risk_tier: ToolRiskTier,
    pub idempotency_key: String,
    pub arguments_json: String,
    pub replay_safe: bool,
    pub now_ms: i64,
}

/// How atomic tool post-dispatch settles the `run_steps` row.
#[derive(Debug, Clone)]
pub enum ToolStepSettlement {
    /// Updates an existing `running` row created by pre-dispatch.
    UpdateExisting {
        step_id: String,
        status: RunStepStatus,
        output_json: String,
        duration_ms: i64,
    },
    /// Inserts a single failed `run_steps` row when execution stopped before pre-dispatch.
    InsertFailed {
        step_index: u32,
        tool_name: String,
        risk_tier: ToolRiskTier,
        idempotency_key: String,
        input_json: String,
        output_json: String,
        duration_ms: i64,
    },
    /// Leaves `run_steps` untouched (e.g. replay-safe tool that proceeded fail-open).
    Skip,
}

/// Owned payload for atomic tool post-dispatch commit.
#[derive(Debug, Clone)]
pub struct AtomicToolPostDispatch {
    pub run_id: String,
    pub thread_id: String,
    pub parent_id: Option<String>,
    pub tool_call_id: String,
    pub intent_state: Option<ToolIntentState>,
    pub step: ToolStepSettlement,
    pub node_content: String,
    pub provider_meta_json: Option<String>,
    pub now_ms: i64,
}
