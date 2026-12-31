//! Durable agent run and skill enablement state DTOs shared across core, daemon, FFI, and Flutter bridge.

use crate::ThinDeserialize;
use serde::Serialize;

use crate::{MoneyMicros, RunStatus, ThreadMode, UnattendedPolicy};

/// Persistent durable agent run record (`agent_runs` table) for crash recovery and unattended execution.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
pub struct AgentRunRecord {
    pub id: String,
    pub thread_id: String,
    pub parent_run_id: Option<String>,
    pub root_node_id: Option<String>,
    pub mode: ThreadMode,
    pub status: RunStatus,
    pub step_index: u32,
    pub max_steps: u32,
    pub unattended_policy: UnattendedPolicy,
    pub worktree_path: Option<String>,
    pub retry_after_ms: Option<i64>,
    pub last_heartbeat_ms: i64,
    pub partial_text_buffer: String,
    pub partial_thinking_buffer: String,
    pub cost_micros: MoneyMicros,
    pub error_key: Option<String>,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
    #[serde(default)]
    pub spawn_depth: u32,
    #[serde(default)]
    pub worktree_owner: Option<String>,
    #[serde(default)]
    pub held_by: Option<String>,
    #[serde(default)]
    pub stop_reason: Option<String>,
    #[serde(default)]
    pub base_commit_sha: Option<String>,
    #[serde(default)]
    pub conflict_diff: Option<String>,
    #[serde(default)]
    pub profile_name: Option<String>,
}

/// Unified skill state entry surfaced across global + per-thread toggle APIs (`agentskills.io`).
#[expect(
    clippy::struct_excessive_bools,
    reason = "Flat DTO exposing independent skill enablement, loaded, not_sent, and lock flags."
)]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
pub struct SkillStateEntry {
    pub slug: String,
    pub name: String,
    pub description: String,
    pub source: String,
    pub enabled_global: bool,
    pub enabled_thread: Option<bool>,
    pub effective_enabled: bool,
    pub loaded: bool,
    pub not_sent: bool,
    pub read_only: bool,
    pub disable_model_invocation: bool,
}
