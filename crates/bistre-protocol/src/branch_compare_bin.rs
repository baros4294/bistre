//! Compact little-endian binary wire codecs for [`BranchCompareRequest`] and
//! [`BranchCompareFrame`].

use crate::binary_ipc::{BinReader, BinWriter, WireErr, WireResult, frame_len_err};
use crate::branch_compare::{
    BranchCompareFrame, BranchCompareRequest, BranchDiffRow, BranchDiffRowKind, BranchSiblingInput,
    BranchSiblingSummary, MAX_BRANCH_COMPARE_DIFF_ROWS, MAX_BRANCH_COMPARE_SIBLINGS,
};
use crate::{BistreError, BistreResult, DiagnosticKey};

const BIN_WIRE_VERSION: u8 = 2;

#[cold]
#[inline(never)]
fn decode_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, "branch_compare_bin")
}

fn write_sibling_input(w: &mut BinWriter<'_>, s: &BranchSiblingInput) -> WireResult<()> {
    w.str(&s.id)?;
    w.str(&s.role)?;
    w.str(&s.model_id)?;
    w.str(&s.content)?;
    w.write_i64(s.created_at_ms);
    w.write_u32(s.descendant_count);
    w.write_u64(s.input_tokens);
    w.write_u64(s.output_tokens);
    Ok(())
}

fn read_sibling_input(r: &mut BinReader<'_>) -> WireResult<BranchSiblingInput> {
    Ok(BranchSiblingInput {
        id: r.string()?,
        role: r.string()?,
        model_id: r.string()?,
        content: r.string()?,
        created_at_ms: r.i64()?,
        descendant_count: r.u32()?,
        input_tokens: r.u64()?,
        output_tokens: r.u64()?,
    })
}

fn write_sibling_summary(w: &mut BinWriter<'_>, s: &BranchSiblingSummary) -> WireResult<()> {
    w.str(&s.id)?;
    w.len(s.index)?;
    w.len(s.total)?;
    w.str(&s.role)?;
    w.str(&s.model_id)?;
    w.str(&s.preview)?;
    w.write_i64(s.created_at_ms);
    w.write_u32(s.descendant_count);
    w.write_u64(s.token_count);
    w.len(s.word_count)?;
    w.write_bool(s.is_active);
    w.write_bool(s.is_compared);
    Ok(())
}

fn read_sibling_summary(r: &mut BinReader<'_>) -> WireResult<BranchSiblingSummary> {
    Ok(BranchSiblingSummary {
        id: r.string()?,
        index: r.usize_u32()?,
        total: r.usize_u32()?,
        role: r.string()?,
        model_id: r.string()?,
        preview: r.string()?,
        created_at_ms: r.i64()?,
        descendant_count: r.u32()?,
        token_count: r.u64()?,
        word_count: r.usize_u32()?,
        is_active: r.bool()?,
        is_compared: r.bool()?,
    })
}

fn write_diff_row(w: &mut BinWriter<'_>, row: &BranchDiffRow) -> WireResult<()> {
    let tag = match row.kind {
        BranchDiffRowKind::Unchanged => 0u8,
        BranchDiffRowKind::Added => 1u8,
        BranchDiffRowKind::Removed => 2u8,
    };
    w.write_u8(tag);
    w.str(&row.text)
}

fn read_diff_row(r: &mut BinReader<'_>) -> WireResult<BranchDiffRow> {
    let kind = match r.u8()? {
        0 => BranchDiffRowKind::Unchanged,
        1 => BranchDiffRowKind::Added,
        2 => BranchDiffRowKind::Removed,
        _ => return Err(WireErr),
    };
    Ok(BranchDiffRow {
        kind,
        text: r.string()?,
    })
}

fn write_branch_compare_request_wire(
    w: &mut BinWriter<'_>,
    req: &BranchCompareRequest,
) -> WireResult<()> {
    w.write_u8(BIN_WIRE_VERSION);
    w.str(&req.parent_key)?;
    w.len(req.active_index)?;
    w.opt_usize_u32(req.compare_index)?;
    w.slice(&req.siblings, write_sibling_input)
}

/// Encodes a [`BranchCompareRequest`] into compact little-endian binary bytes.
pub fn encode_branch_compare_request(req: &BranchCompareRequest) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(256);
    let mut w = BinWriter::new(&mut out);
    write_branch_compare_request_wire(&mut w, req).map_err(|_| frame_len_err())?;
    Ok(out)
}

fn decode_branch_compare_request_wire(bytes: &[u8]) -> WireResult<BranchCompareRequest> {
    let mut r = BinReader::new(bytes);
    if r.u8()? != BIN_WIRE_VERSION {
        return Err(WireErr);
    }
    let parent_key = r.string()?;
    let active_index = r.usize_u32()?;
    let compare_index = r.opt_usize_u32()?;
    let siblings = r.vec_capped(MAX_BRANCH_COMPARE_SIBLINGS, read_sibling_input)?;
    r.finish_ok()?;
    Ok(BranchCompareRequest {
        parent_key,
        active_index,
        compare_index,
        siblings,
    })
}

/// Decodes a [`BranchCompareRequest`] from compact little-endian binary bytes.
pub fn decode_branch_compare_request(bytes: &[u8]) -> BistreResult<BranchCompareRequest> {
    decode_branch_compare_request_wire(bytes).map_err(|_| decode_err())
}

fn write_branch_compare_frame_wire(
    w: &mut BinWriter<'_>,
    frame: &BranchCompareFrame,
) -> WireResult<()> {
    w.write_u8(BIN_WIRE_VERSION);
    w.write_u32(frame.schema_version);
    w.str(&frame.parent_key)?;
    w.len(frame.active_index)?;
    w.len(frame.compare_index)?;
    w.slice(&frame.siblings, write_sibling_summary)?;
    w.len(frame.added_lines)?;
    w.len(frame.removed_lines)?;
    w.len(frame.unchanged_lines)?;
    w.write_i64(frame.word_delta);
    w.slice(&frame.diff_rows, write_diff_row)
}

/// Encodes a [`BranchCompareFrame`] into compact little-endian binary bytes.
pub fn encode_branch_compare_frame(frame: &BranchCompareFrame) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(256);
    let mut w = BinWriter::new(&mut out);
    write_branch_compare_frame_wire(&mut w, frame).map_err(|_| frame_len_err())?;
    Ok(out)
}

fn decode_branch_compare_frame_wire(bytes: &[u8]) -> WireResult<BranchCompareFrame> {
    let mut r = BinReader::new(bytes);
    if r.u8()? != BIN_WIRE_VERSION {
        return Err(WireErr);
    }
    let schema_version = r.u32()?;
    let parent_key = r.string()?;
    let active_index = r.usize_u32()?;
    let compare_index = r.usize_u32()?;
    let siblings = r.vec_capped(MAX_BRANCH_COMPARE_SIBLINGS, read_sibling_summary)?;
    let added_lines = r.usize_u32()?;
    let removed_lines = r.usize_u32()?;
    let unchanged_lines = r.usize_u32()?;
    let word_delta = r.i64()?;
    let diff_rows = r.vec_capped(MAX_BRANCH_COMPARE_DIFF_ROWS, read_diff_row)?;
    r.finish_ok()?;
    Ok(BranchCompareFrame {
        schema_version,
        parent_key,
        active_index,
        compare_index,
        siblings,
        added_lines,
        removed_lines,
        unchanged_lines,
        word_delta,
        diff_rows,
    })
}

/// Decodes a [`BranchCompareFrame`] from compact little-endian binary bytes.
pub fn decode_branch_compare_frame(bytes: &[u8]) -> BistreResult<BranchCompareFrame> {
    decode_branch_compare_frame_wire(bytes).map_err(|_| decode_err())
}
