//! Integration tests for deterministic engine shutdown teardown:
//! draining promoted background task supervisors, draining stdio MCP servers,
//! and writing the `.clean` sidecar sentinel truthfully when runs time out.

use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::time::Duration;

use bistre_protocol::{BackgroundTaskStatus, ThreadMode, lock_or_recover};
use bistre_storage::StorageHandle;
use serde_json::json;

use crate::mcp::McpServerConfig;
use crate::{InProcessEngine, VaultKey};

type TestResult<T = ()> = Result<T, Box<dyn std::error::Error>>;

fn open_test_engine(dir: &std::path::Path) -> TestResult<Arc<InProcessEngine>> {
    Ok(InProcessEngine::open(dir, Some(VaultKey::generate()?))?)
}

fn mock_stdio_server(id: &str, notes: &std::path::Path) -> TestResult<McpServerConfig> {
    let exe = std::env::current_exe()?.display().to_string();
    crate::mcp_stdio::reset_stdio_restart_budget(id);
    Ok(McpServerConfig {
        id: id.to_owned(),
        name: id.to_owned(),
        transport: "stdio".to_owned(),
        url: String::new(),
        command: exe,
        args: vec![
            "mcp::mcp_stdio::mcp_stdio_tests::mock_stdio_server_entry".to_owned(),
            "--exact".to_owned(),
            "--nocapture".to_owned(),
            "bistre-mcp-mock-server".to_owned(),
            format!("heartbeat={}", notes.display()),
        ],
        env: std::collections::BTreeMap::new(),
        env_secret_keys: Vec::new(),
        enabled: true,
        auth_mode: String::new(),
    })
}

#[tokio::test]
async fn shutdown_inner_persists_promoted_bg_task_and_marks_storage_clean() -> TestResult {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let engine = open_test_engine(dir.path())?;
    let thread = engine
        .create_thread(None, "ShutdownBg".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let cancel = Arc::new(AtomicBool::new(false));
    let cmd = if cfg!(windows) {
        "ping -n 30 127.0.0.1"
    } else {
        "sleep 30"
    };
    let out = engine
        .bg_tasks
        .run_or_background_shell(
            dir.path(),
            &thread.id,
            "run-shutdown-bg",
            cmd,
            Some("Shutdown bg test"),
            0,
            true,
            false,
            &cancel,
        )
        .await?;
    assert!(out.ok);

    engine.shutdown().await?;
    drop(engine);

    let sentinel = bistre_storage::durability::clean_shutdown_sentinel_path(&db_path);
    assert!(std::fs::symlink_metadata(&sentinel)?.is_file());
    let reopened = StorageHandle::open(&db_path)?;
    assert!(reopened.boot_integrity_skipped());
    assert!(matches!(
        std::fs::symlink_metadata(&sentinel),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound
    ));
    let tasks = reopened.list_background_tasks(Some(&thread.id), 10)?;
    let [task] = tasks.as_slice() else {
        return Err(format!("expected 1 persisted bg task, got {}", tasks.len()).into());
    };
    assert_eq!(task.status, BackgroundTaskStatus::Killed);
    assert!(task.finished_at_ms.is_some());
    reopened.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn shutdown_inner_with_hung_run_aborts_and_marks_storage_unclean() -> TestResult {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    {
        let seed = open_test_engine(dir.path())?;
        seed.shutdown().await?;
    }
    let engine = open_test_engine(dir.path())?;
    lock_or_recover(&engine.run_tasks, "run_tasks").spawn(std::future::pending());

    engine
        .shutdown_inner_with_timeouts(Duration::from_millis(50), Some(Duration::from_secs(1)))
        .await?;
    drop(engine);

    let reopened = StorageHandle::open(&db_path)?;
    assert!(!reopened.boot_integrity_skipped());
    reopened.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn deferred_integrity_emits_corrupt_diagnostic() -> TestResult {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    {
        let seed = open_test_engine(dir.path())?;
        seed.shutdown().await?;
    }
    bistre_storage::durability::inject_orphan_node_for_test(&db_path)?;

    let engine = open_test_engine(dir.path())?;
    assert!(engine.storage().boot_integrity_skipped());
    let mut events = engine.subscribe_events();

    let fault = tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            match events.recv().await {
                Ok(bistre_protocol::EngineEvent::DiagnosticRaised { key, detail_code }) => {
                    return Ok::<_, Box<dyn std::error::Error>>((key, detail_code));
                }
                Ok(_) => {}
                Err(err) => return Err(err.into()),
            }
        }
    })
    .await??;

    let err = bistre_protocol::BistreError {
        key: fault.0,
        detail_code: fault.1,
    };
    assert_eq!(
        bistre_storage::durability::classify_storage_error(&err),
        bistre_storage::durability::StorageErrorKind::StorageCorrupt
    );
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn shutdown_inner_awaits_stdio_mcp_graceful_exit_before_returning() -> TestResult {
    let _close_all_lock = crate::mcp_stdio::lock_close_all_test().await;
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let notes = dir.path().join("mcp_shutdown_eof.txt");
    let engine = open_test_engine(dir.path())?;
    let server = mock_stdio_server("engine-shutdown-mcp", &notes)?;
    crate::mcp_stdio::protect_test_stdio_session(&server.id);
    let pid_out = crate::mcp_stdio::call_stdio_mcp_tool(&server, "pid", &json!({}), None).await?;
    assert_ne!(pid_out.text.trim(), "");
    crate::mcp_stdio::unprotect_test_stdio_session(&server.id);

    engine.shutdown().await?;
    let note_text = std::fs::read_to_string(&notes)?;
    assert!(
        note_text.contains("eof"),
        "stdio MCP server must exit and flush eof before shutdown_inner returns"
    );
    drop(engine);

    let reopened = StorageHandle::open(&db_path)?;
    reopened.shutdown()?;
    Ok(())
}
