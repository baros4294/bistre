//! Unit and integration tests for multi-file turn and checkpoint rewind (`tools/rewind.rs`).

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use bistre_protocol::{
    DiagnosticKey, NodeRole, RewindFileAction, RewindMode, RewindTarget, ThreadMode,
};
use bistre_storage::StorageHandle;
use bistre_storage::failpoints::{FailAction, FailpointScope};
use serde_json::json;
use tempfile::TempDir;

use super::{
    build_file_plans_with_case_fold, checkpoint_forward_diff, execute_workspace_rewind,
    execute_workspace_rewind_tracked_with_case_fold, preview_workspace_rewind,
    preview_workspace_rewind_with_case_fold, rewind_single_checkpoint,
};
use crate::agent_context::{WorkspaceToolRun, run_workspace_file_tool};
use crate::tools::engine_ops::EngineRewindClient as _;
use crate::tools::{ReadLedger, tool_edit_with_mode};

type TestResult = Result<(), Box<dyn std::error::Error>>;
type WorkspaceFixture = (TempDir, Arc<StorageHandle>, PathBuf, String);
type MultiRootFixture = (TempDir, Arc<StorageHandle>, PathBuf, PathBuf, String);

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

fn edit_file(
    storage: &StorageHandle,
    ws: &Path,
    ctx: (&str, Option<&str>, Option<&str>),
    change: (&str, &str, &str),
) -> Result<crate::tools::ToolExecutionOutput, Box<dyn std::error::Error>> {
    let (tid, run, node) = ctx;
    let (path, old, new) = change;
    let out = tool_edit_with_mode(storage, ws, tid, run, node, path, old, new, None, false)?;
    assert!(out.ok);
    Ok(out)
}

fn seed_two_turn_edits(
    storage: &StorageHandle,
    ws: &PathBuf,
    tid: &str,
) -> Result<(String, String), Box<dyn std::error::Error>> {
    let ledger = ReadLedger::default();
    let (u1_id, a1_id) = append_turn(storage, tid, None, "Turn 1", "E1")?;
    let (_u2_id, a2_id) = append_turn(storage, tid, Some(a1_id.clone()), "Turn 2", "E2")?;
    let run_fs = |run, node, tool, args| -> TestResult {
        let out = crate::fs_tools::run(
            storage,
            &ledger,
            std::slice::from_ref(ws),
            (tid, Some(run), Some(node)),
            tool,
            &args,
        )?;
        assert!(out.ok);
        Ok(())
    };
    edit_file(
        storage,
        ws,
        (tid, Some("r1"), Some(&a1_id)),
        ("src/a.txt", "v0", "v1"),
    )?;
    run_fs(
        "r1",
        &a1_id,
        "write",
        json!({ "path": "src/new.txt", "content": "created\n" }),
    )?;
    edit_file(
        storage,
        ws,
        (tid, Some("r2"), Some(&a2_id)),
        ("src/a.txt", "v1", "v2"),
    )?;
    ledger.record(
        tid,
        "src/new.txt",
        &crate::tools::bytes_blake3(b"created\n"),
    );
    run_fs(
        "r2",
        &a2_id,
        "fs_move",
        json!({ "from": "src/new.txt", "to": "src/moved.txt" }),
    )?;
    ledger.record(
        tid,
        "src/del.txt",
        &crate::tools::bytes_blake3(b"remove me\n"),
    );
    run_fs("r2", &a2_id, "fs_delete", json!({ "path": "src/del.txt" }))?;
    Ok((u1_id, a1_id))
}

#[test]
fn records_node_id_previews_multi_turn_diffs_without_false() -> TestResult {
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
    let preview =
        preview_workspace_rewind(&storage, std::slice::from_ref(&ws), &tid, &target, false)?;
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
fn executes_multi_turn_rewind_captures_undoable_safety_snapshots() -> TestResult {
    let (_tmp, storage, ws, tid) = setup_workspace()?;
    let (u1_id, _) = seed_two_turn_edits(&storage, &ws, &tid)?;
    let target = RewindTarget::Turn { node_id: u1_id };
    let res = execute_workspace_rewind(
        &storage,
        std::slice::from_ref(&ws),
        &tid,
        &target,
        &HashSet::new(),
        &HashSet::new(),
    )?;
    assert_eq!(res.restored_files.len(), 3);
    assert_eq!(res.safety_checkpoint_ids.len(), 3);
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "v0\nkeep\n"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/del.txt"), 16 * 1024 * 1024)?,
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
        rewind_single_checkpoint(&storage, std::slice::from_ref(&ws), &a_safety)?,
        "src/a.txt"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "v2\nkeep\n"
    );
    Ok(())
}

#[test]
fn detects_external_conflicts_honors_skip_or_explicit_overwrite() -> TestResult {
    let (_tmp, storage, ws, tid) = setup_workspace()?;
    let (u1_id, a1_id) = append_turn(&storage, &tid, None, "Turn 1", "Edit")?;
    edit_file(
        &storage,
        &ws,
        (&tid, Some("r1"), Some(&a1_id)),
        ("src/a.txt", "v0", "v1"),
    )?;

    bistre_protocol::atomic_write_bytes(&ws.join("src/a.txt"), b"external-edit\nkeep\n")?;
    let target = RewindTarget::Turn { node_id: u1_id };
    let preview =
        preview_workspace_rewind(&storage, std::slice::from_ref(&ws), &tid, &target, false)?;
    let first = preview.files.first().ok_or("missing file preview")?;
    assert!(preview.has_conflicts && first.has_external_conflict);
    assert!(first.diff_text.contains("-external-edit") && first.diff_text.contains("+v0"));

    let empty = HashSet::new();
    let ws_roots = std::slice::from_ref(&ws);
    let blocked = execute_workspace_rewind(&storage, ws_roots, &tid, &target, &empty, &empty);
    assert_eq!(
        blocked.err().map(|e| e.key),
        Some(DiagnosticKey::ToolStaleRead)
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "external-edit\nkeep\n"
    );

    let skip_set: HashSet<String> = ["src/a.txt".to_owned()].into_iter().collect();
    let skipped = execute_workspace_rewind(&storage, ws_roots, &tid, &target, &empty, &skip_set)?;
    assert_eq!(skipped.skipped_files, vec!["src/a.txt".to_owned()]);
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "external-edit\nkeep\n"
    );

    let forced = execute_workspace_rewind(&storage, ws_roots, &tid, &target, &skip_set, &empty)?;
    assert_eq!(forced.restored_files, vec!["src/a.txt".to_owned()]);
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "v0\nkeep\n"
    );
    Ok(())
}

#[tokio::test]
async fn engine_execute_rewind_blocks_active_run_invalidates_ledger() -> TestResult {
    let tmp = tempfile::tempdir()?;
    let engine = crate::InProcessEngine::open_for_test(
        tmp.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let ws = tmp.path().join("ws");
    std::fs::create_dir_all(&ws)?;
    bistre_protocol::atomic_write_bytes(&ws.join("f.txt"), b"before\n")?;
    let thread = engine
        .storage
        .create_thread(None, "Modes", ThreadMode::Act, None, None)?;
    let (u1_id, a1_id) = append_turn(&engine.storage, &thread.id, None, "First", "Done")?;
    edit_file(
        &engine.storage,
        &ws,
        (&thread.id, Some("r1"), Some(&a1_id)),
        ("f.txt", "before", "after"),
    )?;
    engine
        .read_ledger
        .record(&thread.id, "f.txt", &crate::tools::bytes_blake3(b"after\n"));

    let (_cancel_flag, done_tx) = engine.run_registry.register(
        &thread.id,
        "rewind-test-run".to_owned(),
        Arc::new(tokio::sync::Notify::new()),
    );
    let ws_str = ws.to_string_lossy().into_owned();
    let target = RewindTarget::Turn { node_id: u1_id };
    let preview = engine
        .preview_rewind(thread.id.clone(), ws_str.clone(), target.clone())
        .await?;
    assert!(preview.active_run_blocking);
    let exec = |mode| {
        engine.execute_rewind(
            thread.id.clone(),
            ws_str.clone(),
            target.clone(),
            mode,
            Vec::new(),
            Vec::new(),
        )
    };
    let blocked = exec(RewindMode::CodeAndConversation).await;
    assert_eq!(
        blocked.err().map(|e| e.key),
        Some(DiagnosticKey::RuntimeAlreadyRunning)
    );
    engine
        .run_registry
        .detach_slot(&thread.id, "rewind-test-run", done_tx)
        .complete();

    let code_only = exec(RewindMode::CodeOnly).await?;
    assert_eq!(code_only.restored_files, vec!["f.txt".to_owned()]);
    assert!(!code_only.conversation_rewound && !engine.read_ledger.has_read(&thread.id, "f.txt"));
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("f.txt"), 16 * 1024 * 1024)?,
        "before\n"
    );
    assert_eq!(engine.storage.list_nodes(&thread.id)?.len(), 2);

    bistre_protocol::atomic_write_bytes(&ws.join("f.txt"), b"untouched\n")?;
    let conv_only = exec(RewindMode::ConversationOnly).await?;
    assert!(conv_only.restored_files.is_empty() && conv_only.conversation_rewound);
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("f.txt"), 16 * 1024 * 1024)?,
        "untouched\n"
    );
    assert_eq!(engine.storage.list_nodes(&thread.id)?.len(), 0);
    Ok(())
}

#[tokio::test]
async fn checkpoint_diff_returns_forward_patch_readonly() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = crate::InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let ws = dir.path().join("ws");
    std::fs::create_dir_all(&ws)?;
    bistre_protocol::atomic_write_bytes(&ws.join("note.txt"), b"alpha\nbeta\n")?;
    let thread = engine
        .storage
        .create_thread(None, "Diff", ThreadMode::Act, None, None)?;
    let out = edit_file(
        &engine.storage,
        &ws,
        (&thread.id, Some("r1"), None),
        ("note.txt", "beta", "gamma\ndelta"),
    )?;
    let cp_id = out.checkpoint_id.ok_or("missing checkpoint id")?;
    let diff = engine
        .get_checkpoint_diff(ws.to_string_lossy().into_owned(), cp_id)
        .await?
        .ok_or("missing checkpoint diff")?;
    assert!(diff.contains("-beta") && diff.contains("+gamma") && diff.contains("+delta"));
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("note.txt"), 16 * 1024 * 1024)?,
        "alpha\ngamma\ndelta\n"
    );
    Ok(())
}

#[test]
fn preflight_conflict_aborts_before_disk_writes() -> TestResult {
    let (_tmp, storage, ws, tid) = setup_workspace()?;
    bistre_protocol::atomic_write_bytes(&ws.join("src/b.txt"), b"b0\n")?;
    let (u1_id, a1_id) = append_turn(&storage, &tid, None, "Turn 1", "Multi-edit")?;
    edit_file(
        &storage,
        &ws,
        (&tid, Some("r1"), Some(&a1_id)),
        ("src/a.txt", "v0", "v1"),
    )?;
    edit_file(
        &storage,
        &ws,
        (&tid, Some("r1"), Some(&a1_id)),
        ("src/b.txt", "b0", "b1"),
    )?;
    // Plans execute in reverse chronological order: src/b.txt first, src/a.txt second.
    bistre_protocol::atomic_write_bytes(&ws.join("src/a.txt"), b"external-a\nkeep\n")?;
    let cp_count_before = storage.list_checkpoints_metadata(&tid, 50)?.len();

    let target = RewindTarget::Turn { node_id: u1_id };
    let empty = HashSet::new();
    let err = execute_workspace_rewind(
        &storage,
        std::slice::from_ref(&ws),
        &tid,
        &target,
        &empty,
        &empty,
    );
    assert_eq!(err.err().map(|e| e.key), Some(DiagnosticKey::ToolStaleRead));
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/b.txt"), 16 * 1024 * 1024)?,
        "b1\n"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "external-a\nkeep\n"
    );
    assert_eq!(
        storage.list_checkpoints_metadata(&tid, 50)?.len(),
        cp_count_before
    );
    Ok(())
}

#[test]
fn preflight_missing_blob_leaves_files_untouched() -> TestResult {
    let (_tmp, storage, ws, tid) = setup_workspace()?;
    bistre_protocol::atomic_write_bytes(&ws.join("src/b.txt"), b"b0\n")?;
    let (u1_id, a1_id) = append_turn(&storage, &tid, None, "Turn 1", "Multi-edit")?;
    edit_file(
        &storage,
        &ws,
        (&tid, Some("r1"), Some(&a1_id)),
        ("src/a.txt", "v0", "v1"),
    )?;
    edit_file(
        &storage,
        &ws,
        (&tid, Some("r1"), Some(&a1_id)),
        ("src/b.txt", "b0", "b1"),
    )?;
    let cp_count_before = storage.list_checkpoints_metadata(&tid, 50)?.len();

    let target = RewindTarget::Turn { node_id: u1_id };
    let empty = HashSet::new();
    let err = {
        let mut fp = FailpointScope::new();
        fp.arm_once_current_thread("rewind_missing_target_blob", FailAction::Hit, 1);
        execute_workspace_rewind(
            &storage,
            std::slice::from_ref(&ws),
            &tid,
            &target,
            &empty,
            &empty,
        )
    };
    assert_eq!(
        err.err().map(|e| e.key),
        Some(DiagnosticKey::StorageNotFound)
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/b.txt"), 16 * 1024 * 1024)?,
        "b1\n"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "v1\nkeep\n"
    );
    assert_eq!(
        storage.list_checkpoints_metadata(&tid, 50)?.len(),
        cp_count_before
    );
    Ok(())
}

#[test]
fn apply_failure_rolls_back_reverse_order() -> TestResult {
    let (_tmp, storage, ws, tid) = setup_workspace()?;
    let (u1_id, _) = seed_two_turn_edits(&storage, &ws, &tid)?;
    // Reverse-chronological plan order: src/del.txt (absent -> recreate),
    // src/moved.txt (present -> delete), src/a.txt (present -> restore, fails on 3rd apply).
    assert!(std::fs::symlink_metadata(ws.join("src/del.txt")).is_err());
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/moved.txt"), 16 * 1024 * 1024)?,
        "created\n"
    );

    let cp_count_before = storage.list_checkpoints_metadata(&tid, 50)?.len();
    let target = RewindTarget::Turn { node_id: u1_id };
    let empty = HashSet::new();
    let err = {
        let mut fp = FailpointScope::new();
        fp.arm_once_current_thread("rewind_apply_file", FailAction::Error, 2);
        execute_workspace_rewind(
            &storage,
            std::slice::from_ref(&ws),
            &tid,
            &target,
            &empty,
            &empty,
        )
    };
    assert_eq!(err.err().map(|e| e.key), Some(DiagnosticKey::InternalError));
    assert!(std::fs::symlink_metadata(ws.join("src/del.txt")).is_err());
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/moved.txt"), 16 * 1024 * 1024)?,
        "created\n"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "v2\nkeep\n"
    );
    assert_eq!(
        storage.list_checkpoints_metadata(&tid, 50)?.len(),
        cp_count_before
    );

    let retried = execute_workspace_rewind(
        &storage,
        std::slice::from_ref(&ws),
        &tid,
        &target,
        &empty,
        &empty,
    )?;
    assert_eq!(retried.restored_files.len(), 3);
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "v0\nkeep\n"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/del.txt"), 16 * 1024 * 1024)?,
        "remove me\n"
    );
    assert!(std::fs::symlink_metadata(ws.join("src/moved.txt")).is_err());
    Ok(())
}

#[test]
fn turn_rewind_excludes_earlier_turn_safety_checkpoints() -> TestResult {
    let (_tmp, storage, ws, tid) = setup_workspace()?;
    bistre_protocol::atomic_write_bytes(&ws.join("src/b.txt"), b"b0\n")?;
    let (_u1_id, a1_id) = append_turn(&storage, &tid, None, "Turn 1", "Edit a")?;
    let (u2_id, a2_id) = append_turn(&storage, &tid, Some(a1_id.clone()), "Turn 2", "Edit b")?;

    let turn1_edit = edit_file(
        &storage,
        &ws,
        (&tid, Some("r1"), Some(&a1_id)),
        ("src/a.txt", "v0", "v1"),
    )?;
    edit_file(
        &storage,
        &ws,
        (&tid, Some("r2"), Some(&a2_id)),
        ("src/b.txt", "b0", "b1"),
    )?;

    let cp_a = turn1_edit
        .checkpoint_id
        .ok_or("missing turn 1 checkpoint")?;
    let ws_roots = std::slice::from_ref(&ws);
    assert_eq!(
        rewind_single_checkpoint(&storage, ws_roots, &cp_a)?,
        "src/a.txt"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "v0\nkeep\n"
    );

    let turn2_target = RewindTarget::Turn { node_id: u2_id };
    let preview = preview_workspace_rewind(&storage, ws_roots, &tid, &turn2_target, false)?;
    assert!(!preview.files.iter().any(|f| f.file_path == "src/a.txt"));
    assert_eq!(preview.files.len(), 1);
    assert_eq!(
        preview.files.first().map(|f| f.file_path.as_str()),
        Some("src/b.txt")
    );

    let empty = HashSet::new();
    let res = execute_workspace_rewind(&storage, ws_roots, &tid, &turn2_target, &empty, &empty)?;
    assert_eq!(res.restored_files, vec!["src/b.txt".to_owned()]);
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "v0\nkeep\n"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/b.txt"), 16 * 1024 * 1024)?,
        "b0\n"
    );
    Ok(())
}

#[tokio::test]
async fn engine_rewind_failure_invalidates_read_ledger() -> TestResult {
    let tmp = tempfile::tempdir()?;
    let engine = crate::InProcessEngine::open_for_test(
        tmp.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let ws = tmp.path().join("ws");
    std::fs::create_dir_all(ws.join("src"))?;
    bistre_protocol::atomic_write_bytes(&ws.join("src/engine_rb_fail.txt"), b"a0\n")?;
    bistre_protocol::atomic_write_bytes(&ws.join("src/engine_rb_first.txt"), b"b0\n")?;
    let thread = engine
        .storage
        .create_thread(None, "Rollback", ThreadMode::Act, None, None)?;
    let (u1_id, a1_id) = append_turn(&engine.storage, &thread.id, None, "First", "Done")?;
    edit_file(
        &engine.storage,
        &ws,
        (&thread.id, Some("r1"), Some(&a1_id)),
        ("src/engine_rb_fail.txt", "a0", "a1"),
    )?;
    edit_file(
        &engine.storage,
        &ws,
        (&thread.id, Some("r1"), Some(&a1_id)),
        ("src/engine_rb_first.txt", "b0", "b1"),
    )?;
    engine.read_ledger.record(
        &thread.id,
        "src/engine_rb_fail.txt",
        &crate::tools::bytes_blake3(b"a1\n"),
    );
    engine.read_ledger.record(
        &thread.id,
        "src/engine_rb_first.txt",
        &crate::tools::bytes_blake3(b"b1\n"),
    );

    let err = {
        let mut fp = FailpointScope::new();
        fp.arm_once(
            "rewind_apply_file:src/engine_rb_fail.txt",
            FailAction::Error,
            0,
        );
        engine
            .execute_rewind(
                thread.id.clone(),
                ws.to_string_lossy().into_owned(),
                RewindTarget::Turn { node_id: u1_id },
                RewindMode::CodeAndConversation,
                Vec::new(),
                Vec::new(),
            )
            .await
    };
    assert_eq!(err.err().map(|e| e.key), Some(DiagnosticKey::InternalError));
    assert_eq!(
        bistre_protocol::read_bounded_to_string(
            &ws.join("src/engine_rb_first.txt"),
            16 * 1024 * 1024
        )?,
        "b1\n"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(
            &ws.join("src/engine_rb_fail.txt"),
            16 * 1024 * 1024
        )?,
        "a1\n"
    );
    assert!(
        !engine
            .read_ledger
            .has_read(&thread.id, "src/engine_rb_first.txt")
    );
    assert!(
        !engine
            .read_ledger
            .has_read(&thread.id, "src/engine_rb_fail.txt")
    );
    assert_eq!(engine.storage.list_nodes(&thread.id)?.len(), 2);
    Ok(())
}

fn setup_multi_root_workspace() -> Result<MultiRootFixture, Box<dyn std::error::Error>> {
    let tmp = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(tmp.path().join("multi.sqlite3"))?;
    let thread = storage.create_thread(None, "MultiRoot", ThreadMode::Act, None, None)?;
    let app = tmp.path().join("app");
    let lib = tmp.path().join("lib");
    std::fs::create_dir_all(app.join("src"))?;
    std::fs::create_dir_all(lib.join("src"))?;
    bistre_protocol::atomic_write_bytes(&app.join("Cargo.toml"), b"name = \"app\"\n")?;
    bistre_protocol::atomic_write_bytes(&app.join("src/helper.rs"), b"pub fn app_helper() {}\n")?;
    bistre_protocol::atomic_write_bytes(&app.join("src/del.rs"), b"pub fn keep_app() {}\n")?;
    bistre_protocol::atomic_write_bytes(&lib.join("Cargo.toml"), b"name = \"lib\"\n")?;
    bistre_protocol::atomic_write_bytes(&lib.join("src/del.rs"), b"pub fn lib_del() {}\n")?;
    Ok((tmp, storage, app, lib, thread.id))
}

#[test]
fn multi_root_secondary_edit_create_delete_rewind_leaves_primary() -> TestResult {
    let (_tmp, storage, app, lib, tid) = setup_multi_root_workspace()?;
    let roots = vec![app.clone(), lib.clone()];
    let ledger = ReadLedger::default();
    let (u1_id, a1_id) = append_turn(&storage, &tid, None, "Edit lib", "Done")?;
    let ctx = WorkspaceToolRun {
        storage: &storage,
        read_ledger: &ledger,
        roots: &roots,
        thread_id: &tid,
        run_id: Some("r1"),
        node_id: Some(&a1_id),
        data_dir: None,
    };

    let edit_out = run_workspace_file_tool(
        &ctx,
        "edit",
        &json!({ "path": "lib/Cargo.toml", "target": "lib", "replacement": "lib-v2" }),
    )?;
    run_workspace_file_tool(
        &ctx,
        "write",
        &json!({ "path": "lib/src/helper.rs", "content": "pub fn lib_helper() {}\n" }),
    )?;
    run_workspace_file_tool(&ctx, "fs_delete", &json!({ "path": "lib/src/del.rs" }))?;

    let edit_cp = edit_out.checkpoint_id.ok_or("missing edit checkpoint")?;
    let diff = checkpoint_forward_diff(&storage, &roots, &edit_cp)?
        .ok_or("missing secondary-root forward diff")?;
    assert!(diff.contains("-name = \"lib\"") && diff.contains("+name = \"lib-v2\""));

    let target = RewindTarget::Turn { node_id: u1_id };
    let preview = preview_workspace_rewind(&storage, &roots, &tid, &target, false)?;
    assert!(!preview.has_conflicts && preview.files.len() == 3);
    assert_eq!(
        preview
            .files
            .iter()
            .find(|f| f.file_path == "lib/Cargo.toml")
            .map(|f| f.action),
        Some(RewindFileAction::Restore)
    );
    assert_eq!(
        preview
            .files
            .iter()
            .find(|f| f.file_path == "lib/src/helper.rs")
            .map(|f| f.action),
        Some(RewindFileAction::Delete)
    );
    assert_eq!(
        preview
            .files
            .iter()
            .find(|f| f.file_path == "lib/src/del.rs")
            .map(|f| f.action),
        Some(RewindFileAction::Recreate)
    );

    let res = execute_workspace_rewind(
        &storage,
        &roots,
        &tid,
        &target,
        &HashSet::new(),
        &HashSet::new(),
    )?;
    assert_eq!(res.restored_files.len(), 3);
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&lib.join("Cargo.toml"), 16 * 1024 * 1024)?,
        "name = \"lib\"\n"
    );
    assert!(std::fs::symlink_metadata(lib.join("src/helper.rs")).is_err());
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&lib.join("src/del.rs"), 16 * 1024 * 1024)?,
        "pub fn lib_del() {}\n"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&app.join("Cargo.toml"), 16 * 1024 * 1024)?,
        "name = \"app\"\n"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&app.join("src/helper.rs"), 16 * 1024 * 1024)?,
        "pub fn app_helper() {}\n"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&app.join("src/del.rs"), 16 * 1024 * 1024)?,
        "pub fn keep_app() {}\n"
    );
    Ok(())
}

#[test]
fn multi_root_same_filename_edits_one_turn_plan_restore() -> TestResult {
    let (_tmp, storage, app, lib, tid) = setup_multi_root_workspace()?;
    let roots = vec![app.clone(), lib.clone()];
    let ledger = ReadLedger::default();
    let (u1_id, a1_id) = append_turn(&storage, &tid, None, "Edit both Cargo.toml", "Done")?;
    let ctx = WorkspaceToolRun {
        storage: &storage,
        read_ledger: &ledger,
        roots: &roots,
        thread_id: &tid,
        run_id: Some("r1"),
        node_id: Some(&a1_id),
        data_dir: None,
    };

    run_workspace_file_tool(
        &ctx,
        "edit",
        &json!({ "path": "Cargo.toml", "target": "app", "replacement": "app-v2" }),
    )?;
    run_workspace_file_tool(
        &ctx,
        "edit",
        &json!({ "path": "lib/Cargo.toml", "target": "lib", "replacement": "lib-v2" }),
    )?;
    bistre_protocol::atomic_write_bytes(&lib.join("Cargo.toml"), b"name = \"lib-ext\"\n")?;

    let target = RewindTarget::Turn { node_id: u1_id };
    let preview = preview_workspace_rewind(&storage, &roots, &tid, &target, false)?;
    assert!(preview.has_conflicts && preview.files.len() == 2);
    let app_prev = preview
        .files
        .iter()
        .find(|f| f.file_path == "Cargo.toml")
        .ok_or("missing primary Cargo.toml preview")?;
    let lib_prev = preview
        .files
        .iter()
        .find(|f| f.file_path == "lib/Cargo.toml")
        .ok_or("missing secondary lib/Cargo.toml preview")?;
    assert!(!app_prev.has_external_conflict && lib_prev.has_external_conflict);

    let overwrite: HashSet<String> = ["lib/Cargo.toml".to_owned()].into_iter().collect();
    let res =
        execute_workspace_rewind(&storage, &roots, &tid, &target, &overwrite, &HashSet::new())?;
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&app.join("Cargo.toml"), 16 * 1024 * 1024)?,
        "name = \"app\"\n"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&lib.join("Cargo.toml"), 16 * 1024 * 1024)?,
        "name = \"lib\"\n"
    );

    let lib_safety = res
        .safety_checkpoint_ids
        .iter()
        .zip(res.restored_files.iter())
        .find(|(_, p)| p.as_str() == "lib/Cargo.toml")
        .map(|(id, _)| id.clone())
        .ok_or("missing secondary safety checkpoint")?;
    assert_eq!(
        rewind_single_checkpoint(&storage, &roots, &lib_safety)?,
        "lib/Cargo.toml"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&lib.join("Cargo.toml"), 16 * 1024 * 1024)?,
        "name = \"lib-ext\"\n"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&app.join("Cargo.toml"), 16 * 1024 * 1024)?,
        "name = \"app\"\n"
    );
    Ok(())
}

#[tokio::test]
async fn engine_multi_root_rewind_invalidates_secondary_read_ledger_diffs() -> TestResult {
    let tmp = tempfile::tempdir()?;
    let engine = crate::InProcessEngine::open_for_test(
        tmp.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let app = tmp.path().join("app");
    let lib = tmp.path().join("lib");
    std::fs::create_dir_all(&app)?;
    std::fs::create_dir_all(&lib)?;
    bistre_protocol::atomic_write_bytes(&app.join("Cargo.toml"), b"name = \"app\"\n")?;
    bistre_protocol::atomic_write_bytes(&lib.join("Cargo.toml"), b"name = \"lib\"\n")?;

    let app_str = app.to_string_lossy().into_owned();
    let lib_str = lib.to_string_lossy().into_owned();
    engine
        .storage
        .set_kv_meta("agent.workspace_root".to_owned(), app_str.clone())?;
    engine.storage.set_kv_meta(
        "agent.workspace_folders".to_owned(),
        serde_json::to_string(&[&app_str, &lib_str])?,
    )?;

    let thread = engine
        .storage
        .create_thread(None, "MultiEngine", ThreadMode::Act, None, None)?;
    let (u1_id, a1_id) = append_turn(&engine.storage, &thread.id, None, "Edit lib", "Done")?;
    let roots = vec![app.clone(), lib.clone()];
    let ctx = WorkspaceToolRun {
        storage: &engine.storage,
        read_ledger: &engine.read_ledger,
        roots: &roots,
        thread_id: &thread.id,
        run_id: Some("r1"),
        node_id: Some(&a1_id),
        data_dir: None,
    };
    let edit_out = run_workspace_file_tool(
        &ctx,
        "edit",
        &json!({ "path": "lib/Cargo.toml", "target": "lib", "replacement": "lib-v2" }),
    )?;
    assert!(engine.read_ledger.has_read(&thread.id, "lib/Cargo.toml"));

    let cp_id = edit_out.checkpoint_id.ok_or("missing checkpoint id")?;
    let diff = engine
        .get_checkpoint_diff(app_str.clone(), cp_id)
        .await?
        .ok_or("missing engine secondary diff")?;
    assert!(diff.contains("-name = \"lib\"") && diff.contains("+name = \"lib-v2\""));

    let res = engine
        .execute_rewind(
            thread.id.clone(),
            app_str.clone(),
            RewindTarget::Turn { node_id: u1_id },
            RewindMode::CodeOnly,
            Vec::new(),
            Vec::new(),
        )
        .await?;
    assert_eq!(res.restored_files, vec!["lib/Cargo.toml".to_owned()]);
    assert!(!engine.read_ledger.has_read(&thread.id, "lib/Cargo.toml"));
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&lib.join("Cargo.toml"), 16 * 1024 * 1024)?,
        "name = \"lib\"\n"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&app.join("Cargo.toml"), 16 * 1024 * 1024)?,
        "name = \"app\"\n"
    );

    engine.read_ledger.record(
        &thread.id,
        "lib/Cargo.toml",
        &crate::tools::bytes_blake3(b"name = \"lib\"\n"),
    );
    let safety_id = res
        .safety_checkpoint_ids
        .first()
        .ok_or("missing safety checkpoint id")?
        .clone();
    let rewound_path = engine.rewind_checkpoint(app_str, safety_id).await?;
    assert_eq!(rewound_path, "lib/Cargo.toml");
    assert!(!engine.read_ledger.has_read(&thread.id, "lib/Cargo.toml"));
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&lib.join("Cargo.toml"), 16 * 1024 * 1024)?,
        "name = \"lib-v2\"\n"
    );
    Ok(())
}

#[test]
fn case_folded_multi_root_keys_preserve_display_paths_match() -> TestResult {
    let (_tmp, storage, app, lib, tid) = setup_multi_root_workspace()?;
    let roots = vec![app.clone(), lib.clone()];
    assert_eq!(
        crate::tools::normalize_rel_display(r".\src//./Cargo.toml"),
        "src/Cargo.toml"
    );
    assert_eq!(
        crate::tools::normalize_rel_key_with_case_fold(r".\LIB\Cargo.toml", true),
        "lib/cargo.toml"
    );
    assert_eq!(
        crate::agent_context::root_qualified_path(&roots, &lib, r".\Cargo.toml"),
        "lib/Cargo.toml"
    );

    let ledger = ReadLedger::default();
    let (u1_id, a1_id) = append_turn(&storage, &tid, None, "Edit both roots", "Done")?;
    let ctx = WorkspaceToolRun {
        storage: &storage,
        read_ledger: &ledger,
        roots: &roots,
        thread_id: &tid,
        run_id: Some("r1"),
        node_id: Some(&a1_id),
        data_dir: None,
    };

    run_workspace_file_tool(
        &ctx,
        "edit",
        &json!({ "path": "Cargo.toml", "target": "app", "replacement": "app-v2" }),
    )?;
    let lib_cp1 = run_workspace_file_tool(
        &ctx,
        "edit",
        &json!({ "path": "lib/Cargo.toml", "target": "lib", "replacement": "lib-v2" }),
    )?
    .checkpoint_id
    .ok_or("missing lib checkpoint")?;
    let after_v2 = crate::tools::bytes_blake3(b"name = \"lib-v2\"\n");
    let after_v3 = crate::tools::bytes_blake3(b"name = \"lib-v3\"\n");
    storage.save_workspace_checkpoint(
        tid.clone(),
        Some("r1".to_owned()),
        Some(a1_id),
        "lib/cargo.toml".to_owned(),
        after_v2,
        after_v3,
        b"name = \"lib-v2\"\n".to_vec(),
    )?;
    bistre_protocol::atomic_write_bytes(&lib.join("Cargo.toml"), b"name = \"lib-ext\"\n")?;

    let target = RewindTarget::Turn { node_id: u1_id };
    let preview =
        preview_workspace_rewind_with_case_fold(&storage, &roots, &tid, &target, false, true)?;
    assert_eq!(preview.files.len(), 2);
    let app_prev = preview
        .files
        .iter()
        .find(|f| f.file_path == "Cargo.toml")
        .ok_or("missing primary Cargo.toml preview")?;
    let lib_prev = preview
        .files
        .iter()
        .find(|f| f.file_path == "lib/Cargo.toml")
        .ok_or("missing secondary lib/Cargo.toml preview")?;
    assert_eq!(app_prev.action, RewindFileAction::Restore);
    assert_eq!(lib_prev.action, RewindFileAction::Restore);
    assert!(!app_prev.has_external_conflict && lib_prev.has_external_conflict);
    assert_eq!(lib_prev.checkpoint_ids.len(), 2);

    let (cp_plans, cp_total) = build_file_plans_with_case_fold(
        &storage,
        &tid,
        &RewindTarget::Checkpoint {
            checkpoint_id: lib_cp1,
        },
        true,
    )?;
    assert_eq!(cp_total, 2);
    assert_eq!(
        cp_plans.first().map(|p| p.file_path.as_str()),
        Some("lib/Cargo.toml")
    );

    let overwrite: HashSet<String> = [r"LIB\cargo.toml".to_owned()].into_iter().collect();
    let skip: HashSet<String> = ["CARGO.TOML".to_owned()].into_iter().collect();
    let (res, touched) = execute_workspace_rewind_tracked_with_case_fold(
        &storage, &roots, &tid, &target, &overwrite, &skip, true,
    );
    let res = res?;
    assert_eq!(res.skipped_files, vec!["Cargo.toml".to_owned()]);
    assert_eq!(res.restored_files, vec!["lib/Cargo.toml".to_owned()]);
    assert_eq!(touched, vec!["lib/Cargo.toml".to_owned()]);
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&lib.join("Cargo.toml"), 16 * 1024 * 1024)?,
        "name = \"lib\"\n"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&app.join("Cargo.toml"), 16 * 1024 * 1024)?,
        "name = \"app-v2\"\n"
    );
    Ok(())
}

#[cfg(unix)]
#[test]
fn preflight_blocks_symlinked_target_without_mutating_sibling_files() -> TestResult {
    let (_tmp, storage, ws, tid) = setup_workspace()?;
    bistre_protocol::atomic_write_bytes(&ws.join("src/b.txt"), b"b0\n")?;
    let (u1_id, a1_id) = append_turn(&storage, &tid, None, "Turn 1", "Edit two files")?;
    edit_file(
        &storage,
        &ws,
        (&tid, Some("r1"), Some(&a1_id)),
        ("src/a.txt", "v0", "v1"),
    )?;
    edit_file(
        &storage,
        &ws,
        (&tid, Some("r1"), Some(&a1_id)),
        ("src/b.txt", "b0", "b1"),
    )?;
    let outside = ws.parent().ok_or("ws parent")?.join("outside.txt");
    bistre_protocol::atomic_write_bytes(&outside, b"secret-outside\n")?;
    std::fs::remove_file(ws.join("src/a.txt"))?;
    std::os::unix::fs::symlink(&outside, ws.join("src/a.txt"))?;

    let target = RewindTarget::Turn { node_id: u1_id };
    let empty = HashSet::new();
    let err = execute_workspace_rewind(
        &storage,
        std::slice::from_ref(&ws),
        &tid,
        &target,
        &empty,
        &empty,
    );
    assert_eq!(
        err.err().map(|e| e.key),
        Some(DiagnosticKey::ToolTierBlocked)
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/b.txt"), 16 * 1024 * 1024)?,
        "b1\n"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&outside, 16 * 1024 * 1024)?,
        "secret-outside\n"
    );
    Ok(())
}

#[test]
fn preflight_rejects_corrupted_checkpoint_blob_without_mutating() -> TestResult {
    let (_tmp, storage, ws, tid) = setup_workspace()?;
    let (u1_id, a1_id) = append_turn(&storage, &tid, None, "Turn 1", "Corrupt blob")?;
    let fake_before = crate::tools::bytes_blake3(b"expected-before\n");
    let current_after = crate::tools::bytes_blake3(b"v0\nkeep\n");
    storage.save_workspace_checkpoint(
        tid.clone(),
        Some("r1".to_owned()),
        Some(a1_id),
        "src/a.txt".to_owned(),
        fake_before,
        current_after,
        b"tampered-blob\n".to_vec(),
    )?;

    let target = RewindTarget::Turn { node_id: u1_id };
    let empty = HashSet::new();
    let err = execute_workspace_rewind(
        &storage,
        std::slice::from_ref(&ws),
        &tid,
        &target,
        &empty,
        &empty,
    );
    assert_eq!(
        err.err().map(|e| (e.key, e.detail_code)),
        Some((
            DiagnosticKey::InternalError,
            Some("rewind_blob_corrupted".to_owned())
        ))
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "v0\nkeep\n"
    );
    Ok(())
}

#[test]
fn partial_rollback_failure_still_recovers_remaining_files() -> TestResult {
    let (_tmp, storage, ws, tid) = setup_workspace()?;
    let (u1_id, _) = seed_two_turn_edits(&storage, &ws, &tid)?;
    let target = RewindTarget::Turn { node_id: u1_id };
    let empty = HashSet::new();
    let err = {
        let mut fp = FailpointScope::new();
        fp.arm_once_current_thread("rewind_apply_file", FailAction::Error, 2);
        fp.arm_once_current_thread("rewind_rollback_file:src/moved.txt", FailAction::Error, 0);
        execute_workspace_rewind(
            &storage,
            std::slice::from_ref(&ws),
            &tid,
            &target,
            &empty,
            &empty,
        )
    };
    let detail = err
        .err()
        .and_then(|e| e.detail_code)
        .ok_or("missing rollback error detail")?;
    assert!(
        detail.contains("rollback_failed=1"),
        "expected rollback_failed=1 in {detail}"
    );
    assert!(
        std::fs::symlink_metadata(ws.join("src/del.txt")).is_err(),
        "earlier applied file must still roll back even when a sibling rollback fails"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "v2\nkeep\n"
    );
    Ok(())
}

#[test]
fn safety_checkpoint_persistence_failure_rolls_back_all_applied() -> TestResult {
    let (_tmp, storage, ws, tid) = setup_workspace()?;
    let (u1_id, _) = seed_two_turn_edits(&storage, &ws, &tid)?;
    let target = RewindTarget::Turn { node_id: u1_id };
    let empty = HashSet::new();
    let err = {
        let mut fp = FailpointScope::new();
        fp.arm_once_current_thread("rewind_save_safety_checkpoint", FailAction::Error, 0);
        execute_workspace_rewind(
            &storage,
            std::slice::from_ref(&ws),
            &tid,
            &target,
            &empty,
            &empty,
        )
    };
    assert_eq!(err.err().map(|e| e.key), Some(DiagnosticKey::InternalError));
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "v2\nkeep\n"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/moved.txt"), 16 * 1024 * 1024)?,
        "created\n"
    );
    assert!(std::fs::symlink_metadata(ws.join("src/del.txt")).is_err());
    Ok(())
}
