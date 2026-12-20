use super::*;
use serde_json::{Value, json};

#[path = "goal_turn_tests.rs"]
mod goal_tests;

type TestResult = Result<(), Box<dyn std::error::Error>>;

/// A daily or per-chat limit, or one that cannot be read, holds back the provider's
/// tools.
#[test]
fn any_spending_limit_counts_and_an_unreadable_one_counts_too() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("cap.sqlite"))?;
    assert!(
        spending_capped(&storage, "t1"),
        "the default daily limit counts"
    );
    let mut settings = storage.load_settings()?;
    settings.wallet_daily_ceiling_micros = None;
    storage.save_settings(settings)?;
    assert!(!spending_capped(&storage, "t1"));
    storage.set_kv_meta("thread_spend_limit:t1".to_owned(), "500000".to_owned())?;
    assert!(spending_capped(&storage, "t1"));
    assert!(!spending_capped(&storage, "t2"));
    storage.set_kv_meta("thread_spend_limit:t2".to_owned(), "lots".to_owned())?;
    assert!(
        spending_capped(&storage, "t2"),
        "a malformed limit fails closed"
    );
    settings = storage.load_settings()?;
    settings.wallet_daily_ceiling_micros = Some(MoneyMicros::from_micros(1_000_000));
    storage.save_settings(settings)?;
    assert!(spending_capped(&storage, "t3"));
    Ok(())
}

fn seed_twenty_tool_calls(
    storage: &StorageHandle,
) -> Result<(String, String), Box<dyn std::error::Error>> {
    let thread = storage.create_thread(None, "Tools", ThreadMode::Act, None, None)?;
    let mut parent = Some(
        storage
            .append_node(
                thread.id.clone(),
                None,
                NodeRole::User,
                "Run 20 reads".to_owned(),
                None,
            )?
            .id,
    );
    let payload = "line status ok: src/app.rs -> verified ".repeat(45);
    for i in 0..20 {
        let call_id = format!("call-{i}");
        let a_meta = json!({
            "tool_calls": [{
                "call_id": call_id,
                "name": "read",
                "arguments_json": format!("{{\"path\":\"src/file_{i}.rs\"}}")
            }]
        })
        .to_string();
        let a = storage.append_node(
            thread.id.clone(),
            parent,
            NodeRole::Assistant,
            String::new(),
            Some(a_meta),
        )?;
        let t_meta = json!({
            "tool_result": { "call_id": call_id, "name": "read", "is_error": false }
        })
        .to_string();
        let t = storage.append_node(
            thread.id.clone(),
            Some(a.id),
            NodeRole::Tool,
            format!("step {i}: {payload}"),
            Some(t_meta),
        )?;
        parent = Some(t.id);
    }
    let leaf = storage
        .append_node(
            thread.id.clone(),
            parent,
            NodeRole::User,
            "Summarize".to_owned(),
            None,
        )?
        .id;
    Ok((thread.id, leaf))
}

#[test]
fn tool_history_uncompacted_below_context_threshold() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("tool_hist.sqlite"))?;
    let (thread_id, leaf) = seed_twenty_tool_calls(&storage)?;

    let under_half = project_turn_history_with_options(
        &storage,
        &thread_id,
        &leaf,
        TurnHistoryOptions {
            ctx_window: Some(200_000),
            is_continuing: false,
            history_open_available: Some(false),
            ..TurnHistoryOptions::default()
        },
    )?;
    let tools_under: Vec<&NodeRecord> = under_half
        .iter()
        .filter(|n| n.role == NodeRole::Tool)
        .collect();
    assert_eq!(tools_under.len(), 20);
    assert!(
        tools_under
            .iter()
            .all(|n| !n.content.contains("[tool output compacted"))
    );
    assert!(
        tools_under
            .iter()
            .all(|n| !n.content.contains("history_open"))
    );

    let mid_continue = project_turn_history_with_options(
        &storage,
        &thread_id,
        &leaf,
        TurnHistoryOptions {
            ctx_window: Some(8_000),
            is_continuing: true,
            cache_ratio_permille: 500,
            history_open_available: Some(false),
            ..TurnHistoryOptions::default()
        },
    )?;
    assert!(
        mid_continue
            .iter()
            .filter(|n| n.role == NodeRole::Tool)
            .all(|n| !n.content.contains("[tool output compacted"))
    );

    let above_60 = project_turn_history_with_options(
        &storage,
        &thread_id,
        &leaf,
        TurnHistoryOptions {
            ctx_window: Some(8_000),
            is_continuing: false,
            cache_ratio_permille: 500,
            history_open_available: Some(false),
            ..TurnHistoryOptions::default()
        },
    )?;
    let compacted_tools: Vec<&NodeRecord> = above_60
        .iter()
        .filter(|n| n.role == NodeRole::Tool && n.content.contains("[tool output compacted"))
        .collect();
    assert_ne!(compacted_tools.len(), 0);
    assert!(
        compacted_tools
            .iter()
            .all(|n| !n.content.contains("history_open"))
    );
    Ok(())
}

#[test]
fn context_prune_mask_in_turn_projection_preserves_tool_call_id() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("mask_proj.sqlite"))?;
    let thread = storage.create_thread(None, "Mask", ThreadMode::Act, None, None)?;
    let u1 = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "Read log".to_owned(),
        None,
    )?;
    let a1 = storage.append_node(
        thread.id.clone(),
        Some(u1.id),
        NodeRole::Assistant,
        String::new(),
        Some(json!({ "tool_calls": [{ "call_id": "call-mask-1", "name": "read", "arguments_json": "{}" }] }).to_string()),
    )?;
    let t1 = storage.append_node(
        thread.id.clone(),
        Some(a1.id),
        NodeRole::Tool,
        "huge payload ".repeat(300),
        Some(json!({ "tool_result": { "call_id": "call-mask-1", "name": "read", "is_error": false } }).to_string()),
    )?;
    let u2 = storage.append_node(
        thread.id.clone(),
        Some(t1.id.clone()),
        NodeRole::User,
        "Next".to_owned(),
        None,
    )?;
    assert!(!history_has_client_filter(&storage, &thread.id));

    let out = crate::context_prune::dispatch(
        &storage,
        &thread.id,
        &json!({ "action": "mask", "node_ids": [t1.id] }),
    )?;
    assert!(out.ok);
    assert!(history_has_client_filter(&storage, &thread.id));

    let projected = project_turn_history(&storage, &thread.id, &u2.id, false)?;
    let masked = projected
        .iter()
        .find(|n| n.id == t1.id)
        .ok_or("masked tool")?;
    assert!(masked.content.contains("[tool output masked"));
    assert!(!masked.content.contains("history_open"));
    let meta = crate::replay_policy::parse_turn_wire_meta(masked.provider_meta_json.as_deref());
    assert_eq!(
        meta.tool_result.map(|r| r.call_id),
        Some("call-mask-1".to_owned())
    );
    Ok(())
}

fn seed_branching_export_thread(
    storage: &StorageHandle,
) -> Result<(String, String, String), Box<dyn std::error::Error>> {
    let thread = storage.create_thread(None, "Branches", ThreadMode::Act, None, None)?;
    let root = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "Q".to_owned(),
        None,
    )?;
    let meta = json!({
        "thinking_text": "kept_thought",
        "continuation_segments": [
            { "segment_index": 0, "text_len": 12, "signature": "drop_seg_sig", "response_id": "drop_resp" },
            { "segment_index": 1, "thinking_text": "part2", "server_state": { "response_id": "drop_ss" } }
        ]
    })
    .to_string();
    let b1 = storage.append_node(
        thread.id.clone(),
        Some(root.id.clone()),
        NodeRole::Assistant,
        "A1".to_owned(),
        Some(meta),
    )?;
    let b2 = storage.append_node(
        thread.id.clone(),
        Some(root.id),
        NodeRole::Assistant,
        "A2".to_owned(),
        None,
    )?;
    let leaf = storage.append_node(
        thread.id.clone(),
        Some(b2.id),
        NodeRole::User,
        "Follow".to_owned(),
        None,
    )?;
    Ok((thread.id, b1.id, leaf.id))
}

#[test]
fn export_thread_round_trips_multi_branch_dag_with_continuation_segments() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("dag_io.sqlite"))?;
    let (thread_id, b1_id, leaf_id) = seed_branching_export_thread(&storage)?;
    let single_json = storage.export_thread(&thread_id, "json")?;
    assert!(!single_json.contains("drop_seg_sig") && !single_json.contains("drop_resp"));
    assert!(!single_json.contains("drop_ss") && single_json.contains("continuation_segments"));
    let mut parsed: Value = serde_json::from_str(&single_json)?;
    if let Some(arr) = parsed
        .pointer_mut("/threads/0/nodes")
        .and_then(Value::as_array_mut)
    {
        arr.reverse();
    }
    assert_eq!(
        crate::storage_files::import_threads_json(&storage, &parsed.to_string())?,
        1
    );
    let imported = storage
        .list_threads(None)?
        .into_iter()
        .find(|t| t.id != thread_id)
        .ok_or("missing")?;
    let nodes = storage.list_nodes(&imported.id)?;
    assert_eq!(nodes.len(), 4);
    let head = imported
        .active_head_node_id
        .as_deref()
        .ok_or("missing head")?;
    let branch = storage.list_branch(&imported.id, head)?;
    let contents: Vec<&str> = branch.iter().map(|n| n.content.as_str()).collect();
    assert_eq!(contents, ["Q", "A2", "Follow"]);
    let a1 = nodes
        .iter()
        .find(|n| n.content == "A1")
        .ok_or("missing A1")?;
    assert!(
        a1.provider_meta_json
            .as_deref()
            .unwrap_or("")
            .contains("part2")
    );
    assert_ne!(b1_id, leaf_id);
    let cyclic = json!({
        "title": "Cycle", "mode": "act", "nodes": [
            { "id": "a", "parent_id": "b", "role": "user", "content": "1" },
            { "id": "b", "parent_id": "a", "role": "assistant", "content": "2" }
        ]
    });
    assert!(crate::storage_files::import_threads_json(&storage, &cyclic.to_string()).is_err());
    Ok(())
}
