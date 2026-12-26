//! Lightweight read-only query projections and single-pass UI node metadata projection
//! shared across `bistre-storage`, `bistre-core`, `bistre-ipc-client`, and `bistre-ffi`.

use std::collections::HashSet;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::{
    AppHealthSnapshot, AppSettings, AssistantRecord, MoneyMicros, NodeRecord, NodeRole,
    ProviderProfile, StoredAttachment, ThreadSummary,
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
    pub fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "steer" => Self::Steer,
            _ => Self::FollowUp,
        }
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

/// Single-RPC boot payload combining health, settings, catalog, thread list, active thread
/// window, metadata, and consistent event cursor.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BootSnapshot {
    pub health: AppHealthSnapshot,
    pub settings: AppSettings,
    pub providers: Vec<ProviderProfile>,
    pub assistants: Vec<AssistantRecord>,
    pub threads: Vec<ThreadSummary>,
    pub ui_prefs_json: Option<String>,
    pub default_models_json: Option<String>,
    pub active_thread_id: Option<String>,
    pub active_nodes: Vec<NodeRecord>,
    pub active_has_earlier_nodes: bool,
    pub active_thread_spend_micros: Option<i64>,
    pub active_pending_steering: Vec<SteeringMessage>,
    pub active_context_start_pin: Option<String>,
    pub active_checkpoints: Vec<CheckpointMetadata>,
    pub active_draft: Option<String>,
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

/// Keys of a node's metadata the app never reads: opaque reasoning payloads and
/// signatures, server chain state, and parts delivered typed elsewhere (grounding through
/// `list_thread_grounding`, attachments on the node DTO). They stay in storage for replay.
pub const UI_HIDDEN_META_KEYS: [&str; 5] = [
    "reasoning_blocks",
    "server_state",
    "grounding",
    "attachments",
    "origin",
];

/// Single-pass projection of a stored `NodeRecord.provider_meta_json` for UI DTOs.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ProjectedNodeMeta {
    pub slim_meta_json: Option<String>,
    pub attachments: Vec<StoredAttachment>,
    pub context_chips: Vec<crate::ContextAttachmentChip>,
    pub interrupted: bool,
    pub truncated: bool,
}

/// Parses `NodeRecord.provider_meta_json` in a single pass, extracting `interrupted`,
/// `truncated`, `attachments`, and compact `context_chips` while stripping
/// [`UI_HIDDEN_META_KEYS`] and raw context payloads from the UI-visible metadata payload.
#[must_use]
pub fn project_node_meta_single_pass(raw: Option<&str>) -> ProjectedNodeMeta {
    let Some(text) = raw else {
        return ProjectedNodeMeta::default();
    };
    let Ok(parsed) = serde_json::from_str::<Value>(text) else {
        return ProjectedNodeMeta {
            slim_meta_json: Some(text.to_owned()),
            ..ProjectedNodeMeta::default()
        };
    };
    let Value::Object(mut map) = parsed else {
        return ProjectedNodeMeta {
            slim_meta_json: Some(text.to_owned()),
            ..ProjectedNodeMeta::default()
        };
    };
    let interrupted = map
        .get("interrupted")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let truncated = map
        .get("truncated")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let attachments = map
        .remove("attachments")
        .and_then(
            |raw_atts| match serde_json::from_value::<Vec<StoredAttachment>>(raw_atts) {
                Ok(v) => Some(v),
                Err(err) => {
                    tracing::debug!(error = %err, "parse node attachments failed");
                    None
                }
            },
        )
        .unwrap_or_default();
    let context_chips = map
        .remove("context_attachments")
        .and_then(|raw_ctx| {
            match serde_json::from_value::<Vec<crate::ResolvedContextItem>>(raw_ctx) {
                Ok(items) => Some(
                    items
                        .iter()
                        .filter(|item| item.ok && !item.content.trim().is_empty())
                        .map(crate::ContextAttachmentChip::from)
                        .collect(),
                ),
                Err(err) => {
                    tracing::debug!(error = %err, "parse node context attachments failed");
                    None
                }
            }
        })
        .unwrap_or_default();
    for key in UI_HIDDEN_META_KEYS {
        map.remove(key);
    }
    ProjectedNodeMeta {
        slim_meta_json: Some(Value::Object(map).to_string()),
        attachments,
        context_chips,
        interrupted,
        truncated,
    }
}

/// Returns the slim UI metadata JSON (everything except [`UI_HIDDEN_META_KEYS`]).
#[must_use]
pub fn ui_node_meta(raw: Option<&str>) -> Option<String> {
    project_node_meta_single_pass(raw).slim_meta_json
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

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    #[test]
    fn single_pass_node_projection_extracts_flags_attachments_and_strips_opaque_keys() {
        let raw = json!({
            "model_id": "test-chat-model",
            "input_tokens": 12,
            "thinking_text": "because",
            "interrupted": true,
            "truncated": false,
            "reasoning_blocks": [{ "kind": "anthropic_thinking", "thinking": "x", "signature": "s".repeat(2048) }],
            "server_state": { "response_id": "resp_1" },
            "grounding": { "v": 1, "sources": [] },
            "origin": { "dialect": "anthropic" },
            "attachments": [{
                "id": "att-1",
                "name": "note.txt",
                "mime_type": "text/plain",
                "size_bytes": 42,
                "blake3_hex": "abc",
                "blob_rel_path": "attachments/abc.txt"
            }]
        })
        .to_string();

        let projected = project_node_meta_single_pass(Some(&raw));
        assert!(projected.interrupted);
        assert!(!projected.truncated);
        assert_eq!(projected.attachments.len(), 1);
        assert_eq!(
            projected.attachments.first().map(|a| a.name.as_str()),
            Some("note.txt")
        );
        let slim = projected.slim_meta_json.unwrap_or_default();
        let val: Value = serde_json::from_str(&slim).unwrap_or(Value::Null);
        assert_eq!(val.get("model_id"), Some(&json!("test-chat-model")));
        assert_eq!(val.get("input_tokens"), Some(&json!(12)));
        assert_eq!(val.get("thinking_text"), Some(&json!("because")));
        for hidden in UI_HIDDEN_META_KEYS {
            assert!(val.get(hidden).is_none(), "hidden key leaked: {hidden}");
        }
        assert!(slim.len() < raw.len() / 2);
        assert_eq!(
            project_node_meta_single_pass(None),
            ProjectedNodeMeta::default()
        );
    }
}
