//! Typed wire payload structures for the Anthropic Messages API (`messages`).

use std::borrow::Cow;

use serde::Serialize;

use super::ToolInputWire;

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

pub(super) fn text_block(text: Cow<'_, str>) -> AnthropicBlock<'_> {
    AnthropicBlock::Text {
        kind: "text",
        text,
        cache_control: None,
    }
}

pub(super) fn into_blocks(content: AnthropicContent<'_>) -> Vec<AnthropicBlock<'_>> {
    match content {
        AnthropicContent::Blocks(blocks) => blocks,
        AnthropicContent::Text(s) if s.is_empty() => Vec::new(),
        AnthropicContent::Text(s) => vec![text_block(s)],
    }
}

#[cfg(test)]
mod tests {
    use std::borrow::Cow;

    use super::{AnthropicBlock, AnthropicCacheControl, AnthropicContent, AnthropicMessage};

    #[test]
    fn trailing_cache_control_skips_empty_text_and_thinking_blocks() {
        let cc = AnthropicCacheControl {
            kind: "ephemeral",
            ttl: None,
        };
        let mut empty = AnthropicMessage {
            role: "user",
            content: AnthropicContent::Text(Cow::Borrowed("")),
        };
        empty.apply_trailing_cache_control(cc);
        assert!(matches!(empty.content, AnthropicContent::Text(ref s) if s.is_empty()));

        let mut msg = AnthropicMessage {
            role: "assistant",
            content: AnthropicContent::Blocks(vec![
                AnthropicBlock::Text {
                    kind: "text",
                    text: Cow::Borrowed("answer"),
                    cache_control: None,
                },
                AnthropicBlock::Thinking {
                    kind: "thinking",
                    thinking: "plan",
                    signature: "sig",
                },
            ]),
        };
        msg.apply_trailing_cache_control(cc);
        let AnthropicContent::Blocks(blocks) = msg.content else {
            unreachable!("expected Blocks");
        };
        assert!(matches!(
            blocks.first(),
            Some(AnthropicBlock::Text {
                cache_control: Some(_),
                ..
            })
        ));
    }

    #[test]
    fn anthropic_messages_recover_malformed_tool_input_and_drop_orphan_results() {
        use std::collections::HashMap;

        use bistre_protocol::{NodeRecord, NodeRole};
        use serde_json::json;

        use super::super::anthropic::build_anthropic_messages_with_opts;

        let refs: HashMap<String, String> = HashMap::new();
        let mk =
            |id: &str, role: NodeRole, content: &str, meta: Option<serde_json::Value>| NodeRecord {
                id: id.to_owned(),
                thread_id: "t1".to_owned(),
                parent_id: None,
                role,
                content: content.to_owned(),
                provider_meta_json: meta.map(|v| v.to_string()),
                created_at_ms: 0,
            };
        let history = vec![
            mk("u1", NodeRole::User, "go", None),
            mk(
                "a1",
                NodeRole::Assistant,
                "",
                Some(json!({
                    "tool_calls": [{"call_id": "c1", "name": "ls", "arguments_json": "not-json"}]
                })),
            ),
            mk(
                "t1",
                NodeRole::Tool,
                "out",
                Some(json!({"tool_result": {"call_id": "c1", "name": "ls", "is_error": false}})),
            ),
            mk(
                "t2",
                NodeRole::Tool,
                "orphan",
                Some(json!({"tool_result": {"call_id": "ghost", "name": "ls", "is_error": false}})),
            ),
        ];
        let msgs = build_anthropic_messages_with_opts(&history, None, &refs, None, None, true);
        assert_eq!(msgs.len(), 3);
        let input = msgs
            .get(1)
            .and_then(|m| m.get("content"))
            .and_then(serde_json::Value::as_array)
            .and_then(|arr| arr.first())
            .and_then(|b| b.get("input"));
        assert_eq!(input, Some(&json!({"INVALID_JSON": "not-json"})));
        let results = msgs
            .get(2)
            .and_then(|m| m.get("content"))
            .and_then(serde_json::Value::as_array);
        assert_eq!(results.map(Vec::len), Some(1));
    }
}
