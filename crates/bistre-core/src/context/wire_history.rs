//! Dialect-specific conversation history serialization with:
//! - Native multimodal/PDF/Office attachment encoding
//! - Cryptographic reasoning block round-tripping (verified by [`crate::replay_policy`])
//! - Bounded cross-provider reasoning handoffs (`<= 8,000` chars, zero leaked signatures)
//! - Full `NodeRole::Tool` & `StoredToolCall` replay (including rich media tool outputs)
//! - Automatic orphan `tool_use` / `tool_result` pair protection so delete/branch never 400s,
//!   and unique call ids per history ([`ToolIdPlan`])
//! - `OpenRouter` `reasoning_details` replay on tool-call turns ([`crate::reasoning_details`])

use std::collections::{HashMap, HashSet};
use std::path::Path;

use bistre_protocol::{NodeRecord, NodeRole, StoredAttachment};
use serde_json::{Value, json};

use crate::attachments::{
    attachment_not_sent_note, is_office_document, is_text_like, parse_node_attachments,
    read_attachment_as_text_block, read_attachment_base64, read_attachment_base64_for_dialect,
};
use crate::context::parsed_history::{
    WireHistoryPrep, assistant_text_with_handoff_and_plain_calls,
};
use crate::replay_policy::{
    ParsedTurnWireMeta, ReasoningBlock, ReplayContext, StoredToolCall, StoredToolResult,
    safe_reasoning_blocks_for_target,
};
use crate::tool_call_ids::{MAX_TOOL_CALL_ID_LEN, OPENAI_CHAT_MAX_TOOL_CALL_ID_LEN, ToolIdPlan};
#[cfg(test)]
pub(crate) use crate::wire_history_gemini::{
    build_gemini_generate_contents_with_ctx, build_gemini_interactions_input_with_ctx,
};

/// A stored call's arguments as the JSON object Anthropic `input` and Gemini `args` require.
/// Arguments that are not a JSON object go back as `{"INVALID_JSON": raw}` (Anthropic's
/// documented recovery), so the model sees what it sent next to the error result instead of a
/// call it never made with no arguments.
pub(crate) fn replay_tool_input(arguments_json: &str) -> Value {
    match serde_json::from_str::<Value>(arguments_json) {
        Ok(v @ Value::Object(_)) => v,
        Ok(_) | Err(_) => json!({ "INVALID_JSON": arguments_json }),
    }
}

pub(crate) fn latest_assistant_index(history: &[NodeRecord]) -> Option<usize> {
    history.iter().rposition(|n| n.role == NodeRole::Assistant)
}

/// Maximum number of most-recent image-bearing turns whose binary image payloads are replayed
/// in full; older image turns are evicted to compact text placeholders so long multimodal chats
/// stay within context budgets.
pub(crate) const MAX_REPLAYED_IMAGE_TURNS: usize = 8;

/// Splits `atts` into attachments to serialize normally and compact placeholder notes for
/// image attachments on older turns evicted by [`crate::compaction::plan_image_retention`].
pub(crate) fn retain_turn_attachments(
    node_id: &str,
    retained_images: &HashSet<String>,
    atts: Vec<StoredAttachment>,
) -> (Vec<StoredAttachment>, Vec<String>) {
    if retained_images.contains(node_id) {
        return (atts, Vec::new());
    }
    let mut kept = Vec::with_capacity(atts.len());
    let mut notes = Vec::new();
    for att in atts {
        if att.mime_type.starts_with("image/") {
            notes.push(format!("[Earlier image omitted: {}]", att.name));
        } else {
            kept.push(att);
        }
    }
    (kept, notes)
}

/// Filters `atts` against the target model's `reads` (`ModalitySet`) when known so switching
/// mid-chat from a multimodal model to a text-only model degrades images/audio/video cleanly
/// into notes and PDFs into extracted text instead of triggering HTTP 400.
pub(crate) fn filter_attachments_for_reads(
    atts: Vec<StoredAttachment>,
    reads: Option<crate::registry::ModalitySet>,
    data_dir: Option<&Path>,
) -> (Vec<StoredAttachment>, Vec<String>) {
    use crate::registry::Modality;
    let Some(reads) = reads else {
        return (atts, Vec::new());
    };
    let mut kept = Vec::with_capacity(atts.len());
    let mut notes = Vec::new();
    let checks = [
        ("image/", Modality::Image, "images"),
        ("audio/", Modality::Audio, "audio"),
        ("video/", Modality::Video, "video"),
    ];
    for att in atts {
        if let Some((_, _, label)) = checks
            .iter()
            .find(|(pfx, m, _)| att.mime_type.starts_with(pfx) && !reads.contains(*m))
        {
            notes.push(format!(
                "[Attachment omitted: target model does not read {label} ({})]",
                att.name
            ));
        } else if att.mime_type == "application/pdf" && !reads.contains(Modality::File) {
            notes.push(
                data_dir
                    .and_then(|dir| read_attachment_as_text_block(dir, &att))
                    .unwrap_or_else(|| {
                        format!(
                            "[Attachment omitted: target model does not read PDFs ({})]",
                            att.name
                        )
                    }),
            );
        } else {
            kept.push(att);
        }
    }
    (kept, notes)
}

/// Formats historical tool calls as compact plain text when the active request declares no tools
/// (for example switching mid-chat to a non-tool model or turning `TrustPreset::Off`).
pub(crate) fn format_plain_tool_calls(calls: &[StoredToolCall]) -> String {
    calls
        .iter()
        .map(|c| {
            let preview: String = c.arguments_json.chars().take(160).collect();
            format!("[Tool call: {}({})]", c.name, preview)
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// Formats a historical tool result as compact plain text when the active request declares no tools.
pub(crate) fn format_plain_tool_result(name: &str, content: &str, is_error: bool) -> String {
    let status = if is_error { " error" } else { "" };
    let preview: String = content.chars().take(1_200).collect();
    format!("[Tool result ({name}{status})]\n{preview}")
}

pub(crate) fn prepend_omitted_notes(notes: &[String], text: String) -> String {
    if notes.is_empty() {
        return text;
    }
    let mut joined = notes.join("\n");
    if !text.is_empty() {
        joined.push('\n');
        joined.push_str(&text);
    }
    joined
}

pub(crate) fn user_text_with_summary_prefix(node: &NodeRecord) -> String {
    if node.role == NodeRole::CompactionSummary {
        format!("[Earlier conversation summary]\n{}", node.content)
    } else {
        node.content.clone()
    }
}

pub(crate) fn prepare_user_turn_attachments(
    node: &NodeRecord,
    retained_images: &HashSet<String>,
    reads: Option<crate::registry::ModalitySet>,
    data_dir: Option<&Path>,
    skip_paths: Option<&HashSet<String>>,
) -> (String, Vec<StoredAttachment>) {
    let mut raw_atts = parse_node_attachments(node.provider_meta_json.as_deref());
    if let Some(skip) = skip_paths {
        raw_atts.retain(|a| !skip.contains(&a.blob_rel_path));
    }
    let (atts, mut omitted) = retain_turn_attachments(&node.id, retained_images, raw_atts);
    let (atts, mod_notes) = filter_attachments_for_reads(atts, reads, data_dir);
    omitted.extend(mod_notes);
    let text = prepend_omitted_notes(&omitted, user_text_with_summary_prefix(node));
    (text, atts)
}

fn user_message_with_parts(
    node: &NodeRecord,
    retained_images: &HashSet<String>,
    reads: Option<crate::registry::ModalitySet>,
    data_dir: Option<&Path>,
    text_part_type: &str,
    encode: impl FnOnce(&Path, &[StoredAttachment]) -> Vec<Value>,
) -> Value {
    let (text, atts) = prepare_user_turn_attachments(node, retained_images, reads, data_dir, None);
    let Some(dir) = data_dir.filter(|_| !atts.is_empty()) else {
        return json!({ "role": "user", "content": text });
    };
    let mut parts = encode(dir, &atts);
    if !text.is_empty() {
        parts.push(json!({ "type": text_part_type, "text": text }));
    }
    json!({ "role": "user", "content": parts })
}

#[cfg(test)]
mod test_wrappers {
    use super::*;

    pub(crate) fn build_openai_responses_input_with_ctx(
        history: &[NodeRecord],
        data_dir: Option<&Path>,
        replay_ctx: Option<&ReplayContext>,
    ) -> Vec<Value> {
        let empty: HashMap<String, String> = HashMap::new();
        build_openai_responses_input_with_refs(history, data_dir, &empty, replay_ctx, 0)
    }

    pub(crate) fn build_openai_responses_input_with_refs<S: std::hash::BuildHasher>(
        history: &[NodeRecord],
        data_dir: Option<&Path>,
        remote_refs: &HashMap<String, String, S>,
        replay_ctx: Option<&ReplayContext>,
        chain_skip: usize,
    ) -> Vec<Value> {
        build_openai_responses_input_with_opts(
            history,
            data_dir,
            remote_refs,
            replay_ctx,
            chain_skip,
            None,
            true,
        )
    }

    pub(crate) fn build_anthropic_messages_with_ctx(
        history: &[NodeRecord],
        data_dir: Option<&Path>,
        replay_ctx: Option<&ReplayContext>,
    ) -> Vec<Value> {
        let empty: HashMap<String, String> = HashMap::new();
        build_anthropic_messages_with_refs(history, data_dir, &empty, replay_ctx)
    }

    pub(crate) fn build_anthropic_messages_with_refs<S: std::hash::BuildHasher>(
        history: &[NodeRecord],
        data_dir: Option<&Path>,
        remote_refs: &HashMap<String, String, S>,
        replay_ctx: Option<&ReplayContext>,
    ) -> Vec<Value> {
        build_anthropic_messages_with_opts(history, data_dir, remote_refs, replay_ctx, None, true)
    }

    pub(crate) fn build_openai_compat_messages_with_ctx(
        history: &[NodeRecord],
        data_dir: Option<&Path>,
        replay_ctx: Option<&ReplayContext>,
        openrouter: bool,
        reads: Option<crate::registry::ModalitySet>,
    ) -> Vec<Value> {
        build_openai_compat_messages_with_opts(
            history, data_dir, replay_ctx, openrouter, reads, true,
        )
    }
}

#[cfg(test)]
pub(crate) use test_wrappers::{
    build_anthropic_messages_with_ctx, build_openai_compat_messages_with_ctx,
    build_openai_responses_input_with_ctx,
};

/// Builds `OpenAI` Responses API (`v1/responses`) `input` items with modality gating and fallback.
pub(crate) fn build_openai_responses_input_with_opts<S: std::hash::BuildHasher>(
    history: &[NodeRecord],
    data_dir: Option<&Path>,
    remote_refs: &HashMap<String, String, S>,
    replay_ctx: Option<&ReplayContext>,
    chain_skip: usize,
    reads: Option<crate::registry::ModalitySet>,
    has_tools: bool,
) -> Vec<Value> {
    let prep = WireHistoryPrep::new(history, chain_skip, replay_ctx, MAX_TOOL_CALL_ID_LEN);
    let history = prep.history.as_ref();
    let mut out: Vec<Value> = Vec::with_capacity(history.len());

    // A chained request sends only the items after `chain_skip` (the server holds the
    // rest), while pairing still sees the whole history.
    for (idx, (node, meta)) in history
        .iter()
        .zip(&prep.metas)
        .enumerate()
        .skip(prep.chain_skip)
    {
        match node.role {
            NodeRole::System => {}
            NodeRole::User | NodeRole::CompactionSummary => {
                out.push(user_message_with_parts(
                    node,
                    &prep.retained_images,
                    reads,
                    data_dir,
                    "input_text",
                    |dir, atts| encode_openai_user_attachments(dir, remote_refs, atts),
                ));
            }
            NodeRole::Assistant => {
                let stale = prep.is_stale(idx, node);
                if let Some(ctx) = replay_ctx {
                    for blk in safe_reasoning_blocks_for_target(meta, ctx, stale) {
                        if let ReasoningBlock::OpenAiReasoning {
                            id,
                            summary,
                            encrypted_content,
                        } = blk
                        {
                            let summary: Vec<Value> = summary
                                .iter()
                                .map(crate::replay_policy::without_null_fields)
                                .collect();
                            let mut item = json!({
                                "type": "reasoning",
                                "summary": summary,
                                "encrypted_content": encrypted_content,
                            });
                            if !id.is_empty()
                                && let Some(obj) = item.as_object_mut()
                            {
                                obj.insert("id".to_owned(), Value::String(id));
                            }
                            out.push(item);
                        }
                    }
                }
                let content = assistant_text_with_handoff_and_plain_calls(
                    &node.content,
                    meta,
                    replay_ctx,
                    prep.last_asst == Some(idx),
                    has_tools,
                );
                if !has_tools && !meta.tool_calls.is_empty() {
                    out.push(json!({ "role": "assistant", "content": content }));
                    continue;
                }
                if !content.is_empty() || meta.tool_calls.is_empty() {
                    out.push(json!({ "role": "assistant", "content": content }));
                }
                for call in &meta.tool_calls {
                    if let Some(wire_id) = prep.ids.call(idx, &call.call_id) {
                        out.push(json!({
                            "type": "function_call",
                            "call_id": wire_id,
                            "name": call.name,
                            "arguments": call.arguments_json,
                            // The documented status the API returned it with.
                            "status": "completed",
                        }));
                    }
                }
            }
            NodeRole::Tool => {
                if let Some(res) = meta.tool_result.as_ref() {
                    if !has_tools {
                        let txt = format_plain_tool_result(&res.name, &node.content, res.is_error);
                        out.push(json!({ "role": "user", "content": txt }));
                    } else if let Some(wire_id) = prep.ids.result(idx) {
                        let output_val = encode_openai_tool_output(data_dir, &node.content, res);
                        out.push(json!({
                            "type": "function_call_output",
                            "call_id": wire_id,
                            "output": output_val,
                        }));
                    }
                }
            }
        }
    }
    out
}

fn encode_openai_user_attachments<S: std::hash::BuildHasher>(
    dir: &Path,
    remote_refs: &HashMap<String, String, S>,
    atts: &[StoredAttachment],
) -> Vec<Value> {
    let mut parts = Vec::new();
    for att in atts {
        let before = parts.len();
        let file_id = remote_refs.get(&att.blake3_hex);
        let fallback_label = format!("[Attachment: {} ({})]", att.name, att.mime_type);
        if att.mime_type.starts_with("image/") {
            if let Some(id) = file_id {
                parts.push(json!({ "type": "input_image", "file_id": id }));
            } else if let Some(b64) = read_attachment_base64(dir, att) {
                parts.push(json!({
                    "type": "input_image",
                    "image_url": format!("data:{};base64,{b64}", att.mime_type),
                }));
            }
        } else if att.mime_type.starts_with("audio/") {
            let fmt = match att.mime_type.split_once('/').map(|(_, s)| s) {
                Some("wav" | "x-wav" | "wave") => Some("wav"),
                Some("mpeg" | "mp3") => Some("mp3"),
                _ => None,
            };
            if let Some(format) = fmt
                && let Some(b64) = read_attachment_base64(dir, att)
            {
                parts.push(json!({ "type": "input_audio", "input_audio": { "data": b64, "format": format } }));
            } else {
                parts.push(json!({ "type": "input_text", "text": fallback_label }));
            }
        } else if let Some(id) = file_id {
            parts.push(json!({ "type": "input_file", "file_id": id }));
        } else if att.mime_type == "application/pdf"
            || is_office_document(&att.mime_type, &att.name)
            || is_text_like(&att.mime_type, &att.name)
        {
            if let Some(b64) = read_attachment_base64(dir, att) {
                parts.push(json!({
                    "type": "input_file",
                    "filename": att.name,
                    "file_data": format!("data:{};base64,{b64}", att.mime_type),
                }));
            } else if let Some(block) = read_attachment_as_text_block(dir, att) {
                parts.push(json!({ "type": "input_text", "text": block }));
            }
        } else {
            parts.push(json!({ "type": "input_text", "text": fallback_label }));
        }
        if parts.len() == before {
            parts.push(json!({ "type": "input_text", "text": attachment_not_sent_note(att) }));
        }
    }
    parts
}

fn encode_openai_tool_output(data_dir: Option<&Path>, text: &str, res: &StoredToolResult) -> Value {
    let Some(dir) = data_dir.filter(|_| !res.media_attachments.is_empty()) else {
        return Value::String(text.to_owned());
    };
    let empty: HashMap<String, String> = HashMap::new();
    let mut parts = vec![json!({ "type": "input_text", "text": text })];
    parts.extend(encode_openai_user_attachments(
        dir,
        &empty,
        &res.media_attachments,
    ));
    Value::Array(parts)
}

fn append_anthropic_text_block(msg: &mut Value, text: &str) {
    let Some(content) = msg.get_mut("content") else {
        return;
    };
    let block = json!({ "type": "text", "text": text });
    if let Some(arr) = content.as_array_mut() {
        arr.push(block);
    } else if let Some(prev_text) = content.as_str() {
        *content = Value::Array(vec![json!({ "type": "text", "text": prev_text }), block]);
    }
}

fn anthropic_tool_result_message(
    history: &[NodeRecord],
    metas: &[ParsedTurnWireMeta],
    start: usize,
    ids: &ToolIdPlan,
    data_dir: Option<&Path>,
    has_tools: bool,
) -> (usize, Option<Value>) {
    let mut result_blocks: Vec<Value> = Vec::new();
    let mut plain_lines: Vec<String> = Vec::new();
    let mut i = start;
    while let Some(tnode) = history.get(i).filter(|n| n.role == NodeRole::Tool) {
        if let Some(res) = metas.get(i).and_then(|m| m.tool_result.as_ref()) {
            if !has_tools {
                plain_lines.push(format_plain_tool_result(
                    &res.name,
                    &tnode.content,
                    res.is_error,
                ));
            } else if let Some(wire_id) = ids.result(i) {
                let content_val =
                    encode_anthropic_tool_content(data_dir, &tnode.content, &res.media_attachments);
                let mut block = json!({
                    "type": "tool_result",
                    "tool_use_id": wire_id,
                    "content": content_val,
                });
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

/// [`build_anthropic_messages_with_refs`] with modality gating and non-tool history fallback.
pub(crate) fn build_anthropic_messages_with_opts<S: std::hash::BuildHasher>(
    history: &[NodeRecord],
    data_dir: Option<&Path>,
    remote_refs: &HashMap<String, String, S>,
    replay_ctx: Option<&ReplayContext>,
    reads: Option<crate::registry::ModalitySet>,
    has_tools: bool,
) -> Vec<Value> {
    let prep = WireHistoryPrep::new(history, 0, replay_ctx, MAX_TOOL_CALL_ID_LEN);
    let history = prep.history.as_ref();
    let mut out: Vec<Value> = Vec::with_capacity(history.len());

    let mut i = 0_usize;
    while let Some(node) = history.get(i) {
        match node.role {
            NodeRole::System => {
                i += 1;
            }
            NodeRole::User | NodeRole::CompactionSummary => {
                if crate::goal::is_goal_reminder(node)
                    && let Some(prev) = out.last_mut()
                    && prev.get("role").and_then(Value::as_str) == Some("user")
                {
                    append_anthropic_text_block(prev, &node.content);
                } else {
                    out.push(user_message_with_parts(
                        node,
                        &prep.retained_images,
                        reads,
                        data_dir,
                        "text",
                        |dir, atts| encode_anthropic_attachments_with_refs(dir, remote_refs, atts),
                    ));
                }
                i += 1;
            }
            NodeRole::Assistant => {
                let fallback_meta = ParsedTurnWireMeta::default();
                let meta = prep.metas.get(i).unwrap_or(&fallback_meta);
                let stale = prep.is_stale(i, node);
                let mut blocks: Vec<Value> = Vec::new();
                if let Some(ctx) = replay_ctx {
                    for blk in safe_reasoning_blocks_for_target(meta, ctx, stale) {
                        match blk {
                            ReasoningBlock::AnthropicThinking {
                                thinking,
                                signature,
                            } => {
                                blocks.push(json!({ "type": "thinking", "thinking": thinking, "signature": signature }));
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
                let text = assistant_text_with_handoff_and_plain_calls(
                    &node.content,
                    meta,
                    replay_ctx,
                    prep.last_asst == Some(i),
                    has_tools,
                );
                let active_calls: Vec<(&StoredToolCall, &str)> = if has_tools {
                    meta.tool_calls
                        .iter()
                        .filter_map(|c| prep.ids.call(i, &c.call_id).map(|w| (c, w)))
                        .collect()
                } else {
                    Vec::new()
                };
                if blocks.is_empty() && active_calls.is_empty() {
                    out.push(json!({ "role": "assistant", "content": text }));
                } else {
                    if !text.is_empty() {
                        blocks.push(json!({ "type": "text", "text": text }));
                    }
                    for (call, wire_id) in active_calls {
                        blocks.push(json!({
                            "type": "tool_use",
                            "id": wire_id,
                            "name": call.name,
                            "input": replay_tool_input(&call.arguments_json),
                        }));
                    }
                    if !blocks.is_empty() {
                        out.push(json!({ "role": "assistant", "content": blocks }));
                    }
                }
                i += 1;
            }
            NodeRole::Tool => {
                let (next_i, msg) = anthropic_tool_result_message(
                    history,
                    &prep.metas,
                    i,
                    &prep.ids,
                    data_dir,
                    has_tools,
                );
                if let Some(val) = msg {
                    out.push(val);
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
                blocks.push(json!({
                    "type": kind,
                    "source": { "type": "base64", "media_type": att.mime_type, "data": b64 },
                }));
            }
        } else if let Some(block) = read_attachment_as_text_block(dir, att) {
            blocks.push(json!({ "type": "text", "text": block }));
        } else {
            blocks.push(json!({
                "type": "text",
                "text": format!("[Attachment: {} ({})]", att.name, att.mime_type),
            }));
        }
        if blocks.len() == before {
            blocks.push(json!({ "type": "text", "text": attachment_not_sent_note(att) }));
        }
    }
    blocks
}

fn encode_anthropic_tool_content(
    data_dir: Option<&Path>,
    text: &str,
    media: &[StoredAttachment],
) -> Value {
    let Some(dir) = data_dir.filter(|_| !media.is_empty()) else {
        return Value::String(text.to_owned());
    };
    let empty: HashMap<String, String> = HashMap::new();
    let mut blocks = vec![json!({ "type": "text", "text": text })];
    blocks.extend(encode_anthropic_attachments_with_refs(dir, &empty, media));
    Value::Array(blocks)
}

/// Builds Custom `OpenAI`-Compatible `/chat/completions` messages with modality gating and fallback.
pub(crate) fn build_openai_compat_messages_with_opts(
    history: &[NodeRecord],
    data_dir: Option<&Path>,
    replay_ctx: Option<&ReplayContext>,
    openrouter: bool,
    reads: Option<crate::registry::ModalitySet>,
    has_tools: bool,
) -> Vec<Value> {
    let prep = WireHistoryPrep::new(history, 0, replay_ctx, OPENAI_CHAT_MAX_TOOL_CALL_ID_LEN);
    let history = prep.history.as_ref();
    let mut out = Vec::with_capacity(history.len());

    for (idx, (node, meta)) in history.iter().zip(&prep.metas).enumerate() {
        match node.role {
            NodeRole::System => {}
            NodeRole::User | NodeRole::CompactionSummary => {
                out.push(user_message_with_parts(
                    node,
                    &prep.retained_images,
                    reads,
                    data_dir,
                    "text",
                    |dir, atts| {
                        atts.iter()
                            .map(|att| {
                                if att.mime_type.starts_with("image/") {
                                    read_attachment_base64(dir, att).map_or_else(
                                        || json!({ "type": "text", "text": attachment_not_sent_note(att) }),
                                        |b64| json!({ "type": "image_url", "image_url": { "url": format!("data:{};base64,{b64}", att.mime_type) } }),
                                    )
                                } else if let Some(part) = compat_media_part(dir, att, reads, openrouter) {
                                    part
                                } else if let Some(block) = read_attachment_as_text_block(dir, att) {
                                    json!({ "type": "text", "text": block })
                                } else {
                                    json!({ "type": "text", "text": format!("[Attachment: {} ({})]", att.name, att.mime_type) })
                                }
                            })
                            .collect()
                    },
                ));
            }
            NodeRole::Assistant => {
                out.push(build_compat_assistant_message(
                    &prep, idx, node, meta, replay_ctx, openrouter, has_tools,
                ));
            }
            NodeRole::Tool => {
                if let Some(res) = meta.tool_result.as_ref() {
                    if !has_tools {
                        let txt = format_plain_tool_result(&res.name, &node.content, res.is_error);
                        out.push(json!({ "role": "user", "content": txt }));
                    } else if let Some(wire_id) = prep.ids.result(idx) {
                        out.push(json!({
                            "role": "tool",
                            "tool_call_id": wire_id,
                            "name": res.name,
                            "content": node.content,
                        }));
                    }
                }
            }
        }
    }
    out
}

fn build_compat_assistant_message(
    prep: &WireHistoryPrep<'_>,
    idx: usize,
    node: &NodeRecord,
    meta: &ParsedTurnWireMeta,
    replay_ctx: Option<&ReplayContext>,
    openrouter: bool,
    has_tools: bool,
) -> Value {
    let text = assistant_text_with_handoff_and_plain_calls(
        &node.content,
        meta,
        replay_ctx,
        prep.last_asst == Some(idx),
        has_tools,
    );
    let stale = prep.is_stale(idx, node);
    let active_calls: Vec<Value> = if has_tools {
        meta.tool_calls
            .iter()
            .filter_map(|c| prep.ids.call(idx, &c.call_id).map(|w| (c, w)))
            .map(|(c, wire_id)| {
                json!({
                    "id": wire_id,
                    "type": "function",
                    "function": {
                        "name": c.name,
                        "arguments": c.arguments_json,
                    }
                })
            })
            .collect()
    } else {
        Vec::new()
    };
    let mut msg = if active_calls.is_empty() {
        json!({ "role": "assistant", "content": text })
    } else {
        json!({
            "role": "assistant",
            "content": if text.is_empty() { Value::Null } else { Value::String(text) },
            "tool_calls": active_calls,
        })
    };
    if let Some(obj) = msg.as_object_mut() {
        if openrouter && let Some(ctx) = replay_ctx {
            let details = crate::reasoning_details::replay_for_target(meta, ctx, stale);
            if !details.is_empty() {
                obj.insert("reasoning_details".to_owned(), Value::Array(details));
            }
        } else if !openrouter && !stale {
            let allow_reasoning = if active_calls.is_empty() {
                meta.replay_reasoning_content
            } else {
                replay_ctx.is_some_and(|ctx| {
                    crate::replay_policy::can_replay_opaque_reasoning(
                        meta.origin.as_ref(),
                        ctx,
                        false,
                    )
                })
            };
            if allow_reasoning
                && let Some(reasoning_text) =
                    meta.thinking_text.as_deref().filter(|s| !s.is_empty())
            {
                obj.insert("reasoning_content".to_owned(), json!(reasoning_text));
            }
        }
    }
    msg
}

/// Audio or video as a Chat Completions part, for a model the catalog says reads it:
/// `input_audio` (`wav` and `mp3` everywhere; `OpenRouter` also takes `ogg`, `flac`, `aac`,
/// `m4a`, and `aiff`) and `OpenRouter`'s `video_url`. Anything else stays a named note.
fn compat_media_part(
    dir: &Path,
    att: &StoredAttachment,
    reads: Option<crate::registry::ModalitySet>,
    openrouter: bool,
) -> Option<Value> {
    use crate::registry::Modality;
    let reads = reads?;
    let (kind, subtype) = att.mime_type.split_once('/')?;
    match kind {
        "audio" if reads.contains(Modality::Audio) => {
            let format = match subtype {
                "wav" | "x-wav" | "wave" => "wav",
                "mpeg" | "mp3" => "mp3",
                "ogg" if openrouter => "ogg",
                "flac" | "x-flac" if openrouter => "flac",
                "aac" if openrouter => "aac",
                "mp4" | "x-m4a" if openrouter => "m4a",
                "aiff" | "x-aiff" if openrouter => "aiff",
                _ => return None,
            };
            let data = read_attachment_base64(dir, att)?;
            Some(
                json!({ "type": "input_audio", "input_audio": { "data": data, "format": format } }),
            )
        }
        "video" if openrouter && reads.contains(Modality::Video) => {
            let data = read_attachment_base64(dir, att)?;
            Some(json!({
                "type": "video_url",
                "video_url": { "url": format!("data:{};base64,{data}", att.mime_type) },
            }))
        }
        _ => None,
    }
}

pub(crate) use crate::computer_use::{append_transient_images, append_transient_images_gemini_gc};

#[cfg(test)]
#[path = "wire_history_tests.rs"]
mod tests;
