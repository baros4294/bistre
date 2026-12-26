//! Compact binary codecs for hot history and thread-read DTOs (`NodeRecord`, `ThreadSummary`,
//! `TreeOutlineNode`), eliminating JSON escaping and DOM parsing on local IPC reads.

use crate::{BistreResult, NodeRecord, NodeRole, ThreadMode, ThreadSummary, TreeOutlineNode};

use super::{BinReader, BinWriter, decode_err};

pub(crate) const fn encode_node_role(role: NodeRole) -> u8 {
    match role {
        NodeRole::System => 0,
        NodeRole::User => 1,
        NodeRole::Assistant => 2,
        NodeRole::Tool => 3,
        NodeRole::Unknown => 4,
    }
}

pub(crate) const fn decode_node_role(raw: u8) -> NodeRole {
    match raw {
        0 => NodeRole::System,
        1 => NodeRole::User,
        2 => NodeRole::Assistant,
        3 => NodeRole::Tool,
        _ => NodeRole::Unknown,
    }
}

const fn encode_thread_mode(mode: ThreadMode) -> u8 {
    match mode {
        ThreadMode::Act => 0,
        ThreadMode::Plan => 1,
    }
}

const fn decode_thread_mode(raw: u8) -> ThreadMode {
    match raw {
        1 => ThreadMode::Plan,
        _ => ThreadMode::Act,
    }
}

pub(crate) fn write_node_record(w: &mut BinWriter<'_>, node: &NodeRecord) -> BistreResult<()> {
    w.write_str(&node.id)?;
    w.write_str(&node.thread_id)?;
    w.write_opt_str(node.parent_id.as_deref())?;
    w.write_u8(encode_node_role(node.role));
    w.write_str(&node.content)?;
    w.write_opt_str(node.provider_meta_json.as_deref())?;
    w.write_i64(node.created_at_ms);
    Ok(())
}

pub(crate) fn read_node_record(r: &mut BinReader<'_>) -> BistreResult<NodeRecord> {
    let id = r.read_string()?;
    let thread_id = r.read_string()?;
    let parent_id = r.read_opt_string()?;
    let role = decode_node_role(r.read_u8()?);
    let content = r.read_string()?;
    let provider_meta_json = r.read_opt_string()?;
    let created_at_ms = r.read_i64()?;
    Ok(NodeRecord {
        id,
        thread_id,
        parent_id,
        role,
        content,
        provider_meta_json,
        created_at_ms,
    })
}

pub(crate) fn write_node_records(w: &mut BinWriter<'_>, nodes: &[NodeRecord]) -> BistreResult<()> {
    let count = u32::try_from(nodes.len()).map_err(|_| decode_err())?;
    w.write_u32(count);
    for node in nodes {
        write_node_record(w, node)?;
    }
    Ok(())
}

pub(crate) fn read_node_records(r: &mut BinReader<'_>) -> BistreResult<Vec<NodeRecord>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(4096));
    for _ in 0..count {
        out.push(read_node_record(r)?);
    }
    Ok(out)
}

pub(crate) fn write_thread_summaries(
    w: &mut BinWriter<'_>,
    threads: &[ThreadSummary],
) -> BistreResult<()> {
    let count = u32::try_from(threads.len()).map_err(|_| decode_err())?;
    w.write_u32(count);
    for t in threads {
        w.write_str(&t.id)?;
        w.write_str(&t.workspace_id)?;
        w.write_str(&t.title)?;
        w.write_u8(encode_thread_mode(t.mode));
        w.write_str(&t.topic)?;
        w.write_str(&t.assistant_id)?;
        w.write_bool(t.is_pinned);
        w.write_opt_str(t.active_head_node_id.as_deref())?;
        w.write_opt_str(t.provider_id_override.as_deref())?;
        w.write_opt_str(t.model_id_override.as_deref())?;
        w.write_opt_str(t.system_prompt_override.as_deref())?;
        w.write_opt_u32(t.temperature_milli);
        w.write_opt_u32(t.max_output_tokens);
        w.write_opt_u32(t.top_p_milli);
        w.write_i64(t.created_at_ms);
        w.write_i64(t.updated_at_ms);
    }
    Ok(())
}

pub(crate) fn read_thread_summaries(r: &mut BinReader<'_>) -> BistreResult<Vec<ThreadSummary>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(4096));
    for _ in 0..count {
        let id = r.read_string()?;
        let workspace_id = r.read_string()?;
        let title = r.read_string()?;
        let mode = decode_thread_mode(r.read_u8()?);
        let topic = r.read_string()?;
        let assistant_id = r.read_string()?;
        let is_pinned = r.read_bool()?;
        let active_head_node_id = r.read_opt_string()?;
        let provider_id_override = r.read_opt_string()?;
        let model_id_override = r.read_opt_string()?;
        let system_prompt_override = r.read_opt_string()?;
        let temperature_milli = r.read_opt_u32()?;
        let max_output_tokens = r.read_opt_u32()?;
        let top_p_milli = r.read_opt_u32()?;
        let created_at_ms = r.read_i64()?;
        let updated_at_ms = r.read_i64()?;
        out.push(ThreadSummary {
            id,
            workspace_id,
            title,
            mode,
            topic,
            assistant_id,
            is_pinned,
            active_head_node_id,
            provider_id_override,
            model_id_override,
            system_prompt_override,
            temperature_milli,
            max_output_tokens,
            top_p_milli,
            created_at_ms,
            updated_at_ms,
        });
    }
    Ok(out)
}

pub(crate) fn write_tree_outline(
    w: &mut BinWriter<'_>,
    nodes: &[TreeOutlineNode],
) -> BistreResult<()> {
    let count = u32::try_from(nodes.len()).map_err(|_| decode_err())?;
    w.write_u32(count);
    for n in nodes {
        w.write_str(&n.id)?;
        w.write_opt_str(n.parent_id.as_deref())?;
        w.write_u8(encode_node_role(n.role));
        w.write_str(&n.preview)?;
        w.write_i64(n.created_at_ms);
    }
    Ok(())
}

pub(crate) fn read_tree_outline(r: &mut BinReader<'_>) -> BistreResult<Vec<TreeOutlineNode>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(4096));
    for _ in 0..count {
        let id = r.read_string()?;
        let parent_id = r.read_opt_string()?;
        let role = decode_node_role(r.read_u8()?);
        let preview = r.read_string()?;
        let created_at_ms = r.read_i64()?;
        out.push(TreeOutlineNode {
            id,
            parent_id,
            role,
            preview,
            created_at_ms,
        });
    }
    Ok(out)
}

/// Encodes a slice of [`NodeRecord`] values directly into `out`.
pub fn encode_node_records(nodes: &[NodeRecord], out: &mut Vec<u8>) -> BistreResult<()> {
    let mut w = BinWriter::new(out);
    write_node_records(&mut w, nodes)
}

/// Decodes a slice of [`NodeRecord`] values from `bytes`.
pub fn decode_node_records(bytes: &[u8]) -> BistreResult<Vec<NodeRecord>> {
    let mut r = BinReader::new(bytes);
    let nodes = read_node_records(&mut r)?;
    r.finish()?;
    Ok(nodes)
}

/// Encodes a slice of [`ThreadSummary`] values directly into `out`.
pub fn encode_thread_summaries(threads: &[ThreadSummary], out: &mut Vec<u8>) -> BistreResult<()> {
    let mut w = BinWriter::new(out);
    write_thread_summaries(&mut w, threads)
}

/// Decodes a slice of [`ThreadSummary`] values from `bytes`.
pub fn decode_thread_summaries(bytes: &[u8]) -> BistreResult<Vec<ThreadSummary>> {
    let mut r = BinReader::new(bytes);
    let threads = read_thread_summaries(&mut r)?;
    r.finish()?;
    Ok(threads)
}

/// Encodes a slice of [`TreeOutlineNode`] values directly into `out`.
pub fn encode_tree_outline(nodes: &[TreeOutlineNode], out: &mut Vec<u8>) -> BistreResult<()> {
    let mut w = BinWriter::new(out);
    write_tree_outline(&mut w, nodes)
}

/// Decodes a slice of [`TreeOutlineNode`] values from `bytes`.
pub fn decode_tree_outline(bytes: &[u8]) -> BistreResult<Vec<TreeOutlineNode>> {
    let mut r = BinReader::new(bytes);
    let nodes = read_tree_outline(&mut r)?;
    r.finish()?;
    Ok(nodes)
}
