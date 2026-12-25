use serde_json::json;

use super::*;

#[test]
fn delegate_schema_bounds_handoff_fields() -> BistreResult<()> {
    assert!(parse_tasks(&json!({ "tasks": [] })).is_err());
    assert!(parse_tasks(&json!({ "tasks": ["a", "b", "c", "d"] })).is_err());
    assert!(parse_tasks(&json!({ "tasks": ["  "] })).is_err());
    let tasks = parse_tasks(&json!({ "tasks": [" find the parser ", "list docs"] }))?;
    assert_eq!(tasks, ["find the parser", "list docs"]);

    let def = schema();
    let props = def.pointer("/parameters/properties");
    assert!(props.and_then(|p| p.get("solved_locked")).is_some());
    assert!(props.and_then(|p| p.get("dismissed")).is_some());
    assert_eq!(def.pointer("/parameters/required"), Some(&json!(["tasks"])));
    Ok(())
}
