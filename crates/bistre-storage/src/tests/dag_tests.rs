//! SQLite Content-Addressed Node DAG persistence, branch folding,
//! idempotency, and automated storage schema silo guard tests.

use bistre_protocol::{
    DagNode, DiagnosticKey, NodeId, NodeKind, NodePayload, NodeRole, ThreadMode,
};
use tempfile::tempdir;

use crate::{StorageHandle, query_all};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn msg_payload(role: NodeRole, content: &str) -> NodePayload {
    NodePayload::Message {
        role,
        content: content.to_owned(),
        provider_meta_json: None,
        sub_run_id: None,
        legacy_node_id: None,
    }
}

#[test]
fn dag_persists_deduplicates_branches_refs() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("dag_ops.sqlite"))?;
    let thread = storage.create_thread(None, "DAG Ops", ThreadMode::Act, None, None)?;

    let root = DagNode::new(
        thread.id.clone(),
        vec![],
        msg_payload(NodeRole::User, "q"),
        10,
    )?;
    storage.put_dag_node(root.clone())?;
    storage.put_dag_node(root.clone())?;
    assert_eq!(storage.list_dag_nodes(&thread.id, None)?.len(), 1);

    let a = DagNode::new(
        thread.id.clone(),
        vec![root.id.clone()],
        msg_payload(NodeRole::Assistant, "branch a"),
        20,
    )?;
    let b = DagNode::new(
        thread.id.clone(),
        vec![root.id.clone()],
        msg_payload(NodeRole::Assistant, "branch b"),
        30,
    )?;
    let fold = DagNode::new(
        thread.id.clone(),
        vec![a.id.clone(), b.id.clone()],
        NodePayload::BranchFold {
            summary: "merged".to_owned(),
            folded_branch_head: b.id.clone(),
            folded_count: 1,
        },
        40,
    )?;
    storage.put_dag_node(a.clone())?;
    storage.put_dag_node(b.clone())?;
    storage.put_dag_node(fold.clone())?;

    storage.set_dag_ref(thread.id.clone(), "main".to_owned(), fold.id.clone())?;
    storage.set_dag_ref(thread.id.clone(), "branch-a".to_owned(), a.id.clone())?;

    assert_eq!(
        storage
            .get_dag_ref(&thread.id, "main")?
            .map(|r| r.head_node_id),
        Some(fold.id.clone())
    );
    assert_eq!(storage.list_dag_refs(&thread.id)?.len(), 2);
    assert_eq!(
        storage
            .get_dag_node(&thread.id, &fold.id)?
            .map(|n| n.parents.len()),
        Some(2)
    );
    assert_eq!(
        storage
            .list_dag_nodes(&thread.id, Some(NodeKind::BranchFold))?
            .len(),
        1
    );
    let walk = storage.walk_dag_branch(&thread.id, &fold.id)?;
    assert_eq!(walk.len(), 3);
    assert_eq!(walk.first().map(|n| &n.id), Some(&root.id));
    assert_eq!(walk.last().map(|n| &n.id), Some(&fold.id));
    Ok(())
}

#[test]
fn dag_rejects_tampered_missing_cross_thread() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("dag_reject.sqlite"))?;
    let t1 = storage.create_thread(None, "T1", ThreadMode::Act, None, None)?;
    let t2 = storage.create_thread(None, "T2", ThreadMode::Act, None, None)?;

    let root = DagNode::new(t1.id.clone(), vec![], msg_payload(NodeRole::User, "hi"), 1)?;
    storage.put_dag_node(root.clone())?;

    let mut tampered = root.clone();
    tampered.payload = msg_payload(NodeRole::User, "tampered");
    assert_eq!(
        storage.put_dag_node(tampered).err().map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );

    let missing_id = NodeId::parse(&"a".repeat(64))?;
    let orphan = DagNode::new(
        t1.id.clone(),
        vec![missing_id],
        msg_payload(NodeRole::Assistant, "orphan"),
        2,
    )?;
    assert_eq!(
        storage.put_dag_node(orphan).err().map(|e| e.key),
        Some(DiagnosticKey::StorageNotFound)
    );

    let cross = DagNode::new(
        t2.id.clone(),
        vec![root.id.clone()],
        msg_payload(NodeRole::Assistant, "cross"),
        3,
    )?;
    assert_eq!(
        storage.put_dag_node(cross).err().map(|e| e.key),
        Some(DiagnosticKey::StorageParentThreadMismatch)
    );

    assert_eq!(
        storage
            .set_dag_ref(t1.id.clone(), "   ".to_owned(), root.id)
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );
    assert_eq!(storage.list_dag_nodes(&t1.id, None)?.len(), 1);
    assert_eq!(storage.list_dag_nodes(&t2.id, None)?.len(), 0);
    Ok(())
}

#[test]
fn live_append_node_mirrors_into_dag() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("dag_mirror.sqlite"))?;
    let thread = storage.create_thread(None, "Mirror", ThreadMode::Act, None, None)?;

    let u = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "hello".to_owned(),
        None,
    )?;
    let a = storage.append_node(
        thread.id.clone(),
        Some(u.id.clone()),
        NodeRole::Assistant,
        "world".to_owned(),
        None,
    )?;

    let dag_nodes = storage.list_dag_nodes(&thread.id, Some(NodeKind::Message))?;
    assert_eq!(dag_nodes.len(), 2);
    let head_ref = storage
        .get_dag_ref(&thread.id, "main")?
        .ok_or("expected main ref after append_node")?;
    let leaf = dag_nodes.last().ok_or("expected mirrored assistant node")?;
    assert_eq!(head_ref.head_node_id, leaf.id);
    assert_eq!(leaf.parents.len(), 1);
    assert_eq!(leaf.id.as_str(), a.id.as_str());

    storage.delete_thread(thread.id.clone())?;
    assert_eq!(storage.list_dag_nodes(&thread.id, None)?.len(), 0);
    assert_eq!(storage.list_dag_refs(&thread.id)?.len(), 0);
    Ok(())
}

/// Automated Storage Schema Silo Guard: locks the closed allowlist of SQLite tables so
/// no new ad-hoc fragmented storage silo table can be added bypassing the Node DAG.
#[test]
fn storage_schema_silo_guard() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("silo_guard.sqlite"))?;
    let conn = storage.open_reader()?;
    let tables: Vec<String> = query_all(
        &conn,
        "SELECT name FROM sqlite_master
         WHERE type = 'table'
           AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\'
           AND name NOT LIKE '%\\_fts%' ESCAPE '\\'
         ORDER BY name ASC",
        [],
        |row| row.get(0),
    )?;
    let expected = vec![
        "agent_run_chunks",
        "agent_runs",
        "assistants",
        "attachments",
        "background_tasks",
        "cron_jobs",
        "dag_edges",
        "dag_refs",
        "drafts",
        "engine_events_log",
        "kv_meta",
        "memory_entries",
        "nodes",
        "ota_state",
        "pending_remote_deletions",
        "prompt_templates",
        "providers",
        "run_steps",
        "steering_queue",
        "subagent_mailbox",
        "subagent_transcript_nodes",
        "threads",
        "todo_items",
        "tool_execution_intents",
        "wallet_ledger",
        "workspace_checkpoints",
    ];
    assert_eq!(
        tables, expected,
        "Unapproved SQLite silo table detected; add new state as a NodePayload variant in the Content-Addressed Node DAG instead of creating a new table."
    );
    Ok(())
}

#[test]
fn persist_branch_fold_roundtrip_unfolds_losslessly() -> TestResult {
    use bistre_protocol::dag::{
        FoldBranchRequest, FoldBudget, FoldOutcome, default_dag_node_tokens,
        deterministic_fold_summary, fold_branch_in_dag, project_folded_context, unfold_branch,
    };

    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("fold_roundtrip.sqlite"))?;
    let thread = storage.create_thread(None, "Fold", ThreadMode::Act, None, None)?;
    let mut parent = None;
    for i in 0..8 {
        let role = if i % 2 == 0 {
            NodeRole::User
        } else {
            NodeRole::Assistant
        };
        let n = storage.append_node(
            thread.id.clone(),
            parent,
            role,
            format!("msg-{i}: {}", "data ".repeat(30)),
            None,
        )?;
        parent = Some(n.id);
    }

    let mut dag = storage.load_thread_dag(&thread.id)?;
    let main_head = dag
        .get_ref(&thread.id, "main")
        .ok_or("missing main ref")?
        .head_node_id
        .clone();
    let req = FoldBranchRequest {
        thread_id: &thread.id,
        head_id: &main_head,
        budget: FoldBudget::with_recent(220, 100, 2),
        pinned_start: None,
        ref_name: Some("folded"),
        created_at_ms: 500,
    };
    let FoldOutcome::Folded {
        fold_node,
        reanchored_tail,
        ..
    } = fold_branch_in_dag(
        &mut dag,
        &req,
        deterministic_fold_summary,
        &default_dag_node_tokens,
    )?
    else {
        return Err("expected branch fold".into());
    };
    let persisted_head =
        storage.persist_branch_fold(&fold_node, &reanchored_tail, &[], Some("folded"))?;

    let reloaded = storage.load_thread_dag(&thread.id)?;
    let folded_ref = reloaded
        .get_ref(&thread.id, "folded")
        .ok_or("missing folded ref")?;
    assert_eq!(folded_ref.head_node_id, persisted_head);
    let projected = project_folded_context(&reloaded, &persisted_head)?;
    assert_eq!(
        projected.first().map(|n| n.kind),
        Some(NodeKind::BranchFold)
    );
    let unfolded = unfold_branch(&reloaded, &persisted_head)?;
    assert_eq!(unfolded.len(), 8);

    storage.delete_dag_ref(&thread.id, "folded")?;
    assert!(storage.get_dag_ref(&thread.id, "folded")?.is_none());
    Ok(())
}

#[test]
fn walk_dag_branch_matches_in_memory_linear_branch_with_siblings() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("dag_walk.sqlite"))?;
    let thread = storage.create_thread(None, "Walk", ThreadMode::Act, None, None)?;
    let root = DagNode::new(
        thread.id.clone(),
        vec![],
        msg_payload(NodeRole::User, "r"),
        1,
    )?;
    storage.put_dag_node(root.clone())?;

    let mut target_head = root.id.clone();
    for i in 0..8_i64 {
        let node = DagNode::new(
            thread.id.clone(),
            vec![target_head],
            msg_payload(NodeRole::Assistant, &format!("main-{i}")),
            10 + i,
        )?;
        target_head = node.id.clone();
        storage.put_dag_node(node)?;
    }
    // Add unrelated sibling branches off root that walk_dag_branch must ignore.
    let mut side_head = root.id.clone();
    for i in 0..20_i64 {
        let node = DagNode::new(
            thread.id.clone(),
            vec![side_head],
            msg_payload(NodeRole::Assistant, &format!("side-{i}")),
            100 + i,
        )?;
        side_head = node.id.clone();
        storage.put_dag_node(node)?;
    }
    let fold = DagNode::new(
        thread.id.clone(),
        vec![target_head, side_head],
        NodePayload::BranchFold {
            summary: "folded side".to_owned(),
            folded_branch_head: root.id.clone(),
            folded_count: 20,
        },
        200,
    )?;
    storage.put_dag_node(fold.clone())?;

    let walked = storage.walk_dag_branch(&thread.id, &fold.id)?;
    let expected: Vec<DagNode> = storage
        .load_thread_dag(&thread.id)?
        .linear_branch(&fold.id)?
        .into_iter()
        .cloned()
        .collect();
    assert_eq!(walked, expected);
    assert_eq!(walked.len(), 10);
    assert_eq!(walked.last().map(|n| n.parents.len()), Some(2));

    let missing = NodeId::parse(&"f".repeat(64))?;
    assert_eq!(
        storage
            .walk_dag_branch(&thread.id, &missing)
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::StorageNotFound)
    );
    Ok(())
}

#[test]
fn tampered_branch_fold_hash_fails_load_closed() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("tampered_fold.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let thread = storage.create_thread(None, "Tamper", ThreadMode::Act, None, None)?;
    let u = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "hello".to_owned(),
        None,
    )?;
    let head = NodeId::parse(&u.id)?;
    let fold = DagNode::new(
        thread.id.clone(),
        vec![head.clone()],
        NodePayload::BranchFold {
            summary: "[Folded 1 nodes]".to_owned(),
            folded_branch_head: head,
            folded_count: 1,
        },
        10,
    )?;
    let fold_id = fold.id.as_str().to_owned();
    storage.persist_branch_fold(&fold, &[], &[], Some("folded"))?;

    let conn = rusqlite::Connection::open(&db_path)?;
    conn.execute(
        "UPDATE nodes SET payload_json = replace(payload_json, '[Folded', '[Tampered') WHERE id = ?1",
        [&fold_id],
    )?;

    let err = storage
        .load_thread_dag(&thread.id)
        .err()
        .ok_or("expected fail-closed hash mismatch")?;
    assert_eq!(err.key, DiagnosticKey::InvalidInput);
    assert_eq!(err.detail_code.as_deref(), Some("dag_node_id_mismatch"));
    Ok(())
}

#[test]
fn persist_branch_fold_remaps_side_tables_pins() -> TestResult {
    use bistre_protocol::CreateTodoInput;

    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("fold_remap.sqlite"))?;
    let thread = storage.create_thread(None, "FoldRemap", ThreadMode::Act, None, None)?;
    let n1 = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "old-1".to_owned(),
        None,
    )?;
    let n2 = storage.append_node(
        thread.id.clone(),
        Some(n1.id.clone()),
        NodeRole::Assistant,
        "tail-1".to_owned(),
        None,
    )?;

    let att_id = super::seed_attachment_row(
        &storage,
        &thread.id,
        Some(&n2.id),
        "abc",
        "blobs/note.txt",
        "hello",
    )?;
    let todo = storage.create_todo(CreateTodoInput {
        thread_id: thread.id.clone(),
        title: "Track tail".to_owned(),
        created_at_node_id: Some(n2.id.clone()),
        completed_at_node_id: Some(n2.id.clone()),
        ..CreateTodoInput::default()
    })?;
    storage.save_workspace_checkpoint(
        thread.id.clone(),
        None,
        Some(n2.id.clone()),
        "src/lib.rs".to_owned(),
        "b0".to_owned(),
        "b1".to_owned(),
        b"old".to_vec(),
    )?;
    storage.set_kv_meta(
        format!("thread_pinned_nodes:{}", thread.id),
        serde_json::json!([n2.id]).to_string(),
    )?;

    let old_n1 = NodeId::parse(&n1.id)?;
    let old_n2 = NodeId::parse(&n2.id)?;
    let fold = DagNode::new(
        thread.id.clone(),
        vec![old_n1.clone()],
        NodePayload::BranchFold {
            summary: "[Folded 1 nodes]".to_owned(),
            folded_branch_head: old_n1,
            folded_count: 1,
        },
        100,
    )?;
    let new_n2 = DagNode::new(
        thread.id.clone(),
        vec![fold.id.clone()],
        msg_payload(NodeRole::Assistant, "tail-1"),
        200,
    )?;
    let new_n2_id = new_n2.id.clone();
    storage.persist_branch_fold(
        &fold,
        &[new_n2],
        &[(old_n2, new_n2_id.clone())],
        Some("folded"),
    )?;

    let atts = super::list_attachment_nodes(&storage, &thread.id)?;
    assert_eq!(
        atts.iter()
            .find(|(id, _)| id == &att_id)
            .and_then(|(_, nid)| nid.as_deref()),
        Some(new_n2_id.as_str())
    );
    let todos = storage.list_todos(&thread.id)?;
    let got_todo = todos
        .iter()
        .find(|t| t.id == todo.id)
        .ok_or("missing todo")?;
    assert_eq!(
        got_todo.created_at_node_id.as_deref(),
        Some(new_n2_id.as_str())
    );
    assert_eq!(
        got_todo.completed_at_node_id.as_deref(),
        Some(new_n2_id.as_str())
    );
    let cps = storage.list_checkpoints_metadata(&thread.id, 10)?;
    assert_eq!(
        cps.first().and_then(|c| c.node_id.as_deref()),
        Some(new_n2_id.as_str())
    );
    let pinned = storage.list_pinned_nodes(&thread.id)?;
    assert_eq!(pinned.len(), 1);
    assert_eq!(
        pinned.first().map(|n| n.id.as_str()),
        Some(new_n2_id.as_str())
    );
    Ok(())
}
