use super::*;
use bistre_storage::StorageHandle;
use serde_json::json;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use tokio::sync::broadcast;

#[test]
fn grant_scope_blocks_interpreters_metachars_and_mutating_subcommands() {
    for (cmd, expected) in [
        ("cargo test -p bistre-core", "cargo test"),
        ("git status", "git status"),
        ("git branch -a", "git branch"),
        ("git tag -l v1.0.0", "git tag"),
    ] {
        assert_eq!(
            grant_scope("shell", &json!({"command": cmd}), None),
            Some(expected.to_owned())
        );
    }
    for cmd in [
        "python -c 'print(1)'",
        "powershell -c whoami",
        "git push origin main",
        "cargo publish",
        "cargo test && rm -rf /",
        "cargo --version",
        "./git status",
        "git diff --output=/tmp/pwn",
        "cargo test --config net.offline=true",
        "git branch -D test-branch",
        "git branch -d test-branch",
        "git branch -f main HEAD",
        "git branch -m main other",
        "git branch new-branch",
        "git branch --delete test-branch",
        "git branch --set-upstream-to=origin/main",
        "git tag -d v0.0.1-test",
        "git tag -f v0.0.1-test",
        "git tag -a v0.0.2",
        "git tag new-tag",
    ] {
        assert_eq!(grant_scope("shell", &json!({"command": cmd}), None), None);
    }
}

#[test]
fn grant_scope_web_fetch_pins_origin_and_first_path_segment() {
    assert_eq!(
        grant_scope(
            "web_fetch",
            &json!({"url": "https://docs.rs/tokio/latest/tokio/"}),
            None
        ),
        Some("https://docs.rs:443/tokio".to_owned())
    );
    assert_ne!(
        grant_scope("web_fetch", &json!({"url": "http://example.com/a"}), None),
        grant_scope("web_fetch", &json!({"url": "https://example.com/a"}), None)
    );
    assert_ne!(
        grant_scope(
            "web_fetch",
            &json!({"url": "https://example.com/a/1"}),
            None
        ),
        grant_scope(
            "web_fetch",
            &json!({"url": "https://example.com/b/1"}),
            None
        )
    );
}

#[test]
fn approval_memory_web_fetch_rejects_dot_segment_and_encoded_traversal() {
    let mut memory = ApprovalMemory::default();
    let approved = json!({"url": "https://example.com/public/index.html"});
    assert!(memory.grant(
        "t1",
        "web_fetch",
        &approved,
        ToolRiskTier::Tier2ExternalSideEffect,
        None
    ));
    assert!(memory.is_granted(
        "t1",
        "web_fetch",
        &json!({"url": "https://example.com/public/docs/page"}),
        None
    ));
    for bypass_url in [
        "https://example.com/public/../admin/secret",
        "https://example.com/public/%2e%2e/admin",
        "https://example.com/public/%2E%2E/admin",
        "https://example.com/./public/../../admin",
        r"https://example.com/public\..\admin",
        "https://example.com/public/%5c..%5cadmin",
    ] {
        assert!(
            !memory.is_granted("t1", "web_fetch", &json!({"url": bypass_url}), None),
            "web_fetch grant must reject traversal URL: {bypass_url}"
        );
    }
}

#[test]
fn approval_memory_end_run_and_forget_thread_isolate_targets() {
    let mut memory = ApprovalMemory::default();
    let args = json!({"command": "git status"});

    memory.deny("run-1", "shell", &args);
    memory.deny("run-2", "shell", &args);
    memory.end_run("run-1");
    assert!(!memory.was_denied("run-1", "shell", &args));
    assert!(memory.was_denied("run-2", "shell", &args));

    assert!(memory.grant(
        "thread-1",
        "shell",
        &args,
        ToolRiskTier::Tier0ReadOnly,
        None
    ));
    assert!(memory.grant(
        "thread-2",
        "shell",
        &args,
        ToolRiskTier::Tier0ReadOnly,
        None
    ));
    memory.forget_thread("thread-1");
    assert!(!memory.is_granted("thread-1", "shell", &args, None));
    assert!(memory.is_granted("thread-2", "shell", &args, None));
}

#[test]
fn approval_memory_tracks_exact_grants_and_capacity_bounds() {
    let mut memory = ApprovalMemory::default();
    let write_a = json!({"path": "a.txt", "content": "one"});
    let write_b = json!({"path": "b.txt", "content": "two"});

    assert!(memory.grant(
        "t1",
        "write",
        &write_a,
        ToolRiskTier::Tier1ReversibleEdit,
        None
    ));
    assert!(memory.is_granted("t1", "write", &write_a, None));
    assert!(!memory.is_granted("t1", "write", &write_b, None));
    assert!(!memory.is_granted("t2", "write", &write_a, None));

    for idx in 1..MAX_APPROVAL_MEMORY {
        memory.deny("run-fill", "write", &json!({"idx": idx}));
    }
    assert!(!memory.grant(
        "t1",
        "write",
        &write_b,
        ToolRiskTier::Tier1ReversibleEdit,
        None
    ));

    memory.end_run("run-fill");
    assert!(memory.grant(
        "t1",
        "write",
        &write_b,
        ToolRiskTier::Tier1ReversibleEdit,
        None
    ));
    assert!(memory.is_granted("t1", "write", &write_b, None));

    memory.clear_all_grants();
    assert!(!memory.is_granted("t1", "write", &write_a, None));
    assert!(!memory.is_granted("t1", "write", &write_b, None));
}

#[tokio::test(flavor = "current_thread")]
async fn has_any_workspace_hooks_offloads_probe_off_async_worker()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let roots = vec![dir.path().to_path_buf()];

    let done = Arc::new(AtomicBool::new(false));
    let ticks = Arc::new(AtomicUsize::new(0));
    let done_c = Arc::clone(&done);
    let ticks_c = Arc::clone(&ticks);
    let ticker = crate::task_spawn::spawn_erased(async move {
        while !done_c.load(Ordering::Relaxed) {
            tokio::task::yield_now().await;
            ticks_c.fetch_add(1, Ordering::Relaxed);
        }
    });

    let before = has_any_workspace_hooks(&roots).await;
    std::fs::create_dir_all(dir.path().join(".bistre"))?;
    bistre_protocol::atomic_write_bytes(&dir.path().join(".bistre").join("hooks.json"), b"[]")?;
    let after = has_any_workspace_hooks(&roots).await;

    done.store(true, Ordering::Relaxed);
    ticker.await?;

    assert!(!before);
    assert!(after);
    assert!(ticks.load(Ordering::Relaxed) >= 1);
    Ok(())
}

#[tokio::test(flavor = "current_thread")]
async fn hook_approval_storage_reads_offload_off_current_thread_worker()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("hooks.sqlite"))?;
    let ws = dir.path().join("ws");
    std::fs::create_dir_all(ws.join(".bistre"))?;
    let hooks_json = br#"[{"event":"pre_tool_use","command":"echo ok"}]"#;
    bistre_protocol::atomic_write_bytes(&ws.join(".bistre").join("hooks.json"), hooks_json)?;

    let (events_tx, _events_rx) = broadcast::channel(8);
    let cancel_flag = AtomicStopSignal::new();

    let done = Arc::new(AtomicBool::new(false));
    let ticks = Arc::new(AtomicUsize::new(0));
    let done_c = Arc::clone(&done);
    let ticks_c = Arc::clone(&ticks);
    let ticker = crate::task_spawn::spawn_erased(async move {
        while !done_c.load(Ordering::Relaxed) {
            tokio::task::yield_now().await;
            ticks_c.fetch_add(1, Ordering::Relaxed);
        }
    });

    let verdict = pre_tool_hook_verdict(&storage, &events_tx, &ws, "read").await;
    run_post_tool_hooks(&storage, &ws, "read", &cancel_flag).await;

    done.store(true, Ordering::Relaxed);
    ticker.await?;

    assert!(
        verdict
            .as_deref()
            .is_some_and(|msg| msg.contains("not approved yet")),
        "unapproved workspace hooks must block pre-tool execution, got {verdict:?}"
    );
    assert!(
        ticks.load(Ordering::Relaxed) >= 1,
        "current_thread async worker must remain responsive while hook approval reads run off-worker"
    );
    Ok(())
}

#[test]
fn resolve_hook_roots_for_call_includes_secondary_root_for_glob_pattern() {
    let primary = std::path::PathBuf::from("/workspace/primary");
    let secondary = std::path::PathBuf::from("/workspace/secondary");
    let roots = vec![primary.clone(), secondary.clone()];

    let glob_roots =
        resolve_hook_roots_for_call(&roots, "glob", &json!({ "pattern": "secondary/**/*.rs" }));
    assert_eq!(glob_roots, vec![primary.clone(), secondary]);

    let primary_only =
        resolve_hook_roots_for_call(&roots, "glob", &json!({ "pattern": "src/**/*.rs" }));
    assert_eq!(primary_only, vec![primary]);
}

#[test]
fn shared_workspace_path_keys_table_keeps_hook_roots_and_capability_checks_in_sync() {
    let primary = std::path::PathBuf::from("/workspace/primary");
    let secondary = std::path::PathBuf::from("/workspace/secondary");
    let roots = vec![primary.clone(), secondary.clone()];

    for &(tool_name, keys) in crate::approval::WORKSPACE_TOOL_PATH_KEYS {
        assert_eq!(
            crate::approval::workspace_path_keys(tool_name),
            Some(keys),
            "workspace_path_keys mismatch for {tool_name}"
        );
        for &key in keys {
            let args = json!({ key: "secondary/src/lib.rs" });
            let resolved = resolve_hook_roots_for_call(&roots, tool_name, &args);
            assert_eq!(
                resolved,
                vec![primary.clone(), secondary.clone()],
                "hook root resolution missed ({tool_name}, {key})"
            );
        }
    }
    assert_eq!(
        crate::approval::workspace_path_keys("glob"),
        Some(&["pattern"][..])
    );
    assert_eq!(
        crate::approval::workspace_path_keys("grep"),
        Some(&["subpath"][..])
    );
    assert_eq!(
        crate::approval::workspace_path_keys("fs_move"),
        Some(&["from", "to"][..])
    );
    assert_eq!(crate::approval::workspace_path_keys("shell"), None);
}
