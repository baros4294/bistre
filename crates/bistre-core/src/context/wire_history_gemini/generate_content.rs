//! Google Gemini classic `generateContent` (`contents` + `tools`) wire-history builder.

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
    ParsedTurnWireMeta, ReasoningBlock, ReplayContext, gemini_function_call_signature,
    safe_reasoning_blocks_for_target,
};
use crate::tool_call_ids::{MAX_TOOL_CALL_ID_LEN, ToolIdPlan};
use crate::wire_history::{
    format_plain_tool_result, prepare_tool_result_media, prepare_user_turn_attachments,
    replay_tool_input,
};

fn set_json_str(val: &mut Value, key: &str, text: String) {
    if let Some(obj) = val.as_object_mut() {
        obj.insert(key.to_owned(), Value::String(text));
    }
}

/// A reply's `functionCall` parts, in order. The first call of a turn always carries a
/// signature (its own, or the documented bypass); later parallel calls only their own.
fn push_gemini_calls(
    parts: &mut Vec<Value>,
    meta: &ParsedTurnWireMeta,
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
            let mut part =
                json!({ "functionCall": { "id": wire_id, "name": call.name, "args": args_val } });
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
    prep: &WireHistoryPrep<'_>,
    data_dir: Option<&Path>,
    gemini_uris: &HashMap<String, String, S>,
    replay_ctx: Option<&ReplayContext>,
) -> HashMap<usize, (Vec<String>, Vec<Value>)> {
    let mut out = HashMap::new();
    let Some(ctx) = replay_ctx else { return out };
    for (idx, (node, meta)) in prep.history.iter().zip(&prep.metas).enumerate() {
        if node.role != NodeRole::Assistant || !prep.retained_images.contains(&node.id) {
            continue;
        }
        let stale = prep.is_stale(idx, node);
        let Some(signatures) = safe_reasoning_blocks_for_target(meta, ctx, stale)
            .into_iter()
            .find_map(|b| match b {
                ReasoningBlock::GeminiPictureSignatures { signatures } => Some(signatures),
                _ => None,
            })
        else {
            continue;
        };
        let made: Vec<StoredAttachment> = meta
            .attachments
            .iter()
            .filter(|a| a.mime_type.starts_with("image/"))
            .cloned()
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

fn push_gemini_turn(out: &mut Vec<Value>, role: &str, parts: Vec<Value>) {
    if parts.is_empty() {
        return;
    }
    if let Some(prev) = out.last_mut()
        && prev.get("role").and_then(Value::as_str) == Some(role)
        && let Some(prev_parts) = prev.get_mut("parts").and_then(Value::as_array_mut)
    {
        prev_parts.extend(parts);
    } else {
        out.push(json!({ "role": role, "parts": parts }));
    }
}

/// Builds Google Gemini `generateContent` (`contents`) turns with modality gating and fallback.
pub(crate) fn build_gemini_generate_contents_with_opts<S: std::hash::BuildHasher>(
    history: &[NodeRecord],
    data_dir: Option<&Path>,
    gemini_uris: &HashMap<String, String, S>,
    replay_ctx: Option<&ReplayContext>,
    reads: Option<crate::registry::ModalitySet>,
    has_tools: bool,
) -> Vec<Value> {
    let prep = WireHistoryPrep::new(history, 0, replay_ctx, MAX_TOOL_CALL_ID_LEN);
    let history = prep.history.as_ref();
    let mut pictures = own_pictures(&prep, data_dir, gemini_uris, replay_ctx);
    let resent: HashSet<String> = pictures
        .values()
        .flat_map(|(paths, _)| paths.iter().cloned())
        .collect();
    let mut out: Vec<Value> = Vec::with_capacity(history.len());

    for (idx, (node, meta)) in history.iter().zip(&prep.metas).enumerate() {
        match node.role {
            NodeRole::System if crate::replay_policy::is_branch_fold_record(node) => {
                push_gemini_turn(&mut out, "user", vec![json!({ "text": node.content })]);
            }
            NodeRole::System | NodeRole::Unknown => {}
            NodeRole::User => {
                let (text, atts) = prepare_user_turn_attachments(
                    node,
                    meta,
                    &prep.retained_images,
                    reads,
                    data_dir,
                    Some(&resent),
                );
                let mut parts = encode_gemini_generate_atts(data_dir, gemini_uris, &atts);
                parts.push(json!({ "text": text }));
                push_gemini_turn(&mut out, "user", parts);
            }
            NodeRole::Assistant => {
                if let Some(parts) = build_gemini_generate_assistant_turn(
                    &prep,
                    idx,
                    replay_ctx,
                    pictures.remove(&idx).map(|(_, own)| own),
                    has_tools,
                ) {
                    push_gemini_turn(&mut out, "model", parts);
                }
            }
            NodeRole::Tool => {
                if has_tools {
                    append_gemini_tool_response(&mut out, &prep, idx, reads, data_dir, gemini_uris);
                } else if let Some(res) = meta.tool_result.as_ref() {
                    let txt = format_plain_tool_result(&res.name, &node.content, res.is_error);
                    push_gemini_turn(&mut out, "user", vec![json!({ "text": txt })]);
                }
            }
        }
    }
    out
}

fn build_gemini_generate_assistant_turn(
    prep: &WireHistoryPrep<'_>,
    idx: usize,
    replay_ctx: Option<&ReplayContext>,
    own_pics: Option<Vec<Value>>,
    has_tools: bool,
) -> Option<Vec<Value>> {
    let (node, meta) = prep.turn(idx)?;
    let stale = prep.is_stale(idx, node);
    let mut parts: Vec<Value> = Vec::new();
    let mut text_sig: Option<String> = None;
    if let Some(ctx) = replay_ctx {
        for blk in safe_reasoning_blocks_for_target(meta, ctx, stale) {
            match blk {
                ReasoningBlock::GeminiThought {
                    text,
                    signature: Some(sig),
                } => {
                    parts.push(json!({ "thought": true, "text": text, "thoughtSignature": sig }));
                }
                ReasoningBlock::GeminiTextSignature { signature } => {
                    text_sig = Some(signature);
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
    if !text.is_empty() || meta.tool_calls.is_empty() || !has_tools {
        let mut part = json!({ "text": text });
        if let Some(sig) = text_sig.take() {
            set_json_str(&mut part, "thoughtSignature", sig);
        }
        parts.push(part);
    }
    if let Some(own) = own_pics {
        parts.extend(own);
    }
    if has_tools {
        push_gemini_calls(&mut parts, meta, &prep.ids, idx, replay_ctx, stale);
    }
    // A detached signature part stays a separate part after the calls.
    if let Some(sig) = text_sig {
        parts.push(json!({ "text": "", "thoughtSignature": sig }));
    }
    if parts.is_empty() {
        parts.push(json!({ "text": "" }));
    }
    Some(parts)
}

fn append_gemini_tool_response<S: std::hash::BuildHasher>(
    out: &mut Vec<Value>,
    prep: &WireHistoryPrep<'_>,
    idx: usize,
    reads: Option<crate::registry::ModalitySet>,
    data_dir: Option<&Path>,
    gemini_uris: &HashMap<String, String, S>,
) {
    let Some((node, meta)) = prep.turn(idx) else {
        return;
    };
    let (Some(res), Some(wire_id)) = (meta.tool_result.as_ref(), prep.ids.result(idx)) else {
        return;
    };
    let (text, atts) = prepare_tool_result_media(
        node,
        &res.media_attachments,
        &prep.retained_images,
        reads,
        data_dir,
    );
    let mut parts = vec![
        json!({ "functionResponse": { "id": wire_id, "name": res.name, "response": { "output": text, "is_error": res.is_error } } }),
    ];
    parts.extend(encode_gemini_generate_atts(data_dir, gemini_uris, &atts));
    // Gemini generateContent requires adjacent user/functionResponse parts inside one turn.
    push_gemini_turn(out, "user", parts);
}

fn encode_gemini_generate_atts<S: std::hash::BuildHasher>(
    data_dir: Option<&Path>,
    gemini_uris: &HashMap<String, String, S>,
    atts: &[StoredAttachment],
) -> Vec<Value> {
    let Some(dir) = data_dir else {
        return Vec::new();
    };
    atts.iter()
        .map(|att| {
            if !is_office_document(&att.mime_type, &att.name) {
                if let Some(uri) = gemini_uris.get(&att.blake3_hex) {
                    return json!({ "file_data": { "mime_type": att.mime_type, "file_uri": uri } });
                }
                if !is_text_like(&att.mime_type, &att.name)
                    && let Some(b64) = read_attachment_base64(dir, att)
                {
                    return json!({ "inline_data": { "mime_type": att.mime_type, "data": b64 } });
                }
            }
            // Never a silent drop.
            let text = read_attachment_as_text_block(dir, att)
                .unwrap_or_else(|| attachment_not_sent_note(att));
            json!({ "text": text })
        })
        .collect()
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
            Some(json!({ "name": name, "description": description, "parameters": parameters }))
        })
        .collect();
    if !decls.is_empty() {
        gc_tools.push(json!({ "functionDeclarations": decls }));
    }
    gc_tools
}
