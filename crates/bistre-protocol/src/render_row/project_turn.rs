//! Turn grouping, streaming row, badge/action/style, and divider helpers for `RenderRow` projection.

use crate::{NodeRecord, NodeRole};

use super::meta::{
    ParsedNodeMeta, SingleUsage, aggregate_turn_usage, find_matching_call, is_tool_step_node,
    tool_call_summary,
};
use super::project::{TurnBuildCtx, compute_slot_key, is_standalone_tool_card};
use super::{
    RenderBadgeKind, RenderProjectionRequest, RenderRow, RenderRowAction, RenderRowBadge,
    RenderRowKind, RenderRowRole, RenderRowStyle, RenderStepKind, RenderTimelineStep, RenderTone,
    RenderTurnPayload,
};

pub(super) struct TurnCollectResult {
    pub(super) next_index: usize,
    pub(super) row: Option<RenderRow>,
    pub(super) trailing_steps: Vec<RenderTimelineStep>,
    pub(super) trailing_duration_ms: u64,
    pub(super) trailing_has_signature: bool,
}

struct TurnAcc {
    steps: Vec<RenderTimelineStep>,
    usages: Vec<SingleUsage>,
    covered: Vec<String>,
    thought_counter: u32,
    total_duration_ms: u64,
    tool_count: u32,
    has_signature: bool,
}

impl TurnAcc {
    fn new() -> Self {
        Self {
            steps: Vec::new(),
            usages: Vec::new(),
            covered: Vec::new(),
            thought_counter: 0,
            total_duration_ms: 0,
            tool_count: 0,
            has_signature: false,
        }
    }

    fn record_assistant(
        &mut self,
        cur: &NodeRecord,
        meta: &ParsedNodeMeta,
        show_thinking_cards: bool,
    ) {
        if let Some(u) = meta.usage {
            self.usages.push(u);
        }
        self.has_signature |= meta.has_signature;
        let trimmed = meta.thinking_text.trim();
        if show_thinking_cards && !trimmed.is_empty() {
            self.thought_counter = self.thought_counter.saturating_add(1);
            self.total_duration_ms = self
                .total_duration_ms
                .saturating_add(meta.thinking_duration_ms);
            self.steps.push(RenderTimelineStep {
                id: format!("{}:thought", cur.id),
                kind: RenderStepKind::Thought,
                index: self.thought_counter,
                tool_name: String::new(),
                summary: String::new(),
                status: "completed".to_owned(),
                text: trimmed.to_owned(),
                arguments_json: String::new(),
                risk_tier: String::new(),
                diff_text: None,
                checkpoint_id: None,
                duration_ms: meta.thinking_duration_ms,
                has_signature: meta.has_signature,
                attachments: Vec::new(),
            });
        }
    }
}

pub(super) fn collect_assistant_turn(ctx: &TurnBuildCtx<'_>, start: usize) -> TurnCollectResult {
    let nodes = &ctx.branch.nodes;
    let req = ctx.input.request;
    let mut i = start;
    while i < nodes.len() {
        let (Some(n), Some(m)) = (nodes.get(i), ctx.metas.get(i)) else {
            break;
        };
        if !is_tool_step_node(n, m) || is_standalone_tool_card(nodes, ctx.metas, i) {
            break;
        }
        i += 1;
    }

    let mut acc = TurnAcc::new();
    for k in start..i {
        let (Some(cur), Some(meta)) = (nodes.get(k).copied(), ctx.metas.get(k)) else {
            continue;
        };
        acc.covered.push(cur.id.clone());
        if cur.role == NodeRole::Assistant {
            acc.record_assistant(cur, meta, req.show_thinking_cards);
        } else if cur.role == NodeRole::Tool {
            acc.total_duration_ms = acc.total_duration_ms.saturating_add(meta.duration_ms);
            acc.tool_count = acc.tool_count.saturating_add(1);
            if req.show_tool_cards {
                acc.steps
                    .push(build_tool_step(nodes, ctx.metas, k, cur, meta));
            }
        }
    }

    let mut final_reply: Option<(&NodeRecord, &ParsedNodeMeta, usize)> = None;
    if let (Some(&cand), Some(cand_meta)) = (nodes.get(i), ctx.metas.get(i))
        && cand.role == NodeRole::Assistant
        && !is_tool_step_node(cand, cand_meta)
    {
        acc.covered.push(cand.id.clone());
        acc.record_assistant(cand, cand_meta, req.show_thinking_cards);
        final_reply = Some((cand, cand_meta, i));
        i += 1;
    }

    finalize_collected_turn(ctx, start, i, final_reply, acc)
}

fn finalize_collected_turn(
    ctx: &TurnBuildCtx<'_>,
    start: usize,
    next_index: usize,
    final_reply: Option<(&NodeRecord, &ParsedNodeMeta, usize)>,
    acc: TurnAcc,
) -> TurnCollectResult {
    let nodes = &ctx.branch.nodes;
    let req = ctx.input.request;
    if final_reply.is_none() && req.is_streaming && next_index == nodes.len() {
        return TurnCollectResult {
            next_index,
            row: None,
            trailing_steps: acc.steps,
            trailing_duration_ms: acc.total_duration_ms,
            trailing_has_signature: acc.has_signature,
        };
    }
    if final_reply.is_none() && acc.steps.is_empty() {
        return TurnCollectResult {
            next_index,
            row: None,
            trailing_steps: Vec::new(),
            trailing_duration_ms: 0,
            trailing_has_signature: false,
        };
    }

    let Some((anchor, anchor_meta, anchor_idx, kind)) = (match final_reply {
        Some((n, m, idx)) => Some((n, m, idx, RenderRowKind::AssistantTurn)),
        None => nodes
            .get(start)
            .copied()
            .zip(ctx.metas.get(start))
            .map(|(n, m)| (n, m, start, RenderRowKind::ToolActivityGroup)),
    }) else {
        return TurnCollectResult {
            next_index,
            row: None,
            trailing_steps: Vec::new(),
            trailing_duration_ms: 0,
            trailing_has_signature: false,
        };
    };

    let can_act = anchor_idx + 1 == nodes.len() && !req.is_streaming;
    let style = row_style(ctx, anchor, anchor_meta, can_act);
    let badges = row_badges(style, anchor_meta);
    let has_pager = ctx
        .branch
        .pagers
        .get(anchor_idx)
        .and_then(Option::as_ref)
        .is_some();
    let has_body = !anchor.content.trim().is_empty();
    let actions = assistant_actions(kind, style, !req.is_streaming, has_pager, has_body);

    let key = format!("row:node:{}", anchor.id);
    let branch_pager = ctx.branch.pagers.get(anchor_idx).cloned().flatten();
    let slot_key = compute_slot_key(&key, branch_pager.as_ref());
    let row = RenderRow {
        key,
        slot_key,
        kind,
        node_id: Some(anchor.id.clone()),
        parent_id: anchor.parent_id.clone(),
        node_index: Some(u32::try_from(anchor_idx).unwrap_or(u32::MAX)),
        covered_node_ids: acc.covered,
        role: RenderRowRole::Assistant,
        created_at_ms: anchor.created_at_ms,
        title: None,
        body: anchor.content.clone(),
        badges,
        context_chips: Vec::new(),
        attachments: anchor_meta.attachments.clone(),
        provider_meta_json: anchor_meta.slim_meta_json.clone(),
        actions,
        style,
        branch_pager,
        turn: Some(RenderTurnPayload {
            steps: acc.steps,
            total_duration_ms: acc.total_duration_ms,
            tool_count: acc.tool_count,
            has_signature: acc.has_signature,
            usage: aggregate_turn_usage(&acc.usages),
        }),
        ask_user: None,
        plan_approval: None,
        branch_fold: None,
        display_frame_bin: None,
    };

    TurnCollectResult {
        next_index,
        row: Some(row),
        trailing_steps: Vec::new(),
        trailing_duration_ms: 0,
        trailing_has_signature: false,
    }
}

fn build_tool_step(
    nodes: &[&NodeRecord],
    metas: &[ParsedNodeMeta],
    index: usize,
    node: &NodeRecord,
    meta: &ParsedNodeMeta,
) -> RenderTimelineStep {
    let call = find_matching_call(nodes, metas, index, &meta.result_call_id);
    let summary = call.map_or_else(|| meta.result_name.clone(), tool_call_summary);
    RenderTimelineStep {
        id: node.id.clone(),
        kind: RenderStepKind::ToolCall,
        index: u32::try_from(index).unwrap_or(u32::MAX),
        tool_name: meta.result_name.clone(),
        summary,
        status: if meta.is_error {
            "failed".to_owned()
        } else {
            "completed".to_owned()
        },
        text: node.content.clone(),
        arguments_json: call.map_or_else(String::new, |c| c.arguments_json.clone()),
        risk_tier: meta.risk_tier.clone(),
        diff_text: meta.diff_text.clone(),
        checkpoint_id: meta.checkpoint_id.clone(),
        duration_ms: meta.duration_ms,
        has_signature: false,
        attachments: meta.attachments.clone(),
    }
}

pub(super) fn build_streaming_row(
    req: &RenderProjectionRequest,
    trailing_steps: &[RenderTimelineStep],
    trailing_duration_ms: u64,
    trailing_has_signature: bool,
) -> RenderRow {
    let tool_count = u32::try_from(
        trailing_steps
            .iter()
            .filter(|s| s.kind == RenderStepKind::ToolCall)
            .count(),
    )
    .unwrap_or(u32::MAX);
    let key = format!("row:streaming:{}", req.thread_id);
    RenderRow {
        slot_key: key.clone(),
        key,
        kind: RenderRowKind::StreamingTurn,
        node_id: None,
        parent_id: None,
        node_index: None,
        covered_node_ids: Vec::new(),
        role: RenderRowRole::Assistant,
        created_at_ms: 0,
        title: None,
        body: req.streaming_text.clone().unwrap_or_default(),
        badges: vec![RenderRowBadge {
            kind: RenderBadgeKind::Streaming,
            label: "streaming".to_owned(),
            tone: RenderTone::Accent,
        }],
        context_chips: Vec::new(),
        attachments: Vec::new(),
        provider_meta_json: None,
        actions: Vec::new(),
        style: RenderRowStyle::default(),
        branch_pager: None,
        turn: Some(RenderTurnPayload {
            steps: trailing_steps.to_vec(),
            total_duration_ms: trailing_duration_ms,
            tool_count,
            has_signature: trailing_has_signature,
            usage: None,
        }),
        ask_user: None,
        plan_approval: None,
        branch_fold: None,
        display_frame_bin: None,
    }
}

pub(super) fn row_style(
    ctx: &TurnBuildCtx<'_>,
    node: &NodeRecord,
    meta: &ParsedNodeMeta,
    can_act: bool,
) -> RenderRowStyle {
    RenderRowStyle {
        is_excluded: ctx.excluded.contains(node.id.as_str()),
        is_pinned_context_start: ctx.input.pinned_context_node_id == Some(node.id.as_str()),
        is_pinned_reply: ctx.pinned_replies.contains(node.id.as_str()),
        is_incomplete: meta.interrupted || meta.truncated,
        is_truncated: meta.truncated,
        show_bottom_divider: false,
        can_act,
    }
}

pub(super) fn row_badges(style: RenderRowStyle, meta: &ParsedNodeMeta) -> Vec<RenderRowBadge> {
    let mut badges = Vec::new();
    if !meta.model_id.is_empty() {
        badges.push(RenderRowBadge {
            kind: RenderBadgeKind::Model,
            label: meta.model_id.clone(),
            tone: RenderTone::Muted,
        });
    }
    if style.is_pinned_context_start {
        badges.push(RenderRowBadge {
            kind: RenderBadgeKind::PinnedContext,
            label: "pinned_context".to_owned(),
            tone: RenderTone::Accent,
        });
    }
    if style.is_excluded {
        badges.push(RenderRowBadge {
            kind: RenderBadgeKind::Excluded,
            label: "excluded".to_owned(),
            tone: RenderTone::Muted,
        });
    }
    if style.is_truncated {
        badges.push(RenderRowBadge {
            kind: RenderBadgeKind::Truncated,
            label: "truncated".to_owned(),
            tone: RenderTone::Warn,
        });
    } else if style.is_incomplete {
        badges.push(RenderRowBadge {
            kind: RenderBadgeKind::Incomplete,
            label: "incomplete".to_owned(),
            tone: RenderTone::Warn,
        });
    }
    badges
}

pub(super) fn standalone_actions(
    kind: RenderRowKind,
    idle: bool,
    has_pager: bool,
    has_body: bool,
) -> Vec<RenderRowAction> {
    match kind {
        RenderRowKind::UserMessage => {
            let mut a = vec![
                RenderRowAction::Copy,
                RenderRowAction::PinReply,
                RenderRowAction::InspectTurn,
            ];
            if has_body {
                a.push(RenderRowAction::CopyPlain);
            }
            if has_pager {
                a.push(RenderRowAction::BranchSwitch);
            }
            if idle {
                a.extend([
                    RenderRowAction::Edit,
                    RenderRowAction::Regenerate,
                    RenderRowAction::Delete,
                    RenderRowAction::PinContext,
                    RenderRowAction::ToggleExclude,
                    RenderRowAction::BranchNewChat,
                ]);
                if has_body {
                    a.push(RenderRowAction::Translate);
                }
            }
            a
        }
        _ => Vec::new(),
    }
}

fn assistant_actions(
    kind: RenderRowKind,
    style: RenderRowStyle,
    idle: bool,
    has_pager: bool,
    has_body: bool,
) -> Vec<RenderRowAction> {
    if kind != RenderRowKind::AssistantTurn {
        return Vec::new();
    }
    let mut a = vec![
        RenderRowAction::Copy,
        RenderRowAction::PinReply,
        RenderRowAction::Reply,
        RenderRowAction::Speak,
        RenderRowAction::InspectTurn,
    ];
    if has_body {
        a.extend([RenderRowAction::CopyPlain, RenderRowAction::SaveSkill]);
    }
    if has_pager {
        a.push(RenderRowAction::BranchSwitch);
    }
    if idle {
        a.extend([
            RenderRowAction::Edit,
            RenderRowAction::Regenerate,
            RenderRowAction::RegenerateWithModel,
            RenderRowAction::Delete,
            RenderRowAction::PinContext,
            RenderRowAction::ToggleExclude,
            RenderRowAction::BranchNewChat,
        ]);
        if has_body {
            a.push(RenderRowAction::Translate);
        }
        if style.is_incomplete {
            a.push(RenderRowAction::Continue);
        }
    }
    a
}

pub(super) fn finalize_dividers(rows: &mut [RenderRow], is_streaming: bool) {
    let count = rows.len();
    for (idx, row) in rows.iter_mut().enumerate() {
        row.style.show_bottom_divider =
            (idx + 1 < count || is_streaming) && row.kind == RenderRowKind::AssistantTurn;
    }
}
