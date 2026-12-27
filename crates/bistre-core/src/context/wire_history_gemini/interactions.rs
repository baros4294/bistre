//! Google Gemini Interactions API (`/v1beta/interactions`) wire-history builder and
//! step-list / turn-list format converters.

use std::collections::{HashMap, HashSet};
use std::path::Path;

use bistre_protocol::{NodeRecord, NodeRole, StoredAttachment};
use serde_json::{Value, json};

use crate::attachments::{
    attachment_not_sent_note, is_office_document, is_text_like, read_attachment_as_text_block,
    read_attachment_base64,
};
use crate::context::parsed_history::{WireHistoryPrep, assistant_text_with_calls};
use crate::replay_policy::{
    ReasoningBlock, ReplayContext, can_replay_gemini_thought, gemini_function_call_signature,
    safe_reasoning_blocks_for_target,
};
use crate::tool_call_ids::MAX_TOOL_CALL_ID_LEN;
use crate::wire_history::{
    format_plain_tool_result, prepare_tool_result_media, prepare_user_turn_attachments,
    replay_tool_input,
};

fn text_step(kind: &str, text: &str) -> Value {
    json!({ "type": kind, "content": [{ "type": "text", "text": text }] })
}

/// Builds Google Gemini Interactions API (`/v1beta/interactions`) input items with modality gating.
pub(crate) fn build_gemini_interactions_input_with_opts<S: std::hash::BuildHasher>(
    history: &[NodeRecord],
    data_dir: Option<&Path>,
    gemini_uris: &HashMap<String, String, S>,
    chain_skip: usize,
    has_tools: bool,
    options: &crate::providers::StreamRequestOptions<'_>,
) -> Vec<Value> {
    let prep = WireHistoryPrep::new(
        history,
        chain_skip,
        options.replay_ctx,
        MAX_TOOL_CALL_ID_LEN,
    );
    let history = prep.history.as_ref();
    let mut out: Vec<Value> = Vec::with_capacity(history.len());

    // As in the `OpenAI` builder, chained requests send only the new items.
    for (idx, (node, meta)) in history
        .iter()
        .zip(&prep.metas)
        .enumerate()
        .skip(prep.chain_skip)
    {
        match node.role {
            NodeRole::System if crate::replay_policy::is_branch_fold_record(node) => {
                out.push(text_step("user_input", &node.content));
            }
            NodeRole::System | NodeRole::Unknown => {}
            NodeRole::User => {
                let (text, atts) = prepare_user_turn_attachments(
                    node,
                    meta,
                    &prep.retained_images,
                    options.reads,
                    data_dir,
                    None,
                );
                let mut parts = encode_gemini_interactions_atts(data_dir, gemini_uris, &atts);
                if !text.is_empty() || parts.is_empty() {
                    parts.push(json!({ "type": "text", "text": text }));
                }
                out.push(json!({ "type": "user_input", "content": parts }));
            }
            NodeRole::Assistant => push_gemini_interactions_assistant_steps(
                &mut out,
                &prep,
                idx,
                options.replay_ctx,
                has_tools,
            ),
            NodeRole::Tool => {
                if let Some(res) = meta.tool_result.as_ref() {
                    if !has_tools {
                        let txt = format_plain_tool_result(&res.name, &node.content, res.is_error);
                        out.push(text_step("user_input", &txt));
                    } else if let Some(wire_id) = prep.ids.result(idx) {
                        let (text, atts) = prepare_tool_result_media(
                            node,
                            &res.media_attachments,
                            &prep.retained_images,
                            options.reads,
                            data_dir,
                        );
                        out.push(json!({ "type": "function_result", "call_id": wire_id, "name": res.name, "is_error": res.is_error, "result": text }));
                        let media = encode_gemini_interactions_atts(data_dir, gemini_uris, &atts);
                        if !media.is_empty() {
                            out.push(json!({ "type": "user_input", "content": media }));
                        }
                    }
                }
            }
        }
    }
    out
}

fn push_gemini_interactions_assistant_steps(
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
    let before_len = out.len();
    let mut emitted_sigs: HashSet<String> = HashSet::new();
    if let Some(ctx) = replay_ctx {
        // Official Gemini Interactions stateless docs: resend prior Gemini `thought` steps even
        // when switching models on the same Gemini provider; the backend manages compatibility.
        let blocks = if can_replay_gemini_thought(meta.origin.as_ref(), ctx, stale) {
            meta.reasoning_blocks.clone()
        } else {
            safe_reasoning_blocks_for_target(meta, ctx, stale)
        };
        for blk in blocks {
            if let ReasoningBlock::GeminiThought {
                text,
                signature: Some(sig),
            } = blk
                && !sig.is_empty()
            {
                emitted_sigs.insert(sig.clone());
                let mut thought = json!({ "type": "thought", "signature": sig });
                if !text.trim().is_empty()
                    && let Some(obj) = thought.as_object_mut()
                {
                    obj.insert(
                        "summary".to_owned(),
                        json!([{ "type": "text", "text": text }]),
                    );
                }
                out.push(thought);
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
    if !text.is_empty() {
        out.push(text_step("model_output", &text));
    }
    if has_tools {
        for call in &meta.tool_calls {
            if let Some(wire_id) = prep.ids.call(idx, &call.call_id) {
                let args_val = replay_tool_input(&call.arguments_json);
                // Interactions `function_call` has no `thought_signature` field; verified
                // signatures travel on a preceding `thought` step instead.
                if let Some(ctx) = replay_ctx {
                    let sig =
                        gemini_function_call_signature(call, meta.origin.as_ref(), ctx, stale);
                    if sig != crate::replay_policy::GEMINI_THOUGHT_SIGNATURE_BYPASS
                        && emitted_sigs.insert(sig.to_owned())
                    {
                        out.push(json!({ "type": "thought", "signature": sig }));
                    }
                }
                out.push(json!({ "type": "function_call", "id": wire_id, "name": call.name, "arguments": args_val }));
            }
        }
    }
    if out.len() == before_len && !node.content.is_empty() {
        out.push(text_step("model_output", &node.content));
    }
}

/// Converts a Gemini Interactions `turn_list` (`[{role, content}]`) into a steps-based
/// `step_list` (`user_input`, `thought`, `function_call`, `function_result`, `model_output`).
/// Returns `false` if `input` is already step-formatted or empty.
pub(crate) fn convert_gemini_turn_list_to_step_list(input: &mut Vec<Value>) -> bool {
    let has_turns = input
        .iter()
        .any(|item| item.get("role").is_some() && item.get("type").is_none());
    if !has_turns {
        return false;
    }
    let mut steps: Vec<Value> = Vec::with_capacity(input.len());
    for item in input.drain(..) {
        let Some(role) = item.get("role").and_then(Value::as_str) else {
            steps.push(item);
            continue;
        };
        let parts = item
            .get("content")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        let (wrapper, is_standalone): (&str, fn(&str) -> bool) = if role == "model" {
            ("model_output", |k| matches!(k, "thought" | "function_call"))
        } else {
            ("user_input", |k| k == "function_result")
        };
        let mut pending: Vec<Value> = Vec::new();
        for part in parts {
            let kind = part.get("type").and_then(Value::as_str).unwrap_or("");
            if is_standalone(kind) {
                if !pending.is_empty() {
                    steps
                        .push(json!({ "type": wrapper, "content": core::mem::take(&mut pending) }));
                }
                steps.push(part);
            } else {
                pending.push(part);
            }
        }
        if !pending.is_empty() {
            steps.push(json!({ "type": wrapper, "content": pending }));
        }
    }
    *input = steps;
    true
}

/// Reverse compatibility helper: converts a steps-based `step_list` back into legacy `turn_list`
/// (`[{role, content}]`) only when an older proxy explicitly rejects `step_list` for `turn_list`.
/// Returns `false` if `input` is already turn-formatted or empty.
pub(crate) fn convert_gemini_step_list_to_turn_list(input: &mut Vec<Value>) -> bool {
    let has_steps = input
        .iter()
        .any(|item| item.get("type").is_some() && item.get("role").is_none());
    if !has_steps {
        return false;
    }
    let mut turns: Vec<Value> = Vec::with_capacity(input.len());
    let mut cur_role: Option<&'static str> = None;
    let mut cur_parts: Vec<Value> = Vec::new();
    let flush = |turns: &mut Vec<Value>,
                 cur_role: &mut Option<&'static str>,
                 cur_parts: &mut Vec<Value>| {
        if let Some(role) = cur_role.take()
            && !cur_parts.is_empty()
        {
            turns.push(json!({ "role": role, "content": core::mem::take(cur_parts) }));
        }
    };
    for item in input.drain(..) {
        if item.get("role").is_some() && item.get("type").is_none() {
            flush(&mut turns, &mut cur_role, &mut cur_parts);
            turns.push(item);
            continue;
        }
        let kind = item.get("type").and_then(Value::as_str).unwrap_or("");
        let target_role = match kind {
            "thought" | "function_call" | "model_output" => "model",
            _ => "user",
        };
        if cur_role != Some(target_role) {
            flush(&mut turns, &mut cur_role, &mut cur_parts);
            cur_role = Some(target_role);
        }
        match kind {
            "user_input" | "model_output" => {
                if let Some(parts) = item.get("content").and_then(Value::as_array) {
                    cur_parts.extend(parts.iter().cloned());
                } else if let Some(text) = item.get("text").and_then(Value::as_str) {
                    cur_parts.push(json!({ "type": "text", "text": text }));
                }
            }
            _ => cur_parts.push(item),
        }
    }
    flush(&mut turns, &mut cur_role, &mut cur_parts);
    *input = turns;
    true
}

fn encode_gemini_interactions_atts<S: std::hash::BuildHasher>(
    data_dir: Option<&Path>,
    gemini_uris: &HashMap<String, String, S>,
    atts: &[StoredAttachment],
) -> Vec<Value> {
    let mut parts = Vec::new();
    let Some(dir) = data_dir else {
        return parts;
    };
    for att in atts {
        let before = parts.len();
        let block_type = att
            .mime_type
            .split_once('/')
            .map(|(k, _)| k)
            .filter(|k| matches!(*k, "image" | "audio" | "video"))
            .unwrap_or("document");
        if is_office_document(&att.mime_type, &att.name) || is_text_like(&att.mime_type, &att.name)
        {
            if let Some(block) = read_attachment_as_text_block(dir, att) {
                parts.push(json!({ "type": "text", "text": block }));
            }
        } else if let Some(uri) = gemini_uris.get(&att.blake3_hex) {
            parts.push(json!({ "type": block_type, "uri": uri, "mime_type": att.mime_type }));
        } else if let Some(b64) = read_attachment_base64(dir, att) {
            parts.push(json!({ "type": block_type, "data": b64, "mime_type": att.mime_type }));
        } else if let Some(block) = read_attachment_as_text_block(dir, att) {
            parts.push(json!({ "type": "text", "text": block }));
        }
        if parts.len() == before {
            parts.push(json!({ "type": "text", "text": attachment_not_sent_note(att) }));
        }
    }
    parts
}
