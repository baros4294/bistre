//! Unit tests for `android_hooks` (bounded WAL checkpoint flush, active-run cancellation, and
//! shared secret-path policy parity under `--features in-process-engine`).

use std::io::ErrorKind;

use serde_json::{Value, json};

use super::{
    DEFAULT_ANDROID_HOOK_TIMEOUT_MS, MAX_ANDROID_HOOK_TIMEOUT_MS, build_cancel_runtime,
    cancel_active_runs_bounded, flush_wal_checkpoint_bounded, is_forbidden_secret_path_ffi,
};
use crate::api::{init_runtime, rpc_call, shutdown_runtime};
use crate::state::{TEST_ENGINE_SERIAL_LOCK, current_in_process_direct};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn dir_string(dir: &tempfile::TempDir) -> Result<String, Box<dyn std::error::Error>> {
    dir.path()
        .to_str()
        .map(str::to_owned)
        .ok_or_else(|| "tempdir path is not valid UTF-8".into())
}

#[test]
fn secret_path_ffi_blocks_secrets_traversal_and_allows_normal_workspace_files() {
    for forbidden in [
        ".env",
        ".env.local",
        "sub/.env.production",
        ".envrc",
        ".ssh/id_rsa",
        "keys/id_ed25519",
        "certs/server.pem",
        "signing/release.keystore",
        ".git/hooks/pre-commit",
        ".git/config",
        ".git/modules/example/config",
        ".git/modules/example/hooks/post-checkout",
        ".git/config.worktree",
        ".git/worktrees/wt1/config.worktree",
        ".git/worktrees/wt1/hooks/post-checkout",
        "submod/.git",
        ".GIT/HEAD",
        ".git./config.worktree",
        "bistre_vault.key.wrapped",
        "bistre.sqlite-wal",
        "../escape.txt",
        "/etc/passwd",
        "CON.txt",
        "SECRET~1.ENV",
    ] {
        assert!(
            is_forbidden_secret_path_ffi(forbidden),
            "expected forbidden secret path: {forbidden}"
        );
    }

    for allowed in [
        "src/main.rs",
        "README.md",
        ".gitignore",
        ".gitattributes",
        "apps/bistre_app/android/app/build.gradle.kts",
        "docs/env_guide.md",
        "config/settings.toml",
    ] {
        assert!(
            !is_forbidden_secret_path_ffi(allowed),
            "expected allowed workspace path: {allowed}"
        );
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn flush_wal_checkpoint_fails_closed_when_uninitialized_or_zero_budget() -> TestResult {
    let _lock = TEST_ENGINE_SERIAL_LOCK.lock().await;
    shutdown_runtime().await?;
    assert!(!flush_wal_checkpoint_bounded(
        DEFAULT_ANDROID_HOOK_TIMEOUT_MS
    ));
    assert!(!flush_wal_checkpoint_bounded(0));
    assert_eq!(
        cancel_active_runs_bounded(DEFAULT_ANDROID_HOOK_TIMEOUT_MS),
        0
    );
    assert_eq!(cancel_active_runs_bounded(0), 0);
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn flush_wal_checkpoint_truncates_wal_and_persists_nodes_across_reopen() -> TestResult {
    let _lock = TEST_ENGINE_SERIAL_LOCK.lock().await;
    let dir = tempfile::tempdir()?;
    let data_dir = dir_string(&dir)?;
    let key = vec![11_u8; 32];

    init_runtime(data_dir.clone(), Some(key.clone())).await?;
    let created: Value = serde_json::from_str(
        &rpc_call(
            "create_thread".to_owned(),
            json!([null, "Android WAL Flush", "act", null, null]).to_string(),
        )
        .await?,
    )?;
    let thread_id = created
        .get("id")
        .and_then(Value::as_str)
        .ok_or("missing thread id")?
        .to_owned();
    rpc_call(
        "append_node".to_owned(),
        json!([
            thread_id,
            null,
            "user",
            "durable message before timeout",
            null
        ])
        .to_string(),
    )
    .await?;

    // Zero timeout budget must fail closed even with a live in-process engine.
    assert!(!flush_wal_checkpoint_bounded(0));
    assert!(flush_wal_checkpoint_bounded(MAX_ANDROID_HOOK_TIMEOUT_MS));
    assert_eq!(
        cancel_active_runs_bounded(DEFAULT_ANDROID_HOOK_TIMEOUT_MS),
        0
    );

    let wal_path = dir.path().join("bistre.sqlite-wal");
    match std::fs::symlink_metadata(&wal_path) {
        Ok(meta) => assert_eq!(
            meta.len(),
            0,
            "WAL checkpoint truncate must flush pending frames to zero bytes"
        ),
        Err(err) if err.kind() == ErrorKind::NotFound => {}
        Err(err) => return Err(err.into()),
    }

    shutdown_runtime().await?;
    assert!(!flush_wal_checkpoint_bounded(
        DEFAULT_ANDROID_HOOK_TIMEOUT_MS
    ));

    init_runtime(data_dir, Some(key)).await?;
    let nodes: Value = serde_json::from_str(
        &rpc_call("list_nodes".to_owned(), json!([thread_id]).to_string()).await?,
    )?;
    shutdown_runtime().await?;
    let first_content = nodes
        .as_array()
        .and_then(|arr| arr.first())
        .and_then(|node| node.get("content"))
        .and_then(Value::as_str);
    assert_eq!(first_content, Some("durable message before timeout"));
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn flush_wal_checkpoint_skips_forensic_scrub_unlike_reclaim_storage() -> TestResult {
    let _lock = TEST_ENGINE_SERIAL_LOCK.lock().await;
    let dir = tempfile::tempdir()?;
    let data_dir = dir_string(&dir)?;
    let key = vec![23_u8; 32];

    init_runtime(data_dir, Some(key)).await?;
    let engine = current_in_process_direct().ok_or("missing in-process engine")?;
    engine
        .storage()
        .set_kv_meta("storage.forensic_scrub_pending".to_owned(), "1".to_owned())?;

    assert!(flush_wal_checkpoint_bounded(
        DEFAULT_ANDROID_HOOK_TIMEOUT_MS
    ));

    let wal_path = dir.path().join("bistre.sqlite-wal");
    match std::fs::symlink_metadata(&wal_path) {
        Ok(meta) => assert_eq!(
            meta.len(),
            0,
            "lightweight WAL checkpoint must still truncate pending WAL frames"
        ),
        Err(err) if err.kind() == ErrorKind::NotFound => {}
        Err(err) => return Err(err.into()),
    }

    // Lightweight checkpoint must NOT run flush_forensic_scrub() / full reclaim_storage().
    assert_eq!(
        engine
            .storage()
            .get_kv_meta("storage.forensic_scrub_pending")?,
        Some("1".to_owned())
    );

    // Explicit reclaim_storage() still flushes the pending forensic scrub as expected.
    engine.storage().reclaim_storage()?;
    assert_eq!(
        engine
            .storage()
            .get_kv_meta("storage.forensic_scrub_pending")?,
        None
    );

    shutdown_runtime().await?;
    Ok(())
}

#[test]
fn cancel_runtime_enables_tokio_io_and_time_drivers() -> TestResult {
    let runtime = build_cancel_runtime()?;
    let bound_port = runtime.block_on(async {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let port = listener.local_addr()?.port();
        tokio::time::sleep(std::time::Duration::from_millis(1)).await;
        Ok::<u16, std::io::Error>(port)
    })?;
    assert!(bound_port > 0);
    Ok(())
}
