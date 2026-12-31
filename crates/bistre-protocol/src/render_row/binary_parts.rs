//! Enum tag converters, style bit-packing, and nested attachment/chip/step/turn
//! binary wire codecs for [`super::RenderProjection`].

use crate::binary_ipc::{BinReader, BinWriter, WireResult};
use crate::{ContextAttachmentChip, ContextMentionKind, StoredAttachment};

use super::{
    RenderRowAction, RenderRowKind, RenderRowRole, RenderRowStyle, RenderStepKind,
    RenderTimelineStep, RenderTurnPayload, RenderTurnUsage,
};

pub(super) const fn row_kind_to_u8(k: RenderRowKind) -> u8 {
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

pub(super) const fn row_kind_from_u8(v: u8) -> RenderRowKind {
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

pub(super) const fn row_role_to_u8(r: RenderRowRole) -> u8 {
    match r {
        RenderRowRole::User => 0,
        RenderRowRole::Assistant => 1,
        RenderRowRole::Tool => 2,
        RenderRowRole::System => 3,
        RenderRowRole::BranchFold => 4,
        RenderRowRole::Unknown => 5,
    }
}

pub(super) const fn row_role_from_u8(v: u8) -> RenderRowRole {
    match v {
        0 => RenderRowRole::User,
        1 => RenderRowRole::Assistant,
        2 => RenderRowRole::Tool,
        3 => RenderRowRole::System,
        4 => RenderRowRole::BranchFold,
        _ => RenderRowRole::Unknown,
    }
}

pub(super) const fn action_to_u8(a: RenderRowAction) -> u8 {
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

pub(super) const fn action_from_u8(v: u8) -> RenderRowAction {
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

pub(super) fn style_to_bits(s: RenderRowStyle) -> u8 {
    u8::from(s.is_excluded)
        | (u8::from(s.is_pinned_context_start) << 1)
        | (u8::from(s.is_pinned_reply) << 2)
        | (u8::from(s.is_incomplete) << 3)
        | (u8::from(s.is_truncated) << 4)
        | (u8::from(s.show_bottom_divider) << 5)
        | (u8::from(s.can_act) << 6)
}

pub(super) const fn style_from_bits(bits: u8) -> RenderRowStyle {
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

pub(super) fn write_attachments(
    w: &mut BinWriter<'_>,
    items: &[StoredAttachment],
) -> WireResult<()> {
    w.slice(items, |w, a| {
        w.str(&a.id)?;
        w.str(&a.name)?;
        w.str(&a.mime_type)?;
        w.str(&a.blob_rel_path)?;
        w.write_u64(a.size_bytes);
        w.str(&a.blake3_hex)
    })
}

pub(super) fn read_attachments(r: &mut BinReader<'_>) -> WireResult<Vec<StoredAttachment>> {
    r.vec_capped(32, |r| {
        Ok(StoredAttachment {
            id: r.string()?,
            name: r.string()?,
            mime_type: r.string()?,
            blob_rel_path: r.string()?,
            size_bytes: r.u64()?,
            blake3_hex: r.string()?,
        })
    })
}

pub(super) fn write_chips(
    w: &mut BinWriter<'_>,
    items: &[ContextAttachmentChip],
) -> WireResult<()> {
    w.slice(items, |w, c| {
        w.write_u8(mention_kind_to_u8(c.kind));
        w.str(&c.target)?;
        w.str(&c.label)?;
        w.write_bool(c.truncated);
        Ok(())
    })
}

pub(super) fn read_chips(r: &mut BinReader<'_>) -> WireResult<Vec<ContextAttachmentChip>> {
    r.vec_capped(32, |r| {
        Ok(ContextAttachmentChip {
            kind: mention_kind_from_u8(r.u8()?),
            target: r.string()?,
            label: r.string()?,
            truncated: r.bool()?,
        })
    })
}

pub(super) fn write_steps(w: &mut BinWriter<'_>, steps: &[RenderTimelineStep]) -> WireResult<()> {
    w.slice(steps, |w, s| {
        w.str(&s.id)?;
        w.write_u8(step_kind_to_u8(s.kind));
        w.write_u32(s.index);
        w.str(&s.tool_name)?;
        w.str(&s.summary)?;
        w.str(&s.status)?;
        w.str(&s.text)?;
        w.str(&s.arguments_json)?;
        w.str(&s.risk_tier)?;
        w.opt_str(s.diff_text.as_deref())?;
        w.opt_str(s.checkpoint_id.as_deref())?;
        w.write_u64(s.duration_ms);
        w.write_bool(s.has_signature);
        write_attachments(w, &s.attachments)
    })
}

pub(super) fn read_steps(r: &mut BinReader<'_>) -> WireResult<Vec<RenderTimelineStep>> {
    r.vec_capped(32, |r| {
        Ok(RenderTimelineStep {
            id: r.string()?,
            kind: step_kind_from_u8(r.u8()?),
            index: r.u32()?,
            tool_name: r.string()?,
            summary: r.string()?,
            status: r.string()?,
            text: r.string()?,
            arguments_json: r.string()?,
            risk_tier: r.string()?,
            diff_text: r.opt_string()?,
            checkpoint_id: r.opt_string()?,
            duration_ms: r.u64()?,
            has_signature: r.bool()?,
            attachments: read_attachments(r)?,
        })
    })
}

pub(super) fn write_turn(w: &mut BinWriter<'_>, t: &RenderTurnPayload) -> WireResult<()> {
    write_steps(w, &t.steps)?;
    w.write_u64(t.total_duration_ms);
    w.write_u32(t.tool_count);
    w.write_bool(t.has_signature);
    w.opt(t.usage.as_ref(), |w, u| {
        w.write_u32(u.request_count);
        w.write_u64(u.input_tokens);
        w.write_u64(u.output_tokens);
        w.write_u64(u.cached_input_tokens);
        w.write_u64(u.cache_creation_input_tokens);
        w.write_u64(u.reasoning_tokens);
        w.write_i64(u.cost_micros);
        w.write_bool(u.cost_known);
        w.write_bool(u.usage_estimated);
        w.write_u64(u.total_elapsed_ms);
        w.write_u64(u.total_decode_ms);
        w.write_u64(u.total_decode_tokens);
        w.write_bool(u.total_decode_tokens_net);
        w.write_u64(u.total_output_chunks);
        w.write_u64(u.first_token_ms);
        w.write_u64(u.first_visible_ms);
        Ok(())
    })
}

pub(super) fn read_turn(r: &mut BinReader<'_>) -> WireResult<RenderTurnPayload> {
    let steps = read_steps(r)?;
    let total_duration_ms = r.u64()?;
    let tool_count = r.u32()?;
    let has_signature = r.bool()?;
    let usage = r.opt(|r| {
        Ok(RenderTurnUsage {
            request_count: r.u32()?,
            input_tokens: r.u64()?,
            output_tokens: r.u64()?,
            cached_input_tokens: r.u64()?,
            cache_creation_input_tokens: r.u64()?,
            reasoning_tokens: r.u64()?,
            cost_micros: r.i64()?,
            cost_known: r.bool()?,
            usage_estimated: r.bool()?,
            total_elapsed_ms: r.u64()?,
            total_decode_ms: r.u64()?,
            total_decode_tokens: r.u64()?,
            total_decode_tokens_net: r.bool()?,
            total_output_chunks: r.u64()?,
            first_token_ms: r.u64()?,
            first_visible_ms: r.u64()?,
        })
    })?;
    Ok(RenderTurnPayload {
        steps,
        total_duration_ms,
        tool_count,
        has_signature,
        usage,
    })
}
