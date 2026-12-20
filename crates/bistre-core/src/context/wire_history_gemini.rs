//! Google Gemini history serialization (split out of `wire_history.rs`): Interactions API
//! turns and classic `generateContent` contents, with verified thought signatures (or the
//! documented bypass) on function calls.

use std::collections::{HashMap, HashSet};
use std::path::Path;

use bistre_protocol::{NodeRecord, NodeRole, StoredAttachment};
use serde_json::{Value, json};

use crate::attachments::{
    attachment_not_sent_note, is_office_document, is_text_like, parse_node_attachments,
    read_attachment_as_text_block, read_attachment_base64,
};
use crate::replay_policy::{
    ReasoningBlock, ReplayContext, can_replay_gemini_thought,
    cross_provider_reasoning_handoff_for_node, gemini_function_call_signature,
    latest_compaction_ms, latest_foreign_turn_index, made_before_compaction, parse_turn_wire_meta,
    safe_reasoning_blocks_for_target,
};
use crate::tool_call_ids::ToolIdPlan;
use crate::wire_history::{
    MAX_REPLAYED_IMAGE_TURNS, filter_attachments_for_reads, format_plain_tool_calls,
    format_plain_tool_result, latest_assistant_index, prepend_omitted_notes, replay_tool_input,
    retain_turn_attachments, user_text_with_summary_prefix,
};

/// Builds Google Gemini Interactions API (`/v1beta/interactions`) input in the native steps-based
/// `step_list` format (`user_input`, `thought`, `function_call`, `function_result`, `model_output`)
/// with Files API URIs and verified thought signatures.
#[cfg(test)]
pub(crate) fn build_gemini_interactions_input_with_ctx<S: std::hash::BuildHasher>(
    history: &[NodeRecord],
    data_dir: Option<&Path>,
    gemini_uris: &HashMap<String, String, S>,
    replay_ctx: Option<&ReplayContext>,
    chain_skip: usize,
) -> Vec<Value> {
    build_gemini_interactions_input_with_opts(
        history,
        data_dir,
        gemini_uris,
        replay_ctx,
        chain_skip,
        None,
        true,
    )
}

/// [`build_gemini_interactions_input_with_ctx`] with modality gating and non-tool history fallback.
pub(crate) fn build_gemini_interactions_input_with_opts<S: std::hash::BuildHasher>(
    history: &[NodeRecord],
    data_dir: Option<&Path>,
    gemini_uris: &HashMap<String, String, S>,
    replay_ctx: Option<&ReplayContext>,
    chain_skip: usize,
    reads: Option<crate::registry::ModalitySet>,
    has_tools: bool,
) -> Vec<Value> {
    let (history_cow, chain_skip) =
        crate::engine::continuation_segments::expand_continuation_segments_with_skip(
            history, chain_skip,
        );
    let history = history_cow.as_ref();
    let compaction_at = latest_compaction_ms(history);
    let foreign_idx = replay_ctx.and_then(|ctx| latest_foreign_turn_index(history, ctx));
    let ids = ToolIdPlan::new(history);
    let last_asst = latest_assistant_index(history);
    let retained_images =
        crate::compaction::plan_image_retention(history, MAX_REPLAYED_IMAGE_TURNS);
    let mut out: Vec<Value> = Vec::with_capacity(history.len());

    // As in the `OpenAI` builder, chained requests send only the new items.
    for (idx, node) in history.iter().enumerate().skip(chain_skip) {
        match node.role {
            NodeRole::System => {}
            NodeRole::User | NodeRole::CompactionSummary => {
                let raw_atts = parse_node_attachments(node.provider_meta_json.as_deref());
                let (atts, mut omitted) =
                    retain_turn_attachments(&node.id, &retained_images, raw_atts);
                let (atts, mod_notes) = filter_attachments_for_reads(atts, reads, data_dir);
                omitted.extend(mod_notes);
                let text = prepend_omitted_notes(&omitted, user_text_with_summary_prefix(node));
                let mut parts = encode_gemini_interactions_atts(data_dir, gemini_uris, &atts);
                if !text.is_empty() || parts.is_empty() {
                    parts.push(json!({ "type": "text", "text": text }));
                }
                out.push(json!({ "type": "user_input", "content": parts }));
            }
            NodeRole::Assistant => {
                push_gemini_interactions_assistant_steps(
                    &mut out,
                    node,
                    idx,
                    &ids,
                    replay_ctx,
                    compaction_at,
                    foreign_idx,
                    last_asst == Some(idx),
                    has_tools,
                );
            }
            NodeRole::Tool => {
                let meta = parse_turn_wire_meta(node.provider_meta_json.as_deref());
                if let Some(res) = meta.tool_result {
                    if !has_tools {
                        let txt = format_plain_tool_result(&res.name, &node.content, res.is_error);
                        out.push(json!({
                            "type": "user_input",
                            "content": [{ "type": "text", "text": txt }],
                        }));
                    } else if let Some(wire_id) = ids.result(idx) {
                        out.push(json!({
                            "type": "function_result",
                            "call_id": wire_id,
                            "name": res.name,
                            "is_error": res.is_error,
                            "result": node.content,
                        }));
                        let media = encode_gemini_interactions_atts(
                            data_dir,
                            gemini_uris,
                            &res.media_attachments,
                        );
                        if !media.is_empty() {
                            out.push(json!({
                                "type": "user_input",
                                "content": media,
                            }));
                        }
                    }
                }
            }
        }
    }
    out
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit replay context and tool-availability flags for Gemini Interactions step assembly."
)]
fn push_gemini_interactions_assistant_steps(
    out: &mut Vec<Value>,
    node: &NodeRecord,
    idx: usize,
    ids: &ToolIdPlan,
    replay_ctx: Option<&ReplayContext>,
    compaction_at: Option<i64>,
    foreign_idx: Option<usize>,
    is_last_assistant: bool,
    has_tools: bool,
) {
    let meta = parse_turn_wire_meta(node.provider_meta_json.as_deref());
    let stale =
        made_before_compaction(compaction_at, node) || foreign_idx.is_some_and(|fi| idx <= fi);
    let before_len = out.len();
    let mut emitted_sigs: HashSet<String> = HashSet::new();
    if let Some(ctx) = replay_ctx {
        // Official Gemini Interactions stateless docs: resend prior Gemini `thought` steps even
        // when switching models on the same Gemini provider; the backend manages compatibility.
        let blocks = if can_replay_gemini_thought(meta.origin.as_ref(), ctx, stale) {
            meta.reasoning_blocks.clone()
        } else {
            safe_reasoning_blocks_for_target(&meta, ctx, stale)
        };
        for blk in blocks {
            if let ReasoningBlock::GeminiThought {
                text,
                signature: Some(sig),
            } = blk
                && !sig.is_empty()
            {
                emitted_sigs.insert(sig.clone());
                let mut thought_obj = serde_json::Map::new();
                thought_obj.insert("type".to_owned(), json!("thought"));
                if !text.trim().is_empty() {
                    thought_obj.insert(
                        "summary".to_owned(),
                        json!([{ "type": "text", "text": text }]),
                    );
                }
                thought_obj.insert("signature".to_owned(), json!(sig));
                out.push(Value::Object(thought_obj));
            }
        }
    }
    let mut text = node.content.clone();
    if let Some(ctx) = replay_ctx
        && let Some(handoff) =
            cross_provider_reasoning_handoff_for_node(&meta, ctx, is_last_assistant)
    {
        text = format!("[Prior reasoning summary]\n{handoff}\n\n{text}");
    }
    if !has_tools && !meta.tool_calls.is_empty() {
        let calls_txt = format_plain_tool_calls(&meta.tool_calls);
        text = if text.is_empty() {
            calls_txt
        } else {
            format!("{text}\n\n{calls_txt}")
        };
    }
    if !text.is_empty() {
        out.push(json!({
            "type": "model_output",
            "content": [{ "type": "text", "text": text }],
        }));
    }
    if has_tools {
        for call in &meta.tool_calls {
            if let Some(wire_id) = ids.call(idx, &call.call_id) {
                let args_val = replay_tool_input(&call.arguments_json);
                // Interactions `function_call` has no `thought_signature` field; verified
                // signatures travel on a preceding `thought` step instead.
                if let Some(ctx) = replay_ctx {
                    let sig =
                        gemini_function_call_signature(call, meta.origin.as_ref(), ctx, stale);
                    if sig != crate::replay_policy::GEMINI_THOUGHT_SIGNATURE_BYPASS
                        && emitted_sigs.insert(sig.to_owned())
                    {
                        out.push(json!({
                            "type": "thought",
                            "signature": sig,
                        }));
                    }
                }
                out.push(json!({
                    "type": "function_call",
                    "id": wire_id,
                    "name": call.name,
                    "arguments": args_val,
                }));
            }
        }
    }
    if out.len() == before_len && !node.content.is_empty() {
        out.push(json!({
            "type": "model_output",
            "content": [{ "type": "text", "text": node.content }],
        }));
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
        if role == "model" {
            let mut pending_out: Vec<Value> = Vec::new();
            for part in parts {
                let kind = part.get("type").and_then(Value::as_str).unwrap_or("");
                if matches!(kind, "thought" | "function_call") {
                    if !pending_out.is_empty() {
                        steps.push(json!({
                            "type": "model_output",
                            "content": core::mem::take(&mut pending_out),
                        }));
                    }
                    steps.push(part);
                } else {
                    pending_out.push(part);
                }
            }
            if !pending_out.is_empty() {
                steps.push(json!({
                    "type": "model_output",
                    "content": pending_out,
                }));
            }
        } else {
            let mut pending_in: Vec<Value> = Vec::new();
            for part in parts {
                if part.get("type").and_then(Value::as_str) == Some("function_result") {
                    if !pending_in.is_empty() {
                        steps.push(json!({
                            "type": "user_input",
                            "content": core::mem::take(&mut pending_in),
                        }));
                    }
                    steps.push(part);
                } else {
                    pending_in.push(part);
                }
            }
            if !pending_in.is_empty() {
                steps.push(json!({
                    "type": "user_input",
                    "content": pending_in,
                }));
            }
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
            turns.push(json!({
                "role": role,
                "content": core::mem::take(cur_parts),
            }));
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
        let block_type = if att.mime_type.starts_with("image/") {
            "image"
        } else if att.mime_type.starts_with("audio/") {
            "audio"
        } else if att.mime_type.starts_with("video/") {
            "video"
        } else {
            "document"
        };
        if is_office_document(&att.mime_type, &att.name) || is_text_like(&att.mime_type, &att.name)
        {
            // Gemini rejects Office MIME types; text and Office files always go as text
            // (Office through the pure-Rust ZIP+XML extraction).
            if let Some(block) = read_attachment_as_text_block(dir, att) {
                parts.push(json!({ "type": "text", "text": block }));
            }
        } else if let Some(uri) = gemini_uris.get(&att.blake3_hex) {
            parts.push(json!({
                "type": block_type,
                "uri": uri,
                "mime_type": att.mime_type,
            }));
        } else if let Some(b64) = read_attachment_base64(dir, att) {
            parts.push(json!({
                "type": block_type,
                "data": b64,
                "mime_type": att.mime_type,
            }));
        } else if let Some(block) = read_attachment_as_text_block(dir, att) {
            parts.push(json!({ "type": "text", "text": block }));
        }
        // Never a silent drop.
        if parts.len() == before {
            parts.push(json!({ "type": "text", "text": attachment_not_sent_note(att) }));
        }
    }
    parts
}

/// A reply's `functionCall` parts, in order. The first call of a turn always carries a
/// signature (its own, or the documented bypass); later parallel calls only their own.
fn set_json_str(val: &mut Value, key: &str, text: String) {
    if let Some(obj) = val.as_object_mut() {
        obj.insert(key.to_owned(), Value::String(text));
    }
}

fn push_gemini_calls(
    parts: &mut Vec<Value>,
    meta: &crate::replay_policy::ParsedTurnWireMeta,
    ids: &ToolIdPlan,
    idx: usize,
    replay_ctx: Option<&ReplayContext>,
    stale: bool,
) {
    let mut first_call = true;
    for call in &meta.tool_calls {
        if let Some(wire_id) = ids.call(idx, &call.call_id) {
            let args_val = replay_tool_input(&call.arguments_json);
            let sig = replay_ctx.map_or(
                crate::replay_policy::GEMINI_THOUGHT_SIGNATURE_BYPASS,
                |ctx| gemini_function_call_signature(call, meta.origin.as_ref(), ctx, stale),
            );
            let mut part = json!({
                "functionCall": { "id": wire_id, "name": call.name, "args": args_val },
            });
            if first_call || sig != crate::replay_policy::GEMINI_THOUGHT_SIGNATURE_BYPASS {
                set_json_str(&mut part, "thoughtSignature", sig.to_owned());
            }
            first_call = false;
            parts.push(part);
        }
    }
}

/// Each reply whose pictures go back as its own parts: the pictures' paths and their parts,
/// each with its `thoughtSignature`. Only when the target may replay this reply's signatures,
/// every picture has one, and the reply is among the turns whose images are kept; any other
/// reply's pictures ride on the next user message (`carry_generated_media`).
fn own_pictures<S: std::hash::BuildHasher>(
    history: &[NodeRecord],
    data_dir: Option<&Path>,
    gemini_uris: &HashMap<String, String, S>,
    replay_ctx: Option<&ReplayContext>,
    compaction_at: Option<i64>,
    foreign_idx: Option<usize>,
    retained_images: &HashSet<String>,
) -> HashMap<usize, (Vec<String>, Vec<Value>)> {
    let mut out = HashMap::new();
    let Some(ctx) = replay_ctx else { return out };
    for (idx, node) in history.iter().enumerate() {
        if node.role != NodeRole::Assistant || !retained_images.contains(&node.id) {
            continue;
        }
        let meta = parse_turn_wire_meta(node.provider_meta_json.as_deref());
        let stale =
            made_before_compaction(compaction_at, node) || foreign_idx.is_some_and(|fi| idx <= fi);
        let Some(signatures) = safe_reasoning_blocks_for_target(&meta, ctx, stale)
            .into_iter()
            .find_map(|b| match b {
                ReasoningBlock::GeminiPictureSignatures { signatures } => Some(signatures),
                _ => None,
            })
        else {
            continue;
        };
        let made: Vec<StoredAttachment> =
            parse_node_attachments(node.provider_meta_json.as_deref())
                .into_iter()
                .filter(|a| a.mime_type.starts_with("image/"))
                .collect();
        if made.len() != signatures.len() {
            continue;
        }
        let mut parts = encode_gemini_generate_atts(data_dir, gemini_uris, &made);
        if parts.len() != made.len()
            || !parts
                .iter()
                .all(|p| p.get("inline_data").is_some() || p.get("file_data").is_some())
        {
            continue;
        }
        for (part, signature) in parts.iter_mut().zip(signatures) {
            set_json_str(part, "thoughtSignature", signature);
        }
        out.insert(
            idx,
            (made.into_iter().map(|a| a.blob_rel_path).collect(), parts),
        );
    }
    out
}

/// Builds Google Gemini `generateContent` (`contents`) turns with `file_data`, `inline_data`,
/// verified `thoughtSignature`, and `functionCall` / `functionResponse`.
#[cfg(test)]
pub(crate) fn build_gemini_generate_contents_with_ctx<S: std::hash::BuildHasher>(
    history: &[NodeRecord],
    data_dir: Option<&Path>,
    gemini_uris: &HashMap<String, String, S>,
    replay_ctx: Option<&ReplayContext>,
) -> Vec<Value> {
    build_gemini_generate_contents_with_opts(history, data_dir, gemini_uris, replay_ctx, None, true)
}

/// [`build_gemini_generate_contents_with_ctx`] with modality gating and non-tool history fallback.
pub(crate) fn build_gemini_generate_contents_with_opts<S: std::hash::BuildHasher>(
    history: &[NodeRecord],
    data_dir: Option<&Path>,
    gemini_uris: &HashMap<String, String, S>,
    replay_ctx: Option<&ReplayContext>,
    reads: Option<crate::registry::ModalitySet>,
    has_tools: bool,
) -> Vec<Value> {
    let (history_cow, _) =
        crate::engine::continuation_segments::expand_continuation_segments_with_skip(history, 0);
    let history = history_cow.as_ref();
    let compaction_at = latest_compaction_ms(history);
    let foreign_idx = replay_ctx.and_then(|ctx| latest_foreign_turn_index(history, ctx));
    let ids = ToolIdPlan::new(history);
    let last_asst = latest_assistant_index(history);
    let retained_images =
        crate::compaction::plan_image_retention(history, MAX_REPLAYED_IMAGE_TURNS);
    let mut pictures = own_pictures(
        history,
        data_dir,
        gemini_uris,
        replay_ctx,
        compaction_at,
        foreign_idx,
        &retained_images,
    );
    let resent: HashSet<String> = pictures
        .values()
        .flat_map(|(paths, _)| paths.iter().cloned())
        .collect();
    let mut out: Vec<Value> = Vec::with_capacity(history.len());

    for (idx, node) in history.iter().enumerate() {
        match node.role {
            NodeRole::System => {}
            NodeRole::User | NodeRole::CompactionSummary => {
                if crate::goal::is_goal_reminder(node)
                    && let Some(prev) = out.last_mut()
                    && prev.get("role").and_then(Value::as_str) == Some("user")
                    && let Some(parts) = prev.get_mut("parts").and_then(Value::as_array_mut)
                {
                    parts.push(json!({ "text": node.content }));
                    continue;
                }
                let mut raw_atts = parse_node_attachments(node.provider_meta_json.as_deref());
                // A picture its reply sends back is not sent twice.
                raw_atts.retain(|a| !resent.contains(&a.blob_rel_path));
                let (atts, mut omitted) =
                    retain_turn_attachments(&node.id, &retained_images, raw_atts);
                let (atts, mod_notes) = filter_attachments_for_reads(atts, reads, data_dir);
                omitted.extend(mod_notes);
                let text = prepend_omitted_notes(&omitted, user_text_with_summary_prefix(node));
                let mut parts = encode_gemini_generate_atts(data_dir, gemini_uris, &atts);
                parts.push(json!({ "text": text }));
                out.push(json!({ "role": "user", "parts": parts }));
            }
            NodeRole::Assistant => {
                let meta = parse_turn_wire_meta(node.provider_meta_json.as_deref());
                let stale = made_before_compaction(compaction_at, node)
                    || foreign_idx.is_some_and(|fi| idx <= fi);
                let mut parts: Vec<Value> = Vec::new();
                let mut text_sig: Option<String> = None;
                if let Some(ctx) = replay_ctx {
                    for blk in safe_reasoning_blocks_for_target(&meta, ctx, stale) {
                        match blk {
                            ReasoningBlock::GeminiThought {
                                text,
                                signature: Some(sig),
                            } => parts.push(json!({
                                "thought": true,
                                "text": text,
                                "thoughtSignature": sig,
                            })),
                            ReasoningBlock::GeminiTextSignature { signature } => {
                                text_sig = Some(signature);
                            }
                            _ => {}
                        }
                    }
                }
                let mut text = node.content.clone();
                if let Some(ctx) = replay_ctx
                    && let Some(handoff) = cross_provider_reasoning_handoff_for_node(
                        &meta,
                        ctx,
                        last_asst == Some(idx),
                    )
                {
                    text = format!("[Prior reasoning summary]\n{handoff}\n\n{text}");
                }
                if !has_tools && !meta.tool_calls.is_empty() {
                    let calls_txt = format_plain_tool_calls(&meta.tool_calls);
                    text = if text.is_empty() {
                        calls_txt
                    } else {
                        format!("{text}\n\n{calls_txt}")
                    };
                }
                if !text.is_empty() || meta.tool_calls.is_empty() || !has_tools {
                    let mut part = json!({ "text": text });
                    if let Some(sig) = text_sig.take() {
                        set_json_str(&mut part, "thoughtSignature", sig);
                    }
                    parts.push(part);
                }
                if let Some((_, own)) = pictures.remove(&idx) {
                    parts.extend(own);
                }
                if has_tools {
                    push_gemini_calls(&mut parts, &meta, &ids, idx, replay_ctx, stale);
                }
                // A detached signature part stays a separate part after the calls.
                if let Some(sig) = text_sig {
                    parts.push(json!({ "text": "", "thoughtSignature": sig }));
                }
                if parts.is_empty() {
                    parts.push(json!({ "text": "" }));
                }
                out.push(json!({ "role": "model", "parts": parts }));
            }
            NodeRole::Tool => {
                if has_tools {
                    append_gemini_tool_response(&mut out, node, &ids, idx, data_dir, gemini_uris);
                } else {
                    let meta = parse_turn_wire_meta(node.provider_meta_json.as_deref());
                    if let Some(res) = meta.tool_result {
                        let txt = format_plain_tool_result(&res.name, &node.content, res.is_error);
                        out.push(json!({ "role": "user", "parts": [{ "text": txt }] }));
                    }
                }
            }
        }
    }
    out
}

fn append_gemini_tool_response<S: std::hash::BuildHasher>(
    out: &mut Vec<Value>,
    node: &NodeRecord,
    ids: &ToolIdPlan,
    idx: usize,
    data_dir: Option<&Path>,
    gemini_uris: &HashMap<String, String, S>,
) {
    let meta = parse_turn_wire_meta(node.provider_meta_json.as_deref());
    let (Some(res), Some(wire_id)) = (meta.tool_result, ids.result(idx)) else {
        return;
    };
    let mut parts = vec![json!({
        "functionResponse": {
            "id": wire_id,
            "name": res.name,
            "response": {
                "output": node.content,
                "is_error": res.is_error,
            }
        }
    })];
    parts.extend(encode_gemini_generate_atts(
        data_dir,
        gemini_uris,
        &res.media_attachments,
    ));
    // Gemini generateContent requires parallel functionResponse parts inside one
    // `user` turn rather than adjacent `user` turns.
    let merged = out.last_mut().is_some_and(|prev| {
        let is_tool_user = prev.get("role").and_then(Value::as_str) == Some("user")
            && prev
                .get("parts")
                .and_then(Value::as_array)
                .is_some_and(|p| p.iter().any(|x| x.get("functionResponse").is_some()));
        if is_tool_user
            && let Some(prev_parts) = prev.get_mut("parts").and_then(Value::as_array_mut)
        {
            prev_parts.extend(parts.iter().cloned());
            true
        } else {
            false
        }
    });
    if !merged {
        out.push(json!({ "role": "user", "parts": parts }));
    }
}

fn encode_gemini_generate_atts<S: std::hash::BuildHasher>(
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
        if is_office_document(&att.mime_type, &att.name) {
            // Gemini rejects Office MIME types; always the pure-Rust ZIP+XML text.
            if let Some(block) = read_attachment_as_text_block(dir, att) {
                parts.push(json!({ "text": block }));
            }
        } else if let Some(uri) = gemini_uris.get(&att.blake3_hex) {
            parts.push(json!({
                "file_data": {
                    "mime_type": att.mime_type,
                    "file_uri": uri,
                }
            }));
        } else if is_text_like(&att.mime_type, &att.name)
            || is_office_document(&att.mime_type, &att.name)
        {
            if let Some(block) = read_attachment_as_text_block(dir, att) {
                parts.push(json!({ "text": block }));
            }
        } else if let Some(b64) = read_attachment_base64(dir, att) {
            parts.push(json!({
                "inline_data": {
                    "mime_type": att.mime_type,
                    "data": b64,
                }
            }));
        } else if let Some(block) = read_attachment_as_text_block(dir, att) {
            parts.push(json!({ "text": block }));
        }
        // Never a silent drop.
        if parts.len() == before {
            parts.push(json!({ "text": attachment_not_sent_note(att) }));
        }
    }
    parts
}

/// Builds the Gemini `generateContent` `tools` array from function declarations and built-in tools.
pub(crate) fn gemini_generate_content_tools(
    base_tools: &[Value],
    paid_search: bool,
    provider_tools: bool,
) -> Vec<Value> {
    let mut gc_tools: Vec<Value> = Vec::new();
    if paid_search {
        gc_tools.push(json!({ "google_search": {} }));
    }
    if provider_tools {
        gc_tools.push(json!({ "url_context": {} }));
        gc_tools.push(json!({ "code_execution": {} }));
    }
    let decls: Vec<Value> = base_tools
        .iter()
        .filter_map(|t| {
            let name = t.get("name")?.as_str()?;
            if paid_search && name == "web_search" {
                return None;
            }
            let description = t
                .get("description")
                .and_then(Value::as_str)
                .unwrap_or_default();
            let parameters = t
                .get("parameters")
                .cloned()
                .unwrap_or_else(|| json!({ "type": "object", "properties": {} }));
            Some(json!({
                "name": name,
                "description": description,
                "parameters": parameters,
            }))
        })
        .collect();
    if !decls.is_empty() {
        gc_tools.push(json!({ "functionDeclarations": decls }));
    }
    gc_tools
}
