//! Phase 4 subagent control, two-stage transcript forensics, worktree conflict resolution,
//! and skill enablement state DTOs shared across core, daemon, FFI, and Flutter bridge.

use serde::{Deserialize, Serialize};

use crate::{NodeRole, RunStatus};

/// Control action targeting a child subagent from either the User (RPC) or Parent Orchestrator.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SubagentControlAction {
    Stop,
    Continue,
    Steer,
    Inspect,
}

impl SubagentControlAction {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Stop => "stop",
            Self::Continue => "continue",
            Self::Steer => "steer",
            Self::Inspect => "inspect",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "stop" => Some(Self::Stop),
            "continue" => Some(Self::Continue),
            "steer" => Some(Self::Steer),
            "inspect" => Some(Self::Inspect),
            _ => None,
        }
    }
}

/// Two-stage bounded forensics mode for inspecting an isolated child subagent transcript.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SubagentInspectMode {
    #[default]
    Index,
    Slice,
}

impl SubagentInspectMode {
    pub fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "slice" => Self::Slice,
            _ => Self::Index,
        }
    }
}

/// Compact metadata row returned by `inspect(mode: "index")` without dumping full payloads.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SubagentTranscriptIndexRow {
    pub step: u32,
    pub event_type: String,
    pub tool_name: Option<String>,
    pub status: String,
    pub char_len: u32,
    pub error_flag: bool,
}

/// Bounded transcript payload item returned by `inspect(mode: "slice")` or `list_subagent_transcript`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SubagentTranscriptEntry {
    pub id: String,
    pub step: u32,
    pub role: NodeRole,
    pub content: String,
    pub tool_name: Option<String>,
    pub status: String,
    pub created_at_ms: i64,
    pub truncated: bool,
}

/// Two-stage response for `list_subagent_transcript` and `subagent_control(action: "inspect")`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SubagentTranscriptSlice {
    pub sub_run_id: String,
    pub mode: SubagentInspectMode,
    pub total_entries: u32,
    pub next_cursor: Option<u32>,
    #[serde(default)]
    pub index_rows: Vec<SubagentTranscriptIndexRow>,
    #[serde(default)]
    pub entries: Vec<SubagentTranscriptEntry>,
}

/// Unified control request accepted by `control_subagent` RPC and parent `subagent_control` tool.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SubagentControlRequest {
    pub sub_run_id: String,
    pub action: SubagentControlAction,
    #[serde(default)]
    pub message: Option<String>,
    #[serde(default)]
    pub interrupt: bool,
    #[serde(default)]
    pub mode: SubagentInspectMode,
    #[serde(default)]
    pub step_range: Option<(u32, u32)>,
    #[serde(default)]
    pub max_chars: Option<u32>,
}

/// Result of a dual-actor subagent control command (`stop`, `continue`, `steer`, `inspect`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SubagentControlResult {
    pub sub_run_id: String,
    pub action: SubagentControlAction,
    pub ok: bool,
    pub status: RunStatus,
    pub held_by: Option<String>,
    pub stop_reason: Option<String>,
    pub mailbox_seq: Option<i64>,
    pub message: String,
    #[serde(default)]
    pub inspect: Option<SubagentTranscriptSlice>,
}

/// Result of applying, discarding, or garbage-collecting a subagent worktree / conflict patch.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorktreeConflictResult {
    pub sub_run_id: String,
    pub status: RunStatus,
    pub applied: bool,
    pub discarded: bool,
    pub unified_diff: Option<String>,
    pub message: String,
}

/// Structured read-only diff preview of a preserved subagent worktree.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorktreePreviewResult {
    pub sub_run_id: String,
    pub status: RunStatus,
    pub unified_diff: String,
    pub files_changed: Vec<String>,
    pub worktree_path: Option<String>,
}

/// Unified skill state entry surfaced across global + per-thread toggle APIs (`agentskills.io`).
#[expect(
    clippy::struct_excessive_bools,
    reason = "Flat DTO exposing independent skill enablement, loaded, not_sent, and lock flags."
)]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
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
