//! Anthropic Messages API typed wire-history builder.

use std::borrow::Cow;
use std::collections::HashMap;
use std::path::Path;

use bistre_protocol::{NodeRole, StoredAttachment};
use serde::Serialize;

use super::{
    ToolInputWire, format_plain_tool_result, prepare_tool_result_media,
    prepare_user_turn_attachments, replay_tool_input,
};
use crate::attachments::{
    attachment_not_sent_note, read_attachment_as_text_block, read_attachment_base64_for_dialect,
};
use crate::context::parsed_history::{WireHistoryPrep, assistant_text_with_calls};
use crate::replay_policy::{
    ReasoningBlock, ReplayContext, StoredToolCall, safe_reasoning_blocks_iter,
};

#[derive(Debug, Serialize)]
#[serde(tag = "type")]
pub(crate) enum AnthropicMediaSource<'a> {
    #[serde(rename = "file")]
    File { file_id: &'a str },
    #[serde(rename = "base64")]
    Base64 {
        media_type: Cow<'a, str>,
        data: Cow<'a, str>,
    },
}

#[derive(Debug, Serialize)]
#[serde(untagged)]
pub(crate) enum AnthropicContent<'a> {
    Text(Cow<'a, str>),
    Blocks(Vec<AnthropicBlock<'a>>),
}

#[derive(Debug, Clone, Copy, Serialize)]
pub(crate) struct AnthropicCacheControl {
    #[serde(rename = "type")]
    pub(crate) kind: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) ttl: Option<&'static str>,
}

#[derive(Debug, Serialize)]
#[serde(untagged)]
pub(crate) enum AnthropicBlock<'a> {
    Text {
        #[serde(rename = "type")]
        kind: &'static str,
        text: Cow<'a, str>,
        #[serde(skip_serializing_if = "Option::is_none")]
        cache_control: Option<AnthropicCacheControl>,
    },
    Media {
        #[serde(rename = "type")]
        kind: &'static str,
        source: AnthropicMediaSource<'a>,
        #[serde(skip_serializing_if = "Option::is_none")]
        cache_control: Option<AnthropicCacheControl>,
    },
    Thinking {
        #[serde(rename = "type")]
        kind: &'static str,
        thinking: &'a str,
        signature: &'a str,
    },
    RedactedThinking {
        #[serde(rename = "type")]
        kind: &'static str,
        data: &'a str,
    },
    Compaction {
        #[serde(rename = "type")]
        kind: &'static str,
        content: &'a str,
        #[serde(skip_serializing_if = "Option::is_none")]
        cache_control: Option<AnthropicCacheControl>,
    },
    ToolUse {
        #[serde(rename = "type")]
        kind: &'static str,
        id: &'a str,
        name: &'a str,
        input: ToolInputWire<'a>,
        #[serde(skip_serializing_if = "Option::is_none")]
        cache_control: Option<AnthropicCacheControl>,
    },
    ToolResult {
        #[serde(rename = "type")]
        kind: &'static str,
        tool_use_id: &'a str,
        content: AnthropicContent<'a>,
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        is_error: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        cache_control: Option<AnthropicCacheControl>,
    },
}

impl AnthropicBlock<'_> {
    fn set_cache_control(&mut self, cc: AnthropicCacheControl) -> bool {
        match self {
            Self::Text { cache_control, .. }
            | Self::Media { cache_control, .. }
            | Self::Compaction { cache_control, .. }
            | Self::ToolUse { cache_control, .. }
            | Self::ToolResult { cache_control, .. } => {
                cache_control.get_or_insert(cc);
                true
            }
            Self::Thinking { .. } | Self::RedactedThinking { .. } => false,
        }
    }
}

#[derive(Debug, Serialize)]
pub(crate) struct AnthropicMessage<'a> {
    pub(crate) role: &'static str,
    pub(crate) content: AnthropicContent<'a>,
}

impl AnthropicMessage<'_> {
    /// Attaches block-level `cache_control` to the trailing non-thinking content block.
    pub(crate) fn apply_trailing_cache_control(&mut self, cc: AnthropicCacheControl) {
        match &mut self.content {
            AnthropicContent::Text(text) if !text.is_empty() => {
                let s = core::mem::replace(text, Cow::Borrowed(""));
                self.content = AnthropicContent::Blocks(vec![AnthropicBlock::Text {
                    kind: "text",
                    text: s,
                    cache_control: Some(cc),
                }]);
            }
            AnthropicContent::Blocks(blocks) => {
                for block in blocks.iter_mut().rev() {
                    if block.set_cache_control(cc) {
                        break;
                    }
                }
            }
            AnthropicContent::Text(_) => {}
        }
    }
}

fn text_block(text: Cow<'_, str>) -> AnthropicBlock<'_> {
    AnthropicBlock::Text {
        kind: "text",
        text,
        cache_control: None,
    }
}

fn into_blocks(content: AnthropicContent<'_>) -> Vec<AnthropicBlock<'_>> {
    match content {
        AnthropicContent::Blocks(blocks) => blocks,
        AnthropicContent::Text(s) if s.is_empty() => Vec::new(),
        AnthropicContent::Text(s) => vec![text_block(s)],
    }
}

fn push_anthropic_message<'a>(out: &mut Vec<AnthropicMessage<'a>>, msg: AnthropicMessage<'a>) {
    let same_role = out.last().is_some_and(|prev| prev.role == msg.role);
    if !same_role {
        out.push(msg);
        return;
    }
    let is_assistant = msg.role == "assistant";
    let mut next_blocks = into_blocks(msg.content);
    if is_assistant {
        next_blocks.retain(|b| {
            !matches!(
                b,
                AnthropicBlock::Thinking { .. } | AnthropicBlock::RedactedThinking { .. }
            )
        });
    }
    if next_blocks.is_empty() {
        return;
    }
    if let Some(prev) = out.last_mut() {
        let prev_content =
            core::mem::replace(&mut prev.content, AnthropicContent::Blocks(Vec::new()));
        let mut merged = into_blocks(prev_content);
        merged.extend(next_blocks);
        prev.content = AnthropicContent::Blocks(merged);
    }
}

fn anthropic_tool_result_message<'a>(
    prep: &'a WireHistoryPrep<'a>,
    start: usize,
    reads: Option<crate::registry::ModalitySet>,
    data_dir: Option<&Path>,
    has_tools: bool,
) -> (usize, Option<AnthropicMessage<'a>>) {
    let history = prep.history.as_ref();
    let mut result_blocks: Vec<AnthropicBlock<'a>> = Vec::new();
    let mut plain_lines: Vec<String> = Vec::new();
    let mut i = start;
    while let Some(tnode) = history.get(i).filter(|n| n.role == NodeRole::Tool) {
        if let Some(res) = prep.metas.get(i).and_then(|m| m.tool_result.as_ref()) {
            if !has_tools {
                plain_lines.push(format_plain_tool_result(
                    &res.name,
                    &tnode.content,
                    res.is_error,
                ));
            } else if let Some(wire_id) = prep.ids.result(i) {
                let (text, media) = prepare_tool_result_media(
                    tnode,
                    &res.media_attachments,
                    &prep.retained_images,
                    reads,
                    data_dir,
                );
                let content = match data_dir.filter(|_| !media.is_empty()) {
                    None => AnthropicContent::Text(text),
                    Some(dir) => {
                        let mut blocks = vec![text_block(text)];
                        blocks.extend(encode_anthropic_attachments_with_refs::<
                            std::collections::hash_map::RandomState,
                        >(dir, None, &media));
                        AnthropicContent::Blocks(blocks)
                    }
                };
                result_blocks.push(AnthropicBlock::ToolResult {
                    kind: "tool_result",
                    tool_use_id: wire_id,
                    content,
                    is_error: res.is_error,
                    cache_control: None,
                });
            }
        }
        i += 1;
    }
    let msg = if !plain_lines.is_empty() {
        Some(AnthropicMessage {
            role: "user",
            content: AnthropicContent::Text(Cow::Owned(plain_lines.join("\n\n"))),
        })
    } else if !result_blocks.is_empty() {
        Some(AnthropicMessage {
            role: "user",
            content: AnthropicContent::Blocks(result_blocks),
        })
    } else {
        None
    };
    (i, msg)
}

fn build_anthropic_assistant_message<'a>(
    prep: &'a WireHistoryPrep<'a>,
    idx: usize,
    replay_ctx: Option<&ReplayContext>,
    has_tools: bool,
) -> Option<AnthropicMessage<'a>> {
    let (node, meta) = prep.turn(idx)?;
    let stale = prep.is_stale(idx, node);
    let mut blocks: Vec<AnthropicBlock<'a>> = Vec::new();
    if let Some(ctx) = replay_ctx {
        for blk in safe_reasoning_blocks_iter(meta, ctx, stale) {
            match blk {
                ReasoningBlock::AnthropicThinking {
                    thinking,
                    signature,
                } => blocks.push(AnthropicBlock::Thinking {
                    kind: "thinking",
                    thinking: thinking.as_str(),
                    signature: signature.as_str(),
                }),
                ReasoningBlock::AnthropicRedactedThinking { data } => {
                    blocks.push(AnthropicBlock::RedactedThinking {
                        kind: "redacted_thinking",
                        data: data.as_str(),
                    });
                }
                ReasoningBlock::AnthropicCompaction { content } => {
                    blocks.push(AnthropicBlock::Compaction {
                        kind: "compaction",
                        content: content.as_str(),
                        cache_control: None,
                    });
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
    let active_calls: Vec<(&'a StoredToolCall, &'a str)> = if has_tools {
        meta.tool_calls
            .iter()
            .filter_map(|c| prep.ids.call(idx, &c.call_id).map(|w| (c, w)))
            .collect()
    } else {
        Vec::new()
    };
    if blocks.is_empty() && active_calls.is_empty() {
        return Some(AnthropicMessage {
            role: "assistant",
            content: AnthropicContent::Text(text),
        });
    }
    if !text.is_empty() {
        blocks.push(text_block(text));
    }
    for (call, wire_id) in active_calls {
        blocks.push(AnthropicBlock::ToolUse {
            kind: "tool_use",
            id: wire_id,
            name: &call.name,
            input: replay_tool_input(&call.arguments_json),
            cache_control: None,
        });
    }
    (!blocks.is_empty()).then_some(AnthropicMessage {
        role: "assistant",
        content: AnthropicContent::Blocks(blocks),
    })
}

/// Builds Anthropic Messages API `messages` directly from `prep`.
pub(crate) fn build_anthropic_messages<'a, S: std::hash::BuildHasher>(
    prep: &'a WireHistoryPrep<'a>,
    data_dir: Option<&Path>,
    remote_refs: &'a HashMap<String, String, S>,
    replay_ctx: Option<&ReplayContext>,
    reads: Option<crate::registry::ModalitySet>,
    has_tools: bool,
) -> Vec<AnthropicMessage<'a>> {
    let mut out = Vec::with_capacity(prep.history.len());
    let mut i = 0_usize;
    while let Some((node, meta)) = prep.turn(i) {
        match node.role {
            NodeRole::System if crate::replay_policy::is_branch_fold_record(node) => {
                push_anthropic_message(
                    &mut out,
                    AnthropicMessage {
                        role: "user",
                        content: AnthropicContent::Blocks(vec![text_block(Cow::Borrowed(
                            &node.content,
                        ))]),
                    },
                );
                i += 1;
            }
            NodeRole::System | NodeRole::Unknown => {
                i += 1;
            }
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
                    None => AnthropicContent::Text(text),
                    Some(dir) => {
                        let mut blocks =
                            encode_anthropic_attachments_with_refs(dir, Some(remote_refs), &atts);
                        if !text.is_empty() {
                            blocks.push(text_block(text));
                        }
                        AnthropicContent::Blocks(blocks)
                    }
                };
                push_anthropic_message(
                    &mut out,
                    AnthropicMessage {
                        role: "user",
                        content,
                    },
                );
                i += 1;
            }
            NodeRole::Assistant => {
                if let Some(msg) = build_anthropic_assistant_message(prep, i, replay_ctx, has_tools)
                {
                    push_anthropic_message(&mut out, msg);
                }
                i += 1;
            }
            NodeRole::Tool => {
                let (next_i, msg) =
                    anthropic_tool_result_message(prep, i, reads, data_dir, has_tools);
                if let Some(val) = msg {
                    push_anthropic_message(&mut out, val);
                }
                i = next_i;
            }
        }
    }
    out
}

pub(crate) fn append_anthropic_transient_images<'a>(
    items: &mut Vec<AnthropicMessage<'a>>,
    shots: &'a [String],
) {
    if shots.is_empty() {
        return;
    }
    let mut blocks = Vec::with_capacity(shots.len().saturating_add(1));
    blocks.push(text_block(Cow::Borrowed(
        crate::computer_use::TRANSIENT_SCREENSHOT_LABEL,
    )));
    for b64 in shots {
        blocks.push(AnthropicBlock::Media {
            kind: "image",
            source: AnthropicMediaSource::Base64 {
                media_type: Cow::Borrowed("image/png"),
                data: Cow::Borrowed(b64),
            },
            cache_control: None,
        });
    }
    if let Some(last) = items.last_mut()
        && last.role == "user"
        && let AnthropicContent::Blocks(arr) = &mut last.content
    {
        arr.extend(blocks);
    } else {
        items.push(AnthropicMessage {
            role: "user",
            content: AnthropicContent::Blocks(blocks),
        });
    }
}

fn encode_anthropic_attachments_with_refs<'a, S: std::hash::BuildHasher>(
    dir: &Path,
    remote_refs: Option<&'a HashMap<String, String, S>>,
    atts: &[&'a StoredAttachment],
) -> Vec<AnthropicBlock<'a>> {
    let mut blocks = Vec::with_capacity(atts.len());
    for &att in atts {
        let before = blocks.len();
        let is_img = att.mime_type.starts_with("image/");
        let is_pdf = att.mime_type == "application/pdf";
        let kind = if is_img { "image" } else { "document" };
        if let Some(file_id) =
            remote_refs.and_then(|refs| refs.get(&att.blake3_hex).map(String::as_str))
        {
            blocks.push(AnthropicBlock::Media {
                kind,
                source: AnthropicMediaSource::File { file_id },
                cache_control: None,
            });
        } else if is_img || is_pdf {
            if let Ok(b64) = read_attachment_base64_for_dialect(
                dir,
                att,
                bistre_protocol::ProviderDialect::Anthropic,
            ) {
                blocks.push(AnthropicBlock::Media {
                    kind,
                    source: AnthropicMediaSource::Base64 {
                        media_type: Cow::Borrowed(&att.mime_type),
                        data: Cow::Owned(b64),
                    },
                    cache_control: None,
                });
            }
        } else if let Some(block) = read_attachment_as_text_block(dir, att) {
            blocks.push(text_block(Cow::Owned(block)));
        } else {
            blocks.push(text_block(Cow::Owned(format!(
                "[Attachment: {} ({})]",
                att.name, att.mime_type
            ))));
        }
        if blocks.len() == before {
            blocks.push(text_block(Cow::Owned(attachment_not_sent_note(att))));
        }
    }
    blocks
}

#[cfg(test)]
pub(crate) fn build_anthropic_messages_with_opts<S: std::hash::BuildHasher>(
    history: &[bistre_protocol::NodeRecord],
    data_dir: Option<&Path>,
    remote_refs: &HashMap<String, String, S>,
    replay_ctx: Option<&ReplayContext>,
    reads: Option<crate::registry::ModalitySet>,
    has_tools: bool,
) -> Vec<serde_json::Value> {
    let prep = WireHistoryPrep::new(
        history,
        0,
        replay_ctx,
        crate::tool_call_ids::MAX_TOOL_CALL_ID_LEN,
    );
    let msgs = build_anthropic_messages(&prep, data_dir, remote_refs, replay_ctx, reads, has_tools);
    super::serialize_items_to_values(&msgs)
}
