//! Zero-dependency deterministic hotspots for Linux `valgrind --tool=callgrind` instruction-count
//! gates (`<= 3%` Ir delta).
//!
//! Linux CI usage:
//! `cargo test --release -p bistre-core --test callgrind_harness --no-run`
//! `valgrind --tool=callgrind <test-bin> --exact callgrind_sse_framing --nocapture`

use std::hint::black_box;

use bistre_core::{SseFramer, bench_count_tokens, extract_markdown_link_sources};
use bistre_protocol::{NodeRole, ThreadMode, project_node_meta_single_pass};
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
