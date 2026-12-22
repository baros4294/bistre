//! Unit and integration tests for multi-file turn and checkpoint rewind (`tools/rewind.rs`).

use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;

use bistre_protocol::{
    DiagnosticKey, NodeRole, RewindFileAction, RewindMode, RewindTarget, ThreadMode,
    lock_or_recover,
};
use bistre_storage::StorageHandle;
use serde_json::json;
use tempfile::TempDir;

use super::{execute_workspace_rewind, preview_workspace_rewind, rewind_single_checkpoint};
use crate::tools::engine_ops::EngineRewindClient as _;
use crate::tools::{ReadLedger, tool_edit_with_mode};

type TestResult = Result<(), Box<dyn std::error::Error>>;
type WorkspaceFixture = (TempDir, Arc<StorageHandle>, PathBuf, String);

fn setup_workspace() -> Result<WorkspaceFixture, Box<dyn std::error::Error>> {
    let tmp = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(tmp.path().join("rewind.sqlite3"))?;
    let thread = storage.create_thread(None, "Rewind", ThreadMode::Act, None, None)?;
    let ws = tmp.path().join("ws");
    std::fs::create_dir_all(ws.join("src"))?;
    bistre_protocol::atomic_write_bytes(&ws.join("src/a.txt"), b"v0\nkeep\n")?;
    bistre_protocol::atomic_write_bytes(&ws.join("src/del.txt"), b"remove me\n")?;
    Ok((tmp, storage, ws, thread.id))
}

fn append_turn(
    storage: &StorageHandle,
    tid: &str,
    parent: Option<String>,
    user_text: &str,
    asst_text: &str,
) -> Result<(String, String), Box<dyn std::error::Error>> {
    let u = storage.append_node(
        tid.to_owned(),
        parent,
        NodeRole::User,
        user_text.into(),
        None,
    )?;
    let a = storage.append_node(
        tid.to_owned(),
        Some(u.id.clone()),
        NodeRole::Assistant,
        asst_text.into(),
        None,
    )?;
    Ok((u.id, a.id))
}

fn seed_two_turn_edits(
    storage: &StorageHandle,
    ws: &PathBuf,
    tid: &str,
) -> Result<(String, String), Box<dyn std::error::Error>> {
    let ledger = ReadLedger::default();
    let (u1_id, a1_id) = append_turn(storage, tid, None, "Turn 1", "E1")?;
    let (_u2_id, a2_id) = append_turn(storage, tid, Some(a1_id.clone()), "Turn 2", "E2")?;
    let u1_id_ret = u1_id;
    let a1 = bistre_protocol::NodeRecord {
        id: a1_id.clone(),
        thread_id: tid.to_owned(),
        parent_id: None,
        role: NodeRole::Assistant,
        content: String::new(),
        provider_meta_json: None,
        created_at_ms: 0,
    };
    let a2_id_ref = a2_id;
    let out = tool_edit_with_mode(
        storage,
        ws,
        tid,
        Some("r1"),
        Some(&a1.id),
        "src/a.txt",
        "v0",
        "v1",
        None,
        false,
    )?;
    assert!(out.ok);
    let out = crate::fs_tools::run(
        storage,
        &ledger,
        std::slice::from_ref(ws),
        (tid, Some("r1"), Some(&a1.id)),
        "fs_write",
        &json!({ "path": "src/new.txt", "content": "created\n" }),
    )?;
    assert!(out.ok);
    let out = tool_edit_with_mode(
        storage,
        ws,
        tid,
        Some("r2"),
        Some(&a2_id_ref),
        "src/a.txt",
        "v1",
        "v2",
        None,
        false,
    )?;
    assert!(out.ok);
    ledger.record(
        tid,
        "src/new.txt",
        &crate::tools::bytes_blake3(b"created\n"),
    );
    let out = crate::fs_tools::run(
        storage,
        &ledger,
        std::slice::from_ref(ws),
        (tid, Some("r2"), Some(&a2_id_ref)),
        "fs_move",
        &json!({ "from": "src/new.txt", "to": "src/moved.txt" }),
    )?;
    assert!(out.ok);
    ledger.record(
        tid,
        "src/del.txt",
        &crate::tools::bytes_blake3(b"remove me\n"),
    );
    let out = crate::fs_tools::run(
        storage,
        &ledger,
        std::slice::from_ref(ws),
        (tid, Some("r2"), Some(&a2_id_ref)),
        "fs_delete",
        &json!({ "path": "src/del.txt" }),
    )?;
    assert!(out.ok);
    Ok((u1_id_ret, a1.id))
}

#[test]
fn records_node_id_and_previews_multi_turn_diffs_without_false_conflicts() -> TestResult {
    let (_tmp, storage, ws, tid) = setup_workspace()?;
    let (u1_id, a1_id) = seed_two_turn_edits(&storage, &ws, &tid)?;
    let mut metas = storage.list_checkpoints_metadata(&tid, 50)?;
    metas.sort_by(|a, b| (a.created_at_ms, &a.id).cmp(&(b.created_at_ms, &b.id)));
    assert_eq!(metas.len(), 6);
    assert_eq!(
        metas.first().and_then(|m| m.node_id.as_deref()),
        Some(a1_id.as_str())
    );

    let target = RewindTarget::Turn { node_id: u1_id };
    let preview = preview_workspace_rewind(&storage, &ws, &tid, &target, false)?;
    assert!(!preview.has_conflicts);
    assert_eq!(preview.files.len(), 3);
    let a_prev = preview
        .files
        .iter()
        .find(|f| f.file_path == "src/a.txt")
        .ok_or("a.txt")?;
    assert_eq!(a_prev.action, RewindFileAction::Restore);
    assert!(a_prev.diff_text.contains("-v2") && a_prev.diff_text.contains("+v0"));
    let moved_prev = preview
        .files
        .iter()
        .find(|f| f.file_path == "src/moved.txt")
        .ok_or("moved")?;
    assert_eq!(moved_prev.action, RewindFileAction::Delete);
    let del_prev = preview
        .files
        .iter()
        .find(|f| f.file_path == "src/del.txt")
        .ok_or("del")?;
    assert_eq!(del_prev.action, RewindFileAction::Recreate);
    Ok(())
}

#[test]
fn executes_multi_turn_rewind_and_captures_undoable_safety_snapshots() -> TestResult {
    let (_tmp, storage, ws, tid) = setup_workspace()?;
    let (u1_id, _) = seed_two_turn_edits(&storage, &ws, &tid)?;
    let target = RewindTarget::Turn { node_id: u1_id };
    let res = execute_workspace_rewind(
        &storage,
        &ws,
        &tid,
        &target,
        &HashSet::new(),
        &HashSet::new(),
    )?;
    assert_eq!(res.restored_files.len(), 3);
    assert_eq!(res.safety_checkpoint_ids.len(), 3);
    assert_eq!(std::fs::read_to_string(ws.join("src/a.txt"))?, "v0\nkeep\n");
    assert_eq!(
        std::fs::read_to_string(ws.join("src/del.txt"))?,
        "remove me\n"
    );
    assert!(std::fs::symlink_metadata(ws.join("src/moved.txt")).is_err());
    assert!(std::fs::symlink_metadata(ws.join("src/new.txt")).is_err());

    let a_safety = res
        .safety_checkpoint_ids
        .iter()
        .zip(res.restored_files.iter())
        .find(|(_, p)| p.as_str() == "src/a.txt")
        .map(|(id, _)| id.clone())
        .ok_or("missing safety checkpoint")?;
    assert_eq!(
        rewind_single_checkpoint(&storage, &ws, &a_safety)?,
        "src/a.txt"
    );
    assert_eq!(std::fs::read_to_string(ws.join("src/a.txt"))?, "v2\nkeep\n");
    Ok(())
}

#[test]
fn detects_external_conflicts_and_honors_skip_or_explicit_overwrite() -> TestResult {
    let (_tmp, storage, ws, tid) = setup_workspace()?;
    let u1 = storage.append_node(tid.clone(), None, NodeRole::User, "Turn 1".into(), None)?;
    let a1 = storage.append_node(
        tid.clone(),
        Some(u1.id.clone()),
        NodeRole::Assistant,
        "Edit".into(),
        None,
    )?;
    let out = tool_edit_with_mode(
        &storage,
        &ws,
        &tid,
        Some("r1"),
        Some(&a1.id),
        "src/a.txt",
        "v0",
        "v1",
        None,
        false,
    )?;
    assert!(out.ok);

    bistre_protocol::atomic_write_bytes(&ws.join("src/a.txt"), b"external-edit\nkeep\n")?;
    let target = RewindTarget::Turn { node_id: u1.id };
    let preview = preview_workspace_rewind(&storage, &ws, &tid, &target, false)?;
    let first = preview.files.first().ok_or("missing file preview")?;
    assert!(preview.has_conflicts && first.has_external_conflict);
    assert!(first.diff_text.contains("-external-edit") && first.diff_text.contains("+v0"));

    let blocked = execute_workspace_rewind(
        &storage,
        &ws,
        &tid,
        &target,
        &HashSet::new(),
        &HashSet::new(),
    );
    assert_eq!(
        blocked.err().map(|e| e.key),
        Some(DiagnosticKey::ToolStaleRead)
    );
    assert_eq!(
        std::fs::read_to_string(ws.join("src/a.txt"))?,
        "external-edit\nkeep\n"
    );

    let skip_set: HashSet<String> = ["src/a.txt".to_owned()].into_iter().collect();
    let skipped =
        execute_workspace_rewind(&storage, &ws, &tid, &target, &HashSet::new(), &skip_set)?;
    assert_eq!(skipped.skipped_files, vec!["src/a.txt".to_owned()]);
    assert_eq!(
        std::fs::read_to_string(ws.join("src/a.txt"))?,
        "external-edit\nkeep\n"
    );

    let forced =
        execute_workspace_rewind(&storage, &ws, &tid, &target, &skip_set, &HashSet::new())?;
    assert_eq!(forced.restored_files, vec!["src/a.txt".to_owned()]);
    assert_eq!(std::fs::read_to_string(ws.join("src/a.txt"))?, "v0\nkeep\n");
    Ok(())
}

#[tokio::test]
async fn engine_execute_rewind_blocks_active_run_invalidates_ledger_and_honors_modes() -> TestResult
{
    let tmp = tempfile::tempdir()?;
    let engine =
        crate::InProcessEngine::open_for_test(tmp.path(), crate::http_clients::provider_client()?)?;
    let ws = tmp.path().join("ws");
    std::fs::create_dir_all(&ws)?;
    bistre_protocol::atomic_write_bytes(&ws.join("f.txt"), b"before\n")?;
    let thread = engine
        .storage
        .create_thread(None, "Modes", ThreadMode::Act, None, None)?;
    let (u1_id, a1_id) = append_turn(&engine.storage, &thread.id, None, "First", "Done")?;
    let out = tool_edit_with_mode(
        &engine.storage,
        &ws,
        &thread.id,
        Some("r1"),
        Some(&a1_id),
        "f.txt",
        "before",
        "after",
        None,
        false,
    )?;
    assert!(out.ok);
    engine
        .read_ledger
        .record(&thread.id, "f.txt", &crate::tools::bytes_blake3(b"after\n"));

    lock_or_recover(&engine.cancellations, "cancellations")
        .insert(thread.id.clone(), Arc::new(AtomicBool::new(false)));
    let ws_str = ws.to_string_lossy().into_owned();
    let target = RewindTarget::Turn { node_id: u1_id };
    let preview = engine
        .preview_rewind(thread.id.clone(), ws_str.clone(), target.clone())
        .await?;
    assert!(preview.active_run_blocking);
    let blocked = engine
        .execute_rewind(
            thread.id.clone(),
            ws_str.clone(),
            target.clone(),
            RewindMode::CodeAndConversation,
            Vec::new(),
            Vec::new(),
        )
        .await;
    assert_eq!(
        blocked.err().map(|e| e.key),
        Some(DiagnosticKey::RuntimeAlreadyRunning)
    );
    lock_or_recover(&engine.cancellations, "cancellations").remove(&thread.id);

    let code_only = engine
        .execute_rewind(
            thread.id.clone(),
            ws_str.clone(),
            target.clone(),
            RewindMode::CodeOnly,
            Vec::new(),
            Vec::new(),
        )
        .await?;
    assert_eq!(code_only.restored_files, vec!["f.txt".to_owned()]);
    assert!(!code_only.conversation_rewound && !engine.read_ledger.has_read(&thread.id, "f.txt"));
    assert_eq!(std::fs::read_to_string(ws.join("f.txt"))?, "before\n");
    assert_eq!(engine.storage.list_nodes(&thread.id)?.len(), 2);

    bistre_protocol::atomic_write_bytes(&ws.join("f.txt"), b"untouched\n")?;
    let conv_only = engine
        .execute_rewind(
            thread.id.clone(),
            ws_str,
            target,
            RewindMode::ConversationOnly,
            Vec::new(),
            Vec::new(),
        )
        .await?;
    assert!(conv_only.restored_files.is_empty() && conv_only.conversation_rewound);
    assert_eq!(std::fs::read_to_string(ws.join("f.txt"))?, "untouched\n");
    assert_eq!(engine.storage.list_nodes(&thread.id)?.len(), 0);
    Ok(())
}

#[tokio::test]
async fn get_checkpoint_diff_returns_forward_diff_without_modifying_disk() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine =
        crate::InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    let ws = dir.path().join("ws");
    std::fs::create_dir_all(&ws)?;
    bistre_protocol::atomic_write_bytes(&ws.join("note.txt"), b"alpha\nbeta\n")?;
    let thread = engine
        .storage
        .create_thread(None, "Diff", ThreadMode::Act, None, None)?;
    let out = tool_edit_with_mode(
        &engine.storage,
        &ws,
        &thread.id,
        Some("r1"),
        None,
        "note.txt",
        "beta",
        "gamma\ndelta",
        None,
        false,
    )?;
    assert!(out.ok);
    let cp_id = out.checkpoint_id.ok_or("missing checkpoint id")?;
    let diff = engine
        .get_checkpoint_diff(ws.to_string_lossy().into_owned(), cp_id)
        .await?
        .ok_or("missing checkpoint diff")?;
    assert!(diff.contains("-beta"));
    assert!(diff.contains("+gamma"));
    assert!(diff.contains("+delta"));
    assert_eq!(
        std::fs::read_to_string(ws.join("note.txt"))?,
        "alpha\ngamma\ndelta\n"
    );
    Ok(())
}
