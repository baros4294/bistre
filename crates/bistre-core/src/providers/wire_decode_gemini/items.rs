//! Gemini Interactions wire structs and summary/plain-JSON output item decoding (zero-DOM).

use bistre_protocol::ThinDeserialize;
use std::borrow::Cow;

use bistre_protocol::finish::OptStr;
use serde::Deserialize;
use serde::de::IgnoredAny;
use serde_json::value::RawValue;

use super::super::wire_parse::{WireAnnotation, absorb_wire_annotation, is_non_empty_json_object};
use super::super::wire_stream::{DecodedFrame, StreamState};
use super::interactions::{
    first_non_empty, gemini_server_tool_kind, gemini_server_tool_result_kind,
};
use crate::replay_policy::ReasoningBlock;

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
pub(super) struct GeminiTextPart<'a> {
    #[thin_serde(rename = "type")]
    pub(super) kind: OptStr<'a>,
    pub(super) text: OptStr<'a>,
}

pub(super) enum GeminiThoughtSummary<'a> {
    Text(Cow<'a, str>),
    Parts(Vec<GeminiTextPart<'a>>),
    Other(IgnoredAny),
}

impl<'de: 'a, 'a> Deserialize<'de> for GeminiThoughtSummary<'a> {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ThoughtSummaryVisitor;
        impl<'de> serde::de::Visitor<'de> for ThoughtSummaryVisitor {
            type Value = GeminiThoughtSummary<'de>;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a string, array of thought parts, or ignored JSON value")
            }

            fn visit_borrowed_str<E: serde::de::Error>(
                self,
                v: &'de str,
            ) -> Result<Self::Value, E> {
                Ok(GeminiThoughtSummary::Text(Cow::Borrowed(v)))
            }

            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(GeminiThoughtSummary::Text(Cow::Owned(v.to_owned())))
            }

            fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(GeminiThoughtSummary::Text(Cow::Owned(v)))
            }

            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                let mut parts = Vec::new();
                while let Some(part) = seq.next_element::<GeminiTextPart<'de>>()? {
                    parts.push(part);
                }
                Ok(GeminiThoughtSummary::Parts(parts))
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(GeminiThoughtSummary::Other(IgnoredAny))
            }

            fn visit_bool<E: serde::de::Error>(self, _v: bool) -> Result<Self::Value, E> {
                Ok(GeminiThoughtSummary::Other(IgnoredAny))
            }

            fn visit_i64<E: serde::de::Error>(self, _v: i64) -> Result<Self::Value, E> {
                Ok(GeminiThoughtSummary::Other(IgnoredAny))
            }

            fn visit_u64<E: serde::de::Error>(self, _v: u64) -> Result<Self::Value, E> {
                Ok(GeminiThoughtSummary::Other(IgnoredAny))
            }

            fn visit_f64<E: serde::de::Error>(self, _v: f64) -> Result<Self::Value, E> {
                Ok(GeminiThoughtSummary::Other(IgnoredAny))
            }

            fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(GeminiThoughtSummary::Other(IgnoredAny))
            }

            fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(GeminiThoughtSummary::Other(IgnoredAny))
            }
        }
        deserializer.deserialize_any(ThoughtSummaryVisitor)
    }
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
pub(super) struct GeminiStep<'a> {
    #[thin_serde(rename = "type")]
    pub(super) kind: OptStr<'a>,
    pub(super) id: OptStr<'a>,
    pub(super) call_id: OptStr<'a>,
    pub(super) tool_call_id: OptStr<'a>,
    pub(super) name: OptStr<'a>,
    pub(super) text: OptStr<'a>,
    pub(super) signature: OptStr<'a>,
    pub(super) thought_signature: OptStr<'a>,
    #[thin_serde(rename = "thoughtSignature")]
    pub(super) thought_signature_camel: OptStr<'a>,
    pub(super) summary: Option<GeminiThoughtSummary<'a>>,
    pub(super) content: Option<Vec<GeminiTextPart<'a>>>,
    pub(super) arguments: Option<&'a RawValue>,
    pub(super) annotations: Option<Vec<WireAnnotation<'a>>>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
pub(super) struct GeminiDelta<'a> {
    #[thin_serde(rename = "type")]
    pub(super) kind: OptStr<'a>,
    pub(super) id: OptStr<'a>,
    pub(super) name: OptStr<'a>,
    pub(super) text: OptStr<'a>,
    pub(super) thought: OptStr<'a>,
    pub(super) signature: OptStr<'a>,
    pub(super) thought_signature: OptStr<'a>,
    #[thin_serde(rename = "thoughtSignature")]
    pub(super) thought_signature_camel: OptStr<'a>,
    pub(super) content: Option<GeminiTextPart<'a>>,
    pub(super) arguments: Option<&'a RawValue>,
    pub(super) partial_arguments: Option<&'a RawValue>,
    pub(super) delta: Option<&'a RawValue>,
    pub(super) annotations: Option<Vec<WireAnnotation<'a>>>,
}

pub(super) fn extract_thought_summary(summary: &GeminiThoughtSummary<'_>) -> String {
    match summary {
        GeminiThoughtSummary::Parts(arr) => {
            let mut out = String::new();
            for item in arr {
                if let Some(t) = item.text.as_deref() {
                    out.push_str(t);
                }
            }
            out
        }
        GeminiThoughtSummary::Text(s) => s.as_ref().to_owned(),
        GeminiThoughtSummary::Other(_) => String::new(),
    }
}

pub(super) fn raw_arguments_to_string(val: Option<&RawValue>) -> String {
    let Some(raw) = val else {
        return "{}".to_owned();
    };
    let s = raw.get().trim();
    if s == "null" {
        return "{}".to_owned();
    }
    if s.starts_with('"') {
        if let Ok(unquoted) = serde_json::from_str::<Cow<'_, str>>(s)
            && !unquoted.trim().is_empty()
        {
            return unquoted.into_owned();
        }
        return "{}".to_owned();
    }
    raw.get().to_owned()
}

pub(super) fn non_empty_initial_raw_arguments(val: Option<&RawValue>) -> Option<String> {
    let raw = val?;
    let s = raw.get().trim();
    if is_non_empty_json_object(s) {
        return Some(raw.get().to_owned());
    }
    if s.starts_with('"')
        && let Ok(unquoted) = serde_json::from_str::<Cow<'_, str>>(s)
    {
        let trimmed = unquoted.trim();
        if !trimmed.is_empty() && trimmed != "{}" {
            return Some(unquoted.into_owned());
        }
    }
    None
}

pub(super) fn is_empty_args_json(raw: &str) -> bool {
    let t = raw.trim();
    t.is_empty() || t == "{}"
}

pub(super) fn extract_model_output_text(step: &GeminiStep<'_>, dst: &mut String) {
    if let Some(parts) = step.content.as_deref() {
        for p in parts {
            if p.kind.as_deref() == Some("text")
                && let Some(t) = p.text.as_deref()
            {
                dst.push_str(t);
            }
        }
    } else if let Some(t) = step.text.as_deref() {
        dst.push_str(t);
    }
}

impl StreamState {
    pub(super) fn decode_gemini_interaction_items(
        &mut self,
        items: &[GeminiStep<'_>],
        out: &mut DecodedFrame<'_>,
    ) {
        let (mut call_steps, mut result_steps): (usize, usize) = (0, 0);
        let (mut combined_text, mut combined_thought) = (String::new(), String::new());
        for item in items {
            for ann in item.annotations.as_deref().unwrap_or(&[]) {
                absorb_wire_annotation(&mut self.grounding, ann);
            }
            if item.kind.as_deref().is_some_and(|t| {
                gemini_server_tool_kind(t).is_some() || gemini_server_tool_result_kind(t).is_some()
            }) {
                self.mark_server_tool_observed();
            }
            match item.kind.as_deref() {
                Some("google_search_call" | "google_search") => call_steps += 1,
                Some("google_search_result") => result_steps += 1,
                Some("text") => {
                    if let Some(t) = item.text.as_deref() {
                        combined_text.push_str(t);
                    }
                }
                Some("model_output") => extract_model_output_text(item, &mut combined_text),
                Some("thought") => {
                    let thought_text = item.summary.as_ref().map_or_else(
                        || item.text.as_deref().unwrap_or("").to_owned(),
                        extract_thought_summary,
                    );
                    combined_thought.push_str(&thought_text);
                    if let Some(sig) = first_non_empty([
                        item.signature.as_deref(),
                        item.thought_signature.as_deref(),
                        item.thought_signature_camel.as_deref(),
                    ]) {
                        self.dialect.gemini_mut().latest_thought_sig = Some(sig.to_owned());
                        if !self.out.reasoning_blocks.iter().any(|b| {
                            matches!(b, ReasoningBlock::GeminiThought { signature: Some(s), .. } if s == sig)
                        }) {
                            self.out.reasoning_blocks.push(ReasoningBlock::GeminiThought {
                                text: thought_text,
                                signature: Some(sig.to_owned()),
                            });
                        }
                    }
                }
                Some("function_call") => self.capture_gemini_output_function_call(item),
                _ => {}
            }
        }
        let search_steps = if call_steps > 0 {
            call_steps
        } else {
            result_steps
        };
        if search_steps > 0 {
            let count = u64::try_from(search_steps).unwrap_or(u64::MAX);
            self.out.usage.web_searches = self.out.usage.web_searches.max(count);
        }
        if out.text.is_none() && !combined_text.is_empty() {
            out.text = Some(Cow::Owned(combined_text));
        }
        if out.thinking.is_none() && !combined_thought.is_empty() {
            out.thinking = Some(Cow::Owned(combined_thought));
        }
    }

    fn capture_gemini_output_function_call(&mut self, out_item: &GeminiStep<'_>) {
        let cid = out_item.id.non_empty().unwrap_or("").to_owned();
        if cid.is_empty() && self.dialect.gemini_mut().streamed_calls {
            return;
        }
        let name = out_item.name.non_empty().unwrap_or("").to_owned();
        let mut args = raw_arguments_to_string(out_item.arguments);
        let mut sig = first_non_empty([
            out_item.thought_signature.as_deref(),
            out_item.thought_signature_camel.as_deref(),
            out_item.signature.as_deref(),
        ])
        .map(ToOwned::to_owned);
        let (thought_sig, latest_thought_sig) = {
            let gem = self.dialect.gemini_mut();
            if !cid.is_empty()
                && let Some(matched_key) = gem
                    .calls_by_slot
                    .iter()
                    .find(|(_, acc)| acc.call_id == cid)
                    .map(|(k, _)| k.clone())
                && let Some(acc) = gem.calls_by_slot.remove(&matched_key)
            {
                if is_empty_args_json(&args) && !is_empty_args_json(&acc.arguments) {
                    args = acc.arguments;
                }
                if sig.is_none() {
                    sig = acc.thought_signature;
                }
            }
            (gem.thought_sig.clone(), gem.latest_thought_sig.clone())
        };
        let sig = sig.or(thought_sig).or(latest_thought_sig);
        self.push_validated_tool_call(&cid, name, &args, sig, true);
    }
}
