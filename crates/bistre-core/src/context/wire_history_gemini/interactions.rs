//! Google Gemini Interactions API (`/v1beta/interactions`) typed wire-history builder and
//! step-list / turn-list format converters.

use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use std::path::Path;

use bistre_protocol::{NodeRole, StoredAttachment};
use serde::Serialize;
use serde_json::{Map, Value};

use crate::attachments::{
    attachment_not_sent_note, is_office_document, is_text_like, read_attachment_as_text_block,
    read_attachment_base64,
};
use crate::context::parsed_history::{WireHistoryPrep, assistant_text_with_calls};
use crate::replay_policy::{
    ReasoningBlock, ReplayContext, can_replay_gemini_thought, gemini_function_call_signature,
    safe_reasoning_blocks_iter,
};
use crate::wire_history::{
    ToolInputWire, format_plain_tool_result, prepare_tool_result_media,
    prepare_user_turn_attachments, replay_tool_input,
};

#[derive(Debug, Serialize)]
pub(crate) struct GeminiInteractionTextPart<'a> {
    #[serde(rename = "type")]
    pub(crate) kind: &'static str,
    pub(crate) text: Cow<'a, str>,
}

#[derive(Debug, Serialize)]
#[serde(untagged)]
pub(crate) enum GeminiInteractionPart<'a> {
    Text {
        #[serde(rename = "type")]
        kind: &'static str,
        text: Cow<'a, str>,
    },
    Uri {
        #[serde(rename = "type")]
        kind: &'static str,
        uri: &'a str,
        mime_type: &'a str,
    },
    Data {
        #[serde(rename = "type")]
        kind: &'static str,
        data: Cow<'a, str>,
        mime_type: Cow<'a, str>,
    },
}

#[derive(Debug, Serialize)]
#[serde(untagged)]
pub(crate) enum GeminiInteractionStep<'a> {
    Content {
        #[serde(rename = "type")]
        kind: &'static str,
        content: Vec<GeminiInteractionPart<'a>>,
    },
    Thought {
        #[serde(rename = "type")]
        kind: &'static str,
        signature: Cow<'a, str>,
        #[serde(skip_serializing_if = "Option::is_none")]
        summary: Option<[GeminiInteractionTextPart<'a>; 1]>,
    },
    FunctionCall {
        #[serde(rename = "type")]
        kind: &'static str,
        id: &'a str,
        name: &'a str,
        arguments: ToolInputWire<'a>,
    },
    FunctionResult {
        #[serde(rename = "type")]
        kind: &'static str,
        call_id: &'a str,
        name: &'a str,
        is_error: bool,
        result: Cow<'a, str>,
    },
}

#[derive(Debug, Serialize)]
#[serde(untagged)]
pub(crate) enum GeminiTurnPart<'a> {
    Part(GeminiInteractionPart<'a>),
    Step(GeminiInteractionStep<'a>),
}

#[derive(Debug, Serialize)]
pub(crate) struct GeminiInteractionTurn<'a> {
    pub(crate) role: &'static str,
    pub(crate) content: Vec<GeminiTurnPart<'a>>,
}

/// Converts typed Gemini Interactions `step_list` items into `turn_list` (`[{role, content}]`)
/// without allocating a `serde_json::Value` DOM.
pub(crate) fn steps_to_turns<'a>(
    steps: Vec<GeminiInteractionStep<'a>>,
) -> Vec<GeminiInteractionTurn<'a>> {
    let mut turns: Vec<GeminiInteractionTurn<'a>> = Vec::with_capacity(steps.len());
    let mut cur_role: Option<&'static str> = None;
    let mut cur_parts: Vec<GeminiTurnPart<'a>> = Vec::new();
    let flush = |turns: &mut Vec<GeminiInteractionTurn<'a>>,
                 cur_role: &mut Option<&'static str>,
                 cur_parts: &mut Vec<GeminiTurnPart<'a>>| {
        if let Some(role) = cur_role.take()
            && !cur_parts.is_empty()
        {
            turns.push(GeminiInteractionTurn {
                role,
                content: core::mem::take(cur_parts),
            });
        }
    };
    for step in steps {
        let target_role = match &step {
            GeminiInteractionStep::Thought { .. }
            | GeminiInteractionStep::FunctionCall { .. }
            | GeminiInteractionStep::Content {
                kind: "model_output",
                ..
            } => "model",
            _ => "user",
        };
        if cur_role != Some(target_role) {
            flush(&mut turns, &mut cur_role, &mut cur_parts);
            cur_role = Some(target_role);
        }
        match step {
            GeminiInteractionStep::Content { content, .. } => {
                cur_parts.extend(content.into_iter().map(GeminiTurnPart::Part));
            }
            other => cur_parts.push(GeminiTurnPart::Step(other)),
        }
    }
    flush(&mut turns, &mut cur_role, &mut cur_parts);
    turns
}

fn text_step<'a>(kind: &'static str, text: Cow<'a, str>) -> GeminiInteractionStep<'a> {
    GeminiInteractionStep::Content {
        kind,
        content: vec![GeminiInteractionPart::Text { kind: "text", text }],
    }
}

/// Builds Google Gemini Interactions API (`/v1beta/interactions`) input items directly from `prep`.
pub(crate) fn build_gemini_interactions_input<'a, S: std::hash::BuildHasher>(
    prep: &'a WireHistoryPrep<'a>,
    data_dir: Option<&Path>,
    gemini_uris: &'a HashMap<String, String, S>,
    has_tools: bool,
    options: &crate::providers::StreamRequestOptions<'_>,
) -> Vec<GeminiInteractionStep<'a>> {
    let history = prep.history.as_ref();
    let mut out = Vec::with_capacity(history.len());

    // As in the `OpenAI` builder, chained requests send only the new items.
    for (idx, (node, meta)) in history
        .iter()
        .zip(&prep.metas)
        .enumerate()
        .skip(prep.chain_skip)
    {
        match node.role {
            NodeRole::System if crate::replay_policy::is_branch_fold_record(node) => {
                out.push(text_step("user_input", Cow::Borrowed(&node.content)));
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
                    parts.push(GeminiInteractionPart::Text { kind: "text", text });
                }
                out.push(GeminiInteractionStep::Content {
                    kind: "user_input",
                    content: parts,
                });
            }
            NodeRole::Assistant => push_gemini_interactions_assistant_steps(
                &mut out,
                prep,
                idx,
                options.replay_ctx,
                has_tools,
            ),
            NodeRole::Tool => {
                if let Some(res) = meta.tool_result.as_ref() {
                    if !has_tools {
                        let txt = format_plain_tool_result(&res.name, &node.content, res.is_error);
                        out.push(text_step("user_input", Cow::Owned(txt)));
                    } else if let Some(wire_id) = prep.ids.result(idx) {
                        let (text, atts) = prepare_tool_result_media(
                            node,
                            &res.media_attachments,
                            &prep.retained_images,
                            options.reads,
                            data_dir,
                        );
                        out.push(GeminiInteractionStep::FunctionResult {
                            kind: "function_result",
                            call_id: wire_id,
                            name: &res.name,
                            is_error: res.is_error,
                            result: text,
                        });
                        let media = encode_gemini_interactions_atts(data_dir, gemini_uris, &atts);
                        if !media.is_empty() {
                            out.push(GeminiInteractionStep::Content {
                                kind: "user_input",
                                content: media,
                            });
                        }
                    }
                }
            }
        }
    }
    out
}

fn push_gemini_thought_step<'a>(
    blk: &'a ReasoningBlock,
    emitted_sigs: &mut HashSet<&'a str>,
    out: &mut Vec<GeminiInteractionStep<'a>>,
) {
    let ReasoningBlock::GeminiThought {
        text,
        signature: Some(sig),
    } = blk
    else {
        return;
    };
    if sig.is_empty() {
        return;
    }
    emitted_sigs.insert(sig.as_str());
    let summary = (!text.trim().is_empty()).then_some([GeminiInteractionTextPart {
        kind: "text",
        text: Cow::Borrowed(text.as_str()),
    }]);
    out.push(GeminiInteractionStep::Thought {
        kind: "thought",
        signature: Cow::Borrowed(sig.as_str()),
        summary,
    });
}

fn push_gemini_interactions_assistant_steps<'a>(
    out: &mut Vec<GeminiInteractionStep<'a>>,
    prep: &'a WireHistoryPrep<'a>,
    idx: usize,
    replay_ctx: Option<&ReplayContext>,
    has_tools: bool,
) {
    let Some((node, meta)) = prep.turn(idx) else {
        return;
    };
    let stale = prep.is_stale(idx, node);
    let before_len = out.len();
    let mut emitted_sigs: HashSet<&'a str> = HashSet::new();
    if let Some(ctx) = replay_ctx {
        // Official Gemini Interactions stateless docs: resend prior Gemini `thought` steps even
        // when switching models on the same Gemini provider; the backend manages compatibility.
        if can_replay_gemini_thought(meta.origin.as_ref(), ctx, stale) {
            for blk in &meta.reasoning_blocks {
                push_gemini_thought_step(blk, &mut emitted_sigs, out);
            }
        } else {
            for blk in safe_reasoning_blocks_iter(meta, ctx, stale) {
                push_gemini_thought_step(blk, &mut emitted_sigs, out);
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
        out.push(text_step("model_output", text));
    }
    if has_tools {
        for call in &meta.tool_calls {
            if let Some(wire_id) = prep.ids.call(idx, &call.call_id) {
                // Interactions `function_call` has no `thought_signature` field; verified
                // signatures travel on a preceding `thought` step instead.
                if let Some(ctx) = replay_ctx {
                    let sig =
                        gemini_function_call_signature(call, meta.origin.as_ref(), ctx, stale);
                    if sig != crate::replay_policy::GEMINI_THOUGHT_SIGNATURE_BYPASS
                        && emitted_sigs.insert(sig)
                    {
                        out.push(GeminiInteractionStep::Thought {
                            kind: "thought",
                            signature: Cow::Borrowed(sig),
                            summary: None,
                        });
                    }
                }
                out.push(GeminiInteractionStep::FunctionCall {
                    kind: "function_call",
                    id: wire_id,
                    name: &call.name,
                    arguments: replay_tool_input(&call.arguments_json),
                });
            }
        }
    }
    if out.len() == before_len && !node.content.is_empty() {
        out.push(text_step("model_output", Cow::Borrowed(&node.content)));
    }
}

pub(crate) fn append_gemini_interactions_transient_images<'a>(
    items: &mut Vec<GeminiInteractionStep<'a>>,
    shots: &'a [String],
) {
    if shots.is_empty() {
        return;
    }
    let mut parts = Vec::with_capacity(shots.len().saturating_add(1));
    parts.push(GeminiInteractionPart::Text {
        kind: "text",
        text: Cow::Borrowed(crate::computer_use::TRANSIENT_SCREENSHOT_LABEL),
    });
    for b64 in shots {
        parts.push(GeminiInteractionPart::Data {
            kind: "image",
            data: Cow::Borrowed(b64),
            mime_type: Cow::Borrowed("image/png"),
        });
    }
    if let Some(GeminiInteractionStep::Content {
        kind: "user_input",
        content,
    }) = items.last_mut()
    {
        content.extend(parts);
    } else {
        items.push(GeminiInteractionStep::Content {
            kind: "user_input",
            content: parts,
        });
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
        let make_step = |wrapper: &str, content: Vec<Value>| {
            let mut obj = Map::with_capacity(2);
            obj.insert("type".to_owned(), Value::String(wrapper.to_owned()));
            obj.insert("content".to_owned(), Value::Array(content));
            Value::Object(obj)
        };
        let mut pending: Vec<Value> = Vec::new();
        for part in parts {
            let kind = part.get("type").and_then(Value::as_str).unwrap_or("");
            if is_standalone(kind) {
                if !pending.is_empty() {
                    steps.push(make_step(wrapper, core::mem::take(&mut pending)));
                }
                steps.push(part);
            } else {
                pending.push(part);
            }
        }
        if !pending.is_empty() {
            steps.push(make_step(wrapper, pending));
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
            let mut turn = Map::with_capacity(2);
            turn.insert("role".to_owned(), Value::String(role.to_owned()));
            turn.insert(
                "content".to_owned(),
                Value::Array(core::mem::take(cur_parts)),
            );
            turns.push(Value::Object(turn));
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
                    let mut text_part = Map::with_capacity(2);
                    text_part.insert("type".to_owned(), Value::String("text".to_owned()));
                    text_part.insert("text".to_owned(), Value::String(text.to_owned()));
                    cur_parts.push(Value::Object(text_part));
                }
            }
            _ => cur_parts.push(item),
        }
    }
    flush(&mut turns, &mut cur_role, &mut cur_parts);
    *input = turns;
    true
}

fn encode_gemini_interactions_atts<'a, S: std::hash::BuildHasher>(
    data_dir: Option<&Path>,
    gemini_uris: &'a HashMap<String, String, S>,
    atts: &[&'a StoredAttachment],
) -> Vec<GeminiInteractionPart<'a>> {
    let mut parts = Vec::new();
    let Some(dir) = data_dir else {
        return parts;
    };
    for &att in atts {
        let before = parts.len();
        let block_type = match att.mime_type.split_once('/').map(|(k, _)| k) {
            Some("image") => "image",
            Some("audio") => "audio",
            Some("video") => "video",
            _ => "document",
        };
        if is_office_document(&att.mime_type, &att.name) || is_text_like(&att.mime_type, &att.name)
        {
            if let Some(block) = read_attachment_as_text_block(dir, att) {
                parts.push(GeminiInteractionPart::Text {
                    kind: "text",
                    text: Cow::Owned(block),
                });
            }
        } else if let Some(uri) = gemini_uris.get(&att.blake3_hex).map(String::as_str) {
            parts.push(GeminiInteractionPart::Uri {
                kind: block_type,
                uri,
                mime_type: &att.mime_type,
            });
        } else if let Some(b64) = read_attachment_base64(dir, att) {
            parts.push(GeminiInteractionPart::Data {
                kind: block_type,
                data: Cow::Owned(b64),
                mime_type: Cow::Borrowed(&att.mime_type),
            });
        } else if let Some(block) = read_attachment_as_text_block(dir, att) {
            parts.push(GeminiInteractionPart::Text {
                kind: "text",
                text: Cow::Owned(block),
            });
        }
        if parts.len() == before {
            parts.push(GeminiInteractionPart::Text {
                kind: "text",
                text: Cow::Owned(attachment_not_sent_note(att)),
            });
        }
    }
    parts
}

#[cfg(test)]
pub(crate) fn build_gemini_interactions_input_with_opts<S: std::hash::BuildHasher>(
    history: &[bistre_protocol::NodeRecord],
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
        crate::tool_call_ids::MAX_TOOL_CALL_ID_LEN,
    );
    let steps = build_gemini_interactions_input(&prep, data_dir, gemini_uris, has_tools, options);
    crate::wire_history::serialize_items_to_values(&steps)
}
