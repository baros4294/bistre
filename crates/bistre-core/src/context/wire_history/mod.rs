//! Dialect-specific conversation history serialization with:
//! - Native multimodal/PDF/Office attachment encoding
//! - Cryptographic reasoning block round-tripping (verified by [`crate::replay_policy`])
//! - Bounded cross-provider reasoning handoffs (`<= 8,000` chars, zero leaked signatures)
//! - Full `NodeRole::Tool` & `StoredToolCall` replay (including rich media tool outputs)
//! - Automatic orphan `tool_use` / `tool_result` pair protection so delete/branch never 400s,
//!   and unique call ids per history ([`crate::tool_call_ids::ToolIdPlan`])
//! - `OpenRouter` `reasoning_details` replay on tool-call turns ([`crate::reasoning_details`])

mod anthropic;
mod anthropic_types;
mod openai;
mod openai_compat;

use std::borrow::Cow;
use std::collections::HashSet;
use std::path::Path;

use bistre_protocol::{NodeRecord, NodeRole, StoredAttachment};
use serde::Serialize;
use serde_json::value::RawValue;

use crate::attachments::read_attachment_as_text_block;
use crate::replay_policy::{ParsedTurnWireMeta, StoredToolCall};

pub(crate) use anthropic::{
    AnthropicCacheControl, AnthropicContent, AnthropicMessage, append_anthropic_transient_images,
    build_anthropic_messages,
};
pub(crate) use openai::{
    OpenAiResponsesContent, OpenAiResponsesItem, append_openai_responses_transient_images,
    build_openai_responses_input,
};
pub(crate) use openai_compat::{
    OpenAiCompatContent, OpenAiCompatMessage, append_openai_compat_transient_images,
    build_openai_compat_messages,
};

#[cfg(test)]
pub(crate) use crate::computer_use::{append_transient_images, append_transient_images_gemini_gc};
#[cfg(test)]
pub(crate) use anthropic::build_anthropic_messages_with_opts;
#[cfg(test)]
pub(crate) use openai::build_openai_responses_input_with_opts;
#[cfg(test)]
pub(crate) use openai_compat::build_openai_compat_messages_with_opts;
#[cfg(test)]
pub(crate) use wire_history_tests::{
    build_anthropic_messages_with_ctx, build_gemini_generate_contents_with_ctx,
    build_gemini_interactions_input_with_ctx, build_openai_responses_input_with_ctx,
};

/// A stored call's arguments as the JSON object Anthropic `input` and Gemini `args` require.
/// Valid JSON objects pass through verbatim via [`RawValue`] with zero DOM allocation;
/// arguments that are not a JSON object go back as `{"INVALID_JSON": raw}` (Anthropic's
/// documented recovery), so the model sees what it sent next to the error result instead of a
/// call it never made with no arguments.
#[derive(Debug, Serialize)]
#[serde(untagged)]
pub(crate) enum ToolInputWire<'a> {
    Raw(&'a RawValue),
    Invalid {
        #[serde(rename = "INVALID_JSON")]
        invalid_json: &'a str,
    },
}

pub(crate) fn replay_tool_input(arguments_json: &str) -> ToolInputWire<'_> {
    match serde_json::from_str::<&RawValue>(arguments_json) {
        Ok(raw) if raw.get().starts_with('{') => ToolInputWire::Raw(raw),
        Ok(_) | Err(_) => ToolInputWire::Invalid {
            invalid_json: arguments_json,
        },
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
pub(crate) fn retain_turn_attachments<'a>(
    node_id: &str,
    retained_images: &HashSet<String>,
    atts: Vec<&'a StoredAttachment>,
) -> (Vec<&'a StoredAttachment>, Vec<String>) {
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
pub(crate) fn filter_attachments_for_reads<'a>(
    atts: Vec<&'a StoredAttachment>,
    reads: Option<crate::registry::ModalitySet>,
    data_dir: Option<&Path>,
) -> (Vec<&'a StoredAttachment>, Vec<String>) {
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
                    .and_then(|dir| read_attachment_as_text_block(dir, att))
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

pub(crate) fn prepend_omitted_notes<'a>(notes: &[String], text: Cow<'a, str>) -> Cow<'a, str> {
    if notes.is_empty() {
        return text;
    }
    let mut joined = notes.join("\n");
    if !text.is_empty() {
        joined.push('\n');
        joined.push_str(&text);
    }
    Cow::Owned(joined)
}

pub(crate) fn user_text_with_summary_prefix<'a>(
    node: &'a NodeRecord,
    meta: &ParsedTurnWireMeta,
) -> Cow<'a, str> {
    if meta.context_attachments.is_empty() {
        return Cow::Borrowed(&node.content);
    }
    let formatted = bistre_protocol::format_context_attachment_blocks(&meta.context_attachments);
    if formatted.is_empty() {
        return Cow::Borrowed(&node.content);
    }
    if node.content.is_empty() {
        Cow::Owned(formatted)
    } else {
        Cow::Owned(format!("{formatted}\n\n{}", node.content))
    }
}

pub(crate) fn prepare_user_turn_attachments<'a>(
    node: &'a NodeRecord,
    meta: &'a ParsedTurnWireMeta,
    retained_images: &HashSet<String>,
    reads: Option<crate::registry::ModalitySet>,
    data_dir: Option<&Path>,
    skip_paths: Option<&HashSet<&str>>,
) -> (Cow<'a, str>, Vec<&'a StoredAttachment>) {
    if meta.attachments.is_empty() {
        return (user_text_with_summary_prefix(node, meta), Vec::new());
    }
    let raw_atts: Vec<&'a StoredAttachment> = match skip_paths {
        Some(skip) => meta
            .attachments
            .iter()
            .filter(|a| !skip.contains(a.blob_rel_path.as_str()))
            .collect(),
        None => meta.attachments.iter().collect(),
    };
    let (atts, mut omitted) = retain_turn_attachments(&node.id, retained_images, raw_atts);
    let (atts, mod_notes) = filter_attachments_for_reads(atts, reads, data_dir);
    omitted.extend(mod_notes);
    let text = prepend_omitted_notes(&omitted, user_text_with_summary_prefix(node, meta));
    (text, atts)
}

pub(crate) fn prepare_tool_result_media<'a>(
    node: &'a NodeRecord,
    media_attachments: &'a [StoredAttachment],
    retained_images: &HashSet<String>,
    reads: Option<crate::registry::ModalitySet>,
    data_dir: Option<&Path>,
) -> (Cow<'a, str>, Vec<&'a StoredAttachment>) {
    if media_attachments.is_empty() {
        return (Cow::Borrowed(&node.content), Vec::new());
    }
    let (atts, mut omitted) = retain_turn_attachments(
        &node.id,
        retained_images,
        media_attachments.iter().collect(),
    );
    let (atts, mod_notes) = filter_attachments_for_reads(atts, reads, data_dir);
    omitted.extend(mod_notes);
    let text = prepend_omitted_notes(&omitted, Cow::Borrowed(&node.content));
    (text, atts)
}

#[cfg(test)]
pub(crate) fn serialize_items_to_values<T: Serialize>(items: &[T]) -> Vec<serde_json::Value> {
    items
        .iter()
        .filter_map(|item| match serde_json::to_value(item) {
            Ok(val) => Some(val),
            Err(_) => None,
        })
        .collect()
}

#[cfg(test)]
mod wire_history_tests;
