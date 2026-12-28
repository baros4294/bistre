//! Google Gemini classic `generateContent` (`contents` + `tools`) typed wire-history builder.

use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use std::path::Path;

use bistre_protocol::{NodeRole, StoredAttachment};
use serde::Serialize;
use serde_json::Value;

use crate::attachments::{
    attachment_not_sent_note, is_office_document, is_text_like, read_attachment_as_text_block,
    read_attachment_base64,
};
use crate::context::parsed_history::{WireHistoryPrep, assistant_text_with_calls};
use crate::replay_policy::{
    ParsedTurnWireMeta, ReasoningBlock, ReplayContext, gemini_function_call_signature,
    safe_reasoning_blocks_iter,
};
use crate::tool_call_ids::ToolIdPlan;
use crate::wire_history::{
    ToolInputWire, format_plain_tool_result, prepare_tool_result_media,
    prepare_user_turn_attachments, replay_tool_input,
};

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
    fn text(text: Cow<'a, str>) -> Self {
        Self::Text {
            text,
            thought_signature: None,
        }
    }

    fn set_thought_signature(&mut self, sig: &'a str) {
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
#[serde(untagged)]
pub(crate) enum GeminiParamsWire<'a> {
    Borrowed(&'a Value),
    EmptyObject {
        #[serde(rename = "type")]
        kind: &'static str,
        properties: EmptyJsonObject,
    },
}

#[derive(Debug, Serialize)]
pub(crate) struct GeminiFunctionDecl<'a> {
    pub(crate) name: &'a str,
    pub(crate) description: &'a str,
    pub(crate) parameters: GeminiParamsWire<'a>,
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

/// A reply's `functionCall` parts, in order. The first call of a turn always carries a
/// signature (its own, or the documented bypass); later parallel calls only their own.
fn push_gemini_calls<'a>(
    parts: &mut Vec<GeminiPart<'a>>,
    meta: &'a ParsedTurnWireMeta,
    ids: &'a ToolIdPlan,
    idx: usize,
    replay_ctx: Option<&ReplayContext>,
    stale: bool,
) {
    let mut first_call = true;
    for call in &meta.tool_calls {
        if let Some(wire_id) = ids.call(idx, &call.call_id) {
            let sig = replay_ctx.map_or(
                crate::replay_policy::GEMINI_THOUGHT_SIGNATURE_BYPASS,
                |ctx| gemini_function_call_signature(call, meta.origin.as_ref(), ctx, stale),
            );
            let thought_signature = (first_call
                || sig != crate::replay_policy::GEMINI_THOUGHT_SIGNATURE_BYPASS)
                .then_some(sig);
            first_call = false;
            parts.push(GeminiPart::FunctionCall {
                function_call: GeminiFunctionCall {
                    id: wire_id,
                    name: &call.name,
                    args: replay_tool_input(&call.arguments_json),
                },
                thought_signature,
            });
        }
    }
}

/// Each reply whose pictures go back as its own parts: the pictures' paths and their parts,
/// each with its `thoughtSignature`. Only when the target may replay this reply's signatures,
/// every picture has one, and the reply is among the turns whose images are kept; any other
/// reply's pictures ride on the next user message (`carry_generated_media`).
fn own_pictures<'a, S: std::hash::BuildHasher>(
    prep: &'a WireHistoryPrep<'a>,
    data_dir: Option<&Path>,
    gemini_uris: &'a HashMap<String, String, S>,
    replay_ctx: Option<&ReplayContext>,
) -> HashMap<usize, (Vec<&'a str>, Vec<GeminiPart<'a>>)> {
    let mut out = HashMap::new();
    let Some(ctx) = replay_ctx else { return out };
    for (idx, (node, meta)) in prep.history.iter().zip(&prep.metas).enumerate() {
        if node.role != NodeRole::Assistant || !prep.retained_images.contains(&node.id) {
            continue;
        }
        let stale = prep.is_stale(idx, node);
        let Some(signatures) = safe_reasoning_blocks_iter(meta, ctx, stale).find_map(|b| match b {
            ReasoningBlock::GeminiPictureSignatures { signatures } => Some(signatures.as_slice()),
            _ => None,
        }) else {
            continue;
        };
        let made: Vec<&'a StoredAttachment> = meta
            .attachments
            .iter()
            .filter(|a| a.mime_type.starts_with("image/"))
            .collect();
        if made.len() != signatures.len() {
            continue;
        }
        let mut parts = encode_gemini_generate_atts(data_dir, gemini_uris, &made);
        if parts.len() != made.len()
            || !parts.iter().all(|p| {
                matches!(
                    p,
                    GeminiPart::InlineData { .. } | GeminiPart::FileData { .. }
                )
            })
        {
            continue;
        }
        for (part, signature) in parts.iter_mut().zip(signatures) {
            part.set_thought_signature(signature.as_str());
        }
        out.insert(
            idx,
            (
                made.into_iter().map(|a| a.blob_rel_path.as_str()).collect(),
                parts,
            ),
        );
    }
    out
}

fn push_gemini_turn<'a>(
    out: &mut Vec<GeminiContent<'a>>,
    role: &'static str,
    parts: Vec<GeminiPart<'a>>,
) {
    if parts.is_empty() {
        return;
    }
    if let Some(prev) = out.last_mut()
        && prev.role == role
    {
        prev.parts.extend(parts);
    } else {
        out.push(GeminiContent { role, parts });
    }
}

/// Builds Google Gemini `generateContent` (`contents`) turns directly from `prep`.
pub(crate) fn build_gemini_generate_contents<'a, S: std::hash::BuildHasher>(
    prep: &'a WireHistoryPrep<'a>,
    data_dir: Option<&Path>,
    gemini_uris: &'a HashMap<String, String, S>,
    replay_ctx: Option<&ReplayContext>,
    reads: Option<crate::registry::ModalitySet>,
    has_tools: bool,
) -> Vec<GeminiContent<'a>> {
    let history = prep.history.as_ref();
    let mut pictures = own_pictures(prep, data_dir, gemini_uris, replay_ctx);
    let resent: HashSet<&str> = pictures
        .values()
        .flat_map(|(paths, _)| paths.iter().copied())
        .collect();
    let mut out = Vec::with_capacity(history.len());

    for (idx, (node, meta)) in history.iter().zip(&prep.metas).enumerate() {
        match node.role {
            NodeRole::System if crate::replay_policy::is_branch_fold_record(node) => {
                push_gemini_turn(
                    &mut out,
                    "user",
                    vec![GeminiPart::text(Cow::Borrowed(&node.content))],
                );
            }
            NodeRole::System | NodeRole::Unknown => {}
            NodeRole::User => {
                let (text, atts) = prepare_user_turn_attachments(
                    node,
                    meta,
                    &prep.retained_images,
                    reads,
                    data_dir,
                    Some(&resent),
                );
                let mut parts = encode_gemini_generate_atts(data_dir, gemini_uris, &atts);
                parts.push(GeminiPart::text(text));
                push_gemini_turn(&mut out, "user", parts);
            }
            NodeRole::Assistant => {
                if let Some(parts) = build_gemini_generate_assistant_turn(
                    prep,
                    idx,
                    replay_ctx,
                    pictures.remove(&idx).map(|(_, own)| own),
                    has_tools,
                ) {
                    push_gemini_turn(&mut out, "model", parts);
                }
            }
            NodeRole::Tool => {
                if has_tools {
                    append_gemini_tool_response(&mut out, prep, idx, reads, data_dir, gemini_uris);
                } else if let Some(res) = meta.tool_result.as_ref() {
                    let txt = format_plain_tool_result(&res.name, &node.content, res.is_error);
                    push_gemini_turn(&mut out, "user", vec![GeminiPart::text(Cow::Owned(txt))]);
                }
            }
        }
    }
    out
}

fn build_gemini_generate_assistant_turn<'a>(
    prep: &'a WireHistoryPrep<'a>,
    idx: usize,
    replay_ctx: Option<&ReplayContext>,
    own_pics: Option<Vec<GeminiPart<'a>>>,
    has_tools: bool,
) -> Option<Vec<GeminiPart<'a>>> {
    let (node, meta) = prep.turn(idx)?;
    let stale = prep.is_stale(idx, node);
    let mut parts: Vec<GeminiPart<'a>> = Vec::new();
    let mut text_sig: Option<&'a str> = None;
    if let Some(ctx) = replay_ctx {
        for blk in safe_reasoning_blocks_iter(meta, ctx, stale) {
            match blk {
                ReasoningBlock::GeminiThought {
                    text,
                    signature: Some(sig),
                } => parts.push(GeminiPart::Thought {
                    thought: true,
                    text: text.as_str(),
                    thought_signature: sig.as_str(),
                }),
                ReasoningBlock::GeminiTextSignature { signature } => {
                    text_sig = Some(signature.as_str());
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
    if !text.is_empty() || meta.tool_calls.is_empty() || !has_tools {
        parts.push(GeminiPart::Text {
            text,
            thought_signature: text_sig.take(),
        });
    }
    if let Some(own) = own_pics {
        parts.extend(own);
    }
    if has_tools {
        push_gemini_calls(&mut parts, meta, &prep.ids, idx, replay_ctx, stale);
    }
    // A detached signature part stays a separate part after the calls.
    if let Some(sig) = text_sig {
        parts.push(GeminiPart::Text {
            text: Cow::Borrowed(""),
            thought_signature: Some(sig),
        });
    }
    if parts.is_empty() {
        parts.push(GeminiPart::text(Cow::Borrowed("")));
    }
    Some(parts)
}

fn append_gemini_tool_response<'a, S: std::hash::BuildHasher>(
    out: &mut Vec<GeminiContent<'a>>,
    prep: &'a WireHistoryPrep<'a>,
    idx: usize,
    reads: Option<crate::registry::ModalitySet>,
    data_dir: Option<&Path>,
    gemini_uris: &'a HashMap<String, String, S>,
) {
    let Some((node, meta)) = prep.turn(idx) else {
        return;
    };
    let (Some(res), Some(wire_id)) = (meta.tool_result.as_ref(), prep.ids.result(idx)) else {
        return;
    };
    let (text, atts) = prepare_tool_result_media(
        node,
        &res.media_attachments,
        &prep.retained_images,
        reads,
        data_dir,
    );
    let mut parts = vec![GeminiPart::FunctionResponse {
        function_response: GeminiFunctionResponse {
            id: wire_id,
            name: &res.name,
            response: GeminiFunctionResponseBody {
                output: text,
                is_error: res.is_error,
            },
        },
    }];
    parts.extend(encode_gemini_generate_atts(data_dir, gemini_uris, &atts));
    // Gemini generateContent requires adjacent user/functionResponse parts inside one turn.
    push_gemini_turn(out, "user", parts);
}

pub(crate) fn append_gemini_gc_transient_images<'a>(
    contents: &mut Vec<GeminiContent<'a>>,
    shots: &'a [String],
) {
    if shots.is_empty() {
        return;
    }
    let mut parts = Vec::with_capacity(shots.len().saturating_add(1));
    parts.push(GeminiPart::text(Cow::Borrowed(
        crate::computer_use::TRANSIENT_SCREENSHOT_LABEL,
    )));
    for b64 in shots {
        parts.push(GeminiPart::TransientInlineData {
            inline_data: GeminiTransientInlineData {
                mime_type: "image/png",
                data: b64,
            },
        });
    }
    push_gemini_turn(contents, "user", parts);
}

fn encode_gemini_generate_atts<'a, S: std::hash::BuildHasher>(
    data_dir: Option<&Path>,
    gemini_uris: &'a HashMap<String, String, S>,
    atts: &[&'a StoredAttachment],
) -> Vec<GeminiPart<'a>> {
    let Some(dir) = data_dir else {
        return Vec::new();
    };
    atts.iter()
        .copied()
        .map(|att| {
            if !is_office_document(&att.mime_type, &att.name) {
                if let Some(uri) = gemini_uris.get(&att.blake3_hex).map(String::as_str) {
                    return GeminiPart::FileData {
                        file_data: GeminiFileData {
                            mime_type: &att.mime_type,
                            file_uri: uri,
                        },
                        thought_signature: None,
                    };
                }
                if !is_text_like(&att.mime_type, &att.name)
                    && let Some(b64) = read_attachment_base64(dir, att)
                {
                    return GeminiPart::InlineData {
                        inline_data: GeminiInlineData {
                            mime_type: &att.mime_type,
                            data: b64,
                        },
                        thought_signature: None,
                    };
                }
            }
            // Never a silent drop.
            let text = read_attachment_as_text_block(dir, att)
                .unwrap_or_else(|| attachment_not_sent_note(att));
            GeminiPart::text(Cow::Owned(text))
        })
        .collect()
}

/// Builds the Gemini `generateContent` `tools` array borrowing function declarations directly.
pub(crate) fn gemini_generate_content_tools<'a>(
    base_tools: &'a [Value],
    paid_search: bool,
    provider_tools: bool,
) -> Vec<GeminiGcTool<'a>> {
    let mut gc_tools = Vec::new();
    if paid_search {
        gc_tools.push(GeminiGcTool::GoogleSearch {
            google_search: EmptyJsonObject,
        });
    }
    if provider_tools {
        gc_tools.push(GeminiGcTool::UrlContext {
            url_context: EmptyJsonObject,
        });
        gc_tools.push(GeminiGcTool::CodeExecution {
            code_execution: EmptyJsonObject,
        });
    }
    let decls: Vec<GeminiFunctionDecl<'a>> = base_tools
        .iter()
        .filter_map(|t| {
            let name = t.get("name")?.as_str()?;
            if paid_search && name == "web_search" {
                return None;
            }
            let description = t
                .get("description")
                .and_then(Value::as_str)
                .unwrap_or_default();
            let parameters = t.get("parameters").map_or(
                GeminiParamsWire::EmptyObject {
                    kind: "object",
                    properties: EmptyJsonObject,
                },
                GeminiParamsWire::Borrowed,
            );
            Some(GeminiFunctionDecl {
                name,
                description,
                parameters,
            })
        })
        .collect();
    if !decls.is_empty() {
        gc_tools.push(GeminiGcTool::FunctionDeclarations {
            function_declarations: decls,
        });
    }
    gc_tools
}

#[cfg(test)]
pub(crate) fn build_gemini_generate_contents_with_opts<S: std::hash::BuildHasher>(
    history: &[bistre_protocol::NodeRecord],
    data_dir: Option<&Path>,
    gemini_uris: &HashMap<String, String, S>,
    replay_ctx: Option<&ReplayContext>,
    reads: Option<crate::registry::ModalitySet>,
    has_tools: bool,
) -> Vec<Value> {
    let prep = WireHistoryPrep::new(
        history,
        0,
        replay_ctx,
        crate::tool_call_ids::MAX_TOOL_CALL_ID_LEN,
    );
    let contents =
        build_gemini_generate_contents(&prep, data_dir, gemini_uris, replay_ctx, reads, has_tools);
    crate::wire_history::serialize_items_to_values(&contents)
}
