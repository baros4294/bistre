//! Dialect-specific conversation history serialization with:
//! - Native multimodal/PDF/Office attachment encoding
//! - Cryptographic reasoning block round-tripping (verified by [`crate::replay_policy`])
//! - Bounded cross-provider reasoning handoffs (`<= 8,000` chars, zero leaked signatures)
//! - Full `NodeRole::Tool` & `StoredToolCall` replay (including rich media tool outputs)
//! - Automatic orphan `tool_use` / `tool_result` pair protection so delete/branch never 400s,
//!   and unique call ids per history ([`crate::tool_call_ids::ToolIdPlan`])
//! - `OpenRouter` `reasoning_details` replay on tool-call turns ([`crate::reasoning_details`])

mod anthropic;
mod openai;

use std::collections::{HashMap, HashSet};
use std::path::Path;

use bistre_protocol::{NodeRecord, NodeRole, StoredAttachment};
use serde_json::{Value, json};

use crate::attachments::read_attachment_as_text_block;
use crate::replay_policy::{ParsedTurnWireMeta, StoredToolCall};

pub(crate) use crate::computer_use::{append_transient_images, append_transient_images_gemini_gc};
pub(crate) use anthropic::build_anthropic_messages_with_opts;
pub(crate) use openai::{
    build_openai_compat_messages_with_opts, build_openai_responses_input_with_opts,
};

#[cfg(test)]
pub(crate) use wire_history_tests::{
    build_anthropic_messages_with_ctx, build_gemini_generate_contents_with_ctx,
    build_gemini_interactions_input_with_ctx, build_openai_responses_input_with_ctx,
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
    let (omitted, kept): (Vec<_>, Vec<_>) = atts
        .into_iter()
        .partition(|a| a.mime_type.starts_with("image/"));
    let notes = omitted
        .into_iter()
        .map(|a| format!("[Earlier image omitted: {}]", a.name))
        .collect();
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

pub(crate) fn user_text_with_summary_prefix(
    node: &NodeRecord,
    meta: &ParsedTurnWireMeta,
) -> String {
    if meta.context_attachments.is_empty() {
        return node.content.clone();
    }
    let formatted = bistre_protocol::format_context_attachment_blocks(&meta.context_attachments);
    if formatted.is_empty() {
        return node.content.clone();
    }
    if node.content.is_empty() {
        formatted
    } else {
        format!("{formatted}\n\n{}", node.content)
    }
}

pub(crate) fn prepare_user_turn_attachments(
    node: &NodeRecord,
    meta: &ParsedTurnWireMeta,
    retained_images: &HashSet<String>,
    reads: Option<crate::registry::ModalitySet>,
    data_dir: Option<&Path>,
    skip_paths: Option<&HashSet<String>>,
) -> (String, Vec<StoredAttachment>) {
    let raw_atts: Vec<StoredAttachment> = match skip_paths {
        Some(skip) => meta
            .attachments
            .iter()
            .filter(|a| !skip.contains(&a.blob_rel_path))
            .cloned()
            .collect(),
        None => meta.attachments.clone(),
    };
    let (atts, mut omitted) = retain_turn_attachments(&node.id, retained_images, raw_atts);
    let (atts, mod_notes) = filter_attachments_for_reads(atts, reads, data_dir);
    omitted.extend(mod_notes);
    let text = prepend_omitted_notes(&omitted, user_text_with_summary_prefix(node, meta));
    (text, atts)
}

pub(crate) fn prepare_tool_result_media(
    node: &NodeRecord,
    media_attachments: &[StoredAttachment],
    retained_images: &HashSet<String>,
    reads: Option<crate::registry::ModalitySet>,
    data_dir: Option<&Path>,
) -> (String, Vec<StoredAttachment>) {
    if media_attachments.is_empty() {
        return (node.content.clone(), Vec::new());
    }
    let (atts, mut omitted) =
        retain_turn_attachments(&node.id, retained_images, media_attachments.to_vec());
    let (atts, mod_notes) = filter_attachments_for_reads(atts, reads, data_dir);
    omitted.extend(mod_notes);
    let text = prepend_omitted_notes(&omitted, node.content.clone());
    (text, atts)
}

pub(super) fn user_message_with_parts(
    turn: (&NodeRecord, &ParsedTurnWireMeta),
    retained_images: &HashSet<String>,
    reads: Option<crate::registry::ModalitySet>,
    data_dir: Option<&Path>,
    text_part_type: &str,
    encode: impl FnOnce(&Path, &[StoredAttachment]) -> Vec<Value>,
) -> Value {
    let (node, meta) = turn;
    let (text, atts) =
        prepare_user_turn_attachments(node, meta, retained_images, reads, data_dir, None);
    let Some(dir) = data_dir.filter(|_| !atts.is_empty()) else {
        return json!({ "role": "user", "content": text });
    };
    let mut parts = encode(dir, &atts);
    if !text.is_empty() {
        parts.push(json!({ "type": text_part_type, "text": text }));
    }
    json!({ "role": "user", "content": parts })
}

pub(super) type AttEncoder = fn(&Path, &HashMap<String, String>, &[StoredAttachment]) -> Vec<Value>;

pub(super) fn encode_tool_media_output(
    data_dir: Option<&Path>,
    text: &str,
    text_type: &str,
    media: &[StoredAttachment],
    encode: AttEncoder,
) -> Value {
    let Some(dir) = data_dir.filter(|_| !media.is_empty()) else {
        return Value::String(text.to_owned());
    };
    let mut parts = vec![json!({ "type": text_type, "text": text })];
    parts.extend(encode(dir, &HashMap::new(), media));
    Value::Array(parts)
}

#[cfg(test)]
mod wire_history_tests;
