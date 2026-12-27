//! Anthropic Messages API wire-history builder.

use std::collections::HashMap;
use std::path::Path;

use bistre_protocol::{NodeRecord, NodeRole, StoredAttachment};
use serde_json::{Value, json};

use super::{
    encode_tool_media_output, format_plain_tool_result, prepare_tool_result_media,
    replay_tool_input, user_message_with_parts,
};
use crate::attachments::{
    attachment_not_sent_note, read_attachment_as_text_block, read_attachment_base64_for_dialect,
};
use crate::context::parsed_history::{WireHistoryPrep, assistant_text_with_calls};
use crate::replay_policy::{
    ReasoningBlock, ReplayContext, StoredToolCall, safe_reasoning_blocks_for_target,
};
use crate::tool_call_ids::MAX_TOOL_CALL_ID_LEN;

fn anthropic_content_blocks(content: Value) -> Vec<Value> {
    match content {
        Value::Array(arr) => arr,
        Value::String(s) if s.is_empty() => Vec::new(),
        Value::String(s) => vec![json!({ "type": "text", "text": s })],
        other => vec![other],
    }
}

fn push_anthropic_message(out: &mut Vec<Value>, mut msg: Value) {
    let role = msg.get("role").and_then(Value::as_str);
    let same_role = role.is_some()
        && out
            .last()
            .and_then(|p| p.get("role"))
            .and_then(Value::as_str)
            == role;
    if !same_role {
        out.push(msg);
        return;
    }
    let is_assistant = role == Some("assistant");
    let Some(next_content) = msg.as_object_mut().and_then(|o| o.remove("content")) else {
        return;
    };
    let mut next_blocks = anthropic_content_blocks(next_content);
    if is_assistant {
        next_blocks.retain(|b| {
            !matches!(
                b.get("type").and_then(Value::as_str),
                Some("thinking" | "redacted_thinking")
            )
        });
    }
    if next_blocks.is_empty() {
        return;
    }
    if let Some(prev_content) = out.last_mut().and_then(|p| p.get_mut("content")) {
        let mut merged = anthropic_content_blocks(prev_content.take());
        merged.extend(next_blocks);
        *prev_content = Value::Array(merged);
    }
}

fn anthropic_tool_result_message(
    prep: &WireHistoryPrep<'_>,
    start: usize,
    reads: Option<crate::registry::ModalitySet>,
    data_dir: Option<&Path>,
    has_tools: bool,
) -> (usize, Option<Value>) {
    let history = prep.history.as_ref();
    let mut result_blocks: Vec<Value> = Vec::new();
    let mut plain_lines: Vec<String> = Vec::new();
    let mut i = start;
    while let Some(tnode) = history.get(i).filter(|n| n.role == NodeRole::Tool) {
        if let Some(res) = prep.metas.get(i).and_then(|m| m.tool_result.as_ref()) {
            if !has_tools {
                plain_lines.push(format_plain_tool_result(
                    &res.name,
                    &tnode.content,
                    res.is_error,
                ));
            } else if let Some(wire_id) = prep.ids.result(i) {
                let (text, media) = prepare_tool_result_media(
                    tnode,
                    &res.media_attachments,
                    &prep.retained_images,
                    reads,
                    data_dir,
                );
                let content_val = encode_tool_media_output(
                    data_dir,
                    &text,
                    "text",
                    &media,
                    encode_anthropic_attachments_with_refs,
                );
                let mut block = json!({ "type": "tool_result", "tool_use_id": wire_id, "content": content_val });
                if res.is_error
                    && let Some(obj) = block.as_object_mut()
                {
                    obj.insert("is_error".to_owned(), Value::Bool(true));
                }
                result_blocks.push(block);
            }
        }
        i += 1;
    }
    let msg = if !plain_lines.is_empty() {
        Some(json!({ "role": "user", "content": plain_lines.join("\n\n") }))
    } else if !result_blocks.is_empty() {
        Some(json!({ "role": "user", "content": result_blocks }))
    } else {
        None
    };
    (i, msg)
}

fn build_anthropic_assistant_message(
    prep: &WireHistoryPrep<'_>,
    idx: usize,
    replay_ctx: Option<&ReplayContext>,
    has_tools: bool,
) -> Option<Value> {
    let (node, meta) = prep.turn(idx)?;
    let stale = prep.is_stale(idx, node);
    let mut blocks: Vec<Value> = Vec::new();
    if let Some(ctx) = replay_ctx {
        for blk in safe_reasoning_blocks_for_target(meta, ctx, stale) {
            match blk {
                ReasoningBlock::AnthropicThinking {
                    thinking,
                    signature,
                } => {
                    blocks.push(
                        json!({ "type": "thinking", "thinking": thinking, "signature": signature }),
                    );
                }
                ReasoningBlock::AnthropicRedactedThinking { data } => {
                    blocks.push(json!({ "type": "redacted_thinking", "data": data }));
                }
                ReasoningBlock::AnthropicCompaction { content } => {
                    blocks.push(json!({ "type": "compaction", "content": content }));
                }
                _ => {}
            }
        }
    }
    let text = assistant_text_with_calls(
        &node.content,
        meta,
        replay_ctx,
        prep.last_asst == Some(idx),
        has_tools,
    );
    let active_calls: Vec<(&StoredToolCall, &str)> = if has_tools {
        meta.tool_calls
            .iter()
            .filter_map(|c| prep.ids.call(idx, &c.call_id).map(|w| (c, w)))
            .collect()
    } else {
        Vec::new()
    };
    if blocks.is_empty() && active_calls.is_empty() {
        return Some(json!({ "role": "assistant", "content": text }));
    }
    if !text.is_empty() {
        blocks.push(json!({ "type": "text", "text": text }));
    }
    for (call, wire_id) in active_calls {
        blocks.push(json!({ "type": "tool_use", "id": wire_id, "name": call.name, "input": replay_tool_input(&call.arguments_json) }));
    }
    if blocks.is_empty() {
        None
    } else {
        Some(json!({ "role": "assistant", "content": blocks }))
    }
}

/// Builds Anthropic Messages API `messages` with modality gating and non-tool history fallback.
pub(crate) fn build_anthropic_messages_with_opts<S: std::hash::BuildHasher>(
    history: &[NodeRecord],
    data_dir: Option<&Path>,
    remote_refs: &HashMap<String, String, S>,
    replay_ctx: Option<&ReplayContext>,
    reads: Option<crate::registry::ModalitySet>,
    has_tools: bool,
) -> Vec<Value> {
    let prep = WireHistoryPrep::new(history, 0, replay_ctx, MAX_TOOL_CALL_ID_LEN);
    let mut out: Vec<Value> = Vec::with_capacity(prep.history.len());

    let mut i = 0_usize;
    while let Some((node, meta)) = prep.turn(i) {
        match node.role {
            NodeRole::System if crate::replay_policy::is_branch_fold_record(node) => {
                push_anthropic_message(
                    &mut out,
                    json!({
                        "role": "user",
                        "content": [{ "type": "text", "text": node.content }],
                    }),
                );
                i += 1;
            }
            NodeRole::System | NodeRole::Unknown => {
                i += 1;
            }
            NodeRole::User => {
                push_anthropic_message(
                    &mut out,
                    user_message_with_parts(
                        (node, meta),
                        &prep.retained_images,
                        reads,
                        data_dir,
                        "text",
                        |dir, atts| encode_anthropic_attachments_with_refs(dir, remote_refs, atts),
                    ),
                );
                i += 1;
            }
            NodeRole::Assistant => {
                if let Some(msg) =
                    build_anthropic_assistant_message(&prep, i, replay_ctx, has_tools)
                {
                    push_anthropic_message(&mut out, msg);
                }
                i += 1;
            }
            NodeRole::Tool => {
                let (next_i, msg) =
                    anthropic_tool_result_message(&prep, i, reads, data_dir, has_tools);
                if let Some(val) = msg {
                    push_anthropic_message(&mut out, val);
                }
                i = next_i;
            }
        }
    }
    out
}

fn encode_anthropic_attachments_with_refs<S: std::hash::BuildHasher>(
    dir: &Path,
    remote_refs: &HashMap<String, String, S>,
    atts: &[StoredAttachment],
) -> Vec<Value> {
    let mut blocks = Vec::new();
    for att in atts {
        let before = blocks.len();
        let is_img = att.mime_type.starts_with("image/");
        let is_pdf = att.mime_type == "application/pdf";
        let kind = if is_img { "image" } else { "document" };
        if let Some(file_id) = remote_refs.get(&att.blake3_hex) {
            blocks.push(json!({ "type": kind, "source": { "type": "file", "file_id": file_id } }));
        } else if is_img || is_pdf {
            if let Ok(b64) = read_attachment_base64_for_dialect(
                dir,
                att,
                bistre_protocol::ProviderDialect::Anthropic,
            ) {
                blocks.push(json!({ "type": kind, "source": { "type": "base64", "media_type": att.mime_type, "data": b64 } }));
            }
        } else if let Some(block) = read_attachment_as_text_block(dir, att) {
            blocks.push(json!({ "type": "text", "text": block }));
        } else {
            blocks.push(json!({ "type": "text", "text": format!("[Attachment: {} ({})]", att.name, att.mime_type) }));
        }
        if blocks.len() == before {
            blocks.push(json!({ "type": "text", "text": attachment_not_sent_note(att) }));
        }
    }
    blocks
}
