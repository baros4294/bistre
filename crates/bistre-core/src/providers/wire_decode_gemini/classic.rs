//! Classic Gemini `generateContent` candidate, parts, and function-call decoding.

use serde_json::Value;

use super::super::wire_parse::{first_non_empty_str, opt_str, push_opt};
use super::super::wire_stream::{DecodedFrame, OpenAiToolAcc, StreamState};
use super::partial_args::merge_gemini_partial_args;

impl StreamState {
    pub(super) fn decode_gemini_candidate(
        &mut self,
        val: &Value,
        cand: &Value,
        out: &mut DecodedFrame,
    ) {
        if let Some(reason_val) = cand.get("finishReason").filter(|f| !f.is_null()) {
            out.soft_terminal = true;
            if reason_val.as_str().is_some_and(|r| {
                !r.is_empty()
                    && !r.eq_ignore_ascii_case("FINISH_REASON_UNSPECIFIED")
                    && !r.eq_ignore_ascii_case("CONTINUATION")
            }) && (val.get("usageMetadata").is_some() || val.get("usage_metadata").is_some())
            {
                out.hard_terminal = true;
            }
        }
        if let Some(queries) = cand
            .pointer("/groundingMetadata/webSearchQueries")
            .or_else(|| cand.pointer("/grounding_metadata/web_search_queries"))
            .and_then(Value::as_array)
        {
            let count = u64::try_from(queries.len()).unwrap_or(u64::MAX);
            if count > 0 {
                self.mark_server_tool_observed();
            }
            self.out.usage.web_searches = self.out.usage.web_searches.max(count);
        }
        if let Some(parts) = cand.pointer("/content/parts").and_then(Value::as_array) {
            self.decode_gemini_classic_parts(parts, out);
        }
    }

    fn decode_gemini_classic_parts(&mut self, parts: &[Value], out: &mut DecodedFrame) {
        let (mut combined_text, mut combined_thought) = (String::new(), String::new());
        for part in parts {
            if part.get("executableCode").is_some()
                || part.get("codeExecutionResult").is_some()
                || part.get("executable_code").is_some()
                || part.get("code_execution_result").is_some()
            {
                self.mark_server_tool_observed();
            }
            let part_sig = first_non_empty_str(part, &["thoughtSignature", "thought_signature"])
                .map(ToOwned::to_owned);
            let is_thought = part.get("thought").and_then(Value::as_bool) == Some(true);
            let is_call = part.get("functionCall").is_some();
            if let Some(t) = opt_str(part, "text") {
                if is_thought {
                    combined_thought.push_str(t);
                } else {
                    combined_text.push_str(t);
                }
            }
            if !is_thought
                && part.get("inlineData").is_some()
                && self.gemini_picture_sigs.len() < crate::media_wire::MAX_MEDIA_ITEMS
            {
                self.gemini_picture_sigs
                    .push(part_sig.clone().unwrap_or_default());
            }
            if let Some(ref sig) = part_sig
                && !is_thought
                && !is_call
                && part.get("text").is_some()
            {
                self.gemini_text_sig = Some(sig.clone());
            }
            if is_thought {
                if self.gemini_thought_sig.is_some() && part_sig.is_some() {
                    self.flush_gemini_thought_block();
                }
                push_opt(&mut self.gemini_thought_buf, part, "text");
                if let Some(sig) = part_sig.clone() {
                    self.gemini_thought_sig = Some(sig.clone());
                    self.gemini_latest_thought_sig = Some(sig);
                    self.flush_gemini_thought_block();
                }
            }
            if let Some(fc) = part.get("functionCall") {
                self.capture_gemini_classic_function_call(fc, part_sig);
            }
        }
        if out.text.is_none() && !combined_text.is_empty() {
            out.text = Some(combined_text);
        }
        if out.thinking.is_none() && !combined_thought.is_empty() {
            out.thinking = Some(combined_thought);
        }
    }

    fn capture_gemini_classic_function_call(&mut self, fc: &Value, part_sig: Option<String>) {
        self.clear_server_tools();
        let will_continue = fc.get("willContinue").and_then(Value::as_bool) == Some(true);
        let partial_args = fc.get("partialArgs");
        if will_continue || partial_args.is_some() || self.gemini_classic_partial_call.is_some() {
            let acc = self
                .gemini_classic_partial_call
                .get_or_insert_with(OpenAiToolAcc::default);
            if let Some(name) = first_non_empty_str(fc, &["name"]) {
                name.clone_into(&mut acc.name);
            }
            if let Some(cid) = first_non_empty_str(fc, &["id"]) {
                cid.clone_into(&mut acc.call_id);
            }
            if part_sig.is_some() {
                acc.thought_signature = part_sig;
            }
            if let Some(pa) = partial_args {
                merge_gemini_partial_args(&mut acc.arguments, pa);
            } else if let Some(args) = fc.get("args") {
                acc.arguments = args.to_string();
            }
            let delta_preview = acc.arguments.clone();
            if !delta_preview.is_empty() {
                self.mark_tool_args_token(&delta_preview);
            }
            if !will_continue && let Some(d) = self.gemini_classic_partial_call.take() {
                let sig = d
                    .thought_signature
                    .or_else(|| self.gemini_latest_thought_sig.clone());
                self.push_validated_tool_call(&d.call_id, d.name, &d.arguments, sig, false);
            }
            return;
        }
        let args = fc
            .get("args")
            .map_or_else(|| "{}".to_owned(), Value::to_string);
        self.mark_tool_args_token(&args);
        let name = first_non_empty_str(fc, &["name"]).unwrap_or("").to_owned();
        let cid = first_non_empty_str(fc, &["id"]).unwrap_or("").to_owned();
        let sig = part_sig.or_else(|| self.gemini_latest_thought_sig.clone());
        self.push_validated_tool_call(&cid, name, &args, sig, false);
    }
}
