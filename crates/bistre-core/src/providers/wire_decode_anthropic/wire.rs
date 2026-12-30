//! Zero-DOM serde wire schema and closed event/block/delta enums for Anthropic Messages API.

use bistre_protocol::ThinDeserialize;
use std::borrow::Cow;

use bistre_protocol::finish::{OptCode, OptStr, OptU64, WireError};
use serde::Deserialize;
use serde::de::IgnoredAny;
use serde_json::value::RawValue;

use super::super::wire_parse::{WireAnnotation, WireUsage};

/// Closed set of top-level Anthropic SSE and plain-JSON frame types.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum AnthropicEventKind {
    MessageStart,
    ContentBlockStart,
    ContentBlockDelta,
    ContentBlockStop,
    MessageDelta,
    MessageStop,
    Error,
    Message,
    Other,
}

impl AnthropicEventKind {
    #[must_use]
    pub(super) fn parse(raw: &str) -> Self {
        match raw {
            "message_start" => Self::MessageStart,
            "content_block_start" => Self::ContentBlockStart,
            "content_block_delta" => Self::ContentBlockDelta,
            "content_block_stop" => Self::ContentBlockStop,
            "message_delta" => Self::MessageDelta,
            "message_stop" => Self::MessageStop,
            "error" => Self::Error,
            "message" => Self::Message,
            _ => Self::Other,
        }
    }
}

/// Closed set of Anthropic `content_block_delta` delta payload types.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum AnthropicDeltaKind {
    Text,
    Thinking,
    Signature,
    InputJson,
    Compaction,
    Other,
}

impl AnthropicDeltaKind {
    #[must_use]
    pub(super) fn parse(raw: &str) -> Self {
        match raw {
            "text_delta" => Self::Text,
            "thinking_delta" => Self::Thinking,
            "signature_delta" => Self::Signature,
            "input_json_delta" => Self::InputJson,
            "compaction_delta" => Self::Compaction,
            _ => Self::Other,
        }
    }
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
pub(super) struct AnthropicMessageStart<'a> {
    pub(super) id: OptStr<'a>,
    pub(super) speed: OptStr<'a>,
    pub(super) usage: Option<WireUsage<'a>>,
}

pub(super) enum AnthropicBlockContent<'a> {
    Text(Cow<'a, str>),
    Items(Vec<WireAnnotation<'a>>),
    Other(IgnoredAny),
}

impl<'de: 'a, 'a> Deserialize<'de> for AnthropicBlockContent<'a> {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct BlockContentVisitor;
        impl<'de> serde::de::Visitor<'de> for BlockContentVisitor {
            type Value = AnthropicBlockContent<'de>;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a string, annotation array, or ignored JSON value")
            }

            fn visit_borrowed_str<E: serde::de::Error>(
                self,
                v: &'de str,
            ) -> Result<Self::Value, E> {
                Ok(AnthropicBlockContent::Text(Cow::Borrowed(v)))
            }

            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(AnthropicBlockContent::Text(Cow::Owned(v.to_owned())))
            }

            fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(AnthropicBlockContent::Text(Cow::Owned(v)))
            }

            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                let mut items = Vec::new();
                while let Some(item) = seq.next_element::<WireAnnotation<'de>>()? {
                    items.push(item);
                }
                Ok(AnthropicBlockContent::Items(items))
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(AnthropicBlockContent::Other(IgnoredAny))
            }

            fn visit_bool<E: serde::de::Error>(self, _v: bool) -> Result<Self::Value, E> {
                Ok(AnthropicBlockContent::Other(IgnoredAny))
            }

            fn visit_i64<E: serde::de::Error>(self, _v: i64) -> Result<Self::Value, E> {
                Ok(AnthropicBlockContent::Other(IgnoredAny))
            }

            fn visit_u64<E: serde::de::Error>(self, _v: u64) -> Result<Self::Value, E> {
                Ok(AnthropicBlockContent::Other(IgnoredAny))
            }

            fn visit_f64<E: serde::de::Error>(self, _v: f64) -> Result<Self::Value, E> {
                Ok(AnthropicBlockContent::Other(IgnoredAny))
            }

            fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(AnthropicBlockContent::Other(IgnoredAny))
            }

            fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(AnthropicBlockContent::Other(IgnoredAny))
            }
        }
        deserializer.deserialize_any(BlockContentVisitor)
    }
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
pub(super) struct AnthropicContentBlock<'a> {
    #[thin_serde(rename = "type")]
    pub(super) kind: OptStr<'a>,
    pub(super) id: OptStr<'a>,
    pub(super) name: OptStr<'a>,
    pub(super) text: OptStr<'a>,
    pub(super) thinking: OptStr<'a>,
    pub(super) signature: OptStr<'a>,
    pub(super) data: OptStr<'a>,
    pub(super) tool_use_id: OptStr<'a>,
    pub(super) content: Option<AnthropicBlockContent<'a>>,
    pub(super) input: Option<&'a RawValue>,
    pub(super) citations: Option<Vec<WireAnnotation<'a>>>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
pub(super) struct AnthropicDelta<'a> {
    #[thin_serde(rename = "type")]
    pub(super) kind: OptStr<'a>,
    pub(super) text: OptStr<'a>,
    pub(super) thinking: OptStr<'a>,
    pub(super) signature: OptStr<'a>,
    pub(super) partial_json: OptStr<'a>,
    pub(super) content: OptStr<'a>,
    pub(super) stop_reason: OptStr<'a>,
    pub(super) citation: Option<WireAnnotation<'a>>,
    pub(super) citations: Option<Vec<WireAnnotation<'a>>>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
pub(super) struct AnthropicFrame<'a> {
    #[thin_serde(rename = "type")]
    pub(super) kind: OptStr<'a>,
    pub(super) code: OptCode<'a>,
    pub(super) status: OptStr<'a>,
    pub(super) id: OptStr<'a>,
    pub(super) speed: OptStr<'a>,
    pub(super) index: OptU64,
    pub(super) stop_reason: OptStr<'a>,
    pub(super) message: Option<AnthropicMessageField<'a>>,
    pub(super) usage: Option<WireUsage<'a>>,
    pub(super) content_block: Option<AnthropicContentBlock<'a>>,
    pub(super) delta: Option<AnthropicDelta<'a>>,
    pub(super) content: Option<Vec<AnthropicContentBlock<'a>>>,
    pub(super) error: Option<WireError<'a>>,
}

pub(super) enum AnthropicMessageField<'a> {
    Start(Box<AnthropicMessageStart<'a>>),
    Text(Cow<'a, str>),
    Other(IgnoredAny),
}

impl<'de: 'a, 'a> Deserialize<'de> for AnthropicMessageField<'a> {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct MessageFieldVisitor;
        impl<'de> serde::de::Visitor<'de> for MessageFieldVisitor {
            type Value = AnthropicMessageField<'de>;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a message_start object, string, or ignored JSON value")
            }

            fn visit_borrowed_str<E: serde::de::Error>(
                self,
                v: &'de str,
            ) -> Result<Self::Value, E> {
                Ok(AnthropicMessageField::Text(Cow::Borrowed(v)))
            }

            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(AnthropicMessageField::Text(Cow::Owned(v.to_owned())))
            }

            fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(AnthropicMessageField::Text(Cow::Owned(v)))
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                map: A,
            ) -> Result<Self::Value, A::Error> {
                AnthropicMessageStart::deserialize(serde::de::value::MapAccessDeserializer::new(
                    map,
                ))
                .map(|m| AnthropicMessageField::Start(Box::new(m)))
            }

            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(AnthropicMessageField::Other(IgnoredAny))
            }

            fn visit_bool<E: serde::de::Error>(self, _v: bool) -> Result<Self::Value, E> {
                Ok(AnthropicMessageField::Other(IgnoredAny))
            }

            fn visit_i64<E: serde::de::Error>(self, _v: i64) -> Result<Self::Value, E> {
                Ok(AnthropicMessageField::Other(IgnoredAny))
            }

            fn visit_u64<E: serde::de::Error>(self, _v: u64) -> Result<Self::Value, E> {
                Ok(AnthropicMessageField::Other(IgnoredAny))
            }

            fn visit_f64<E: serde::de::Error>(self, _v: f64) -> Result<Self::Value, E> {
                Ok(AnthropicMessageField::Other(IgnoredAny))
            }

            fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(AnthropicMessageField::Other(IgnoredAny))
            }

            fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(AnthropicMessageField::Other(IgnoredAny))
            }
        }
        deserializer.deserialize_any(MessageFieldVisitor)
    }
}
