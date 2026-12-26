//! Pure single-pass metadata extraction helpers for `RenderRow` projection.

use serde_json::Value;

use crate::{NodeRecord, NodeRole, StoredAttachment, project_node_meta_single_pass};

use super::{RenderAskUserPayload, RenderPlanApprovalPayload, RenderTurnUsage};

#[derive(Debug, Clone)]
pub(super) struct ParsedToolCall {
    pub id: String,
    pub name: String,
    pub arguments_json: String,
    pub args_map: Option<serde_json::Map<String, Value>>,
}

#[expect(
    clippy::struct_excessive_bools,
    reason = "Single-pass parsed metadata flags from provider_meta_json."
)]
#[derive(Debug, Clone, Default)]
pub(super) struct ParsedNodeMeta {
    pub calls: Vec<ParsedToolCall>,
    pub result_call_id: String,
    pub result_name: String,
    pub is_error: bool,
    pub risk_tier: String,
    pub diff_text: Option<String>,
    pub checkpoint_id: Option<String>,
    pub duration_ms: u64,
    pub thinking_text: String,
    pub thinking_duration_ms: u64,
    pub has_signature: bool,
    pub goal_check: bool,
    pub bg_task_wakeup: bool,
    pub interrupted: bool,
    pub truncated: bool,
    pub model_id: String,
    pub usage: Option<SingleUsage>,
    pub attachments: Vec<StoredAttachment>,
    pub context_mentions: Vec<String>,
}

#[derive(Debug, Clone, Copy, Default)]
pub(super) struct SingleUsage {
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cached_input_tokens: u64,
    pub cache_creation_input_tokens: u64,
    pub reasoning_tokens: u64,
    pub cost_micros: i64,
    pub cost_known: bool,
    pub usage_estimated: bool,
}

pub(super) fn parse_node_meta(node: &NodeRecord) -> ParsedNodeMeta {
    let mut out = ParsedNodeMeta {
        risk_tier: "tier0_read_only".to_owned(),
        ..ParsedNodeMeta::default()
    };
    let projected = project_node_meta_single_pass(node.provider_meta_json.as_deref());
    out.interrupted = projected.interrupted;
    out.truncated = projected.truncated;
    out.attachments = projected.attachments;
    let Some(raw) = node.provider_meta_json.as_deref().filter(|s| !s.is_empty()) else {
        return out;
    };
    let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(raw) else {
        return out;
    };
    parse_tool_fields(&obj, &mut out);
    parse_thinking_fields(&obj, &mut out);
    parse_usage_fields(&obj, &mut out);
    out.goal_check = obj.get("goal_check").and_then(Value::as_bool) == Some(true);
    out.bg_task_wakeup = obj.get("bg_task_wakeup").and_then(Value::as_bool) == Some(true);
    out.model_id = str_field(&obj, "model_id")
        .or_else(|| str_field(&obj, "model"))
        .unwrap_or_default();
    if let Some(arr) = obj.get("context_mentions").and_then(Value::as_array) {
        out.context_mentions = arr
            .iter()
            .filter_map(|item| {
                let label = item
                    .get("label")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .or_else(|| {
                        item.get("target")
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                    })?;
                Some(label.to_owned())
            })
            .collect();
    }
    out
}

fn str_field(obj: &serde_json::Map<String, Value>, key: &str) -> Option<String> {
    obj.get(key).and_then(Value::as_str).map(str::to_owned)
}

fn non_empty_str(obj: &serde_json::Map<String, Value>, key: &str) -> Option<String> {
    obj.get(key)
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
}

fn u64_field(obj: &serde_json::Map<String, Value>, key: &str) -> u64 {
    obj.get(key).and_then(Value::as_u64).unwrap_or(0)
}

fn parse_tool_fields(obj: &serde_json::Map<String, Value>, out: &mut ParsedNodeMeta) {
    if let Some(calls) = obj.get("tool_calls").and_then(Value::as_array) {
        for item in calls {
            let Some(m) = item.as_object() else { continue };
            let Some(id) = non_empty_str(m, "call_id") else {
                continue;
            };
            let Some(name) = non_empty_str(m, "name") else {
                continue;
            };
            let arguments_json = str_field(m, "arguments_json").unwrap_or_default();
            let args_map = match serde_json::from_str::<Value>(&arguments_json) {
                Ok(v) => v.as_object().cloned(),
                Err(_) => None,
            };
            out.calls.push(ParsedToolCall {
                id,
                name,
                arguments_json,
                args_map,
            });
        }
    }
    if let Some(res) = obj.get("tool_result").and_then(Value::as_object) {
        out.result_call_id = str_field(res, "call_id").unwrap_or_default();
        out.result_name = str_field(res, "name").unwrap_or_default();
        out.is_error = res.get("is_error").and_then(Value::as_bool) == Some(true);
    }
    if let Some(tier) = non_empty_str(obj, "risk_tier") {
        out.risk_tier = tier;
    }
    out.diff_text = non_empty_str(obj, "diff_text");
    out.checkpoint_id = non_empty_str(obj, "checkpoint_id");
    out.duration_ms = u64_field(obj, "duration_ms");
}

fn parse_thinking_fields(obj: &serde_json::Map<String, Value>, out: &mut ParsedNodeMeta) {
    out.thinking_text = str_field(obj, "thinking_text")
        .or_else(|| str_field(obj, "reasoning_text"))
        .unwrap_or_default();
    out.thinking_duration_ms = u64_field(obj, "thinking_duration_ms");
    let direct_sig = non_empty_str(obj, "thought_signature").is_some()
        || non_empty_str(obj, "reasoning_signature").is_some();
    let block_sig = obj
        .get("reasoning_blocks")
        .and_then(Value::as_array)
        .is_some_and(|arr| {
            arr.iter().any(|b| {
                b.as_object()
                    .and_then(|m| non_empty_str(m, "signature"))
                    .is_some()
            })
        });
    out.has_signature = direct_sig || block_sig;
}

fn parse_usage_fields(obj: &serde_json::Map<String, Value>, out: &mut ParsedNodeMeta) {
    let src = obj.get("usage").and_then(Value::as_object).unwrap_or(obj);
    let input_tokens = u64_field(src, "input_tokens");
    let output_tokens = u64_field(src, "output_tokens");
    let cached_input_tokens = u64_field(src, "cached_input_tokens");
    let cache_creation_input_tokens = u64_field(src, "cache_creation_input_tokens");
    let reasoning_tokens = u64_field(src, "reasoning_tokens");
    let cost_micros = src
        .get("estimated_cost_micros")
        .or_else(|| src.get("cost_micros"))
        .and_then(Value::as_i64)
        .unwrap_or(0);
    let has_any =
        input_tokens > 0 || output_tokens > 0 || cost_micros > 0 || obj.get("usage").is_some();
    if !has_any {
        return;
    }
    let cost_known = src
        .get("cost_known")
        .and_then(Value::as_bool)
        .unwrap_or(cost_micros > 0);
    let usage_estimated = src
        .get("usage_estimated")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    out.usage = Some(SingleUsage {
        input_tokens,
        output_tokens,
        cached_input_tokens,
        cache_creation_input_tokens,
        reasoning_tokens,
        cost_micros,
        cost_known,
        usage_estimated,
    });
}

pub(super) fn is_tool_step_node(node: &NodeRecord, meta: &ParsedNodeMeta) -> bool {
    node.role == NodeRole::Tool
        || (node.role == NodeRole::Assistant
            && node.content.trim().is_empty()
            && !meta.calls.is_empty())
}

pub(super) fn find_matching_call<'a>(
    nodes: &[&NodeRecord],
    metas: &'a [ParsedNodeMeta],
    index: usize,
    call_id: &str,
) -> Option<&'a ParsedToolCall> {
    let mut i = index;
    while i > 0 {
        i -= 1;
        let Some(node) = nodes.get(i) else { break };
        if node.role == NodeRole::Tool {
            continue;
        }
        if node.role != NodeRole::Assistant {
            return None;
        }
        let meta = metas.get(i)?;
        return meta.calls.iter().find(|c| c.id == call_id);
    }
    None
}

pub(super) fn ask_user_of(
    nodes: &[&NodeRecord],
    metas: &[ParsedNodeMeta],
    index: usize,
) -> Option<RenderAskUserPayload> {
    let node = nodes.get(index)?;
    let meta = metas.get(index)?;
    if node.role != NodeRole::Tool || meta.result_name != "ask_user" || meta.is_error {
        return None;
    }
    let call = find_matching_call(nodes, metas, index, &meta.result_call_id)?;
    let args = call.args_map.as_ref()?;
    let question = args.get("question")?.as_str()?.trim();
    if question.is_empty() {
        return None;
    }
    let options = args
        .get("options")
        .and_then(Value::as_array)
        .map_or_else(Vec::new, |arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
                .collect()
        });
    Some(RenderAskUserPayload {
        question: question.to_owned(),
        options,
    })
}

pub(super) fn plan_approval_of(
    nodes: &[&NodeRecord],
    metas: &[ParsedNodeMeta],
    index: usize,
) -> Option<RenderPlanApprovalPayload> {
    let node = nodes.get(index)?;
    let meta = metas.get(index)?;
    if node.role != NodeRole::Tool || meta.result_name != "exit_plan_mode" || meta.is_error {
        return None;
    }
    let call = find_matching_call(nodes, metas, index, &meta.result_call_id)?;
    let args = call.args_map.as_ref()?;
    let summary = args.get("summary")?.as_str()?.trim();
    if summary.is_empty() {
        return None;
    }
    let title = args
        .get("title")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    Some(RenderPlanApprovalPayload {
        title,
        summary: summary.to_owned(),
    })
}

pub(super) fn tool_call_summary(call: &ParsedToolCall) -> String {
    let Some(args) = call.args_map.as_ref() else {
        return call.name.clone();
    };
    for key in ["path", "from", "pattern", "command", "url", "query"] {
        let Some(raw) = args.get(key).and_then(Value::as_str) else {
            continue;
        };
        let clean = raw.trim().replace('\n', " ");
        if clean.is_empty() {
            continue;
        }
        let clipped: String = clean.chars().take(120).collect();
        return format!("{} {clipped}", call.name);
    }
    call.name.clone()
}

pub(super) fn aggregate_turn_usage(items: &[SingleUsage]) -> Option<RenderTurnUsage> {
    if items.is_empty() {
        return None;
    }
    let mut agg = RenderTurnUsage {
        request_count: u32::try_from(items.len()).unwrap_or(u32::MAX),
        cost_known: true,
        ..RenderTurnUsage::default()
    };
    for u in items {
        agg.input_tokens = agg.input_tokens.saturating_add(u.input_tokens);
        agg.output_tokens = agg.output_tokens.saturating_add(u.output_tokens);
        agg.cached_input_tokens = agg
            .cached_input_tokens
            .saturating_add(u.cached_input_tokens);
        agg.cache_creation_input_tokens = agg
            .cache_creation_input_tokens
            .saturating_add(u.cache_creation_input_tokens);
        agg.reasoning_tokens = agg.reasoning_tokens.saturating_add(u.reasoning_tokens);
        agg.cost_micros = agg.cost_micros.saturating_add(u.cost_micros);
        agg.cost_known &= u.cost_known;
        agg.usage_estimated |= u.usage_estimated;
    }
    Some(agg)
}
