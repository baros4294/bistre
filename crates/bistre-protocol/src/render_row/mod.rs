//! Pure, storage-independent flat `RenderRow` projection types for thin-glass UI rendering.

mod binary;
mod binary_parts;
mod meta;
mod meta_de;
mod meta_lossy;
#[cfg(test)]
mod meta_tests;
mod project;
mod project_turn;
#[cfg(test)]
mod tests;

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use crate::{ContextAttachmentChip, DagNode, NodeRecord, StoredAttachment};

pub use binary::{
    decode_render_projection, decode_unfold_branch_response, encode_render_projection,
    encode_unfold_branch_response,
};
pub(crate) use binary::{decode_render_projection_wire, write_render_projection_wire};
pub use project::project_thread_render_rows;

/// Schema version for [`RenderProjection`] payloads returned over FFI and daemon IPC.
pub const RENDER_PROJECTION_SCHEMA_VERSION: u32 = 1;

/// Flat row discriminator for virtualized transcript `ListView.builder` rendering.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RenderRowKind {
    UserMessage,
    AssistantTurn,
    ToolActivityGroup,
    CompactionSummary,
    BranchFoldBanner,
    AskUserPrompt,
    PlanApproval,
    GoalCheckNote,
    BackgroundTaskWakeup,
    StreamingTurn,
    Unknown,
}

/// Speaker or system role associated with a projected [`RenderRow`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RenderRowRole {
    User,
    Assistant,
    Tool,
    System,
    BranchFold,
    Unknown,
}

/// Typed badge classification attached to a projected [`RenderRow`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RenderBadgeKind {
    Role,
    Model,
    Incomplete,
    Truncated,
    Excluded,
    PinnedContext,
    BranchFold,
    PlanMode,
    Streaming,
    Unknown,
}

/// Semantic visual tone for badges and status banners.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RenderTone {
    Neutral,
    Accent,
    Warn,
    Error,
    Muted,
    Unknown,
}

/// Typed user action eligible on a projected [`RenderRow`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RenderRowAction {
    Copy,
    CopyPlain,
    Edit,
    Reply,
    Regenerate,
    RegenerateWithModel,
    Continue,
    Delete,
    BranchSwitch,
    BranchNewChat,
    PinContext,
    PinReply,
    ToggleExclude,
    Translate,
    SaveSkill,
    InspectTurn,
    Speak,
    UnfoldBranch,
    ApprovePlan,
    RevisePlan,
    AnswerQuestion,
    Unknown,
}

/// Discriminator for interleaved steps inside an assistant turn's activity drawer.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RenderStepKind {
    Thought,
    ToolCall,
    Unknown,
}

/// Compact badge metadata carried by a [`RenderRow`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RenderRowBadge {
    pub kind: RenderBadgeKind,
    pub label: String,
    pub tone: RenderTone,
}

/// Presentation flags derived in Rust so Flutter stays stateless.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Independent flat UI presentation flags projected once per row."
)]
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct RenderRowStyle {
    pub is_excluded: bool,
    pub is_pinned_context_start: bool,
    pub is_pinned_reply: bool,
    pub is_incomplete: bool,
    pub is_truncated: bool,
    pub show_bottom_divider: bool,
    pub can_act: bool,
}

/// Sibling branch pager metadata for a node whose parent has multiple children.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RenderBranchPager {
    pub parent_key: String,
    pub index: u32,
    pub total: u32,
    pub sibling_ids: Vec<String>,
}

/// Aggregated token, timing, and cost usage across all provider requests in one assistant turn.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RenderTurnUsage {
    pub request_count: u32,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cached_input_tokens: u64,
    pub cache_creation_input_tokens: u64,
    pub reasoning_tokens: u64,
    pub cost_micros: i64,
    pub cost_known: bool,
    pub usage_estimated: bool,
    pub total_elapsed_ms: u64,
    pub total_decode_ms: u64,
    pub total_decode_tokens: u64,
    pub total_decode_tokens_net: bool,
    pub total_output_chunks: u64,
    pub first_token_ms: u64,
    pub first_visible_ms: u64,
}

/// One interleaved thinking trace or committed tool execution step in an assistant turn.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RenderTimelineStep {
    pub id: String,
    pub kind: RenderStepKind,
    pub index: u32,
    pub tool_name: String,
    pub summary: String,
    pub status: String,
    pub text: String,
    pub arguments_json: String,
    pub risk_tier: String,
    pub diff_text: Option<String>,
    pub checkpoint_id: Option<String>,
    pub duration_ms: u64,
    pub has_signature: bool,
    pub attachments: Vec<StoredAttachment>,
}

/// Grouped assistant turn metadata (activity steps + aggregated usage).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RenderTurnPayload {
    pub steps: Vec<RenderTimelineStep>,
    pub total_duration_ms: u64,
    pub tool_count: u32,
    pub has_signature: bool,
    pub usage: Option<RenderTurnUsage>,
}

/// Standalone `ask_user` interactive prompt payload.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RenderAskUserPayload {
    pub question: String,
    pub options: Vec<String>,
}

/// Standalone `exit_plan_mode` approval card payload.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RenderPlanApprovalPayload {
    pub title: Option<String>,
    pub summary: String,
}

/// Folded-branch summary banner payload projected from Stage 2 DAG `BranchFold` nodes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RenderBranchFoldPayload {
    pub folded_branch_head: Option<String>,
    pub folded_count: u32,
    pub summary: String,
}

/// One flat, stable-keyed transcript row ready for virtualized `ListView.builder` rendering.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RenderRow {
    pub key: String,
    pub slot_key: String,
    pub kind: RenderRowKind,
    pub node_id: Option<String>,
    pub parent_id: Option<String>,
    pub node_index: Option<u32>,
    pub covered_node_ids: Vec<String>,
    pub role: RenderRowRole,
    pub created_at_ms: i64,
    pub title: Option<String>,
    pub body: String,
    pub badges: Vec<RenderRowBadge>,
    pub context_chips: Vec<ContextAttachmentChip>,
    pub attachments: Vec<StoredAttachment>,
    pub provider_meta_json: Option<String>,
    pub actions: Vec<RenderRowAction>,
    pub style: RenderRowStyle,
    pub branch_pager: Option<RenderBranchPager>,
    pub turn: Option<RenderTurnPayload>,
    pub ask_user: Option<RenderAskUserPayload>,
    pub plan_approval: Option<RenderPlanApprovalPayload>,
    pub branch_fold: Option<RenderBranchFoldPayload>,
    pub display_frame_bin: Option<Vec<u8>>,
}

const fn default_true() -> bool {
    true
}

/// RPC request payload for `get_thread_render_projection`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RenderProjectionRequest {
    pub thread_id: String,
    #[serde(default)]
    pub selected_children: BTreeMap<String, usize>,
    #[serde(default = "default_true")]
    pub show_thinking_cards: bool,
    #[serde(default = "default_true")]
    pub show_tool_cards: bool,
    #[serde(default)]
    pub is_streaming: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub streaming_text: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub streaming_thinking: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub before_node_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from_node_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<u32>,
}

/// Complete flat transcript projection returned by Rust for one thread.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RenderProjection {
    pub schema_version: u32,
    pub thread_id: String,
    pub rows: Vec<RenderRow>,
    pub visible_node_count: u32,
    pub nav_turn_count: u32,
    pub committed_tool_call_ids: Vec<String>,
    pub trailing_live_steps: Vec<RenderTimelineStep>,
    pub trailing_duration_ms: u64,
    pub trailing_has_signature: bool,
    pub has_earlier: bool,
    pub oldest_node_id: Option<String>,
}

/// Storage-independent inputs passed into [`project_thread_render_rows`].
#[derive(Debug)]
pub struct RenderProjectionInput<'a> {
    pub request: &'a RenderProjectionRequest,
    pub nodes: &'a [NodeRecord],
    pub branch_folds: &'a [DagNode],
    pub excluded_node_ids: &'a [String],
    pub pinned_context_node_id: Option<&'a str>,
    pub pinned_reply_ids: &'a [String],
    pub has_earlier: bool,
}

/// RPC request payload for `unfold_branch`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UnfoldBranchRequest {
    pub thread_id: String,
    pub folded_branch_head: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fold_node_id: Option<String>,
    #[serde(default = "default_true")]
    pub show_thinking_cards: bool,
    #[serde(default = "default_true")]
    pub show_tool_cards: bool,
}

/// Losslessly replayed turns and projected [`RenderRow`]s returned by `unfold_branch`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UnfoldBranchResponse {
    pub thread_id: String,
    pub folded_branch_head: String,
    pub fold_node_id: Option<String>,
    pub nodes: Vec<NodeRecord>,
    pub rows: Vec<RenderRow>,
}
