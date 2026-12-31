//! Compact binary codecs for hot history and thread-read DTOs (`NodeRecord`, `ThreadSummary`,
//! `TreeOutlineNode`), eliminating JSON escaping and DOM parsing on local IPC reads.

use serde::Serialize;

use crate::{
    BistreResult, ContextAttachmentChip, ContextMentionKind, NodeRecord, NodeRole, ThreadMode,
    ThreadSummary, TreeOutlineNode, project_node_meta_single_pass,
};

use super::{BinReader, BinWriter, WireResult, decode_err, frame_len_err};

/// UI-projected attachment metadata encoded in binary node-list FFI payloads.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ProjectedNodeAttachment {
    pub name: String,
    pub mime_type: String,
    pub size_bytes: u64,
    pub blob_rel_path: String,
}

/// UI-projected node DTO encoded directly to compact binary FFI payloads.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ProjectedNodeRecord {
    pub id: String,
    pub thread_id: String,
    pub parent_id: Option<String>,
    pub role: NodeRole,
    pub content: String,
    pub provider_meta_json: Option<String>,
    pub created_at_ms: i64,
    pub attachments: Vec<ProjectedNodeAttachment>,
    pub context_chips: Vec<ContextAttachmentChip>,
    pub interrupted: bool,
    pub truncated: bool,
}

impl ProjectedNodeRecord {
    /// Converts a UI-projected node back into a canonical [`NodeRecord`] for typed Rust callers.
    #[must_use]
    pub fn into_node_record(self) -> NodeRecord {
        NodeRecord {
            id: self.id,
            thread_id: self.thread_id,
            parent_id: self.parent_id,
            role: self.role,
            content: self.content,
            provider_meta_json: self.provider_meta_json,
            created_at_ms: self.created_at_ms,
        }
    }
}

const fn encode_mention_kind(kind: ContextMentionKind) -> u8 {
    match kind {
        ContextMentionKind::File => 0,
        ContextMentionKind::Diff => 1,
        ContextMentionKind::Memory => 2,
        ContextMentionKind::Thread => 3,
        ContextMentionKind::Mcp => 4,
        ContextMentionKind::Unknown => 5,
    }
}

const fn decode_mention_kind(raw: u8) -> ContextMentionKind {
    match raw {
        0 => ContextMentionKind::File,
        1 => ContextMentionKind::Diff,
        2 => ContextMentionKind::Memory,
        3 => ContextMentionKind::Thread,
        4 => ContextMentionKind::Mcp,
        _ => ContextMentionKind::Unknown,
    }
}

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

pub(crate) const fn encode_thread_mode(mode: ThreadMode) -> u8 {
    match mode {
        ThreadMode::Act => 0,
        ThreadMode::Plan => 1,
    }
}

pub(crate) const fn decode_thread_mode(raw: u8) -> ThreadMode {
    match raw {
        1 => ThreadMode::Plan,
        _ => ThreadMode::Act,
    }
}

pub(crate) fn write_node_record(w: &mut BinWriter<'_>, node: &NodeRecord) -> WireResult<()> {
    w.str(&node.id)?;
    w.str(&node.thread_id)?;
    w.opt_str(node.parent_id.as_deref())?;
    w.write_u8(encode_node_role(node.role));
    w.str(&node.content)?;
    w.opt_str(node.provider_meta_json.as_deref())?;
    w.write_i64(node.created_at_ms);
    Ok(())
}

pub(crate) fn read_node_record(r: &mut BinReader<'_>) -> WireResult<NodeRecord> {
    Ok(NodeRecord {
        id: r.string()?,
        thread_id: r.string()?,
        parent_id: r.opt_string()?,
        role: decode_node_role(r.u8()?),
        content: r.string()?,
        provider_meta_json: r.opt_string()?,
        created_at_ms: r.i64()?,
    })
}

pub(crate) fn write_node_records(w: &mut BinWriter<'_>, nodes: &[NodeRecord]) -> WireResult<()> {
    w.slice(nodes, write_node_record)
}

pub(crate) fn read_node_records(r: &mut BinReader<'_>) -> WireResult<Vec<NodeRecord>> {
    r.vec_capped(4096, read_node_record)
}

pub(crate) fn write_thread_summary(w: &mut BinWriter<'_>, t: &ThreadSummary) -> WireResult<()> {
    w.str(&t.id)?;
    w.str(&t.workspace_id)?;
    w.str(&t.title)?;
    w.write_u8(encode_thread_mode(t.mode));
    w.str(&t.topic)?;
    w.str(&t.assistant_id)?;
    w.write_bool(t.is_pinned);
    w.opt_str(t.active_head_node_id.as_deref())?;
    w.opt_str(t.provider_id_override.as_deref())?;
    w.opt_str(t.model_id_override.as_deref())?;
    w.opt_str(t.system_prompt_override.as_deref())?;
    w.write_opt_u32(t.temperature_milli);
    w.write_opt_u32(t.max_output_tokens);
    w.write_opt_u32(t.top_p_milli);
    w.write_i64(t.created_at_ms);
    w.write_i64(t.updated_at_ms);
    Ok(())
}

pub(crate) fn read_thread_summary(r: &mut BinReader<'_>) -> WireResult<ThreadSummary> {
    Ok(ThreadSummary {
        id: r.string()?,
        workspace_id: r.string()?,
        title: r.string()?,
        mode: decode_thread_mode(r.u8()?),
        topic: r.string()?,
        assistant_id: r.string()?,
        is_pinned: r.bool()?,
        active_head_node_id: r.opt_string()?,
        provider_id_override: r.opt_string()?,
        model_id_override: r.opt_string()?,
        system_prompt_override: r.opt_string()?,
        temperature_milli: r.opt_u32()?,
        max_output_tokens: r.opt_u32()?,
        top_p_milli: r.opt_u32()?,
        created_at_ms: r.i64()?,
        updated_at_ms: r.i64()?,
    })
}

pub(crate) fn write_thread_summaries(
    w: &mut BinWriter<'_>,
    threads: &[ThreadSummary],
) -> WireResult<()> {
    w.slice(threads, write_thread_summary)
}

pub(crate) fn read_thread_summaries(r: &mut BinReader<'_>) -> WireResult<Vec<ThreadSummary>> {
    r.vec_capped(4096, read_thread_summary)
}

pub(crate) fn write_tree_outline(
    w: &mut BinWriter<'_>,
    nodes: &[TreeOutlineNode],
) -> WireResult<()> {
    w.slice(nodes, |w, n| {
        w.str(&n.id)?;
        w.opt_str(n.parent_id.as_deref())?;
        w.write_u8(encode_node_role(n.role));
        w.str(&n.preview)?;
        w.write_i64(n.created_at_ms);
        Ok(())
    })
}

pub(crate) fn read_tree_outline(r: &mut BinReader<'_>) -> WireResult<Vec<TreeOutlineNode>> {
    r.vec_capped(4096, |r| {
        Ok(TreeOutlineNode {
            id: r.string()?,
            parent_id: r.opt_string()?,
            role: decode_node_role(r.u8()?),
            preview: r.string()?,
            created_at_ms: r.i64()?,
        })
    })
}

/// Encodes a slice of [`NodeRecord`] values directly into `out`.
pub fn encode_node_records(nodes: &[NodeRecord], out: &mut Vec<u8>) -> BistreResult<()> {
    let mut w = BinWriter::new(out);
    write_node_records(&mut w, nodes).map_err(|_| frame_len_err())
}

/// Decodes a slice of [`NodeRecord`] values from `bytes`.
pub fn decode_node_records(bytes: &[u8]) -> BistreResult<Vec<NodeRecord>> {
    let mut r = BinReader::new(bytes);
    let nodes = read_node_records(&mut r).and_then(|v| r.finish_ok().map(|()| v));
    nodes.map_err(|_| decode_err())
}

/// Encodes a single [`ThreadSummary`] directly into `out`.
pub fn encode_thread_summary(thread: &ThreadSummary, out: &mut Vec<u8>) -> BistreResult<()> {
    let mut w = BinWriter::new(out);
    write_thread_summary(&mut w, thread).map_err(|_| frame_len_err())
}

/// Decodes a single [`ThreadSummary`] from `bytes`.
pub fn decode_thread_summary(bytes: &[u8]) -> BistreResult<ThreadSummary> {
    let mut r = BinReader::new(bytes);
    let thread = read_thread_summary(&mut r).and_then(|v| r.finish_ok().map(|()| v));
    thread.map_err(|_| decode_err())
}

/// Encodes a slice of [`ThreadSummary`] values directly into `out`.
pub fn encode_thread_summaries(threads: &[ThreadSummary], out: &mut Vec<u8>) -> BistreResult<()> {
    let mut w = BinWriter::new(out);
    write_thread_summaries(&mut w, threads).map_err(|_| frame_len_err())
}

/// Decodes a slice of [`ThreadSummary`] values from `bytes`.
pub fn decode_thread_summaries(bytes: &[u8]) -> BistreResult<Vec<ThreadSummary>> {
    let mut r = BinReader::new(bytes);
    let threads = read_thread_summaries(&mut r).and_then(|v| r.finish_ok().map(|()| v));
    threads.map_err(|_| decode_err())
}

/// Encodes a slice of [`TreeOutlineNode`] values directly into `out`.
pub fn encode_tree_outline(nodes: &[TreeOutlineNode], out: &mut Vec<u8>) -> BistreResult<()> {
    let mut w = BinWriter::new(out);
    write_tree_outline(&mut w, nodes).map_err(|_| frame_len_err())
}

/// Decodes a slice of [`TreeOutlineNode`] values from `bytes`.
pub fn decode_tree_outline(bytes: &[u8]) -> BistreResult<Vec<TreeOutlineNode>> {
    let mut r = BinReader::new(bytes);
    let nodes = read_tree_outline(&mut r).and_then(|v| r.finish_ok().map(|()| v));
    nodes.map_err(|_| decode_err())
}

pub(crate) fn write_projected_attachments(
    w: &mut BinWriter<'_>,
    items: &[crate::StoredAttachment],
) -> WireResult<()> {
    w.slice(items, |w, att| {
        w.str(&att.name)?;
        w.str(&att.mime_type)?;
        w.write_u64(att.size_bytes);
        w.str(&att.blob_rel_path)
    })
}

fn write_projected_node(w: &mut BinWriter<'_>, node: &NodeRecord) -> WireResult<()> {
    let meta = project_node_meta_single_pass(node.provider_meta_json.as_deref());
    w.str(&node.id)?;
    w.str(&node.thread_id)?;
    w.opt_str(node.parent_id.as_deref())?;
    w.write_u8(encode_node_role(node.role));
    w.str(&node.content)?;
    w.opt_str(meta.slim_meta_json.as_deref())?;
    w.write_i64(node.created_at_ms);

    write_projected_attachments(w, &meta.attachments)?;

    w.slice(&meta.context_chips, |w, chip| {
        w.write_u8(encode_mention_kind(chip.kind));
        w.str(&chip.target)?;
        w.str(&chip.label)?;
        w.write_bool(chip.truncated);
        Ok(())
    })?;

    w.write_bool(meta.interrupted);
    w.write_bool(meta.truncated);
    Ok(())
}

fn read_projected_node(r: &mut BinReader<'_>) -> WireResult<ProjectedNodeRecord> {
    let id = r.string()?;
    let thread_id = r.string()?;
    let parent_id = r.opt_string()?;
    let role = decode_node_role(r.u8()?);
    let content = r.string()?;
    let provider_meta_json = r.opt_string()?;
    let created_at_ms = r.i64()?;
    let attachments = r.vec_capped(64, |r| {
        Ok(ProjectedNodeAttachment {
            name: r.string()?,
            mime_type: r.string()?,
            size_bytes: r.u64()?,
            blob_rel_path: r.string()?,
        })
    })?;
    let context_chips = r.vec_capped(64, |r| {
        Ok(ContextAttachmentChip {
            kind: decode_mention_kind(r.u8()?),
            target: r.string()?,
            label: r.string()?,
            truncated: r.bool()?,
        })
    })?;
    let interrupted = r.bool()?;
    let truncated = r.bool()?;
    Ok(ProjectedNodeRecord {
        id,
        thread_id,
        parent_id,
        role,
        content,
        provider_meta_json,
        created_at_ms,
        attachments,
        context_chips,
        interrupted,
        truncated,
    })
}

pub(crate) fn write_projected_nodes(w: &mut BinWriter<'_>, nodes: &[NodeRecord]) -> WireResult<()> {
    w.slice(nodes, write_projected_node)
}

pub(crate) fn read_projected_nodes(r: &mut BinReader<'_>) -> WireResult<Vec<ProjectedNodeRecord>> {
    r.vec_capped(4096, read_projected_node)
}

/// Projects and encodes a single [`NodeRecord`] directly into `out`.
pub fn encode_projected_node(node: &NodeRecord, out: &mut Vec<u8>) -> BistreResult<()> {
    let mut w = BinWriter::new(out);
    write_projected_node(&mut w, node).map_err(|_| frame_len_err())
}

/// Decodes a single UI-projected node record encoded by [`encode_projected_node`].
pub fn decode_projected_node(bytes: &[u8]) -> BistreResult<ProjectedNodeRecord> {
    let mut r = BinReader::new(bytes);
    let out = read_projected_node(&mut r).and_then(|v| r.finish_ok().map(|()| v));
    out.map_err(|_| decode_err())
}

/// Projects and encodes a slice of [`NodeRecord`] values directly into `out` without JSON DOM allocation.
pub fn encode_projected_nodes(nodes: &[NodeRecord], out: &mut Vec<u8>) -> BistreResult<()> {
    let mut w = BinWriter::new(out);
    write_projected_nodes(&mut w, nodes).map_err(|_| frame_len_err())
}

/// Decodes UI-projected node records encoded by [`encode_projected_nodes`].
pub fn decode_projected_nodes(bytes: &[u8]) -> BistreResult<Vec<ProjectedNodeRecord>> {
    let mut r = BinReader::new(bytes);
    let out = read_projected_nodes(&mut r).and_then(|v| r.finish_ok().map(|()| v));
    out.map_err(|_| decode_err())
}
