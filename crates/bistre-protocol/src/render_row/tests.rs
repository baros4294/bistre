use std::collections::BTreeMap;

use serde_json::json;

use crate::{DagNode, NodeId, NodePayload, NodeRecord, NodeRole};

use super::{
    RENDER_PROJECTION_SCHEMA_VERSION, RenderBadgeKind, RenderProjectionInput,
    RenderProjectionRequest, RenderRowAction, RenderRowKind, RenderStepKind,
    project_thread_render_rows,
};

fn make_node(
    id: &str,
    parent_id: Option<&str>,
    role: NodeRole,
    content: &str,
    meta: Option<serde_json::Value>,
) -> NodeRecord {
    NodeRecord {
        id: id.to_owned(),
        thread_id: "t1".to_owned(),
        parent_id: parent_id.map(str::to_owned),
        role,
        content: content.to_owned(),
        provider_meta_json: meta.map(|v| v.to_string()),
        created_at_ms: 1_000,
    }
}

fn default_request(is_streaming: bool) -> RenderProjectionRequest {
    RenderProjectionRequest {
        thread_id: "t1".to_owned(),
        selected_children: BTreeMap::new(),
        show_thinking_cards: true,
        show_tool_cards: true,
        is_streaming,
        streaming_text: None,
        streaming_thinking: None,
        before_node_id: None,
        from_node_id: None,
        limit: None,
    }
}

#[test]
fn empty_thread_projects_zero_rows() {
    let req = default_request(false);
    let input = RenderProjectionInput {
        request: &req,
        nodes: &[],
        branch_folds: &[],
        excluded_node_ids: &[],
        pinned_context_node_id: None,
        pinned_reply_ids: &[],
        has_earlier: false,
    };
    let proj = project_thread_render_rows(&input);
    assert_eq!(proj.schema_version, RENDER_PROJECTION_SCHEMA_VERSION);
    assert_eq!(proj.rows, Vec::new());
    assert_eq!(proj.visible_node_count, 0);
    assert_eq!(proj.nav_turn_count, 0);
    assert!(!proj.has_earlier);
    assert!(proj.oldest_node_id.is_none());
}

#[test]
fn normal_turns_project_badges_actions_dividers() {
    let u = make_node("u1", None, NodeRole::User, "Hello", None);
    let a = make_node(
        "a1",
        Some("u1"),
        NodeRole::Assistant,
        "Hi there",
        Some(json!({
            "model_id": "test-chat-model",
            "interrupted": true,
            "input_tokens": 12,
            "output_tokens": 24,
            "estimated_cost_micros": 500
        })),
    );
    let u2 = make_node("u2", Some("a1"), NodeRole::User, "Follow up", None);
    let req = default_request(false);
    let excluded = vec!["u2".to_owned()];
    let pinned = vec!["a1".to_owned()];
    let input = RenderProjectionInput {
        request: &req,
        nodes: &[u, a, u2],
        branch_folds: &[],
        excluded_node_ids: &excluded,
        pinned_context_node_id: Some("a1"),
        pinned_reply_ids: &pinned,
        has_earlier: false,
    };
    let proj = project_thread_render_rows(&input);
    assert_eq!(proj.rows.len(), 3);
    assert_eq!(
        proj.rows.first().map(|r| r.kind),
        Some(RenderRowKind::UserMessage)
    );
    if let Some(row) = proj.rows.get(1) {
        assert_eq!(row.kind, RenderRowKind::AssistantTurn);
        assert!(row.style.show_bottom_divider);
        assert!(row.style.is_pinned_context_start);
        assert!(row.style.is_pinned_reply);
        assert!(row.style.is_incomplete);
        assert!(row.actions.contains(&RenderRowAction::Continue));
        assert!(
            row.badges
                .iter()
                .any(|b| b.kind == RenderBadgeKind::Model && b.label == "test-chat-model")
        );
    }
    assert!(proj.rows.get(2).is_some_and(|r| r.style.is_excluded));
}

#[test]
fn tool_turn_groups_thinking_steps() {
    let u = make_node("u1", None, NodeRole::User, "Read main", None);
    let step_a = make_node(
        "a_step",
        Some("u1"),
        NodeRole::Assistant,
        "",
        Some(json!({
            "thinking_text": "Need to inspect main.rs",
            "thinking_duration_ms": 120,
            "thought_signature": "sig-1",
            "tool_calls": [{
                "call_id": "c1",
                "name": "read",
                "arguments_json": "{\"path\":\"src/main.rs\"}"
            }]
        })),
    );
    let tool = make_node(
        "t1",
        Some("a_step"),
        NodeRole::Tool,
        "fn main() {}",
        Some(json!({
            "tool_result": {"call_id": "c1", "name": "read", "is_error": false},
            "duration_ms": 30
        })),
    );
    let reply = make_node("a_final", Some("t1"), NodeRole::Assistant, "Done.", None);
    let req = default_request(false);
    let input = RenderProjectionInput {
        request: &req,
        nodes: &[u, step_a, tool, reply],
        branch_folds: &[],
        excluded_node_ids: &[],
        pinned_context_node_id: None,
        pinned_reply_ids: &[],
        has_earlier: false,
    };
    let proj = project_thread_render_rows(&input);
    assert_eq!(proj.rows.len(), 2);
    assert_eq!(proj.committed_tool_call_ids, vec!["c1".to_owned()]);
    if let Some(row) = proj.rows.get(1) {
        assert_eq!(row.covered_node_ids, vec!["a_step", "t1", "a_final"]);
        if let Some(t) = row.turn.as_ref() {
            assert_eq!(t.steps.len(), 2);
            assert_eq!(
                t.steps.first().map(|s| s.kind),
                Some(RenderStepKind::Thought)
            );
            assert_eq!(
                t.steps.get(1).map(|s| s.kind),
                Some(RenderStepKind::ToolCall)
            );
            assert_eq!(
                t.steps.get(1).map(|s| s.summary.as_str()),
                Some("read src/main.rs")
            );
            assert_eq!(t.total_duration_ms, 150);
            assert!(t.has_signature);
        }
    }
}

#[test]
fn standalone_plan_approval_card_projects() {
    let u = make_node("u1", None, NodeRole::User, "Plan it", None);
    let call = make_node(
        "a1",
        Some("u1"),
        NodeRole::Assistant,
        "",
        Some(json!({
            "tool_calls": [{
                "call_id": "p1",
                "name": "exit_plan_mode",
                "arguments_json": "{\"title\":\"Migration\",\"summary\":\"1. Add table\"}"
            }]
        })),
    );
    let res = make_node(
        "t1",
        Some("a1"),
        NodeRole::Tool,
        "Presented.",
        Some(json!({
            "tool_result": {"call_id": "p1", "name": "exit_plan_mode", "is_error": false}
        })),
    );
    let req = default_request(false);
    let input = RenderProjectionInput {
        request: &req,
        nodes: &[u, call, res],
        branch_folds: &[],
        excluded_node_ids: &[],
        pinned_context_node_id: None,
        pinned_reply_ids: &[],
        has_earlier: false,
    };
    let proj = project_thread_render_rows(&input);
    assert_eq!(proj.rows.len(), 2);
    if let Some(row) = proj.rows.get(1) {
        assert_eq!(row.kind, RenderRowKind::PlanApproval);
        assert!(row.style.can_act);
        assert_eq!(row.title.as_deref(), Some("Migration"));
        assert_eq!(row.body, "1. Add table");
    }
}

#[test]
fn branch_fold_banner_projects_turns() -> crate::BistreResult<()> {
    let folded_head = NodeId::parse(&"a".repeat(64))?;
    let fold_dag = DagNode::new(
        "t1".to_owned(),
        vec![folded_head],
        NodePayload::BranchFold {
            summary: "Folded 4 earlier turns.".to_owned(),
            folded_branch_head: folded_head,
            folded_count: 4,
        },
        500,
    )?;
    let u = make_node("u1", None, NodeRole::User, "Continue", None);
    let req = default_request(true);
    let input = RenderProjectionInput {
        request: &req,
        nodes: &[u],
        branch_folds: &[fold_dag],
        excluded_node_ids: &[],
        pinned_context_node_id: None,
        pinned_reply_ids: &[],
        has_earlier: false,
    };
    let proj = project_thread_render_rows(&input);
    assert_eq!(proj.rows.len(), 3);
    assert_eq!(
        proj.rows.first().map(|r| r.kind),
        Some(RenderRowKind::BranchFoldBanner)
    );
    assert_eq!(
        proj.rows.first().map(|r| r.body.as_str()),
        Some("Folded 4 earlier turns.")
    );
    assert_eq!(
        proj.rows.get(1).map(|r| r.kind),
        Some(RenderRowKind::UserMessage)
    );
    assert_eq!(
        proj.rows.get(2).map(|r| r.kind),
        Some(RenderRowKind::StreamingTurn)
    );
    Ok(())
}

#[test]
fn user_rows_project_structured_context_chips_with_clean_prose() {
    let structured = make_node(
        "u1",
        None,
        NodeRole::User,
        "Review @file:src/lib.rs",
        Some(json!({
            "context_attachments": [{
                "kind": "file",
                "target": "src/lib.rs",
                "label": "@file:src/lib.rs",
                "content": "fn main() {}",
                "truncated": false,
                "ok": true
            }]
        })),
    );
    let plain = make_node("u2", Some("u1"), NodeRole::User, "Check this diff", None);
    let req = default_request(false);
    let input = RenderProjectionInput {
        request: &req,
        nodes: &[structured, plain],
        branch_folds: &[],
        excluded_node_ids: &[],
        pinned_context_node_id: None,
        pinned_reply_ids: &[],
        has_earlier: false,
    };
    let proj = project_thread_render_rows(&input);
    assert_eq!(proj.rows.len(), 2);
    assert_eq!(
        proj.rows.first().map(|r| r.body.as_str()),
        Some("Review @file:src/lib.rs")
    );
    assert_eq!(
        proj.rows
            .first()
            .and_then(|r| r.context_chips.first())
            .map(|c| c.label.as_str()),
        Some("@file:src/lib.rs")
    );
    assert_eq!(
        proj.rows.get(1).map(|r| r.body.as_str()),
        Some("Check this diff")
    );
    assert!(proj.rows.get(1).is_some_and(|r| r.context_chips.is_empty()));
}

#[test]
fn windowed_projection_tracks_cursor_suppresses_synthetic_root() {
    let old_branch = make_node("a_old", Some("u0"), NodeRole::Assistant, "Old branch", None);
    let u_new = make_node("u2", Some("u0"), NodeRole::User, "Latest branch", None);
    let a_new = make_node("a2", Some("u2"), NodeRole::Assistant, "Reply", None);
    let req = default_request(false);
    let input = RenderProjectionInput {
        request: &req,
        nodes: &[old_branch, u_new, a_new],
        branch_folds: &[],
        excluded_node_ids: &[],
        pinned_context_node_id: None,
        pinned_reply_ids: &[],
        has_earlier: true,
    };
    let proj = project_thread_render_rows(&input);
    assert!(proj.has_earlier);
    assert_eq!(proj.oldest_node_id.as_deref(), Some("a_old"));
    assert_eq!(proj.rows.len(), 2);
    assert_eq!(
        proj.rows.first().and_then(|r| r.node_id.as_deref()),
        Some("u2")
    );
    assert!(proj.rows.first().is_some_and(|r| r.branch_pager.is_none()));
    assert_eq!(
        proj.rows.get(1).and_then(|r| r.node_id.as_deref()),
        Some("a2")
    );
}

#[test]
fn compaction_summary_standalone_actions_are_empty() {
    let idle_actions = super::project_turn::standalone_actions(
        RenderRowKind::CompactionSummary,
        true,
        false,
        true,
    );
    let busy_actions = super::project_turn::standalone_actions(
        RenderRowKind::CompactionSummary,
        false,
        true,
        true,
    );
    assert_eq!(idle_actions, Vec::new());
    assert_eq!(busy_actions, Vec::new());
}

#[test]
fn branch_fold_in_nodes_renders_banner_once() -> crate::BistreResult<()> {
    let folded_head = NodeId::parse(&"a".repeat(64))?;
    let active_fold = DagNode::new(
        "t1".to_owned(),
        vec![folded_head],
        NodePayload::BranchFold {
            summary: "[Folded 2 nodes]".to_owned(),
            folded_branch_head: folded_head,
            folded_count: 2,
        },
        500,
    )?;
    let sibling_fold = DagNode::new(
        "t1".to_owned(),
        vec![folded_head],
        NodePayload::BranchFold {
            summary: "[Folded 9 sibling]".to_owned(),
            folded_branch_head: folded_head,
            folded_count: 9,
        },
        400,
    )?;
    let root = make_node("r1", None, NodeRole::User, "Start", None);
    let sib_hex = sibling_fold.id.to_hex();
    let active_hex = active_fold.id.to_hex();
    let sib_rec = make_node(
        sib_hex.as_str(),
        Some("r1"),
        NodeRole::System,
        "[Folded 9 sibling]",
        None,
    );
    let active_rec = make_node(
        active_hex.as_str(),
        Some("r1"),
        NodeRole::System,
        "[Folded 2 nodes]",
        None,
    );
    let tail = make_node(
        "u2",
        Some(active_hex.as_str()),
        NodeRole::User,
        "After fold",
        None,
    );
    let req = default_request(false);
    let input = RenderProjectionInput {
        request: &req,
        nodes: &[root, sib_rec, active_rec, tail],
        branch_folds: &[sibling_fold, active_fold],
        excluded_node_ids: &[],
        pinned_context_node_id: None,
        pinned_reply_ids: &[],
        has_earlier: false,
    };
    let proj = project_thread_render_rows(&input);
    let banners: Vec<_> = proj
        .rows
        .iter()
        .filter(|r| r.kind == RenderRowKind::BranchFoldBanner)
        .collect();
    assert_eq!(banners.len(), 1);
    assert_eq!(
        banners.first().map(|r| r.body.as_str()),
        Some("[Folded 2 nodes]")
    );
    assert!(banners.first().is_some_and(|r| r.branch_pager.is_none()));
    assert!(
        proj.rows
            .iter()
            .filter(|r| r.kind == RenderRowKind::UserMessage)
            .all(|r| !r.body.contains("[Folded "))
    );
    Ok(())
}

#[test]
fn message_rows_carry_complete_display_fields() {
    let u = make_node(
        "u1",
        None,
        NodeRole::User,
        "Explain this",
        Some(json!({
            "context_attachments": [{
                "kind": "file",
                "target": "src/lib.rs",
                "label": "@file:src/lib.rs",
                "content": "fn f() {}",
                "truncated": false,
                "ok": true
            }],
            "attachments": [{
                "id": "att-1",
                "name": "notes.txt",
                "mime_type": "text/plain",
                "size_bytes": 42,
                "blake3_hex": "abc",
                "blob_rel_path": "att/notes.txt"
            }]
        })),
    );
    let a1 = make_node(
        "a1",
        Some("u1"),
        NodeRole::Assistant,
        "First draft",
        Some(json!({
            "model_id": "test-chat-model",
            "provider_name": "TestLab",
            "input_tokens": 10,
            "output_tokens": 5
        })),
    );
    let a2 = make_node(
        "a2",
        Some("u1"),
        NodeRole::Assistant,
        "Second draft",
        Some(json!({
            "model_id": "test-chat-model",
            "provider_name": "TestLab",
            "input_tokens": 11,
            "output_tokens": 6
        })),
    );
    let req = default_request(false);
    let pinned = vec!["a2".to_owned()];
    let input = RenderProjectionInput {
        request: &req,
        nodes: &[u, a1, a2],
        branch_folds: &[],
        excluded_node_ids: &[],
        pinned_context_node_id: Some("u1"),
        pinned_reply_ids: &pinned,
        has_earlier: false,
    };
    let proj = project_thread_render_rows(&input);
    assert_eq!(proj.rows.len(), 2);
    if let Some(u_row) = proj.rows.first() {
        assert_eq!(u_row.body, "Explain this");
        assert_eq!(u_row.context_chips.len(), 1);
        assert_eq!(u_row.attachments.len(), 1);
        assert!(u_row.style.is_pinned_context_start);
        assert!(u_row.parent_id.is_none());
    }
    if let Some(a_row) = proj.rows.get(1) {
        assert_eq!(a_row.body, "Second draft");
        assert_eq!(a_row.parent_id.as_deref(), Some("u1"));
        assert!(a_row.style.is_pinned_reply);
        assert!(
            a_row
                .provider_meta_json
                .as_deref()
                .is_some_and(|m| m.contains("TestLab"))
        );
        assert_eq!(
            a_row
                .branch_pager
                .as_ref()
                .map(|p| (p.parent_key.as_str(), p.index, p.total)),
            Some(("u1", 1, 2))
        );
    }
}

#[test]
fn passage_actions_gate_by_role_idle_non_empty_body() {
    let u_full = make_node("u1", None, NodeRole::User, "Hello", None);
    let a_full = make_node("a1", Some("u1"), NodeRole::Assistant, "Reply", None);
    let a_empty = make_node("a2", Some("a1"), NodeRole::Assistant, "   ", None);
    let nodes = [u_full, a_full, a_empty];

    let idle_req = default_request(false);
    let idle_proj = project_thread_render_rows(&RenderProjectionInput {
        request: &idle_req,
        nodes: &nodes,
        branch_folds: &[],
        excluded_node_ids: &[],
        pinned_context_node_id: None,
        pinned_reply_ids: &[],
        has_earlier: false,
    });
    let u_idle = idle_proj.rows.first().map_or(&[][..], |r| &r.actions);
    assert!(u_idle.contains(&RenderRowAction::CopyPlain));
    assert!(u_idle.contains(&RenderRowAction::BranchNewChat));
    assert!(u_idle.contains(&RenderRowAction::Translate));
    assert!(u_idle.contains(&RenderRowAction::InspectTurn));
    assert!(
        !u_idle.contains(&RenderRowAction::Reply)
            && !u_idle.contains(&RenderRowAction::Speak)
            && !u_idle.contains(&RenderRowAction::SaveSkill)
            && !u_idle.contains(&RenderRowAction::RegenerateWithModel)
    );

    let a_idle = idle_proj.rows.get(1).map_or(&[][..], |r| &r.actions);
    assert!(a_idle.contains(&RenderRowAction::Reply));
    assert!(a_idle.contains(&RenderRowAction::Speak));
    assert!(a_idle.contains(&RenderRowAction::SaveSkill));
    assert!(a_idle.contains(&RenderRowAction::RegenerateWithModel));
    assert!(a_idle.contains(&RenderRowAction::Translate));

    let a_empty_actions = idle_proj.rows.get(2).map_or(&[][..], |r| &r.actions);
    assert!(
        !a_empty_actions.contains(&RenderRowAction::CopyPlain)
            && !a_empty_actions.contains(&RenderRowAction::SaveSkill)
            && !a_empty_actions.contains(&RenderRowAction::Translate)
    );

    let stream_req = default_request(true);
    let stream_proj = project_thread_render_rows(&RenderProjectionInput {
        request: &stream_req,
        nodes: &nodes,
        branch_folds: &[],
        excluded_node_ids: &[],
        pinned_context_node_id: None,
        pinned_reply_ids: &[],
        has_earlier: false,
    });
    let a_stream = stream_proj.rows.get(1).map_or(&[][..], |r| &r.actions);
    assert!(a_stream.contains(&RenderRowAction::CopyPlain));
    assert!(a_stream.contains(&RenderRowAction::SaveSkill));
    assert!(
        !a_stream.contains(&RenderRowAction::Translate)
            && !a_stream.contains(&RenderRowAction::BranchNewChat)
            && !a_stream.contains(&RenderRowAction::RegenerateWithModel)
    );
}

#[test]
fn render_projection_binary_round_trips_all_row_actions() -> crate::BistreResult<()> {
    let all_actions = vec![
        RenderRowAction::Copy,
        RenderRowAction::CopyPlain,
        RenderRowAction::Edit,
        RenderRowAction::Reply,
        RenderRowAction::Regenerate,
        RenderRowAction::RegenerateWithModel,
        RenderRowAction::Continue,
        RenderRowAction::Delete,
        RenderRowAction::BranchSwitch,
        RenderRowAction::BranchNewChat,
        RenderRowAction::PinContext,
        RenderRowAction::PinReply,
        RenderRowAction::ToggleExclude,
        RenderRowAction::Translate,
        RenderRowAction::SaveSkill,
        RenderRowAction::InspectTurn,
        RenderRowAction::Speak,
        RenderRowAction::UnfoldBranch,
        RenderRowAction::ApprovePlan,
        RenderRowAction::RevisePlan,
        RenderRowAction::AnswerQuestion,
        RenderRowAction::Unknown,
    ];
    let u = make_node("u1", None, NodeRole::User, "Hi", None);
    let req = default_request(false);
    let mut proj = project_thread_render_rows(&RenderProjectionInput {
        request: &req,
        nodes: &[u],
        branch_folds: &[],
        excluded_node_ids: &[],
        pinned_context_node_id: None,
        pinned_reply_ids: &[],
        has_earlier: false,
    });
    if let Some(row) = proj.rows.first_mut() {
        row.actions.clone_from(&all_actions);
    }
    let bytes = super::encode_render_projection(&proj)?;
    let decoded = super::decode_render_projection(&bytes)?;
    assert_eq!(
        decoded.rows.first().map(|r| r.actions.as_slice()),
        Some(all_actions.as_slice())
    );
    Ok(())
}

#[test]
fn multi_request_turn_aggregates_and_round_trips_all_16_usage_fields() -> crate::BistreResult<()> {
    let u = make_node("u1", None, NodeRole::User, "Inspect files", None);
    let a1 = make_node(
        "a1",
        Some("u1"),
        NodeRole::Assistant,
        "",
        Some(json!({
            "tool_calls": [{"call_id": "c1", "name": "read", "arguments_json": "{\"path\":\"a.rs\"}"}],
            "input_tokens": 120,
            "output_tokens": 45,
            "cached_input_tokens": 30,
            "cache_creation_input_tokens": 10,
            "reasoning_tokens": 15,
            "cost_micros": 250,
            "cost_known": true,
            "usage_estimated": false,
            "elapsed_ms": 900,
            "decode_ms": 400,
            "decode_tokens": 40,
            "decode_tokens_net": true,
            "output_chunks": 8,
            "first_token_ms": 180,
            "first_visible_ms": 420
        })),
    );
    let t1 = make_node(
        "t1",
        Some("a1"),
        NodeRole::Tool,
        "fn main() {}",
        Some(json!({"tool_result": {"call_id": "c1", "name": "read", "is_error": false}})),
    );
    let a2 = make_node(
        "a2",
        Some("t1"),
        NodeRole::Assistant,
        "Done reading.",
        Some(json!({
            "input_tokens": 200,
            "output_tokens": 80,
            "cached_input_tokens": 50,
            "cache_creation_input_tokens": 5,
            "reasoning_tokens": 25,
            "cost_micros": 350,
            "cost_known": true,
            "usage_estimated": true,
            "elapsed_ms": 1100,
            "decode_ms": 600,
            "decode_tokens": 61,
            "decode_tokens_net": false,
            "output_chunks": 12,
            "first_token_ms": 95,
            "first_visible_ms": 110
        })),
    );
    let req = default_request(false);
    let proj = project_thread_render_rows(&RenderProjectionInput {
        request: &req,
        nodes: &[u, a1, t1, a2],
        branch_folds: &[],
        excluded_node_ids: &[],
        pinned_context_node_id: None,
        pinned_reply_ids: &[],
        has_earlier: false,
    });
    let bytes = super::encode_render_projection(&proj)?;
    let decoded = super::decode_render_projection(&bytes)?;
    assert_eq!(decoded, proj);
    let usage = decoded
        .rows
        .iter()
        .find_map(|r| r.turn.as_ref().and_then(|t| t.usage.as_ref()))
        .ok_or_else(|| crate::BistreError::new(crate::DiagnosticKey::InternalError))?;
    assert_eq!(
        *usage,
        super::RenderTurnUsage {
            request_count: 2,
            input_tokens: 320,
            output_tokens: 125,
            cached_input_tokens: 80,
            cache_creation_input_tokens: 15,
            reasoning_tokens: 40,
            cost_micros: 600,
            cost_known: true,
            usage_estimated: true,
            total_elapsed_ms: 2000,
            total_decode_ms: 1000,
            total_decode_tokens: 100,
            total_decode_tokens_net: true,
            total_output_chunks: 20,
            first_token_ms: 180,
            first_visible_ms: 420,
        }
    );
    Ok(())
}
