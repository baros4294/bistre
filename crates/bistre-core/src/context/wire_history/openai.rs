//! `OpenAI` Responses API (`v1/responses`) and `OpenAI`-compatible `/chat/completions`
//! wire-history builders.

use std::collections::HashMap;
use std::path::Path;

use bistre_protocol::{NodeRecord, NodeRole, StoredAttachment};
use serde_json::{Value, json};

use super::{
    encode_tool_media_output, format_plain_tool_result, prepare_tool_result_media,
    prepend_omitted_notes, user_message_with_parts,
};
use crate::attachments::{
    attachment_not_sent_note, is_office_document, is_text_like, read_attachment_as_text_block,
    read_attachment_base64,
};
use crate::context::parsed_history::{WireHistoryPrep, assistant_text_with_calls};
use crate::replay_policy::{ReasoningBlock, ReplayContext, safe_reasoning_blocks_for_target};
use crate::tool_call_ids::{MAX_TOOL_CALL_ID_LEN, OPENAI_CHAT_MAX_TOOL_CALL_ID_LEN};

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
            NodeRole::System if crate::replay_policy::is_branch_fold_record(node) => {
                out.push(json!({
                    "role": "user",
                    "content": [{ "type": "input_text", "text": node.content }],
                }));
            }
            NodeRole::System | NodeRole::Unknown => {}
            NodeRole::User => {
                out.push(user_message_with_parts(
                    (node, meta),
                    &prep.retained_images,
                    reads,
                    data_dir,
                    "input_text",
                    |dir, atts| encode_openai_user_attachments(dir, remote_refs, atts),
                ));
            }
            NodeRole::Assistant => {
                push_openai_responses_assistant_items(&mut out, &prep, idx, replay_ctx, has_tools);
            }
            NodeRole::Tool => {
                if let Some(res) = meta.tool_result.as_ref() {
                    if !has_tools {
                        let txt = format_plain_tool_result(&res.name, &node.content, res.is_error);
                        out.push(json!({ "role": "user", "content": txt }));
                    } else if let Some(wire_id) = prep.ids.result(idx) {
                        let (text, media) = prepare_tool_result_media(
                            node,
                            &res.media_attachments,
                            &prep.retained_images,
                            reads,
                            data_dir,
                        );
                        let output_val = encode_tool_media_output(
                            data_dir,
                            &text,
                            "input_text",
                            &media,
                            encode_openai_user_attachments,
                        );
                        out.push(json!({ "type": "function_call_output", "call_id": wire_id, "output": output_val }));
                    }
                }
            }
        }
    }
    out
}

fn push_openai_responses_assistant_items(
    out: &mut Vec<Value>,
    prep: &WireHistoryPrep<'_>,
    idx: usize,
    replay_ctx: Option<&ReplayContext>,
    has_tools: bool,
) {
    let Some((node, meta)) = prep.turn(idx) else {
        return;
    };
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
                let mut item = json!({ "type": "reasoning", "summary": summary, "encrypted_content": encrypted_content });
                if !id.is_empty()
                    && let Some(obj) = item.as_object_mut()
                {
                    obj.insert("id".to_owned(), Value::String(id));
                }
                out.push(item);
            }
        }
    }
    let content = assistant_text_with_calls(
        &node.content,
        meta,
        replay_ctx,
        prep.last_asst == Some(idx),
        has_tools,
    );
    if !content.is_empty() || !has_tools || meta.tool_calls.is_empty() {
        out.push(json!({ "role": "assistant", "content": content }));
    }
    if has_tools {
        for call in &meta.tool_calls {
            if let Some(wire_id) = prep.ids.call(idx, &call.call_id) {
                // The documented status the API returned it with.
                out.push(json!({ "type": "function_call", "call_id": wire_id, "name": call.name, "arguments": call.arguments_json, "status": "completed" }));
            }
        }
    }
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
                parts.push(json!({ "type": "input_image", "image_url": format!("data:{};base64,{b64}", att.mime_type) }));
            }
        } else if let Some(sub) = att.mime_type.strip_prefix("audio/") {
            if let Some(format) = audio_format(sub, false)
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
                parts.push(json!({ "type": "input_file", "filename": att.name, "file_data": format!("data:{};base64,{b64}", att.mime_type) }));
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
            NodeRole::System if crate::replay_policy::is_branch_fold_record(node) => {
                out.push(json!({ "role": "user", "content": node.content }));
            }
            NodeRole::System | NodeRole::Unknown => {}
            NodeRole::User => {
                out.push(user_message_with_parts(
                    (node, meta),
                    &prep.retained_images,
                    reads,
                    data_dir,
                    "text",
                    |dir, atts| encode_compat_user_attachments(dir, atts, reads, openrouter),
                ));
            }
            NodeRole::Assistant => out.extend(build_compat_assistant_message(
                &prep, idx, replay_ctx, openrouter, has_tools,
            )),
            NodeRole::Tool => {
                if let Some(res) = meta.tool_result.as_ref() {
                    if !has_tools {
                        let txt = format_plain_tool_result(&res.name, &node.content, res.is_error);
                        out.push(json!({ "role": "user", "content": txt }));
                    } else if let Some(wire_id) = prep.ids.result(idx) {
                        let (text, media) = prepare_tool_result_media(
                            node,
                            &res.media_attachments,
                            &prep.retained_images,
                            reads,
                            data_dir,
                        );
                        let unsupported_notes: Vec<String> = media
                            .iter()
                            .map(|att| {
                                format!(
                                    "[Attachment omitted: tool result media not supported in chat completions ({})]",
                                    att.name
                                )
                            })
                            .collect();
                        let content = prepend_omitted_notes(&unsupported_notes, text);
                        out.push(json!({ "role": "tool", "tool_call_id": wire_id, "name": res.name, "content": content }));
                    }
                }
            }
        }
    }
    out
}

fn encode_compat_user_attachments(
    dir: &Path,
    atts: &[StoredAttachment],
    reads: Option<crate::registry::ModalitySet>,
    openrouter: bool,
) -> Vec<Value> {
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
}

fn build_compat_assistant_message(
    prep: &WireHistoryPrep<'_>,
    idx: usize,
    replay_ctx: Option<&ReplayContext>,
    openrouter: bool,
    has_tools: bool,
) -> Option<Value> {
    let (node, meta) = prep.turn(idx)?;
    let text = assistant_text_with_calls(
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
            .filter_map(|c| {
                let wire_id = prep.ids.call(idx, &c.call_id)?;
                Some(json!({ "id": wire_id, "type": "function", "function": { "name": c.name, "arguments": c.arguments_json } }))
            })
            .collect()
    } else {
        Vec::new()
    };
    let mut msg = if active_calls.is_empty() {
        json!({ "role": "assistant", "content": text })
    } else {
        let content = if text.is_empty() {
            Value::Null
        } else {
            Value::String(text)
        };
        json!({ "role": "assistant", "content": content, "tool_calls": active_calls })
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
    Some(msg)
}

fn audio_format(subtype: &str, openrouter: bool) -> Option<&'static str> {
    match subtype {
        "wav" | "x-wav" | "wave" => Some("wav"),
        "mpeg" | "mp3" => Some("mp3"),
        "ogg" if openrouter => Some("ogg"),
        "flac" | "x-flac" if openrouter => Some("flac"),
        "aac" if openrouter => Some("aac"),
        "mp4" | "x-m4a" if openrouter => Some("m4a"),
        "aiff" | "x-aiff" if openrouter => Some("aiff"),
        _ => None,
    }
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
            let format = audio_format(subtype, openrouter)?;
            let data = read_attachment_base64(dir, att)?;
            Some(
                json!({ "type": "input_audio", "input_audio": { "data": data, "format": format } }),
            )
        }
        "video" if openrouter && reads.contains(Modality::Video) => {
            let data = read_attachment_base64(dir, att)?;
            Some(
                json!({ "type": "video_url", "video_url": { "url": format!("data:{};base64,{data}", att.mime_type) } }),
            )
        }
        _ => None,
    }
}
