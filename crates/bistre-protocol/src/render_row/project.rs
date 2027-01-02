//! Pure deterministic projection from thread DAG / node records into flat `RenderRow`s.

use std::collections::{BTreeMap, HashMap, HashSet};

use crate::{DagNode, NodePayload, NodeRecord, NodeRole};

use super::meta::{
    ParsedNodeMeta, ask_user_of, is_tool_step_node, parse_node_meta, plan_approval_of,
};
use super::project_turn::{
    build_streaming_row, collect_assistant_turn, finalize_dividers, row_badges, row_style,
    standalone_actions,
};
use super::{
    RENDER_PROJECTION_SCHEMA_VERSION, RenderBadgeKind, RenderBranchFoldPayload, RenderBranchPager,
    RenderProjection, RenderProjectionInput, RenderRow, RenderRowAction, RenderRowBadge,
    RenderRowKind, RenderRowRole, RenderRowStyle, RenderTone,
};

const ROOT_PARENT_KEY: &str = "__root__";

pub(super) fn compute_slot_key(key: &str, branch_pager: Option<&RenderBranchPager>) -> String {
    match branch_pager {
        Some(pager) => format!("row:fork:{}", pager.parent_key),
        None => key.to_owned(),
    }
}

pub(super) struct VisibleBranch<'a> {
    pub(super) nodes: Vec<&'a NodeRecord>,
    pub(super) pagers: Vec<Option<RenderBranchPager>>,
}

pub(super) struct TurnBuildCtx<'a> {
    pub(super) input: &'a RenderProjectionInput<'a>,
    pub(super) branch: &'a VisibleBranch<'a>,
    pub(super) metas: &'a [ParsedNodeMeta],
    pub(super) excluded: &'a HashSet<&'a str>,
    pub(super) pinned_replies: &'a HashSet<&'a str>,
}

/// Projects a thread's active branch, Stage 2 `BranchFold` summaries, and optional streaming
/// tail into a flat, deterministic [`RenderProjection`] ready for virtualized UI rendering.
#[must_use]
pub fn project_thread_render_rows(input: &RenderProjectionInput<'_>) -> RenderProjection {
    let branch = resolve_visible_branch(
        input.nodes,
        &input.request.selected_children,
        input.has_earlier,
    );
    let metas: Vec<ParsedNodeMeta> = branch.nodes.iter().map(|n| parse_node_meta(n)).collect();
    let excluded: HashSet<&str> = input.excluded_node_ids.iter().map(String::as_str).collect();
    let pinned_replies: HashSet<&str> = input.pinned_reply_ids.iter().map(String::as_str).collect();
    let committed_tool_call_ids: Vec<String> = branch
        .nodes
        .iter()
        .zip(metas.iter())
        .filter(|(n, m)| n.role == NodeRole::Tool && !m.result_call_id.is_empty())
        .map(|(_, m)| m.result_call_id.clone())
        .collect();

    let ctx = TurnBuildCtx {
        input,
        branch: &branch,
        metas: &metas,
        excluded: &excluded,
        pinned_replies: &pinned_replies,
    };

    let fold_by_id: HashMap<crate::NodeId, &DagNode> = input
        .branch_folds
        .iter()
        .filter(|n| matches!(n.payload.as_ref(), NodePayload::BranchFold { .. }))
        .map(|n| (n.id, n))
        .collect();
    let loaded_ids: HashSet<&str> = input.nodes.iter().map(|n| n.id.as_str()).collect();
    let mut emitted_folds: HashSet<crate::NodeId> = HashSet::new();
    let mut node_rows = Vec::with_capacity(branch.nodes.len());
    let (mut trailing_steps, mut trailing_duration_ms, mut trailing_has_sig) =
        (Vec::new(), 0, false);

    let mut i = 0;
    while i < branch.nodes.len() {
        let Some(node) = branch.nodes.get(i).copied() else {
            break;
        };
        if let Ok(nid) = crate::NodeId::parse(&node.id)
            && let Some(&fold_dag) = fold_by_id.get(&nid)
        {
            if let Some(banner) = build_branch_fold_banner(fold_dag) {
                node_rows.push(banner);
                emitted_folds.insert(fold_dag.id);
            }
            i += 1;
            continue;
        }
        let Some(meta) = metas.get(i) else {
            break;
        };
        if let Some(standalone) = classify_standalone_row(&branch.nodes, &metas, i, node) {
            node_rows.push(build_standalone_row(&ctx, i, node, meta, standalone));
            i += 1;
            continue;
        }
        if is_tool_step_node(node, meta) || node.role == NodeRole::Assistant {
            let turn_out = collect_assistant_turn(&ctx, i);
            i = turn_out.next_index;
            if let Some(row) = turn_out.row {
                node_rows.push(row);
            } else {
                trailing_steps = turn_out.trailing_steps;
                trailing_duration_ms = turn_out.trailing_duration_ms;
                trailing_has_sig = turn_out.trailing_has_signature;
            }
            continue;
        }
        node_rows.push(build_standalone_row(
            &ctx,
            i,
            node,
            meta,
            StandalonePayload::Basic,
        ));
        i += 1;
    }

    let mut rows = project_branch_fold_banners(input.branch_folds, &emitted_folds, &loaded_ids);
    rows.extend(node_rows);

    if input.request.is_streaming && input.request.before_node_id.is_none() {
        rows.push(build_streaming_row(
            input.request,
            &trailing_steps,
            trailing_duration_ms,
            trailing_has_sig,
        ));
    }

    finalize_dividers(&mut rows, input.request.is_streaming);
    let nav_turn_count = u32::try_from(
        rows.iter()
            .filter(|r| {
                !matches!(
                    r.kind,
                    RenderRowKind::ToolActivityGroup | RenderRowKind::StreamingTurn
                )
            })
            .count(),
    )
    .unwrap_or(u32::MAX);

    RenderProjection {
        schema_version: RENDER_PROJECTION_SCHEMA_VERSION,
        thread_id: input.request.thread_id.clone(),
        rows,
        visible_node_count: u32::try_from(branch.nodes.len()).unwrap_or(u32::MAX),
        nav_turn_count,
        committed_tool_call_ids,
        trailing_live_steps: trailing_steps,
        trailing_duration_ms,
        trailing_has_signature: trailing_has_sig,
        has_earlier: input.has_earlier,
        oldest_node_id: input.nodes.first().map(|n| n.id.clone()),
    }
}

fn top_loaded_ancestor<'a>(nodes: &'a [NodeRecord]) -> Option<&'a str> {
    let last = nodes.last()?;
    let by_id: BTreeMap<&str, &'a NodeRecord> = nodes.iter().map(|n| (n.id.as_str(), n)).collect();
    let mut current = last;
    for _ in 0..nodes.len() {
        let Some(parent_id) = current.parent_id.as_deref() else {
            break;
        };
        let Some(&parent) = by_id.get(parent_id) else {
            break;
        };
        current = parent;
    }
    Some(current.id.as_str())
}

fn resolve_visible_branch<'a>(
    nodes: &'a [NodeRecord],
    selected_children: &BTreeMap<String, usize>,
    has_earlier: bool,
) -> VisibleBranch<'a> {
    if nodes.is_empty() {
        return VisibleBranch {
            nodes: Vec::new(),
            pagers: Vec::new(),
        };
    }
    let loaded_ids: HashSet<&str> = nodes.iter().map(|n| n.id.as_str()).collect();
    let mut by_parent: BTreeMap<&str, Vec<&'a NodeRecord>> = BTreeMap::new();
    for node in nodes {
        let key = node
            .parent_id
            .as_deref()
            .filter(|pid| loaded_ids.contains(pid))
            .unwrap_or(ROOT_PARENT_KEY);
        by_parent.entry(key).or_default().push(node);
    }
    let newest_top = has_earlier.then(|| top_loaded_ancestor(nodes)).flatten();
    let mut result = Vec::new();
    let mut pagers = Vec::new();
    let mut visited = HashSet::new();
    let mut current_parent = ROOT_PARENT_KEY;
    while let Some(siblings) = by_parent.get(current_parent) {
        if siblings.is_empty() {
            break;
        }
        let default_idx = if current_parent == ROOT_PARENT_KEY
            && let Some(top_id) = newest_top
        {
            siblings
                .iter()
                .position(|n| n.id.as_str() == top_id)
                .unwrap_or_else(|| siblings.len().saturating_sub(1))
        } else {
            siblings.len().saturating_sub(1)
        };
        let chosen_idx = selected_children
            .get(current_parent)
            .copied()
            .unwrap_or(default_idx)
            .min(siblings.len().saturating_sub(1));
        let Some(&chosen) = siblings.get(chosen_idx) else {
            break;
        };
        if !visited.insert(chosen.id.as_str()) {
            break;
        }
        let is_synthetic_root = current_parent == ROOT_PARENT_KEY && has_earlier;
        let pager = (siblings.len() > 1 && !is_synthetic_root).then(|| RenderBranchPager {
            parent_key: current_parent.to_owned(),
            index: u32::try_from(chosen_idx).unwrap_or(u32::MAX),
            total: u32::try_from(siblings.len()).unwrap_or(u32::MAX),
            sibling_ids: siblings.iter().map(|n| n.id.clone()).collect(),
        });
        result.push(chosen);
        pagers.push(pager);
        current_parent = chosen.id.as_str();
    }
    VisibleBranch {
        nodes: result,
        pagers,
    }
}

fn build_branch_fold_banner(dag_node: &DagNode) -> Option<RenderRow> {
    let NodePayload::BranchFold {
        summary,
        folded_branch_head,
        folded_count,
    } = dag_node.payload.as_ref()
    else {
        return None;
    };
    let id_hex = dag_node.id.to_hex();
    let key = format!("row:fold:{id_hex}");
    Some(RenderRow {
        slot_key: key.clone(),
        key,
        kind: RenderRowKind::BranchFoldBanner,
        node_id: Some(id_hex.as_str().to_owned()),
        parent_id: None,
        node_index: None,
        covered_node_ids: vec![id_hex.as_str().to_owned()],
        role: RenderRowRole::BranchFold,
        created_at_ms: dag_node.created_at_ms,
        title: None,
        body: summary.clone(),
        badges: vec![RenderRowBadge {
            kind: RenderBadgeKind::BranchFold,
            label: folded_count.to_string(),
            tone: RenderTone::Accent,
        }],
        context_chips: Vec::new(),
        attachments: Vec::new(),
        provider_meta_json: None,
        actions: vec![RenderRowAction::UnfoldBranch],
        style: RenderRowStyle::default(),
        branch_pager: None,
        turn: None,
        ask_user: None,
        plan_approval: None,
        branch_fold: Some(RenderBranchFoldPayload {
            folded_branch_head: Some(folded_branch_head.to_hex().as_str().to_owned()),
            folded_count: *folded_count,
            summary: summary.clone(),
        }),
        display_frame_bin: None,
    })
}

fn project_branch_fold_banners(
    branch_folds: &[DagNode],
    emitted_folds: &HashSet<crate::NodeId>,
    loaded_ids: &HashSet<&str>,
) -> Vec<RenderRow> {
    let mut folds: Vec<&DagNode> = branch_folds
        .iter()
        .filter(|n| {
            matches!(n.payload.as_ref(), NodePayload::BranchFold { .. })
                && !emitted_folds.contains(&n.id)
                && !loaded_ids.contains(n.id.to_hex().as_str())
        })
        .collect();
    crate::sort_stable_by_thin(&mut folds, &mut |a, b| {
        a.created_at_ms.cmp(&b.created_at_ms)
    });
    folds
        .into_iter()
        .filter_map(build_branch_fold_banner)
        .collect()
}

enum StandalonePayload {
    AskUser(super::RenderAskUserPayload),
    PlanApproval(super::RenderPlanApprovalPayload),
    Basic,
}

pub(super) fn is_standalone_tool_card(
    nodes: &[&NodeRecord],
    metas: &[ParsedNodeMeta],
    idx: usize,
) -> bool {
    ask_user_of(nodes, metas, idx).is_some() || plan_approval_of(nodes, metas, idx).is_some()
}

fn classify_standalone_row(
    nodes: &[&NodeRecord],
    metas: &[ParsedNodeMeta],
    idx: usize,
    node: &NodeRecord,
) -> Option<StandalonePayload> {
    if let Some(asked) = ask_user_of(nodes, metas, idx) {
        return Some(StandalonePayload::AskUser(asked));
    }
    if let Some(plan) = plan_approval_of(nodes, metas, idx) {
        return Some(StandalonePayload::PlanApproval(plan));
    }
    (node.role == NodeRole::User).then_some(StandalonePayload::Basic)
}

fn build_standalone_row(
    ctx: &TurnBuildCtx<'_>,
    idx: usize,
    node: &NodeRecord,
    meta: &ParsedNodeMeta,
    payload: StandalonePayload,
) -> RenderRow {
    let can_act = idx + 1 == ctx.branch.nodes.len() && !ctx.input.request.is_streaming;
    match payload {
        StandalonePayload::AskUser(asked) => {
            let key = format!("row:node:{}", node.id);
            let branch_pager = ctx.branch.pagers.get(idx).cloned().flatten();
            let slot_key = compute_slot_key(&key, branch_pager.as_ref());
            RenderRow {
                key,
                slot_key,
                kind: RenderRowKind::AskUserPrompt,
                node_id: Some(node.id.clone()),
                parent_id: node.parent_id.clone(),
                node_index: Some(u32::try_from(idx).unwrap_or(u32::MAX)),
                covered_node_ids: vec![node.id.clone()],
                role: RenderRowRole::Tool,
                created_at_ms: node.created_at_ms,
                title: None,
                body: asked.question.clone(),
                badges: Vec::new(),
                context_chips: Vec::new(),
                attachments: Vec::new(),
                provider_meta_json: None,
                actions: if can_act {
                    vec![RenderRowAction::AnswerQuestion]
                } else {
                    Vec::new()
                },
                style: RenderRowStyle {
                    can_act,
                    ..RenderRowStyle::default()
                },
                branch_pager,
                turn: None,
                ask_user: Some(asked),
                plan_approval: None,
                branch_fold: None,
                display_frame_bin: None,
            }
        }
        StandalonePayload::PlanApproval(plan) => {
            let key = format!("row:node:{}", node.id);
            let branch_pager = ctx.branch.pagers.get(idx).cloned().flatten();
            let slot_key = compute_slot_key(&key, branch_pager.as_ref());
            RenderRow {
                key,
                slot_key,
                kind: RenderRowKind::PlanApproval,
                node_id: Some(node.id.clone()),
                parent_id: node.parent_id.clone(),
                node_index: Some(u32::try_from(idx).unwrap_or(u32::MAX)),
                covered_node_ids: vec![node.id.clone()],
                role: RenderRowRole::Tool,
                created_at_ms: node.created_at_ms,
                title: plan.title.clone(),
                body: plan.summary.clone(),
                badges: vec![RenderRowBadge {
                    kind: RenderBadgeKind::PlanMode,
                    label: "plan".to_owned(),
                    tone: RenderTone::Neutral,
                }],
                context_chips: Vec::new(),
                attachments: Vec::new(),
                provider_meta_json: None,
                actions: if can_act {
                    vec![RenderRowAction::ApprovePlan, RenderRowAction::RevisePlan]
                } else {
                    Vec::new()
                },
                style: RenderRowStyle {
                    can_act,
                    ..RenderRowStyle::default()
                },
                branch_pager,
                turn: None,
                ask_user: None,
                plan_approval: Some(plan),
                branch_fold: None,
                display_frame_bin: None,
            }
        }
        StandalonePayload::Basic => build_basic_node_row(ctx, idx, node, meta, can_act),
    }
}

fn build_basic_node_row(
    ctx: &TurnBuildCtx<'_>,
    idx: usize,
    node: &NodeRecord,
    meta: &ParsedNodeMeta,
    can_act: bool,
) -> RenderRow {
    let idle = !ctx.input.request.is_streaming;
    let (kind, role) = match node.role {
        NodeRole::User if meta.goal_check => (RenderRowKind::GoalCheckNote, RenderRowRole::System),
        NodeRole::User if meta.bg_task_wakeup => {
            (RenderRowKind::BackgroundTaskWakeup, RenderRowRole::System)
        }
        NodeRole::System if meta.compacted_count > 0 => {
            (RenderRowKind::CompactionSummary, RenderRowRole::System)
        }
        NodeRole::User => (RenderRowKind::UserMessage, RenderRowRole::User),
        NodeRole::Assistant => (RenderRowKind::AssistantTurn, RenderRowRole::Assistant),
        NodeRole::Tool => (RenderRowKind::ToolActivityGroup, RenderRowRole::Tool),
        NodeRole::System | NodeRole::Unknown => (RenderRowKind::UserMessage, RenderRowRole::System),
    };
    let style = row_style(ctx, node, meta, can_act);
    let badges = row_badges(style, meta);
    let actions = standalone_actions(
        kind,
        idle,
        ctx.branch
            .pagers
            .get(idx)
            .and_then(Option::as_ref)
            .is_some(),
        !node.content.trim().is_empty(),
    );
    let (context_chips, body) = if node.role == NodeRole::User {
        (meta.context_chips.clone(), node.content.clone())
    } else {
        (Vec::new(), node.content.clone())
    };
    let key = format!("row:node:{}", node.id);
    let branch_pager = ctx.branch.pagers.get(idx).cloned().flatten();
    let slot_key = compute_slot_key(&key, branch_pager.as_ref());
    RenderRow {
        key,
        slot_key,
        kind,
        node_id: Some(node.id.clone()),
        parent_id: node.parent_id.clone(),
        node_index: Some(u32::try_from(idx).unwrap_or(u32::MAX)),
        covered_node_ids: vec![node.id.clone()],
        role,
        created_at_ms: node.created_at_ms,
        title: None,
        body,
        badges,
        context_chips,
        attachments: meta.attachments.clone(),
        provider_meta_json: meta.slim_meta_json.clone(),
        actions,
        style,
        branch_pager,
        turn: None,
        ask_user: None,
        plan_approval: None,
        branch_fold: None,
        display_frame_bin: None,
    }
}
