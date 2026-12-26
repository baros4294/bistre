//! Compact little-endian binary wire codecs for [`BranchCompareRequest`] and
//! [`BranchCompareFrame`].

use crate::binary_ipc::{BinReader, BinWriter};
use crate::branch_compare::{
    BranchCompareFrame, BranchCompareRequest, BranchSiblingInput, BranchSiblingSummary,
};
use crate::{BistreError, BistreResult, DiagnosticKey};

const BIN_WIRE_VERSION: u8 = 1;

fn decode_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, "branch_compare_bin")
}

fn write_usize_u32(w: &mut BinWriter<'_>, v: usize) -> BistreResult<()> {
    let n = u32::try_from(v).map_err(|_| decode_err())?;
    w.write_u32(n);
    Ok(())
}

fn read_usize_u32(r: &mut BinReader<'_>) -> BistreResult<usize> {
    usize::try_from(r.read_u32()?).map_err(|_| decode_err())
}

fn write_opt_usize_u32(w: &mut BinWriter<'_>, opt: Option<usize>) -> BistreResult<()> {
    match opt {
        Some(v) => {
            let n = u32::try_from(v).map_err(|_| decode_err())?;
            w.write_opt_u32(Some(n));
        }
        None => w.write_opt_u32(None),
    }
    Ok(())
}

fn read_opt_usize_u32(r: &mut BinReader<'_>) -> BistreResult<Option<usize>> {
    match r.read_opt_u32()? {
        Some(n) => usize::try_from(n).map(Some).map_err(|_| decode_err()),
        None => Ok(None),
    }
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
    write_usize_u32(w, s.index)?;
    write_usize_u32(w, s.total)?;
    w.write_str(&s.role)?;
    w.write_str(&s.model_id)?;
    w.write_str(&s.preview)?;
    w.write_u32(s.descendant_count);
    w.write_u64(s.token_count);
    write_usize_u32(w, s.word_count)?;
    w.write_bool(s.is_active);
    w.write_bool(s.is_compared);
    Ok(())
}

fn read_sibling_summary(r: &mut BinReader<'_>) -> BistreResult<BranchSiblingSummary> {
    Ok(BranchSiblingSummary {
        id: r.read_string()?,
        index: read_usize_u32(r)?,
        total: read_usize_u32(r)?,
        role: r.read_string()?,
        model_id: r.read_string()?,
        preview: r.read_string()?,
        descendant_count: r.read_u32()?,
        token_count: r.read_u64()?,
        word_count: read_usize_u32(r)?,
        is_active: r.read_bool()?,
        is_compared: r.read_bool()?,
    })
}

/// Encodes a [`BranchCompareRequest`] into compact little-endian binary bytes.
pub fn encode_branch_compare_request(req: &BranchCompareRequest) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(256);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    w.write_str(&req.parent_key)?;
    write_usize_u32(&mut w, req.active_index)?;
    write_opt_usize_u32(&mut w, req.compare_index)?;
    write_usize_u32(&mut w, req.siblings.len())?;
    for sibling in &req.siblings {
        write_sibling_input(&mut w, sibling)?;
    }
    Ok(out)
}

/// Decodes a [`BranchCompareRequest`] from compact little-endian binary bytes.
pub fn decode_branch_compare_request(bytes: &[u8]) -> BistreResult<BranchCompareRequest> {
    let mut r = BinReader::new(bytes);
    if r.read_u8()? != BIN_WIRE_VERSION {
        return Err(decode_err());
    }
    let parent_key = r.read_string()?;
    let active_index = read_usize_u32(&mut r)?;
    let compare_index = read_opt_usize_u32(&mut r)?;
    let count = r.read_count()?;
    let mut siblings = Vec::with_capacity(count.min(64));
    for _ in 0..count {
        siblings.push(read_sibling_input(&mut r)?);
    }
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
    write_usize_u32(&mut w, frame.active_index)?;
    write_usize_u32(&mut w, frame.compare_index)?;
    write_usize_u32(&mut w, frame.siblings.len())?;
    for sibling in &frame.siblings {
        write_sibling_summary(&mut w, sibling)?;
    }
    write_usize_u32(&mut w, frame.added_lines)?;
    write_usize_u32(&mut w, frame.removed_lines)?;
    write_usize_u32(&mut w, frame.unchanged_lines)?;
    w.write_i64(frame.word_delta);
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
    let active_index = read_usize_u32(&mut r)?;
    let compare_index = read_usize_u32(&mut r)?;
    let count = r.read_count()?;
    let mut siblings = Vec::with_capacity(count.min(64));
    for _ in 0..count {
        siblings.push(read_sibling_summary(&mut r)?);
    }
    let added_lines = read_usize_u32(&mut r)?;
    let removed_lines = read_usize_u32(&mut r)?;
    let unchanged_lines = read_usize_u32(&mut r)?;
    let word_delta = r.read_i64()?;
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
    })
}
