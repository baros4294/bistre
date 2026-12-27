//! Compact little-endian binary wire codec for [`RenderProjection`].
//! Eliminates UI-isolate JSON map decoding for transcript projections.

use crate::binary_ipc::{
    BinReader, BinWriter, ProjectedNodeRecord, read_projected_nodes, write_projected_nodes,
};
use crate::{BistreError, BistreResult, DiagnosticKey};

use super::binary_parts::{
    action_from_u8, action_to_u8, read_attachments, read_chips, read_steps, read_turn,
    row_kind_from_u8, row_kind_to_u8, row_role_from_u8, row_role_to_u8, style_from_bits,
    style_to_bits, write_attachments, write_chips, write_steps, write_turn,
};
use super::{
    RenderAskUserPayload, RenderBranchFoldPayload, RenderBranchPager, RenderPlanApprovalPayload,
    RenderProjection, RenderRow, RenderTurnPayload, UnfoldBranchResponse,
};

const BIN_WIRE_VERSION: u8 = 1;

fn decode_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, "render_projection_bin")
}

struct RowExtras {
    branch_pager: Option<RenderBranchPager>,
    turn: Option<RenderTurnPayload>,
    ask_user: Option<RenderAskUserPayload>,
    plan_approval: Option<RenderPlanApprovalPayload>,
    branch_fold: Option<RenderBranchFoldPayload>,
    display_frame_bin: Option<Vec<u8>>,
}

fn write_row_extras(w: &mut BinWriter<'_>, row: &RenderRow) -> BistreResult<()> {
    let flags = u8::from(row.branch_pager.is_some())
        | (u8::from(row.turn.is_some()) << 1)
        | (u8::from(row.ask_user.is_some()) << 2)
        | (u8::from(row.plan_approval.is_some()) << 3)
        | (u8::from(row.branch_fold.is_some()) << 4)
        | (u8::from(row.display_frame_bin.is_some()) << 5);
    w.write_u8(flags);
    if let Some(p) = &row.branch_pager {
        w.write_str(&p.parent_key)?;
        w.write_u32(p.index);
        w.write_u32(p.total);
        w.write_strings(&p.sibling_ids)?;
    }
    if let Some(t) = &row.turn {
        write_turn(w, t)?;
    }
    if let Some(a) = &row.ask_user {
        w.write_str(&a.question)?;
        w.write_strings(&a.options)?;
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
    if let Some(bin) = &row.display_frame_bin {
        w.write_bytes(bin)?;
    }
    Ok(())
}

fn read_row_extras(r: &mut BinReader<'_>) -> BistreResult<RowExtras> {
    let flags = r.read_u8()?;
    let branch_pager = if (flags & (1 << 0)) != 0 {
        Some(RenderBranchPager {
            parent_key: r.read_string()?,
            index: r.read_u32()?,
            total: r.read_u32()?,
            sibling_ids: r.read_strings()?,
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
            options: r.read_strings()?,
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
    let display_frame_bin = if (flags & (1 << 5)) != 0 {
        Some(r.read_bytes()?.to_vec())
    } else {
        None
    };
    Ok(RowExtras {
        branch_pager,
        turn,
        ask_user,
        plan_approval,
        branch_fold,
        display_frame_bin,
    })
}

fn write_row(w: &mut BinWriter<'_>, row: &RenderRow) -> BistreResult<()> {
    w.write_str(&row.key)?;
    w.write_u8(row_kind_to_u8(row.kind));
    w.write_opt_str(row.node_id.as_deref())?;
    w.write_opt_str(row.parent_id.as_deref())?;
    w.write_opt_u32(row.node_index);
    w.write_strings(&row.covered_node_ids)?;
    w.write_u8(row_role_to_u8(row.role));
    w.write_i64(row.created_at_ms);
    w.write_opt_str(row.title.as_deref())?;
    w.write_str(&row.body)?;
    write_chips(w, &row.context_chips)?;
    write_attachments(w, &row.attachments)?;
    w.write_opt_str(row.provider_meta_json.as_deref())?;
    w.write_slice(&row.actions, |w, &a| {
        w.write_u8(action_to_u8(a));
        Ok(())
    })?;
    w.write_u8(style_to_bits(row.style));
    write_row_extras(w, row)
}

fn read_row(r: &mut BinReader<'_>) -> BistreResult<RenderRow> {
    let key = r.read_string()?;
    let kind = row_kind_from_u8(r.read_u8()?);
    let node_id = r.read_opt_string()?;
    let parent_id = r.read_opt_string()?;
    let node_index = r.read_opt_u32()?;
    let covered_node_ids = r.read_strings()?;
    let role = row_role_from_u8(r.read_u8()?);
    let created_at_ms = r.read_i64()?;
    let title = r.read_opt_string()?;
    let body = r.read_string()?;
    let context_chips = read_chips(r)?;
    let attachments = read_attachments(r)?;
    let provider_meta_json = r.read_opt_string()?;
    let actions = r.read_vec_capped(24, |r| Ok(action_from_u8(r.read_u8()?)))?;
    let style = style_from_bits(r.read_u8()?);
    let extras = read_row_extras(r)?;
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
        branch_pager: extras.branch_pager,
        turn: extras.turn,
        ask_user: extras.ask_user,
        plan_approval: extras.plan_approval,
        branch_fold: extras.branch_fold,
        display_frame_bin: extras.display_frame_bin,
    })
}

/// Encodes a [`RenderProjection`] into compact little-endian binary bytes.
pub fn encode_render_projection(proj: &RenderProjection) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(256);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    w.write_u32(proj.schema_version);
    w.write_str(&proj.thread_id)?;
    w.write_slice(&proj.rows, write_row)?;
    w.write_u32(proj.visible_node_count);
    w.write_u32(proj.nav_turn_count);
    w.write_strings(&proj.committed_tool_call_ids)?;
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
    let rows = r.read_vec_capped(128, read_row)?;
    let visible_node_count = r.read_u32()?;
    let nav_turn_count = r.read_u32()?;
    let committed_tool_call_ids = r.read_strings()?;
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
    w.write_slice(&resp.rows, write_row)?;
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
    let rows = r.read_vec_capped(128, read_row)?;
    r.finish()?;
    Ok(UnfoldBranchResponse {
        thread_id,
        folded_branch_head,
        fold_node_id,
        nodes,
        rows,
    })
}
