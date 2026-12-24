use super::*;
use bistre_protocol::{ThreadMode, ToolRiskTier, TrustPreset};

type TestResult = Result<(), Box<dyn std::error::Error>>;

/// A chat of `turns` question/answer pairs compacted down to its last four messages.
fn compacted_chat(
    storage: &StorageHandle,
    turns: usize,
) -> Result<(String, Vec<NodeRecord>), Box<dyn std::error::Error>> {
    let thread = storage.create_thread(None, "t", ThreadMode::Act, None, None)?;
    let mut parent = None;
    for i in 0..turns {
        let q = storage.append_node(
            thread.id.clone(),
            parent,
            NodeRole::User,
            format!("Question {i} about the Parser{i}"),
            None,
        )?;
        let a = storage.append_node(
            thread.id.clone(),
            Some(q.id),
            NodeRole::Assistant,
            format!("Answer {i}: keep parser{i} strict"),
            None,
        )?;
        parent = Some(a.id);
    }
    let branch = storage.list_nodes(&thread.id)?;
    crate::compaction::CompactionService::compact(
        storage,
        crate::compaction::CompactionRequest {
            thread_id: &thread.id,
            leaf_id: branch.last().map(|n| n.id.as_str()),
            budget: crate::compaction::CompactionBudget::RecentTurns(4),
            custom_summary_text: None,
            extra_ledgers: None,
            events_tx: None,
        },
    )?;
    Ok((thread.id, branch))
}

fn run(storage: &StorageHandle, thread: &str, tool: &str, args: &Value) -> BistreResult<Value> {
    let out = dispatch(storage, thread, tool, args)?;
    assert!(out.ok);
    assert_eq!(out.risk_tier, ToolRiskTier::Tier0ReadOnly);
    Ok(serde_json::from_str(&out.output_text).unwrap_or(Value::String(out.output_text)))
}

#[test]
fn a_condensed_message_is_found_and_opened_in_full() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("r.db"))?;
    let (thread, branch) = compacted_chat(&storage, 4)?;

    // Every word must appear, in any case; only condensed messages are searched.
    let found = run(
        &storage,
        &thread,
        SEARCH,
        &json!({ "query": "PARSER1 strict" }),
    )?;
    assert_eq!(
        found.get("matches").and_then(Value::as_array).map(Vec::len),
        Some(1)
    );
    let third = branch.get(3).ok_or("missing branch[3]")?;
    assert_eq!(found.pointer("/matches/0/id"), Some(&json!(third.id)));
    assert_eq!(found.pointer("/matches/0/role"), Some(&json!("assistant")));
    assert_eq!(found.get("more"), Some(&json!(false)));
    let kept = run(&storage, &thread, SEARCH, &json!({ "query": "parser3" }))?;
    assert_eq!(
        kept.get("matches"),
        Some(&json!([])),
        "a message still in the prompt is not repeated"
    );

    let opened = run(&storage, &thread, OPEN, &json!({ "id": third.id }))?;
    assert_eq!(opened, json!(third.content));
    Ok(())
}

#[test]
fn a_long_message_opens_in_parts() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("r.db"))?;
    let thread = storage.create_thread(None, "t", ThreadMode::Act, None, None)?;
    let long = "é".repeat(MAX_OPEN_CHARS + 10);
    let node = storage.append_node(thread.id.clone(), None, NodeRole::Tool, long, None)?;
    let first = dispatch(&storage, &thread.id, OPEN, &json!({ "id": node.id }))?.output_text;
    assert!(first.starts_with(&"é".repeat(MAX_OPEN_CHARS)));
    assert!(first.contains(&format!("\"offset\": {MAX_OPEN_CHARS}")));
    let rest = json!({ "id": node.id, "offset": MAX_OPEN_CHARS });
    let second = dispatch(&storage, &thread.id, OPEN, &rest)?.output_text;
    assert_eq!(second, "é".repeat(10));
    let past = json!({ "id": node.id, "offset": MAX_OPEN_CHARS + 11 });
    assert!(dispatch(&storage, &thread.id, OPEN, &past).is_err());
    Ok(())
}

#[test]
fn matches_are_capped_and_another_chat_stays_closed() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("r.db"))?;
    let (thread, _) = compacted_chat(&storage, MAX_MATCHES + 4)?;
    let found = run(&storage, &thread, SEARCH, &json!({ "query": "question" }))?;
    assert_eq!(
        found.get("matches").and_then(Value::as_array).map(Vec::len),
        Some(MAX_MATCHES)
    );
    assert_eq!(found.get("more"), Some(&json!(true)));

    let (other, other_branch) = compacted_chat(&storage, 4)?;
    assert_ne!(other, thread);
    let foreign = json!({ "id": other_branch.first().ok_or("missing other_branch[0]")?.id });
    assert!(dispatch(&storage, &thread, OPEN, &foreign).is_err());
    assert!(dispatch(&storage, &thread, SEARCH, &json!({ "query": " " })).is_err());
    Ok(())
}

#[test]
fn the_context_start_pin_hides_what_is_before_it() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("r.db"))?;
    let (thread, branch) = compacted_chat(&storage, 4)?;
    let pin_id = branch.get(2).ok_or("missing branch[2]")?.id.clone();
    let first_id = &branch.first().ok_or("missing branch[0]")?.id;
    storage.set_kv_meta(format!("thread_context_start:{thread}"), pin_id)?;
    let found = run(&storage, &thread, SEARCH, &json!({ "query": "parser0" }))?;
    assert_eq!(found.get("matches"), Some(&json!([])));
    assert!(dispatch(&storage, &thread, OPEN, &json!({ "id": first_id })).is_err());
    Ok(())
}

#[test]
fn the_tools_are_offered_only_once_something_is_condensed() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("r.db"))?;
    let (thread, _) = compacted_chat(&storage, 4)?;
    let nodes = storage.list_nodes(&thread)?;
    let projected = crate::compaction::project_effective_history(&nodes, None);
    let names = |cat: &ActiveToolCatalog| -> Vec<String> {
        cat.canonical_schemas
            .iter()
            .filter_map(|s| s.get("name").and_then(Value::as_str).map(str::to_owned))
            .collect()
    };
    let on = || ActiveToolCatalog {
        trust_preset: TrustPreset::GuidedCraft,
        canonical_schemas: vec![json!({ "name": "a" }), json!({ "name": "z" })],
        ..ActiveToolCatalog::default()
    };

    let mut plain = on();
    offer(&mut plain, nodes.get(..2).unwrap_or_default());
    assert_eq!(names(&plain), ["a", "z"]);
    let mut offered = on();
    offer(&mut offered, &projected);
    assert_eq!(names(&offered), ["a", "z", OPEN, SEARCH]);
    let mut off = ActiveToolCatalog::default();
    offer(&mut off, &projected);
    assert!(off.canonical_schemas.is_empty(), "tools off means none");
    let mut denied = on();
    denied
        .permissions
        .insert(SEARCH.to_owned(), ToolPermission::Off);
    offer(&mut denied, &projected);
    assert_eq!(names(&denied), ["a", "z", OPEN]);
    assert_eq!(
        crate::tools::classify_tool_risk(SEARCH, &json!({})),
        ToolRiskTier::Tier0ReadOnly
    );
    assert_eq!(
        crate::durability::classify_tool_replay_safety(OPEN),
        crate::durability::ToolReplaySafety::ReplaySafe
    );
    Ok(())
}
