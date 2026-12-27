use std::collections::HashMap;
use std::io::Write as _;
use std::time::Instant;

use bistre_protocol::{NodeRecord, NodeRole, ProviderDialect};
use serde_json::json;

use super::{
    ParsedHistory, answer_dangling_tool_calls_parsed, parse_turn_wire_meta_count,
    reset_parse_turn_wire_meta_count,
};
use crate::compaction::enforce_role_alternation_parsed;
use crate::providers::StreamRequestOptions;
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
            NodeRole::System | NodeRole::Unknown => (String::new(), None),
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

    let expected_len = branch.len();
    let baseline_dangling = answer_dangling_tool_calls(branch.clone());

    reset_parse_turn_wire_meta_count();
    let final_hist = project_branch_parsed(branch);
    let call_count = parse_turn_wire_meta_count();

    assert_eq!(call_count, expected_len);
    assert_eq!(final_hist.len(), baseline_dangling.len());
    assert!(
        final_hist
            .iter()
            .any(|n| n.id == "a-dangle:did-not-run:c_dangle")
    );
}

fn bench_replay_ctx() -> ReplayContext {
    ReplayContext::new(
        ProviderDialect::Anthropic,
        "prov-bench",
        "test-reasoning-model",
        "sys",
        "tools",
        Some("thread-bench"),
    )
}

fn project_branch_parsed(branch: Vec<NodeRecord>) -> Vec<NodeRecord> {
    let parsed = ParsedHistory::from_vec(branch);
    let mut answered = answer_dangling_tool_calls_parsed(parsed);
    answered.retain_with_meta(|n, meta| {
        n.role != NodeRole::Assistant || !n.content.trim().is_empty() || !meta.tool_calls.is_empty()
    });
    enforce_role_alternation_parsed(answered, false)
}

#[test]
fn wire_history_builders_parse_each_node_once_per_dialect() {
    let branch = build_synthetic_branch(100);
    let empty_refs: HashMap<String, String> = HashMap::new();
    let replay_ctx = bench_replay_ctx();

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
    let opts = StreamRequestOptions {
        replay_ctx: Some(&replay_ctx),
        ..Default::default()
    };
    let gem_int =
        build_gemini_interactions_input_with_opts(&branch, None, &empty_refs, 0, true, &opts);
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
    let opts = StreamRequestOptions {
        replay_ctx: Some(replay_ctx),
        ..Default::default()
    };
    let gem_int =
        build_gemini_interactions_input_with_opts(branch, None, empty_refs, 0, true, &opts);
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
    let replay_ctx = bench_replay_ctx();
    let iters = 20_usize;

    let t_proj = Instant::now();
    let mut projected_len = 0_usize;
    for _ in 0..iters {
        projected_len = project_branch_parsed(branch.clone()).len();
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

#[test]
fn streaming_meta_parser_extracts_attachments_and_context_attachments_leniently() {
    let valid = json!({
        "attachments": [{
            "id": "att-1",
            "name": "photo.png",
            "mime_type": "image/png",
            "size_bytes": 128,
            "blake3_hex": "deadbeef",
            "blob_rel_path": "blobs/photo.png"
        }],
        "context_attachments": [
            {
                "kind": "file",
                "target": "src/lib.rs",
                "label": "lib.rs",
                "content": "pub fn ok() {}",
                "truncated": false,
                "ok": true
            },
            {
                "kind": "file",
                "target": "missing.rs",
                "label": "missing.rs",
                "content": "",
                "truncated": false,
                "ok": false,
                "error_detail": "not found"
            }
        ]
    })
    .to_string();
    let parsed = parse_turn_wire_meta(Some(&valid));
    assert_eq!(parsed.attachments.len(), 1);
    assert_eq!(
        parsed.attachments.first().map(|a| a.name.as_str()),
        Some("photo.png")
    );
    assert_eq!(parsed.context_attachments.len(), 2);
    assert_eq!(
        parsed
            .context_attachments
            .first()
            .map(|c| c.target.as_str()),
        Some("src/lib.rs")
    );

    let malformed = json!({
        "attachments": "not-an-array",
        "context_attachments": { "bad": true },
        "tool_calls": [{ "call_id": "c1", "name": "read", "arguments_json": "{}" }]
    })
    .to_string();
    let lenient = parse_turn_wire_meta(Some(&malformed));
    assert_eq!(lenient.attachments.len(), 0);
    assert_eq!(lenient.context_attachments.len(), 0);
    assert_eq!(lenient.tool_calls.len(), 1);
}

fn build_multimodal_context_branch(
    dir: &std::path::Path,
) -> Result<Vec<NodeRecord>, Box<dyn std::error::Error>> {
    let tiny_png = [
        0x89_u8, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
        0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00,
        0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63,
        0x00, 0x01, 0x00, 0x00, 0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00,
        0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
    ];
    let mut nodes = Vec::new();
    for i in 0..10_usize {
        let att = crate::attachments::store_attachment_bytes(
            dir,
            format!("img_{i}.png"),
            "image/png".to_owned(),
            &tiny_png,
        )?;
        let meta = if i == 9 {
            json!({
                "attachments": [att],
                "context_attachments": [{
                    "kind": "file",
                    "target": "src/lib.rs",
                    "label": "lib.rs",
                    "content": "pub const OK: bool = true;",
                    "truncated": false,
                    "ok": true
                }]
            })
        } else {
            json!({ "attachments": [att] })
        };
        nodes.push(NodeRecord {
            id: format!("u-{i}"),
            thread_id: "thread-mm".to_owned(),
            parent_id: None,
            role: NodeRole::User,
            content: format!("Inspect image {i}"),
            provider_meta_json: Some(meta.to_string()),
            created_at_ms: i64::try_from(i).unwrap_or(0) * 1000,
        });
    }
    Ok(nodes)
}

#[test]
fn single_pass_wire_builders_preserve_attachments_context_prefix_and_image_retention()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let branch = build_multimodal_context_branch(dir.path())?;
    let empty_refs: HashMap<String, String> = HashMap::new();
    let replay_ctx = bench_replay_ctx();
    let opts = StreamRequestOptions {
        replay_ctx: Some(&replay_ctx),
        ..Default::default()
    };

    let cases: [(&str, Vec<serde_json::Value>); 5] = [
        ("openai_responses", {
            reset_parse_turn_wire_meta_count();
            let out = build_openai_responses_input_with_opts(
                &branch,
                Some(dir.path()),
                &empty_refs,
                Some(&replay_ctx),
                0,
                None,
                true,
            );
            assert_eq!(parse_turn_wire_meta_count(), branch.len());
            out
        }),
        ("anthropic", {
            reset_parse_turn_wire_meta_count();
            let out = build_anthropic_messages_with_opts(
                &branch,
                Some(dir.path()),
                &empty_refs,
                Some(&replay_ctx),
                None,
                true,
            );
            assert_eq!(parse_turn_wire_meta_count(), branch.len());
            out
        }),
        ("openai_compat", {
            reset_parse_turn_wire_meta_count();
            let out = build_openai_compat_messages_with_opts(
                &branch,
                Some(dir.path()),
                Some(&replay_ctx),
                false,
                None,
                true,
            );
            assert_eq!(parse_turn_wire_meta_count(), branch.len());
            out
        }),
        ("gemini_interactions", {
            reset_parse_turn_wire_meta_count();
            let out = build_gemini_interactions_input_with_opts(
                &branch,
                Some(dir.path()),
                &empty_refs,
                0,
                true,
                &opts,
            );
            assert_eq!(parse_turn_wire_meta_count(), branch.len());
            out
        }),
        ("gemini_generate_content", {
            reset_parse_turn_wire_meta_count();
            let out = build_gemini_generate_contents_with_opts(
                &branch,
                Some(dir.path()),
                &empty_refs,
                Some(&replay_ctx),
                None,
                true,
            );
            assert_eq!(parse_turn_wire_meta_count(), branch.len());
            out
        }),
    ];

    for (name, wire) in cases {
        let serialized = serde_json::Value::Array(wire).to_string();
        assert!(
            serialized.contains("[Earlier image omitted: img_0.png]")
                && serialized.contains("[Earlier image omitted: img_1.png]")
                && !serialized.contains("[Earlier image omitted: img_9.png]")
                && serialized.contains("pub const OK: bool = true;")
                && serialized.contains("src/lib.rs"),
            "{name} failed single-pass parity check"
        );
    }
    Ok(())
}

#[test]
fn zero_dom_human_user_turn_and_attachment_parsers_handle_edge_cases() {
    let human_cases = [
        (r#"{"origin":"human"}"#, true),
        (r#"{"origin":"human","extra":{"nested":[1,2]}}"#, true),
        (r#"{"origin":"goal_reminder"}"#, false),
        (r"{}", true),
        (r#"{"attachments":[{"id":"a1"}]}"#, true),
        (r#"{"attachments":[],"other":1}"#, false),
        (r#"{"origin":123}"#, false),
        (r#"{"origin":null,"attachments":[]}"#, false),
        (r#"{"origin":"human","origin":"synthetic"}"#, false),
        (r"[1,2]", false),
        (r"null", false),
        (r"{invalid", false),
        (r#"{"origin":"human"} trailing"#, false),
    ];
    for (raw, expected) in human_cases {
        assert_eq!(
            super::json_is_human_user_turn_meta(
                raw,
                crate::goal::TURN_ORIGIN_KEY,
                crate::goal::ORIGIN_HUMAN,
            ),
            expected,
            "human_user_turn_meta mismatch for {raw}"
        );
    }

    for empty_case in [
        None,
        Some(r#"{"origin":"human"}"#),
        Some(r"{malformed"),
        Some(r#"{"attachments":null}"#),
        Some(r#"{"attachments":"bad"}"#),
    ] {
        assert_eq!(
            crate::attachments::parse_node_attachments(empty_case).len(),
            0,
            "expected empty attachments for {empty_case:?}"
        );
    }
    let valid_att = r#"{"extra":42,"attachments":[{"id":"att_1","name":"a.txt","mime_type":"text/plain","blob_rel_path":"attachments/abc.txt","size_bytes":5,"blake3_hex":"abc"}]}"#;
    let parsed = crate::attachments::parse_node_attachments(Some(valid_att));
    assert_eq!(parsed.len(), 1);
    assert_eq!(parsed.first().map(|a| a.id.as_str()), Some("att_1"));
}
