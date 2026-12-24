//! The app's desktop start-up against the real `bistre-daemon` binary: it starts the daemon
//! detached, talks to it, reuses it while it runs, and the daemon exits by itself once the
//! app has left and no work is live.

use std::path::{Path, PathBuf};
use std::time::Duration;

use bistre_core::daemon_launch::{DesktopEngine, open_desktop_engine};
use bistre_core::ipc_client::{daemon_ipc_endpoint, probe_daemon_alive};
use bistre_core::process_util::{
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
async fn the_app_starts_the_daemon_uses_it_and_the_daemon_leaves_when_idle() -> TestResult {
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
async fn daemon_stop_flag_drains_inflight_rpc_and_checkpoints_wal() -> TestResult {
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
async fn unix_sigterm_gracefully_drains_and_checkpoints_wal() -> TestResult {
    let dir = tempfile::tempdir()?;
    let exe = PathBuf::from(env!("CARGO_BIN_EXE_bistre-daemon"));
    let endpoint = daemon_ipc_endpoint(dir.path());
    let mut daemon_cmd = desktop_host_command(&exe);
    daemon_cmd.arg("--data-dir").arg(dir.path());
    let (mut child, _daemon_guard) = spawn_contained(&mut daemon_cmd)?;
    assert!(wait_for(true, &endpoint).await);
    let pid = child.id().ok_or("missing daemon pid")?.to_string();
    let mut kill_cmd = bistre_core::process_util::no_window_command("kill");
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

#[cfg(target_os = "linux")]
struct StalledDbusServer {
    _sock_dir: tempfile::TempDir,
    bus_address: String,
    connected_rx: Option<tokio::sync::oneshot::Receiver<()>>,
    stall_task: tokio::task::JoinHandle<()>,
}

#[cfg(target_os = "linux")]
impl StalledDbusServer {
    fn bind() -> Result<Self, Box<dyn std::error::Error>> {
        let sock_dir = tempfile::tempdir()?;
        let sock_path = sock_dir.path().join("stalled-dbus.sock");
        let listener = tokio::net::UnixListener::bind(&sock_path)?;
        let (dbus_connected_tx, dbus_connected_rx) = tokio::sync::oneshot::channel::<()>();
        // Hold accepted D-Bus connections open without answering to simulate a hung Secret Service.
        let stall_task = tokio::spawn(async move {
            let mut signal = Some(dbus_connected_tx);
            let mut held = Vec::new();
            while let Ok((stream, _)) = listener.accept().await {
                if let Some(tx) = signal.take()
                    && tx.send(()).is_err()
                {
                    break;
                }
                held.push(stream);
            }
        });
        Ok(Self {
            _sock_dir: sock_dir,
            bus_address: format!("unix:path={}", sock_path.display()),
            connected_rx: Some(dbus_connected_rx),
            stall_task,
        })
    }

    async fn wait_until_connected(&mut self) -> TestResult {
        let rx = self
            .connected_rx
            .take()
            .ok_or("D-Bus connect signal already consumed")?;
        tokio::time::timeout(Duration::from_secs(5), rx)
            .await
            .map_err(|_| "daemon never attempted D-Bus Secret Service connect")?
            .map_err(|_| "D-Bus stall listener dropped early")?;
        Ok(())
    }
}

#[cfg(target_os = "linux")]
impl Drop for StalledDbusServer {
    fn drop(&mut self) {
        self.stall_task.abort();
    }
}

/// Linux cold start with a stalled D-Bus Secret Service must time out within `DAEMON_START_WAIT`,
/// log `secret_service_timeout`, bind local IPC, and let `open_desktop_engine` connect without
/// failing with `data_folder_busy`.
#[cfg(target_os = "linux")]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn linux_stalled_secret_service_binds_ipc_before_start_wait() -> TestResult {
    use std::process::Stdio;
    use tokio::io::AsyncReadExt;

    let dir = tempfile::tempdir()?;
    let mut dbus = StalledDbusServer::bind()?;
    let exe = PathBuf::from(env!("CARGO_BIN_EXE_bistre-daemon"));
    let endpoint = daemon_ipc_endpoint(dir.path());
    let start = tokio::time::Instant::now();

    let mut daemon_cmd = desktop_host_command(&exe);
    daemon_cmd
        .arg("--data-dir")
        .arg(dir.path())
        .env("DBUS_SESSION_BUS_ADDRESS", &dbus.bus_address)
        .env_remove("BISTRE_VAULT_PASSPHRASE")
        .env("RUST_LOG", "warn")
        .stdout(Stdio::piped());
    let (mut child, _daemon_guard) = spawn_contained(&mut daemon_cmd)?;
    let mut stdout_pipe = child.stdout.take().ok_or("missing daemon stdout pipe")?;

    // Wait until the daemon is actively blocked inside Secret Service D-Bus connect, then prove
    // `daemon.lock` is NOT held during the D-Bus wait.
    dbus.wait_until_connected().await?;
    let probe_lock = bistre_core::daemon_launch::WriterLock::try_acquire(dir.path())?;
    assert!(
        probe_lock.is_some(),
        "daemon must not hold WriterLock while awaiting Secret Service"
    );
    drop(probe_lock);

    let ready = tokio::time::timeout(
        bistre_core::daemon_launch::DAEMON_START_WAIT,
        wait_for(true, &endpoint),
    )
    .await
    .is_ok_and(|alive| alive);
    let elapsed = start.elapsed();
    assert!(
        ready,
        "daemon must bind local IPC before DAEMON_START_WAIT even with stalled Secret Service"
    );
    assert!(
        elapsed < bistre_core::daemon_launch::DAEMON_START_WAIT,
        "daemon cold start ({elapsed:?}) must finish inside DAEMON_START_WAIT"
    );

    let desktop = open_desktop_engine(dir.path(), None).await?;
    assert!(matches!(desktop, DesktopEngine::Daemon(_)));
    let (app, lock) = desktop.into_parts();
    assert!(lock.is_none());
    app.shutdown().await?;
    drop(app);

    let mut stop_cmd = desktop_host_command(&exe);
    stop_cmd.arg("--stop").arg("--data-dir").arg(dir.path());
    let (mut stop_child, _stop_guard) = spawn_contained(&mut stop_cmd)?;
    assert!(stop_child.wait().await?.success());
    assert!(child.wait().await?.success());
    drop(dbus);

    let mut stdout_buf = String::new();
    stdout_pipe.read_to_string(&mut stdout_buf).await?;
    assert!(
        stdout_buf.contains("diag.crypto.vault_unavailable"),
        "expected CryptoVaultUnavailable diagnostic in stdout: {stdout_buf}"
    );
    assert!(
        stdout_buf.contains("secret_service_timeout"),
        "expected secret_service_timeout detail in stdout: {stdout_buf}"
    );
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
    assert_eq!(std::fs::read(&blocking_path)?, b"keep-me");
    let lock = bistre_core::daemon_launch::WriterLock::try_acquire(dir.path())?;
    assert!(
        lock.is_some(),
        "daemon.lock must be released after startup IPC bind failure"
    );
    Ok(())
}
