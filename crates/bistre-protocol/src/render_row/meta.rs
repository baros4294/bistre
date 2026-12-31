//! Pure single-pass, zero-DOM metadata extraction helpers for `RenderRow` projection.

use crate::{ContextAttachmentChip, NodeRecord, NodeRole, StoredAttachment};

use super::meta_de::{
    parse_ask_user_args, parse_node_meta_single_pass, parse_plan_approval_args,
    parse_tool_summary_args,
};
use super::{RenderAskUserPayload, RenderPlanApprovalPayload, RenderTurnUsage};

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct ParsedToolCall {
    pub id: String,
    pub name: String,
    pub arguments_json: String,
}

#[expect(
    clippy::struct_excessive_bools,
    reason = "Single-pass parsed metadata flags from provider_meta_json."
)]
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(super) struct ParsedNodeMeta {
    pub calls: Vec<ParsedToolCall>,
    pub result_call_id: String,
    pub result_name: String,
    pub is_error: bool,
    pub risk_tier: String,
    pub diff_text: Option<String>,
    pub checkpoint_id: Option<String>,
    pub duration_ms: u64,
    pub thinking_text: String,
    pub thinking_duration_ms: u64,
    pub has_signature: bool,
    pub goal_check: bool,
    pub bg_task_wakeup: bool,
    pub interrupted: bool,
    pub truncated: bool,
    pub model_id: String,
    pub usage: Option<SingleUsage>,
    pub attachments: Vec<StoredAttachment>,
    pub context_chips: Vec<ContextAttachmentChip>,
    pub slim_meta_json: Option<String>,
    pub compacted_count: u64,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(super) struct SingleUsage {
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cached_input_tokens: u64,
    pub cache_creation_input_tokens: u64,
    pub reasoning_tokens: u64,
    pub cost_micros: i64,
    pub cost_known: bool,
    pub usage_estimated: bool,
    pub elapsed_ms: u64,
    pub decode_ms: u64,
    pub decode_tokens: u64,
    pub decode_tokens_net: bool,
    pub output_chunks: u64,
    pub first_token_ms: u64,
    pub first_visible_ms: u64,
}

pub(super) fn default_node_meta() -> ParsedNodeMeta {
    ParsedNodeMeta {
        risk_tier: "tier0_read_only".to_owned(),
        ..ParsedNodeMeta::default()
    }
}

pub(super) fn parse_node_meta(node: &NodeRecord) -> ParsedNodeMeta {
    parse_node_meta_single_pass(node.provider_meta_json.as_deref())
}

pub(super) fn is_tool_step_node(node: &NodeRecord, meta: &ParsedNodeMeta) -> bool {
    node.role == NodeRole::Tool
        || (node.role == NodeRole::Assistant
            && node.content.trim().is_empty()
            && !meta.calls.is_empty())
}

pub(super) fn find_matching_call<'a>(
    nodes: &[&NodeRecord],
    metas: &'a [ParsedNodeMeta],
    index: usize,
    call_id: &str,
) -> Option<&'a ParsedToolCall> {
    let mut i = index;
    while i > 0 {
        i -= 1;
        let Some(node) = nodes.get(i) else { break };
        if node.role == NodeRole::Tool {
            continue;
        }
        if node.role != NodeRole::Assistant {
            return None;
        }
        let meta = metas.get(i)?;
        return meta.calls.iter().find(|c| c.id == call_id);
    }
    None
}

pub(super) fn ask_user_of(
    nodes: &[&NodeRecord],
    metas: &[ParsedNodeMeta],
    index: usize,
) -> Option<RenderAskUserPayload> {
    let node = nodes.get(index)?;
    let meta = metas.get(index)?;
    if node.role != NodeRole::Tool || meta.result_name != "ask_user" || meta.is_error {
        return None;
    }
    let call = find_matching_call(nodes, metas, index, &meta.result_call_id)?;
    let args = parse_ask_user_args(&call.arguments_json)?;
    let question = args.question.0?.trim().to_owned();
    if question.is_empty() {
        return None;
    }
    Some(RenderAskUserPayload {
        question,
        options: args.options.0,
    })
}

pub(super) fn plan_approval_of(
    nodes: &[&NodeRecord],
    metas: &[ParsedNodeMeta],
    index: usize,
) -> Option<RenderPlanApprovalPayload> {
    let node = nodes.get(index)?;
    let meta = metas.get(index)?;
    if node.role != NodeRole::Tool || meta.result_name != "exit_plan_mode" || meta.is_error {
        return None;
    }
    let call = find_matching_call(nodes, metas, index, &meta.result_call_id)?;
    let args = parse_plan_approval_args(&call.arguments_json)?;
    let summary = args.summary.0?.trim().to_owned();
    if summary.is_empty() {
        return None;
    }
    let title = args
        .title
        .0
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());
    Some(RenderPlanApprovalPayload { title, summary })
}

pub(super) fn tool_call_summary(call: &ParsedToolCall) -> String {
    let Some(args) = parse_tool_summary_args(&call.arguments_json) else {
        return call.name.clone();
    };
    let candidates = [
        args.path.0,
        args.from.0,
        args.pattern.0,
        args.command.0,
        args.url.0,
        args.query.0,
    ];
    for raw in candidates.into_iter().flatten() {
        let clean = raw.trim().replace('\n', " ");
        if clean.is_empty() {
            continue;
        }
        let clipped: String = clean.chars().take(120).collect();
        return format!("{} {clipped}", call.name);
    }
    call.name.clone()
}

pub(super) fn aggregate_turn_usage(items: &[SingleUsage]) -> Option<RenderTurnUsage> {
    let first = items.first()?;
    let mut agg = RenderTurnUsage {
        request_count: u32::try_from(items.len()).unwrap_or(u32::MAX),
        cost_known: true,
        first_token_ms: first.first_token_ms,
        first_visible_ms: first.first_visible_ms,
        ..RenderTurnUsage::default()
    };
    for u in items {
        agg.input_tokens = agg.input_tokens.saturating_add(u.input_tokens);
        agg.output_tokens = agg.output_tokens.saturating_add(u.output_tokens);
        agg.cached_input_tokens = agg
            .cached_input_tokens
            .saturating_add(u.cached_input_tokens);
        agg.cache_creation_input_tokens = agg
            .cache_creation_input_tokens
            .saturating_add(u.cache_creation_input_tokens);
        agg.reasoning_tokens = agg.reasoning_tokens.saturating_add(u.reasoning_tokens);
        agg.cost_micros = agg.cost_micros.saturating_add(u.cost_micros);
        agg.cost_known &= u.cost_known;
        agg.usage_estimated |= u.usage_estimated;
        agg.total_elapsed_ms = agg.total_elapsed_ms.saturating_add(u.elapsed_ms);
        agg.total_decode_ms = agg.total_decode_ms.saturating_add(u.decode_ms);
        let net_decode_tokens = if u.decode_tokens_net {
            u.decode_tokens
        } else {
            u.decode_tokens.saturating_sub(1)
        };
        agg.total_decode_tokens = agg.total_decode_tokens.saturating_add(net_decode_tokens);
        agg.total_output_chunks = agg.total_output_chunks.saturating_add(u.output_chunks);
    }
    agg.total_decode_tokens_net = agg.total_decode_tokens > 0;
    Some(agg)
}
