//! Integration tests verifying canonical thread-scoped DAG integrity across all five
//! mutation paths: `delete_node`, `delete_from_node`, manual Continue, cross-thread
//! duplicate payloads, `fork_thread`, and `import_threads_atomic`.

use bistre_protocol::{
    CreateTodoInput, DagNode, ImportedNodeInput, ImportedThreadInput, NodeId, NodePayload,
    NodeRole, PlanScope, ThreadExportOptions, ThreadMode, TodoStatus, UnattendedPolicy,
};
use bistre_storage::harness::CreateAgentRunParams;
use bistre_storage::{AtomicAssistantCommit, AtomicTurnFinalization, StorageHandle};
use rusqlite::Connection;
use tempfile::tempdir;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn delete_node_intermediate_root_and_head_preserves_dag() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("del_node.sqlite"))?;
    let t = storage.create_thread(None, "Del Node", ThreadMode::Act, None, None)?;
    let n1 = storage.append_node(t.id.clone(), None, NodeRole::User, "q1".to_owned(), None)?;
    let n2 = storage.append_node(
        t.id.clone(),
        Some(n1.id.clone()),
        NodeRole::Assistant,
        "a1".to_owned(),
        None,
    )?;
    let n3 = storage.append_node(
        t.id.clone(),
        Some(n2.id.clone()),
        NodeRole::User,
        "q2".to_owned(),
        None,
    )?;
    let _n4 = storage.append_node(
        t.id.clone(),
        Some(n3.id.clone()),
        NodeRole::Assistant,
        "a2".to_owned(),
        None,
    )?;

    // Delete intermediate node n2: n3 and n4 are re-hashed and main ref advances cleanly.
    storage.delete_node(t.id.clone(), n2.id)?;
    let dag = storage.load_thread_dag(&t.id)?;
    let head_after_mid = dag
        .get_ref(&t.id, "main")
        .ok_or("missing main ref after intermediate delete")?
        .head_node_id;
    assert_eq!(
        storage
            .get_thread(&t.id)?
            .and_then(|th| th.active_head_node_id),
        Some(head_after_mid.to_hex().as_str().to_owned())
    );
    let branch = storage.walk_dag_branch(&t.id, &head_after_mid)?;
    let texts: Vec<&str> = branch
        .iter()
        .filter_map(|n| match n.payload.as_ref() {
            NodePayload::Message { content, .. } => Some(content.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(texts, vec!["q1", "q2", "a2"]);

    // Delete active head: main ref moves to its parent (rewritten q2).
    storage.delete_node(t.id.clone(), head_after_mid.to_hex().as_str().to_owned())?;
    let dag = storage.load_thread_dag(&t.id)?;
    let head_after_leaf = dag
        .get_ref(&t.id, "main")
        .ok_or("missing main ref after head delete")?
        .head_node_id;
    assert_eq!(storage.walk_dag_branch(&t.id, &head_after_leaf)?.len(), 2);

    // Delete root node: remaining child becomes new root with 0 parents.
    storage.delete_node(t.id.clone(), n1.id)?;
    let dag = storage.load_thread_dag(&t.id)?;
    let head_after_root = dag
        .get_ref(&t.id, "main")
        .ok_or("missing main ref after root delete")?
        .head_node_id;
    let sole = dag.get(&head_after_root).ok_or("missing sole node")?;
    assert_eq!(sole.parents.len(), 0);
    assert_eq!(dag.len(), 1);

    // Delete last remaining node: thread DAG and refs are cleanly empty.
    storage.delete_node(t.id.clone(), head_after_root.to_hex().as_str().to_owned())?;
    let empty_dag = storage.load_thread_dag(&t.id)?;
    assert_eq!(empty_dag.len(), 0);
    assert_eq!(empty_dag.list_refs(&t.id).len(), 0);
    assert_eq!(
        storage
            .get_thread(&t.id)?
            .and_then(|th| th.active_head_node_id),
        None
    );
    Ok(())
}

#[test]
fn delete_from_node_advances_main_ref_and_passes_reload() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("del_from.sqlite"))?;
    let t = storage.create_thread(None, "Truncate", ThreadMode::Act, None, None)?;
    let q1 = storage.append_node(t.id.clone(), None, NodeRole::User, "q1".to_owned(), None)?;
    let a1 = storage.append_node(
        t.id.clone(),
        Some(q1.id.clone()),
        NodeRole::Assistant,
        "a1".to_owned(),
        None,
    )?;
    let q2b = storage.append_node(
        t.id.clone(),
        Some(a1.id.clone()),
        NodeRole::User,
        "q2b".to_owned(),
        None,
    )?;
    let q2 = storage.append_node(
        t.id.clone(),
        Some(a1.id.clone()),
        NodeRole::User,
        "q2".to_owned(),
        None,
    )?;
    let _a2 = storage.append_node(
        t.id.clone(),
        Some(q2.id.clone()),
        NodeRole::Assistant,
        "a2".to_owned(),
        None,
    )?;

    storage.delete_from_node(t.id.clone(), q2.id)?;
    let dag = storage.load_thread_dag(&t.id)?;
    assert_eq!(dag.len(), 3);
    let main_ref = dag
        .get_ref(&t.id, "main")
        .ok_or("missing main ref after delete_from_node")?;
    assert_eq!(main_ref.head_node_id.to_hex().as_str(), a1.id.as_str());
    assert_eq!(
        storage
            .get_thread(&t.id)?
            .and_then(|th| th.active_head_node_id),
        Some(a1.id.clone())
    );
    assert!(dag.get(&NodeId::parse(&q2b.id)?).is_some());

    storage.delete_from_node(t.id.clone(), q1.id)?;
    let empty_dag = storage.load_thread_dag(&t.id)?;
    assert_eq!(empty_dag.len(), 0);
    assert_eq!(empty_dag.list_refs(&t.id).len(), 0);
    assert_eq!(
        storage
            .get_thread(&t.id)?
            .and_then(|th| th.active_head_node_id),
        None
    );
    Ok(())
}

#[test]
fn manual_continue_appends_dag_node_with_matching_payload() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("continue.sqlite"))?;
    let t = storage.create_thread(None, "Continue", ThreadMode::Act, None, None)?;
    let user = storage.append_node(t.id.clone(), None, NodeRole::User, "write".to_owned(), None)?;
    let partial = storage.append_node(
        t.id.clone(),
        Some(user.id.clone()),
        NodeRole::Assistant,
        "part 1".to_owned(),
        None,
    )?;
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: t.id.clone(),
        parent_run_id: None,
        root_node_id: Some(user.id.clone()),
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::default(),
        worktree_path: None,
    })?;

    let committed = storage.commit_assistant_turn_atomic(AtomicAssistantCommit {
        run_id: run.id,
        thread_id: t.id.clone(),
        parent_id: Some(user.id),
        source_node_id: Some(partial.id.clone()),
        content: "part 1 + part 2".to_owned(),
        provider_meta_json: Some(r#"{"continued":true}"#.to_owned()),
        created_at_ms: 4_000,
        finalization: AtomicTurnFinalization::default(),
    })?;

    assert_ne!(committed.node.id, partial.id);
    assert_eq!(committed.node.content, "part 1 + part 2");
    let dag = storage.load_thread_dag(&t.id)?;
    let head_id = dag
        .get_ref(&t.id, "main")
        .ok_or("missing main ref after manual continue")?
        .head_node_id;
    assert_eq!(head_id.to_hex().as_str(), committed.node.id.as_str());
    let dag_node = storage
        .get_dag_node(&t.id, &head_id)?
        .ok_or("missing continued dag node")?;
    dag_node.verify_id()?;
    let NodePayload::Message { content, .. } = dag_node.payload.as_ref() else {
        return Err("expected message payload".into());
    };
    assert_eq!(content.as_str(), committed.node.content.as_str());
    Ok(())
}

fn write_identical_non_message_nodes(storage: &StorageHandle, thread_id: &str) -> BistreNodeVec {
    let root = DagNode::new(
        thread_id.to_owned(),
        vec![],
        NodePayload::Message {
            role: NodeRole::User,
            content: "shared root".to_owned(),
            provider_meta_json: None,
            sub_run_id: None,
            legacy_node_id: None,
        },
        10,
    )?;
    let plan = DagNode::new(
        thread_id.to_owned(),
        vec![root.id],
        NodePayload::Plan {
            scope: PlanScope::Goal,
            title: "Ship DAG".to_owned(),
            status: "active".to_owned(),
            body_json: r#"{"step":1}"#.to_owned(),
        },
        20,
    )?;
    let meta = DagNode::new(
        thread_id.to_owned(),
        vec![plan.id],
        NodePayload::SessionMeta {
            key: "mode".to_owned(),
            value: "act".to_owned(),
        },
        30,
    )?;
    let diff = DagNode::new(
        thread_id.to_owned(),
        vec![meta.id],
        NodePayload::Diff {
            file_path: "src/lib.rs".to_owned(),
            before_blake3: "aa".to_owned(),
            after_blake3: "bb".to_owned(),
            pre_image_hex: "00ff".to_owned(),
            run_id: None,
            legacy_checkpoint_id: None,
        },
        40,
    )?;
    let artifact = DagNode::new(
        thread_id.to_owned(),
        vec![diff.id],
        NodePayload::Artifact {
            artifact_kind: "file".to_owned(),
            filename: "spec.md".to_owned(),
            mime_type: "text/markdown".to_owned(),
            byte_len: 12,
            sha256: "deadbeef".to_owned(),
            storage_rel_path: "files/spec.md".to_owned(),
            extracted_text: "hello".to_owned(),
            legacy_attachment_id: None,
        },
        50,
    )?;
    let fold = DagNode::new(
        thread_id.to_owned(),
        vec![artifact.id],
        NodePayload::BranchFold {
            summary: "folded summary".to_owned(),
            folded_branch_head: artifact.id,
            folded_count: 4,
        },
        60,
    )?;
    let nodes = vec![root, plan, meta, diff, artifact, fold];
    for node in &nodes {
        storage.put_dag_node(node.clone())?;
    }
    if let Some(last) = nodes.last() {
        storage.set_dag_ref(thread_id.to_owned(), "main".to_owned(), last.id)?;
    }
    Ok(nodes)
}

type BistreNodeVec = Result<Vec<DagNode>, Box<dyn std::error::Error>>;

#[test]
fn cross_thread_identical_payloads_never_collide() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("cross_thread.sqlite"))?;
    let t1 = storage.create_thread(None, "Thread 1", ThreadMode::Act, None, None)?;
    let t2 = storage.create_thread(None, "Thread 2", ThreadMode::Act, None, None)?;

    let n1 = write_identical_non_message_nodes(&storage, &t1.id)?;
    let n2 = write_identical_non_message_nodes(&storage, &t2.id)?;

    assert_eq!(n1.len(), 6);
    assert_eq!(n2.len(), 6);
    for (a, b) in n1.iter().zip(&n2) {
        assert_ne!(a.id, b.id);
    }
    let dag1 = storage.load_thread_dag(&t1.id)?;
    let dag2 = storage.load_thread_dag(&t2.id)?;
    assert_eq!(dag1.len(), 6);
    assert_eq!(dag2.len(), 6);
    assert_eq!(
        dag1.get_ref(&t1.id, "main").map(|r| &r.head_node_id),
        n1.last().map(|n| &n.id)
    );
    assert_eq!(
        dag2.get_ref(&t2.id, "main").map(|r| &r.head_node_id),
        n2.last().map(|n| &n.id)
    );
    Ok(())
}

#[test]
fn fork_and_import_enter_dag_and_extend_on_append() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("fork_import.sqlite"))?;
    let src = storage.create_thread(None, "Origin", ThreadMode::Act, None, None)?;
    let q1 = storage.append_node(src.id.clone(), None, NodeRole::User, "q1".to_owned(), None)?;
    let a1 = storage.append_node(
        src.id.clone(),
        Some(q1.id),
        NodeRole::Assistant,
        "a1".to_owned(),
        None,
    )?;

    let fork = storage.fork_thread(&src.id, &a1.id, &[])?;
    let fork_head = fork
        .active_head_node_id
        .clone()
        .ok_or("missing fork head")?;
    let fork_dag = storage.load_thread_dag(&fork.id)?;
    assert_eq!(fork_dag.len(), 2);
    assert_eq!(
        fork_dag
            .get_ref(&fork.id, "main")
            .map(|r| r.head_node_id.to_hex()),
        Some(NodeId::parse(&fork_head)?.to_hex())
    );
    let fork_next = storage.append_node(
        fork.id.clone(),
        Some(fork_head),
        NodeRole::User,
        "q2".to_owned(),
        None,
    )?;
    let fork_dag_after = storage.load_thread_dag(&fork.id)?;
    assert_eq!(fork_dag_after.len(), 3);
    assert_eq!(
        fork_dag_after
            .get_ref(&fork.id, "main")
            .map(|r| r.head_node_id.to_hex()),
        Some(NodeId::parse(&fork_next.id)?.to_hex())
    );

    let imported_count = storage.import_threads_atomic(vec![ImportedThreadInput {
        title: "Imported".to_owned(),
        mode: ThreadMode::Act,
        topic: "general".to_owned(),
        is_pinned: false,
        active_head_old_id: Some("old-2".to_owned()),
        nodes: vec![
            ImportedNodeInput {
                old_id: "old-1".to_owned(),
                parent_old_id: None,
                role: NodeRole::User,
                content: "imp-q1".to_owned(),
                provider_meta_json: None,
            },
            ImportedNodeInput {
                old_id: "old-2".to_owned(),
                parent_old_id: Some("old-1".to_owned()),
                role: NodeRole::Assistant,
                content: "imp-a1".to_owned(),
                provider_meta_json: None,
            },
        ],
    }])?;
    assert_eq!(imported_count, 1);

    let imported = storage
        .list_threads(None)?
        .into_iter()
        .find(|th| th.title == "Imported")
        .ok_or("missing imported thread")?;
    let imp_head = imported
        .active_head_node_id
        .clone()
        .ok_or("missing imported head")?;
    let imp_dag = storage.load_thread_dag(&imported.id)?;
    assert_eq!(imp_dag.len(), 2);
    assert_eq!(
        imp_dag
            .get_ref(&imported.id, "main")
            .map(|r| r.head_node_id.to_hex()),
        Some(NodeId::parse(&imp_head)?.to_hex())
    );
    let imp_next = storage.append_node(
        imported.id.clone(),
        Some(imp_head),
        NodeRole::User,
        "imp-q2".to_owned(),
        None,
    )?;
    let imp_dag_after = storage.load_thread_dag(&imported.id)?;
    assert_eq!(imp_dag_after.len(), 3);
    assert_eq!(
        imp_dag_after
            .get_ref(&imported.id, "main")
            .map(|r| r.head_node_id.to_hex()),
        Some(NodeId::parse(&imp_next.id)?.to_hex())
    );
    Ok(())
}

#[test]
fn delete_node_remaps_kv_meta_node_refs() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("kv_remap.sqlite"))?;
    let t = storage.create_thread(None, "KvRemap", ThreadMode::Act, None, None)?;
    let n1 = storage.append_node(t.id.clone(), None, NodeRole::User, "q1".to_owned(), None)?;
    let n2 = storage.append_node(
        t.id.clone(),
        Some(n1.id.clone()),
        NodeRole::Assistant,
        "a1".to_owned(),
        None,
    )?;
    let n3 = storage.append_node(
        t.id.clone(),
        Some(n2.id.clone()),
        NodeRole::Tool,
        "tool-out".to_owned(),
        None,
    )?;
    let n4 = storage.append_node(
        t.id.clone(),
        Some(n3.id.clone()),
        NodeRole::User,
        "q2".to_owned(),
        None,
    )?;

    storage.set_kv_meta(
        format!("thread_excluded:{}", t.id),
        serde_json::json!([n2.id, n4.id]).to_string(),
    )?;
    storage.set_kv_meta(
        format!("thread_masked_tools:{}", t.id),
        serde_json::json!([n3.id]).to_string(),
    )?;
    storage.set_kv_meta(
        format!("thread_pinned_nodes:{}", t.id),
        serde_json::json!([n1.id, n2.id, n4.id]).to_string(),
    )?;
    storage.set_kv_meta(format!("thread_context_start:{}", t.id), n3.id.clone())?;

    storage.delete_node(t.id.clone(), n2.id.clone())?;
    let dag = storage.load_thread_dag(&t.id)?;
    let head = dag
        .get_ref(&t.id, "main")
        .ok_or("missing main ref")?
        .head_node_id;
    let branch = storage.walk_dag_branch(&t.id, &head)?;
    assert_eq!(branch.len(), 3);
    let new_n3_hex = branch.get(1).ok_or("missing n3")?.id.to_hex();
    let new_n4_hex = branch.get(2).ok_or("missing n4")?.id.to_hex();
    let new_n3 = new_n3_hex.as_str();
    let new_n4 = new_n4_hex.as_str();

    let excl: Vec<String> = serde_json::from_str(
        &storage
            .get_kv_meta(&format!("thread_excluded:{}", t.id))?
            .ok_or("missing excluded")?,
    )?;
    assert_eq!(excl, vec![new_n4.to_owned()]);
    let masked: Vec<String> = serde_json::from_str(
        &storage
            .get_kv_meta(&format!("thread_masked_tools:{}", t.id))?
            .ok_or("missing masked")?,
    )?;
    assert_eq!(masked, vec![new_n3.to_owned()]);
    let pinned: Vec<String> = serde_json::from_str(
        &storage
            .get_kv_meta(&format!("thread_pinned_nodes:{}", t.id))?
            .ok_or("missing pinned")?,
    )?;
    assert_eq!(pinned, vec![n1.id, new_n4.to_owned()]);
    assert_eq!(
        storage.get_kv_meta(&format!("thread_context_start:{}", t.id))?,
        Some(new_n3.to_owned())
    );

    storage.delete_node(t.id.clone(), new_n3.to_owned())?;
    assert_eq!(
        storage.get_kv_meta(&format!("thread_context_start:{}", t.id))?,
        None
    );
    Ok(())
}

#[test]
fn delete_folded_branch_root_keeps_unfold_valid() -> TestResult {
    use bistre_protocol::dag::unfold_branch;

    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("del_fold_root.sqlite"))?;
    let t = storage.create_thread(None, "FoldRootDel", ThreadMode::Act, None, None)?;
    let root = storage.append_node(t.id.clone(), None, NodeRole::User, "root".to_owned(), None)?;
    let root_id = NodeId::parse(&root.id)?;
    let fold = DagNode::new(
        t.id.clone(),
        vec![root_id],
        NodePayload::BranchFold {
            summary: "[Folded 1 nodes]".to_owned(),
            folded_branch_head: root_id,
            folded_count: 1,
        },
        10,
    )?;
    let tail = DagNode::new(
        t.id.clone(),
        vec![fold.id],
        NodePayload::Message {
            role: NodeRole::User,
            content: "after-fold".to_owned(),
            provider_meta_json: None,
            sub_run_id: None,
            legacy_node_id: None,
        },
        20,
    )?;
    let head = storage.persist_branch_fold(&root_id, &fold, &[tail], &[])?;
    let tail_next = storage.append_node(
        t.id.clone(),
        Some(head.to_hex().as_str().to_owned()),
        NodeRole::Assistant,
        "reply".to_owned(),
        None,
    )?;
    assert_ne!(tail_next.id, "");

    storage.delete_node(t.id.clone(), root.id)?;
    let dag = storage.load_thread_dag(&t.id)?;
    let surviving_head = dag
        .get_ref(&t.id, "main")
        .ok_or("missing surviving main ref")?
        .head_node_id;
    let unfolded = unfold_branch(&dag, &surviving_head)?;
    let texts: Vec<&str> = unfolded
        .iter()
        .filter_map(|n| match n.payload.as_ref() {
            NodePayload::Message { content, .. } => Some(content.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(texts, vec!["after-fold", "reply"]);
    Ok(())
}

#[test]
fn fork_thread_preserves_branch_fold_unfold_summary() -> TestResult {
    use bistre_protocol::dag::{
        project_dag_nodes_to_records, project_folded_context, unfold_branch,
    };

    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("fork_fold.sqlite"))?;
    let t = storage.create_thread(None, "ForkFold", ThreadMode::Act, None, None)?;
    let n1 = storage.append_node(
        t.id.clone(),
        None,
        NodeRole::User,
        "secret-1".to_owned(),
        None,
    )?;
    let n2 = storage.append_node(
        t.id.clone(),
        Some(n1.id),
        NodeRole::Assistant,
        "secret-2".to_owned(),
        None,
    )?;
    let folded_head = NodeId::parse(&n2.id)?;
    let fold = DagNode::new(
        t.id.clone(),
        vec![folded_head],
        NodePayload::BranchFold {
            summary: "[Folded 2 nodes]\nuser: secret-1".to_owned(),
            folded_branch_head: folded_head,
            folded_count: 2,
        },
        50,
    )?;
    let tail = DagNode::new(
        t.id.clone(),
        vec![fold.id],
        NodePayload::Message {
            role: NodeRole::User,
            content: "tail-msg".to_owned(),
            provider_meta_json: None,
            sub_run_id: None,
            legacy_node_id: None,
        },
        60,
    )?;
    let head = storage.persist_branch_fold(&folded_head, &fold, &[tail], &[])?;

    let forked = storage.fork_thread(&t.id, head.to_hex().as_str(), &[])?;
    let forked_head = NodeId::parse(
        &forked
            .active_head_node_id
            .ok_or("missing forked active head")?,
    )?;
    let forked_dag = storage.load_thread_dag(&forked.id)?;
    let projected = project_folded_context(&forked_dag, &forked_head)?;
    assert_eq!(
        projected.first().map(|n| n.kind),
        Some(bistre_protocol::NodeKind::BranchFold)
    );
    let wire_records = project_dag_nodes_to_records(&projected);
    assert!(
        wire_records
            .first()
            .and_then(|r| r.provider_meta_json.as_deref())
            .is_some_and(|m| m.contains("\"branch_fold\":true"))
    );
    assert!(
        wire_records
            .first()
            .is_some_and(|r| r.content.contains("[Folded 2 nodes]"))
    );
    let unfolded = unfold_branch(&forked_dag, &forked_head)?;
    let recovered: Vec<&str> = unfolded
        .iter()
        .filter_map(|n| match n.payload.as_ref() {
            NodePayload::Message { content, .. } => Some(content.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(recovered, vec!["secret-1", "secret-2", "tail-msg"]);
    Ok(())
}

fn msg_payload(role: NodeRole, text: &str) -> NodePayload {
    NodePayload::Message {
        role,
        content: text.to_owned(),
        provider_meta_json: None,
        sub_run_id: None,
        legacy_node_id: None,
    }
}

struct PinnedFoldFixture {
    thread: String,
    m1: String,
    m2: String,
    head: String,
}

fn seed_pinned_fold_branch(
    storage: &StorageHandle,
) -> Result<PinnedFoldFixture, Box<dyn std::error::Error>> {
    let t = storage.create_thread(None, "PinnedFold", ThreadMode::Act, None, None)?;
    let p1 = storage.append_node(
        t.id.clone(),
        None,
        NodeRole::User,
        "pinned-intro".into(),
        None,
    )?;
    let m1 = storage.append_node(
        t.id.clone(),
        Some(p1.id.clone()),
        NodeRole::Assistant,
        "folded-step-1".into(),
        None,
    )?;
    let m2 = storage.append_node(
        t.id.clone(),
        Some(m1.id.clone()),
        NodeRole::User,
        "folded-step-2".into(),
        None,
    )?;
    let m2_id = NodeId::parse(&m2.id)?;
    let fold = DagNode::new(
        t.id.clone(),
        vec![NodeId::parse(&p1.id)?, m2_id],
        NodePayload::BranchFold {
            summary: "[Folded 2 nodes]".to_owned(),
            folded_branch_head: m2_id,
            folded_count: 2,
        },
        100,
    )?;
    storage.persist_branch_fold(&m2_id, &fold, &[], &[])?;
    let tail = storage.append_node(
        t.id.clone(),
        Some(fold.id.to_string()),
        NodeRole::Assistant,
        "tail-reply".into(),
        None,
    )?;
    Ok(PinnedFoldFixture {
        thread: t.id,
        m1: m1.id,
        m2: m2.id,
        head: tail.id,
    })
}

#[test]
fn pinned_fold_preserves_todos_on_branch() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("fold_todos.sqlite"))?;
    let fx = seed_pinned_fold_branch(&storage)?;

    let open_todo = storage.create_todo(CreateTodoInput {
        thread_id: fx.thread.clone(),
        title: "Open inside fold".to_owned(),
        created_at_node_id: Some(fx.m1.clone()),
        ..CreateTodoInput::default()
    })?;
    let done_todo = storage.create_todo(CreateTodoInput {
        thread_id: fx.thread.clone(),
        title: "Done inside fold".to_owned(),
        status: TodoStatus::Completed,
        created_at_node_id: Some(fx.m1),
        completed_at_node_id: Some(fx.m2),
        ..CreateTodoInput::default()
    })?;

    let branch_todos = storage.list_todos_for_branch(&fx.thread, Some(&fx.head))?;
    assert_eq!(branch_todos.len(), 2);
    let got_open = branch_todos
        .iter()
        .find(|item| item.id == open_todo.id)
        .ok_or("missing open todo")?;
    let got_done = branch_todos
        .iter()
        .find(|item| item.id == done_todo.id)
        .ok_or("missing done todo")?;
    assert_eq!(got_open.status, TodoStatus::Pending);
    assert_eq!(got_done.status, TodoStatus::Completed);
    Ok(())
}

#[test]
fn pinned_fold_active_export_omits_summary() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("fold_export.sqlite"))?;
    let fx = seed_pinned_fold_branch(&storage)?;

    let md = storage.export_thread_with_options(
        &fx.thread,
        "markdown",
        ThreadExportOptions::default(),
    )?;
    let p_intro = md.find("pinned-intro").ok_or("missing pinned-intro")?;
    let p_step1 = md.find("folded-step-1").ok_or("missing folded-step-1")?;
    let p_step2 = md.find("folded-step-2").ok_or("missing folded-step-2")?;
    let p_tail = md.find("tail-reply").ok_or("missing tail-reply")?;
    assert!(p_intro < p_step1 && p_step1 < p_step2 && p_step2 < p_tail);
    assert!(!md.contains("[Folded 2 nodes]"));
    Ok(())
}

#[test]
fn rewind_clear_prunes_kv_meta_checkpoints() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("rewind_clear.sqlite"))?;
    let t = storage.create_thread(None, "RewindClear", ThreadMode::Act, None, None)?;
    let n1 = storage.append_node(t.id.clone(), None, NodeRole::User, "m1".into(), None)?;
    let n2 = storage.append_node(
        t.id.clone(),
        Some(n1.id.clone()),
        NodeRole::Assistant,
        "m2".into(),
        None,
    )?;
    let n3 = storage.append_node(
        t.id.clone(),
        Some(n2.id.clone()),
        NodeRole::User,
        "m3".into(),
        None,
    )?;

    storage.set_kv_meta(format!("thread_context_start:{}", t.id), n2.id.clone())?;
    storage.set_kv_meta(
        format!("thread_pinned_nodes:{}", t.id),
        serde_json::json!([n1.id, n2.id]).to_string(),
    )?;
    storage.set_kv_meta(
        format!("thread_excluded:{}", t.id),
        serde_json::json!([n2.id]).to_string(),
    )?;
    storage.set_kv_meta(
        format!("thread_masked_tools:{}", t.id),
        serde_json::json!([n3.id]).to_string(),
    )?;
    storage.save_workspace_checkpoint(
        t.id.clone(),
        None,
        Some(n1.id.clone()),
        "a.rs".into(),
        "h0".into(),
        "h1".into(),
        b"a".to_vec(),
    )?;
    storage.save_workspace_checkpoint(
        t.id.clone(),
        None,
        Some(n2.id.clone()),
        "b.rs".into(),
        "h1".into(),
        "h2".into(),
        b"b".to_vec(),
    )?;

    storage.delete_from_node(t.id.clone(), n2.id)?;
    assert_eq!(
        storage.get_kv_meta(&format!("thread_context_start:{}", t.id))?,
        None
    );
    assert_eq!(
        storage.get_kv_meta(&format!("thread_excluded:{}", t.id))?,
        None
    );
    assert_eq!(
        storage.get_kv_meta(&format!("thread_masked_tools:{}", t.id))?,
        None
    );
    assert_eq!(
        storage.get_kv_meta(&format!("thread_pinned_nodes:{}", t.id))?,
        Some(serde_json::json!([n1.id]).to_string())
    );
    let cps = storage.list_checkpoints_metadata(&t.id, 10)?;
    assert_eq!(cps.len(), 1);
    assert_eq!(
        cps.first().and_then(|c| c.node_id.as_deref()),
        Some(n1.id.as_str())
    );

    storage.set_kv_meta(format!("thread_context_start:{}", t.id), n1.id.clone())?;
    storage.set_kv_meta(
        format!("thread_excluded:{}", t.id),
        serde_json::json!([n1.id]).to_string(),
    )?;
    storage.set_kv_meta(
        format!("thread_masked_tools:{}", t.id),
        serde_json::json!([n1.id]).to_string(),
    )?;
    storage.clear_thread_messages(t.id.clone())?;
    assert_eq!(
        storage.get_kv_meta(&format!("thread_context_start:{}", t.id))?,
        None
    );
    assert_eq!(
        storage.get_kv_meta(&format!("thread_pinned_nodes:{}", t.id))?,
        None
    );
    assert_eq!(
        storage.get_kv_meta(&format!("thread_excluded:{}", t.id))?,
        None
    );
    assert_eq!(
        storage.get_kv_meta(&format!("thread_masked_tools:{}", t.id))?,
        None
    );
    assert_eq!(storage.list_checkpoints_metadata(&t.id, 10)?.len(), 0);
    Ok(())
}

#[test]
fn nested_fold_unfolds_cycle_rejected() -> TestResult {
    let dir = tempdir()?;
    let db = dir.path().join("nested_fold.sqlite");
    let storage = StorageHandle::open(&db)?;
    let fx = seed_pinned_fold_branch(&storage)?;
    let p1 = storage
        .list_nodes(&fx.thread)?
        .first()
        .ok_or("missing p1")?
        .id
        .clone();
    let fx_head_id = NodeId::parse(&fx.head)?;
    let outer_fold = DagNode::new(
        fx.thread.clone(),
        vec![NodeId::parse(&p1)?, fx_head_id],
        NodePayload::BranchFold {
            summary: "[Outer fold]".to_owned(),
            folded_branch_head: fx_head_id,
            folded_count: 3,
        },
        200,
    )?;
    storage.persist_branch_fold(&fx_head_id, &outer_fold, &[], &[])?;
    let latest = storage.append_node(
        fx.thread.clone(),
        Some(outer_fold.id.to_string()),
        NodeRole::User,
        "outer-tail".into(),
        None,
    )?;

    let ids = storage.list_branch_node_ids(&fx.thread, &latest.id)?;
    assert!(ids.contains(&p1) && ids.contains(&fx.m1) && ids.contains(&fx.m2));
    assert!(ids.contains(&fx.head) && ids.contains(&latest.id));
    let md = storage.export_thread_with_options(
        &fx.thread,
        "markdown",
        ThreadExportOptions::default(),
    )?;
    assert!(md.contains("folded-step-1") && md.contains("outer-tail"));
    assert!(!md.contains("[Outer fold]") && !md.contains("[Folded 2 nodes]"));

    // Inject a cycle in dag_edges and verify InvalidInput instead of infinite loop.
    let conn = Connection::open(&db)?;
    conn.execute(
        "INSERT INTO dag_edges (thread_id, child_id, parent_id, ord) VALUES (?1, ?2, ?3, 0)",
        rusqlite::params![&fx.thread, &p1, &latest.id],
    )?;
    let err = storage
        .list_branch_node_ids(&fx.thread, &latest.id)
        .err()
        .ok_or("expected cycle error")?;
    assert_eq!(err.key, bistre_protocol::DiagnosticKey::InvalidInput);
    Ok(())
}

#[test]
fn put_dag_node_recovers_corrupt_fts() -> TestResult {
    let dir = tempdir()?;
    let db = dir.path().join("dag_fts.sqlite");
    let storage = StorageHandle::open(&db)?;
    let t = storage.create_thread(None, "DagFts", ThreadMode::Act, None, None)?;
    let root = DagNode::new(
        t.id.clone(),
        vec![],
        msg_payload(NodeRole::User, "alpha"),
        10,
    )?;
    storage.put_dag_node(root.clone())?;
    {
        let conn = Connection::open(&db)?;
        conn.execute("DELETE FROM nodes_fts_data WHERE id = 1", [])?;
    }
    let child = DagNode::new(
        t.id.clone(),
        vec![root.id],
        msg_payload(NodeRole::Assistant, "beta"),
        20,
    )?;
    let saved = storage.put_dag_node(child.clone())?;
    assert_eq!(saved.id, child.id);
    assert!(storage.get_dag_node(&t.id, &child.id)?.is_some());
    assert_eq!(
        storage.get_kv_meta("search.fts_stale")?.as_deref(),
        Some("1")
    );
    let conn = Connection::open(&db)?;
    let trigger_count: i64 = conn.query_row(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'trigger' AND name = 'nodes_ai'",
        [],
        |r| r.get(0),
    )?;
    assert_eq!(trigger_count, 0);
    Ok(())
}
