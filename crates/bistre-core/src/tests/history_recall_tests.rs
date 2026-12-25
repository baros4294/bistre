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
