//! Shared thread snapshot and companion wire DTOs (`ThreadSnapshot`, `ThreadGoal`,
//! `GroundingSource`, `NodeGrounding`, `ChatFile`) used across `bistre-core`,
//! `bistre-ipc-client`, `bistre-ffi`, and binary IPC codecs.

use serde::Serialize;

use crate::{
    BackgroundTaskRecord, BistreError, BistreResult, CheckpointMetadata, DiagnosticKey, GoalStatus,
    NodeRecord, RenderProjection, SearchHit, SteeringMessage, ThreadNodeSummary, TodoItemRecord,
    TreeOutlineNode,
};

const fn default_max_checks() -> u32 {
    3
}

/// The goal set for one chat (strictly distinct from `todo_write` working checklists).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct ThreadGoal {
    pub objective: String,
    pub completed: bool,
    /// What `goal_complete` reported was done and how it was checked.
    pub summary: String,
    /// Separate verification evidence recorded by `goal_complete`.
    #[serde(default)]
    pub verification: String,
    /// Current goal lifecycle status (`active`, `waiting_tasks`, `checking`, `completed`, `stopped`).
    #[serde(default)]
    pub status: GoalStatus,
    /// Work checks triggered on the current user turn.
    #[serde(default)]
    pub check_count: u32,
    /// Maximum work checks allowed per user turn (default 3, clamped 1..=10).
    #[serde(default = "default_max_checks")]
    pub max_checks: u32,
    /// Last update timestamp (Unix ms).
    #[serde(default)]
    pub updated_at_ms: i64,
}

impl ThreadGoal {
    /// Decodes a raw `thread_goal:<id>` JSON payload, failing closed on malformed JSON.
    pub fn decode_json(raw: Option<&str>) -> BistreResult<Option<Self>> {
        let Some(raw) = raw else {
            return Ok(None);
        };
        serde_json::from_str(raw)
            .map(Some)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "goal_decode"))
    }
}

/// One web page a reply used. Only `http`/`https` URLs exist; text fields are bounded.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct GroundingSource {
    pub url: String,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cited_text: Option<String>,
}

impl GroundingSource {
    /// Returns the normalized source URL.
    #[must_use]
    pub fn url(&self) -> &str {
        &self.url
    }

    /// Returns the bounded source title.
    #[must_use]
    pub fn title(&self) -> &str {
        &self.title
    }

    /// Returns the optional cited snippet.
    #[must_use]
    pub fn cited_text(&self) -> Option<&str> {
        self.cited_text.as_deref()
    }
}

/// The web sources one assistant reply used.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct NodeGrounding {
    pub node_id: String,
    pub sources: Vec<GroundingSource>,
}

/// One file of a chat and the message it came with.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct ChatFile {
    pub node_id: String,
    /// You sent it; otherwise a reply or a tool made it.
    pub from_user: bool,
    pub name: String,
    pub mime_type: String,
    pub size_bytes: u64,
    pub blob_rel_path: String,
    pub created_at_ms: i64,
}

/// Single-RPC thread switch and post-run refresh payload.
#[derive(Debug, Clone)]
pub struct ThreadSnapshot {
    pub thread_id: String,
    pub nodes: Vec<NodeRecord>,
    pub has_earlier_nodes: bool,
    pub thread_spend_micros: Option<i64>,
    pub history_rev: i64,
    pub pending_steering: Vec<SteeringMessage>,
    pub context_start_pin: Option<String>,
    pub checkpoints: Vec<CheckpointMetadata>,
    pub draft: Option<String>,
    pub pinned_node_ids: Vec<String>,
    pub pinned_nodes: Vec<NodeRecord>,
    pub reply_prefill: String,
    pub spend_limit_micros: Option<i64>,
    pub excluded_node_ids: Vec<String>,
    pub goal: Option<ThreadGoal>,
    pub persistent_override: Option<bool>,
    pub grounding: Vec<NodeGrounding>,
    pub todos: Vec<TodoItemRecord>,
    pub chat_files: Vec<ChatFile>,
    pub background_tasks: Vec<BackgroundTaskRecord>,
    pub render_projection: RenderProjection,
    pub thread_summary: Option<ThreadNodeSummary>,
    pub tree_outline: Option<Vec<TreeOutlineNode>>,
    pub search_hits: Option<Vec<SearchHit>>,
}
