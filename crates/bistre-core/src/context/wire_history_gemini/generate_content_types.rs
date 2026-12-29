//! Typed wire payload structures for Google Gemini classic `generateContent` (`contents` + `tools`).

use std::borrow::Cow;

use serde::Serialize;

use crate::wire_history::ToolInputWire;

#[derive(Debug, Clone, Copy)]
pub(crate) struct EmptyJsonObject;

impl Serialize for EmptyJsonObject {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeMap as _;
        serializer.serialize_map(Some(0))?.end()
    }
}

#[derive(Debug, Serialize)]
pub(crate) struct GeminiFunctionCall<'a> {
    pub(crate) id: &'a str,
    pub(crate) name: &'a str,
    pub(crate) args: ToolInputWire<'a>,
}

#[derive(Debug, Serialize)]
pub(crate) struct GeminiFunctionResponseBody<'a> {
    pub(crate) output: Cow<'a, str>,
    pub(crate) is_error: bool,
}

#[derive(Debug, Serialize)]
pub(crate) struct GeminiFunctionResponse<'a> {
    pub(crate) id: &'a str,
    pub(crate) name: &'a str,
    pub(crate) response: GeminiFunctionResponseBody<'a>,
}

#[derive(Debug, Serialize)]
pub(crate) struct GeminiFileData<'a> {
    pub(crate) mime_type: &'a str,
    pub(crate) file_uri: &'a str,
}

#[derive(Debug, Serialize)]
pub(crate) struct GeminiInlineData<'a> {
    pub(crate) mime_type: &'a str,
    pub(crate) data: String,
}

#[derive(Debug, Serialize)]
pub(crate) struct GeminiTransientInlineData<'a> {
    #[serde(rename = "mimeType")]
    pub(crate) mime_type: &'static str,
    pub(crate) data: &'a str,
}

#[derive(Debug, Serialize)]
#[serde(untagged)]
pub(crate) enum GeminiPart<'a> {
    Text {
        text: Cow<'a, str>,
        #[serde(rename = "thoughtSignature", skip_serializing_if = "Option::is_none")]
        thought_signature: Option<&'a str>,
    },
    Thought {
        thought: bool,
        text: &'a str,
        #[serde(rename = "thoughtSignature")]
        thought_signature: &'a str,
    },
    FunctionCall {
        #[serde(rename = "functionCall")]
        function_call: GeminiFunctionCall<'a>,
        #[serde(rename = "thoughtSignature", skip_serializing_if = "Option::is_none")]
        thought_signature: Option<&'a str>,
    },
    FunctionResponse {
        #[serde(rename = "functionResponse")]
        function_response: GeminiFunctionResponse<'a>,
    },
    FileData {
        file_data: GeminiFileData<'a>,
        #[serde(rename = "thoughtSignature", skip_serializing_if = "Option::is_none")]
        thought_signature: Option<&'a str>,
    },
    InlineData {
        inline_data: GeminiInlineData<'a>,
        #[serde(rename = "thoughtSignature", skip_serializing_if = "Option::is_none")]
        thought_signature: Option<&'a str>,
    },
    TransientInlineData {
        #[serde(rename = "inlineData")]
        inline_data: GeminiTransientInlineData<'a>,
    },
}

impl<'a> GeminiPart<'a> {
    pub(super) fn text(text: Cow<'a, str>) -> Self {
        Self::Text {
            text,
            thought_signature: None,
        }
    }

    pub(super) fn set_thought_signature(&mut self, sig: &'a str) {
        match self {
            Self::FileData {
                thought_signature, ..
            }
            | Self::InlineData {
                thought_signature, ..
            }
            | Self::Text {
                thought_signature, ..
            } => *thought_signature = Some(sig),
            _ => {}
        }
    }
}

#[derive(Debug, Serialize)]
pub(crate) struct GeminiContent<'a> {
    pub(crate) role: &'static str,
    pub(crate) parts: Vec<GeminiPart<'a>>,
}

#[derive(Debug, Serialize)]
pub(crate) struct GeminiFunctionDecl<'a> {
    pub(crate) name: &'a str,
    pub(crate) description: &'a str,
    pub(crate) parameters: &'a crate::agent_tools::WireSchema,
}

#[derive(Debug, Serialize)]
#[serde(untagged)]
pub(crate) enum GeminiGcTool<'a> {
    GoogleSearch {
        google_search: EmptyJsonObject,
    },
    UrlContext {
        url_context: EmptyJsonObject,
    },
    CodeExecution {
        code_execution: EmptyJsonObject,
    },
    FunctionDeclarations {
        #[serde(rename = "functionDeclarations")]
        function_declarations: Vec<GeminiFunctionDecl<'a>>,
    },
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;

    use bistre_protocol::{NodeRecord, NodeRole};
    use serde_json::json;

    use super::super::generate_content::build_gemini_generate_contents_with_opts;

    fn node(
        id: &str,
        role: NodeRole,
        content: &str,
        meta: Option<serde_json::Value>,
    ) -> NodeRecord {
        NodeRecord {
            id: id.to_owned(),
            thread_id: "t1".to_owned(),
            parent_id: None,
            role,
            content: content.to_owned(),
            provider_meta_json: meta.map(|v| v.to_string()),
            created_at_ms: 0,
        }
    }

    #[test]
    fn generate_contents_handles_malformed_args_orphan_results_and_empty_turns() {
        let uris: HashMap<String, String> = HashMap::new();
        let history = vec![
            node("u1", NodeRole::User, "hi", None),
            // Empty assistant turn still produces a non-empty parts list.
            node("a1", NodeRole::Assistant, "", None),
            // Assistant with malformed JSON tool arguments paired with a tool result.
            node(
                "a2",
                NodeRole::Assistant,
                "",
                Some(json!({
                    "tool_calls": [{"call_id": "c1", "name": "read", "arguments_json": "{bad"}]
                })),
            ),
            node(
                "t1",
                NodeRole::Tool,
                "ok",
                Some(json!({"tool_result": {"call_id": "c1", "name": "read", "is_error": false}})),
            ),
            // Orphan tool result with unknown call_id is omitted cleanly.
            node(
                "t2",
                NodeRole::Tool,
                "orphan",
                Some(
                    json!({"tool_result": {"call_id": "missing", "name": "read", "is_error": false}}),
                ),
            ),
        ];
        let contents =
            build_gemini_generate_contents_with_opts(&history, None, &uris, None, None, true);
        assert_eq!(contents.len(), 3);
        let model_parts = contents
            .get(1)
            .and_then(|v| v.get("parts"))
            .and_then(serde_json::Value::as_array);
        let call_args = model_parts
            .and_then(|parts| parts.iter().find_map(|p| p.get("functionCall")))
            .and_then(|fc| fc.get("args"));
        assert_eq!(call_args, Some(&json!({"INVALID_JSON": "{bad"})));
        let tool_parts = contents
            .get(2)
            .and_then(|v| v.get("parts"))
            .and_then(serde_json::Value::as_array);
        assert_eq!(tool_parts.map(Vec::len), Some(1));
    }
}
