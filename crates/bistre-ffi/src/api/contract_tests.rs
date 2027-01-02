//! Dual-mode Rust FFI contract tests exercising live SQLite + engine responses across:
//! 1. Desktop IPC transport against a spawned `bistre-daemon` (default desktop path, zero `bistre-core` link).
//! 2. Direct in-process transport gated behind `#[cfg(feature = "in-process-engine")]`
//!    (tested via `--features in-process-engine` and on Android).

use serde_json::{Value, json};

use super::{init_runtime, reclaim_idle_memory, rpc_call, rpc_call_bin, shutdown_runtime};
use crate::state::TEST_ENGINE_SERIAL_LOCK as CONTRACT_LOCK;

#[path = "lifecycle_tests.rs"]
mod lifecycle_tests;
#[path = "projection_tests.rs"]
mod projection_tests;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn parse_json(raw: &str) -> Result<Value, Box<dyn std::error::Error>> {
    Ok(serde_json::from_str(raw)?)
}

fn dir_string(dir: &tempfile::TempDir) -> Result<String, Box<dyn std::error::Error>> {
    dir.path()
        .to_str()
        .map(str::to_owned)
        .ok_or_else(|| "tempdir path is not valid UTF-8".into())
}

struct RoundtripSnapshot {
    health: Value,
    thread_id: String,
    appended: bistre_protocol::ProjectedNodeRecord,
    thread_listed: bool,
    nodes: Vec<bistre_protocol::ProjectedNodeRecord>,
}

async fn run_schema_and_thread_roundtrip(
    health_raw: &str,
    title: &str,
    content: &str,
) -> Result<RoundtripSnapshot, Box<dyn std::error::Error>> {
    let health = parse_json(health_raw)?;
    let created = bistre_protocol::decode_thread_summary(
        &rpc_call_bin(
            "create_thread".to_owned(),
            json!([null, title, "act", null, null]).to_string(),
        )
        .await?,
    )?;
    let thread_id = created.id;
    let appended = bistre_protocol::decode_projected_node(
        &rpc_call_bin(
            "append_node".to_owned(),
            json!([thread_id, null, "user", content, null]).to_string(),
        )
        .await?,
    )?;
    let threads = bistre_protocol::decode_thread_summaries(
        &rpc_call_bin("list_threads".to_owned(), "[null]".to_owned()).await?,
    )?;
    let thread_listed = threads
        .iter()
        .any(|t| t.id == thread_id && t.title == title);
    let nodes = bistre_protocol::decode_projected_nodes(
        &rpc_call_bin("list_nodes".to_owned(), json!([thread_id]).to_string()).await?,
    )?;
    Ok(RoundtripSnapshot {
        health,
        thread_id,
        appended,
        thread_listed,
        nodes,
    })
}

async fn assert_lightweight_queries_contract(thread_id: &str, node_id: &str) -> TestResult {
    let summary = bistre_protocol::decode_thread_node_summary(
        &rpc_call_bin(
            "list_thread_summary".to_owned(),
            json!([thread_id]).to_string(),
        )
        .await?,
    )?;
    assert_eq!(summary.total_nodes, 1);
    assert_eq!(summary.user_turns, 1);

    rpc_call(
        "set_kv_meta".to_owned(),
        json!([
            format!("thread_pinned_nodes:{thread_id}"),
            json!([node_id]).to_string()
        ])
        .to_string(),
    )
    .await?;
    let pinned = bistre_protocol::decode_projected_nodes(
        &rpc_call_bin(
            "list_pinned_nodes".to_owned(),
            json!([thread_id]).to_string(),
        )
        .await?,
    )?;
    assert_eq!(pinned.len(), 1);
    assert_eq!(pinned.first().map(|n| n.id.as_str()), Some(node_id));

    let outline = bistre_protocol::decode_tree_outline(
        &rpc_call_bin(
            "list_tree_outline".to_owned(),
            json!([thread_id]).to_string(),
        )
        .await?,
    )?;
    assert_eq!(outline.len(), 1);

    let around = bistre_protocol::decode_projected_nodes(
        &rpc_call_bin(
            "list_nodes_window_around".to_owned(),
            json!([thread_id, node_id, 10, 10]).to_string(),
        )
        .await?,
    )?;
    assert_eq!(around.len(), 1);

    let unread = rpc_call_bin("list_unread_done_summary".to_owned(), "null".to_owned()).await?;
    assert_ne!(unread.len(), 0);

    let checkpoints = bistre_protocol::decode_checkpoints(
        &rpc_call_bin(
            "list_checkpoints".to_owned(),
            json!([thread_id, 10]).to_string(),
        )
        .await?,
    )?;
    assert_eq!(checkpoints, Vec::new());

    assert_boot_snapshot_contract(thread_id).await
}

async fn assert_boot_snapshot_contract(thread_id: &str) -> TestResult {
    let boot = bistre_protocol::decode_boot_snapshot_ui(
        &rpc_call_bin("boot_snapshot".to_owned(), json!([50]).to_string()).await?,
    )?;
    assert_eq!(boot.active_thread_id.as_deref(), Some(thread_id));
    assert_eq!(boot.active_nodes.len(), 0);
    assert_eq!(
        boot.active_render_projection.as_ref().map(|p| p.rows.len()),
        Some(1)
    );
    assert!(
        boot.providers
            .iter()
            .all(|p| !p.id.is_empty() && !p.name.is_empty())
    );
    Ok(())
}

async fn update_and_save_settings(
    theme: &str,
    locale: &str,
    font_size_px: u32,
    reading_width_px: u32,
) -> Result<bistre_protocol::AppSettings, Box<dyn std::error::Error>> {
    use bistre_protocol::{SettingId, SettingMutation, SettingValue};
    for mutation in [
        SettingMutation {
            id: SettingId::Theme,
            value: SettingValue::Text(theme.to_owned()),
        },
        SettingMutation {
            id: SettingId::Locale,
            value: SettingValue::Text(locale.to_owned()),
        },
        SettingMutation {
            id: SettingId::FontSizePx,
            value: SettingValue::Int(i64::from(font_size_px)),
        },
        SettingMutation {
            id: SettingId::ReadingWidthPx,
            value: SettingValue::Int(i64::from(reading_width_px)),
        },
        SettingMutation {
            id: SettingId::MaskWindowTitle,
            value: SettingValue::Bool(true),
        },
    ] {
        bistre_protocol::decode_setting_mutation_result(
            &rpc_call_bin(
                "apply_setting_mutation".to_owned(),
                json!([mutation]).to_string(),
            )
            .await?,
        )?;
    }
    load_settings_bin().await
}

async fn load_settings_bin() -> Result<bistre_protocol::AppSettings, Box<dyn std::error::Error>> {
    Ok(bistre_protocol::decode_settings(
        &rpc_call_bin("load_settings".to_owned(), "null".to_owned()).await?,
    )?)
}

async fn assert_typed_error_propagation() -> TestResult {
    let missing = rpc_call(
        "export_thread".to_owned(),
        json!(["missing-thread-id", "json"]).to_string(),
    )
    .await;
    assert_eq!(missing.err().as_deref(), Some("diag.storage.not_found"));

    let bad_json = rpc_call("list_threads".to_owned(), "{not-json".to_owned()).await;
    assert_eq!(
        bad_json.err().as_deref(),
        Some("diag.validation.invalid_input:rpc_params")
    );

    let unknown = rpc_call("no_such_rpc_method".to_owned(), "null".to_owned()).await;
    assert_eq!(
        unknown.err().as_deref(),
        Some("diag.validation.invalid_input:unknown_rpc_method")
    );
    Ok(())
}

#[cfg(any(windows, target_os = "linux"))]
mod ipc_contract {
    use std::path::{Path, PathBuf};
    use std::time::Duration;

    use bistre_ipc_client::client::{
        daemon_ipc_endpoint, probe_daemon_alive, request_daemon_shutdown,
    };
    use bistre_ipc_client::locks::wait_until;

    use super::*;

    struct SpawnedDaemon {
        endpoint: String,
    }

    fn is_regular_file(path: &Path) -> bool {
        std::fs::symlink_metadata(path).is_ok_and(|meta| meta.is_file())
    }

    fn locate_daemon_exe() -> Result<PathBuf, Box<dyn std::error::Error>> {
        if let Some(found) = bistre_ipc_client::locks::bundled_daemon_exe() {
            return Ok(found);
        }
        let bin_name = if cfg!(windows) {
            "bistre-daemon.exe"
        } else {
            "bistre-daemon"
        };
        let manifest_fallback = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("..")
            .join("..")
            .join("target")
            .join("debug")
            .join(bin_name);
        if is_regular_file(&manifest_fallback) {
            return Ok(manifest_fallback);
        }
        Err(format!(
            "{bin_name} not found; run `cargo build -p bistre-daemon` or workspace nextest"
        )
        .into())
    }

    async fn spawn_test_daemon(
        data_dir: &Path,
    ) -> Result<SpawnedDaemon, Box<dyn std::error::Error>> {
        let exe = locate_daemon_exe()?;
        let endpoint = daemon_ipc_endpoint(data_dir);
        bistre_crypto::containment::spawn_detached_daemon(&exe, data_dir)?;
        if wait_until(
            Duration::from_secs(25),
            || probe_daemon_alive(&endpoint),
            true,
        )
        .await
        {
            return Ok(SpawnedDaemon { endpoint });
        }
        if let Err(err) = request_daemon_shutdown(&endpoint).await {
            tracing::debug!(
                key = err.key.as_key(),
                "cleanup shutdown after daemon start timeout"
            );
        }
        Err("spawned bistre-daemon did not become reachable over IPC in time".into())
    }

    impl SpawnedDaemon {
        async fn stop_cleanly(self) -> TestResult {
            request_daemon_shutdown(&self.endpoint).await?;
            let stopped = wait_until(
                Duration::from_secs(10),
                || probe_daemon_alive(&self.endpoint),
                false,
            )
            .await;
            assert!(
                stopped,
                "bistre-daemon must exit cleanly after daemon_shutdown RPC"
            );
            Ok(())
        }
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn ipc_ffi_schema_init_thread_create_read() -> TestResult {
        let _lock = CONTRACT_LOCK.lock().await;
        let dir = tempfile::tempdir()?;
        let daemon = spawn_test_daemon(dir.path()).await?;
        let health_raw = init_runtime(dir_string(&dir)?, None).await?;
        let snap = run_schema_and_thread_roundtrip(
            &health_raw,
            "IPC Contract Thread",
            "stored via daemon IPC",
        )
        .await;
        let queries_ok = match &snap {
            Ok(s) => assert_lightweight_queries_contract(&s.thread_id, &s.appended.id).await,
            Err(_) => Ok(()),
        };
        shutdown_runtime().await?;
        daemon.stop_cleanly().await?;
        queries_ok?;
        let snap = snap?;
        assert_eq!(
            snap.health.get("status_key").and_then(Value::as_str),
            Some("diag.ok")
        );
        assert_eq!(
            snap.health.get("wal_mode_active").and_then(Value::as_bool),
            Some(true)
        );
        assert_eq!(
            snap.health.get("core_version").and_then(Value::as_str),
            Some(bistre_ipc_client::CORE_VERSION)
        );
        assert!(
            snap.health
                .get("schema_version")
                .and_then(Value::as_u64)
                .is_some_and(|v| v >= 1)
        );
        assert_ne!(snap.thread_id, "");
        assert!(snap.thread_listed);
        assert!(!snap.appended.interrupted);
        assert_eq!(snap.nodes.len(), 1);
        assert_eq!(
            snap.nodes.first().map(|n| n.content.as_str()),
            Some("stored via daemon IPC")
        );
        Ok(())
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn ipc_ffi_settings_roundtrip_persists_across_reconnect() -> TestResult {
        let _lock = CONTRACT_LOCK.lock().await;
        let dir = tempfile::tempdir()?;
        let data_dir = dir_string(&dir)?;
        let daemon = spawn_test_daemon(dir.path()).await?;

        init_runtime(data_dir.clone(), None).await?;
        let saved = update_and_save_settings("night", "vi", 19, 860).await?;
        shutdown_runtime().await?;

        init_runtime(data_dir, None).await?;
        let reloaded = load_settings_bin().await;
        shutdown_runtime().await?;
        daemon.stop_cleanly().await?;
        let reloaded = reloaded?;
        assert_eq!(saved.theme, "night");
        assert_eq!(reloaded.theme, "night");
        assert_eq!(reloaded.locale, "vi");
        assert_eq!(reloaded.font_size_px, 19);
        assert_eq!(reloaded.reading_width_px, 860);
        assert!(reloaded.mask_window_title_and_notifications);
        Ok(())
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn ipc_ffi_propagates_typed_storage_validation_errors() -> TestResult {
        let _lock = CONTRACT_LOCK.lock().await;
        let dir = tempfile::tempdir()?;
        let daemon = spawn_test_daemon(dir.path()).await?;
        init_runtime(dir_string(&dir)?, None).await?;
        let check = assert_typed_error_propagation().await;
        shutdown_runtime().await?;
        let after_shutdown = rpc_call("list_threads".to_owned(), "[null]".to_owned()).await;
        assert_eq!(
            after_shutdown.err().as_deref(),
            Some("diag.runtime.not_initialized")
        );
        daemon.stop_cleanly().await?;
        check
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn ipc_ffi_binary_projection_passthrough_roundtrip() -> TestResult {
        use std::collections::BTreeMap;

        use bistre_protocol::{
            RenderProjectionRequest, SettingId, SettingMutation, SettingValue,
            decode_render_projection, decode_setting_mutation_result, decode_settings_projection,
        };

        let _lock = CONTRACT_LOCK.lock().await;
        let dir = tempfile::tempdir()?;
        let daemon = spawn_test_daemon(dir.path()).await?;
        let health_raw = init_runtime(dir_string(&dir)?, None).await?;
        let snap = run_schema_and_thread_roundtrip(
            &health_raw,
            "Binary Projection Thread",
            "stored for binary passthrough",
        )
        .await;

        let bin_check: TestResult = async {
            let s = snap?;
            let render_req = RenderProjectionRequest {
                thread_id: s.thread_id.clone(),
                selected_children: BTreeMap::new(),
                show_thinking_cards: true,
                show_tool_cards: true,
                is_streaming: false,
                streaming_text: None,
                streaming_thinking: None,
                before_node_id: None,
                from_node_id: None,
                limit: None,
            };
            let render_bin = rpc_call_bin(
                "get_thread_render_projection".to_owned(),
                serde_json::to_string(&[render_req])?,
            )
            .await?;
            let render_proj = decode_render_projection(&render_bin)?;
            assert_eq!(render_proj.thread_id, s.thread_id);
            assert_eq!(render_proj.rows.len(), 1);

            let settings_bin =
                rpc_call_bin("get_settings_projection".to_owned(), "[]".to_owned()).await?;
            let settings_proj = decode_settings_projection(&settings_bin)?;
            assert_ne!(settings_proj.sections.len(), 0);

            let mutation = SettingMutation {
                id: SettingId::ShowUserAvatar,
                value: SettingValue::Bool(false),
            };
            let mutation_bin = rpc_call_bin(
                "apply_setting_mutation".to_owned(),
                serde_json::to_string(&[mutation])?,
            )
            .await?;
            let mutation_res = decode_setting_mutation_result(&mutation_bin)?;
            assert_ne!(mutation_res.projection.sections.len(), 0);

            let health_bin = rpc_call_bin("health".to_owned(), "null".to_owned()).await?;
            let decoded_health = bistre_protocol::decode_health(&health_bin)?;
            assert!(decoded_health.thread_count >= 1);

            let local_stt_bin =
                rpc_call_bin("local_stt_status".to_owned(), "[]".to_owned()).await?;
            assert_ne!(local_stt_bin.len(), 0);

            let bad = rpc_call_bin("unknown_method".to_owned(), "null".to_owned()).await;
            assert!(bad.err().is_some_and(|e| e.contains("rpc_bin_method")));

            let node_id = s.appended.id.as_str();
            assert_history_rpc_bin_roundtrip(&s.thread_id, node_id).await?;
            assert_snapshot_rpc_bin_roundtrip(&s.thread_id, node_id).await?;
            Ok(())
        }
        .await;

        shutdown_runtime().await?;
        daemon.stop_cleanly().await?;
        bin_check
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn ipc_ffi_reclaim_idle_memory_succeeds_over_daemon_ipc() -> TestResult {
        let _lock = CONTRACT_LOCK.lock().await;
        let dir = tempfile::tempdir()?;
        let daemon = spawn_test_daemon(dir.path()).await?;
        init_runtime(dir_string(&dir)?, None).await?;

        let check: TestResult = async {
            rpc_call(
                "set_kv_meta".to_owned(),
                json!(["idle_reclaim_probe", "before"]).to_string(),
            )
            .await?;
            reclaim_idle_memory().await?;
            reclaim_idle_memory().await?;
            let after = rpc_call(
                "get_kv_meta".to_owned(),
                json!(["idle_reclaim_probe"]).to_string(),
            )
            .await?;
            assert_eq!(parse_json(&after)?, json!("before"));
            Ok(())
        }
        .await;

        shutdown_runtime().await?;
        daemon.stop_cleanly().await?;
        check
    }
}

#[cfg(feature = "in-process-engine")]
mod in_process_contract {
    use super::*;

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn in_process_ffi_schema_init_thread_create_read() -> TestResult {
        let _lock = CONTRACT_LOCK.lock().await;
        let dir = tempfile::tempdir()?;
        let health_raw = init_runtime(dir_string(&dir)?, Some(vec![7_u8; 32])).await?;
        let snap = run_schema_and_thread_roundtrip(
            &health_raw,
            "In-Process Contract Thread",
            "stored via direct FFI",
        )
        .await;
        let queries_ok = match &snap {
            Ok(s) => assert_lightweight_queries_contract(&s.thread_id, &s.appended.id).await,
            Err(_) => Ok(()),
        };
        shutdown_runtime().await?;
        queries_ok?;
        let snap = snap?;
        assert_eq!(
            snap.health.get("status_key").and_then(Value::as_str),
            Some("diag.ok")
        );
        assert_eq!(
            snap.health.get("wal_mode_active").and_then(Value::as_bool),
            Some(true)
        );
        assert!(
            snap.health
                .get("schema_version")
                .and_then(Value::as_u64)
                .is_some_and(|v| v >= 1)
        );
        assert_ne!(snap.thread_id, "");
        assert!(snap.thread_listed);
        assert!(!snap.appended.truncated);
        assert_eq!(snap.nodes.len(), 1);
        assert_eq!(
            snap.nodes.first().map(|n| n.content.as_str()),
            Some("stored via direct FFI")
        );
        Ok(())
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn in_process_ffi_settings_roundtrip_persists_across_reopen() -> TestResult {
        let _lock = CONTRACT_LOCK.lock().await;
        let dir = tempfile::tempdir()?;
        let data_dir = dir_string(&dir)?;
        let key = vec![9_u8; 32];

        init_runtime(data_dir.clone(), Some(key.clone())).await?;
        let saved = update_and_save_settings("night", "ar", 20, 900).await?;
        shutdown_runtime().await?;

        init_runtime(data_dir, Some(key)).await?;
        let reloaded = load_settings_bin().await;
        shutdown_runtime().await?;
        let reloaded = reloaded?;
        assert_eq!(saved.locale, "ar");
        assert_eq!(reloaded.theme, "night");
        assert_eq!(reloaded.locale, "ar");
        assert_eq!(reloaded.font_size_px, 20);
        assert_eq!(reloaded.reading_width_px, 900);
        assert!(reloaded.mask_window_title_and_notifications);
        Ok(())
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn in_process_ffi_propagates_typed_storage_validation_errors() -> TestResult {
        let _lock = CONTRACT_LOCK.lock().await;
        let dir = tempfile::tempdir()?;
        init_runtime(dir_string(&dir)?, Some(vec![5_u8; 32])).await?;
        let check = assert_typed_error_propagation().await;
        shutdown_runtime().await?;
        let after_shutdown = rpc_call("list_threads".to_owned(), "[null]".to_owned()).await;
        assert_eq!(
            after_shutdown.err().as_deref(),
            Some("diag.runtime.not_initialized")
        );
        check
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn in_process_ffi_settings_projection_contract() -> TestResult {
        let _lock = CONTRACT_LOCK.lock().await;
        let dir = tempfile::tempdir()?;
        init_runtime(dir_string(&dir)?, Some(vec![3_u8; 32])).await?;
        let proj = bistre_protocol::decode_settings_projection(
            &rpc_call_bin("get_settings_projection".to_owned(), "null".to_owned()).await?,
        )?;
        let mutated = bistre_protocol::decode_setting_mutation_result(
            &rpc_call_bin(
                "apply_setting_mutation".to_owned(),
                json!([{"id": "font_size_px", "value": {"kind": "int", "value": 21}}]).to_string(),
            )
            .await?,
        )?;
        let rejected = rpc_call_bin(
            "apply_setting_mutation".to_owned(),
            json!([{"id": "font_size_px", "value": {"kind": "int", "value": 999}}]).to_string(),
        )
        .await;
        shutdown_runtime().await?;
        assert!(proj.schema_version >= 1);
        assert_ne!(proj.sections.len(), 0);
        assert_eq!(mutated.settings.font_size_px, 21);
        assert!(rejected.is_err());
        Ok(())
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn in_process_ffi_render_projection_contract() -> TestResult {
        let _lock = CONTRACT_LOCK.lock().await;
        let dir = tempfile::tempdir()?;
        init_runtime(dir_string(&dir)?, Some(vec![7_u8; 32])).await?;
        let created = bistre_protocol::decode_thread_summary(
            &rpc_call_bin(
                "create_thread".to_owned(),
                json!([null, "FFI Render", "act", null, null]).to_string(),
            )
            .await?,
        )?;
        let tid = created.id;
        let empty = bistre_protocol::decode_render_projection(
            &rpc_call_bin(
                "get_thread_render_projection".to_owned(),
                json!([{"thread_id": tid}]).to_string(),
            )
            .await?,
        )?;
        let u1 = bistre_protocol::decode_projected_node(
            &rpc_call_bin(
                "append_node".to_owned(),
                json!([tid, null, "user", "Hello FFI", null]).to_string(),
            )
            .await?,
        )?;
        rpc_call_bin(
            "append_node".to_owned(),
            json!([tid, u1.id, "assistant", "Hi from Rust", null]).to_string(),
        )
        .await?;
        let proj = bistre_protocol::decode_render_projection(
            &rpc_call_bin(
                "get_thread_render_projection".to_owned(),
                json!([{"thread_id": tid, "is_streaming": true}]).to_string(),
            )
            .await?,
        )?;
        shutdown_runtime().await?;
        assert_eq!(empty.rows.len(), 0);
        assert_eq!(proj.schema_version, 1);
        assert_eq!(proj.rows.len(), 3);
        assert_eq!(
            proj.rows.get(2).map(|r| r.kind),
            Some(bistre_protocol::RenderRowKind::StreamingTurn)
        );
        Ok(())
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn unfold_branch_rpc_rejects_invalid_node_id() -> TestResult {
        let _lock = CONTRACT_LOCK.lock().await;
        let dir = tempfile::tempdir()?;
        init_runtime(dir_string(&dir)?, Some(vec![7_u8; 32])).await?;
        let created = bistre_protocol::decode_thread_summary(
            &rpc_call_bin(
                "create_thread".to_owned(),
                json!([null, "FFI Unfold", "act", null, null]).to_string(),
            )
            .await?,
        )?;
        let tid = created.id;
        let err = rpc_call_bin(
            "unfold_branch".to_owned(),
            json!([{"thread_id": tid, "folded_branch_head": "invalid"}]).to_string(),
        )
        .await
        .err()
        .ok_or("expected invalid node id error")?;
        shutdown_runtime().await?;
        assert!(err.contains("invalid_folded_branch_head") || err.contains("invalid_input"));
        Ok(())
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn in_process_ffi_binary_history_roundtrip() -> TestResult {
        let _lock = CONTRACT_LOCK.lock().await;
        let dir = tempfile::tempdir()?;
        let health_raw = init_runtime(dir_string(&dir)?, Some(vec![7_u8; 32])).await?;
        let snap = run_schema_and_thread_roundtrip(
            &health_raw,
            "In-Process Binary History",
            "stored for binary history",
        )
        .await;
        let check: TestResult = async {
            let s = snap?;
            let node_id = s.appended.id.as_str();
            assert_history_rpc_bin_roundtrip(&s.thread_id, node_id).await?;
            assert_snapshot_rpc_bin_roundtrip(&s.thread_id, node_id).await?;
            let health_bin = rpc_call_bin("health".to_owned(), "null".to_owned()).await?;
            let decoded_health = bistre_protocol::decode_health(&health_bin)?;
            assert!(decoded_health.thread_count >= 1);
            let local_stt_bin =
                rpc_call_bin("local_stt_status".to_owned(), "[]".to_owned()).await?;
            assert_ne!(local_stt_bin.len(), 0);
            let breakdown_bin =
                rpc_call_bin("wallet_spend_breakdown".to_owned(), "[0]".to_owned()).await?;
            // 4 zero 8-byte totals + 4 zero 4-byte list lengths = 48 bytes
            assert_eq!(breakdown_bin.len(), 48);
            let draft_bin = rpc_call_bin(
                "save_draft".to_owned(),
                json!([s.thread_id, "binary draft"]).to_string(),
            )
            .await?;
            assert_ne!(draft_bin.len(), 0);
            let todo_bin = rpc_call_bin(
                "create_todo".to_owned(),
                json!([{
                    "thread_id": s.thread_id,
                    "title": "FFI binary todo",
                    "details": "",
                    "status": "pending",
                    "priority": 0
                }])
                .to_string(),
            )
            .await?;
            assert_ne!(todo_bin.len(), 0);
            let steps_bin = rpc_call_bin(
                "list_run_steps".to_owned(),
                json!(["missing-run"]).to_string(),
            )
            .await?;
            assert_eq!(steps_bin, vec![0, 0, 0, 0]);
            let csv_json =
                rpc_call("export_wallet_ledger".to_owned(), r#"[0,"csv"]"#.to_owned()).await?;
            let csv: String = serde_json::from_str(&csv_json)?;
            assert!(csv.starts_with("id,created_at_ms,day_utc,"));
            let bad = rpc_call_bin("unknown_method".to_owned(), "null".to_owned()).await;
            assert!(bad.err().is_some_and(|e| e.contains("rpc_bin_method")));
            Ok(())
        }
        .await;
        shutdown_runtime().await?;
        check
    }
}

async fn assert_history_rpc_bin_roundtrip(thread_id: &str, node_id: &str) -> TestResult {
    use bistre_protocol::{decode_projected_nodes, decode_thread_summaries, decode_tree_outline};

    let threads_bin = rpc_call_bin("list_threads".to_owned(), "[null]".to_owned()).await?;
    let threads = decode_thread_summaries(&threads_bin)?;
    assert!(threads.iter().any(|t| t.id == thread_id));

    let outline_bin = rpc_call_bin(
        "list_tree_outline".to_owned(),
        json!([thread_id]).to_string(),
    )
    .await?;
    let outline = decode_tree_outline(&outline_bin)?;
    assert_eq!(outline.len(), 1);
    assert_eq!(outline.first().map(|n| n.id.as_str()), Some(node_id));

    let nodes_bin = rpc_call_bin("list_nodes".to_owned(), json!([thread_id]).to_string()).await?;
    let nodes = decode_projected_nodes(&nodes_bin)?;
    assert_eq!(nodes.len(), 1);
    assert_eq!(nodes.first().map(|n| n.id.as_str()), Some(node_id));

    let win_bin = rpc_call_bin(
        "list_nodes_window".to_owned(),
        json!([thread_id, Value::Null, 20]).to_string(),
    )
    .await?;
    assert_eq!(decode_projected_nodes(&win_bin)?.len(), 1);

    let around_bin = rpc_call_bin(
        "list_nodes_window_around".to_owned(),
        json!([thread_id, node_id, 5, 5]).to_string(),
    )
    .await?;
    assert_eq!(decode_projected_nodes(&around_bin)?.len(), 1);

    let pinned_bin = rpc_call_bin(
        "list_pinned_nodes".to_owned(),
        json!([thread_id]).to_string(),
    )
    .await?;
    assert_eq!(decode_projected_nodes(&pinned_bin)?, Vec::new());

    let runs_bin = rpc_call_bin(
        "list_agent_runs".to_owned(),
        json!([thread_id, false, 20]).to_string(),
    )
    .await?;
    assert_eq!(
        bistre_protocol::decode_projected_agent_runs(&runs_bin)?,
        Vec::new()
    );
    Ok(())
}

async fn assert_snapshot_rpc_bin_roundtrip(thread_id: &str, node_id: &str) -> TestResult {
    use bistre_protocol::{decode_boot_snapshot_ui, decode_thread_snapshot_ui};

    let boot_bin = rpc_call_bin("boot_snapshot".to_owned(), json!([50]).to_string()).await?;
    let boot = decode_boot_snapshot_ui(&boot_bin)?;
    assert_eq!(boot.active_thread_id.as_deref(), Some(thread_id));
    assert_eq!(boot.active_nodes.len(), 0);
    assert_eq!(
        boot.active_render_projection
            .as_ref()
            .and_then(|p| p.rows.first())
            .and_then(|r| r.node_id.as_deref()),
        Some(node_id)
    );
    assert_ne!(boot.providers.len(), 0);

    let snap_bin = rpc_call_bin(
        "load_thread_snapshot".to_owned(),
        json!([{"thread_id": thread_id, "limit": 50, "include_tree_outline": true}]).to_string(),
    )
    .await?;
    let snap = decode_thread_snapshot_ui(&snap_bin)?;
    assert_eq!(snap.thread_id, thread_id);
    assert_eq!(snap.render_projection.thread_id, thread_id);
    assert_eq!(
        snap.render_projection
            .rows
            .first()
            .and_then(|r| r.node_id.as_deref()),
        Some(node_id)
    );
    assert_eq!(snap.tree_outline.as_ref().map(Vec::len), Some(1));
    Ok(())
}
