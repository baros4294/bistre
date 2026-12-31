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
        vec![root.id],
        msg_payload(NodeRole::Assistant, "branch a"),
        20,
    )?;
    let b = DagNode::new(
        thread.id.clone(),
        vec![root.id],
        msg_payload(NodeRole::Assistant, "branch b"),
        30,
    )?;
    let fold = DagNode::new(
        thread.id.clone(),
        vec![a.id, b.id],
        NodePayload::BranchFold {
            summary: "merged".to_owned(),
            folded_branch_head: b.id,
            folded_count: 1,
        },
        40,
    )?;
    storage.put_dag_node(a.clone())?;
    storage.put_dag_node(b.clone())?;
    storage.put_dag_node(fold.clone())?;

    storage.set_dag_ref(thread.id.clone(), "main".to_owned(), fold.id)?;
    storage.set_dag_ref(thread.id.clone(), "branch-a".to_owned(), a.id)?;

    assert_eq!(
        storage
            .get_dag_ref(&thread.id, "main")?
            .map(|r| r.head_node_id),
        Some(fold.id)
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
    tampered.payload = std::sync::Arc::new(msg_payload(NodeRole::User, "tampered"));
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
        vec![root.id],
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
    assert_eq!(leaf.id.to_hex().as_str(), a.id.as_str());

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
        .head_node_id;
    let req = FoldBranchRequest {
        thread_id: &thread.id,
        head_id: &main_head,
        budget: FoldBudget::with_recent(220, 100, 2),
        pinned_start: None,
        ref_name: None,
        created_at_ms: 500,
    };
    let FoldOutcome::Folded {
        fold_node_id,
        reanchored_tail_ids,
        ..
    } = fold_branch_in_dag(
        &mut dag,
        &req,
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?
    else {
        return Err("expected branch fold".into());
    };
    let fold_node = dag.get(&fold_node_id).ok_or("missing fold node")?;
    let mut reanchored_tail = Vec::with_capacity(reanchored_tail_ids.len());
    for &(_, new_id) in &reanchored_tail_ids {
        reanchored_tail.push(dag.get(&new_id).ok_or("missing tail node")?.clone());
    }
    let persisted_head = storage.persist_branch_fold(
        &main_head,
        fold_node,
        &reanchored_tail,
        &reanchored_tail_ids,
    )?;

    let reloaded = storage.load_thread_dag(&thread.id)?;
    let main_ref = reloaded
        .get_ref(&thread.id, "main")
        .ok_or("missing main ref")?;
    assert_eq!(main_ref.head_node_id, persisted_head);
    assert!(reloaded.get_ref(&thread.id, "folded").is_none());
    let persisted_hex = persisted_head.to_hex();
    assert_eq!(
        storage
            .get_thread(&thread.id)?
            .and_then(|t| t.active_head_node_id)
            .as_deref(),
        Some(persisted_hex.as_str())
    );
    let projected = project_folded_context(&reloaded, &persisted_head)?;
    assert_eq!(
        projected.first().map(|n| n.kind),
        Some(NodeKind::BranchFold)
    );
    let unfolded = unfold_branch(&reloaded, &persisted_head)?;
    assert_eq!(unfolded.len(), 8);

    storage.set_dag_ref(thread.id.clone(), "temp".to_owned(), persisted_head)?;
    storage.delete_dag_ref(&thread.id, "temp")?;
    assert!(storage.get_dag_ref(&thread.id, "temp")?.is_none());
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

    let mut target_head = root.id;
    for i in 0..8_i64 {
        let node = DagNode::new(
            thread.id.clone(),
            vec![target_head],
            msg_payload(NodeRole::Assistant, &format!("main-{i}")),
            10 + i,
        )?;
        target_head = node.id;
        storage.put_dag_node(node)?;
    }
    // Add unrelated sibling branches off root that walk_dag_branch must ignore.
    let mut side_head = root.id;
    for i in 0..20_i64 {
        let node = DagNode::new(
            thread.id.clone(),
            vec![side_head],
            msg_payload(NodeRole::Assistant, &format!("side-{i}")),
            100 + i,
        )?;
        side_head = node.id;
        storage.put_dag_node(node)?;
    }
    let fold = DagNode::new(
        thread.id.clone(),
        vec![target_head, side_head],
        NodePayload::BranchFold {
            summary: "folded side".to_owned(),
            folded_branch_head: root.id,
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
        vec![head],
        NodePayload::BranchFold {
            summary: "[Folded 1 nodes]".to_owned(),
            folded_branch_head: head,
            folded_count: 1,
        },
        10,
    )?;
    let fold_id = fold.id.to_hex().as_str().to_owned();
    storage.persist_branch_fold(&head, &fold, &[], &[])?;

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
        vec![old_n1],
        NodePayload::BranchFold {
            summary: "[Folded 1 nodes]".to_owned(),
            folded_branch_head: old_n1,
            folded_count: 1,
        },
        100,
    )?;
    let new_n2 = DagNode::new(
        thread.id.clone(),
        vec![fold.id],
        msg_payload(NodeRole::Assistant, "tail-1"),
        200,
    )?;
    let new_n2_id = new_n2.id;
    let new_n2_hex = new_n2_id.to_hex();
    storage.persist_branch_fold(&old_n2, &fold, &[new_n2], &[(old_n2, new_n2_id)])?;

    let atts = super::list_attachment_nodes(&storage, &thread.id)?;
    assert_eq!(
        atts.iter()
            .find(|(id, _)| id == &att_id)
            .and_then(|(_, nid)| nid.as_deref()),
        Some(new_n2_hex.as_str())
    );
    let todos = storage.list_todos(&thread.id)?;
    let got_todo = todos
        .iter()
        .find(|t| t.id == todo.id)
        .ok_or("missing todo")?;
    assert_eq!(
        got_todo.created_at_node_id.as_deref(),
        Some(new_n2_hex.as_str())
    );
    assert_eq!(
        got_todo.completed_at_node_id.as_deref(),
        Some(new_n2_hex.as_str())
    );
    let cps = storage.list_checkpoints_metadata(&thread.id, 10)?;
    assert_eq!(
        cps.first().and_then(|c| c.node_id.as_deref()),
        Some(new_n2_hex.as_str())
    );
    let pinned = storage.list_pinned_nodes(&thread.id)?;
    assert_eq!(pinned.len(), 1);
    assert_eq!(
        pinned.first().map(|n| n.id.as_str()),
        Some(new_n2_hex.as_str())
    );
    Ok(())
}

fn verify_dag_read_snapshot(
    storage: &StorageHandle,
    thread_id: &str,
) -> bistre_protocol::BistreResult<()> {
    let _dag = storage.load_thread_dag(thread_id)?;
    let listed = storage.list_dag_nodes(thread_id, None)?;
    for node in &listed {
        node.verify_id()?;
    }
    if let Some(last) = listed.last()
        && let Some(fetched) = storage.get_dag_node(thread_id, &last.id)?
    {
        fetched.verify_id()?;
    }
    Ok(())
}

fn verify_fork_outcome(
    storage: &StorageHandle,
    outcome: bistre_protocol::BistreResult<bistre_protocol::ThreadSummary>,
) -> bistre_protocol::BistreResult<bool> {
    match outcome {
        Ok(forked) => {
            let dag = storage.load_thread_dag(&forked.id)?;
            assert!(!dag.is_empty());
            let listed = storage.list_dag_nodes(&forked.id, None)?;
            for node in &listed {
                node.verify_id()?;
            }
            Ok(true)
        }
        Err(err) if err.key == DiagnosticKey::StorageNotFound => Ok(false),
        Err(err) => Err(err),
    }
}

#[test]
fn concurrent_wal_dag_reads_stay_consistent() -> TestResult {
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::{Arc, Mutex};

    let dir = tempdir()?;
    let storage = Arc::new(StorageHandle::open(
        dir.path().join("wal_dag_stress.sqlite"),
    )?);
    let thread = storage.create_thread(None, "WalStress", ThreadMode::Act, None, None)?;
    let root = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "root".to_owned(),
        None,
    )?;
    let latest_leaf = Arc::new(Mutex::new(root.id.clone()));
    let done = Arc::new(AtomicBool::new(false));

    let reader_handle = {
        let s = Arc::clone(&storage);
        let tid = thread.id.clone();
        let d = Arc::clone(&done);
        std::thread::spawn(move || -> bistre_protocol::BistreResult<usize> {
            let mut reads = 0_usize;
            while !d.load(Ordering::Acquire) || reads < 20 {
                verify_dag_read_snapshot(&s, &tid)?;
                reads += 1;
            }
            Ok(reads)
        })
    };

    let forker_handle = {
        let s = Arc::clone(&storage);
        let tid = thread.id.clone();
        let leaf_ref = Arc::clone(&latest_leaf);
        let d = Arc::clone(&done);
        std::thread::spawn(move || -> bistre_protocol::BistreResult<usize> {
            let mut forks = 0_usize;
            while !d.load(Ordering::Acquire) || forks < 10 {
                let target = bistre_protocol::lock_or_recover(&leaf_ref, "latest_leaf").clone();
                verify_fork_outcome(&s, s.fork_thread(&tid, &target, &[]))?;
                forks += 1;
            }
            Ok(forks)
        })
    };

    let mut head = root.id;
    let mut deletable = Vec::new();
    for step in 0..40_usize {
        let u = storage.append_node(
            thread.id.clone(),
            Some(head),
            NodeRole::User,
            format!("u-{step}"),
            None,
        )?;
        let a = storage.append_node(
            thread.id.clone(),
            Some(u.id.clone()),
            NodeRole::Assistant,
            format!("a-{step}"),
            None,
        )?;
        deletable.push(u.id);
        head = a.id.clone();
        *bistre_protocol::lock_or_recover(&latest_leaf, "latest_leaf") = a.id;
        if deletable.len() > 2 {
            let victim = deletable.remove(0);
            if let Err(err) = storage.delete_node(thread.id.clone(), victim) {
                assert_eq!(err.key, DiagnosticKey::StorageNotFound);
            }
            if let Some(current_head) = storage.get_dag_ref(&thread.id, "main")? {
                head = current_head.head_node_id.to_hex().as_str().to_owned();
                *bistre_protocol::lock_or_recover(&latest_leaf, "latest_leaf") = head.clone();
            }
        }
    }
    done.store(true, Ordering::Release);

    let read_count = reader_handle
        .join()
        .map_err(|_| "reader thread panicked")??;
    let fork_count = forker_handle
        .join()
        .map_err(|_| "forker thread panicked")??;
    assert!(read_count >= 20);
    assert!(fork_count >= 10);
    Ok(())
}

#[test]
fn concurrent_fork_delete_never_resurrects_nodes() -> TestResult {
    use std::sync::{Arc, Barrier};

    let dir = tempdir()?;
    let storage = Arc::new(StorageHandle::open(
        dir.path().join("fork_delete_race.sqlite"),
    )?);

    for round in 0..25_usize {
        let thread = storage.create_thread(None, "Race", ThreadMode::Act, None, None)?;
        let n1 = storage.append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            format!("root-{round}"),
            None,
        )?;
        let n2 = storage.append_node(
            thread.id.clone(),
            Some(n1.id),
            NodeRole::Assistant,
            format!("mid-{round}"),
            None,
        )?;
        let n3 = storage.append_node(
            thread.id.clone(),
            Some(n2.id.clone()),
            NodeRole::User,
            format!("leaf-{round}"),
            None,
        )?;

        let barrier = Arc::new(Barrier::new(2));
        let deleter = {
            let s = Arc::clone(&storage);
            let tid = thread.id.clone();
            let mid_id = n2.id.clone();
            let b = Arc::clone(&barrier);
            std::thread::spawn(move || {
                b.wait();
                s.delete_node(tid, mid_id)
            })
        };
        barrier.wait();
        let fork_res = storage.fork_thread(&thread.id, &n3.id, &[]);
        deleter.join().map_err(|_| "deleter thread panicked")??;

        match fork_res {
            Ok(forked) => {
                let dag = storage.load_thread_dag(&forked.id)?;
                assert_eq!(dag.len(), 3);
                for node in storage.list_dag_nodes(&forked.id, None)? {
                    node.verify_id()?;
                }
            }
            Err(err) => assert_eq!(err.key, DiagnosticKey::StorageNotFound),
        }

        let after_err = storage
            .fork_thread(&thread.id, &n3.id, &[])
            .err()
            .ok_or("expected StorageNotFound after delete_node completed")?;
        assert_eq!(after_err.key, DiagnosticKey::StorageNotFound);
    }
    Ok(())
}

struct FoldSideTableSeed {
    tid: String,
    old_n1: NodeId,
    old_n2: NodeId,
    att_id: String,
    todo_id: String,
    fold: DagNode,
    new_n2: DagNode,
}

fn seed_fold_side_tables(
    storage: &StorageHandle,
) -> Result<FoldSideTableSeed, Box<dyn std::error::Error>> {
    use bistre_protocol::CreateTodoInput;

    let thread = storage.create_thread(None, "FoldCas", ThreadMode::Act, None, None)?;
    let n1 = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "old-1".into(),
        None,
    )?;
    let n2 = storage.append_node(
        thread.id.clone(),
        Some(n1.id.clone()),
        NodeRole::Assistant,
        "tail-1".into(),
        None,
    )?;
    let att_id = super::seed_attachment_row(
        storage,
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
    storage.set_kv_meta(format!("thread_context_start:{}", thread.id), n2.id.clone())?;

    let old_n1 = NodeId::parse(&n1.id)?;
    let old_n2 = NodeId::parse(&n2.id)?;
    let fold = DagNode::new(
        thread.id.clone(),
        vec![old_n1],
        NodePayload::BranchFold {
            summary: "[Folded 1 nodes]".to_owned(),
            folded_branch_head: old_n1,
            folded_count: 1,
        },
        100,
    )?;
    let new_n2 = DagNode::new(
        thread.id.clone(),
        vec![fold.id],
        msg_payload(NodeRole::Assistant, "tail-1"),
        200,
    )?;
    Ok(FoldSideTableSeed {
        tid: thread.id,
        old_n1,
        old_n2,
        att_id,
        todo_id: todo.id,
        fold,
        new_n2,
    })
}

#[test]
fn persist_branch_fold_advances_head_before_commit_keeps_side() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("fold_fail_turn.sqlite"))?;
    let seed = seed_fold_side_tables(&storage)?;
    let new_n2_id = seed.new_n2.id;
    let new_hex = new_n2_id.to_hex();

    // Persist fold, then simulate a provider error / cancellation before any thread_commit.
    let head = storage.persist_branch_fold(
        &seed.old_n2,
        &seed.fold,
        &[seed.new_n2],
        &[(seed.old_n2, new_n2_id)],
    )?;
    assert_eq!(head, new_n2_id);
    assert_eq!(
        storage
            .get_thread(&seed.tid)?
            .and_then(|t| t.active_head_node_id)
            .as_deref(),
        Some(new_hex.as_str())
    );
    assert_eq!(
        storage
            .get_dag_ref(&seed.tid, "main")?
            .map(|r| r.head_node_id),
        Some(new_n2_id)
    );
    assert!(storage.get_dag_ref(&seed.tid, "folded")?.is_none());

    let lineage = storage.list_branch_node_ids(&seed.tid, new_hex.as_str())?;
    assert!(lineage.contains(new_hex.as_str()));
    let atts = super::list_attachment_nodes(&storage, &seed.tid)?;
    assert_eq!(
        atts.iter()
            .find(|(id, _)| id == &seed.att_id)
            .and_then(|(_, nid)| nid.as_deref()),
        Some(new_hex.as_str())
    );
    let branch_todos = storage.list_todos_for_branch(&seed.tid, Some(new_hex.as_str()))?;
    let got_todo = branch_todos
        .iter()
        .find(|t| t.id == seed.todo_id)
        .ok_or("missing todo on folded branch")?;
    assert_eq!(
        got_todo.created_at_node_id.as_deref(),
        Some(new_hex.as_str())
    );
    assert_eq!(
        got_todo.completed_at_node_id.as_deref(),
        Some(new_hex.as_str())
    );
    let cps = storage.list_checkpoints_metadata(&seed.tid, 10)?;
    assert_eq!(
        cps.first().and_then(|c| c.node_id.as_deref()),
        Some(new_hex.as_str())
    );
    let pinned = storage.list_pinned_nodes(&seed.tid)?;
    assert_eq!(
        pinned.first().map(|n| n.id.as_str()),
        Some(new_hex.as_str())
    );
    assert_eq!(
        storage
            .get_kv_meta(&format!("thread_context_start:{}", seed.tid))?
            .as_deref(),
        Some(new_hex.as_str())
    );
    Ok(())
}

#[test]
fn persist_branch_fold_stale_expected_head_rolls_back() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("fold_stale_cas.sqlite"))?;
    let seed = seed_fold_side_tables(&storage)?;
    let old_n2_hex = seed.old_n2.to_hex();
    let new_n2_id = seed.new_n2.id;

    // Pass stale expected_head_id (old_n1 while active_head_node_id is old_n2).
    let err = storage
        .persist_branch_fold(
            &seed.old_n1,
            &seed.fold,
            &[seed.new_n2],
            &[(seed.old_n2, new_n2_id)],
        )
        .err()
        .ok_or("expected stale head conflict")?;
    assert_eq!(err.key, DiagnosticKey::InvalidInput);
    assert_eq!(
        err.detail_code.as_deref(),
        Some(crate::STORAGE_DETAIL_HEAD_CONFLICT)
    );
    assert_eq!(
        storage
            .get_thread(&seed.tid)?
            .and_then(|t| t.active_head_node_id)
            .as_deref(),
        Some(old_n2_hex.as_str())
    );
    assert_eq!(
        storage
            .get_dag_ref(&seed.tid, "main")?
            .map(|r| r.head_node_id),
        Some(seed.old_n2)
    );
    assert_eq!(
        storage
            .list_dag_nodes(&seed.tid, Some(NodeKind::BranchFold))?
            .len(),
        0
    );
    let atts = super::list_attachment_nodes(&storage, &seed.tid)?;
    assert_eq!(
        atts.iter()
            .find(|(id, _)| id == &seed.att_id)
            .and_then(|(_, nid)| nid.as_deref()),
        Some(old_n2_hex.as_str())
    );
    let todos = storage.list_todos(&seed.tid)?;
    let got_todo = todos
        .iter()
        .find(|t| t.id == seed.todo_id)
        .ok_or("missing todo")?;
    assert_eq!(
        got_todo.created_at_node_id.as_deref(),
        Some(old_n2_hex.as_str())
    );
    let cps = storage.list_checkpoints_metadata(&seed.tid, 10)?;
    assert_eq!(
        cps.first().and_then(|c| c.node_id.as_deref()),
        Some(old_n2_hex.as_str())
    );
    let pinned = storage.list_pinned_nodes(&seed.tid)?;
    assert_eq!(
        pinned.first().map(|n| n.id.as_str()),
        Some(old_n2_hex.as_str())
    );
    assert_eq!(
        storage
            .get_kv_meta(&format!("thread_context_start:{}", seed.tid))?
            .as_deref(),
        Some(old_n2_hex.as_str())
    );
    Ok(())
}

fn assert_foreign_keys_clean(storage: &StorageHandle) -> TestResult {
    let conn = storage.open_reader()?;
    let violations: Vec<String> = query_all(&conn, "PRAGMA foreign_key_check", [], |row| {
        Ok(format!(
            "{}:{}->{}:{}",
            row.get::<_, String>(0)?,
            row.get::<_, i64>(1)?,
            row.get::<_, String>(2)?,
            row.get::<_, i64>(3)?
        ))
    })?;
    assert!(
        violations.is_empty(),
        "unexpected foreign key violations: {violations:?}"
    );
    Ok(())
}

struct CollisionSideSeed {
    att_id: String,
    todo_id: String,
}

fn seed_collision_node_side_tables(
    storage: &StorageHandle,
    thread_id: &str,
    node_hex: &str,
    tag: &str,
) -> Result<CollisionSideSeed, Box<dyn std::error::Error>> {
    let att_id = super::seed_attachment_row(
        storage,
        thread_id,
        Some(node_hex),
        &format!("sha-{tag}"),
        &format!("blobs/{tag}.txt"),
        tag,
    )?;
    let todo = storage.create_todo(crate::CreateTodoInput {
        thread_id: thread_id.to_owned(),
        title: format!("todo-{tag}"),
        created_at_node_id: Some(node_hex.to_owned()),
        completed_at_node_id: Some(node_hex.to_owned()),
        ..crate::CreateTodoInput::default()
    })?;
    storage.save_workspace_checkpoint(
        thread_id.to_owned(),
        None,
        Some(node_hex.to_owned()),
        format!("src/{tag}.rs"),
        format!("b0-{tag}"),
        format!("b1-{tag}"),
        tag.as_bytes().to_vec(),
    )?;
    Ok(CollisionSideSeed {
        att_id,
        todo_id: todo.id,
    })
}

fn set_thread_active_head(storage: &StorageHandle, thread_id: &str, head: &str) -> TestResult {
    storage.write_exec(
        "UPDATE threads SET active_head_node_id = ?1 WHERE id = ?2",
        [head.to_owned(), thread_id.to_owned()],
    )?;
    Ok(())
}

#[test]
fn delete_node_single_hop_collision_preserves_child_side_tables() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("dag_collide_1hop.sqlite"))?;
    let thread = storage.create_thread(None, "Collide1", ThreadMode::Act, None, None)?;
    let a = DagNode::new(
        thread.id.clone(),
        vec![],
        msg_payload(NodeRole::User, "duplicate alpha"),
        1000,
    )?;
    let b = DagNode::new(
        thread.id.clone(),
        vec![a.id],
        msg_payload(NodeRole::User, "duplicate alpha"),
        2000,
    )?;
    storage.put_dag_node(a.clone())?;
    storage.put_dag_node(b.clone())?;
    let (a_hex, b_hex) = (a.id.to_hex(), b.id.to_hex());
    storage.set_dag_ref(thread.id.clone(), "main".to_owned(), b.id)?;
    set_thread_active_head(&storage, &thread.id, b_hex.as_str())?;

    let side_a = seed_collision_node_side_tables(&storage, &thread.id, a_hex.as_str(), "a")?;
    let side_b = seed_collision_node_side_tables(&storage, &thread.id, b_hex.as_str(), "b")?;
    storage.set_kv_meta(
        format!("thread_pinned_nodes:{}", thread.id),
        serde_json::json!([a_hex.as_str(), b_hex.as_str()]).to_string(),
    )?;
    storage.set_kv_meta(
        format!("thread_context_start:{}", thread.id),
        b_hex.as_str().to_owned(),
    )?;

    storage.delete_node(thread.id.clone(), a_hex.as_str().to_owned())?;
    assert_foreign_keys_clean(&storage)?;

    let nodes = storage.list_dag_nodes(&thread.id, None)?;
    assert_eq!(nodes.len(), 1);
    let survivor = nodes.first().ok_or("expected surviving node")?;
    assert_eq!(survivor.id, a.id);
    assert_eq!(survivor.created_at_ms, 2000);
    assert_eq!(survivor.parents, Vec::new());
    assert_eq!(
        storage
            .get_dag_ref(&thread.id, "main")?
            .map(|r| r.head_node_id),
        Some(a.id)
    );
    assert_eq!(
        storage
            .get_thread(&thread.id)?
            .and_then(|t| t.active_head_node_id)
            .as_deref(),
        Some(a_hex.as_str())
    );

    let atts = super::list_attachment_nodes(&storage, &thread.id)?;
    assert_eq!(atts, vec![(side_b.att_id, Some(a_hex.as_str().to_owned()))]);
    let cps = storage.list_checkpoints_metadata(&thread.id, 10)?;
    assert_eq!(cps.len(), 1);
    let cp = cps.first().ok_or("expected surviving checkpoint")?;
    assert_eq!(cp.file_path, "src/b.rs");
    assert_eq!(cp.node_id.as_deref(), Some(a_hex.as_str()));
    let todos = storage.list_todos(&thread.id)?;
    let todo_a = todos
        .iter()
        .find(|t| t.id == side_a.todo_id)
        .ok_or("todo a")?;
    let todo_b = todos
        .iter()
        .find(|t| t.id == side_b.todo_id)
        .ok_or("todo b")?;
    assert_eq!(todo_a.created_at_node_id, None);
    assert_eq!(todo_b.created_at_node_id.as_deref(), Some(a_hex.as_str()));
    assert_eq!(
        storage
            .get_kv_meta(&format!("thread_context_start:{}", thread.id))?
            .as_deref(),
        Some(a_hex.as_str())
    );
    assert_eq!(
        storage
            .search_nodes("duplicate alpha", Some(&thread.id), 10)?
            .len(),
        1,
        "FTS must index surviving node cleanly"
    );
    Ok(())
}

#[test]
fn delete_node_multi_hop_collision_preserves_chain_fts() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("dag_collide_2hop.sqlite"))?;
    let thread = storage.create_thread(None, "Collide2", ThreadMode::Act, None, None)?;
    let a = DagNode::new(
        thread.id.clone(),
        vec![],
        msg_payload(NodeRole::User, "chain echo"),
        1000,
    )?;
    let b = DagNode::new(
        thread.id.clone(),
        vec![a.id],
        msg_payload(NodeRole::User, "chain echo"),
        2000,
    )?;
    let c = DagNode::new(
        thread.id.clone(),
        vec![b.id],
        msg_payload(NodeRole::User, "chain echo"),
        3000,
    )?;
    storage.put_dag_node(a.clone())?;
    storage.put_dag_node(b.clone())?;
    storage.put_dag_node(c.clone())?;
    let (a_hex, b_hex, c_hex) = (a.id.to_hex(), b.id.to_hex(), c.id.to_hex());
    storage.set_dag_ref(thread.id.clone(), "main".to_owned(), c.id)?;
    storage.set_dag_ref(thread.id.clone(), "mid".to_owned(), b.id)?;
    set_thread_active_head(&storage, &thread.id, c_hex.as_str())?;

    let side_a = seed_collision_node_side_tables(&storage, &thread.id, a_hex.as_str(), "a")?;
    let side_b = seed_collision_node_side_tables(&storage, &thread.id, b_hex.as_str(), "b")?;
    let side_c = seed_collision_node_side_tables(&storage, &thread.id, c_hex.as_str(), "c")?;
    storage.set_kv_meta(
        format!("thread_pinned_nodes:{}", thread.id),
        serde_json::json!([a_hex.as_str(), b_hex.as_str(), c_hex.as_str()]).to_string(),
    )?;

    storage.delete_node(thread.id.clone(), a_hex.as_str().to_owned())?;
    assert_foreign_keys_clean(&storage)?;

    let nodes = storage.list_dag_nodes(&thread.id, None)?;
    assert_eq!(nodes.len(), 2);
    let n0 = nodes.first().ok_or("expected first surviving node")?;
    let n1 = nodes.get(1).ok_or("expected second surviving node")?;
    assert_eq!(n0.id, a.id);
    assert_eq!(n0.created_at_ms, 2000);
    assert_eq!(n1.id, b.id);
    assert_eq!(n1.created_at_ms, 3000);
    assert_eq!(n1.parents, vec![a.id]);
    assert_eq!(
        storage
            .get_dag_ref(&thread.id, "main")?
            .map(|r| r.head_node_id),
        Some(b.id)
    );
    assert_eq!(
        storage
            .get_dag_ref(&thread.id, "mid")?
            .map(|r| r.head_node_id),
        Some(a.id)
    );
    assert_eq!(
        storage
            .get_thread(&thread.id)?
            .and_then(|t| t.active_head_node_id)
            .as_deref(),
        Some(b_hex.as_str())
    );

    let mut atts = super::list_attachment_nodes(&storage, &thread.id)?;
    atts.sort();
    let mut expected_atts = vec![
        (side_b.att_id, Some(a_hex.as_str().to_owned())),
        (side_c.att_id, Some(b_hex.as_str().to_owned())),
    ];
    expected_atts.sort();
    assert_eq!(atts, expected_atts);
    let mut cps: Vec<(String, Option<String>)> = storage
        .list_checkpoints_metadata(&thread.id, 10)?
        .into_iter()
        .map(|c| (c.file_path, c.node_id))
        .collect();
    cps.sort();
    assert_eq!(
        cps,
        vec![
            ("src/b.rs".to_owned(), Some(a_hex.as_str().to_owned())),
            ("src/c.rs".to_owned(), Some(b_hex.as_str().to_owned())),
        ]
    );
    let todos = storage.list_todos(&thread.id)?;
    let find_todo = |id: &str| todos.iter().find(|t| t.id == id);
    assert_eq!(
        find_todo(&side_a.todo_id).and_then(|t| t.created_at_node_id.as_deref()),
        None
    );
    assert_eq!(
        find_todo(&side_b.todo_id).and_then(|t| t.created_at_node_id.as_deref()),
        Some(a_hex.as_str())
    );
    assert_eq!(
        find_todo(&side_c.todo_id).and_then(|t| t.created_at_node_id.as_deref()),
        Some(b_hex.as_str())
    );
    let pinned: Vec<String> = storage
        .list_pinned_nodes(&thread.id)?
        .into_iter()
        .map(|n| n.id)
        .collect();
    assert_eq!(
        pinned,
        vec![a_hex.as_str().to_owned(), b_hex.as_str().to_owned()]
    );
    assert_eq!(
        storage
            .search_nodes("chain echo", Some(&thread.id), 10)?
            .len(),
        2
    );
    Ok(())
}

#[test]
fn fast_decode_message_payload_matches_serde_with_provider_meta() -> TestResult {
    let rich_meta = "{\"usage\":{\"in\":12,\"out\":34},\"note\":\"line1\\n\\\"quoted\\\"\\\\slash\\t\\u0001日本語\"}";
    let rich_content = "Hello \"world\"\\path\n\r\t\x08\x0c\x01,\"kind\":\"message\",日本語";
    let cases = [
        NodePayload::Message {
            role: NodeRole::User,
            content: "plain body".to_owned(),
            provider_meta_json: None,
            sub_run_id: None,
            legacy_node_id: None,
        },
        NodePayload::Message {
            role: NodeRole::Assistant,
            content: rich_content.to_owned(),
            provider_meta_json: Some(rich_meta.to_owned()),
            sub_run_id: None,
            legacy_node_id: None,
        },
        NodePayload::Message {
            role: NodeRole::Tool,
            content: String::new(),
            provider_meta_json: Some(String::new()),
            sub_run_id: None,
            legacy_node_id: Some("legacy-42".to_owned()),
        },
        NodePayload::Message {
            role: NodeRole::System,
            content: "only legacy".to_owned(),
            provider_meta_json: None,
            sub_run_id: None,
            legacy_node_id: Some("legacy-99".to_owned()),
        },
    ];

    for payload in &cases {
        let (_, json) =
            DagNode::new_with_payload_json("t-fast".to_owned(), vec![], payload.clone(), 1)?;
        let NodePayload::Message {
            role,
            content,
            provider_meta_json,
            ..
        } = payload
        else {
            return Err("expected message payload".into());
        };
        let fast = crate::dag::try_fast_decode_message_payload(
            role.as_str(),
            content,
            provider_meta_json.as_deref(),
            &json,
        )
        .ok_or("expected fast-path decode hit")?;
        let via_serde: NodePayload = serde_json::from_str(&json)?;
        assert_eq!(fast, via_serde);
    }

    // Sub-run ID, non-canonical escaping, and whitespace must fall back cleanly (`None`).
    let with_sub_run = NodePayload::Message {
        role: NodeRole::Assistant,
        content: "sub".to_owned(),
        provider_meta_json: Some(rich_meta.to_owned()),
        sub_run_id: Some("sub-run-1".to_owned()),
        legacy_node_id: None,
    };
    let (_, sub_json) =
        DagNode::new_with_payload_json("t-fast".to_owned(), vec![], with_sub_run.clone(), 1)?;
    assert!(
        crate::dag::try_fast_decode_message_payload("assistant", "sub", Some(rich_meta), &sub_json)
            .is_none()
    );
    assert!(
        crate::dag::try_fast_decode_message_payload(
            "assistant",
            "hi",
            Some("a\"b"),
            r#"{"content":"hi","kind":"message","provider_meta_json":"a\u0022b","role":"assistant"}"#,
        )
        .is_none()
    );
    assert!(
        crate::dag::try_fast_decode_message_payload(
            "assistant",
            "hi",
            Some("{}"),
            r#"{"content": "hi","kind":"message","provider_meta_json":"{}","role":"assistant"}"#,
        )
        .is_none()
    );

    // End-to-end SQLite round-trip via load_thread_dag and list_dag_nodes.
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("fast_decode.sqlite"))?;
    let thread = storage.create_thread(None, "FastDecode", ThreadMode::Act, None, None)?;
    let rich_case = cases.get(1).ok_or("missing rich case")?;
    let n1 = DagNode::new(
        thread.id.clone(),
        vec![],
        rich_case.clone(),
        1_700_000_000_001,
    )?;
    let n2 = DagNode::new(
        thread.id.clone(),
        vec![n1.id],
        with_sub_run.clone(),
        1_700_000_000_002,
    )?;
    storage.put_dag_node(n1.clone())?;
    storage.put_dag_node(n2.clone())?;

    let dag = storage.load_thread_dag(&thread.id)?;
    assert_eq!(dag.get(&n1.id).map(|n| n.payload.as_ref()), Some(rich_case));
    assert_eq!(
        dag.get(&n2.id).map(|n| n.payload.as_ref()),
        Some(&with_sub_run)
    );
    let listed = storage.list_dag_nodes(&thread.id, Some(NodeKind::Message))?;
    assert_eq!(listed.len(), 2);
    Ok(())
}

#[test]
fn persist_branch_fold_rejects_invalid_fold_node() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("fold_invalid.sqlite"))?;
    let seed = seed_fold_side_tables(&storage)?;
    let old_n2_hex = seed.old_n2.to_hex();

    // Non-BranchFold node as fold_node must fail closed.
    let not_fold = DagNode::new(
        seed.tid.clone(),
        vec![seed.old_n1],
        NodePayload::Message {
            role: NodeRole::Assistant,
            content: "not a fold".to_owned(),
            provider_meta_json: None,
            sub_run_id: None,
            legacy_node_id: None,
        },
        3_000,
    )?;
    let err = storage
        .persist_branch_fold(&seed.old_n2, &not_fold, &[], &[])
        .err()
        .ok_or("expected invalid fold node error")?;
    assert_eq!(err.detail_code.as_deref(), Some("dag_invalid_branch_fold"));

    // Zero folded_count must fail closed.
    let zero_fold = DagNode::new(
        seed.tid.clone(),
        vec![seed.old_n1],
        NodePayload::BranchFold {
            summary: "empty".to_owned(),
            folded_branch_head: seed.old_n1,
            folded_count: 0,
        },
        3_001,
    )?;
    let err_zero = storage
        .persist_branch_fold(&seed.old_n2, &zero_fold, &[], &[])
        .err()
        .ok_or("expected zero folded_count error")?;
    assert_eq!(
        err_zero.detail_code.as_deref(),
        Some("dag_invalid_folded_count")
    );

    // Unanchored tail node (parent is old_n1 instead of fold.id) must fail closed.
    let unanchored = DagNode::new(
        seed.tid.clone(),
        vec![seed.old_n1],
        NodePayload::Message {
            role: NodeRole::User,
            content: "unanchored".to_owned(),
            provider_meta_json: None,
            sub_run_id: None,
            legacy_node_id: None,
        },
        3_002,
    )?;
    let err_anchor = storage
        .persist_branch_fold(
            &seed.old_n2,
            &seed.fold,
            std::slice::from_ref(&unanchored),
            &[(seed.old_n2, unanchored.id)],
        )
        .err()
        .ok_or("expected unanchored tail error")?;
    assert_eq!(
        err_anchor.detail_code.as_deref(),
        Some("branch_fold_tail_anchor")
    );

    // Mismatched non-empty remap target must fail closed.
    let err_len = storage
        .persist_branch_fold(
            &seed.old_n2,
            &seed.fold,
            &[seed.new_n2],
            &[(seed.old_n2, seed.old_n1)],
        )
        .err()
        .ok_or("expected tail remap mismatch error")?;
    assert_eq!(
        err_len.detail_code.as_deref(),
        Some("branch_fold_tail_mismatch")
    );

    // Head and DAG remain untouched after all rejected commits.
    assert_eq!(
        storage
            .get_thread(&seed.tid)?
            .and_then(|t| t.active_head_node_id)
            .as_deref(),
        Some(old_n2_hex.as_str())
    );
    assert_eq!(
        storage
            .list_dag_nodes(&seed.tid, Some(NodeKind::BranchFold))?
            .len(),
        0
    );
    Ok(())
}

#[test]
fn persist_branch_fold_remaps_absorbed_agent_run_root() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("fold_run_root.sqlite"))?;
    let thread = storage.create_thread(None, "FoldRunRoot", ThreadMode::Act, None, None)?;
    let n1 = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "keep-prefix".to_owned(),
        None,
    )?;
    let n2 = storage.append_node(
        thread.id.clone(),
        Some(n1.id.clone()),
        NodeRole::Assistant,
        "run-root-absorbed".to_owned(),
        None,
    )?;
    let n3 = storage.append_node(
        thread.id.clone(),
        Some(n2.id.clone()),
        NodeRole::User,
        "folded-head".to_owned(),
        None,
    )?;
    let n4 = storage.append_node(
        thread.id.clone(),
        Some(n3.id.clone()),
        NodeRole::Assistant,
        "tail-node".to_owned(),
        None,
    )?;
    let run = storage.create_agent_run(crate::CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: Some(n2.id.clone()),
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    let prefix_run = storage.create_agent_run(crate::CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: Some(n1.id.clone()),
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;

    let (id1, id3, id4) = (
        NodeId::parse(&n1.id)?,
        NodeId::parse(&n3.id)?,
        NodeId::parse(&n4.id)?,
    );
    let fold = DagNode::new(
        thread.id.clone(),
        vec![id1, id3],
        NodePayload::BranchFold {
            summary: "[Folded 2 nodes]".to_owned(),
            folded_branch_head: id3,
            folded_count: 2,
        },
        100,
    )?;
    let new_n4 = DagNode::new(
        thread.id.clone(),
        vec![fold.id],
        msg_payload(NodeRole::Assistant, "tail-node"),
        200,
    )?;
    let new_n4_id = new_n4.id;
    storage.persist_branch_fold(&id4, &fold, &[new_n4], &[(id4, new_n4_id)])?;

    let reloaded = storage.get_agent_run(&run.id)?.ok_or("missing run")?;
    assert_eq!(
        reloaded.root_node_id.as_deref(),
        Some(fold.id.to_hex().as_str())
    );
    let prefix_reloaded = storage
        .get_agent_run(&prefix_run.id)?
        .ok_or("missing prefix run")?;
    assert_eq!(
        prefix_reloaded.root_node_id.as_deref(),
        Some(n1.id.as_str()),
        "kept prefix ancestor must not be remapped"
    );
    Ok(())
}

#[test]
fn verify_fold_remap_lineage_rejects_lingering_folded_run_root() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("fold_verify.sqlite"))?;
    let thread = storage.create_thread(None, "FoldVerify", ThreadMode::Act, None, None)?;
    let n1 = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "folded-root".to_owned(),
        None,
    )?;
    let _run = storage.create_agent_run(crate::CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: Some(n1.id.clone()),
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    let id1 = NodeId::parse(&n1.id)?;
    let fold = DagNode::new(
        thread.id.clone(),
        vec![id1],
        NodePayload::BranchFold {
            summary: "[Folded 1 node]".to_owned(),
            folded_branch_head: id1,
            folded_count: 1,
        },
        100,
    )?;
    storage.put_dag_node(fold.clone())?;
    let tid = thread.id.clone();
    let head_hex = fold.id.to_hex().as_str().to_owned();
    let folded_ids = vec![n1.id.clone()];
    let err = storage
        .write_tx(move |tx| {
            crate::dag::mutations::verify_fold_remap_lineage_in_tx(
                tx,
                &tid,
                &head_hex,
                &folded_ids,
                &[],
            )
        })
        .err()
        .ok_or("expected branch_fold_remap_off_lineage error")?;
    assert_eq!(
        err.detail_code.as_deref(),
        Some("branch_fold_remap_off_lineage")
    );
    Ok(())
}

#[test]
fn fork_thread_recursive_cte_preserves_branch_fold_multi_parent_and_rewrites_ids() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("fork_cte.sqlite"))?;
    let thread = storage.create_thread(None, "ForkCTE", ThreadMode::Act, None, None)?;

    let root = DagNode::new(
        thread.id.clone(),
        vec![],
        msg_payload(NodeRole::User, "root"),
        10,
    )?;
    let branch_a = DagNode::new(
        thread.id.clone(),
        vec![root.id],
        msg_payload(NodeRole::Assistant, "branch-a"),
        20,
    )?;
    let branch_b = DagNode::new(
        thread.id.clone(),
        vec![root.id],
        msg_payload(NodeRole::Assistant, "branch-b"),
        30,
    )?;
    let sibling_1 = DagNode::new(
        thread.id.clone(),
        vec![root.id],
        msg_payload(NodeRole::Assistant, "sibling-1"),
        35,
    )?;
    let sibling_2 = DagNode::new(
        thread.id.clone(),
        vec![sibling_1.id],
        msg_payload(NodeRole::User, "sibling-2"),
        36,
    )?;
    let fold = DagNode::new(
        thread.id.clone(),
        vec![branch_a.id, branch_b.id],
        NodePayload::BranchFold {
            summary: "folded-b".to_owned(),
            folded_branch_head: branch_b.id,
            folded_count: 1,
        },
        40,
    )?;
    for node in [&root, &branch_a, &branch_b, &sibling_1, &sibling_2, &fold] {
        storage.put_dag_node(node.clone())?;
    }

    let att_id = super::seed_attachment_row(
        &storage,
        &thread.id,
        Some(branch_a.id.to_hex().as_str()),
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        "blobs/note.txt",
        "hello",
    )?;

    let leaf_meta = format!(
        r#"{{"thread":"{}","att":"{}","root":"{}","fold":"{}"}}"#,
        thread.id,
        att_id,
        root.id.to_hex(),
        fold.id.to_hex()
    );
    let leaf = DagNode::new(
        thread.id.clone(),
        vec![fold.id],
        NodePayload::Message {
            role: NodeRole::User,
            content: "leaf".to_owned(),
            provider_meta_json: Some(leaf_meta),
            sub_run_id: None,
            legacy_node_id: None,
        },
        50,
    )?;
    storage.put_dag_node(leaf.clone())?;

    let kv_val = format!(
        r#"{{"thread":"{}","leaf":"{}","att":"{}"}}"#,
        thread.id,
        leaf.id.to_hex(),
        att_id
    );
    storage.set_kv_meta(format!("carry:{}", thread.id), kv_val)?;

    let forked = storage.fork_thread(&thread.id, leaf.id.to_hex().as_str(), &["carry:"])?;
    let forked_nodes = storage.list_dag_nodes(&forked.id, None)?;
    assert_eq!(forked_nodes.len(), 5, "sibling branch must be excluded");
    assert!(
        !forked_nodes.iter().any(|n| matches!(
            n.payload.as_ref(),
            NodePayload::Message { content, .. } if content.starts_with("sibling-")
        )),
        "unreachable sibling nodes must not appear in fork"
    );

    let forked_fold = forked_nodes
        .iter()
        .find(|n| n.kind == NodeKind::BranchFold)
        .ok_or("missing forked BranchFold")?;
    assert_eq!(forked_fold.parents.len(), 2);
    let NodePayload::BranchFold {
        folded_branch_head: forked_fold_head,
        ..
    } = *forked_fold.payload
    else {
        return Err("expected BranchFold payload".into());
    };
    assert_ne!(forked_fold_head, branch_b.id);
    assert!(forked_nodes.iter().any(|n| n.id == forked_fold_head));

    let forked_atts = super::list_attachment_nodes(&storage, &forked.id)?;
    assert_eq!(forked_atts.len(), 1);
    let (new_att_id, _) = forked_atts.first().ok_or("missing forked attachment")?;
    assert_ne!(new_att_id, &att_id);

    let forked_leaf = forked_nodes.last().ok_or("missing forked leaf")?;
    let NodePayload::Message {
        provider_meta_json: Some(rewritten_meta),
        ..
    } = forked_leaf.payload.as_ref()
    else {
        return Err("missing rewritten leaf provider_meta_json".into());
    };
    assert!(rewritten_meta.contains(&forked.id));
    assert!(rewritten_meta.contains(new_att_id));
    assert!(rewritten_meta.contains(forked_fold.id.to_hex().as_str()));
    assert!(!rewritten_meta.contains(&thread.id));
    assert!(!rewritten_meta.contains(&att_id));
    assert!(!rewritten_meta.contains(fold.id.to_hex().as_str()));

    let carried = storage
        .get_kv_meta(&format!("carry:{}", forked.id))?
        .ok_or("missing carried kv_meta")?;
    assert!(carried.contains(&forked.id));
    assert!(carried.contains(forked_leaf.id.to_hex().as_str()));
    assert!(carried.contains(new_att_id));
    assert!(!carried.contains(leaf.id.to_hex().as_str()));
    Ok(())
}
