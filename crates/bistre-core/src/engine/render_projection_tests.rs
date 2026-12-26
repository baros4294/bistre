use std::collections::BTreeMap;

use bistre_protocol::{
    DagNode, DiagnosticKey, NodeId, NodePayload, NodeRole, RenderProjectionRequest, RenderRowKind,
    RenderStepKind, ThreadMode, UnfoldBranchRequest,
};
use serde_json::json;

fn req(thread_id: &str, is_streaming: bool) -> RenderProjectionRequest {
    RenderProjectionRequest {
        thread_id: thread_id.to_owned(),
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

async fn seed_tool_turn(
    engine: &crate::InProcessEngine,
    thread_id: &str,
) -> Result<(), Box<dyn std::error::Error>> {
    let u1 = engine
        .append_node(
            thread_id.to_owned(),
            None,
            NodeRole::User,
            "Inspect".to_owned(),
            None,
        )
        .await?;
    let call_meta = json!({
        "thinking_text": "Checking file",
        "thinking_duration_ms": 40,
        "tool_calls": [{
            "call_id": "c-1",
            "name": "read",
            "arguments_json": "{\"path\":\"README.md\"}"
        }]
    })
    .to_string();
    let a_call = engine
        .append_node(
            thread_id.to_owned(),
            Some(u1.id.clone()),
            NodeRole::Assistant,
            String::new(),
            Some(call_meta),
        )
        .await?;
    let res_meta = json!({
        "tool_result": {"call_id": "c-1", "name": "read", "is_error": false},
        "duration_ms": 15
    })
    .to_string();
    let tool_res = engine
        .append_node(
            thread_id.to_owned(),
            Some(a_call.id.clone()),
            NodeRole::Tool,
            "# Bistre".to_owned(),
            Some(res_meta),
        )
        .await?;
    engine
        .append_node(
            thread_id.to_owned(),
            Some(tool_res.id.clone()),
            NodeRole::Assistant,
            "Read complete.".to_owned(),
            None,
        )
        .await?;
    Ok(())
}

#[tokio::test]
async fn render_projection_groups_tool_turn() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine = crate::InProcessEngine::open(dir.path(), None)?;
    let th = engine
        .create_thread(None, "Render Test".to_owned(), ThreadMode::Act, None, None)
        .await?;

    let empty = engine
        .get_thread_render_projection(req(&th.id, false))
        .await?;
    assert_eq!(empty.rows, Vec::new());

    seed_tool_turn(&engine, &th.id).await?;

    let proj = engine
        .get_thread_render_projection(req(&th.id, false))
        .await?;
    assert_eq!(proj.rows.len(), 2);
    assert_eq!(
        proj.rows.first().map(|r| r.kind),
        Some(RenderRowKind::UserMessage)
    );
    assert_eq!(
        proj.rows.get(1).map(|r| r.kind),
        Some(RenderRowKind::AssistantTurn)
    );
    assert_eq!(
        proj.rows
            .get(1)
            .and_then(|r| r.turn.as_ref())
            .and_then(|t| t.steps.get(1))
            .map(|s| s.kind),
        Some(RenderStepKind::ToolCall)
    );
    Ok(())
}

#[tokio::test]
async fn render_projection_branch_fold_stream() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine = crate::InProcessEngine::open(dir.path(), None)?;
    let th = engine
        .create_thread(None, "Fold Test".to_owned(), ThreadMode::Act, None, None)
        .await?;
    engine
        .append_node(
            th.id.clone(),
            None,
            NodeRole::User,
            "Hello".to_owned(),
            None,
        )
        .await?;

    let root_dag = DagNode::new(
        th.id.clone(),
        Vec::new(),
        NodePayload::Message {
            role: NodeRole::User,
            content: "Old turn".to_owned(),
            provider_meta_json: None,
            sub_run_id: None,
            legacy_node_id: None,
        },
        5,
    )?;
    let folded_head = engine.storage.put_dag_node(root_dag)?.id;
    let fold_dag = DagNode::new(
        th.id.clone(),
        vec![folded_head],
        NodePayload::BranchFold {
            summary: "Earlier branch summary".to_owned(),
            folded_branch_head: folded_head,
            folded_count: 3,
        },
        10,
    )?;
    engine.storage.put_dag_node(fold_dag)?;

    let proj = engine
        .get_thread_render_projection(req(&th.id, true))
        .await?;
    assert_eq!(proj.rows.len(), 3);
    assert_eq!(
        proj.rows.first().map(|r| r.kind),
        Some(RenderRowKind::UserMessage)
    );
    assert_eq!(
        proj.rows.get(1).map(|r| r.kind),
        Some(RenderRowKind::BranchFoldBanner)
    );
    assert_eq!(
        proj.rows.get(2).map(|r| r.kind),
        Some(RenderRowKind::StreamingTurn)
    );
    Ok(())
}

#[tokio::test]
async fn render_projection_paginates_and_preserves_split_tool_turns()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine = crate::InProcessEngine::open(dir.path(), None)?;
    let th = engine
        .create_thread(
            None,
            "Paged Tool Turn".to_owned(),
            ThreadMode::Act,
            None,
            None,
        )
        .await?;
    seed_tool_turn(&engine, &th.id).await?;

    // Window limit = 2 cuts right between tool_res and a_final, so backward turn alignment
    // must pull a_call and tool_res into page 1 while leaving u1 for page 2.
    let mut page1_req = req(&th.id, false);
    page1_req.limit = Some(2);
    let page1 = engine.get_thread_render_projection(page1_req).await?;
    assert!(page1.has_earlier);
    assert_eq!(page1.rows.len(), 1);
    assert_eq!(
        page1.rows.first().map(|r| r.kind),
        Some(RenderRowKind::AssistantTurn)
    );
    assert_eq!(
        page1
            .rows
            .first()
            .and_then(|r| r.turn.as_ref())
            .map(|t| t.steps.len()),
        Some(2)
    );

    let mut page2_req = req(&th.id, false);
    page2_req.before_node_id = page1.oldest_node_id.clone();
    page2_req.limit = Some(2);
    let page2 = engine.get_thread_render_projection(page2_req).await?;
    assert!(!page2.has_earlier);
    assert_eq!(page2.rows.len(), 1);
    assert_eq!(
        page2.rows.first().map(|r| r.kind),
        Some(RenderRowKind::UserMessage)
    );
    Ok(())
}

#[tokio::test]
async fn render_projection_cursor_retains_over_500_nodes() -> Result<(), Box<dyn std::error::Error>>
{
    let dir = tempfile::tempdir()?;
    let engine = crate::InProcessEngine::open(dir.path(), None)?;
    let th = engine
        .create_thread(None, "Long Thread".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let mut parent: Option<String> = None;
    let mut ids = Vec::with_capacity(560);
    for idx in 0..560_u32 {
        let role = if idx % 2 == 0 {
            NodeRole::User
        } else {
            NodeRole::Assistant
        };
        let n = engine
            .append_node(th.id.clone(), parent, role, format!("msg {idx}"), None)
            .await?;
        parent = Some(n.id.clone());
        ids.push(n.id);
    }

    let first_id = ids.first().cloned().ok_or("missing first node")?;
    let mut full_req = req(&th.id, false);
    full_req.from_node_id = Some(first_id.clone());
    full_req.limit = Some(560);
    let proj = engine.get_thread_render_projection(full_req).await?;
    assert!(!proj.has_earlier);
    assert_eq!(proj.rows.len(), 560);
    assert_eq!(proj.oldest_node_id.as_deref(), Some(first_id.as_str()));

    let boot = engine.boot_snapshot(80).await?;
    let boot_proj = boot
        .active_render_projection
        .ok_or("missing boot active_render_projection")?;
    assert_eq!(boot_proj.thread_id, th.id);
    assert_eq!(boot_proj.rows.len(), 80);
    assert!(boot_proj.has_earlier);
    Ok(())
}

#[tokio::test]
async fn render_projection_from_cursor_aligns_turn_boundary()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine = crate::InProcessEngine::open(dir.path(), None)?;
    let th = engine
        .create_thread(None, "Cursor Align".to_owned(), ThreadMode::Act, None, None)
        .await?;
    seed_tool_turn(&engine, &th.id).await?;
    let nodes = engine.storage().list_nodes(&th.id)?;
    let tool_res_id = nodes
        .get(2)
        .map(|n| n.id.clone())
        .ok_or("missing tool result node")?;
    let mut cursor_req = req(&th.id, false);
    cursor_req.from_node_id = Some(tool_res_id);
    cursor_req.limit = Some(10);
    let proj = engine.get_thread_render_projection(cursor_req).await?;
    assert!(proj.has_earlier);
    assert_eq!(proj.rows.len(), 1);
    assert_eq!(
        proj.rows.first().map(|r| r.kind),
        Some(RenderRowKind::AssistantTurn)
    );
    assert_eq!(
        proj.rows
            .first()
            .and_then(|r| r.turn.as_ref())
            .map(|t| t.steps.len()),
        Some(2)
    );
    Ok(())
}

#[tokio::test]
async fn boot_and_thread_snapshots_embed_render_projection_and_metadata()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine = crate::InProcessEngine::open(dir.path(), None)?;
    let th = engine
        .create_thread(
            None,
            "Snapshot Core".to_owned(),
            ThreadMode::Act,
            None,
            None,
        )
        .await?;
    seed_tool_turn(&engine, &th.id).await?;
    engine
        .set_thread_goal(th.id.clone(), "Ship snapshot".to_owned())
        .await?;
    engine
        .set_kv_meta(
            format!("thread_pinned_nodes:{}", th.id),
            serde_json::to_string(&["nonexistent"])?,
        )
        .await?;

    let boot = engine.boot_snapshot(80).await?;
    let boot_proj = boot
        .active_render_projection
        .as_ref()
        .ok_or("boot_snapshot missing active_render_projection")?;
    assert_eq!(boot_proj.thread_id, th.id);
    assert_eq!(boot_proj.rows.len(), 2);
    assert!(boot.active_history_rev > 0);

    let req = bistre_protocol::ThreadSnapshotRequest {
        thread_id: th.id.clone(),
        node_window_limit: 80,
        show_thinking_cards: true,
        show_tool_cards: false,
        include_thread_summary: true,
        include_tree_outline: false,
        ..Default::default()
    };
    let snap = engine.load_thread_snapshot(req).await?;
    assert_eq!(snap.render_projection.thread_id, th.id);
    assert_eq!(snap.render_projection.rows.len(), 2);
    assert_eq!(
        snap.goal.as_ref().map(|g| g.objective.as_str()),
        Some("Ship snapshot")
    );
    assert_eq!(snap.pinned_node_ids, vec!["nonexistent".to_owned()]);
    assert!(snap.thread_summary.is_some());
    assert!(snap.tree_outline.is_none());
    let turn_steps = snap
        .render_projection
        .rows
        .get(1)
        .and_then(|r| r.turn.as_ref())
        .map(|t| t.steps.len());
    assert_eq!(turn_steps, Some(1));
    Ok(())
}

fn make_dag_msg(
    thread_id: &str,
    parents: Vec<NodeId>,
    role: NodeRole,
    content: &str,
    created_at_ms: i64,
) -> Result<DagNode, Box<dyn std::error::Error>> {
    Ok(DagNode::new(
        thread_id.to_owned(),
        parents,
        NodePayload::Message {
            role,
            content: content.to_owned(),
            provider_meta_json: None,
            sub_run_id: None,
            legacy_node_id: None,
        },
        created_at_ms,
    )?)
}

#[tokio::test]
async fn unfold_branch_replays_nested_folds_in_order() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine = crate::InProcessEngine::open(dir.path(), None)?;
    let th = engine
        .create_thread(
            None,
            "Unfold Nested".to_owned(),
            ThreadMode::Act,
            None,
            None,
        )
        .await?;

    let m1 = engine
        .storage
        .put_dag_node(make_dag_msg(
            &th.id,
            Vec::new(),
            NodeRole::User,
            "Turn 1",
            10,
        )?)?
        .id;
    let m2 = engine
        .storage
        .put_dag_node(make_dag_msg(
            &th.id,
            vec![m1],
            NodeRole::Assistant,
            "Reply 1",
            20,
        )?)?
        .id;
    let inner_fold = engine
        .storage
        .put_dag_node(DagNode::new(
            th.id.clone(),
            vec![m2],
            NodePayload::BranchFold {
                summary: "Inner summary".to_owned(),
                folded_branch_head: m2,
                folded_count: 2,
            },
            25,
        )?)?
        .id;
    let m3 = engine
        .storage
        .put_dag_node(make_dag_msg(
            &th.id,
            vec![inner_fold],
            NodeRole::User,
            "Turn 2",
            30,
        )?)?
        .id;
    let m4 = engine
        .storage
        .put_dag_node(make_dag_msg(
            &th.id,
            vec![m3],
            NodeRole::Assistant,
            "Reply 2",
            40,
        )?)?
        .id;
    let outer_fold = engine
        .storage
        .put_dag_node(DagNode::new(
            th.id.clone(),
            vec![m4],
            NodePayload::BranchFold {
                summary: "Outer summary".to_owned(),
                folded_branch_head: m4,
                folded_count: 4,
            },
            45,
        )?)?
        .id;

    let resp = engine
        .unfold_branch(UnfoldBranchRequest {
            thread_id: th.id.clone(),
            folded_branch_head: m4.to_hex().as_str().to_owned(),
            fold_node_id: Some(outer_fold.to_hex().as_str().to_owned()),
            show_thinking_cards: true,
            show_tool_cards: true,
        })
        .await?;

    let contents: Vec<&str> = resp.nodes.iter().map(|n| n.content.as_str()).collect();
    assert_eq!(contents, vec!["Turn 1", "Reply 1", "Turn 2", "Reply 2"]);
    let kinds: Vec<RenderRowKind> = resp.rows.iter().map(|r| r.kind).collect();
    assert_eq!(
        kinds,
        vec![
            RenderRowKind::UserMessage,
            RenderRowKind::AssistantTurn,
            RenderRowKind::UserMessage,
            RenderRowKind::AssistantTurn,
        ]
    );
    Ok(())
}

#[tokio::test]
async fn unfold_branch_rejects_invalid_and_mismatched_ids() -> Result<(), Box<dyn std::error::Error>>
{
    let dir = tempfile::tempdir()?;
    let engine = crate::InProcessEngine::open(dir.path(), None)?;
    let th = engine
        .create_thread(
            None,
            "Unfold Errors".to_owned(),
            ThreadMode::Act,
            None,
            None,
        )
        .await?;

    let bad_hex = engine
        .unfold_branch(UnfoldBranchRequest {
            thread_id: th.id.clone(),
            folded_branch_head: "not-hex".to_owned(),
            fold_node_id: None,
            show_thinking_cards: true,
            show_tool_cards: true,
        })
        .await;
    assert_eq!(
        bad_hex.as_ref().err().map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );

    let missing_head = engine
        .unfold_branch(UnfoldBranchRequest {
            thread_id: th.id.clone(),
            folded_branch_head: "b".repeat(64),
            fold_node_id: None,
            show_thinking_cards: true,
            show_tool_cards: true,
        })
        .await;
    assert_eq!(
        missing_head.as_ref().err().map(|e| e.key),
        Some(DiagnosticKey::StorageNotFound)
    );

    let m1 = engine
        .storage
        .put_dag_node(make_dag_msg(
            &th.id,
            Vec::new(),
            NodeRole::User,
            "Only",
            10,
        )?)?
        .id;
    let mismatch = engine
        .unfold_branch(UnfoldBranchRequest {
            thread_id: th.id.clone(),
            folded_branch_head: m1.to_hex().as_str().to_owned(),
            fold_node_id: Some(m1.to_hex().as_str().to_owned()),
            show_thinking_cards: true,
            show_tool_cards: true,
        })
        .await;
    assert_eq!(
        mismatch.as_ref().err().map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );
    Ok(())
}

fn put_dag_msg(
    engine: &crate::InProcessEngine,
    thread_id: &str,
    parents: Vec<NodeId>,
    role: NodeRole,
    content: &str,
    created_at_ms: i64,
) -> Result<NodeId, Box<dyn std::error::Error>> {
    Ok(engine
        .storage
        .put_dag_node(make_dag_msg(
            thread_id,
            parents,
            role,
            content,
            created_at_ms,
        )?)?
        .id)
}

fn put_dag_fold(
    engine: &crate::InProcessEngine,
    thread_id: &str,
    parents: Vec<NodeId>,
    summary: &str,
    folded_branch_head: NodeId,
    folded_count: u32,
    created_at_ms: i64,
) -> Result<NodeId, Box<dyn std::error::Error>> {
    let payload = NodePayload::BranchFold {
        summary: summary.to_owned(),
        folded_branch_head,
        folded_count,
    };
    Ok(engine
        .storage
        .put_dag_node(DagNode::new(
            thread_id.to_owned(),
            parents,
            payload,
            created_at_ms,
        )?)?
        .id)
}

#[tokio::test]
async fn unfold_branch_stops_at_preserved_fold_ancestor() -> Result<(), Box<dyn std::error::Error>>
{
    let dir = tempfile::tempdir()?;
    let engine = crate::InProcessEngine::open(dir.path(), None)?;
    let th = engine
        .create_thread(
            None,
            "Unfold Pinned Prefix".to_owned(),
            ThreadMode::Act,
            None,
            None,
        )
        .await?;

    let r0 = put_dag_msg(&engine, &th.id, Vec::new(), NodeRole::User, "Root turn", 10)?;
    let p1 = put_dag_msg(
        &engine,
        &th.id,
        vec![r0],
        NodeRole::Assistant,
        "Pinned prefix",
        20,
    )?;
    let m1 = put_dag_msg(
        &engine,
        &th.id,
        vec![p1],
        NodeRole::User,
        "Folded turn 1",
        30,
    )?;
    let m2 = put_dag_msg(
        &engine,
        &th.id,
        vec![m1],
        NodeRole::Assistant,
        "Folded reply 1",
        40,
    )?;
    let fold = put_dag_fold(
        &engine,
        &th.id,
        vec![p1, m2],
        "Pinned fold summary",
        m2,
        2,
        45,
    )?;

    let bounded = engine
        .unfold_branch(UnfoldBranchRequest {
            thread_id: th.id.clone(),
            folded_branch_head: m2.to_hex().as_str().to_owned(),
            fold_node_id: Some(fold.to_hex().as_str().to_owned()),
            show_thinking_cards: true,
            show_tool_cards: true,
        })
        .await?;
    let bounded_contents: Vec<&str> = bounded.nodes.iter().map(|n| n.content.as_str()).collect();
    assert_eq!(bounded_contents, vec!["Folded turn 1", "Folded reply 1"]);
    let bounded_kinds: Vec<RenderRowKind> = bounded.rows.iter().map(|r| r.kind).collect();
    assert_eq!(
        bounded_kinds,
        vec![RenderRowKind::UserMessage, RenderRowKind::AssistantTurn]
    );

    // Omitting fold_node_id preserves full-branch replay back to the thread root.
    let full = engine
        .unfold_branch(UnfoldBranchRequest {
            thread_id: th.id.clone(),
            folded_branch_head: m2.to_hex().as_str().to_owned(),
            fold_node_id: None,
            show_thinking_cards: true,
            show_tool_cards: true,
        })
        .await?;
    let full_contents: Vec<&str> = full.nodes.iter().map(|n| n.content.as_str()).collect();
    assert_eq!(
        full_contents,
        vec![
            "Root turn",
            "Pinned prefix",
            "Folded turn 1",
            "Folded reply 1"
        ]
    );
    Ok(())
}

#[tokio::test]
async fn unfold_branch_nested_fold_stops_at_outer_fold_ancestor()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine = crate::InProcessEngine::open(dir.path(), None)?;
    let th = engine
        .create_thread(
            None,
            "Unfold Nested Pinned".to_owned(),
            ThreadMode::Act,
            None,
            None,
        )
        .await?;

    let r0 = put_dag_msg(&engine, &th.id, Vec::new(), NodeRole::User, "Root", 10)?;
    let p1 = put_dag_msg(&engine, &th.id, vec![r0], NodeRole::Assistant, "Pinned", 20)?;
    let m1 = put_dag_msg(&engine, &th.id, vec![p1], NodeRole::User, "Turn 1", 30)?;
    let m2 = put_dag_msg(
        &engine,
        &th.id,
        vec![m1],
        NodeRole::Assistant,
        "Reply 1",
        40,
    )?;
    let inner_fold = put_dag_fold(&engine, &th.id, vec![p1, m2], "Inner", m2, 2, 45)?;
    let m3 = put_dag_msg(
        &engine,
        &th.id,
        vec![inner_fold],
        NodeRole::User,
        "Turn 2",
        50,
    )?;
    let m4 = put_dag_msg(
        &engine,
        &th.id,
        vec![m3],
        NodeRole::Assistant,
        "Reply 2",
        60,
    )?;
    let outer_fold = put_dag_fold(&engine, &th.id, vec![p1, m4], "Outer", m4, 4, 65)?;

    let resp = engine
        .unfold_branch(UnfoldBranchRequest {
            thread_id: th.id.clone(),
            folded_branch_head: m4.to_hex().as_str().to_owned(),
            fold_node_id: Some(outer_fold.to_hex().as_str().to_owned()),
            show_thinking_cards: true,
            show_tool_cards: true,
        })
        .await?;
    let contents: Vec<&str> = resp.nodes.iter().map(|n| n.content.as_str()).collect();
    assert_eq!(contents, vec!["Turn 1", "Reply 1", "Turn 2", "Reply 2"]);
    let kinds: Vec<RenderRowKind> = resp.rows.iter().map(|r| r.kind).collect();
    assert_eq!(
        kinds,
        vec![
            RenderRowKind::UserMessage,
            RenderRowKind::AssistantTurn,
            RenderRowKind::UserMessage,
            RenderRowKind::AssistantTurn,
        ]
    );
    Ok(())
}
