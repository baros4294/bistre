use std::collections::BTreeMap;

use bistre_protocol::{
    DagNode, NodePayload, NodeRole, RenderProjectionRequest, RenderRowKind, RenderStepKind,
    ThreadMode,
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
