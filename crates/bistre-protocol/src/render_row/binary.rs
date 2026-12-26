//! Compact little-endian binary wire codec for [`RenderProjection`].
//! Eliminates UI-isolate JSON map decoding for transcript projections.

use crate::binary_ipc::{
    BinReader, BinWriter, MAX_BINARY_ARRAY_ITEMS, ProjectedNodeRecord, read_projected_nodes,
    write_projected_nodes,
};
use crate::{
    BistreError, BistreResult, ContextAttachmentChip, ContextMentionKind, DiagnosticKey,
    StoredAttachment,
};

use super::{
    RenderAskUserPayload, RenderBranchFoldPayload, RenderBranchPager, RenderPlanApprovalPayload,
    RenderProjection, RenderRow, RenderRowAction, RenderRowKind, RenderRowRole, RenderRowStyle,
    RenderStepKind, RenderTimelineStep, RenderTurnPayload, RenderTurnUsage, UnfoldBranchResponse,
};

const BIN_WIRE_VERSION: u8 = 1;

fn decode_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, "render_projection_bin")
}

fn read_len(r: &mut BinReader<'_>) -> BistreResult<usize> {
    let n = usize::try_from(r.read_u32()?).map_err(|_| decode_err())?;
    if n > MAX_BINARY_ARRAY_ITEMS {
        return Err(decode_err());
    }
    Ok(n)
}

fn write_len(w: &mut BinWriter<'_>, len: usize) -> BistreResult<()> {
    let n = u32::try_from(len).map_err(|_| decode_err())?;
    w.write_u32(n);
    Ok(())
}

fn write_strings(w: &mut BinWriter<'_>, items: &[String]) -> BistreResult<()> {
    write_len(w, items.len())?;
    for s in items {
        w.write_str(s)?;
    }
    Ok(())
}

fn read_strings(r: &mut BinReader<'_>) -> BistreResult<Vec<String>> {
    let n = read_len(r)?;
    let mut out = Vec::with_capacity(n.min(64));
    for _ in 0..n {
        out.push(r.read_string()?);
    }
    Ok(out)
}

const fn row_kind_to_u8(k: RenderRowKind) -> u8 {
    match k {
        RenderRowKind::UserMessage => 0,
        RenderRowKind::AssistantTurn => 1,
        RenderRowKind::ToolActivityGroup => 2,
        RenderRowKind::CompactionSummary => 3,
        RenderRowKind::BranchFoldBanner => 4,
        RenderRowKind::AskUserPrompt => 5,
        RenderRowKind::PlanApproval => 6,
        RenderRowKind::GoalCheckNote => 7,
        RenderRowKind::BackgroundTaskWakeup => 8,
        RenderRowKind::StreamingTurn => 9,
        RenderRowKind::Unknown => 10,
    }
}

const fn row_kind_from_u8(v: u8) -> RenderRowKind {
    match v {
        0 => RenderRowKind::UserMessage,
        1 => RenderRowKind::AssistantTurn,
        2 => RenderRowKind::ToolActivityGroup,
        3 => RenderRowKind::CompactionSummary,
        4 => RenderRowKind::BranchFoldBanner,
        5 => RenderRowKind::AskUserPrompt,
        6 => RenderRowKind::PlanApproval,
        7 => RenderRowKind::GoalCheckNote,
        8 => RenderRowKind::BackgroundTaskWakeup,
        9 => RenderRowKind::StreamingTurn,
        _ => RenderRowKind::Unknown,
    }
}

const fn row_role_to_u8(r: RenderRowRole) -> u8 {
    match r {
        RenderRowRole::User => 0,
        RenderRowRole::Assistant => 1,
        RenderRowRole::Tool => 2,
        RenderRowRole::System => 3,
        RenderRowRole::BranchFold => 4,
        RenderRowRole::Unknown => 5,
    }
}

const fn row_role_from_u8(v: u8) -> RenderRowRole {
    match v {
        0 => RenderRowRole::User,
        1 => RenderRowRole::Assistant,
        2 => RenderRowRole::Tool,
        3 => RenderRowRole::System,
        4 => RenderRowRole::BranchFold,
        _ => RenderRowRole::Unknown,
    }
}

const fn action_to_u8(a: RenderRowAction) -> u8 {
    match a {
        RenderRowAction::Copy => 0,
        RenderRowAction::Edit => 1,
        RenderRowAction::Regenerate => 2,
        RenderRowAction::Continue => 3,
        RenderRowAction::Delete => 4,
        RenderRowAction::BranchSwitch => 5,
        RenderRowAction::PinContext => 6,
        RenderRowAction::PinReply => 7,
        RenderRowAction::ToggleExclude => 8,
        RenderRowAction::UnfoldBranch => 9,
        RenderRowAction::ApprovePlan => 10,
        RenderRowAction::RevisePlan => 11,
        RenderRowAction::AnswerQuestion => 12,
        RenderRowAction::CopyPlain => 13,
        RenderRowAction::Reply => 14,
        RenderRowAction::Translate => 15,
        RenderRowAction::SaveSkill => 16,
        RenderRowAction::BranchNewChat => 17,
        RenderRowAction::InspectTurn => 18,
        RenderRowAction::Speak => 19,
        RenderRowAction::RegenerateWithModel => 20,
        RenderRowAction::Unknown => 21,
    }
}

const fn action_from_u8(v: u8) -> RenderRowAction {
    match v {
        0 => RenderRowAction::Copy,
        1 => RenderRowAction::Edit,
        2 => RenderRowAction::Regenerate,
        3 => RenderRowAction::Continue,
        4 => RenderRowAction::Delete,
        5 => RenderRowAction::BranchSwitch,
        6 => RenderRowAction::PinContext,
        7 => RenderRowAction::PinReply,
        8 => RenderRowAction::ToggleExclude,
        9 => RenderRowAction::UnfoldBranch,
        10 => RenderRowAction::ApprovePlan,
        11 => RenderRowAction::RevisePlan,
        12 => RenderRowAction::AnswerQuestion,
        13 => RenderRowAction::CopyPlain,
        14 => RenderRowAction::Reply,
        15 => RenderRowAction::Translate,
        16 => RenderRowAction::SaveSkill,
        17 => RenderRowAction::BranchNewChat,
        18 => RenderRowAction::InspectTurn,
        19 => RenderRowAction::Speak,
        20 => RenderRowAction::RegenerateWithModel,
        _ => RenderRowAction::Unknown,
    }
}

const fn step_kind_to_u8(k: RenderStepKind) -> u8 {
    match k {
        RenderStepKind::Thought => 0,
        RenderStepKind::ToolCall => 1,
        RenderStepKind::Unknown => 2,
    }
}

const fn step_kind_from_u8(v: u8) -> RenderStepKind {
    match v {
        0 => RenderStepKind::Thought,
        1 => RenderStepKind::ToolCall,
        _ => RenderStepKind::Unknown,
    }
}

const fn mention_kind_to_u8(k: ContextMentionKind) -> u8 {
    match k {
        ContextMentionKind::File => 0,
        ContextMentionKind::Diff => 1,
        ContextMentionKind::Memory => 2,
        ContextMentionKind::Thread => 3,
        ContextMentionKind::Mcp => 4,
        ContextMentionKind::Unknown => 5,
    }
}

const fn mention_kind_from_u8(v: u8) -> ContextMentionKind {
    match v {
        0 => ContextMentionKind::File,
        1 => ContextMentionKind::Diff,
        2 => ContextMentionKind::Memory,
        3 => ContextMentionKind::Thread,
        4 => ContextMentionKind::Mcp,
        _ => ContextMentionKind::Unknown,
    }
}

fn write_attachments(w: &mut BinWriter<'_>, items: &[StoredAttachment]) -> BistreResult<()> {
    write_len(w, items.len())?;
    for a in items {
        w.write_str(&a.id)?;
        w.write_str(&a.name)?;
        w.write_str(&a.mime_type)?;
        w.write_str(&a.blob_rel_path)?;
        w.write_u64(a.size_bytes);
        w.write_str(&a.blake3_hex)?;
    }
    Ok(())
}

fn read_attachments(r: &mut BinReader<'_>) -> BistreResult<Vec<StoredAttachment>> {
    let n = read_len(r)?;
    let mut out = Vec::with_capacity(n.min(32));
    for _ in 0..n {
        out.push(StoredAttachment {
            id: r.read_string()?,
            name: r.read_string()?,
            mime_type: r.read_string()?,
            blob_rel_path: r.read_string()?,
            size_bytes: r.read_u64()?,
            blake3_hex: r.read_string()?,
        });
    }
    Ok(out)
}

fn write_chips(w: &mut BinWriter<'_>, items: &[ContextAttachmentChip]) -> BistreResult<()> {
    write_len(w, items.len())?;
    for c in items {
        w.write_u8(mention_kind_to_u8(c.kind));
        w.write_str(&c.target)?;
        w.write_str(&c.label)?;
        w.write_bool(c.truncated);
    }
    Ok(())
}

fn read_chips(r: &mut BinReader<'_>) -> BistreResult<Vec<ContextAttachmentChip>> {
    let n = read_len(r)?;
    let mut out = Vec::with_capacity(n.min(32));
    for _ in 0..n {
        out.push(ContextAttachmentChip {
            kind: mention_kind_from_u8(r.read_u8()?),
            target: r.read_string()?,
            label: r.read_string()?,
            truncated: r.read_bool()?,
        });
    }
    Ok(out)
}

fn write_steps(w: &mut BinWriter<'_>, steps: &[RenderTimelineStep]) -> BistreResult<()> {
    write_len(w, steps.len())?;
    for s in steps {
        w.write_str(&s.id)?;
        w.write_u8(step_kind_to_u8(s.kind));
        w.write_u32(s.index);
        w.write_str(&s.tool_name)?;
        w.write_str(&s.summary)?;
        w.write_str(&s.status)?;
        w.write_str(&s.text)?;
        w.write_str(&s.arguments_json)?;
        w.write_str(&s.risk_tier)?;
        w.write_opt_str(s.diff_text.as_deref())?;
        w.write_opt_str(s.checkpoint_id.as_deref())?;
        w.write_u64(s.duration_ms);
        w.write_bool(s.has_signature);
        write_attachments(w, &s.attachments)?;
    }
    Ok(())
}

fn read_steps(r: &mut BinReader<'_>) -> BistreResult<Vec<RenderTimelineStep>> {
    let n = read_len(r)?;
    let mut out = Vec::with_capacity(n.min(32));
    for _ in 0..n {
        out.push(RenderTimelineStep {
            id: r.read_string()?,
            kind: step_kind_from_u8(r.read_u8()?),
            index: r.read_u32()?,
            tool_name: r.read_string()?,
            summary: r.read_string()?,
            status: r.read_string()?,
            text: r.read_string()?,
            arguments_json: r.read_string()?,
            risk_tier: r.read_string()?,
            diff_text: r.read_opt_string()?,
            checkpoint_id: r.read_opt_string()?,
            duration_ms: r.read_u64()?,
            has_signature: r.read_bool()?,
            attachments: read_attachments(r)?,
        });
    }
    Ok(out)
}

fn style_to_bits(s: RenderRowStyle) -> u8 {
    u8::from(s.is_excluded)
        | (u8::from(s.is_pinned_context_start) << 1)
        | (u8::from(s.is_pinned_reply) << 2)
        | (u8::from(s.is_incomplete) << 3)
        | (u8::from(s.is_truncated) << 4)
        | (u8::from(s.show_bottom_divider) << 5)
        | (u8::from(s.can_act) << 6)
}

const fn style_from_bits(bits: u8) -> RenderRowStyle {
    RenderRowStyle {
        is_excluded: (bits & (1 << 0)) != 0,
        is_pinned_context_start: (bits & (1 << 1)) != 0,
        is_pinned_reply: (bits & (1 << 2)) != 0,
        is_incomplete: (bits & (1 << 3)) != 0,
        is_truncated: (bits & (1 << 4)) != 0,
        show_bottom_divider: (bits & (1 << 5)) != 0,
        can_act: (bits & (1 << 6)) != 0,
    }
}

fn write_row_extras(w: &mut BinWriter<'_>, row: &RenderRow) -> BistreResult<()> {
    let flags = u8::from(row.branch_pager.is_some())
        | (u8::from(row.turn.is_some()) << 1)
        | (u8::from(row.ask_user.is_some()) << 2)
        | (u8::from(row.plan_approval.is_some()) << 3)
        | (u8::from(row.branch_fold.is_some()) << 4);
    w.write_u8(flags);
    if let Some(p) = &row.branch_pager {
        w.write_str(&p.parent_key)?;
        w.write_u32(p.index);
        w.write_u32(p.total);
        write_strings(w, &p.sibling_ids)?;
    }
    if let Some(t) = &row.turn {
        write_steps(w, &t.steps)?;
        w.write_u64(t.total_duration_ms);
        w.write_u32(t.tool_count);
        w.write_bool(t.has_signature);
        if let Some(u) = &t.usage {
            w.write_u8(1);
            w.write_u32(u.request_count);
            w.write_u64(u.input_tokens);
            w.write_u64(u.output_tokens);
            w.write_u64(u.cached_input_tokens);
            w.write_u64(u.cache_creation_input_tokens);
            w.write_u64(u.reasoning_tokens);
            w.write_i64(u.cost_micros);
            w.write_bool(u.cost_known);
            w.write_bool(u.usage_estimated);
        } else {
            w.write_u8(0);
        }
    }
    if let Some(a) = &row.ask_user {
        w.write_str(&a.question)?;
        write_strings(w, &a.options)?;
    }
    if let Some(p) = &row.plan_approval {
        w.write_opt_str(p.title.as_deref())?;
        w.write_str(&p.summary)?;
    }
    if let Some(f) = &row.branch_fold {
        w.write_opt_str(f.folded_branch_head.as_deref())?;
        w.write_u32(f.folded_count);
        w.write_str(&f.summary)?;
    }
    Ok(())
}

fn write_row(w: &mut BinWriter<'_>, row: &RenderRow) -> BistreResult<()> {
    w.write_str(&row.key)?;
    w.write_u8(row_kind_to_u8(row.kind));
    w.write_opt_str(row.node_id.as_deref())?;
    w.write_opt_str(row.parent_id.as_deref())?;
    w.write_opt_u32(row.node_index);
    write_strings(w, &row.covered_node_ids)?;
    w.write_u8(row_role_to_u8(row.role));
    w.write_i64(row.created_at_ms);
    w.write_opt_str(row.title.as_deref())?;
    w.write_str(&row.body)?;
    write_chips(w, &row.context_chips)?;
    write_attachments(w, &row.attachments)?;
    w.write_opt_str(row.provider_meta_json.as_deref())?;
    write_len(w, row.actions.len())?;
    for &a in &row.actions {
        w.write_u8(action_to_u8(a));
    }
    w.write_u8(style_to_bits(row.style));
    write_row_extras(w, row)
}

fn read_turn(r: &mut BinReader<'_>) -> BistreResult<RenderTurnPayload> {
    let steps = read_steps(r)?;
    let total_duration_ms = r.read_u64()?;
    let tool_count = r.read_u32()?;
    let has_signature = r.read_bool()?;
    let usage = match r.read_u8()? {
        0 => None,
        1 => Some(RenderTurnUsage {
            request_count: r.read_u32()?,
            input_tokens: r.read_u64()?,
            output_tokens: r.read_u64()?,
            cached_input_tokens: r.read_u64()?,
            cache_creation_input_tokens: r.read_u64()?,
            reasoning_tokens: r.read_u64()?,
            cost_micros: r.read_i64()?,
            cost_known: r.read_bool()?,
            usage_estimated: r.read_bool()?,
        }),
        _ => return Err(decode_err()),
    };
    Ok(RenderTurnPayload {
        steps,
        total_duration_ms,
        tool_count,
        has_signature,
        usage,
    })
}

fn read_row(r: &mut BinReader<'_>) -> BistreResult<RenderRow> {
    let key = r.read_string()?;
    let kind = row_kind_from_u8(r.read_u8()?);
    let node_id = r.read_opt_string()?;
    let parent_id = r.read_opt_string()?;
    let node_index = match r.read_u8()? {
        0 => None,
        1 => Some(r.read_u32()?),
        _ => return Err(decode_err()),
    };
    let covered_node_ids = read_strings(r)?;
    let role = row_role_from_u8(r.read_u8()?);
    let created_at_ms = r.read_i64()?;
    let title = r.read_opt_string()?;
    let body = r.read_string()?;
    let context_chips = read_chips(r)?;
    let attachments = read_attachments(r)?;
    let provider_meta_json = r.read_opt_string()?;
    let action_len = read_len(r)?;
    let mut actions = Vec::with_capacity(action_len.min(24));
    for _ in 0..action_len {
        actions.push(action_from_u8(r.read_u8()?));
    }
    let style = style_from_bits(r.read_u8()?);
    let flags = r.read_u8()?;
    let branch_pager = if (flags & (1 << 0)) != 0 {
        Some(RenderBranchPager {
            parent_key: r.read_string()?,
            index: r.read_u32()?,
            total: r.read_u32()?,
            sibling_ids: read_strings(r)?,
        })
    } else {
        None
    };
    let turn = if (flags & (1 << 1)) != 0 {
        Some(read_turn(r)?)
    } else {
        None
    };
    let ask_user = if (flags & (1 << 2)) != 0 {
        Some(RenderAskUserPayload {
            question: r.read_string()?,
            options: read_strings(r)?,
        })
    } else {
        None
    };
    let plan_approval = if (flags & (1 << 3)) != 0 {
        Some(RenderPlanApprovalPayload {
            title: r.read_opt_string()?,
            summary: r.read_string()?,
        })
    } else {
        None
    };
    let branch_fold = if (flags & (1 << 4)) != 0 {
        Some(RenderBranchFoldPayload {
            folded_branch_head: r.read_opt_string()?,
            folded_count: r.read_u32()?,
            summary: r.read_string()?,
        })
    } else {
        None
    };
    Ok(RenderRow {
        key,
        kind,
        node_id,
        parent_id,
        node_index,
        covered_node_ids,
        role,
        created_at_ms,
        title,
        body,
        badges: Vec::new(),
        context_chips,
        attachments,
        provider_meta_json,
        actions,
        style,
        branch_pager,
        turn,
        ask_user,
        plan_approval,
        branch_fold,
    })
}

/// Encodes a [`RenderProjection`] into compact little-endian binary bytes.
pub fn encode_render_projection(proj: &RenderProjection) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(256);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    w.write_u32(proj.schema_version);
    w.write_str(&proj.thread_id)?;
    write_len(&mut w, proj.rows.len())?;
    for row in &proj.rows {
        write_row(&mut w, row)?;
    }
    w.write_u32(proj.visible_node_count);
    w.write_u32(proj.nav_turn_count);
    write_strings(&mut w, &proj.committed_tool_call_ids)?;
    write_steps(&mut w, &proj.trailing_live_steps)?;
    w.write_u64(proj.trailing_duration_ms);
    w.write_bool(proj.trailing_has_signature);
    w.write_bool(proj.has_earlier);
    w.write_opt_str(proj.oldest_node_id.as_deref())?;
    Ok(out)
}

/// Decodes a [`RenderProjection`] from compact little-endian binary bytes.
pub fn decode_render_projection(bytes: &[u8]) -> BistreResult<RenderProjection> {
    let mut r = BinReader::new(bytes);
    if r.read_u8()? != BIN_WIRE_VERSION {
        return Err(decode_err());
    }
    let schema_version = r.read_u32()?;
    let thread_id = r.read_string()?;
    let row_len = read_len(&mut r)?;
    let mut rows = Vec::with_capacity(row_len.min(128));
    for _ in 0..row_len {
        rows.push(read_row(&mut r)?);
    }
    let visible_node_count = r.read_u32()?;
    let nav_turn_count = r.read_u32()?;
    let committed_tool_call_ids = read_strings(&mut r)?;
    let trailing_live_steps = read_steps(&mut r)?;
    let trailing_duration_ms = r.read_u64()?;
    let trailing_has_signature = r.read_bool()?;
    let has_earlier = r.read_bool()?;
    let oldest_node_id = r.read_opt_string()?;
    r.finish()?;
    Ok(RenderProjection {
        schema_version,
        thread_id,
        rows,
        visible_node_count,
        nav_turn_count,
        committed_tool_call_ids,
        trailing_live_steps,
        trailing_duration_ms,
        trailing_has_signature,
        has_earlier,
        oldest_node_id,
    })
}

/// Encodes an [`UnfoldBranchResponse`] into compact little-endian binary bytes.
pub fn encode_unfold_branch_response(resp: &UnfoldBranchResponse) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(256);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    w.write_str(&resp.thread_id)?;
    w.write_str(&resp.folded_branch_head)?;
    w.write_opt_str(resp.fold_node_id.as_deref())?;
    write_projected_nodes(&mut w, &resp.nodes)?;
    write_len(&mut w, resp.rows.len())?;
    for row in &resp.rows {
        write_row(&mut w, row)?;
    }
    Ok(out)
}

/// Decodes an [`UnfoldBranchResponse`] from compact little-endian binary bytes.
pub fn decode_unfold_branch_response(bytes: &[u8]) -> BistreResult<UnfoldBranchResponse> {
    let mut r = BinReader::new(bytes);
    if r.read_u8()? != BIN_WIRE_VERSION {
        return Err(decode_err());
    }
    let thread_id = r.read_string()?;
    let folded_branch_head = r.read_string()?;
    let fold_node_id = r.read_opt_string()?;
    let nodes = read_projected_nodes(&mut r)?
        .into_iter()
        .map(ProjectedNodeRecord::into_node_record)
        .collect();
    let row_len = read_len(&mut r)?;
    let mut rows = Vec::with_capacity(row_len.min(128));
    for _ in 0..row_len {
        rows.push(read_row(&mut r)?);
    }
    r.finish()?;
    Ok(UnfoldBranchResponse {
        thread_id,
        folded_branch_head,
        fold_node_id,
        nodes,
        rows,
    })
}
