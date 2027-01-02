//! Compact little-endian binary wire codec for [`RenderProjection`].
//! Eliminates UI-isolate JSON map decoding for transcript projections.

use crate::binary_ipc::{
    BinReader, BinWriter, ProjectedNodeRecord, WireErr, WireResult, frame_len_err,
    read_projected_nodes, write_projected_nodes,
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

/// Fast deterministic 64-bit non-cryptographic content hash (wyhash/rapidhash-style 128-bit
/// multiply-xor fold) used solely as a UI diff key for `RenderRow` equality.
fn row_content_hash(row_bytes: &[u8]) -> u64 {
    const K0: u64 = 0xa076_1d64_78bd_642f;
    const K1: u64 = 0xe703_7ed1_a0b4_28db;
    const K2: u64 = 0x8ebc_6af0_9c88_c6e3;

    #[inline]
    const fn mix(a: u64, b: u64) -> u64 {
        let [
            l0,
            l1,
            l2,
            l3,
            l4,
            l5,
            l6,
            l7,
            h0,
            h1,
            h2,
            h3,
            h4,
            h5,
            h6,
            h7,
        ] = (a as u128).wrapping_mul(b as u128).to_le_bytes();
        u64::from_le_bytes([l0, l1, l2, l3, l4, l5, l6, l7])
            ^ u64::from_le_bytes([h0, h1, h2, h3, h4, h5, h6, h7])
    }

    let len = row_bytes.len() as u64;
    let mut acc = K0 ^ mix(len ^ K1, K2);
    let (chunks, rem) = row_bytes.as_chunks::<8>();
    for &chunk in chunks {
        acc = mix(acc ^ u64::from_le_bytes(chunk), K1);
    }
    if !rem.is_empty() {
        let mut tail = [0_u8; 8];
        if let Some(dst) = tail.get_mut(..rem.len()) {
            dst.copy_from_slice(rem);
        }
        acc = mix(acc ^ u64::from_le_bytes(tail), K2);
    }
    let hash = mix(acc ^ len, K0);
    if hash == 0 { 1 } else { hash }
}

#[cold]
#[inline(never)]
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

fn write_row_extras(w: &mut BinWriter<'_>, row: &RenderRow) -> WireResult<()> {
    let flags = u8::from(row.branch_pager.is_some())
        | (u8::from(row.turn.is_some()) << 1)
        | (u8::from(row.ask_user.is_some()) << 2)
        | (u8::from(row.plan_approval.is_some()) << 3)
        | (u8::from(row.branch_fold.is_some()) << 4)
        | (u8::from(row.display_frame_bin.is_some()) << 5);
    w.write_u8(flags);
    if let Some(p) = &row.branch_pager {
        w.str(&p.parent_key)?;
        w.write_u32(p.index);
        w.write_u32(p.total);
        w.strings(&p.sibling_ids)?;
    }
    if let Some(t) = &row.turn {
        write_turn(w, t)?;
    }
    if let Some(a) = &row.ask_user {
        w.str(&a.question)?;
        w.strings(&a.options)?;
    }
    if let Some(p) = &row.plan_approval {
        w.opt_str(p.title.as_deref())?;
        w.str(&p.summary)?;
    }
    if let Some(f) = &row.branch_fold {
        w.opt_str(f.folded_branch_head.as_deref())?;
        w.write_u32(f.folded_count);
        w.str(&f.summary)?;
    }
    if let Some(bin) = &row.display_frame_bin {
        w.bytes(bin)?;
    }
    Ok(())
}

fn read_row_extras(r: &mut BinReader<'_>) -> WireResult<RowExtras> {
    let flags = r.u8()?;
    let branch_pager = if (flags & (1 << 0)) != 0 {
        Some(RenderBranchPager {
            parent_key: r.string()?,
            index: r.u32()?,
            total: r.u32()?,
            sibling_ids: r.strings()?,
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
            question: r.string()?,
            options: r.strings()?,
        })
    } else {
        None
    };
    let plan_approval = if (flags & (1 << 3)) != 0 {
        Some(RenderPlanApprovalPayload {
            title: r.opt_string()?,
            summary: r.string()?,
        })
    } else {
        None
    };
    let branch_fold = if (flags & (1 << 4)) != 0 {
        Some(RenderBranchFoldPayload {
            folded_branch_head: r.opt_string()?,
            folded_count: r.u32()?,
            summary: r.string()?,
        })
    } else {
        None
    };
    let display_frame_bin = if (flags & (1 << 5)) != 0 {
        Some(r.bytes()?.to_vec())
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

fn write_row(w: &mut BinWriter<'_>, row: &RenderRow) -> WireResult<()> {
    let start = w.as_mut_vec().len();
    w.str(&row.key)?;
    w.str(&row.slot_key)?;
    w.write_u8(row_kind_to_u8(row.kind));
    w.opt_str(row.node_id.as_deref())?;
    w.opt_str(row.parent_id.as_deref())?;
    w.write_opt_u32(row.node_index);
    w.strings(&row.covered_node_ids)?;
    w.write_u8(row_role_to_u8(row.role));
    w.write_i64(row.created_at_ms);
    w.opt_str(row.title.as_deref())?;
    w.str(&row.body)?;
    write_chips(w, &row.context_chips)?;
    write_attachments(w, &row.attachments)?;
    w.opt_str(row.provider_meta_json.as_deref())?;
    w.slice(&row.actions, |w, &a| {
        w.write_u8(action_to_u8(a));
        Ok(())
    })?;
    w.write_u8(style_to_bits(row.style));
    write_row_extras(w, row)?;
    let row_bytes = w.as_mut_vec().get(start..).ok_or(WireErr)?;
    let content_hash = row_content_hash(row_bytes);
    w.write_u64(content_hash);
    Ok(())
}

fn read_row(r: &mut BinReader<'_>) -> WireResult<RenderRow> {
    let key = r.string()?;
    let slot_key = r.string()?;
    let kind = row_kind_from_u8(r.u8()?);
    let node_id = r.opt_string()?;
    let parent_id = r.opt_string()?;
    let node_index = r.opt_u32()?;
    let covered_node_ids = r.strings()?;
    let role = row_role_from_u8(r.u8()?);
    let created_at_ms = r.i64()?;
    let title = r.opt_string()?;
    let body = r.string()?;
    let context_chips = read_chips(r)?;
    let attachments = read_attachments(r)?;
    let provider_meta_json = r.opt_string()?;
    let actions = r.vec_capped(24, |r| Ok(action_from_u8(r.u8()?)))?;
    let style = style_from_bits(r.u8()?);
    let extras = read_row_extras(r)?;
    let _content_hash = r.u64()?;
    Ok(RenderRow {
        key,
        slot_key,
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

pub(crate) fn write_render_projection_wire(
    w: &mut BinWriter<'_>,
    proj: &RenderProjection,
) -> WireResult<()> {
    w.write_u8(BIN_WIRE_VERSION);
    w.write_u32(proj.schema_version);
    w.str(&proj.thread_id)?;
    w.slice(&proj.rows, write_row)?;
    w.write_u32(proj.visible_node_count);
    w.write_u32(proj.nav_turn_count);
    w.strings(&proj.committed_tool_call_ids)?;
    write_steps(w, &proj.trailing_live_steps)?;
    w.write_u64(proj.trailing_duration_ms);
    w.write_bool(proj.trailing_has_signature);
    w.write_bool(proj.has_earlier);
    w.opt_str(proj.oldest_node_id.as_deref())
}

pub(crate) fn decode_render_projection_wire(bytes: &[u8]) -> WireResult<RenderProjection> {
    let mut r = BinReader::new(bytes);
    if r.u8()? != BIN_WIRE_VERSION {
        return Err(WireErr);
    }
    let schema_version = r.u32()?;
    let thread_id = r.string()?;
    let rows = r.vec_capped(128, read_row)?;
    let visible_node_count = r.u32()?;
    let nav_turn_count = r.u32()?;
    let committed_tool_call_ids = r.strings()?;
    let trailing_live_steps = read_steps(&mut r)?;
    let trailing_duration_ms = r.u64()?;
    let trailing_has_signature = r.bool()?;
    let has_earlier = r.bool()?;
    let oldest_node_id = r.opt_string()?;
    r.finish_ok()?;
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

/// Encodes a [`RenderProjection`] into compact little-endian binary bytes.
pub fn encode_render_projection(proj: &RenderProjection) -> BistreResult<Vec<u8>> {
    let cap = proj.rows.len().saturating_mul(256).saturating_add(256);
    let mut out = Vec::with_capacity(cap);
    let mut w = BinWriter::new(&mut out);
    write_render_projection_wire(&mut w, proj).map_err(|_| frame_len_err())?;
    Ok(out)
}

/// Decodes a [`RenderProjection`] from compact little-endian binary bytes.
pub fn decode_render_projection(bytes: &[u8]) -> BistreResult<RenderProjection> {
    decode_render_projection_wire(bytes).map_err(|_| decode_err())
}

fn write_unfold_branch_wire(w: &mut BinWriter<'_>, resp: &UnfoldBranchResponse) -> WireResult<()> {
    w.write_u8(BIN_WIRE_VERSION);
    w.str(&resp.thread_id)?;
    w.str(&resp.folded_branch_head)?;
    w.opt_str(resp.fold_node_id.as_deref())?;
    write_projected_nodes(w, &resp.nodes)?;
    w.slice(&resp.rows, write_row)
}

fn decode_unfold_branch_wire(bytes: &[u8]) -> WireResult<UnfoldBranchResponse> {
    let mut r = BinReader::new(bytes);
    if r.u8()? != BIN_WIRE_VERSION {
        return Err(WireErr);
    }
    let thread_id = r.string()?;
    let folded_branch_head = r.string()?;
    let fold_node_id = r.opt_string()?;
    let nodes = read_projected_nodes(&mut r)?
        .into_iter()
        .map(ProjectedNodeRecord::into_node_record)
        .collect();
    let rows = r.vec_capped(128, read_row)?;
    r.finish_ok()?;
    Ok(UnfoldBranchResponse {
        thread_id,
        folded_branch_head,
        fold_node_id,
        nodes,
        rows,
    })
}

/// Encodes an [`UnfoldBranchResponse`] into compact little-endian binary bytes.
pub fn encode_unfold_branch_response(resp: &UnfoldBranchResponse) -> BistreResult<Vec<u8>> {
    let cap = resp.rows.len().saturating_mul(256).saturating_add(256);
    let mut out = Vec::with_capacity(cap);
    let mut w = BinWriter::new(&mut out);
    write_unfold_branch_wire(&mut w, resp).map_err(|_| frame_len_err())?;
    Ok(out)
}

/// Decodes an [`UnfoldBranchResponse`] from compact little-endian binary bytes.
pub fn decode_unfold_branch_response(bytes: &[u8]) -> BistreResult<UnfoldBranchResponse> {
    decode_unfold_branch_wire(bytes).map_err(|_| decode_err())
}

#[cfg(test)]
pub(super) fn encode_row_content_hash(row: &RenderRow) -> BistreResult<u64> {
    let mut buf = Vec::with_capacity(128);
    let mut w = BinWriter::new(&mut buf);
    write_row(&mut w, row).map_err(|_| frame_len_err())?;
    let tail = buf
        .len()
        .checked_sub(8)
        .and_then(|start| buf.get(start..))
        .ok_or_else(decode_err)?;
    let raw: [u8; 8] = tail.try_into().map_err(|_| decode_err())?;
    Ok(u64::from_le_bytes(raw))
}
