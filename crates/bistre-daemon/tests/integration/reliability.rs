//! Non-mocked daemon reliability regression tests: abrupt termination (`SIGKILL`) recovery
//! with stale Unix socket cleanup, and concurrent multi-client reconnect waves with graceful stop.

use std::path::PathBuf;
use std::time::Duration;

#[cfg(unix)]
use bistre_core::daemon_launch::{DesktopEngine, open_desktop_engine};
use bistre_core::ipc_client::{daemon_ipc_endpoint, probe_daemon_alive};
use bistre_core::process_util::{desktop_host_command, spawn_contained};
#[cfg(unix)]
use bistre_protocol::{NodeRole, ThreadMode};

type TestResult = Result<(), Box<dyn std::error::Error>>;

async fn wait_for_alive(endpoint: &str, alive: bool) -> bool {
    for _ in 0..80 {
        if probe_daemon_alive(endpoint).await == alive {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    false
}

/// Abrupt `SIGKILL` leaves a stale Unix socket and uncheckpointed WAL on disk; a subsequent
/// `open_desktop_engine` must clean up the stale socket, recover committed WAL data, and
/// support a clean `--stop` shutdown.
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn unix_sigkill_recovers_stale_socket_and_persists_wal_data() -> TestResult {
    let dir = tempfile::tempdir()?;
    let exe = PathBuf::from(env!("CARGO_BIN_EXE_bistre-daemon"));
    let endpoint = daemon_ipc_endpoint(dir.path());

    let mut daemon_cmd = desktop_host_command(&exe);
    daemon_cmd.arg("--data-dir").arg(dir.path());
    let (mut child, _guard) = spawn_contained(&mut daemon_cmd)?;
    assert!(wait_for_alive(&endpoint, true).await);

    let desktop = open_desktop_engine(dir.path(), None).await?;
    assert!(matches!(desktop, DesktopEngine::Daemon(_)));
    let (app, _) = desktop.into_parts();
    let thread = app
        .create_thread(
            None,
            "Before SIGKILL".to_owned(),
            ThreadMode::Act,
            None,
            None,
        )
        .await?;
    app.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "must_survive_sigkill".to_owned(),
        None,
    )
    .await?;
    app.shutdown().await?;
    drop(app);

    let pid = child.id().ok_or("missing daemon pid")?.to_string();
    let mut kill_cmd = bistre_core::process_util::no_window_command("kill");
    kill_cmd.args(["-KILL", &pid]);
    let (mut kill_child, _kill_guard) = spawn_contained(&mut kill_cmd)?;
    assert!(kill_child.wait().await?.success());
    let status = child.wait().await?;
    assert!(!status.success(), "SIGKILL must terminate daemon abruptly");
    assert!(
        std::fs::symlink_metadata(&endpoint).is_ok(),
        "SIGKILL leaves stale socket on disk for next launch to clean up"
    );

    // Reattach via open_desktop_engine: cleans stale socket, boots fresh daemon, recovers WAL.
    let recovered = open_desktop_engine(dir.path(), Some(exe.clone())).await?;
    assert!(matches!(recovered, DesktopEngine::Daemon(_)));
    let (reattached, _) = recovered.into_parts();
    let nodes = reattached.list_nodes(thread.id).await?;
    assert_eq!(nodes.len(), 1);
    assert_eq!(
        nodes.first().map(|n| n.content.as_str()),
        Some("must_survive_sigkill")
    );
    reattached.shutdown().await?;
    drop(reattached);

    let mut stop_cmd = desktop_host_command(&exe);
    stop_cmd.arg("--stop").arg("--data-dir").arg(dir.path());
    let (mut stop_child, _stop_guard) = spawn_contained(&mut stop_cmd)?;
    assert!(stop_child.wait().await?.success());
    assert!(wait_for_alive(&endpoint, false).await);
    assert!(
        std::fs::symlink_metadata(&endpoint).is_err(),
        "graceful stop must remove Unix IPC socket"
    );
    let wal_len = std::fs::metadata(dir.path().join("bistre.sqlite-wal")).map_or(0, |m| m.len());
    assert_eq!(wal_len, 0);
    Ok(())
}

/// Multiple concurrent clients connecting, issuing RPCs, disconnecting, and reconnecting across
/// waves must all share the single resident daemon cleanly and shut down with a 0-byte WAL.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn concurrent_client_reconnect_waves_and_graceful_stop() -> TestResult {
    let dir = tempfile::tempdir()?;
    let exe = PathBuf::from(env!("CARGO_BIN_EXE_bistre-daemon"));
    let endpoint = daemon_ipc_endpoint(dir.path());

    let mut daemon_cmd = desktop_host_command(&exe);
    daemon_cmd.arg("--data-dir").arg(dir.path());
    let (mut child, _guard) = spawn_contained(&mut daemon_cmd)?;
    assert!(wait_for_alive(&endpoint, true).await);

    for wave in 0..2_u32 {
        let mut tasks = Vec::new();
        for idx in 0..4_u32 {
            let dir_path = dir.path().to_path_buf();
            tasks.push(bistre_core::task_spawn::spawn_erased_value(async move {
                let (client, boot_bytes) =
                    bistre_ipc_client::raw_client::IpcRawClient::open_desktop_with_boot_snapshot(
                        &dir_path, None, 20,
                    )
                    .await?;
                assert_ne!(boot_bytes.len(), 0);
                let title = format!("Wave {wave} client {idx}");
                let params = serde_json::json!([null, title, "act", null, null]).to_string();
                let resp = client.call_raw_response("create_thread", &params).await?;
                assert!(resp.binary_payload.is_some());
                client.shutdown().await;
                Ok::<(), bistre_protocol::BistreError>(())
            }));
        }
        for task in tasks {
            task.await??;
        }
    }

    let (verify_client, _) =
        bistre_ipc_client::raw_client::IpcRawClient::open_desktop_with_boot_snapshot(
            dir.path(),
            None,
            20,
        )
        .await?;
    let raw_health = verify_client.call_raw_json("health", "null").await?;
    let health: serde_json::Value = serde_json::from_str(&raw_health)?;
    assert_eq!(health.get("thread_count"), Some(&serde_json::json!(8)));
    verify_client.shutdown().await;
    drop(verify_client);

    let mut stop_cmd = desktop_host_command(&exe);
    stop_cmd.arg("--stop").arg("--data-dir").arg(dir.path());
    let (mut stop_child, _stop_guard) = spawn_contained(&mut stop_cmd)?;
    assert!(stop_child.wait().await?.success());
    assert!(child.wait().await?.success());
    let wal_len = std::fs::metadata(dir.path().join("bistre.sqlite-wal")).map_or(0, |m| m.len());
    assert_eq!(wal_len, 0);
    Ok(())
}
