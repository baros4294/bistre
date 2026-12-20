//! Zero-dependency deterministic hotspots for Linux `valgrind --tool=callgrind` instruction-count
//! gates (`<= 3%` Ir delta), plus the deterministic multi-hop prompt-cache prefix hit-rate test.
//!
//! Linux CI usage:
//! `cargo test --release -p bistre-core --test callgrind_harness --no-run`
//! `valgrind --tool=callgrind <test-bin> --exact callgrind_sse_framing --nocapture`

use std::hint::black_box;

use bistre_core::{
    SseFramer, TurnToolCompactionPolicy, bench_count_tokens, compact_tool_outputs_for_turn,
    compact_tool_outputs_with_policy, extract_markdown_link_sources, project_effective_history,
};
use bistre_protocol::{NodeRecord, NodeRole, ThreadMode, project_node_meta_single_pass};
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
    let effective = project_effective_history(black_box(&branch), None);
    let compacted = compact_tool_outputs_with_policy(black_box(&effective), 256, 100, true, false);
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
fn callgrind_fork_and_fts5() -> TestResult {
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
/// hit rate across 24 consecutive turns under threshold-gated, 16-step quantized tool compaction.
#[test]
fn prompt_cache_prefix_read_hit_rate_exceeds_85_percent_across_multi_hop_turns() {
    let system_prompt = "You are a disciplined local engineering assistant.\n".repeat(40);
    let sys_tokens = bench_count_tokens(&system_prompt);
    let policy = TurnToolCompactionPolicy {
        max_tool_chars: 320,
        ctx_window: Some(128_000),
        base_tokens: sys_tokens,
        cache_ratio_permille: 100,
        is_continuing: false,
        history_open_available: true,
    };

    let mut history: Vec<NodeRecord> = Vec::new();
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

        let projected = compact_tool_outputs_for_turn(&history, &policy);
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
