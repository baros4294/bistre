use super::*;
use bistre_protocol::{ThreadMode, ToolRiskTier};

type TestResult = Result<(), Box<dyn std::error::Error>>;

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

    let other = storage.create_thread(None, "other", ThreadMode::Act, None, None)?;
    let foreign = storage.append_node(other.id, None, NodeRole::User, "secret".to_owned(), None)?;
    assert!(dispatch(&storage, &thread.id, OPEN, &json!({ "id": foreign.id })).is_err());
    assert!(dispatch(&storage, &thread.id, SEARCH, &json!({ "query": " " })).is_err());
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

#[test]
fn history_recall_offers_unfolds_folded_masked() -> TestResult {
    use bistre_protocol::{DagNode, NodeId, NodePayload};

    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("recall_fold.db"))?;
    let thread = storage.create_thread(None, "RecallFold", ThreadMode::Act, None, None)?;
    let pin = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "pin-0".to_owned(),
        None,
    )?;
    let hidden = storage.append_node(
        thread.id.clone(),
        Some(pin.id.clone()),
        NodeRole::Assistant,
        "needle-cobalt-42 hidden inside fold".to_owned(),
        None,
    )?;
    let pin_id = NodeId::parse(&pin.id)?;
    let hidden_id = NodeId::parse(&hidden.id)?;
    let fold = DagNode::new(
        thread.id.clone(),
        vec![pin_id, hidden_id],
        NodePayload::BranchFold {
            summary: "[Folded 1 nodes]".to_owned(),
            folded_branch_head: hidden_id,
            folded_count: 1,
        },
        100,
    )?;
    let fold_head = storage.persist_branch_fold(&fold, &[], &[], Some("folded"))?;
    let tool = storage.append_node(
        thread.id.clone(),
        Some(fold_head.to_hex().as_str().to_owned()),
        NodeRole::Tool,
        "verbose tool output".to_owned(),
        Some(
            json!({ "tool_result": { "call_id": "c1", "name": "read", "is_error": false } })
                .to_string(),
        ),
    )?;
    let tail = storage.append_node(
        thread.id.clone(),
        Some(tool.id.clone()),
        NodeRole::User,
        "continue".to_owned(),
        None,
    )?;
    storage.set_kv_meta(
        format!("thread_masked_tools:{}", thread.id),
        json!([tool.id]).to_string(),
    )?;

    let projected_on = crate::turn_context::project_turn_history_with_options(
        &storage,
        &thread.id,
        &tail.id,
        crate::compaction::TurnHistoryOptions {
            keep_assistant_tail: false,
            history_open_available: None,
            history_open_permitted: Some(true),
        },
    )?;
    let masked_on = projected_on
        .iter()
        .find(|n| n.id == tool.id)
        .ok_or("missing masked tool")?;
    assert!(masked_on.content.contains("history_open"));

    let projected_off = crate::turn_context::project_turn_history_with_options(
        &storage,
        &thread.id,
        &tail.id,
        crate::compaction::TurnHistoryOptions {
            keep_assistant_tail: false,
            history_open_available: None,
            history_open_permitted: Some(false),
        },
    )?;
    let masked_off = projected_off
        .iter()
        .find(|n| n.id == tool.id)
        .ok_or("missing masked tool off")?;
    assert!(!masked_off.content.contains("history_open"));

    let mut cat_fold = crate::agent_tools::resolve_active_tool_catalog(
        &storage,
        Some(&thread.id),
        ThreadMode::Act,
    )?;
    offer(&mut cat_fold, &projected_on);
    assert!(
        cat_fold
            .canonical_schemas
            .iter()
            .any(|s| s.get("name").and_then(Value::as_str) == Some(SEARCH))
    );
    assert!(
        cat_fold
            .canonical_schemas
            .iter()
            .any(|s| s.get("name").and_then(Value::as_str) == Some(OPEN))
    );

    let mut cat_mask = crate::agent_tools::resolve_active_tool_catalog(
        &storage,
        Some(&thread.id),
        ThreadMode::Act,
    )?;
    offer(&mut cat_mask, std::slice::from_ref(masked_off));
    assert!(
        cat_mask
            .canonical_schemas
            .iter()
            .any(|s| s.get("name").and_then(Value::as_str) == Some(OPEN))
    );

    let found = dispatch(&storage, &thread.id, SEARCH, &json!({ "query": "cobalt" }))?;
    assert!(found.output_text.contains(&hidden.id));
    let opened = dispatch(&storage, &thread.id, OPEN, &json!({ "id": hidden.id }))?;
    assert_eq!(opened.output_text, "needle-cobalt-42 hidden inside fold");
    Ok(())
}
