//! The app's desktop start-up against the real `bistre-daemon` binary: it starts the daemon
//! detached, talks to it, reuses it while it runs, and the daemon exits by itself once the
//! app has left and no work is live.

use std::path::{Path, PathBuf};
use std::time::Duration;

use super::launch_support::{DesktopEngine, open_desktop_engine};
use bistre_ipc_client::client::{daemon_ipc_endpoint, probe_daemon_alive};
use bistre_platform::process_util::{
    ContainedStdioConfig, desktop_host_command, run_bounded, spawn_contained,
    spawn_contained_with_stdio,
};
use bistre_protocol::ThreadMode;

type TestResult = Result<(), Box<dyn std::error::Error>>;

async fn wait_for(alive: bool, endpoint: &str) -> bool {
    for _ in 0..80 {
        if probe_daemon_alive(endpoint).await == alive {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    false
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn daemon_starts_serves_exits_when_idle() -> TestResult {
    let dir = tempfile::tempdir()?;
    let exe = PathBuf::from(env!("CARGO_BIN_EXE_bistre-daemon"));
    let endpoint = daemon_ipc_endpoint(dir.path());
    assert!(!probe_daemon_alive(&endpoint).await);

    let first = open_desktop_engine(dir.path(), Some(exe.clone())).await?;
    assert!(matches!(first, DesktopEngine::Daemon(_)));
    let (app, lock) = first.into_parts();
    assert!(lock.is_none(), "the app holds no writer lock with a daemon");
    let thread = app
        .create_thread(
            None,
            "Via the daemon".to_owned(),
            ThreadMode::Act,
            None,
            None,
        )
        .await?;

    // A second window finds the same daemon and sees the same data.
    let second = open_desktop_engine(dir.path(), Some(exe)).await?;
    let (other, _) = second.into_parts();
    let listed = other.list_threads(None).await?;
    assert!(listed.iter().any(|t| t.id == thread.id));

    other.shutdown().await?;
    app.shutdown().await?;
    drop((app, other));
    assert!(
        wait_for(false, &endpoint).await,
        "the daemon exits once no app is attached and nothing runs"
    );
    Ok(())
}

/// Req #7 (`D5-5`): `bistre-daemon --stop` triggers authenticated graceful shutdown, draining
/// in-flight RPCs and checkpointing/truncating SQLite WAL cleanly on Windows & Unix.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn daemon_stop_flag_drains_rpc_checkpoints() -> TestResult {
    let dir = tempfile::tempdir()?;
    let exe = PathBuf::from(env!("CARGO_BIN_EXE_bistre-daemon"));
    let endpoint = daemon_ipc_endpoint(dir.path());

    // Start the daemon directly (non-active-scoped) so it stays resident until `--stop`.
    // Retain session env (`XDG_RUNTIME_DIR`) so child and test compute the same Unix socket path.
    let mut daemon_cmd = desktop_host_command(&exe);
    daemon_cmd.arg("--data-dir").arg(dir.path());
    let (mut child, _daemon_guard) = spawn_contained(&mut daemon_cmd)?;
    assert!(
        wait_for(true, &endpoint).await,
        "daemon did not start in time"
    );

    let desktop = open_desktop_engine(dir.path(), None).await?;
    let (app, _) = desktop.into_parts();
    let thread = app
        .create_thread(
            None,
            "Before graceful stop".to_owned(),
            ThreadMode::Act,
            None,
            None,
        )
        .await?;
    app.append_node(
        thread.id.clone(),
        None,
        bistre_protocol::NodeRole::User,
        "persisted_before_stop".to_owned(),
        None,
    )
    .await?;

    // Invoke `bistre-daemon --stop --data-dir <dir>` while an RPC runs concurrently.
    let rpc_check = app.list_nodes(thread.id.clone());
    let mut stop_cmd = desktop_host_command(&exe);
    stop_cmd.arg("--stop").arg("--data-dir").arg(dir.path());
    let (mut stop_child, _stop_guard) = spawn_contained(&mut stop_cmd)?;
    let nodes = rpc_check.await?;
    assert_eq!(nodes.len(), 1);
    // Detach the client before daemon finishes exiting so client failover does not reopen the DB.
    app.shutdown().await?;
    drop(app);

    let stop_status = stop_child.wait().await?;
    assert!(stop_status.success(), "--stop must exit 0");

    // Daemon child exits cleanly with code 0 within the grace window.
    let exit_status = child.wait().await?;
    assert!(
        exit_status.success(),
        "daemon must exit cleanly after --stop"
    );

    // WAL file must be truncated (absent or 0 bytes) and committed data intact on reopen.
    let wal_path = dir.path().join("bistre.sqlite-wal");
    let wal_len = std::fs::metadata(&wal_path).map_or(0, |m| m.len());
    assert_eq!(wal_len, 0, "graceful shutdown must truncate -wal");

    let reopened = bistre_core::InProcessEngine::open(dir.path(), None)?;
    let reopened_nodes = reopened.list_nodes(thread.id).await?;
    assert_eq!(
        reopened_nodes.first().map(|n| n.content.as_str()),
        Some("persisted_before_stop")
    );
    reopened.shutdown().await?;
    Ok(())
}

/// Req #7 (`D5-5`, Unix): `SIGTERM` gracefully stops the resident daemon and truncates WAL.
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn unix_sigterm_drains_checkpoints_wal() -> TestResult {
    let dir = tempfile::tempdir()?;
    let exe = PathBuf::from(env!("CARGO_BIN_EXE_bistre-daemon"));
    let endpoint = daemon_ipc_endpoint(dir.path());
    let mut daemon_cmd = desktop_host_command(&exe);
    daemon_cmd.arg("--data-dir").arg(dir.path());
    let (mut child, _daemon_guard) = spawn_contained(&mut daemon_cmd)?;
    assert!(wait_for(true, &endpoint).await);
    let pid = child.id().ok_or("missing daemon pid")?.to_string();
    let mut kill_cmd = bistre_platform::process_util::no_window_command("kill");
    kill_cmd.args(["-TERM", &pid]);
    let (mut kill_child, _kill_guard) = spawn_contained(&mut kill_cmd)?;
    let sent = kill_child.wait().await?;
    assert!(sent.success());
    let exit_status = child.wait().await?;
    assert!(exit_status.success());
    let wal_len = std::fs::metadata(dir.path().join("bistre.sqlite-wal")).map_or(0, |m| m.len());
    assert_eq!(wal_len, 0);
    Ok(())
}

async fn assert_cli_rejected_without_side_effects(exe: &Path, args: &[&str]) -> TestResult {
    let xdg_dir = tempfile::tempdir()?;
    let work_dir = tempfile::tempdir()?;

    let mut cmd = desktop_host_command(exe);
    cmd.args(args)
        .current_dir(work_dir.path())
        .env_remove("BISTRE_DATA_DIR")
        .env("XDG_DATA_HOME", xdg_dir.path())
        .env("HOME", xdg_dir.path())
        .env("LOCALAPPDATA", xdg_dir.path())
        .env("USERPROFILE", xdg_dir.path());

    let output = run_bounded(cmd, Duration::from_secs(5)).await?;
    assert_eq!(
        output.status.code(),
        Some(2),
        "expected exit code 2 for args {args:?}, stdout={}, stderr={}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr),
    );
    assert!(
        !String::from_utf8_lossy(&output.stderr).trim().is_empty(),
        "expected non-empty stderr for args {args:?}"
    );
    assert_eq!(
        std::fs::read_dir(xdg_dir.path())?.count(),
        0,
        "must not create files in default data dir root for args {args:?}"
    );
    assert_eq!(
        std::fs::read_dir(work_dir.path())?.count(),
        0,
        "must not create files in working dir for args {args:?}"
    );
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cli_rejects_malformed_data_dir() -> TestResult {
    let exe = PathBuf::from(env!("CARGO_BIN_EXE_bistre-daemon"));
    let valid_dir = tempfile::tempdir()?;
    let valid_str = valid_dir.path().to_string_lossy().into_owned();

    let cases: &[&[&str]] = &[
        &["--health-check", "--data-dir"],
        &["--stop", "--data-dir"],
        &["--data-dir", "--health-check"],
        &["--health-check", "--data-dir", ""],
        &["--health-check", "--data-dir", "   "],
        &["--data-dir", &valid_str, "--data-dir"],
    ];
    for args in cases {
        assert_cli_rejected_without_side_effects(&exe, args).await?;
    }
    assert_eq!(
        std::fs::read_dir(valid_dir.path())?.count(),
        0,
        "repeated --data-dir with missing value must not touch first valid dir"
    );
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cli_rejects_invalid_seed_synthetic() -> TestResult {
    let exe = PathBuf::from(env!("CARGO_BIN_EXE_bistre-daemon"));
    let cases: &[&[&str]] = &[
        &["--seed-synthetic"],
        &["--seed-synthetic", "--health-check"],
        &["--seed-synthetic", "0"],
        &["--seed-synthetic", "abc"],
        &["--seed-synthetic", "-5"],
    ];
    for args in cases {
        assert_cli_rejected_without_side_effects(&exe, args).await?;
    }
    Ok(())
}

fn production_layout_paths(root: &Path) -> (PathBuf, PathBuf, &'static str) {
    #[cfg(windows)]
    {
        (
            root.join("Bistre"),
            root.join("Bistre").join("data"),
            "LOCALAPPDATA",
        )
    }
    #[cfg(not(windows))]
    {
        (
            root.join("dev.bistre.bistre_app").join("bistre_data"),
            root.join("bistre"),
            "XDG_DATA_HOME",
        )
    }
}

/// Bare `bistre-daemon --stop` and `--health-check` (without `--data-dir`) must resolve the
/// desktop app's production data directory layout on both Unix and Windows without creating
/// stray legacy `bistre` or `Bistre\data` directories.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn bare_cli_targets_production_data_dir() -> TestResult {
    use tokio::io::AsyncReadExt;

    let root = tempfile::tempdir()?;
    let exe = PathBuf::from(env!("CARGO_BIN_EXE_bistre-daemon"));
    let (prod_dir, stray_dir, env_key) = production_layout_paths(root.path());
    let endpoint = daemon_ipc_endpoint(&prod_dir);

    let mut daemon_cmd = desktop_host_command(&exe);
    daemon_cmd
        .arg("--data-dir")
        .arg(&prod_dir)
        .env_remove("BISTRE_DATA_DIR");
    let (mut child, _daemon_guard) = spawn_contained(&mut daemon_cmd)?;
    assert!(
        wait_for(true, &endpoint).await,
        "daemon did not start in production layout"
    );

    let desktop = open_desktop_engine(&prod_dir, None).await?;
    assert!(matches!(desktop, DesktopEngine::Daemon(_)));
    let (app, _) = desktop.into_parts();
    app.create_thread(
        None,
        "Default data dir check".to_owned(),
        ThreadMode::Act,
        None,
        None,
    )
    .await?;
    app.shutdown().await?;
    drop(app);

    let mut stop_cmd = desktop_host_command(&exe);
    stop_cmd
        .arg("--stop")
        .env_remove("BISTRE_DATA_DIR")
        .env(env_key, root.path());
    let (mut stop_child, _stop_guard) = spawn_contained(&mut stop_cmd)?;
    assert!(
        stop_child.wait().await?.success(),
        "bare --stop must exit 0"
    );
    assert!(
        child.wait().await?.success(),
        "daemon must exit cleanly after bare --stop"
    );
    let wal_len = std::fs::metadata(prod_dir.join("bistre.sqlite-wal")).map_or(0, |m| m.len());
    assert_eq!(wal_len, 0, "bare --stop must truncate -wal");

    let mut health_cmd = desktop_host_command(&exe);
    health_cmd
        .arg("--health-check")
        .env_remove("BISTRE_DATA_DIR")
        .env(env_key, root.path());
    let (mut health_child, _health_guard) =
        spawn_contained_with_stdio(&mut health_cmd, ContainedStdioConfig([false, true, false]))?;
    let mut stdout_buf = String::new();
    health_child
        .stdout
        .take()
        .ok_or("missing health-check stdout pipe")?
        .read_to_string(&mut stdout_buf)
        .await?;
    assert!(
        health_child.wait().await?.success(),
        "bare --health-check must exit 0"
    );
    assert!(
        stdout_buf.contains("\"status_key\":\"diag.ok\""),
        "expected diag.ok in health output: {stdout_buf}"
    );
    assert!(
        stdout_buf.contains("\"thread_count\":1"),
        "expected thread_count 1 in health output: {stdout_buf}"
    );
    assert!(
        std::fs::symlink_metadata(&stray_dir).is_err(),
        "bare commands must not create stray legacy data dir at {}",
        stray_dir.display()
    );
    Ok(())
}

/// Unix IPC bind failure when `d.sock` is occupied by a regular file must fail fast with a
/// non-zero exit code, never log `bistre-daemon ready`, preserve the blocking file, and release
/// `daemon.lock`.
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn unix_blocked_socket_exits_nonzero() -> TestResult {
    use std::io::Write as _;
    use std::process::Stdio;
    use tokio::io::AsyncReadExt as _;

    let dir = tempfile::tempdir()?;
    let blocking_path = dir.path().join("d.sock");
    let mut blocker = std::fs::File::create(&blocking_path)?;
    blocker.write_all(b"keep-me")?;
    drop(blocker);

    let exe = PathBuf::from(env!("CARGO_BIN_EXE_bistre-daemon"));
    let mut daemon_cmd = desktop_host_command(&exe);
    daemon_cmd
        .arg("--data-dir")
        .arg(dir.path())
        .env_remove("XDG_RUNTIME_DIR")
        .env("RUST_LOG", "info")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let (mut child, _daemon_guard) = spawn_contained(&mut daemon_cmd)?;
    let mut stdout_pipe = child.stdout.take().ok_or("missing daemon stdout pipe")?;
    let mut stderr_pipe = child.stderr.take().ok_or("missing daemon stderr pipe")?;
    let status = tokio::time::timeout(Duration::from_secs(10), child.wait()).await??;
    let mut stdout_buf = String::new();
    let mut stderr_buf = String::new();
    stdout_pipe.read_to_string(&mut stdout_buf).await?;
    stderr_pipe.read_to_string(&mut stderr_buf).await?;
    let combined = format!("{stdout_buf}{stderr_buf}");

    assert!(
        !status.success(),
        "daemon must exit non-zero when IPC socket path is blocked; logs: {combined}"
    );
    assert!(
        !combined.contains("bistre-daemon ready"),
        "daemon must not log ready after IPC bind failure; logs: {combined}"
    );
    assert!(
        combined.contains("ipc_path_not_socket"),
        "expected ipc_path_not_socket diagnostic in logs: {combined}"
    );
    let meta = std::fs::symlink_metadata(&blocking_path)?;
    assert!(meta.is_file(), "blocking regular file must remain intact");
    assert_eq!(
        bistre_protocol::read_bounded_bytes(&blocking_path, 16 * 1024 * 1024)?,
        b"keep-me"
    );
    let lock = bistre_daemon::daemon_launch::WriterLock::try_acquire(dir.path())?;
    assert!(
        lock.is_some(),
        "daemon.lock must be released after startup IPC bind failure"
    );
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn concurrent_cold_start_mux_boot_shares_single_daemon() -> TestResult {
    let dir = tempfile::tempdir()?;
    let exe = PathBuf::from(env!("CARGO_BIN_EXE_bistre-daemon"));
    let endpoint = daemon_ipc_endpoint(dir.path());
    assert!(!probe_daemon_alive(&endpoint).await);

    let mut tasks = Vec::new();
    for _ in 0..3 {
        let dir_path = dir.path().to_path_buf();
        let exe_path = exe.clone();
        tasks.push(bistre_core::task_spawn::spawn_erased_value(async move {
            bistre_ipc_client::raw_client::IpcRawClient::open_desktop_with_boot_snapshot(
                &dir_path,
                Some(exe_path),
                50,
            )
            .await
        }));
    }

    let mut clients = Vec::new();
    for task in tasks {
        let (client, boot_bytes) = task.await??;
        assert_ne!(boot_bytes.len(), 0);
        clients.push(client);
    }

    let (first, rest) = clients.split_first().ok_or("missing concurrent client")?;
    let created = first
        .call_raw_response(
            "create_thread",
            r#"[null,"Concurrent cold start","act",null,null]"#,
        )
        .await?;
    assert!(created.binary_payload.is_some());
    for client in rest {
        let raw_health = client.call_raw_json("health", "null").await?;
        let health: serde_json::Value = serde_json::from_str(&raw_health)?;
        assert_eq!(health.get("thread_count"), Some(&serde_json::json!(1)));
    }

    for client in &clients {
        client.shutdown().await;
    }
    drop(clients);
    assert!(
        wait_for(false, &endpoint).await,
        "shared daemon must exit cleanly once all concurrent clients detach"
    );
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn single_pass_bootstrap_runs_erase_on_start_under_lock() -> TestResult {
    let dir = tempfile::tempdir()?;
    let exe = PathBuf::from(env!("CARGO_BIN_EXE_bistre-daemon"));
    let endpoint = daemon_ipc_endpoint(dir.path());
    let stale_file = dir.path().join("stale-before-wipe.txt");
    let marker = dir.path().join("erase-on-start");
    bistre_protocol::atomic_write_bytes(&stale_file, b"wipe-me")?;
    bistre_protocol::atomic_write_bytes(&marker, b"")?;

    let (client, boot_bytes) =
        bistre_ipc_client::raw_client::IpcRawClient::open_desktop_with_boot_snapshot(
            dir.path(),
            Some(exe),
            50,
        )
        .await?;
    assert_ne!(boot_bytes.len(), 0);
    assert!(
        std::fs::symlink_metadata(&stale_file).is_err(),
        "erase-on-start must remove stale files during single-pass bootstrap"
    );
    assert!(
        std::fs::symlink_metadata(&marker).is_err(),
        "erase-on-start marker must be cleared after verified wipe"
    );

    client.shutdown().await;
    drop(client);
    assert!(wait_for(false, &endpoint).await);
    Ok(())
}
