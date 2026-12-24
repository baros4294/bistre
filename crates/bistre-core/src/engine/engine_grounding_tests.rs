//! Differential, parse-count, and performance verification for `list_thread_grounding`.

use std::collections::HashMap;
use std::time::Instant;

use bistre_protocol::{NodeRecord, NodeRole, ThreadMode};
use bistre_storage::StorageHandle;
use serde_json::Value;
use tempfile::tempdir;

use super::engine_grounding::{
    NodeGrounding, aggregate_grounding_nodes_with_counter, parse_grounding_node_meta_with_hook,
};

fn aggregate_grounding_nodes(nodes: Vec<NodeRecord>) -> Vec<NodeGrounding> {
    aggregate_grounding_nodes_with_counter(nodes, || {})
}
use crate::context::grounding::{
    GROUNDING_META_VERSION, GroundingSource, MAX_SOURCES_PER_TURN, bind_sources_to_reply_lines,
    extract_markdown_link_sources, extract_sources_from_tool_call, merge_sources,
};
use crate::replay_policy::parse_turn_wire_meta;

type TestResult = Result<(), Box<dyn std::error::Error>>;

/// Exact baseline full-scan + double-parse logic retained strictly in tests for differential checks.
fn baseline_parse_grounding_value(provider_meta_json: Option<&str>) -> Vec<GroundingSource> {
    let Some(raw) = provider_meta_json else {
        return Vec::new();
    };
    let Ok(meta) = serde_json::from_str::<Value>(raw) else {
        return Vec::new();
    };
    let Some(g) = meta.get("grounding") else {
        return Vec::new();
    };
    if g.get("v").and_then(Value::as_u64) != Some(GROUNDING_META_VERSION) {
        return Vec::new();
    }
    let Some(items) = g.get("sources").and_then(Value::as_array) else {
        return Vec::new();
    };
    items
        .iter()
        .filter_map(|item| {
            GroundingSource::parse(
                item.get("url").and_then(Value::as_str).unwrap_or(""),
                item.get("title").and_then(Value::as_str).unwrap_or(""),
                item.get("cited_text").and_then(Value::as_str),
            )
        })
        .take(MAX_SOURCES_PER_TURN)
        .collect()
}

fn baseline_aggregate(nodes: Vec<NodeRecord>) -> Vec<NodeGrounding> {
    let mut out = Vec::new();
    let mut pending_calls: HashMap<String, (String, String)> = HashMap::new();
    let mut pending_tool_sources: Vec<GroundingSource> = Vec::new();
    let mut used_web_tools = false;

    for node in nodes {
        match node.role {
            NodeRole::User | NodeRole::CompactionSummary | NodeRole::System | NodeRole::Unknown => {
                pending_calls.clear();
                pending_tool_sources.clear();
                used_web_tools = false;
            }
            NodeRole::Tool => {
                let meta = parse_turn_wire_meta(node.provider_meta_json.as_deref());
                if let Some(res) = meta.tool_result
                    && matches!(res.name.as_str(), "web_fetch" | "web_search")
                {
                    used_web_tools = true;
                    let args_json = pending_calls
                        .get(&res.call_id)
                        .map_or("{}", |(_, args)| args.as_str());
                    let extracted =
                        extract_sources_from_tool_call(&res.name, args_json, &node.content);
                    merge_sources(&mut pending_tool_sources, extracted);
                }
            }
            NodeRole::Assistant => {
                let meta = parse_turn_wire_meta(node.provider_meta_json.as_deref());
                for call in &meta.tool_calls {
                    pending_calls.insert(
                        call.call_id.clone(),
                        (call.name.clone(), call.arguments_json.clone()),
                    );
                }
                let mut sources =
                    baseline_parse_grounding_value(node.provider_meta_json.as_deref());
                let is_final_step = meta.tool_calls.is_empty() || !node.content.trim().is_empty();
                if is_final_step && !pending_tool_sources.is_empty() {
                    merge_sources(&mut sources, core::mem::take(&mut pending_tool_sources));
                }
                if is_final_step && used_web_tools {
                    merge_sources(&mut sources, extract_markdown_link_sources(&node.content));
                    used_web_tools = false;
                }
                if !sources.is_empty() {
                    bind_sources_to_reply_lines(&mut sources, &node.content);
                    out.push(NodeGrounding {
                        node_id: node.id,
                        sources,
                    });
                }
            }
        }
    }
    out
}

fn seed_branch_and_fetch_turns(
    storage: &StorageHandle,
    tid: &str,
) -> Result<String, Box<dyn std::error::Error>> {
    let u1 = storage.append_node(
        tid.to_owned(),
        None,
        NodeRole::User,
        "plain question".to_owned(),
        None,
    )?;
    let a1 = storage.append_node(
        tid.to_owned(),
        Some(u1.id),
        NodeRole::Assistant,
        "plain answer".to_owned(),
        Some(r#"{"usage":{"input_tokens":5,"output_tokens":8}}"#.to_owned()),
    )?;
    let u2 = storage.append_node(
        tid.to_owned(),
        Some(a1.id),
        NodeRole::User,
        "weather?".to_owned(),
        None,
    )?;
    let a2_main = storage.append_node(
        tid.to_owned(),
        Some(u2.id.clone()),
        NodeRole::Assistant,
        "Forecast from weather.example says sunny.".to_owned(),
        Some(r#"{"grounding":{"v":1,"sources":[{"url":"https://weather.example/today","title":"Weather Today"}]}}"#.to_owned()),
    )?;
    storage.append_node(
        tid.to_owned(),
        Some(u2.id),
        NodeRole::Assistant,
        "Alt branch cites climate.example.".to_owned(),
        Some(r#"{"grounding":{"v":1,"sources":[{"url":"https://climate.example/alt","title":"Climate Alt"}]}}"#.to_owned()),
    )?;
    let u3 = storage.append_node(
        tid.to_owned(),
        Some(a2_main.id),
        NodeRole::User,
        "fetch docs".to_owned(),
        None,
    )?;
    let a3_call = storage.append_node(
        tid.to_owned(),
        Some(u3.id),
        NodeRole::Assistant,
        String::new(),
        Some(r#"{"tool_calls":[{"call_id":"c_fetch","name":"web_fetch","arguments_json":"{\"url\":\"https://docs.example/guide\"}"},{"call_id":"c_read","name":"read_file","arguments_json":"{\"path\":\"README.md\"}"}]}"#.to_owned()),
    )?;
    let t3_fetch = storage.append_node(
        tid.to_owned(),
        Some(a3_call.id),
        NodeRole::Tool,
        "Title: Guide Docs\nDetailed guide body line for citation.".to_owned(),
        Some(r#"{"tool_result":{"call_id":"c_fetch","name":"web_fetch"}}"#.to_owned()),
    )?;
    let t3_read = storage.append_node(
        tid.to_owned(),
        Some(t3_fetch.id),
        NodeRole::Tool,
        "local file contents".to_owned(),
        Some(r#"{"tool_result":{"call_id":"c_read","name":"read_file"}}"#.to_owned()),
    )?;
    let a3_final = storage.append_node(
        tid.to_owned(),
        Some(t3_read.id),
        NodeRole::Assistant,
        "See [Extra Link](https://extra.example/page) and Guide Docs.".to_owned(),
        None,
    )?;
    Ok(a3_final.id)
}

fn seed_compaction_and_search_turns(
    storage: &StorageHandle,
    tid: &str,
    parent_id: String,
) -> TestResult {
    let u4 = storage.append_node(
        tid.to_owned(),
        Some(parent_id),
        NodeRole::User,
        "search".to_owned(),
        None,
    )?;
    let a4_call = storage.append_node(
        tid.to_owned(),
        Some(u4.id),
        NodeRole::Assistant,
        String::new(),
        Some(r#"{"tool_calls":[{"call_id":"c_search","name":"web_search","arguments_json":"{\"query\":\"rust\"}"}]}"#.to_owned()),
    )?;
    let t4_search = storage.append_node(
        tid.to_owned(),
        Some(a4_call.id),
        NodeRole::Tool,
        "1. Rust Lang: https://rust-lang.example/book".to_owned(),
        Some(r#"{"tool_result":{"call_id":"c_search","name":"web_search"}}"#.to_owned()),
    )?;
    let comp = storage.append_node(
        tid.to_owned(),
        Some(t4_search.id),
        NodeRole::CompactionSummary,
        "compacted".to_owned(),
        None,
    )?;
    let a5_after_comp = storage.append_node(
        tid.to_owned(),
        Some(comp.id),
        NodeRole::Assistant,
        "Post-compaction ungrounded reply with [Ignored](https://ignored.example/x).".to_owned(),
        None,
    )?;
    let sys = storage.append_node(
        tid.to_owned(),
        Some(a5_after_comp.id),
        NodeRole::System,
        "sys".to_owned(),
        None,
    )?;
    let a6_call = storage.append_node(
        tid.to_owned(),
        Some(sys.id),
        NodeRole::Assistant,
        String::new(),
        Some(r#"{"tool_calls":[{"call_id":"c_s2","name":"web_search","arguments_json":"{\"query\":\"sqlite\"}"}]}"#.to_owned()),
    )?;
    let t6_search = storage.append_node(
        tid.to_owned(),
        Some(a6_call.id),
        NodeRole::Tool,
        "1. SQLite Docs: https://sqlite.example/index".to_owned(),
        Some(r#"{"tool_result":{"call_id":"c_s2","name":"web_search"}}"#.to_owned()),
    )?;
    let a6_final = storage.append_node(
        tid.to_owned(),
        Some(t6_search.id),
        NodeRole::Assistant,
        "SQLite Docs explain indexing.".to_owned(),
        Some(r#"{"grounding":{"v":2,"sources":[{"url":"https://bad-version.example/","title":"Bad"}]}}"#.to_owned()),
    )?;
    storage.append_node(
        tid.to_owned(),
        Some(a6_final.id),
        NodeRole::User,
        "thanks".to_owned(),
        None,
    )?;
    Ok(())
}

fn seed_multi_branch_grounding_thread(
    storage: &StorageHandle,
) -> Result<String, Box<dyn std::error::Error>> {
    let thread = storage.create_thread(None, "Multi-Branch", ThreadMode::Act, None, None)?;
    let after_fetch = seed_branch_and_fetch_turns(storage, &thread.id)?;
    seed_compaction_and_search_turns(storage, &thread.id, after_fetch)?;
    Ok(thread.id)
}

#[test]
fn differential_grounding_matches_baseline_across_branches_tools_and_boundaries() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("diff.sqlite"))?;
    let tid = seed_multi_branch_grounding_thread(&storage)?;

    let baseline = baseline_aggregate(storage.list_nodes(&tid)?);
    let candidate_nodes = storage.list_grounding_candidate_nodes(&tid)?;
    let optimized = aggregate_grounding_nodes(candidate_nodes);

    assert_eq!(optimized, baseline);
    assert_eq!(optimized.len(), 4);
    Ok(())
}

#[test]
fn grounding_skips_ungrounded_rows_and_parses_grounded_rows_once() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("parse_count.sqlite"))?;
    let thread = storage.create_thread(None, "Parse Count", ThreadMode::Act, None, None)?;
    let plain_meta = r#"{"origin":{"dialect":"openai_compatible","provider_id":"p","model_id":"test-chat-model","system_hash":"s","tools_hash":"t"},"usage":{"input_tokens":12,"output_tokens":24}}"#;
    let grounded_meta = r#"{"origin":{"dialect":"openai_compatible","provider_id":"p","model_id":"test-chat-model","system_hash":"s","tools_hash":"t"},"grounding":{"v":1,"sources":[{"url":"https://cited.example/a","title":"Cited A"}]}}"#;

    let mut parent = None;
    for i in 0..202 {
        let u = storage.append_node(
            thread.id.clone(),
            parent,
            NodeRole::User,
            format!("prompt {i}"),
            None,
        )?;
        let is_grounded = i == 50 || i == 175;
        let a = storage.append_node(
            thread.id.clone(),
            Some(u.id),
            NodeRole::Assistant,
            format!("reply {i} referencing cited.example"),
            Some(
                if is_grounded {
                    grounded_meta
                } else {
                    plain_meta
                }
                .to_owned(),
            ),
        )?;
        parent = Some(a.id);
    }

    let candidates = storage.list_grounding_candidate_nodes(&thread.id)?;
    assert_eq!(candidates.len(), 2);
    let mut parse_count = 0_usize;
    let out = aggregate_grounding_nodes_with_counter(candidates, || {
        parse_count += 1;
    });
    assert_eq!(parse_count, 2);
    assert_eq!(out.len(), 2);
    Ok(())
}

#[test]
fn ungrounded_thread_returns_empty_without_parsing() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("ungrounded.sqlite"))?;
    let thread = storage.create_thread(None, "Plain Chat", ThreadMode::Act, None, None)?;
    let body = "B".repeat(4096);
    let mut parent = None;
    for i in 0..40 {
        let u = storage.append_node(
            thread.id.clone(),
            parent,
            NodeRole::User,
            body.clone(),
            None,
        )?;
        let a = storage.append_node(
            thread.id.clone(),
            Some(u.id),
            NodeRole::Assistant,
            body.clone(),
            Some(format!(r#"{{"usage":{{"input_tokens":{i}}}}}"#)),
        )?;
        parent = Some(a.id);
    }
    let candidates = storage.list_grounding_candidate_nodes(&thread.id)?;
    assert_eq!(candidates, Vec::new());
    let mut parse_count = 0_usize;
    let out = aggregate_grounding_nodes_with_counter(candidates, || {
        parse_count += 1;
    });
    assert_eq!(out, Vec::new());
    assert_eq!(parse_count, 0);
    Ok(())
}

#[test]
fn streaming_parser_skips_unrelated_json_and_handles_lenient_grounding_shapes() {
    let mut parses = 0_usize;
    let skipped = parse_grounding_node_meta_with_hook(
        Some(r#"{"usage":{"input_tokens":10},"thinking_text":"hi"}"#),
        || parses += 1,
    );
    assert_eq!(parses, 0);
    assert_eq!(skipped.grounding, Vec::new());
    assert_eq!(skipped.tool_calls, Vec::new());
    assert!(skipped.tool_result.is_none());

    // Sources before version, malformed title type, and non-object entry are tolerated.
    let lenient_raw = r#"{"grounding":{"sources":[42,{"url":"https://ok.example/p","title":99,"cited_text":"quote"}],"v":1},"tool_calls":[{"call_id":"c1","name":"web_fetch","arguments_json":"{}"}]}"#;
    let meta = parse_grounding_node_meta_with_hook(Some(lenient_raw), || parses += 1);
    assert_eq!(parses, 1);
    assert_eq!(meta.tool_calls.len(), 1);
    assert_eq!(meta.grounding.len(), 1);
    assert_eq!(
        meta.grounding.first().map(GroundingSource::url),
        Some("https://ok.example/p")
    );
    assert_eq!(
        meta.grounding.first().and_then(GroundingSource::cited_text),
        Some("quote")
    );
}

#[test]
fn seeded_500_node_grounding_beats_full_scan_latency() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("bench500.sqlite"))?;
    let thread = storage.create_thread(None, "Bench 500", ThreadMode::Act, None, None)?;
    let body = "M".repeat(4096);
    let plain_meta = r#"{"origin":{"dialect":"openai_compatible","provider_id":"p","model_id":"test-chat-model","system_hash":"s","tools_hash":"t"},"usage":{"input_tokens":100,"output_tokens":200}}"#;
    let grounded_meta = r#"{"origin":{"dialect":"openai_compatible","provider_id":"p","model_id":"test-chat-model","system_hash":"s","tools_hash":"t"},"grounding":{"v":1,"sources":[{"url":"https://bench.example/src","title":"Bench Source"}]}}"#;

    let mut parent = None;
    for i in 0..250 {
        let u = storage.append_node(
            thread.id.clone(),
            parent,
            NodeRole::User,
            body.clone(),
            None,
        )?;
        let is_grounded = matches!(i, 24 | 74 | 124 | 174 | 224);
        let a = storage.append_node(
            thread.id.clone(),
            Some(u.id),
            NodeRole::Assistant,
            body.clone(),
            Some(
                if is_grounded {
                    grounded_meta
                } else {
                    plain_meta
                }
                .to_owned(),
            ),
        )?;
        parent = Some(a.id);
    }

    let baseline_out = baseline_aggregate(storage.list_nodes(&thread.id)?);
    let optimized_out =
        aggregate_grounding_nodes(storage.list_grounding_candidate_nodes(&thread.id)?);
    assert_eq!(optimized_out, baseline_out);
    assert_eq!(optimized_out.len(), 5);

    let iters = 25_u32;
    let t0 = Instant::now();
    for _ in 0..iters {
        let res = baseline_aggregate(storage.list_nodes(&thread.id)?);
        assert_eq!(res.len(), 5);
    }
    let baseline_dur = t0.elapsed();

    let t1 = Instant::now();
    for _ in 0..iters {
        let res = aggregate_grounding_nodes(storage.list_grounding_candidate_nodes(&thread.id)?);
        assert_eq!(res.len(), 5);
    }
    let optimized_dur = t1.elapsed();

    let mut out = std::io::stdout().lock();
    if std::io::Write::write_fmt(
        &mut out,
        format_args!(
            "[GROUNDING_BENCH] 500 nodes (4 KiB body, 5 grounded, {iters} iters): baseline={:?} ({:.2} us/iter) optimized={:?} ({:.2} us/iter)\n",
            baseline_dur,
            baseline_dur.as_secs_f64() * 1e6 / f64::from(iters),
            optimized_dur,
            optimized_dur.as_secs_f64() * 1e6 / f64::from(iters),
        ),
    )
    .is_err()
    {
        tracing::debug!("engine_grounding_tests stdout closed");
    }
    assert!(
        optimized_dur < baseline_dur,
        "expected optimized ({optimized_dur:?}) < baseline ({baseline_dur:?})"
    );
    Ok(())
}
