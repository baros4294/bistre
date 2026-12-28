//! `OpenAI`-compatible `/chat/completions` typed wire-history builder.

use std::borrow::Cow;
use std::path::Path;

use bistre_protocol::{NodeRole, StoredAttachment};
use serde::Serialize;

use super::openai::OpenAiInputAudio;
use super::{
    format_plain_tool_result, prepare_tool_result_media, prepare_user_turn_attachments,
    prepend_omitted_notes,
};
use crate::attachments::{
    attachment_not_sent_note, read_attachment_as_text_block, read_attachment_base64,
};
use crate::context::parsed_history::{WireHistoryPrep, assistant_text_with_calls};
use crate::replay_policy::{RawJsonValue, ReplayContext};

#[derive(Debug, Serialize)]
#[serde(untagged)]
pub(crate) enum OpenAiCompatContent<'a> {
    Text(Cow<'a, str>),
    Parts(Vec<OpenAiCompatPart<'a>>),
}

#[derive(Debug, Serialize)]
pub(crate) struct OpenAiUrlRef {
    pub(crate) url: String,
}

#[derive(Debug, Serialize)]
#[serde(tag = "type")]
pub(crate) enum OpenAiCompatPart<'a> {
    #[serde(rename = "text")]
    Text { text: Cow<'a, str> },
    #[serde(rename = "image_url")]
    ImageUrl { image_url: OpenAiUrlRef },
    #[serde(rename = "input_audio")]
    InputAudio { input_audio: OpenAiInputAudio },
    #[serde(rename = "video_url")]
    VideoUrl { video_url: OpenAiUrlRef },
}

#[derive(Debug, Serialize)]
pub(crate) struct OpenAiCompatFunction<'a> {
    pub(crate) name: &'a str,
    pub(crate) arguments: &'a str,
}

#[derive(Debug, Serialize)]
pub(crate) struct OpenAiCompatToolCall<'a> {
    pub(crate) id: &'a str,
    #[serde(rename = "type")]
    pub(crate) kind: &'static str,
    pub(crate) function: OpenAiCompatFunction<'a>,
}

#[derive(Debug, Serialize)]
#[serde(untagged)]
pub(crate) enum OpenAiCompatMessage<'a> {
    Simple {
        role: &'static str,
        content: OpenAiCompatContent<'a>,
    },
    Assistant {
        role: &'static str,
        content: Option<Cow<'a, str>>,
        #[serde(skip_serializing_if = "Vec::is_empty")]
        tool_calls: Vec<OpenAiCompatToolCall<'a>>,
        #[serde(skip_serializing_if = "Vec::is_empty")]
        reasoning_details: Vec<&'a RawJsonValue>,
        #[serde(skip_serializing_if = "Option::is_none")]
        reasoning_content: Option<&'a str>,
    },
    Tool {
        role: &'static str,
        tool_call_id: &'a str,
        name: &'a str,
        content: Cow<'a, str>,
    },
}

/// Builds Custom `OpenAI`-Compatible `/chat/completions` messages directly from `prep`.
pub(crate) fn build_openai_compat_messages<'a>(
    prep: &'a WireHistoryPrep<'a>,
    data_dir: Option<&Path>,
    replay_ctx: Option<&ReplayContext>,
    openrouter: bool,
    reads: Option<crate::registry::ModalitySet>,
    has_tools: bool,
) -> Vec<OpenAiCompatMessage<'a>> {
    let history = prep.history.as_ref();
    let mut out = Vec::with_capacity(history.len().saturating_add(1));

    for (idx, (node, meta)) in history.iter().zip(&prep.metas).enumerate() {
        match node.role {
            NodeRole::System if crate::replay_policy::is_branch_fold_record(node) => {
                out.push(OpenAiCompatMessage::Simple {
                    role: "user",
                    content: OpenAiCompatContent::Text(Cow::Borrowed(&node.content)),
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
                    None => OpenAiCompatContent::Text(text),
                    Some(dir) => {
                        let mut parts =
                            encode_compat_user_attachments(dir, &atts, reads, openrouter);
                        if !text.is_empty() {
                            parts.push(OpenAiCompatPart::Text { text });
                        }
                        OpenAiCompatContent::Parts(parts)
                    }
                };
                out.push(OpenAiCompatMessage::Simple {
                    role: "user",
                    content,
                });
            }
            NodeRole::Assistant => {
                if let Some(msg) =
                    build_compat_assistant_message(prep, idx, replay_ctx, openrouter, has_tools)
                {
                    out.push(msg);
                }
            }
            NodeRole::Tool => {
                if let Some(res) = meta.tool_result.as_ref() {
                    if !has_tools {
                        let txt = format_plain_tool_result(&res.name, &node.content, res.is_error);
                        out.push(OpenAiCompatMessage::Simple {
                            role: "user",
                            content: OpenAiCompatContent::Text(Cow::Owned(txt)),
                        });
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
                        out.push(OpenAiCompatMessage::Tool {
                            role: "tool",
                            tool_call_id: wire_id,
                            name: &res.name,
                            content,
                        });
                    }
                }
            }
        }
    }
    out
}

pub(crate) fn append_openai_compat_transient_images(
    items: &mut Vec<OpenAiCompatMessage<'_>>,
    shots: &[String],
) {
    if shots.is_empty() {
        return;
    }
    let mut parts = Vec::with_capacity(shots.len().saturating_add(1));
    parts.push(OpenAiCompatPart::Text {
        text: Cow::Borrowed(crate::computer_use::TRANSIENT_SCREENSHOT_LABEL),
    });
    for b64 in shots {
        parts.push(OpenAiCompatPart::ImageUrl {
            image_url: OpenAiUrlRef {
                url: format!("data:image/png;base64,{b64}"),
            },
        });
    }
    items.push(OpenAiCompatMessage::Simple {
        role: "user",
        content: OpenAiCompatContent::Parts(parts),
    });
}

fn encode_compat_user_attachments<'a>(
    dir: &Path,
    atts: &[&StoredAttachment],
    reads: Option<crate::registry::ModalitySet>,
    openrouter: bool,
) -> Vec<OpenAiCompatPart<'a>> {
    atts.iter()
        .copied()
        .map(|att| {
            if att.mime_type.starts_with("image/") {
                read_attachment_base64(dir, att).map_or_else(
                    || OpenAiCompatPart::Text {
                        text: Cow::Owned(attachment_not_sent_note(att)),
                    },
                    |b64| OpenAiCompatPart::ImageUrl {
                        image_url: OpenAiUrlRef {
                            url: format!("data:{};base64,{b64}", att.mime_type),
                        },
                    },
                )
            } else if let Some(part) = compat_media_part(dir, att, reads, openrouter) {
                part
            } else if let Some(block) = read_attachment_as_text_block(dir, att) {
                OpenAiCompatPart::Text {
                    text: Cow::Owned(block),
                }
            } else {
                OpenAiCompatPart::Text {
                    text: Cow::Owned(format!("[Attachment: {} ({})]", att.name, att.mime_type)),
                }
            }
        })
        .collect()
}

fn build_compat_assistant_message<'a>(
    prep: &'a WireHistoryPrep<'a>,
    idx: usize,
    replay_ctx: Option<&ReplayContext>,
    openrouter: bool,
    has_tools: bool,
) -> Option<OpenAiCompatMessage<'a>> {
    let (node, meta) = prep.turn(idx)?;
    let text = assistant_text_with_calls(
        &node.content,
        meta,
        replay_ctx,
        prep.last_asst == Some(idx),
        has_tools,
    );
    let stale = prep.is_stale(idx, node);
    let tool_calls: Vec<OpenAiCompatToolCall<'a>> = if has_tools {
        meta.tool_calls
            .iter()
            .filter_map(|c| {
                let wire_id = prep.ids.call(idx, &c.call_id)?;
                Some(OpenAiCompatToolCall {
                    id: wire_id,
                    kind: "function",
                    function: OpenAiCompatFunction {
                        name: &c.name,
                        arguments: &c.arguments_json,
                    },
                })
            })
            .collect()
    } else {
        Vec::new()
    };
    let content = if tool_calls.is_empty() || !text.is_empty() {
        Some(text)
    } else {
        None
    };
    let mut reasoning_details = Vec::new();
    let mut reasoning_content = None;
    if openrouter && let Some(ctx) = replay_ctx {
        reasoning_details = crate::reasoning_details::replay_for_target(meta, ctx, stale);
    } else if !openrouter && !stale {
        let allow_reasoning = if tool_calls.is_empty() {
            meta.replay_reasoning_content
        } else {
            replay_ctx.is_some_and(|ctx| {
                crate::replay_policy::can_replay_opaque_reasoning(meta.origin.as_ref(), ctx, false)
            })
        };
        if allow_reasoning {
            reasoning_content = meta.thinking_text.as_deref().filter(|s| !s.is_empty());
        }
    }
    Some(OpenAiCompatMessage::Assistant {
        role: "assistant",
        content,
        tool_calls,
        reasoning_details,
        reasoning_content,
    })
}

pub(super) fn audio_format(subtype: &str, openrouter: bool) -> Option<&'static str> {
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
fn compat_media_part<'a>(
    dir: &Path,
    att: &StoredAttachment,
    reads: Option<crate::registry::ModalitySet>,
    openrouter: bool,
) -> Option<OpenAiCompatPart<'a>> {
    use crate::registry::Modality;
    let reads = reads?;
    let (kind, subtype) = att.mime_type.split_once('/')?;
    match kind {
        "audio" if reads.contains(Modality::Audio) => {
            let format = audio_format(subtype, openrouter)?;
            let data = read_attachment_base64(dir, att)?;
            Some(OpenAiCompatPart::InputAudio {
                input_audio: OpenAiInputAudio { data, format },
            })
        }
        "video" if openrouter && reads.contains(Modality::Video) => {
            let data = read_attachment_base64(dir, att)?;
            Some(OpenAiCompatPart::VideoUrl {
                video_url: OpenAiUrlRef {
                    url: format!("data:{};base64,{data}", att.mime_type),
                },
            })
        }
        _ => None,
    }
}

#[cfg(test)]
pub(crate) fn build_openai_compat_messages_with_opts(
    history: &[bistre_protocol::NodeRecord],
    data_dir: Option<&Path>,
    replay_ctx: Option<&ReplayContext>,
    openrouter: bool,
    reads: Option<crate::registry::ModalitySet>,
    has_tools: bool,
) -> Vec<serde_json::Value> {
    let prep = WireHistoryPrep::new(
        history,
        0,
        replay_ctx,
        crate::tool_call_ids::OPENAI_CHAT_MAX_TOOL_CALL_ID_LEN,
    );
    let msgs =
        build_openai_compat_messages(&prep, data_dir, replay_ctx, openrouter, reads, has_tools);
    super::serialize_items_to_values(&msgs)
}
