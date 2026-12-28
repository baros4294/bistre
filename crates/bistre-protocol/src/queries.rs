//! Lightweight read-only query projections and single-pass UI node metadata projection
//! shared across `bistre-storage`, `bistre-core`, `bistre-ipc-client`, and `bistre-ffi`.

use std::collections::{BTreeMap, HashSet};

use serde::Serialize;

use crate::{
    AppHealthSnapshot, AppSettings, AssistantRecord, BackgroundTaskRecord, MoneyMicros, NodeRecord,
    NodeRole, ProviderProfile, RenderProjection, StoredAttachment, ThreadGoal, ThreadSummary,
    TodoItemRecord,
};

/// Delivery lane for a queued message on an active run (`steer` at next tool boundary vs
/// `follow_up` after the current assistant reply completes).
#[derive(
    Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize,
)]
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
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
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
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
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
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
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
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct UnreadDoneEntry {
    pub thread_id: String,
    pub latest_rev: i64,
    pub last_viewed_rev: i64,
    #[serde(default)]
    pub has_viewed_rev: bool,
}

/// Lightweight thread counts, token usage, and settled spend for inspector and dock UIs.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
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
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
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

pub(crate) fn append_json_key(buf: &mut String, key: &str) {
    if key.bytes().all(|b| b >= 0x20 && b != b'"' && b != b'\\') {
        buf.push('"');
        buf.push_str(key);
        buf.push_str("\":");
    } else if let Ok(escaped) = serde_json::to_string(key) {
        buf.push_str(&escaped);
        buf.push(':');
    }
}

struct ProjectedMetaVisitor<'a> {
    raw_len: usize,
    _marker: core::marker::PhantomData<&'a ()>,
}

impl<'de> serde::de::Visitor<'de> for ProjectedMetaVisitor<'de> {
    type Value = ProjectedNodeMeta;

    fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("a JSON object")
    }

    fn visit_map<A>(self, mut map: A) -> Result<Self::Value, A::Error>
    where
        A: serde::de::MapAccess<'de>,
    {
        let mut out = ProjectedNodeMeta::default();
        let mut slim = String::with_capacity(self.raw_len.clamp(2, 256));
        slim.push('{');
        let mut first = true;

        while let Some(key) = map.next_key::<std::borrow::Cow<'de, str>>()? {
            match key.as_ref() {
                "attachments" => {
                    let raw_atts: &'de serde_json::value::RawValue = map.next_value()?;
                    match serde_json::from_str::<Vec<StoredAttachment>>(raw_atts.get()) {
                        Ok(v) => out.attachments = v,
                        Err(err) => {
                            tracing::debug!(error = %err, "parse node attachments failed");
                        }
                    }
                }
                "context_attachments" => {
                    let raw_ctx: &'de serde_json::value::RawValue = map.next_value()?;
                    match serde_json::from_str::<Vec<crate::ResolvedContextItem>>(raw_ctx.get()) {
                        Ok(items) => {
                            out.context_chips = items
                                .iter()
                                .filter(|item| item.ok && !item.content.trim().is_empty())
                                .map(crate::ContextAttachmentChip::from)
                                .collect();
                        }
                        Err(err) => {
                            tracing::debug!(error = %err, "parse node context attachments failed");
                        }
                    }
                }
                k if UI_HIDDEN_META_KEYS.contains(&k) => {
                    let _ignored: serde::de::IgnoredAny = map.next_value()?;
                }
                k => {
                    let raw_val: &'de serde_json::value::RawValue = map.next_value()?;
                    let trimmed = raw_val.get().trim();
                    if k == "interrupted" {
                        out.interrupted = trimmed == "true";
                    } else if k == "truncated" {
                        out.truncated = trimmed == "true";
                    }
                    if !first {
                        slim.push(',');
                    }
                    first = false;
                    append_json_key(&mut slim, k);
                    slim.push_str(trimmed);
                }
            }
        }
        slim.push('}');
        out.slim_meta_json = Some(slim);
        Ok(out)
    }
}

/// Parses `NodeRecord.provider_meta_json` in a single pass, extracting `interrupted`,
/// `truncated`, `attachments`, and compact `context_chips` while stripping
/// [`UI_HIDDEN_META_KEYS`] and raw context payloads from the UI-visible metadata payload.
#[must_use]
pub fn project_node_meta_single_pass(raw: Option<&str>) -> ProjectedNodeMeta {
    let Some(text) = raw else {
        return ProjectedNodeMeta::default();
    };
    let mut de = serde_json::Deserializer::from_str(text);
    let visitor = ProjectedMetaVisitor {
        raw_len: text.len(),
        _marker: core::marker::PhantomData,
    };
    if let Ok(projected) = serde::Deserializer::deserialize_map(&mut de, visitor)
        && de.end().is_ok()
    {
        return projected;
    }
    ProjectedNodeMeta {
        slim_meta_json: Some(text.to_owned()),
        ..ProjectedNodeMeta::default()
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
    use serde_json::{Value, json};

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

    #[test]
    fn single_pass_node_projection_handles_all_hidden_escaped_and_non_object_inputs() {
        let all_hidden = r#"{"reasoning_blocks":[],"server_state":{"a":1},"grounding":{"v":1},"origin":{"d":"x"}}"#;
        let projected_hidden = project_node_meta_single_pass(Some(all_hidden));
        assert_eq!(projected_hidden.slim_meta_json.as_deref(), Some("{}"));
        assert!(!projected_hidden.interrupted);
        assert!(!projected_hidden.truncated);

        let escaped =
            r#"{"note":"line1\n\"quoted\"","truncated":true,"reasoning_blocks":[{"k":"v"}]}"#;
        let projected_escaped = project_node_meta_single_pass(Some(escaped));
        assert!(projected_escaped.truncated);
        let slim = projected_escaped.slim_meta_json.unwrap_or_default();
        let val: Value = serde_json::from_str(&slim).unwrap_or(Value::Null);
        assert_eq!(val.get("note"), Some(&json!("line1\n\"quoted\"")));
        assert!(val.get("reasoning_blocks").is_none());

        let array_json = "[1,2,3]";
        assert_eq!(
            project_node_meta_single_pass(Some(array_json))
                .slim_meta_json
                .as_deref(),
            Some(array_json)
        );
        let broken = "{not-json";
        assert_eq!(
            project_node_meta_single_pass(Some(broken))
                .slim_meta_json
                .as_deref(),
            Some(broken)
        );
    }
}
