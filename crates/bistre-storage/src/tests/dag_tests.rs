//! SQLite Content-Addressed Node DAG persistence, v24-to-v25 migration round-trip,
//! idempotency, and automated storage schema silo guard tests.

use bistre_protocol::{
    DagNode, DiagnosticKey, NodeId, NodeKind, NodePayload, NodeRole, PlanScope, ThreadMode,
};
use rusqlite::Connection;
use tempfile::tempdir;

use crate::durability::{open_writer_connection, verify_db_integrity};
use crate::{CURRENT_SCHEMA_VERSION, StorageHandle, query_all};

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

fn seed_v24_silos(conn: &Connection) -> TestResult {
    conn.execute_batch(
        "INSERT OR IGNORE INTO workspaces (id, name, root_path, created_at_ms)
           VALUES ('ws-mig', 'Legacy Workspace', NULL, 100);
         INSERT INTO threads (id, workspace_id, title, mode, active_head_node_id, created_at_ms, updated_at_ms)
           VALUES ('t-mig', 'ws-mig', 'Legacy Thread', 'act', 'm-branch-a', 100, 900);
         INSERT INTO nodes (id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms)
           VALUES
             ('m-root', 't-mig', NULL, 'user', 'root prompt', NULL, 100),
             ('m-branch-a', 't-mig', 'm-root', 'assistant', 'branch a reply', '{\"model\":\"m1\"}', 200),
             ('m-branch-b', 't-mig', 'm-root', 'assistant', 'branch b reply', NULL, 250);
         INSERT INTO agent_runs (id, thread_id, root_node_id, status, last_heartbeat_ms, created_at_ms, updated_at_ms)
           VALUES
             ('run-1', 't-mig', 'm-root', 'completed', 400, 100, 400),
             ('sub-1', 't-mig', 'm-root', 'completed', 310, 300, 310);
         INSERT INTO subagent_transcript_nodes (id, sub_run_id, thread_id, role, content, provider_meta_json, created_at_ms)
           VALUES
             ('sub-n1', 'sub-1', 't-mig', 'user', 'subtask prompt', NULL, 300),
             ('sub-n2', 'sub-1', 't-mig', 'assistant', 'subtask result', NULL, 310);
         INSERT INTO workspace_checkpoints (id, thread_id, run_id, node_id, file_path, before_blake3, after_blake3, pre_image_blob, created_at_ms)
           VALUES ('chk-1', 't-mig', 'run-1', 'm-branch-a', 'src/lib.rs', 'aa11', 'bb22', X'deadbeef', 320);
         INSERT INTO run_steps (id, run_id, step_index, kind, tool_name, risk_tier, idempotency_key, status, input_json, output_json, duration_ms, created_at_ms, completed_at_ms)
           VALUES
             ('step-0', 'run-1', 0, 'tool', 'read_file', 0, 'ik-0', 'ok', '{\"p\":\"a\"}', '{\"ok\":true}', 12, 330, 342),
             ('step-1', 'run-1', 1, 'tool', 'write_file', 2, 'ik-1', 'ok', '{\"p\":\"b\"}', '{\"ok\":true}', 18, 350, 368);
         INSERT INTO attachments (id, thread_id, node_id, kind, filename, mime_type, byte_len, sha256, storage_rel_path, extracted_text, created_at_ms)
           VALUES ('att-1', 't-mig', 'm-root', 'file', 'notes.txt', 'text/plain', 11, 'sha256hex', 'rel/notes.txt', 'hello notes', 150);
         INSERT INTO kv_meta (key, value)
           VALUES
             ('thread_goal:t-mig', '{\"goal\":\"Ship DAG\"}'),
             ('thread_todos:t-mig', '[{\"item\":\"Verify\"}]'),
             ('thread_spend_limit:t-mig', '500');
         INSERT INTO drafts (thread_id, text, updated_at_ms)
           VALUES ('t-mig', 'wip draft text', 850);",
    )?;
    Ok(())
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
    assert_eq!(leaf.payload.legacy_id(), Some(a.id.as_str()));

    storage.delete_thread(thread.id.clone())?;
    assert_eq!(storage.list_dag_nodes(&thread.id, None)?.len(), 0);
    assert_eq!(storage.list_dag_refs(&thread.id)?.len(), 0);
    Ok(())
}

#[test]
fn v24_v25_migration_round_trip_idempotent() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("upgrade_v24.sqlite");
    {
        let init = StorageHandle::open(&db_path)?;
        init.shutdown()?;
    }
    {
        let conn = open_writer_connection(&db_path, false)?;
        conn.execute_batch(
            "DROP TABLE dag_refs;
             DROP TABLE dag_edges;
             DROP TABLE dag_nodes;",
        )?;
        conn.pragma_update(None, "user_version", 24_u32)?;
        seed_v24_silos(&conn)?;
    }

    let storage = StorageHandle::open(&db_path)?;
    assert_eq!(storage.health()?.schema_version, CURRENT_SCHEMA_VERSION);
    let reader = storage.open_reader()?;
    verify_db_integrity(&reader, &db_path)?;
    drop(reader);

    let msgs = storage.list_dag_nodes("t-mig", Some(NodeKind::Message))?;
    let diffs = storage.list_dag_nodes("t-mig", Some(NodeKind::Diff))?;
    let tools = storage.list_dag_nodes("t-mig", Some(NodeKind::ToolCall))?;
    let artifacts = storage.list_dag_nodes("t-mig", Some(NodeKind::Artifact))?;
    let plans = storage.list_dag_nodes("t-mig", Some(NodeKind::Plan))?;
    let meta = storage.list_dag_nodes("t-mig", Some(NodeKind::SessionMeta))?;

    assert_eq!(msgs.len(), 5);
    assert_eq!(diffs.len(), 1);
    assert_eq!(tools.len(), 2);
    assert_eq!(artifacts.len(), 1);
    assert_eq!(plans.len(), 2);
    assert_eq!(meta.len(), 2);

    let main_ref = storage
        .get_dag_ref("t-mig", "main")?
        .ok_or("missing main ref")?;
    let main_walk = storage.walk_dag_branch("t-mig", &main_ref.head_node_id)?;
    assert_eq!(main_walk.len(), 2);
    let sub_ref = storage
        .get_dag_ref("t-mig", "subagent/sub-1")?
        .ok_or("missing subagent ref")?;
    assert_eq!(
        storage
            .walk_dag_branch("t-mig", &sub_ref.head_node_id)?
            .len(),
        2
    );

    let diff_node = diffs.first().ok_or("missing diff node")?;
    assert_eq!(diff_node.parents, vec![main_ref.head_node_id]);
    assert!(matches!(
        &diff_node.payload,
        NodePayload::Diff { file_path, pre_image_hex, .. }
            if file_path == "src/lib.rs" && pre_image_hex == "deadbeef"
    ));
    assert!(plans.iter().any(|p| matches!(
        &p.payload,
        NodePayload::Plan {
            scope: PlanScope::Goal,
            ..
        }
    )));

    let before_ids: Vec<NodeId> = storage
        .list_dag_nodes("t-mig", None)?
        .into_iter()
        .map(|n| n.id)
        .collect();
    let rerun = storage.migrate_legacy_silos_to_dag()?;
    assert_eq!(rerun.total_nodes(), 0);
    let after_ids: Vec<NodeId> = storage
        .list_dag_nodes("t-mig", None)?
        .into_iter()
        .map(|n| n.id)
        .collect();
    assert_eq!(before_ids, after_ids);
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
        "dag_nodes",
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
        "tool_execution_intents",
        "wallet_ledger",
        "workspace_checkpoints",
        "workspaces",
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
        storage.persist_branch_fold(&fold_node, &reanchored_tail, Some("folded"))?;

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
