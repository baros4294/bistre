//! Dual-mode Rust FFI contract tests exercising live SQLite + engine responses across:
//! 1. Desktop IPC transport against a spawned `bistre-daemon` (default desktop path, zero `bistre-core` link).
//! 2. Direct in-process transport gated behind `#[cfg(feature = "in-process-engine")]`
//!    (tested via `--features in-process-engine` and on Android).

use bistre_protocol::{BistreError, DiagnosticKey, StreamChunk};
use serde_json::{Value, json};

use super::{
    EventFrame, buffer_deltas_with, flush_pending_with, get_checkpoint_blob, init_runtime,
    project_node_json, project_ui_response, rpc_call, shutdown_runtime,
};
use crate::state::{TEST_ENGINE_SERIAL_LOCK as CONTRACT_LOCK, ffi_err};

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
            Duration::from_secs(10),
            || probe_daemon_alive(&endpoint),
            true,
        )
        .await
        {
            return Ok(SpawnedDaemon { endpoint });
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
                .is_some_and(|v| v >= 16)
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
                .is_some_and(|v| v >= 16)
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
}

#[test]
fn ffi_err_preserves_key_and_detail() {
    assert_eq!(
        ffi_err(BistreError::new(DiagnosticKey::StorageNotFound)),
        "diag.storage.not_found"
    );
    assert_eq!(
        ffi_err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "bg_task_limit_reached"
        )),
        "diag.validation.invalid_input:bg_task_limit_reached"
    );
}

#[test]
fn project_ui_response_projects_nodes_and_boot_snapshot_without_leaking_hidden_keys() {
    let node_payload = json!({
        "id": "n-1",
        "provider_meta_json": json!({
            "model_id": "test-chat-model",
            "interrupted": true,
            "truncated": false,
            "reasoning_blocks": [{"kind": "plain_reasoning", "text": "secret"}],
            "attachments": [{
                "id": "a1",
                "name": "doc.md",
                "mime_type": "text/markdown",
                "blob_rel_path": "attachments/doc.md",
                "size_bytes": 128,
                "blake3_hex": "deadbeef"
            }]
        }).to_string()
    });
    let mut single = node_payload.clone();
    project_node_json(&mut single);
    assert_eq!(
        single.get("interrupted").and_then(Value::as_bool),
        Some(true)
    );
    assert_eq!(
        single.get("truncated").and_then(Value::as_bool),
        Some(false)
    );
    assert_eq!(
        single
            .get("attachments")
            .and_then(Value::as_array)
            .map(Vec::len),
        Some(1)
    );
    let slim = single
        .get("provider_meta_json")
        .and_then(Value::as_str)
        .unwrap_or_default();
    assert!(slim.contains("test-chat-model") && !slim.contains("reasoning_blocks"));

    let mut boot = json!({
        "providers": [{"id": "openai", "dialect": "open_ai", "base_url": "https://api.openai.com/v1"}],
        "active_nodes": [node_payload],
    });
    project_ui_response("boot_snapshot", &mut boot);
    assert_eq!(
        boot.pointer("/providers/0/requires_api_key")
            .and_then(Value::as_bool),
        Some(true)
    );
    assert_eq!(
        boot.pointer("/active_nodes/0/interrupted")
            .and_then(Value::as_bool),
        Some(true)
    );
    let boot_slim = boot
        .pointer("/active_nodes/0/provider_meta_json")
        .and_then(Value::as_str)
        .unwrap_or_default();
    assert!(!boot_slim.contains("reasoning_blocks"));
}

#[test]
fn delta_batch_delivers_all_chunks_for_same_node_and_mixed_nodes() {
    let mut pending = None;
    let mut out: Vec<EventFrame> = Vec::new();
    let same_chunks = vec![
        StreamChunk {
            node_id: "n1".to_owned(),
            text_delta: "alpha ".to_owned(),
        },
        StreamChunk {
            node_id: "n1".to_owned(),
            text_delta: "beta ".to_owned(),
        },
        StreamChunk {
            node_id: "n1".to_owned(),
            text_delta: "gamma".to_owned(),
        },
    ];
    assert!(buffer_deltas_with(
        &mut pending,
        "t1",
        same_chunks,
        &mut |f| {
            out.push(f);
            true
        }
    ));
    assert!(flush_pending_with(&mut pending, &mut |f| {
        out.push(f);
        true
    }));
    assert_eq!(out.len(), 1);
    assert_eq!(
        out.first().map(|f| (f.node_id.as_str(), f.text.as_str())),
        Some(("n1", "alpha beta gamma"))
    );

    out.clear();
    let mixed_chunks = vec![
        StreamChunk {
            node_id: "n1".to_owned(),
            text_delta: "one".to_owned(),
        },
        StreamChunk {
            node_id: "n2".to_owned(),
            text_delta: "two".to_owned(),
        },
        StreamChunk {
            node_id: "n3".to_owned(),
            text_delta: "three".to_owned(),
        },
    ];
    assert!(buffer_deltas_with(
        &mut pending,
        "t1",
        mixed_chunks,
        &mut |f| {
            out.push(f);
            true
        }
    ));
    assert!(flush_pending_with(&mut pending, &mut |f| {
        out.push(f);
        true
    }));
    let delivered: Vec<(&str, &str)> = out
        .iter()
        .map(|f| (f.node_id.as_str(), f.text.as_str()))
        .collect();
    assert_eq!(
        delivered,
        vec![("n1", "one"), ("n2", "two"), ("n3", "three")]
    );
}

#[test]
fn pre_attached_event_receiver_buffers_early_events_and_signals_lag_on_overflow() {
    let (tx, mut rx) = tokio::sync::broadcast::channel::<bistre_protocol::EngineEvent>(4);
    for idx in 0..3_u32 {
        assert!(
            tx.send(bistre_protocol::EngineEvent::DraftSaved {
                thread_id: format!("t-{idx}"),
                updated_at_ms: i64::from(idx),
            })
            .is_ok()
        );
    }
    let mut ids = Vec::new();
    while let Ok(bistre_protocol::EngineEvent::DraftSaved { thread_id, .. }) = rx.try_recv() {
        ids.push(thread_id);
    }
    assert_eq!(ids, vec!["t-0", "t-1", "t-2"]);

    for idx in 0..10_u32 {
        assert!(
            tx.send(bistre_protocol::EngineEvent::DraftSaved {
                thread_id: format!("overflow-{idx}"),
                updated_at_ms: i64::from(idx),
            })
            .is_ok()
        );
    }
    assert!(matches!(
        rx.try_recv(),
        Err(tokio::sync::broadcast::error::TryRecvError::Lagged(_))
    ));
}
