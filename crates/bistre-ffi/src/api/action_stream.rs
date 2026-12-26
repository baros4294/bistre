//! Thin FFI JSON wrappers for the unified Rust-indexed action stream
//! (`@` mentions, `/` slash commands, Command Palette) and inline DAG branch comparison.

use bistre_protocol::{
    ActionQueryRequest, BranchCompareRequest, parse_action_trigger, project_branch_compare,
    query_action_stream,
};

const EMPTY_TRIGGER_JSON: &str =
    r#"{"trigger":"palette","prefix":"","query":"","replace_start":0,"replace_end":0}"#;
const EMPTY_ACTION_STREAM_JSON: &str = r#"{"schema_version":1,"route":{"trigger":"palette","prefix":"","query":"","replace_start":0,"replace_end":0},"total_matches":0,"items":[]}"#;
const EMPTY_BRANCH_COMPARE_JSON: &str = r#"{"schema_version":1,"parent_key":"","active_index":0,"compare_index":0,"siblings":[],"added_lines":0,"removed_lines":0,"unchanged_lines":0,"word_delta":0}"#;

/// Parses raw composer or palette input into a serialized `ActionTriggerRoute` JSON payload.
#[must_use]
pub fn parse_action_trigger_json(raw_input: &str) -> String {
    let route = parse_action_trigger(raw_input);
    serde_json::to_string(&route).unwrap_or_else(|_| EMPTY_TRIGGER_JSON.to_owned())
}

/// Queries and ranks candidate actions from a JSON-serialized `ActionQueryRequest`.
#[must_use]
pub fn query_action_stream_json(request_json: &str) -> String {
    let Ok(req) = serde_json::from_str::<ActionQueryRequest>(request_json) else {
        return EMPTY_ACTION_STREAM_JSON.to_owned();
    };
    let proj = query_action_stream(&req);
    serde_json::to_string(&proj).unwrap_or_else(|_| EMPTY_ACTION_STREAM_JSON.to_owned())
}

/// Projects inline DAG branch comparison metadata from a JSON-serialized `BranchCompareRequest`.
#[must_use]
pub fn project_branch_compare_json(request_json: &str) -> String {
    let Ok(req) = serde_json::from_str::<BranchCompareRequest>(request_json) else {
        return EMPTY_BRANCH_COMPARE_JSON.to_owned();
    };
    let frame = project_branch_compare(&req);
    serde_json::to_string(&frame).unwrap_or_else(|_| EMPTY_BRANCH_COMPARE_JSON.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn action_stream_and_branch_compare_json_roundtrip() {
        let trig = parse_action_trigger_json("/comp");
        assert!(trig.contains(r#""trigger":"slash""#));
        assert!(trig.contains(r#""query":"comp""#));

        let query_input = r#"{"trigger":"slash","query":"comp","items":[{"id":"1","source":"slash_command","token":"/compare","label":"/compare","description":"Compare branches"},{"id":"2","source":"slash_command","token":"/clear","label":"/clear","description":"New chat"}]}"#;
        let query_output = query_action_stream_json(query_input);
        assert!(query_output.contains(r#""total_matches":1"#));
        assert!(query_output.contains(r#""token":"/compare""#));

        let compare_input = r#"{"parent_key":"u1","active_index":1,"siblings":[{"id":"a1","role":"assistant","content":"Alpha\nBeta"},{"id":"a2","role":"assistant","content":"Alpha\nGamma"}]}"#;
        let compare_output = project_branch_compare_json(compare_input);
        assert!(compare_output.contains(r#""compare_index":0"#));
        assert!(compare_output.contains(r#""unchanged_lines":1"#));
    }
}
