//! Zero-dependency deterministic hotspots for Linux `valgrind --tool=callgrind` instruction-count
//! gates (`<= 3%` Ir delta).
//!
//! Linux CI usage:
//! `cargo test --release -p bistre-core --test callgrind_harness --no-run`
//! `valgrind --tool=callgrind <test-bin> --exact callgrind_sse_framing --nocapture`

use std::hint::black_box;

use bistre_core::{
    SseFramer, StreamState, bench_apply_masked_tools, bench_count_tokens,
    extract_markdown_link_sources,
};
use bistre_protocol::{
    NodeRecord, NodeRole, ProviderDialect, ThreadMode, project_node_meta_single_pass,
};
use bistre_storage::{ImportedNodeInput, ImportedThreadInput, StorageHandle};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn callgrind_sse_framing() -> TestResult {
    let chunk = b"data: {\"choices\":[{\"delta\":{\"content\":\"deterministic token \"}}]}\n\n";
    let mut framer = SseFramer::new();
    let mut total = 0_usize;
    for _ in 0..500 {
        total = total.saturating_add(framer.push_bytes(black_box(chunk))?.len());
    }
    total = total.saturating_add(framer.finish().len());
    assert_eq!(black_box(total), 500);
    Ok(())
}

#[test]
fn callgrind_sse_stream_deltas() {
    let cases = [
        (
            ProviderDialect::OpenAi,
            r#"{"type":"response.output_text.delta","delta":"deterministic token "}"#,
            r#"{"type":"response.reasoning_summary_text.delta","delta":"step "}"#,
        ),
        (
            ProviderDialect::Anthropic,
            r#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"deterministic token "}}"#,
            r#"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"step "}}"#,
        ),
        (
            ProviderDialect::GoogleGemini,
            r#"{"event_type":"step.delta","delta":{"type":"text","text":"deterministic token "}}"#,
            r#"{"event_type":"step.delta","delta":{"type":"thought_summary","content":{"type":"text","text":"step "}}}"#,
        ),
        (
            ProviderDialect::CustomOpenAi,
            r#"{"choices":[{"index":0,"delta":{"content":"deterministic token "},"finish_reason":null}]}"#,
            r#"{"choices":[{"index":0,"delta":{"reasoning_content":"step "},"finish_reason":null}]}"#,
        ),
    ];
    let mut visible_bytes = 0_usize;
    let mut thinking_bytes = 0_usize;
    for (dialect, text_frame, think_frame) in cases {
        let mut state = StreamState::default();
        let mut on_delta = |s: &str| visible_bytes = visible_bytes.saturating_add(s.len());
        let mut on_think = |s: &str| thinking_bytes = thinking_bytes.saturating_add(s.len());
        for _ in 0..40 {
            state.handle_payload(
                dialect,
                black_box(think_frame),
                &mut on_delta,
                &mut on_think,
            );
            state.handle_payload(dialect, black_box(text_frame), &mut on_delta, &mut on_think);
        }
    }
    assert_eq!(
        black_box(visible_bytes),
        4 * 40 * "deterministic token ".len()
    );
    assert_eq!(black_box(thinking_bytes), 4 * 40 * "step ".len());
}

#[test]
fn callgrind_tokenizer() {
    let sample =
        "Rust pure-widgets architecture keeps storage, protocol, and context deterministic.\n"
            .repeat(32);
    let first = bench_count_tokens(black_box(&sample));
    let mut acc = first;
    for _ in 0..64 {
        acc = acc.saturating_add(bench_count_tokens(black_box(&sample)));
    }
    assert!(first > 100);
    assert_eq!(black_box(acc), first.saturating_mul(65));
}

#[test]
fn callgrind_grounding() {
    let body =
        "Reference [Alpha](https://example.org/a) and [Beta](https://example.org/b).\n".repeat(64);
    let mut count = 0_usize;
    for _ in 0..20 {
        count = count.saturating_add(extract_markdown_link_sources(black_box(&body)).len());
    }
    assert_eq!(black_box(count), 1280);
}

#[test]
fn callgrind_compaction() {
    let branch: Vec<NodeRecord> = (0..240_usize)
        .map(|i| NodeRecord {
            id: format!("cg-{i:04}"),
            thread_id: "t-cg".to_owned(),
            parent_id: i.checked_sub(1).map(|p| format!("cg-{p:04}")),
            role: match i % 3 {
                0 => NodeRole::User,
                1 => NodeRole::Assistant,
                _ => NodeRole::Tool,
            },
            content: format!("Tool output block {i}: {}", "line_data ".repeat(18)),
            provider_meta_json: None,
            created_at_ms: i64::try_from(i).unwrap_or(0),
        })
        .collect();
    let masked_ids: Vec<String> = branch
        .iter()
        .filter(|n| n.role == NodeRole::Tool)
        .take(40)
        .map(|n| n.id.clone())
        .collect();
    let compacted = bench_apply_masked_tools(black_box(branch), black_box(&masked_ids), true);
    assert_eq!(black_box(compacted.len()), 240);
}

#[test]
fn callgrind_project_node_meta() {
    let raw = serde_json::json!({
        "model_id": "test-chat-model",
        "input_tokens": 512,
        "output_tokens": 128,
        "interrupted": false,
        "truncated": false,
        "reasoning_blocks": [{"kind": "plain_reasoning", "text": "x".repeat(1024)}],
        "server_state": {"response_id": "r-1"},
        "grounding": {"v": 1, "sources": []},
    })
    .to_string();
    let mut total_bytes = 0_usize;
    for _ in 0..100 {
        let projected = project_node_meta_single_pass(Some(black_box(&raw)));
        total_bytes =
            total_bytes.saturating_add(projected.slim_meta_json.as_ref().map_or(0, String::len));
    }
    assert!(black_box(total_bytes) > 0);
}

#[test]
fn callgrind_fork_fts5() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("cg.sqlite"))?;
    let mut nodes = Vec::with_capacity(40);
    let mut prev: Option<String> = None;
    for i in 0..40_usize {
        let oid = format!("cg-n-{i:03}");
        nodes.push(ImportedNodeInput {
            old_id: oid.clone(),
            parent_old_id: prev,
            role: if i % 2 == 0 {
                NodeRole::User
            } else {
                NodeRole::Assistant
            },
            content: format!("Deterministic archive turn {i} alpha_keyword 日本語テスト"),
            provider_meta_json: None,
        });
        prev = Some(oid);
    }
    storage.import_threads_atomic(vec![ImportedThreadInput {
        title: "CG Thread".to_owned(),
        mode: ThreadMode::Act,
        topic: "general".to_owned(),
        is_pinned: false,
        active_head_old_id: prev,
        nodes,
    }])?;
    let tid = storage
        .list_threads(None)?
        .first()
        .ok_or("missing thread")?
        .id
        .clone();
    let leaf = storage
        .list_nodes(&tid)?
        .last()
        .ok_or("missing leaf")?
        .id
        .clone();
    let forked = storage.fork_thread(&tid, &leaf, &[])?;
    let hits = storage.search_nodes("alpha_keyword", None, 10)?;
    assert_eq!(storage.list_nodes(&forked.id)?.len(), 40);
    assert_ne!(hits.len(), 0);
    Ok(())
}
/// Deterministic multi-hop/tool-turn replay asserting `>= 85%` aggregate prompt-cache prefix read
/// hit rate across 24 consecutive turns under monotonic reversible tool masking.
#[test]
fn prompt_cache_prefix_hit_exceeds_85pct() {
    let system_prompt = "You are a disciplined local engineering assistant.\n".repeat(40);
    let sys_tokens = bench_count_tokens(&system_prompt);

    let mut history: Vec<NodeRecord> = Vec::new();
    let mut masked_ids: Vec<String> = Vec::new();
    let mut prev_wire_tokens: Vec<(String, u64)> = Vec::new();
    let mut total_input_tokens = 0_u64;
    let mut total_cached_tokens = 0_u64;

    for hop in 0..24_usize {
        let u_id = format!("u-{hop:03}");
        let a_id = format!("a-{hop:03}");
        let t_id = format!("t-{hop:03}");
        history.push(NodeRecord {
            id: u_id.clone(),
            thread_id: "t-cache".to_owned(),
            parent_id: history.last().map(|n| n.id.clone()),
            role: NodeRole::User,
            content: format!("Inspect module #{hop} and report findings."),
            provider_meta_json: None,
            created_at_ms: i64::try_from(hop * 3).unwrap_or(0),
        });
        history.push(NodeRecord {
            id: a_id.clone(),
            thread_id: "t-cache".to_owned(),
            parent_id: Some(u_id),
            role: NodeRole::Assistant,
            content: format!("Reading file_{hop}.rs now."),
            provider_meta_json: None,
            created_at_ms: i64::try_from(hop * 3 + 1).unwrap_or(0),
        });
        history.push(NodeRecord {
            id: t_id,
            thread_id: "t-cache".to_owned(),
            parent_id: Some(a_id),
            role: NodeRole::Tool,
            content: format!(
                "[file: src/mod_{hop}.rs]\n{}",
                "pub fn stable_helper(v: u64) -> u64 { v.saturating_add(1) }\n".repeat(28)
            ),
            provider_meta_json: None,
            created_at_ms: i64::try_from(hop * 3 + 2).unwrap_or(0),
        });
        if hop == 16 {
            for old_hop in 0..8_usize {
                masked_ids.push(format!("t-{old_hop:03}"));
            }
        }

        let projected = bench_apply_masked_tools(history.clone(), &masked_ids, true);
        let mut cur_wire: Vec<(String, u64)> = Vec::with_capacity(projected.len() + 1);
        cur_wire.push((system_prompt.clone(), sys_tokens));
        for node in &projected {
            let wire_item = format!("{}:{}", node.role.as_str(), node.content);
            let toks = bench_count_tokens(&wire_item);
            cur_wire.push((wire_item, toks));
        }

        if hop > 0 {
            let turn_total: u64 = cur_wire.iter().map(|(_, t)| *t).sum();
            let mut prefix_cached = 0_u64;
            for (prev_item, cur_item) in prev_wire_tokens.iter().zip(&cur_wire) {
                if prev_item.0 == cur_item.0 {
                    prefix_cached = prefix_cached.saturating_add(cur_item.1);
                } else {
                    break;
                }
            }
            total_input_tokens = total_input_tokens.saturating_add(turn_total);
            total_cached_tokens = total_cached_tokens.saturating_add(prefix_cached);
        }
        prev_wire_tokens = cur_wire;
    }

    assert!(total_input_tokens > 0);
    // Exact integer threshold check: `total_cached_tokens / total_input_tokens >= 85%`.
    assert!(
        total_cached_tokens.saturating_mul(100) >= total_input_tokens.saturating_mul(85),
        "cache hit rate below 85%: cached={total_cached_tokens} total={total_input_tokens}"
    );
}
