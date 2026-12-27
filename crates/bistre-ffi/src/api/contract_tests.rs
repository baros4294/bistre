//! Dual-mode Rust FFI contract tests exercising live SQLite + engine responses across:
//! 1. Desktop IPC transport against a spawned `bistre-daemon` (default desktop path, zero `bistre-core` link).
//! 2. Direct in-process transport gated behind `#[cfg(feature = "in-process-engine")]`
//!    (tested via `--features in-process-engine` and on Android).

use serde_json::{Value, json};

use super::{get_checkpoint_blob, init_runtime, rpc_call, shutdown_runtime};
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
    appended: Value,
    thread_listed: bool,
    nodes: Vec<Value>,
}

async fn run_schema_and_thread_roundtrip(
    health_raw: &str,
    title: &str,
    content: &str,
) -> Result<RoundtripSnapshot, Box<dyn std::error::Error>> {
    let health = parse_json(health_raw)?;
    let created = parse_json(
        &rpc_call(
            "create_thread".to_owned(),
            json!([null, title, "act", null, null]).to_string(),
        )
        .await?,
    )?;
    let thread_id = created
        .get("id")
        .and_then(Value::as_str)
        .ok_or("missing created thread id")?
        .to_owned();
    let appended = parse_json(
        &rpc_call(
            "append_node".to_owned(),
            json!([thread_id, null, "user", content, null]).to_string(),
        )
        .await?,
    )?;
    let threads = parse_json(&rpc_call("list_threads".to_owned(), "[null]".to_owned()).await?)?;
    let thread_listed = threads
        .as_array()
        .ok_or("list_threads did not return an array")?
        .iter()
        .any(|t| {
            t.get("id").and_then(Value::as_str) == Some(thread_id.as_str())
                && t.get("title").and_then(Value::as_str) == Some(title)
        });
    let nodes =
        parse_json(&rpc_call("list_nodes".to_owned(), json!([thread_id]).to_string()).await?)?
            .as_array()
            .ok_or("list_nodes did not return an array")?
            .clone();
    Ok(RoundtripSnapshot {
        health,
        thread_id,
        appended,
        thread_listed,
        nodes,
    })
}

async fn assert_lightweight_queries_contract(thread_id: &str, node_id: &str) -> TestResult {
    let summary = parse_json(
        &rpc_call(
            "list_thread_summary".to_owned(),
            json!([thread_id]).to_string(),
        )
        .await?,
    )?;
    assert_eq!(summary.get("total_nodes").and_then(Value::as_u64), Some(1));
    assert_eq!(summary.get("user_turns").and_then(Value::as_u64), Some(1));

    rpc_call(
        "set_kv_meta".to_owned(),
        json!([
            format!("thread_pinned_nodes:{thread_id}"),
            json!([node_id]).to_string()
        ])
        .to_string(),
    )
    .await?;
    let pinned = parse_json(
        &rpc_call(
            "list_pinned_nodes".to_owned(),
            json!([thread_id]).to_string(),
        )
        .await?,
    )?;
    assert_eq!(pinned.as_array().map(Vec::len), Some(1));
    assert_eq!(
        pinned
            .as_array()
            .and_then(|a| a.first())
            .and_then(|n| n.get("id"))
            .and_then(Value::as_str),
        Some(node_id)
    );

    let outline = parse_json(
        &rpc_call(
            "list_tree_outline".to_owned(),
            json!([thread_id]).to_string(),
        )
        .await?,
    )?;
    assert_eq!(outline.as_array().map(Vec::len), Some(1));

    let around = parse_json(
        &rpc_call(
            "list_nodes_window_around".to_owned(),
            json!([thread_id, node_id, 10, 10]).to_string(),
        )
        .await?,
    )?;
    assert_eq!(around.as_array().map(Vec::len), Some(1));

    let unread =
        parse_json(&rpc_call("list_unread_done_summary".to_owned(), "null".to_owned()).await?)?;
    assert!(unread.is_array());

    let checkpoints = parse_json(
        &rpc_call(
            "list_checkpoints".to_owned(),
            json!([thread_id, 10]).to_string(),
        )
        .await?,
    )?;
    assert!(checkpoints.is_array());
    assert_eq!(get_checkpoint_blob("missing-cp".to_owned()).await?, None);

    assert_boot_snapshot_contract(thread_id).await
}

async fn assert_boot_snapshot_contract(thread_id: &str) -> TestResult {
    let boot = parse_json(&rpc_call("boot_snapshot".to_owned(), json!([50]).to_string()).await?)?;
    assert_eq!(
        boot.get("active_thread_id").and_then(Value::as_str),
        Some(thread_id)
    );
    assert_eq!(
        boot.get("active_nodes")
            .and_then(Value::as_array)
            .map(Vec::len),
        Some(0)
    );
    assert_eq!(
        boot.pointer("/active_render_projection/rows")
            .and_then(Value::as_array)
            .map(Vec::len),
        Some(1)
    );
    assert!(
        boot.get("providers")
            .and_then(Value::as_array)
            .is_some_and(|list| list.iter().all(|p| p.get("requires_api_key").is_some()))
    );
    Ok(())
}

async fn update_and_save_settings(
    theme: &str,
    locale: &str,
    font_size_px: u64,
    reading_width_px: u64,
) -> Result<Value, Box<dyn std::error::Error>> {
    let mut settings = parse_json(&rpc_call("load_settings".to_owned(), "null".to_owned()).await?)?;
    let obj = settings
        .as_object_mut()
        .ok_or("load_settings did not return JSON object")?;
    obj.insert("theme".to_owned(), Value::String(theme.to_owned()));
    obj.insert("locale".to_owned(), Value::String(locale.to_owned()));
    obj.insert("font_size_px".to_owned(), json!(font_size_px));
    obj.insert("reading_width_px".to_owned(), json!(reading_width_px));
    obj.insert(
        "mask_window_title_and_notifications".to_owned(),
        json!(true),
    );
    parse_json(&rpc_call("save_settings".to_owned(), json!([settings]).to_string()).await?)
}

async fn load_settings_json() -> Result<Value, Box<dyn std::error::Error>> {
    parse_json(&rpc_call("load_settings".to_owned(), "null".to_owned()).await?)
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
    async fn ipc_ffi_schema_init_and_thread_create_read() -> TestResult {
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
            Ok(s) => {
                let node_id = s
                    .appended
                    .get("id")
                    .and_then(Value::as_str)
                    .unwrap_or_default();
                assert_lightweight_queries_contract(&s.thread_id, node_id).await
            }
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
        assert_eq!(
            snap.appended.get("interrupted").and_then(Value::as_bool),
            Some(false)
        );
        assert_eq!(snap.nodes.len(), 1);
        assert_eq!(
            snap.nodes
                .first()
                .and_then(|n| n.get("content"))
                .and_then(Value::as_str),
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
        let reloaded = load_settings_json().await;
        shutdown_runtime().await?;
        daemon.stop_cleanly().await?;
        let reloaded = reloaded?;
        assert_eq!(saved.get("theme").and_then(Value::as_str), Some("night"));
        assert_eq!(reloaded.get("theme").and_then(Value::as_str), Some("night"));
        assert_eq!(reloaded.get("locale").and_then(Value::as_str), Some("vi"));
        assert_eq!(
            reloaded.get("font_size_px").and_then(Value::as_u64),
            Some(19)
        );
        assert_eq!(
            reloaded.get("reading_width_px").and_then(Value::as_u64),
            Some(860)
        );
        assert_eq!(
            reloaded
                .get("mask_window_title_and_notifications")
                .and_then(Value::as_bool),
            Some(true)
        );
        Ok(())
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn ipc_ffi_propagates_typed_storage_and_validation_errors() -> TestResult {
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
            let render_bin = crate::api::rpc_call_bin(
                "get_thread_render_projection".to_owned(),
                serde_json::to_string(&[render_req])?,
            )
            .await?;
            let render_proj = decode_render_projection(&render_bin)?;
            assert_eq!(render_proj.thread_id, s.thread_id);
            assert_eq!(render_proj.rows.len(), 1);

            let settings_bin =
                crate::api::rpc_call_bin("get_settings_projection".to_owned(), "[]".to_owned())
                    .await?;
            let settings_proj = decode_settings_projection(&settings_bin)?;
            assert_ne!(settings_proj.sections.len(), 0);

            let mutation = SettingMutation {
                id: SettingId::ShowUserAvatar,
                value: SettingValue::Bool(false),
            };
            let mutation_bin = crate::api::rpc_call_bin(
                "apply_setting_mutation".to_owned(),
                serde_json::to_string(&[mutation])?,
            )
            .await?;
            let mutation_res = decode_setting_mutation_result(&mutation_bin)?;
            assert_ne!(mutation_res.projection.sections.len(), 0);

            let health_bin =
                crate::api::rpc_call_bin("health".to_owned(), "null".to_owned()).await?;
            let decoded_health = bistre_protocol::decode_health(&health_bin)?;
            assert!(decoded_health.thread_count >= 1);

            let bad = crate::api::rpc_call_bin("storage_stats".to_owned(), "null".to_owned()).await;
            assert!(bad.err().is_some_and(|e| e.contains("rpc_bin_method")));

            let node_id = s
                .appended
                .get("id")
                .and_then(Value::as_str)
                .ok_or("missing node id")?;
            assert_history_rpc_bin_roundtrip(&s.thread_id, node_id).await?;
            assert_snapshot_rpc_bin_roundtrip(&s.thread_id, node_id).await?;
            Ok(())
        }
        .await;

        shutdown_runtime().await?;
        daemon.stop_cleanly().await?;
        bin_check
    }
}

#[cfg(feature = "in-process-engine")]
mod in_process_contract {
    use super::*;

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn in_process_ffi_schema_init_and_thread_create_read() -> TestResult {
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
            Ok(s) => {
                let node_id = s
                    .appended
                    .get("id")
                    .and_then(Value::as_str)
                    .unwrap_or_default();
                assert_lightweight_queries_contract(&s.thread_id, node_id).await
            }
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
        assert_eq!(
            snap.appended.get("truncated").and_then(Value::as_bool),
            Some(false)
        );
        assert_eq!(snap.nodes.len(), 1);
        assert_eq!(
            snap.nodes
                .first()
                .and_then(|n| n.get("content"))
                .and_then(Value::as_str),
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
        let reloaded = load_settings_json().await;
        shutdown_runtime().await?;
        let reloaded = reloaded?;
        assert_eq!(saved.get("locale").and_then(Value::as_str), Some("ar"));
        assert_eq!(reloaded.get("theme").and_then(Value::as_str), Some("night"));
        assert_eq!(reloaded.get("locale").and_then(Value::as_str), Some("ar"));
        assert_eq!(
            reloaded.get("font_size_px").and_then(Value::as_u64),
            Some(20)
        );
        assert_eq!(
            reloaded.get("reading_width_px").and_then(Value::as_u64),
            Some(900)
        );
        assert_eq!(
            reloaded
                .get("mask_window_title_and_notifications")
                .and_then(Value::as_bool),
            Some(true)
        );
        Ok(())
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn in_process_ffi_propagates_typed_storage_and_validation_errors() -> TestResult {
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
        let proj =
            parse_json(&rpc_call("get_settings_projection".to_owned(), "null".to_owned()).await?)?;
        let mutated = parse_json(
            &rpc_call(
                "apply_setting_mutation".to_owned(),
                json!([{"id": "font_size_px", "value": {"kind": "int", "value": 21}}]).to_string(),
            )
            .await?,
        )?;
        let rejected = rpc_call(
            "apply_setting_mutation".to_owned(),
            json!([{"id": "font_size_px", "value": {"kind": "int", "value": 999}}]).to_string(),
        )
        .await;
        shutdown_runtime().await?;
        assert!(proj.get("schema_version").and_then(Value::as_u64).is_some());
        assert!(
            proj.get("sections")
                .and_then(Value::as_array)
                .is_some_and(|s| !s.is_empty())
        );
        assert_eq!(
            mutated
                .get("settings")
                .and_then(|s| s.get("font_size_px"))
                .and_then(Value::as_u64),
            Some(21)
        );
        assert!(rejected.is_err());
        Ok(())
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn in_process_ffi_render_projection_contract() -> TestResult {
        let _lock = CONTRACT_LOCK.lock().await;
        let dir = tempfile::tempdir()?;
        init_runtime(dir_string(&dir)?, Some(vec![7_u8; 32])).await?;
        let created = parse_json(
            &rpc_call(
                "create_thread".to_owned(),
                json!([null, "FFI Render", "act", null, null]).to_string(),
            )
            .await?,
        )?;
        let tid = created
            .get("id")
            .and_then(Value::as_str)
            .ok_or("missing thread id")?
            .to_owned();
        let empty = parse_json(
            &rpc_call(
                "get_thread_render_projection".to_owned(),
                json!([{"thread_id": tid}]).to_string(),
            )
            .await?,
        )?;
        let u1 = parse_json(
            &rpc_call(
                "append_node".to_owned(),
                json!([tid, null, "user", "Hello FFI", null]).to_string(),
            )
            .await?,
        )?;
        let u1_id = u1
            .get("id")
            .and_then(Value::as_str)
            .ok_or("missing user node id")?;
        rpc_call(
            "append_node".to_owned(),
            json!([tid, u1_id, "assistant", "Hi from Rust", null]).to_string(),
        )
        .await?;
        let proj = parse_json(
            &rpc_call(
                "get_thread_render_projection".to_owned(),
                json!([{"thread_id": tid, "is_streaming": true}]).to_string(),
            )
            .await?,
        )?;
        shutdown_runtime().await?;
        assert_eq!(
            empty.get("rows").and_then(Value::as_array).map(Vec::len),
            Some(0)
        );
        assert_eq!(proj.get("schema_version").and_then(Value::as_u64), Some(1));
        assert_eq!(
            proj.get("rows").and_then(Value::as_array).map(Vec::len),
            Some(3)
        );
        assert_eq!(
            proj.get("rows")
                .and_then(Value::as_array)
                .and_then(|r| r.get(2))
                .and_then(|r| r.get("kind"))
                .and_then(Value::as_str),
            Some("streaming_turn")
        );
        Ok(())
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn unfold_branch_rpc_rejects_invalid_node_id() -> TestResult {
        let _lock = CONTRACT_LOCK.lock().await;
        let dir = tempfile::tempdir()?;
        init_runtime(dir_string(&dir)?, Some(vec![7_u8; 32])).await?;
        let created = parse_json(
            &rpc_call(
                "create_thread".to_owned(),
                json!([null, "FFI Unfold", "act", null, null]).to_string(),
            )
            .await?,
        )?;
        let tid = created
            .get("id")
            .and_then(Value::as_str)
            .ok_or("missing thread id")?
            .to_owned();
        let err = rpc_call(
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
            let node_id = s
                .appended
                .get("id")
                .and_then(Value::as_str)
                .ok_or("missing node id")?;
            assert_history_rpc_bin_roundtrip(&s.thread_id, node_id).await?;
            assert_snapshot_rpc_bin_roundtrip(&s.thread_id, node_id).await?;
            let health_bin =
                crate::api::rpc_call_bin("health".to_owned(), "null".to_owned()).await?;
            let decoded_health = bistre_protocol::decode_health(&health_bin)?;
            assert!(decoded_health.thread_count >= 1);
            let bad = crate::api::rpc_call_bin("storage_stats".to_owned(), "null".to_owned()).await;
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

    let threads_bin =
        crate::api::rpc_call_bin("list_threads".to_owned(), "[null]".to_owned()).await?;
    let threads = decode_thread_summaries(&threads_bin)?;
    assert!(threads.iter().any(|t| t.id == thread_id));

    let outline_bin = crate::api::rpc_call_bin(
        "list_tree_outline".to_owned(),
        json!([thread_id]).to_string(),
    )
    .await?;
    let outline = decode_tree_outline(&outline_bin)?;
    assert_eq!(outline.len(), 1);
    assert_eq!(outline.first().map(|n| n.id.as_str()), Some(node_id));

    let nodes_bin =
        crate::api::rpc_call_bin("list_nodes".to_owned(), json!([thread_id]).to_string()).await?;
    let nodes = decode_projected_nodes(&nodes_bin)?;
    assert_eq!(nodes.len(), 1);
    assert_eq!(nodes.first().map(|n| n.id.as_str()), Some(node_id));

    let win_bin = crate::api::rpc_call_bin(
        "list_nodes_window".to_owned(),
        json!([thread_id, Value::Null, 20]).to_string(),
    )
    .await?;
    assert_eq!(decode_projected_nodes(&win_bin)?.len(), 1);

    let around_bin = crate::api::rpc_call_bin(
        "list_nodes_window_around".to_owned(),
        json!([thread_id, node_id, 5, 5]).to_string(),
    )
    .await?;
    assert_eq!(decode_projected_nodes(&around_bin)?.len(), 1);

    let pinned_bin = crate::api::rpc_call_bin(
        "list_pinned_nodes".to_owned(),
        json!([thread_id]).to_string(),
    )
    .await?;
    assert_eq!(decode_projected_nodes(&pinned_bin)?, Vec::new());
    Ok(())
}

async fn assert_snapshot_rpc_bin_roundtrip(thread_id: &str, node_id: &str) -> TestResult {
    use bistre_protocol::{
        decode_boot_snapshot_ui, decode_shell_state_snapshot, decode_thread_snapshot_ui,
    };

    let reducer = crate::api::shell_reducer_create();
    let boot_bin =
        crate::api::rpc_call_bin("boot_snapshot".to_owned(), json!([50]).to_string()).await?;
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
    let shell_after_boot =
        decode_shell_state_snapshot(&crate::api::shell_reducer_snapshot_bin(reducer))?;
    assert_eq!(
        shell_after_boot.active_thread_id.as_deref(),
        Some(thread_id)
    );
    assert_ne!(shell_after_boot.sidebar.ordered_thread_ids.len(), 0);

    let snap_bin = crate::api::rpc_call_bin(
        "load_thread_snapshot".to_owned(),
        json!([{"thread_id": thread_id, "limit": 50, "include_tree_outline": true}]).to_string(),
    )
    .await?;
    let snap = decode_thread_snapshot_ui(&snap_bin)?;
    assert_eq!(snap.thread_id, thread_id);
    assert_eq!(snap.nodes.len(), 0);
    assert_eq!(snap.render_projection.thread_id, thread_id);
    assert_eq!(
        snap.render_projection
            .rows
            .first()
            .and_then(|r| r.node_id.as_deref()),
        Some(node_id)
    );
    assert_eq!(snap.tree_outline.as_ref().map(Vec::len), Some(1));
    let shell_after_thread =
        decode_shell_state_snapshot(&crate::api::shell_reducer_snapshot_bin(reducer))?;
    assert_eq!(
        shell_after_thread.active_thread_id.as_deref(),
        Some(thread_id)
    );
    crate::api::shell_reducer_destroy(reducer);
    Ok(())
}
