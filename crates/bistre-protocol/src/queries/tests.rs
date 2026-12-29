use serde_json::{Value, json};

use super::*;

#[test]
fn single_pass_node_projection_extracts_flags_attachments_and_strips_opaque_keys() {
    let raw = json!({
        "model_id": "test-chat-model",
        "input_tokens": 12,
        "thinking_text": "because",
        "interrupted": true,
        "truncated": false,
        "reasoning_blocks": [{ "kind": "anthropic_thinking", "thinking": "x", "signature": "s".repeat(2048) }],
        "server_state": { "response_id": "resp_1" },
        "grounding": { "v": 1, "sources": [] },
        "origin": { "dialect": "anthropic" },
        "attachments": [{
            "id": "att-1",
            "name": "note.txt",
            "mime_type": "text/plain",
            "size_bytes": 42,
            "blake3_hex": "abc",
            "blob_rel_path": "attachments/abc.txt"
        }]
    })
    .to_string();

    let projected = project_node_meta_single_pass(Some(&raw));
    assert!(projected.interrupted);
    assert!(!projected.truncated);
    assert_eq!(projected.attachments.len(), 1);
    assert_eq!(
        projected.attachments.first().map(|a| a.name.as_str()),
        Some("note.txt")
    );
    let slim = projected.slim_meta_json.unwrap_or_default();
    let val: Value = serde_json::from_str(&slim).unwrap_or(Value::Null);
    assert_eq!(val.get("model_id"), Some(&json!("test-chat-model")));
    assert_eq!(val.get("input_tokens"), Some(&json!(12)));
    assert_eq!(val.get("thinking_text"), Some(&json!("because")));
    for hidden in UI_HIDDEN_META_KEYS {
        assert!(val.get(hidden).is_none(), "hidden key leaked: {hidden}");
    }
    assert!(slim.len() < raw.len() / 2);
    assert_eq!(
        project_node_meta_single_pass(None),
        ProjectedNodeMeta::default()
    );
}

#[test]
fn single_pass_node_projection_handles_all_hidden_escaped_and_non_object_inputs() {
    let all_hidden =
        r#"{"reasoning_blocks":[],"server_state":{"a":1},"grounding":{"v":1},"origin":{"d":"x"}}"#;
    let projected_hidden = project_node_meta_single_pass(Some(all_hidden));
    assert_eq!(projected_hidden.slim_meta_json.as_deref(), Some("{}"));
    assert!(!projected_hidden.interrupted);
    assert!(!projected_hidden.truncated);

    let escaped = r#"{"note":"line1\n\"quoted\"","truncated":true,"reasoning_blocks":[{"k":"v"}]}"#;
    let projected_escaped = project_node_meta_single_pass(Some(escaped));
    assert!(projected_escaped.truncated);
    let slim = projected_escaped.slim_meta_json.unwrap_or_default();
    let val: Value = serde_json::from_str(&slim).unwrap_or(Value::Null);
    assert_eq!(val.get("note"), Some(&json!("line1\n\"quoted\"")));
    assert!(val.get("reasoning_blocks").is_none());

    let array_json = "[1,2,3]";
    assert_eq!(
        project_node_meta_single_pass(Some(array_json))
            .slim_meta_json
            .as_deref(),
        Some(array_json)
    );
    let broken = "{not-json";
    assert_eq!(
        project_node_meta_single_pass(Some(broken))
            .slim_meta_json
            .as_deref(),
        Some(broken)
    );
}
