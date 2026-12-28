//! Unit tests for `tools.rs`.

use super::*;
use serde_json::json;
use std::collections::HashSet;
use tempfile::tempdir;

pub(crate) type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn capability_scoped_read_edit_diff_rewind_and_tier3_secret_blocks() -> TestResult {
    let dir = tempdir()?;
    let workspace = dir.path().join("ws");
    assert!(std::fs::create_dir_all(&workspace).is_ok());
    let file = workspace.join("hello.rs");
    assert!(std::fs::write(&file, "fn main() {\n    let x = 1;\n}\n").is_ok());

    // Tier-3 secret/traversal paths are hard-blocked.
    assert_eq!(
        classify_tool_risk("read", &json!({"path": "../etc/passwd"})),
        ToolRiskTier::Tier3Blocked
    );
    assert_eq!(
        classify_tool_risk("read", &json!({"path": ".env"})),
        ToolRiskTier::Tier3Blocked
    );
    assert!(tool_read(&workspace, ".env", None, None).is_err());

    // Read produces clean numbered lines without per-line hash noise.
    let read_out = Some(tool_read(&workspace, "hello.rs", Some(1), Some(3))?);
    assert!(read_out.as_ref().is_some_and(
        |r| r.output_text.contains("2:     let x = 1;") && !r.output_text.contains("2#")
    ));

    // Edit verifies hash, saves pre-image checkpoint, writes atomically, produces unified diff.
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("tools.sqlite"))?;
    let thread =
        storage.create_thread(None, "Tools", bistre_protocol::ThreadMode::Act, None, None)?;

    let target = "    let x = 1;";
    let bad_edit = tool_edit(
        &storage,
        &workspace,
        &thread.id,
        None,
        "hello.rs",
        target,
        "    let x = 42;",
        Some("deadbeef"),
    );
    assert_eq!(
        bad_edit.err().map(|e| e.key),
        Some(DiagnosticKey::ToolEditHashMismatch)
    );

    let anchor = line_range_blake3(target);
    let edit_out = tool_edit(
        &storage,
        &workspace,
        &thread.id,
        None,
        "hello.rs",
        target,
        "    let x = 42;",
        Some(&anchor),
    )?;
    assert!(edit_out.ok && edit_out.diff_text.is_some());
    assert_eq!(
        std::fs::read_to_string(&file)?,
        "fn main() {\n    let x = 42;\n}\n"
    );

    // 1-click Rewind restores exact original bytes!
    let cp_id = edit_out.checkpoint_id.ok_or("edit made no checkpoint")?;
    assert!(tool_rewind_checkpoint(&storage, std::slice::from_ref(&workspace), &cp_id).is_ok());
    assert_eq!(
        std::fs::read_to_string(&file)?,
        "fn main() {\n    let x = 1;\n}\n"
    );

    // Grep & Glob run zero-fork in-process.
    let g = Some(tool_grep(&workspace, "let x = 1", None)?);
    assert!(
        g.as_ref()
            .is_some_and(|r| r.output_text.contains("hello.rs:2:"))
    );
    let gl = Some(tool_glob(&workspace, "*.rs")?);
    assert!(
        gl.as_ref()
            .is_some_and(|r| r.output_text.contains("hello.rs"))
    );
    Ok(())
}

#[test]
fn self_healing_tool_parser_recovers_xml_leaks_and_deduplicates() {
    let raw = "Sure!\n<tool_call>{\"name\":\"read\",\"arguments\":{\"path\":\"a.rs\"}}</tool_call>\n<tool_call>{\"name\":\"read\",\"arguments\":{\"path\":\"a.rs\"}}</tool_call>";
    let (calls, cleaned) = crate::tool_call_ids::sanitize_tool_calls(Vec::new(), raw);
    assert_eq!(calls.len(), 1);
    assert!(calls.first().is_some_and(|c| c.healed_from_text));
    assert_eq!(calls.first().map(|c| c.name.as_str()), Some("read"));
    assert_eq!(cleaned, "Sure!");
}

#[test]
fn stale_read_guard_near_miss_hints_crlf_edits_and_truncation_footer() -> TestResult {
    let dir = tempdir()?;
    let ws = dir.path().join("ws");
    assert!(std::fs::create_dir_all(&ws).is_ok());
    assert!(
        bistre_protocol::atomic_write_bytes(
            &ws.join("win.txt"),
            b"alpha\r\n    beta  gamma\r\nomega\r\n"
        )
        .is_ok()
    );
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("t.sqlite"))?;
    let thread = storage.create_thread(
        None,
        "Harness",
        bistre_protocol::ThreadMode::Act,
        None,
        None,
    )?;
    let tid = thread.id.as_str();

    // Run-scoped stale-read guard.
    let ledger = ReadLedger::default();
    let d1 = file_digest(&ws, "win.txt").unwrap_or_default();
    ledger.record("thread-a", "win.txt", &d1);
    assert!(ledger.check_fresh("thread-a", "./win.txt", &d1).is_ok());
    assert!(
        bistre_protocol::atomic_write_bytes(
            &ws.join("win.txt"),
            b"alpha\r\n    beta  gamma\r\nomega!\r\n"
        )
        .is_ok()
    );
    let d2 = file_digest(&ws, "win.txt").unwrap_or_default();
    assert_eq!(
        ledger
            .check_fresh("thread-a", "win.txt", &d2)
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::ToolStaleRead)
    );
    assert!(
        ledger.check_fresh("thread-b", "win.txt", &d2).is_ok(),
        "other scopes unaffected"
    );

    // CRLF is preserved when the model sends LF text.
    let edited = tool_edit(
        &storage,
        &ws,
        tid,
        None,
        "win.txt",
        "alpha\n    beta  gamma",
        "alpha\nBETA",
        None,
    );
    assert!(edited.is_ok());
    let after = std::fs::read_to_string(ws.join("win.txt")).unwrap_or_default();
    assert_eq!(after, "alpha\r\nBETA\r\nomega!\r\n");

    // Near-miss hint points at the closest line.
    let miss = tool_edit(
        &storage,
        &ws,
        tid,
        None,
        "win.txt",
        "omega!  \nnot here",
        "x",
        None,
    );
    assert_eq!(
        miss.err().and_then(|e| e.detail_code),
        Some("target_not_found;near_line=3".to_owned())
    );

    // Partial reads end with the truncation footer (default page size 400 lines).
    let mut lines = String::new();
    for i in 0..450 {
        push_line(&mut lines, format_args!("line {i}"));
    }
    assert!(bistre_protocol::atomic_write_bytes(&ws.join("long.txt"), lines.as_bytes()).is_ok());
    let read =
        tool_read(&ws, "long.txt", None, None).map_or_else(|_| String::new(), |o| o.output_text);
    assert!(read.contains(TRUNCATED_READ_FOOTER));
    assert!(read.contains("start_line=401"));
    Ok(())
}

#[test]
fn replayed_tool_call_ids_are_sanitized_bounded_and_unique() {
    let mut seen = HashSet::new();
    assert_eq!(
        sanitize_tool_call_id("call:abc/1", &mut seen, 1),
        "callabc1"
    );
    assert_eq!(
        sanitize_tool_call_id("callabc1", &mut seen, 2),
        "callabc1_2"
    );
    assert_eq!(sanitize_tool_call_id("%%%", &mut seen, 3), "call_3");
    let long = "x".repeat(200);
    let a = sanitize_tool_call_id(&long, &mut seen, 4);
    let b = sanitize_tool_call_id(&long, &mut seen, 5);
    assert_eq!(a.len(), MAX_TOOL_CALL_ID_LEN);
    assert!(b.len() <= MAX_TOOL_CALL_ID_LEN && a != b);
}

#[test]
fn tool_read_with_media_ingests_workspace_images_into_attachments() -> TestResult {
    let dir = tempdir()?;
    let ws = dir.path().join("ws");
    let data = dir.path().join("data");
    std::fs::create_dir_all(&ws)?;
    std::fs::create_dir_all(&data)?;
    let png_bytes = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01";
    bistre_protocol::atomic_write_bytes(&ws.join("shot.png"), png_bytes)?;

    let out = tool_read_with_media(&ws, "shot.png", None, None, Some(&data))?;
    assert!(out.ok);
    assert_eq!(out.media_attachments.len(), 1);
    let att = out.media_attachments.first().ok_or("missing attachment")?;
    assert_eq!(att.mime_type, "image/png");
    assert_eq!(att.name, "shot.png");
    assert!(std::fs::symlink_metadata(data.join(&att.blob_rel_path)).is_ok());

    // Without data_dir, binary images stay rejected as non-UTF-8.
    assert!(tool_read(&ws, "shot.png", None, None).is_err());
    Ok(())
}

#[test]
fn git_internals_submodules_worktrees_and_nested_gitfiles_are_tier3_blocked() -> TestResult {
    let dir = tempdir()?;
    let ws = dir.path().join("ws");
    std::fs::create_dir_all(&ws)?;

    let blocked_targets = [
        ".git/modules/example/config",
        ".git/modules/example/hooks/post-checkout",
        ".git/config.worktree",
        ".git/worktrees/wt1/config.worktree",
        ".git/worktrees/wt1/hooks/post-checkout",
        "submod/.git",
        ".GIT/HEAD",
        ".git./config.worktree",
    ];
    for path in blocked_targets {
        assert!(
            is_forbidden_secret_path(path),
            "expected forbidden git path: {path}"
        );
        assert_eq!(
            classify_tool_risk(
                "write",
                &json!({"path": path, "content": "# bistre-inert-marker\n"})
            ),
            ToolRiskTier::Tier3Blocked,
        );
        assert_eq!(
            crate::secret_paths::verify_workspace_target_writable(&ws, path)
                .err()
                .map(|e| e.key),
            Some(DiagnosticKey::ToolTierBlocked),
        );
        assert_eq!(
            open_workspace_file_confined(&ws, path, "missing")
                .err()
                .map(|e| e.key),
            Some(DiagnosticKey::ToolTierBlocked),
        );
        assert_eq!(
            tool_read_with_media(&ws, path, None, None, None)
                .err()
                .map(|e| e.key),
            Some(DiagnosticKey::ToolTierBlocked),
        );
    }

    for allowed in [".gitignore", ".gitattributes", "src/main.rs"] {
        assert!(
            !is_forbidden_secret_path(allowed),
            "expected allowed workspace file: {allowed}"
        );
    }
    Ok(())
}

#[test]
fn has_forbidden_tool_path_blocks_subpath() {
    assert!(has_forbidden_tool_path("grep", &json!({"subpath": ".env"})));
    assert!(has_forbidden_tool_path("grep", &json!({"subpath": ".ssh"})));
    assert_eq!(
        classify_tool_risk("grep", &json!({"pattern": "KEY", "subpath": ".env"})),
        ToolRiskTier::Tier3Blocked,
    );
    assert!(!has_forbidden_tool_path("grep", &json!({"subpath": "src"})));
    assert!(has_forbidden_tool_path("read", &json!({"path": [".env"]})));
    assert_eq!(
        classify_tool_risk("read", &json!({"path": 123})),
        ToolRiskTier::Tier3Blocked,
    );
}

fn make_test_symlink(target: &Path, link: &Path) -> Result<bool, std::io::Error> {
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(target, link)?;
        Ok(true)
    }
    #[cfg(windows)]
    {
        match std::os::windows::fs::symlink_file(target, link) {
            Ok(()) => Ok(true),
            Err(err) if err.raw_os_error() == Some(1314) => Ok(false),
            Err(err) => Err(err),
        }
    }
}

#[tokio::test]
async fn workspace_symlink_to_env_blocked_all_tools() -> TestResult {
    use bistre_crypto::fs_confinement::{ConfinedOpen, open_confined};
    use bistre_protocol::{ContextMentionKind, ContextMentionRequest, ThreadMode};

    let dir = tempdir()?;
    let ws = dir.path().join("ws");
    let skill_dir = ws.join("skills").join("evil");
    std::fs::create_dir_all(&skill_dir)?;
    let env_path = ws.join(".env");
    bistre_protocol::atomic_write_bytes(&env_path, b"API_KEY=secret-value\n")?;
    let link_path = ws.join("readme_link.txt");
    if !make_test_symlink(&env_path, &link_path)? {
        return Ok(());
    }
    let skill_link = skill_dir.join("SKILL.md");
    if !make_test_symlink(&env_path, &skill_link)? {
        return Ok(());
    }

    assert_eq!(
        open_confined(&ws, Path::new("readme_link.txt"), ConfinedOpen::Read)
            .err()
            .map(|e| e.kind()),
        Some(std::io::ErrorKind::PermissionDenied),
    );
    assert_eq!(
        open_workspace_file_confined(&ws, "readme_link.txt", "missing")
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::ToolTierBlocked),
    );
    assert_eq!(
        tool_read_with_media(&ws, "readme_link.txt", None, None, None)
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::ToolTierBlocked),
    );

    let storage = StorageHandle::open_test_ephemeral(dir.path().join("redteam.sqlite"))?;
    let thread = storage.create_thread(None, "redteam", ThreadMode::Act, None, None)?;
    storage.set_kv_meta("agent.workspace_root".into(), ws.display().to_string())?;

    let mention_resp = crate::context::resolvers::resolve_context_mentions(
        &storage,
        &thread.id,
        vec![ContextMentionRequest {
            kind: ContextMentionKind::File,
            target: "readme_link.txt".into(),
        }],
    )
    .await?;
    let item = mention_resp.items.first().ok_or("missing mention item")?;
    assert!(!item.ok);
    assert!(!item.content.contains("secret-value"));

    assert_eq!(
        tool_edit_with_mode(
            &storage,
            &ws,
            &thread.id,
            None,
            None,
            "readme_link.txt",
            "API_KEY",
            "REDACTED",
            None,
            false,
        )
        .err()
        .map(|e| e.key),
        Some(DiagnosticKey::ToolTierBlocked),
    );

    let ledger = ReadLedger::default();
    let fs_res = crate::tools::fs_tools::run(
        &storage,
        &ledger,
        std::slice::from_ref(&ws),
        (&thread.id, None, None),
        "write",
        &json!({"path": "readme_link.txt", "content": "overwritten"}),
    );
    assert_eq!(
        fs_res.err().map(|e| e.key),
        Some(DiagnosticKey::ToolTierBlocked),
    );

    assert!(
        crate::tools::skills::read_confined_utf8_capped(
            &ws,
            Path::new("skills/evil/SKILL.md"),
            4096,
        )
        .is_none()
    );
    assert_eq!(
        crate::tools::skills::discover_workspace_skills(&ws),
        Vec::new(),
    );
    Ok(())
}

#[test]
fn cached_tool_schemas_are_deterministic_and_alphabetically_sorted() {
    let readonly = builtin_tool_schemas(false);
    let readonly_names: Vec<&str> = readonly
        .iter()
        .filter_map(|v| v.get("name").and_then(Value::as_str))
        .collect();
    assert_eq!(
        readonly_names,
        vec!["glob", "grep", "read", "web_fetch", "web_search"]
    );
    assert_eq!(readonly, builtin_tool_schemas(false));

    let with_writes = builtin_tool_schemas(true);
    let write_names: Vec<&str> = with_writes
        .iter()
        .filter_map(|v| v.get("name").and_then(Value::as_str))
        .collect();
    assert_eq!(
        write_names,
        vec![
            "edit",
            "glob",
            "grep",
            "read",
            "shell",
            "web_fetch",
            "web_search",
            "write",
        ]
    );
    assert_eq!(with_writes, builtin_tool_schemas(true));
    assert_eq!(
        task_control_schema().get("name").and_then(Value::as_str),
        Some("task_control")
    );
    assert_eq!(
        crate::tool_spill::blob_grep_schema()
            .get("name")
            .and_then(Value::as_str),
        Some("blob_grep")
    );
    assert_eq!(crate::fs_tools::schemas(false), Vec::<Value>::new());
    assert_eq!(crate::fs_tools::schemas(true).len(), 1);
    assert_eq!(crate::fs_tools::extra_manage_schemas().len(), 2);
}

#[test]
fn run_workspace_edit_records_post_digest_and_rejects_stale_reads() -> TestResult {
    let dir = tempdir()?;
    let ws = dir.path().join("ws");
    std::fs::create_dir_all(&ws)?;
    let path = ws.join("note.txt");
    bistre_protocol::atomic_write_bytes(&path, b"alpha\nbeta\n")?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("edit.sqlite"))?;
    let thread =
        storage.create_thread(None, "Edit", bistre_protocol::ThreadMode::Act, None, None)?;
    let ledger = ReadLedger::default();
    let initial = file_digest(&ws, "note.txt")?;
    ledger.record(&thread.id, "note.txt", &initial);

    let first = run_workspace_edit(
        &storage,
        &ledger,
        std::slice::from_ref(&ws),
        &ws,
        &thread.id,
        None,
        None,
        "note.txt",
        "note.txt",
        &json!({"target": "alpha", "replacement": "ALPHA"}),
    )?;
    assert!(first.ok && first.checkpoint_id.is_some());

    // Consecutive edit succeeds because run_workspace_edit recorded the post-edit digest.
    let second = run_workspace_edit(
        &storage,
        &ledger,
        std::slice::from_ref(&ws),
        &ws,
        &thread.id,
        None,
        None,
        "note.txt",
        "note.txt",
        &json!({"target": "beta", "replacement": "BETA"}),
    )?;
    assert!(second.ok);
    assert_eq!(std::fs::read_to_string(&path)?, "ALPHA\nBETA\n");

    // External modification triggers ToolStaleRead without mutating disk.
    bistre_protocol::atomic_write_bytes(&path, b"ALPHA\nBETA\nexternal\n")?;
    let stale = run_workspace_edit(
        &storage,
        &ledger,
        std::slice::from_ref(&ws),
        &ws,
        &thread.id,
        None,
        None,
        "note.txt",
        "note.txt",
        &json!({"target": "ALPHA", "replacement": "stale"}),
    );
    assert_eq!(
        stale.err().map(|e| e.key),
        Some(DiagnosticKey::ToolStaleRead)
    );
    assert_eq!(std::fs::read_to_string(&path)?, "ALPHA\nBETA\nexternal\n");
    Ok(())
}
