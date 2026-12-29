//! Lightweight read-only query projections and single-pass UI node metadata projection
//! shared across `bistre-storage`, `bistre-core`, `bistre-ipc-client`, and `bistre-ffi`.

mod meta;
#[cfg(test)]
mod tests;

use std::collections::{BTreeMap, HashSet};

use serde::{Deserialize, Serialize};

use crate::{
    AppHealthSnapshot, AppSettings, AssistantRecord, BackgroundTaskRecord, MoneyMicros, NodeRecord,
    NodeRole, ProviderProfile, RenderProjection, ThreadGoal, ThreadSummary, TodoItemRecord,
};

pub(crate) use meta::append_json_key;
pub use meta::{
    ProjectedNodeMeta, UI_HIDDEN_META_KEYS, project_node_meta_single_pass, ui_node_meta,
};

/// Delivery lane for a queued message on an active run (`steer` at next tool boundary vs
/// `follow_up` after the current assistant reply completes).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SteeringLane {
    Steer,
    #[default]
    #[serde(other)]
    FollowUp,
}

impl SteeringLane {
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Steer => "steer",
            Self::FollowUp => "follow_up",
        }
    }

    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "steer" => Some(Self::Steer),
            "follow_up" => Some(Self::FollowUp),
            _ => None,
        }
    }
}

impl TryFrom<&str> for SteeringLane {
    type Error = crate::BistreError;

    fn try_from(raw: &str) -> crate::BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            crate::BistreError::with_detail(
                crate::DiagnosticKey::InvalidInput,
                "invalid_steering_lane",
            )
        })
    }
}

/// Queued mid-stream user steering message injected cleanly at the next step or turn boundary without cancelling the run.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SteeringMessage {
    pub id: String,
    pub thread_id: String,
    pub run_id: Option<String>,
    pub content: String,
    pub attachments_json: String,
    pub status: String,
    #[serde(default)]
    pub lane: SteeringLane,
    pub created_at_ms: i64,
}

const fn default_thread_snapshot_window() -> usize {
    80
}

const fn default_snapshot_card_flag() -> bool {
    true
}

/// Request parameters for the single-transaction `load_thread_snapshot` RPC.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[expect(
    clippy::struct_excessive_bools,
    reason = "Wire DTO carries independent UI display and optional panel flags for load_thread_snapshot"
)]
pub struct ThreadSnapshotRequest {
    pub thread_id: String,
    #[serde(default = "default_thread_snapshot_window")]
    pub node_window_limit: usize,
    #[serde(default)]
    pub selected_children: BTreeMap<String, usize>,
    #[serde(default = "default_snapshot_card_flag")]
    pub show_thinking_cards: bool,
    #[serde(default = "default_snapshot_card_flag")]
    pub show_tool_cards: bool,
    #[serde(default)]
    pub is_streaming: bool,
    #[serde(default)]
    pub include_thread_summary: bool,
    #[serde(default)]
    pub include_tree_outline: bool,
    #[serde(default)]
    pub search_query: Option<String>,
}

impl Default for ThreadSnapshotRequest {
    fn default() -> Self {
        Self {
            thread_id: String::new(),
            node_window_limit: default_thread_snapshot_window(),
            selected_children: BTreeMap::new(),
            show_thinking_cards: true,
            show_tool_cards: true,
            is_streaming: false,
            include_thread_summary: false,
            include_tree_outline: false,
            search_query: None,
        }
    }
}

/// Single-RPC boot payload combining health, settings, catalog, thread list, active thread
/// window, render projection, metadata, and consistent event cursor.
#[derive(Debug, Clone)]
pub struct BootSnapshot {
    pub health: AppHealthSnapshot,
    pub settings: AppSettings,
    pub providers: Vec<ProviderProfile>,
    pub assistants: Vec<AssistantRecord>,
    pub threads: Vec<ThreadSummary>,
    pub ui_prefs: crate::UiPrefsRecord,
    pub default_models: crate::DefaultModelsPrefs,
    pub active_thread_id: Option<String>,
    pub active_nodes: Vec<NodeRecord>,
    pub active_has_earlier_nodes: bool,
    pub active_thread_spend_micros: Option<i64>,
    pub active_pending_steering: Vec<SteeringMessage>,
    pub active_context_start_pin: Option<String>,
    pub active_checkpoints: Vec<CheckpointMetadata>,
    pub active_draft: Option<String>,
    pub active_render_projection: Option<RenderProjection>,
    pub active_history_rev: i64,
    pub active_pinned_node_ids: Vec<String>,
    pub active_pinned_nodes: Vec<NodeRecord>,
    pub active_reply_prefill: Option<String>,
    pub active_spend_limit_micros: Option<i64>,
    pub active_excluded_node_ids: Vec<String>,
    pub active_persistent_override: Option<bool>,
    pub active_todos: Vec<TodoItemRecord>,
    pub active_background_tasks: Vec<BackgroundTaskRecord>,
    pub active_goal: Option<ThreadGoal>,
    pub event_cursor: i64,
}

/// Metadata-only projection of a workspace checkpoint (omits `pre_image_blob`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CheckpointMetadata {
    pub id: String,
    pub thread_id: String,
    pub run_id: Option<String>,
    pub node_id: Option<String>,
    pub file_path: String,
    pub before_blake3: String,
    pub after_blake3: String,
    pub pre_image_bytes: u64,
    pub created_at_ms: i64,
}

/// One thread that has a finished, non-cancelled run newer than its last-viewed revision.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UnreadDoneEntry {
    pub thread_id: String,
    pub latest_rev: i64,
    pub last_viewed_rev: i64,
    #[serde(default)]
    pub has_viewed_rev: bool,
}

/// Lightweight thread counts, token usage, and settled spend for inspector and dock UIs.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ThreadNodeSummary {
    pub thread_id: String,
    pub total_nodes: u64,
    pub user_turns: u64,
    pub assistant_turns: u64,
    pub pinned_count: u64,
    pub total_input_tokens: u64,
    pub total_output_tokens: u64,
    pub settled_cost_micros: MoneyMicros,
    pub history_rev: i64,
}

/// Compact node entry for tree navigation overlays without full bodies or metadata.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TreeOutlineNode {
    pub id: String,
    pub parent_id: Option<String>,
    pub role: NodeRole,
    pub preview: String,
    pub created_at_ms: i64,
}

/// Snapshot of every live storage reference across SQLite tables for safe garbage collection.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct LiveStorageRefSnapshot {
    pub attachment_rel_paths: HashSet<String>,
    pub node_meta_jsons: Vec<String>,
    pub steering_attachments_jsons: Vec<String>,
    pub background_overflow_paths: HashSet<String>,
}

/// Lightweight attachment hash and storage path reference without `extracted_text`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AttachmentRef {
    pub sha256: String,
    pub storage_rel_path: String,
}

/// Result of a `PRAGMA wal_checkpoint(TRUNCATE)` invocation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CheckpointStats {
    pub busy: i64,
    pub log_frames: i64,
    pub checkpointed_frames: i64,
}

/// Maximum node IDs accepted in a single `StorageHandle::get_node_roles` lookup.
pub const MAX_NODE_ROLE_LOOKUP_IDS: usize = 64;

/// Live attachment references across `attachments` and attachment-bearing `nodes` inside one
/// consistent SQLite read snapshot, used by forensic cleanup to preserve shared fallback caches.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct LiveAttachmentRefs {
    pub attachment_rel_paths: HashSet<String>,
    pub node_meta_jsons: Vec<String>,
}

/// Summary metrics reported by storage for engine health snapshots.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StorageHealth {
    pub schema_version: u32,
    pub wal_mode_active: bool,
    pub thread_count: u64,
    pub node_count: u64,
}
