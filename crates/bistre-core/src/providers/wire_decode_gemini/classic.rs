//! Classic Gemini `generateContent` candidate, parts, and function-call decoding (zero-DOM).

use bistre_protocol::ThinDeserialize;
use std::borrow::Cow;

use bistre_protocol::finish::{OptBool, OptStr};
use serde::de::IgnoredAny;
use serde_json::value::RawValue;

use super::super::wire_stream::{DecodedFrame, GeminiPartialCallAcc, StreamState};
use super::partial_args::merge_gemini_partial_args;

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct GeminiGroundingWeb<'a> {
    uri: OptStr<'a>,
    title: OptStr<'a>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct GeminiGroundingChunk<'a> {
    web: Option<GeminiGroundingWeb<'a>>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct GeminiGroundingMetadata<'a> {
    #[thin_serde(rename = "webSearchQueries")]
    web_search_queries_camel: Option<Vec<IgnoredAny>>,
    web_search_queries: Option<Vec<IgnoredAny>>,
    #[thin_serde(rename = "groundingChunks")]
    grounding_chunks_camel: Option<Vec<GeminiGroundingChunk<'a>>>,
    grounding_chunks: Option<Vec<GeminiGroundingChunk<'a>>>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct GeminiClassicFnCall<'a> {
    name: OptStr<'a>,
    id: OptStr<'a>,
    #[thin_serde(rename = "willContinue")]
    will_continue: OptBool,
    args: Option<&'a RawValue>,
    #[thin_serde(rename = "partialArgs")]
    partial_args: Option<&'a RawValue>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct GeminiClassicPart<'a> {
    text: OptStr<'a>,
    thought: OptBool,
    #[thin_serde(rename = "thoughtSignature")]
    thought_signature_camel: OptStr<'a>,
    thought_signature: OptStr<'a>,
    #[thin_serde(rename = "inlineData")]
    inline_data: Option<IgnoredAny>,
    #[thin_serde(rename = "executableCode")]
    executable_code_camel: Option<IgnoredAny>,
    #[thin_serde(rename = "codeExecutionResult")]
    code_execution_result_camel: Option<IgnoredAny>,
    executable_code: Option<IgnoredAny>,
    code_execution_result: Option<IgnoredAny>,
    #[thin_serde(rename = "functionCall")]
    function_call: Option<GeminiClassicFnCall<'a>>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct GeminiClassicContent<'a> {
    parts: Option<Vec<GeminiClassicPart<'a>>>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
pub(super) struct GeminiCandidate<'a> {
    #[thin_serde(rename = "finishReason")]
    pub(super) finish_reason: OptStr<'a>,
    #[thin_serde(rename = "groundingMetadata")]
    grounding_metadata_camel: Option<GeminiGroundingMetadata<'a>>,
    grounding_metadata: Option<GeminiGroundingMetadata<'a>>,
    content: Option<GeminiClassicContent<'a>>,
}

impl StreamState {
    pub(super) fn decode_gemini_candidate(
        &mut self,
        has_usage_meta: bool,
        cand: &GeminiCandidate<'_>,
        out: &mut DecodedFrame<'_>,
    ) {
        if let Some(reason) = cand.finish_reason.as_deref() {
            out.soft_terminal = true;
            if !reason.is_empty()
                && !reason.eq_ignore_ascii_case("FINISH_REASON_UNSPECIFIED")
                && !reason.eq_ignore_ascii_case("CONTINUATION")
                && has_usage_meta
            {
                out.hard_terminal = true;
            }
        }
        if let Some(gm) = cand
            .grounding_metadata_camel
            .as_ref()
            .or(cand.grounding_metadata.as_ref())
        {
            if let Some(queries) = gm
                .web_search_queries_camel
                .as_deref()
                .or(gm.web_search_queries.as_deref())
            {
                let count = u64::try_from(queries.len()).unwrap_or(u64::MAX);
                if count > 0 {
                    self.mark_server_tool_observed();
                }
                self.out.usage.web_searches = self.out.usage.web_searches.max(count);
            }
            for chunk in gm
                .grounding_chunks_camel
                .as_deref()
                .or(gm.grounding_chunks.as_deref())
                .unwrap_or(&[])
            {
                if let Some(web) = chunk.web.as_ref() {
                    self.grounding.push(
                        web.uri.as_deref().unwrap_or(""),
                        web.title.as_deref().unwrap_or(""),
                        None,
                    );
                }
            }
        }
        if let Some(parts) = cand.content.as_ref().and_then(|c| c.parts.as_deref()) {
            self.decode_gemini_classic_parts(parts, out);
        }
    }

    fn decode_gemini_classic_parts(
        &mut self,
        parts: &[GeminiClassicPart<'_>],
        out: &mut DecodedFrame<'_>,
    ) {
        let (mut combined_text, mut combined_thought) = (String::new(), String::new());
        for part in parts {
            if part.executable_code_camel.is_some()
                || part.code_execution_result_camel.is_some()
                || part.executable_code.is_some()
                || part.code_execution_result.is_some()
            {
                self.mark_server_tool_observed();
            }
            let part_sig = part
                .thought_signature_camel
                .as_deref()
                .filter(|s| !s.is_empty())
                .or_else(|| part.thought_signature.as_deref().filter(|s| !s.is_empty()))
                .map(ToOwned::to_owned);
            let is_thought = part.thought.is_true();
            let is_call = part.function_call.is_some();
            if let Some(t) = part.text.as_deref() {
                if is_thought {
                    combined_thought.push_str(t);
                } else {
                    combined_text.push_str(t);
                }
            }
            if !is_thought
                && part.inline_data.is_some()
                && self.dialect.gemini_mut().picture_sigs.len() < crate::media_wire::MAX_MEDIA_ITEMS
            {
                self.dialect
                    .gemini_mut()
                    .picture_sigs
                    .push(part_sig.clone().unwrap_or_default());
            }
            if let Some(ref sig) = part_sig
                && !is_thought
                && !is_call
                && part.text.as_deref().is_some()
            {
                self.dialect.gemini_mut().text_sig = Some(sig.clone());
            }
            if is_thought {
                if self.dialect.gemini_mut().thought_sig.is_some() && part_sig.is_some() {
                    self.flush_gemini_thought_block();
                }
                if let Some(t) = part.text.as_deref() {
                    self.dialect.gemini_mut().thought_buf.push_str(t);
                }
                if let Some(sig) = part_sig.clone() {
                    let gem = self.dialect.gemini_mut();
                    gem.thought_sig = Some(sig.clone());
                    gem.latest_thought_sig = Some(sig);
                    self.flush_gemini_thought_block();
                }
            }
            if let Some(fc) = part.function_call.as_ref() {
                self.capture_gemini_classic_function_call(fc, part_sig);
            }
        }
        if out.text.is_none() && !combined_text.is_empty() {
            out.text = Some(Cow::Owned(combined_text));
        }
        if out.thinking.is_none() && !combined_thought.is_empty() {
            out.thinking = Some(Cow::Owned(combined_thought));
        }
    }

    fn capture_gemini_classic_function_call(
        &mut self,
        fc: &GeminiClassicFnCall<'_>,
        part_sig: Option<String>,
    ) {
        self.clear_server_tools();
        let will_continue = fc.will_continue.is_true();
        let partial_args = fc.partial_args;
        if will_continue
            || partial_args.is_some()
            || self.dialect.gemini_mut().classic_partial_call.is_some()
        {
            let delta_chunk = {
                let acc = self
                    .dialect
                    .gemini_mut()
                    .classic_partial_call
                    .get_or_insert_with(GeminiPartialCallAcc::default);
                if let Some(name) = fc.name.as_deref().filter(|s| !s.is_empty()) {
                    name.clone_into(&mut acc.name);
                }
                if let Some(cid) = fc.id.as_deref().filter(|s| !s.is_empty()) {
                    cid.clone_into(&mut acc.call_id);
                }
                if part_sig.is_some() {
                    acc.thought_signature = part_sig;
                }
                if let Some(pa) = partial_args {
                    merge_gemini_partial_args(acc, pa);
                    Some(pa.get())
                } else if let Some(args) = fc.args {
                    acc.args_map.clear();
                    acc.raw_arguments = Some(args.get().to_owned());
                    Some(args.get())
                } else {
                    None
                }
            };
            if let Some(chunk) = delta_chunk.filter(|s| !s.is_empty()) {
                self.mark_tool_args_token(chunk);
            }
            let finished = if will_continue {
                None
            } else {
                let gem = self.dialect.gemini_mut();
                gem.classic_partial_call
                    .take()
                    .map(|d| (d, gem.latest_thought_sig.clone()))
            };
            if let Some((d, fallback_sig)) = finished {
                let sig = d.thought_signature.or(fallback_sig);
                let call_id = d.call_id;
                let name = d.name;
                let args = if let Some(raw) = d.raw_arguments {
                    raw
                } else if d.args_map.is_empty() {
                    String::new()
                } else {
                    serde_json::Value::Object(d.args_map).to_string()
                };
                self.push_validated_tool_call(&call_id, name, &args, sig, false);
            }
            return;
        }
        let args = fc
            .args
            .map_or_else(|| "{}".to_owned(), |r| r.get().to_owned());
        self.mark_tool_args_token(&args);
        let name = fc
            .name
            .as_deref()
            .filter(|s| !s.is_empty())
            .unwrap_or("")
            .to_owned();
        let cid = fc
            .id
            .as_deref()
            .filter(|s| !s.is_empty())
            .unwrap_or("")
            .to_owned();
        let sig = part_sig.or_else(|| self.dialect.gemini_mut().latest_thought_sig.clone());
        self.push_validated_tool_call(&cid, name, &args, sig, false);
    }
}
