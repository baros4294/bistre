//! Compact little-endian binary wire codecs for [`BranchCompareRequest`] and
//! [`BranchCompareFrame`].

use crate::binary_ipc::{BinReader, BinWriter};
use crate::branch_compare::{
    BranchCompareFrame, BranchCompareRequest, BranchDiffRow, BranchDiffRowKind, BranchSiblingInput,
    BranchSiblingSummary, MAX_BRANCH_COMPARE_DIFF_ROWS, MAX_BRANCH_COMPARE_SIBLINGS,
};
use crate::{BistreError, BistreResult, DiagnosticKey};

const BIN_WIRE_VERSION: u8 = 2;

fn decode_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, "branch_compare_bin")
}

fn write_sibling_input(w: &mut BinWriter<'_>, s: &BranchSiblingInput) -> BistreResult<()> {
    w.write_str(&s.id)?;
    w.write_str(&s.role)?;
    w.write_str(&s.model_id)?;
    w.write_str(&s.content)?;
    w.write_i64(s.created_at_ms);
    w.write_u32(s.descendant_count);
    w.write_u64(s.input_tokens);
    w.write_u64(s.output_tokens);
    Ok(())
}

fn read_sibling_input(r: &mut BinReader<'_>) -> BistreResult<BranchSiblingInput> {
    Ok(BranchSiblingInput {
        id: r.read_string()?,
        role: r.read_string()?,
        model_id: r.read_string()?,
        content: r.read_string()?,
        created_at_ms: r.read_i64()?,
        descendant_count: r.read_u32()?,
        input_tokens: r.read_u64()?,
        output_tokens: r.read_u64()?,
    })
}

fn write_sibling_summary(w: &mut BinWriter<'_>, s: &BranchSiblingSummary) -> BistreResult<()> {
    w.write_str(&s.id)?;
    w.write_usize_u32(s.index)?;
    w.write_usize_u32(s.total)?;
    w.write_str(&s.role)?;
    w.write_str(&s.model_id)?;
    w.write_str(&s.preview)?;
    w.write_i64(s.created_at_ms);
    w.write_u32(s.descendant_count);
    w.write_u64(s.token_count);
    w.write_usize_u32(s.word_count)?;
    w.write_bool(s.is_active);
    w.write_bool(s.is_compared);
    Ok(())
}

fn read_sibling_summary(r: &mut BinReader<'_>) -> BistreResult<BranchSiblingSummary> {
    Ok(BranchSiblingSummary {
        id: r.read_string()?,
        index: r.read_usize_u32()?,
        total: r.read_usize_u32()?,
        role: r.read_string()?,
        model_id: r.read_string()?,
        preview: r.read_string()?,
        created_at_ms: r.read_i64()?,
        descendant_count: r.read_u32()?,
        token_count: r.read_u64()?,
        word_count: r.read_usize_u32()?,
        is_active: r.read_bool()?,
        is_compared: r.read_bool()?,
    })
}

fn write_diff_row(w: &mut BinWriter<'_>, row: &BranchDiffRow) -> BistreResult<()> {
    let tag = match row.kind {
        BranchDiffRowKind::Unchanged => 0u8,
        BranchDiffRowKind::Added => 1u8,
        BranchDiffRowKind::Removed => 2u8,
    };
    w.write_u8(tag);
    w.write_str(&row.text)?;
    Ok(())
}

fn read_diff_row(r: &mut BinReader<'_>) -> BistreResult<BranchDiffRow> {
    let kind = match r.read_u8()? {
        0 => BranchDiffRowKind::Unchanged,
        1 => BranchDiffRowKind::Added,
        2 => BranchDiffRowKind::Removed,
        _ => return Err(decode_err()),
    };
    Ok(BranchDiffRow {
        kind,
        text: r.read_string()?,
    })
}

/// Encodes a [`BranchCompareRequest`] into compact little-endian binary bytes.
pub fn encode_branch_compare_request(req: &BranchCompareRequest) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(256);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    w.write_str(&req.parent_key)?;
    w.write_usize_u32(req.active_index)?;
    w.write_opt_usize_u32(req.compare_index)?;
    w.write_slice(&req.siblings, write_sibling_input)?;
    Ok(out)
}

/// Decodes a [`BranchCompareRequest`] from compact little-endian binary bytes.
pub fn decode_branch_compare_request(bytes: &[u8]) -> BistreResult<BranchCompareRequest> {
    let mut r = BinReader::new(bytes);
    if r.read_u8()? != BIN_WIRE_VERSION {
        return Err(decode_err());
    }
    let parent_key = r.read_string()?;
    let active_index = r.read_usize_u32()?;
    let compare_index = r.read_opt_usize_u32()?;
    let siblings = r.read_vec_capped(MAX_BRANCH_COMPARE_SIBLINGS, read_sibling_input)?;
    r.finish()?;
    Ok(BranchCompareRequest {
        parent_key,
        active_index,
        compare_index,
        siblings,
    })
}

/// Encodes a [`BranchCompareFrame`] into compact little-endian binary bytes.
pub fn encode_branch_compare_frame(frame: &BranchCompareFrame) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(256);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    w.write_u32(frame.schema_version);
    w.write_str(&frame.parent_key)?;
    w.write_usize_u32(frame.active_index)?;
    w.write_usize_u32(frame.compare_index)?;
    w.write_slice(&frame.siblings, write_sibling_summary)?;
    w.write_usize_u32(frame.added_lines)?;
    w.write_usize_u32(frame.removed_lines)?;
    w.write_usize_u32(frame.unchanged_lines)?;
    w.write_i64(frame.word_delta);
    w.write_slice(&frame.diff_rows, write_diff_row)?;
    Ok(out)
}

/// Decodes a [`BranchCompareFrame`] from compact little-endian binary bytes.
pub fn decode_branch_compare_frame(bytes: &[u8]) -> BistreResult<BranchCompareFrame> {
    let mut r = BinReader::new(bytes);
    if r.read_u8()? != BIN_WIRE_VERSION {
        return Err(decode_err());
    }
    let schema_version = r.read_u32()?;
    let parent_key = r.read_string()?;
    let active_index = r.read_usize_u32()?;
    let compare_index = r.read_usize_u32()?;
    let siblings = r.read_vec_capped(MAX_BRANCH_COMPARE_SIBLINGS, read_sibling_summary)?;
    let added_lines = r.read_usize_u32()?;
    let removed_lines = r.read_usize_u32()?;
    let unchanged_lines = r.read_usize_u32()?;
    let word_delta = r.read_i64()?;
    let diff_rows = r.read_vec_capped(MAX_BRANCH_COMPARE_DIFF_ROWS, read_diff_row)?;
    r.finish()?;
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
