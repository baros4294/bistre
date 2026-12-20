use std::collections::HashMap;
use std::io::Write as _;
use std::time::Instant;

use bistre_protocol::{NodeRecord, NodeRole, ProviderDialect};
use serde_json::json;

use super::{
    ParsedHistory, answer_dangling_tool_calls_parsed, parse_turn_wire_meta_count,
    reset_parse_turn_wire_meta_count,
};
use crate::compaction::{
    TurnToolCompactionPolicy, compact_tool_outputs_for_turn_parsed,
    compact_tool_outputs_with_policy, compact_tool_outputs_with_policy_with_metas,
    enforce_role_alternation_parsed, evict_superseded_reads_for_summary,
};
use crate::replay_policy::{
    ReplayContext, TurnOriginMeta, answer_dangling_tool_calls, blake3_short_hash,
    parse_turn_wire_meta,
};
use crate::tool_call_ids::{OPENAI_CHAT_MAX_TOOL_CALL_ID_LEN, ToolIdPlan};
use crate::wire_history::{
    build_anthropic_messages_with_opts, build_openai_compat_messages_with_opts,
    build_openai_responses_input_with_opts,
};
use crate::wire_history_gemini::{
    build_gemini_generate_contents_with_opts, build_gemini_interactions_input_with_opts,
};

fn synthetic_assistant_meta(
    origin: &TurnOriginMeta,
    turn: usize,
    call_id: &str,
    path: &str,
    thinking_blob: &str,
    sig_blob: &str,
) -> String {
    json!({
        "origin": origin,
        "server_state": { "response_id": format!("resp_{turn:03}"), "store_enabled": true },
        "reasoning_blocks": [
            {
                "kind": "anthropic_thinking",
                "thinking": thinking_blob,
                "signature": sig_blob,
            },
            {
                "kind": "open_ai_reasoning",
                "id": format!("rs_{turn:03}"),
                "summary": [{ "type": "summary_text", "text": "Checked file" }],
                "encrypted_content": sig_blob,
            },
            {
                "kind": "gemini_thought",
                "text": thinking_blob,
                "signature": sig_blob,
            }
        ],
        "tool_calls": [
            {
                "call_id": call_id,
                "name": "read",
                "arguments_json": format!("{{\"path\":\"{path}\"}}"),
                "thought_signature": sig_blob,
            }
        ],
        "thinking_text": thinking_blob,
        "replay_reasoning_content": true,
    })
    .to_string()
}

fn build_synthetic_branch(node_count: usize) -> Vec<NodeRecord> {
    let sig_blob = "S".repeat(2048);
    let thinking_blob = "Analyzing module boundaries and invariants. ".repeat(48);
    let origin = TurnOriginMeta {
        dialect: ProviderDialect::Anthropic,
        provider_id: "prov-bench".to_owned(),
        model_id: "test-reasoning-model".to_owned(),
        system_hash: blake3_short_hash("sys"),
        tools_hash: blake3_short_hash("tools"),
    };
    let mut nodes = Vec::with_capacity(node_count);
    for i in 0..node_count {
        let turn = i / 3;
        let role = match i % 3 {
            0 => NodeRole::User,
            1 => NodeRole::Assistant,
            _ => NodeRole::Tool,
        };
        let call_id = format!("call_{turn:03}");
        let path = format!("src/mod_{}.rs", turn % 5);
        let (content, meta) = match role {
            NodeRole::User => (format!("Inspect {path} on turn {turn}"), None),
            NodeRole::Assistant => (
                format!("Reading {path}"),
                Some(synthetic_assistant_meta(
                    &origin,
                    turn,
                    &call_id,
                    &path,
                    &thinking_blob,
                    &sig_blob,
                )),
            ),
            NodeRole::Tool => {
                let meta_val = json!({
                    "tool_result": { "call_id": call_id, "name": "read", "is_error": false }
                });
                (
                    format!("fn item_{turn}() {{}}\n{}", "line content\n".repeat(40)),
                    Some(meta_val.to_string()),
                )
            }
            NodeRole::System | NodeRole::CompactionSummary => (String::new(), None),
        };
        nodes.push(NodeRecord {
            id: format!("n-{i:04}"),
            thread_id: "thread-bench".to_owned(),
            parent_id: i.checked_sub(1).map(|p| format!("n-{p:04}")),
            role,
            content,
            provider_meta_json: meta,
            created_at_ms: i64::try_from(i).unwrap_or(0) * 1000,
        });
    }
    nodes
}

fn emit_bench_line(line: &str) {
    let mut out = std::io::stdout().lock();
    if writeln!(out, "{line}").is_err() {
        tracing::debug!("stdout closed during benchmark");
    }
}

#[test]
fn streaming_meta_parser_handles_valid_malformed_and_legacy_inputs() {
    assert!(parse_turn_wire_meta(None).origin.is_none());
    assert_eq!(parse_turn_wire_meta(Some("not json")).tool_calls.len(), 0);
    assert!(parse_turn_wire_meta(Some("[1, 2, 3]")).origin.is_none());
    assert!(parse_turn_wire_meta(Some("null")).thinking_text.is_none());

    let valid = json!({
        "origin": {
            "dialect": "anthropic",
            "provider_id": "prov-1",
            "model_id": "test-reasoning-model",
            "system_hash": "abc",
            "tools_hash": "def"
        },
        "server_state": { "response_id": "resp_1", "store_enabled": true },
        "reasoning_blocks": [{ "kind": "plain_reasoning", "text": "step 1" }],
        "tool_calls": [{ "call_id": "c1", "name": "read", "arguments_json": "{}" }],
        "tool_result": { "call_id": "c1", "name": "read", "is_error": false },
        "thinking_text": "  useful trace  ",
        "replay_reasoning_content": true,
        "legacy_unknown_field": { "nested": [1, 2, 3] }
    })
    .to_string();
    let parsed = parse_turn_wire_meta(Some(&valid));
    assert_eq!(
        parsed.origin.as_ref().map(|o| o.model_id.as_str()),
        Some("test-reasoning-model")
    );
    assert_eq!(
        parsed
            .server_state
            .as_ref()
            .and_then(|s| s.response_id.as_deref()),
        Some("resp_1")
    );
    assert_eq!(parsed.reasoning_blocks.len(), 1);
    assert_eq!(parsed.tool_calls.len(), 1);
    assert_eq!(
        parsed.tool_result.as_ref().map(|r| r.call_id.as_str()),
        Some("c1")
    );
    assert_eq!(parsed.thinking_text.as_deref(), Some("  useful trace  "));
    assert!(parsed.replay_reasoning_content);

    let partial_bad = json!({
        "origin": "wrong-type",
        "tool_calls": 42,
        "reasoning_blocks": { "not": "an array" },
        "thinking_text": "   \n\t  ",
        "replay_reasoning_content": "yes",
        "server_state": { "response_id": "resp_ok", "store_enabled": true },
        "tool_result": { "call_id": "c_ok", "name": "read", "is_error": true }
    })
    .to_string();
    let lenient = parse_turn_wire_meta(Some(&partial_bad));
    assert!(lenient.origin.is_none());
    assert_eq!(lenient.tool_calls.len(), 0);
    assert_eq!(lenient.reasoning_blocks.len(), 0);
    assert!(lenient.thinking_text.is_none());
    assert!(!lenient.replay_reasoning_content);
    assert_eq!(
        lenient
            .server_state
            .as_ref()
            .and_then(|s| s.response_id.as_deref()),
        Some("resp_ok")
    );
    assert_eq!(
        lenient.tool_result.as_ref().map(|r| r.call_id.as_str()),
        Some("c_ok")
    );
}

#[test]
fn compaction_and_read_eviction_parse_each_node_at_most_once() {
    let branch = build_synthetic_branch(100);

    reset_parse_turn_wire_meta_count();
    let compacted = compact_tool_outputs_with_policy(&branch, 256, 100, true, false);
    let compact_parses = parse_turn_wire_meta_count();
    assert_eq!(compacted.len(), branch.len());
    assert!(
        compact_parses <= branch.len(),
        "expected <= {} parses, got {compact_parses}",
        branch.len()
    );

    let refs: Vec<&NodeRecord> = branch.iter().collect();
    reset_parse_turn_wire_meta_count();
    let deduped = evict_superseded_reads_for_summary(&refs);
    let evict_parses = parse_turn_wire_meta_count();
    assert!(deduped.len() < branch.len());
    assert_eq!(evict_parses, branch.len());
}

#[test]
fn projection_stages_reuse_parsed_history_without_reparsing() {
    let mut branch = build_synthetic_branch(60);
    // Append an assistant turn with a dangling tool call and an empty assistant turn.
    branch.push(NodeRecord {
        id: "a-dangle".to_owned(),
        thread_id: "thread-bench".to_owned(),
        parent_id: branch.last().map(|n| n.id.clone()),
        role: NodeRole::Assistant,
        content: "Calling tool".to_owned(),
        provider_meta_json: Some(
            json!({
                "tool_calls": [{ "call_id": "c_dangle", "name": "read", "arguments_json": "{}" }]
            })
            .to_string(),
        ),
        created_at_ms: 90_000,
    });
    branch.push(NodeRecord {
        id: "u-after".to_owned(),
        thread_id: "thread-bench".to_owned(),
        parent_id: Some("a-dangle".to_owned()),
        role: NodeRole::User,
        content: "Continue".to_owned(),
        provider_meta_json: None,
        created_at_ms: 91_000,
    });

    let policy = TurnToolCompactionPolicy {
        max_tool_chars: 256,
        ctx_window: Some(1_000),
        base_tokens: 800,
        cache_ratio_permille: 100,
        is_continuing: false,
        history_open_available: false,
    };
    let expected_len = branch.len();
    let baseline_dangling = answer_dangling_tool_calls(branch.clone());

    reset_parse_turn_wire_meta_count();
    let parsed = ParsedHistory::from_vec(branch);
    let compacted = compact_tool_outputs_for_turn_parsed(parsed, &policy);
    let mut answered = answer_dangling_tool_calls_parsed(compacted);
    answered.retain_with_meta(|n, meta| {
        n.role != NodeRole::Assistant || !n.content.trim().is_empty() || !meta.tool_calls.is_empty()
    });
    let final_hist = enforce_role_alternation_parsed(answered, false);
    let call_count = parse_turn_wire_meta_count();

    assert_eq!(call_count, expected_len);
    assert_eq!(final_hist.len(), baseline_dangling.len());
    assert!(
        final_hist
            .iter()
            .any(|n| n.id == "a-dangle:did-not-run:c_dangle")
    );
}

#[test]
fn wire_history_builders_parse_each_node_once_per_dialect() {
    let branch = build_synthetic_branch(100);
    let empty_refs: HashMap<String, String> = HashMap::new();
    let replay_ctx = ReplayContext::new(
        ProviderDialect::Anthropic,
        "prov-bench",
        "test-reasoning-model",
        "sys",
        "tools",
        Some("thread-bench"),
    );

    reset_parse_turn_wire_meta_count();
    let oai = build_openai_responses_input_with_opts(
        &branch,
        None,
        &empty_refs,
        Some(&replay_ctx),
        0,
        None,
        true,
    );
    assert_eq!(parse_turn_wire_meta_count(), branch.len());
    assert_ne!(oai.len(), 0);

    reset_parse_turn_wire_meta_count();
    let anth = build_anthropic_messages_with_opts(
        &branch,
        None,
        &empty_refs,
        Some(&replay_ctx),
        None,
        true,
    );
    assert_eq!(parse_turn_wire_meta_count(), branch.len());
    assert_ne!(anth.len(), 0);

    reset_parse_turn_wire_meta_count();
    let compat =
        build_openai_compat_messages_with_opts(&branch, None, Some(&replay_ctx), false, None, true);
    assert_eq!(parse_turn_wire_meta_count(), branch.len());
    assert_ne!(compat.len(), 0);

    reset_parse_turn_wire_meta_count();
    let gem_int = build_gemini_interactions_input_with_opts(
        &branch,
        None,
        &empty_refs,
        Some(&replay_ctx),
        0,
        None,
        true,
    );
    assert_eq!(parse_turn_wire_meta_count(), branch.len());
    assert_ne!(gem_int.len(), 0);

    reset_parse_turn_wire_meta_count();
    let gem_gc = build_gemini_generate_contents_with_opts(
        &branch,
        None,
        &empty_refs,
        Some(&replay_ctx),
        None,
        true,
    );
    assert_eq!(parse_turn_wire_meta_count(), branch.len());
    assert_ne!(gem_gc.len(), 0);

    // Thin slice wrappers on ToolIdPlan stay consistent with pre-parsed plans.
    let plan_default = ToolIdPlan::new(&branch);
    let plan_chat = ToolIdPlan::new_with_max_len(&branch, OPENAI_CHAT_MAX_TOOL_CALL_ID_LEN);
    assert_eq!(plan_default.call(1, "call_000"), Some("call_000"));
    assert_eq!(plan_chat.call(1, "call_000"), Some("call_000"));
}

fn run_five_wire_dialects(
    branch: &[NodeRecord],
    empty_refs: &HashMap<String, String>,
    replay_ctx: &ReplayContext,
) -> usize {
    let oai = build_openai_responses_input_with_opts(
        branch,
        None,
        empty_refs,
        Some(replay_ctx),
        0,
        None,
        true,
    );
    let anth =
        build_anthropic_messages_with_opts(branch, None, empty_refs, Some(replay_ctx), None, true);
    let compat =
        build_openai_compat_messages_with_opts(branch, None, Some(replay_ctx), false, None, true);
    let gem_int = build_gemini_interactions_input_with_opts(
        branch,
        None,
        empty_refs,
        Some(replay_ctx),
        0,
        None,
        true,
    );
    let gem_gc = build_gemini_generate_contents_with_opts(
        branch,
        None,
        empty_refs,
        Some(replay_ctx),
        None,
        true,
    );
    oai.len() + anth.len() + compat.len() + gem_int.len() + gem_gc.len()
}

#[test]
fn bench_hundred_node_branch_projection_and_wire_serialization() {
    let branch = build_synthetic_branch(100);
    let empty_refs: HashMap<String, String> = HashMap::new();
    let replay_ctx = ReplayContext::new(
        ProviderDialect::Anthropic,
        "prov-bench",
        "test-reasoning-model",
        "sys",
        "tools",
        Some("thread-bench"),
    );
    let iters = 20_usize;

    let t_proj = Instant::now();
    let mut projected_len = 0_usize;
    for _ in 0..iters {
        let parsed = ParsedHistory::from_vec(branch.clone());
        let compacted_nodes = compact_tool_outputs_with_policy_with_metas(
            parsed.nodes(),
            parsed.metas(),
            256,
            100,
            true,
            false,
        );
        let (_, metas) = parsed.into_parts();
        let compacted = ParsedHistory::from_parts(compacted_nodes, metas);
        let mut sendable = answer_dangling_tool_calls_parsed(compacted);
        sendable.retain_with_meta(|n, meta| {
            n.role != NodeRole::Assistant
                || !n.content.trim().is_empty()
                || !meta.tool_calls.is_empty()
        });
        let final_hist = enforce_role_alternation_parsed(sendable, false);
        projected_len = final_hist.len();
    }
    let proj_us = t_proj.elapsed().as_micros() / u128::try_from(iters).unwrap_or(1);

    let t_wire = Instant::now();
    let mut wire_total = 0_usize;
    for _ in 0..iters {
        wire_total = run_five_wire_dialects(&branch, &empty_refs, &replay_ctx);
    }
    let wire_us = t_wire.elapsed().as_micros() / u128::try_from(iters).unwrap_or(1);

    emit_bench_line(&format!(
        "[BRANCH_100_BENCH] projection={proj_us}us/iter wire_5_dialects={wire_us}us/iter projected_len={projected_len} wire_total={wire_total}"
    ));
    assert!(projected_len > 0);
    assert!(wire_total > 0);
}
