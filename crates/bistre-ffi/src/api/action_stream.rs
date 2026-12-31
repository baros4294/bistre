//! Thin FFI binary wrappers for the unified Rust-indexed action stream
//! (`@` mentions, `/` slash commands, Command Palette) and inline DAG branch comparison.

use bistre_protocol::{
    decode_action_query_request, decode_branch_compare_request, encode_action_stream_projection,
    encode_action_trigger_route, encode_branch_compare_frame, parse_action_trigger,
    project_branch_compare, query_action_stream,
};

/// Parses raw composer or palette input up to `cursor_utf16` into a compact binary
/// `ActionTriggerRoute` payload.
#[must_use]
pub fn parse_action_trigger_bin(raw_input: &str, cursor_utf16: Option<usize>) -> Vec<u8> {
    let route = parse_action_trigger(raw_input, cursor_utf16);
    match encode_action_trigger_route(&route) {
        Ok(bytes) => bytes,
        Err(err) => {
            tracing::warn!(
                error = %err.key.as_key(),
                detail = ?err.detail_code,
                "action trigger binary encode failed"
            );
            Vec::new()
        }
    }
}

/// Queries and ranks candidate actions from a compact binary `ActionQueryRequest` payload.
#[must_use]
pub fn query_action_stream_bin(request_bytes: &[u8]) -> Vec<u8> {
    let req = match decode_action_query_request(request_bytes) {
        Ok(req) => req,
        Err(err) => {
            tracing::warn!(
                error = %err.key.as_key(),
                detail = ?err.detail_code,
                "action stream request binary decode failed"
            );
            return Vec::new();
        }
    };
    let proj = query_action_stream(&req);
    match encode_action_stream_projection(&proj) {
        Ok(bytes) => bytes,
        Err(err) => {
            tracing::warn!(
                error = %err.key.as_key(),
                detail = ?err.detail_code,
                "action stream projection binary encode failed"
            );
            Vec::new()
        }
    }
}

/// Projects inline DAG branch comparison metadata from a compact binary `BranchCompareRequest`.
#[must_use]
pub fn project_branch_compare_bin(request_bytes: &[u8]) -> Vec<u8> {
    let req = match decode_branch_compare_request(request_bytes) {
        Ok(req) => req,
        Err(err) => {
            tracing::warn!(
                error = %err.key.as_key(),
                detail = ?err.detail_code,
                "branch compare request binary decode failed"
            );
            return Vec::new();
        }
    };
    let frame = project_branch_compare(&req);
    match encode_branch_compare_frame(&frame) {
        Ok(bytes) => bytes,
        Err(err) => {
            tracing::warn!(
                error = %err.key.as_key(),
                detail = ?err.detail_code,
                "branch compare frame binary encode failed"
            );
            Vec::new()
        }
    }
}

#[cfg(test)]
mod tests {
    use bistre_protocol::{
        ActionItemInput, ActionQueryRequest, ActionSourceKind, ActionTriggerKind,
        BranchCompareRequest, BranchSiblingInput, decode_action_stream_projection,
        decode_action_trigger_route, decode_branch_compare_frame, encode_action_query_request,
        encode_branch_compare_request,
    };

    use super::*;

    #[test]
    fn action_stream_branch_compare_bin_roundtrip() -> Result<(), Box<dyn std::error::Error>> {
        let trig = decode_action_trigger_route(&parse_action_trigger_bin("/comp", None))?;
        assert_eq!(trig.trigger, ActionTriggerKind::Slash);
        assert_eq!(trig.query, "comp");

        let mid = decode_action_trigger_route(&parse_action_trigger_bin(
            "xem @file:báo_cáo sau",
            Some(17),
        ))?;
        assert_eq!(mid.trigger, ActionTriggerKind::Mention);
        assert_eq!(mid.query, "file:báo_cáo");
        assert_eq!(mid.replace_start, 4);
        assert_eq!(mid.replace_end, 17);

        let query_req = ActionQueryRequest {
            trigger: ActionTriggerKind::Slash,
            query: "comp".to_owned(),
            raw_input: None,
            limit: 64,
            items: vec![
                ActionItemInput {
                    id: "1".to_owned(),
                    trigger: ActionTriggerKind::Slash,
                    source: ActionSourceKind::SlashCommand,
                    command_text: "/compare".to_owned(),
                    label: "/compare".to_owned(),
                    description: "Compare branches".to_owned(),
                    section: String::new(),
                    badge: String::new(),
                    shortcut: String::new(),
                    keywords: Vec::new(),
                    usage_count: 0,
                    recency_ms: 0,
                    is_key_combo: false,
                    icon_key: String::new(),
                },
                ActionItemInput {
                    id: "2".to_owned(),
                    trigger: ActionTriggerKind::Slash,
                    source: ActionSourceKind::SlashCommand,
                    command_text: "/clear".to_owned(),
                    label: "/clear".to_owned(),
                    description: "New chat".to_owned(),
                    section: String::new(),
                    badge: String::new(),
                    shortcut: String::new(),
                    keywords: Vec::new(),
                    usage_count: 0,
                    recency_ms: 0,
                    is_key_combo: false,
                    icon_key: String::new(),
                },
            ],
        };
        let query_out = decode_action_stream_projection(&query_action_stream_bin(
            &encode_action_query_request(&query_req)?,
        ))?;
        assert_eq!(query_out.total_matches, 1);
        assert_eq!(
            query_out.items.first().map(|i| i.command_text.as_str()),
            Some("/compare")
        );

        let compare_req = BranchCompareRequest {
            parent_key: "u1".to_owned(),
            active_index: 1,
            compare_index: None,
            siblings: vec![
                BranchSiblingInput {
                    id: "a1".to_owned(),
                    role: "assistant".to_owned(),
                    model_id: String::new(),
                    content: "Alpha\nBeta".to_owned(),
                    created_at_ms: 0,
                    descendant_count: 1,
                    input_tokens: 0,
                    output_tokens: 0,
                },
                BranchSiblingInput {
                    id: "a2".to_owned(),
                    role: "assistant".to_owned(),
                    model_id: String::new(),
                    content: "Alpha\nGamma".to_owned(),
                    created_at_ms: 0,
                    descendant_count: 1,
                    input_tokens: 0,
                    output_tokens: 0,
                },
            ],
        };
        let compare_out = decode_branch_compare_frame(&project_branch_compare_bin(
            &encode_branch_compare_request(&compare_req)?,
        ))?;
        assert_eq!(compare_out.compare_index, 0);
        assert_eq!(compare_out.unchanged_lines, 1);

        assert_eq!(query_action_stream_bin(&[99, 0, 1]), Vec::<u8>::new());
        assert_eq!(project_branch_compare_bin(&[99, 0, 1]), Vec::<u8>::new());
        Ok(())
    }
}
