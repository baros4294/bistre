//! Compact binary codecs for hot history and thread-read DTOs (`NodeRecord`, `ThreadSummary`,
//! `TreeOutlineNode`), eliminating JSON escaping and DOM parsing on local IPC reads.

use serde::Serialize;

use crate::{
    BistreResult, ContextAttachmentChip, ContextMentionKind, NodeRecord, NodeRole, ThreadMode,
    ThreadSummary, TreeOutlineNode, project_node_meta_single_pass,
};

use super::{BinReader, BinWriter, decode_err};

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

pub(crate) fn write_thread_summary(w: &mut BinWriter<'_>, t: &ThreadSummary) -> BistreResult<()> {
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
    Ok(())
}

pub(crate) fn read_thread_summary(r: &mut BinReader<'_>) -> BistreResult<ThreadSummary> {
    Ok(ThreadSummary {
        id: r.read_string()?,
        workspace_id: r.read_string()?,
        title: r.read_string()?,
        mode: decode_thread_mode(r.read_u8()?),
        topic: r.read_string()?,
        assistant_id: r.read_string()?,
        is_pinned: r.read_bool()?,
        active_head_node_id: r.read_opt_string()?,
        provider_id_override: r.read_opt_string()?,
        model_id_override: r.read_opt_string()?,
        system_prompt_override: r.read_opt_string()?,
        temperature_milli: r.read_opt_u32()?,
        max_output_tokens: r.read_opt_u32()?,
        top_p_milli: r.read_opt_u32()?,
        created_at_ms: r.read_i64()?,
        updated_at_ms: r.read_i64()?,
    })
}

pub(crate) fn write_thread_summaries(
    w: &mut BinWriter<'_>,
    threads: &[ThreadSummary],
) -> BistreResult<()> {
    let count = u32::try_from(threads.len()).map_err(|_| decode_err())?;
    w.write_u32(count);
    for t in threads {
        write_thread_summary(w, t)?;
    }
    Ok(())
}

pub(crate) fn read_thread_summaries(r: &mut BinReader<'_>) -> BistreResult<Vec<ThreadSummary>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(4096));
    for _ in 0..count {
        out.push(read_thread_summary(r)?);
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

/// Encodes a single [`ThreadSummary`] directly into `out`.
pub fn encode_thread_summary(thread: &ThreadSummary, out: &mut Vec<u8>) -> BistreResult<()> {
    let mut w = BinWriter::new(out);
    write_thread_summary(&mut w, thread)
}

/// Decodes a single [`ThreadSummary`] from `bytes`.
pub fn decode_thread_summary(bytes: &[u8]) -> BistreResult<ThreadSummary> {
    let mut r = BinReader::new(bytes);
    let thread = read_thread_summary(&mut r)?;
    r.finish()?;
    Ok(thread)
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

fn write_projected_node(w: &mut BinWriter<'_>, node: &NodeRecord) -> BistreResult<()> {
    let meta = project_node_meta_single_pass(node.provider_meta_json.as_deref());
    w.write_str(&node.id)?;
    w.write_str(&node.thread_id)?;
    w.write_opt_str(node.parent_id.as_deref())?;
    w.write_u8(encode_node_role(node.role));
    w.write_str(&node.content)?;
    w.write_opt_str(meta.slim_meta_json.as_deref())?;
    w.write_i64(node.created_at_ms);

    let att_count = u32::try_from(meta.attachments.len()).map_err(|_| decode_err())?;
    w.write_u32(att_count);
    for att in &meta.attachments {
        w.write_str(&att.name)?;
        w.write_str(&att.mime_type)?;
        w.write_u64(att.size_bytes);
        w.write_str(&att.blob_rel_path)?;
    }

    let chip_count = u32::try_from(meta.context_chips.len()).map_err(|_| decode_err())?;
    w.write_u32(chip_count);
    for chip in &meta.context_chips {
        w.write_u8(encode_mention_kind(chip.kind));
        w.write_str(&chip.target)?;
        w.write_str(&chip.label)?;
        w.write_bool(chip.truncated);
    }

    w.write_bool(meta.interrupted);
    w.write_bool(meta.truncated);
    Ok(())
}

fn read_projected_node(r: &mut BinReader<'_>) -> BistreResult<ProjectedNodeRecord> {
    let id = r.read_string()?;
    let thread_id = r.read_string()?;
    let parent_id = r.read_opt_string()?;
    let role = decode_node_role(r.read_u8()?);
    let content = r.read_string()?;
    let provider_meta_json = r.read_opt_string()?;
    let created_at_ms = r.read_i64()?;

    let att_count = r.read_count()?;
    let mut attachments = Vec::with_capacity(att_count.min(64));
    for _ in 0..att_count {
        attachments.push(ProjectedNodeAttachment {
            name: r.read_string()?,
            mime_type: r.read_string()?,
            size_bytes: r.read_u64()?,
            blob_rel_path: r.read_string()?,
        });
    }

    let chip_count = r.read_count()?;
    let mut context_chips = Vec::with_capacity(chip_count.min(64));
    for _ in 0..chip_count {
        context_chips.push(ContextAttachmentChip {
            kind: decode_mention_kind(r.read_u8()?),
            target: r.read_string()?,
            label: r.read_string()?,
            truncated: r.read_bool()?,
        });
    }

    let interrupted = r.read_bool()?;
    let truncated = r.read_bool()?;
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

pub(crate) fn write_projected_nodes(
    w: &mut BinWriter<'_>,
    nodes: &[NodeRecord],
) -> BistreResult<()> {
    let count = u32::try_from(nodes.len()).map_err(|_| decode_err())?;
    w.write_u32(count);
    for node in nodes {
        write_projected_node(w, node)?;
    }
    Ok(())
}

pub(crate) fn read_projected_nodes(
    r: &mut BinReader<'_>,
) -> BistreResult<Vec<ProjectedNodeRecord>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(4096));
    for _ in 0..count {
        out.push(read_projected_node(r)?);
    }
    Ok(out)
}

/// Projects and encodes a single [`NodeRecord`] directly into `out`.
pub fn encode_projected_node(node: &NodeRecord, out: &mut Vec<u8>) -> BistreResult<()> {
    let mut w = BinWriter::new(out);
    write_projected_node(&mut w, node)
}

/// Decodes a single UI-projected node record encoded by [`encode_projected_node`].
pub fn decode_projected_node(bytes: &[u8]) -> BistreResult<ProjectedNodeRecord> {
    let mut r = BinReader::new(bytes);
    let out = read_projected_node(&mut r)?;
    r.finish()?;
    Ok(out)
}

/// Projects and encodes a slice of [`NodeRecord`] values directly into `out` without JSON DOM allocation.
pub fn encode_projected_nodes(nodes: &[NodeRecord], out: &mut Vec<u8>) -> BistreResult<()> {
    let mut w = BinWriter::new(out);
    write_projected_nodes(&mut w, nodes)
}

/// Decodes UI-projected node records encoded by [`encode_projected_nodes`].
pub fn decode_projected_nodes(bytes: &[u8]) -> BistreResult<Vec<ProjectedNodeRecord>> {
    let mut r = BinReader::new(bytes);
    let out = read_projected_nodes(&mut r)?;
    r.finish()?;
    Ok(out)
}
