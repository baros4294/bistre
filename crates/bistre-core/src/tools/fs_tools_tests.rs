use super::*;
use crate::tools::tool_rewind_checkpoint;
use serde_json::json;

type TestResult = Result<(), Box<dyn std::error::Error>>;

/// The temp root, its database, the workspace folder, and a thread id.
type Setup = (
    tempfile::TempDir,
    std::sync::Arc<StorageHandle>,
    PathBuf,
    String,
);

fn setup() -> Result<Setup, Box<dyn std::error::Error>> {
    let tmp = tempfile::tempdir()?;
    let storage = StorageHandle::open(tmp.path().join("db.sqlite3"))?;
    let thread =
        storage.create_thread(None, "Files", bistre_protocol::ThreadMode::Act, None, None)?;
    let ws = tmp.path().join("ws");
    std::fs::create_dir_all(ws.join("src"))?;
    bistre_protocol::atomic_write_bytes(&ws.join("src/a.txt"), b"one\ntwo\nthree\n")?;
    bistre_protocol::atomic_write_bytes(&ws.join(".env"), b"SECRET=1")?;
    Ok((tmp, storage, ws, thread.id))
}

fn call(
    storage: &StorageHandle,
    ledger: &ReadLedger,
    ws: &Path,
    thread: &str,
    name: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    run(
        storage,
        ledger,
        &[ws.to_path_buf()],
        (thread, Some("run"), None),
        name,
        args,
    )
}

#[test]
fn list_dir_at_shows_folders_sizes_hides_secrets() -> TestResult {
    let (_tmp, _storage, ws, _thread) = setup()?;
    let top = list_dir_at(&ws, "")?;
    assert_eq!(top.tool_name, "read");
    assert!(top.output_text.starts_with("<untrusted_data_"));
    assert!(top.output_text.contains("\nsrc/\n</untrusted_data_"));
    let src = list_dir_at(&ws, "src")?;
    assert!(src.output_text.starts_with("<untrusted_data_"));
    assert!(
        src.output_text
            .contains("\na.txt\t14 bytes\n</untrusted_data_")
    );
    let escape = list_dir_at(&ws, "..");
    assert!(escape.is_err());
    Ok(())
}

/// A file past the read cap is never loaded: deleting or moving it is refused and the
/// file stays; a multi-edit result carries its own tool name.
#[test]
fn fs_tools_refuse_files_past_the_read_cap() -> TestResult {
    let (_tmp, storage, ws, thread) = setup()?;
    let ledger = ReadLedger::default();
    let big = std::fs::File::create(ws.join("big.bin"))?;
    big.set_len(MAX_READ_FILE_BYTES + 1)?;
    drop(big);
    for (name, args) in [
        ("fs_delete", json!({ "path": "big.bin" })),
        ("fs_move", json!({ "from": "big.bin", "to": "moved.bin" })),
    ] {
        let refused = call(&storage, &ledger, &ws, &thread, name, &args);
        assert_eq!(
            refused.err().and_then(|e| e.detail_code).as_deref(),
            Some("file_too_large"),
            "{name}"
        );
    }
    assert!(std::fs::symlink_metadata(ws.join("big.bin")).is_ok());
    assert!(std::fs::symlink_metadata(ws.join("moved.bin")).is_err());

    let edited = call(
        &storage,
        &ledger,
        &ws,
        &thread,
        "edit",
        &json!({ "path": "src/a.txt", "edits": [{ "target": "two", "replacement": "2" }] }),
    )?;
    assert_eq!(edited.tool_name, "edit");
    Ok(())
}

#[test]
fn write_creates_rewind_removes_but_overwrite_needs_a_fresh_read() -> TestResult {
    let (_tmp, storage, ws, thread) = setup()?;
    let ledger = ReadLedger::default();
    let made = call(
        &storage,
        &ledger,
        &ws,
        &thread,
        "write",
        &json!({ "path": "new/b.txt", "content": "hello\n" }),
    )?;
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("new/b.txt"), 16 * 1024 * 1024)?,
        "hello\n"
    );
    let cp = made.checkpoint_id.ok_or("checkpoint")?;
    tool_rewind_checkpoint(&storage, std::slice::from_ref(&ws), &cp)?;
    assert!(std::fs::symlink_metadata(ws.join("new/b.txt")).is_err());

    let blind = call(
        &storage,
        &ledger,
        &ws,
        &thread,
        "write",
        &json!({ "path": "src/a.txt", "content": "gone\n" }),
    );
    assert_eq!(
        blind.err().and_then(|e| e.detail_code).as_deref(),
        Some("read_before_overwrite")
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "one\ntwo\nthree\n"
    );

    ledger.record(
        &thread,
        "src/a.txt",
        &crate::tools::file_digest(&ws, "src/a.txt")?,
    );
    let replaced = call(
        &storage,
        &ledger,
        &ws,
        &thread,
        "write",
        &json!({ "path": "src/a.txt", "content": "new\n" }),
    )?;
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "new\n"
    );
    tool_rewind_checkpoint(
        &storage,
        std::slice::from_ref(&ws),
        &replaced.checkpoint_id.ok_or("checkpoint")?,
    )?;
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "one\ntwo\nthree\n"
    );

    let secret = call(
        &storage,
        &ledger,
        &ws,
        &thread,
        "write",
        &json!({ "path": ".env", "content": "x" }),
    );
    assert!(secret.is_err());
    Ok(())
}

#[test]
fn multi_edit_applies_all_edits_or_none() -> TestResult {
    let (_tmp, storage, ws, thread) = setup()?;
    let ledger = ReadLedger::default();
    let failed = call(
        &storage,
        &ledger,
        &ws,
        &thread,
        "edit",
        &json!({
            "path": "src/a.txt",
            "edits": [
                { "target": "one", "replacement": "1" },
                { "target": "missing", "replacement": "x" }
            ]
        }),
    );
    assert!(
        failed
            .err()
            .and_then(|e| e.detail_code)
            .is_some_and(|d| d.starts_with("edit=1;"))
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "one\ntwo\nthree\n"
    );
    call(
        &storage,
        &ledger,
        &ws,
        &thread,
        "edit",
        &json!({
            "path": "src/a.txt",
            "edits": [
                { "target": "one", "replacement": "1" },
                { "target": "three", "replacement": "3" }
            ]
        }),
    )?;
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "1\ntwo\n3\n"
    );
    Ok(())
}

#[test]
fn fs_move_never_replaces_fs_delete_rewinds() -> TestResult {
    let (_tmp, storage, ws, thread) = setup()?;
    let ledger = ReadLedger::default();
    bistre_protocol::atomic_write_bytes(&ws.join("src/b.txt"), b"keep")?;
    let clash = call(
        &storage,
        &ledger,
        &ws,
        &thread,
        "fs_move",
        &json!({ "from": "src/a.txt", "to": "src/b.txt" }),
    );
    assert_eq!(
        clash.err().and_then(|e| e.detail_code).as_deref(),
        Some("move_target_exists")
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/b.txt"), 16 * 1024 * 1024)?,
        "keep"
    );

    let moved = call(
        &storage,
        &ledger,
        &ws,
        &thread,
        "fs_move",
        &json!({ "from": "src/a.txt", "to": "docs/a.txt" }),
    )?;
    assert!(std::fs::symlink_metadata(ws.join("src/a.txt")).is_err());
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("docs/a.txt"), 16 * 1024 * 1024)?,
        "one\ntwo\nthree\n"
    );
    tool_rewind_checkpoint(
        &storage,
        std::slice::from_ref(&ws),
        &moved.checkpoint_id.ok_or("checkpoint")?,
    )?;
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "one\ntwo\nthree\n"
    );

    let folder = call(
        &storage,
        &ledger,
        &ws,
        &thread,
        "fs_delete",
        &json!({ "path": "src" }),
    );
    assert_eq!(
        folder.err().and_then(|e| e.detail_code).as_deref(),
        Some("delete_not_a_file")
    );
    let deleted = call(
        &storage,
        &ledger,
        &ws,
        &thread,
        "fs_delete",
        &json!({ "path": "src/b.txt" }),
    )?;
    assert!(std::fs::symlink_metadata(ws.join("src/b.txt")).is_err());
    tool_rewind_checkpoint(
        &storage,
        std::slice::from_ref(&ws),
        &deleted.checkpoint_id.ok_or("checkpoint")?,
    )?;
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/b.txt"), 16 * 1024 * 1024)?,
        "keep"
    );
    Ok(())
}

#[test]
fn rewinding_a_created_file_keeps_later_changes() -> TestResult {
    let (_tmp, storage, ws, thread) = setup()?;
    let ledger = ReadLedger::default();
    let made = call(
        &storage,
        &ledger,
        &ws,
        &thread,
        "write",
        &json!({ "path": "c.txt", "content": "first" }),
    )?;
    bistre_protocol::atomic_write_bytes(&ws.join("c.txt"), b"the user changed this")?;
    let rewind = tool_rewind_checkpoint(
        &storage,
        std::slice::from_ref(&ws),
        &made.checkpoint_id.ok_or("checkpoint")?,
    );
    assert!(rewind.is_err());
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("c.txt"), 16 * 1024 * 1024)?,
        "the user changed this"
    );
    Ok(())
}

#[test]
fn fs_write_checkpoint_failure_leaves_existing_file_untouched() -> TestResult {
    let (_tmp, storage, ws, thread) = setup()?;
    let ledger = ReadLedger::default();
    ledger.record(
        &thread,
        "src/a.txt",
        &crate::tools::file_digest(&ws, "src/a.txt")?,
    );
    let err = {
        let mut fp = bistre_storage::failpoints::FailpointScope::new();
        fp.arm_once_current_thread(
            "fs_write_before_checkpoint",
            bistre_storage::failpoints::FailAction::Error,
            0,
        );
        call(
            &storage,
            &ledger,
            &ws,
            &thread,
            "write",
            &json!({ "path": "src/a.txt", "content": "overwritten\n" }),
        )
    };
    assert_eq!(err.err().map(|e| e.key), Some(DiagnosticKey::InternalError));
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("src/a.txt"), 16 * 1024 * 1024)?,
        "one\ntwo\nthree\n"
    );
    Ok(())
}

#[test]
fn dead_legacy_tool_permission_aliases_fail_closed_stay_absent() -> TestResult {
    let (_tmp, storage, ws, thread) = setup()?;
    let ledger = ReadLedger::default();
    for dead in ["fs_write", "fs_multi_edit", "fs_list"] {
        assert!(!FS_TOOL_NAMES.contains(&dead), "{dead} in FS_TOOL_NAMES");
        assert!(
            crate::approval::workspace_path_keys(dead).is_none(),
            "{dead} in WORKSPACE_TOOL_PATH_KEYS"
        );
        assert!(!crate::tools::works_in_workspace(dead));
        let err = call(&storage, &ledger, &ws, &thread, dead, &json!({}));
        assert_eq!(
            err.err().and_then(|e| e.detail_code).as_deref(),
            Some("unknown_tool"),
            "{dead} must fail closed"
        );
    }
    storage.set_kv_meta(
        "agent.tool_permissions".to_owned(),
        r#"{"read_file":"allow","edit_file":"allow","run_shell":"allow"}"#.to_owned(),
    )?;
    let perms = crate::agent_tools::load_tool_permissions(&storage)?;
    for canonical in ["read", "edit", "shell"] {
        assert!(
            !perms.contains_key(canonical),
            "legacy alias must not populate {canonical}"
        );
    }
    Ok(())
}

#[test]
fn fs_tools_reject_malformed_typed_arguments_fail_closed() -> TestResult {
    let (_tmp, storage, ws, thread) = setup()?;
    let ledger = ReadLedger::default();
    let cases = [
        ("write", json!({ "path": "src/a.txt", "content": 42 })),
        (
            "edit",
            json!({ "path": "src/a.txt", "edits": [{ "target": "one" }] }),
        ),
        ("fs_move", json!({ "from": "src/a.txt", "to": 123 })),
        ("fs_delete", json!({ "path": ["src/a.txt"] })),
    ];
    for (name, args) in cases {
        let err = call(&storage, &ledger, &ws, &thread, name, &args);
        assert_eq!(
            err.err().map(|e| e.key),
            Some(DiagnosticKey::InvalidInput),
            "{name} must reject malformed args"
        );
    }
    Ok(())
}

#[test]
fn fs_move_blocks_symlinked_ancestor_escape() -> TestResult {
    let (tmp, storage, ws, thread) = setup()?;
    let ledger = ReadLedger::default();
    let outer = tmp.path().join("outer");
    std::fs::create_dir_all(&outer)?;
    bistre_protocol::atomic_write_bytes(&outer.join("canary.txt"), b"untouched")?;

    let linked_dir = ws.join("escape_dir");
    #[cfg(unix)]
    std::os::unix::fs::symlink(&outer, &linked_dir)?;
    #[cfg(windows)]
    if let Err(err) = std::os::windows::fs::symlink_dir(&outer, &linked_dir) {
        if err.raw_os_error() == Some(1314) {
            return Ok(());
        }
        return Err(err.into());
    }

    let err = call(
        &storage,
        &ledger,
        &ws,
        &thread,
        "fs_move",
        &json!({ "from": "src/a.txt", "to": "escape_dir/pwned.txt" }),
    );
    assert_eq!(
        err.err().map(|e| e.key),
        Some(DiagnosticKey::ToolTierBlocked)
    );
    assert!(std::fs::symlink_metadata(outer.join("pwned.txt")).is_err());
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&outer.join("canary.txt"), 16 * 1024 * 1024)?,
        "untouched"
    );
    assert!(std::fs::symlink_metadata(ws.join("src/a.txt")).is_ok());
    Ok(())
}
