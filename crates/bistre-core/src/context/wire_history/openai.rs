//! `OpenAI` Responses API (`v1/responses`) typed wire-history builder.

use std::borrow::Cow;
use std::collections::HashMap;
use std::path::Path;

use bistre_protocol::{NodeRole, StoredAttachment};
use serde::Serialize;
#[cfg(test)]
use serde_json::Value;
use serde_json::value::RawValue;

use super::{format_plain_tool_result, prepare_tool_result_media, prepare_user_turn_attachments};
use crate::attachments::{
    attachment_not_sent_note, is_office_document, is_text_like, read_attachment_as_text_block,
    read_attachment_base64,
};
use crate::context::parsed_history::{WireHistoryPrep, assistant_text_with_calls};
use crate::reasoning_details::RawObjectPairs;
use crate::replay_policy::{
    RawJsonValue, ReasoningBlock, ReplayContext, safe_reasoning_blocks_iter,
};

#[derive(Debug, Serialize)]
#[serde(untagged)]
pub(crate) enum OpenAiResponsesContent<'a> {
    Text(Cow<'a, str>),
    Parts(Vec<OpenAiResponsesPart<'a>>),
}

#[derive(Debug, Serialize)]
pub(crate) struct OpenAiInputAudio {
    pub(crate) data: String,
    pub(crate) format: &'static str,
}

#[derive(Debug, Serialize)]
#[serde(tag = "type")]
pub(crate) enum OpenAiResponsesPart<'a> {
    #[serde(rename = "input_text")]
    Text { text: Cow<'a, str> },
    #[serde(rename = "input_image")]
    ImageFile { file_id: &'a str },
    #[serde(rename = "input_image")]
    ImageUrl { image_url: String },
    #[serde(rename = "input_audio")]
    Audio { input_audio: OpenAiInputAudio },
    #[serde(rename = "input_file")]
    FileId { file_id: &'a str },
    #[serde(rename = "input_file")]
    FileData {
        filename: &'a str,
        file_data: String,
    },
}

#[derive(Debug, Serialize)]
#[serde(untagged)]
pub(crate) enum OpenAiReasoningSummary<'a> {
    Borrowed(&'a [RawJsonValue]),
    Cleaned(Vec<Cow<'a, RawJsonValue>>),
}

#[derive(Debug, Serialize)]
#[serde(untagged)]
pub(crate) enum OpenAiResponsesItem<'a> {
    Message {
        role: &'static str,
        content: OpenAiResponsesContent<'a>,
    },
    Reasoning {
        #[serde(rename = "type")]
        kind: &'static str,
        #[serde(skip_serializing_if = "Option::is_none")]
        id: Option<&'a str>,
        summary: OpenAiReasoningSummary<'a>,
        encrypted_content: &'a str,
    },
    FunctionCall {
        #[serde(rename = "type")]
        kind: &'static str,
        call_id: &'a str,
        name: &'a str,
        arguments: &'a str,
        status: &'static str,
    },
    FunctionCallOutput {
        #[serde(rename = "type")]
        kind: &'static str,
        call_id: &'a str,
        output: OpenAiResponsesContent<'a>,
    },
}

/// Builds `OpenAI` Responses API (`v1/responses`) `input` items directly from `prep`.
pub(crate) fn build_openai_responses_input<'a, S: std::hash::BuildHasher>(
    prep: &'a WireHistoryPrep<'a>,
    data_dir: Option<&Path>,
    remote_refs: &'a HashMap<String, String, S>,
    replay_ctx: Option<&ReplayContext>,
    reads: Option<crate::registry::ModalitySet>,
    has_tools: bool,
) -> Vec<OpenAiResponsesItem<'a>> {
    let history = prep.history.as_ref();
    let mut out = Vec::with_capacity(history.len().saturating_add(1));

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
                out.push(OpenAiResponsesItem::Message {
                    role: "user",
                    content: OpenAiResponsesContent::Parts(vec![OpenAiResponsesPart::Text {
                        text: Cow::Borrowed(&node.content),
                    }]),
                });
            }
            NodeRole::System | NodeRole::Unknown => {}
            NodeRole::User => {
                let (text, atts) = prepare_user_turn_attachments(
                    node,
                    meta,
                    &prep.retained_images,
                    reads,
                    data_dir,
                    None,
                );
                let content = match data_dir.filter(|_| !atts.is_empty()) {
                    None => OpenAiResponsesContent::Text(text),
                    Some(dir) => {
                        let mut parts =
                            encode_openai_user_attachments(dir, Some(remote_refs), &atts);
                        if !text.is_empty() {
                            parts.push(OpenAiResponsesPart::Text { text });
                        }
                        OpenAiResponsesContent::Parts(parts)
                    }
                };
                out.push(OpenAiResponsesItem::Message {
                    role: "user",
                    content,
                });
            }
            NodeRole::Assistant => {
                push_openai_responses_assistant_items(&mut out, prep, idx, replay_ctx, has_tools);
            }
            NodeRole::Tool => {
                if let Some(res) = meta.tool_result.as_ref() {
                    if !has_tools {
                        let txt = format_plain_tool_result(&res.name, &node.content, res.is_error);
                        out.push(OpenAiResponsesItem::Message {
                            role: "user",
                            content: OpenAiResponsesContent::Text(Cow::Owned(txt)),
                        });
                    } else if let Some(wire_id) = prep.ids.result(idx) {
                        let (text, media) = prepare_tool_result_media(
                            node,
                            &res.media_attachments,
                            &prep.retained_images,
                            reads,
                            data_dir,
                        );
                        let output = match data_dir.filter(|_| !media.is_empty()) {
                            None => OpenAiResponsesContent::Text(text),
                            Some(dir) => {
                                let mut parts = vec![OpenAiResponsesPart::Text { text }];
                                parts.extend(encode_openai_user_attachments::<
                                    std::collections::hash_map::RandomState,
                                >(dir, None, &media));
                                OpenAiResponsesContent::Parts(parts)
                            }
                        };
                        out.push(OpenAiResponsesItem::FunctionCallOutput {
                            kind: "function_call_output",
                            call_id: wire_id,
                            output,
                        });
                    }
                }
            }
        }
    }
    out
}

fn push_openai_responses_assistant_items<'a>(
    out: &mut Vec<OpenAiResponsesItem<'a>>,
    prep: &'a WireHistoryPrep<'a>,
    idx: usize,
    replay_ctx: Option<&ReplayContext>,
    has_tools: bool,
) {
    let Some((node, meta)) = prep.turn(idx) else {
        return;
    };
    let stale = prep.is_stale(idx, node);
    if let Some(ctx) = replay_ctx {
        for blk in safe_reasoning_blocks_iter(meta, ctx, stale) {
            if let ReasoningBlock::OpenAiReasoning {
                id,
                summary,
                encrypted_content,
            } = blk
            {
                let summary = if summary.iter().any(raw_has_null_field) {
                    OpenAiReasoningSummary::Cleaned(
                        summary.iter().map(without_null_fields_raw_cow).collect(),
                    )
                } else {
                    OpenAiReasoningSummary::Borrowed(summary)
                };
                out.push(OpenAiResponsesItem::Reasoning {
                    kind: "reasoning",
                    id: (!id.is_empty()).then_some(id.as_str()),
                    summary,
                    encrypted_content: encrypted_content.as_str(),
                });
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
        out.push(OpenAiResponsesItem::Message {
            role: "assistant",
            content: OpenAiResponsesContent::Text(content),
        });
    }
    if has_tools {
        for call in &meta.tool_calls {
            if let Some(wire_id) = prep.ids.call(idx, &call.call_id) {
                out.push(OpenAiResponsesItem::FunctionCall {
                    kind: "function_call",
                    call_id: wire_id,
                    name: &call.name,
                    arguments: &call.arguments_json,
                    status: "completed",
                });
            }
        }
    }
}

pub(crate) fn append_openai_responses_transient_images(
    items: &mut Vec<OpenAiResponsesItem<'_>>,
    shots: &[String],
) {
    if shots.is_empty() {
        return;
    }
    let mut parts = Vec::with_capacity(shots.len().saturating_add(1));
    parts.push(OpenAiResponsesPart::Text {
        text: Cow::Borrowed(crate::computer_use::TRANSIENT_SCREENSHOT_LABEL),
    });
    for b64 in shots {
        parts.push(OpenAiResponsesPart::ImageUrl {
            image_url: format!("data:image/png;base64,{b64}"),
        });
    }
    items.push(OpenAiResponsesItem::Message {
        role: "user",
        content: OpenAiResponsesContent::Parts(parts),
    });
}

fn encode_openai_user_attachments<'a, S: std::hash::BuildHasher>(
    dir: &Path,
    remote_refs: Option<&'a HashMap<String, String, S>>,
    atts: &[&'a StoredAttachment],
) -> Vec<OpenAiResponsesPart<'a>> {
    let mut parts = Vec::with_capacity(atts.len());
    for &att in atts {
        let before = parts.len();
        let file_id = remote_refs.and_then(|refs| refs.get(&att.blake3_hex).map(String::as_str));
        if att.mime_type.starts_with("image/") {
            if let Some(id) = file_id {
                parts.push(OpenAiResponsesPart::ImageFile { file_id: id });
            } else if let Some(b64) = read_attachment_base64(dir, att) {
                parts.push(OpenAiResponsesPart::ImageUrl {
                    image_url: format!("data:{};base64,{b64}", att.mime_type),
                });
            }
        } else if let Some(sub) = att.mime_type.strip_prefix("audio/") {
            if let Some(format) = super::openai_compat::audio_format(sub, false)
                && let Some(b64) = read_attachment_base64(dir, att)
            {
                parts.push(OpenAiResponsesPart::Audio {
                    input_audio: OpenAiInputAudio { data: b64, format },
                });
            } else {
                parts.push(OpenAiResponsesPart::Text {
                    text: Cow::Owned(format!("[Attachment: {} ({})]", att.name, att.mime_type)),
                });
            }
        } else if let Some(id) = file_id {
            parts.push(OpenAiResponsesPart::FileId { file_id: id });
        } else if att.mime_type == "application/pdf"
            || is_office_document(&att.mime_type, &att.name)
            || is_text_like(&att.mime_type, &att.name)
        {
            if let Some(b64) = read_attachment_base64(dir, att) {
                parts.push(OpenAiResponsesPart::FileData {
                    filename: &att.name,
                    file_data: format!("data:{};base64,{b64}", att.mime_type),
                });
            } else if let Some(block) = read_attachment_as_text_block(dir, att) {
                parts.push(OpenAiResponsesPart::Text {
                    text: Cow::Owned(block),
                });
            }
        } else {
            parts.push(OpenAiResponsesPart::Text {
                text: Cow::Owned(format!("[Attachment: {} ({})]", att.name, att.mime_type)),
            });
        }
        if parts.len() == before {
            parts.push(OpenAiResponsesPart::Text {
                text: Cow::Owned(attachment_not_sent_note(att)),
            });
        }
    }
    parts
}

const MAX_NULL_STRIP_DEPTH: u8 = 32;

fn raw_has_null_field(raw: &RawJsonValue) -> bool {
    let s = raw.get();
    s.contains("null") && raw_slice_has_null_field(s, MAX_NULL_STRIP_DEPTH)
}

fn raw_slice_has_null_field(s: &str, depth: u8) -> bool {
    if depth == 0 {
        return false;
    }
    let s = s.trim();
    if s.starts_with('{') {
        let Ok(RawObjectPairs(pairs)) = serde_json::from_str::<RawObjectPairs<'_>>(s) else {
            return false;
        };
        return pairs.into_iter().any(|(_, v)| {
            let vs = v.get().trim();
            vs == "null"
                || (vs.contains("null") && raw_slice_has_null_field(vs, depth.saturating_sub(1)))
        });
    }
    if s.starts_with('[') {
        let Ok(items) = serde_json::from_str::<Vec<&RawValue>>(s) else {
            return false;
        };
        return items.into_iter().any(|item| {
            let is = item.get().trim();
            is.contains("null") && raw_slice_has_null_field(is, depth.saturating_sub(1))
        });
    }
    false
}

fn without_null_fields_raw_cow(raw: &RawJsonValue) -> Cow<'_, RawJsonValue> {
    if !raw_has_null_field(raw) {
        return Cow::Borrowed(raw);
    }
    let mut out = String::with_capacity(raw.get().len());
    write_without_null_fields(raw.get(), MAX_NULL_STRIP_DEPTH, &mut out);
    match RawJsonValue::from_raw_str(&out) {
        Ok(cleaned) => Cow::Owned(cleaned),
        Err(_) => Cow::Borrowed(raw),
    }
}

fn write_without_null_fields(s: &str, depth: u8, out: &mut String) {
    let s = s.trim();
    if depth == 0 {
        out.push_str(s);
        return;
    }
    if s.starts_with('{') {
        let Ok(RawObjectPairs(pairs)) = serde_json::from_str::<RawObjectPairs<'_>>(s) else {
            out.push_str(s);
            return;
        };
        out.push('{');
        let mut first = true;
        for (k, v) in pairs {
            if v.get().trim() == "null" {
                continue;
            }
            if !first {
                out.push(',');
            }
            first = false;
            if let Ok(encoded_key) = serde_json::to_string(k.as_ref()) {
                out.push_str(&encoded_key);
            }
            out.push(':');
            write_without_null_fields(v.get(), depth.saturating_sub(1), out);
        }
        out.push('}');
        return;
    }
    if s.starts_with('[') {
        let Ok(items) = serde_json::from_str::<Vec<&RawValue>>(s) else {
            out.push_str(s);
            return;
        };
        out.push('[');
        for (idx, item) in items.into_iter().enumerate() {
            if idx > 0 {
                out.push(',');
            }
            write_without_null_fields(item.get(), depth.saturating_sub(1), out);
        }
        out.push(']');
        return;
    }
    out.push_str(s);
}

#[cfg(test)]
pub(crate) fn build_openai_responses_input_with_opts<S: std::hash::BuildHasher>(
    history: &[bistre_protocol::NodeRecord],
    data_dir: Option<&Path>,
    remote_refs: &HashMap<String, String, S>,
    replay_ctx: Option<&ReplayContext>,
    chain_skip: usize,
    reads: Option<crate::registry::ModalitySet>,
    has_tools: bool,
) -> Vec<Value> {
    let prep = WireHistoryPrep::new(
        history,
        chain_skip,
        replay_ctx,
        crate::tool_call_ids::MAX_TOOL_CALL_ID_LEN,
    );
    let items =
        build_openai_responses_input(&prep, data_dir, remote_refs, replay_ctx, reads, has_tools);
    super::serialize_items_to_values(&items)
}
