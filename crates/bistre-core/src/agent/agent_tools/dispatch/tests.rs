//! Non-mocked child-process cancellation teardown and secret-path regression tests.

use std::collections::HashMap;
use std::sync::Arc;
use std::time::{Duration, Instant};

use bistre_protocol::TrustPreset;
use serde_json::json;
use tempfile::tempdir;

use super::dispatch_single_tool;
use crate::agent_tools::{ActiveToolCatalog, ToolPermission};
use crate::mcp::mcp_cancel::CancellationToken;

#[tokio::test]
async fn dispatch_single_tool_shell_honors_cancellation_tears_down_child()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let ws = dir.path().join("ws");
    std::fs::create_dir_all(&ws)?;

    let client = bistre_platform::http_clients::provider_client()?;
    let engine = crate::InProcessEngine::open_for_test(dir.path(), client)?;
    let services = engine.stream_services(&Arc::new(tokio::sync::Notify::new()))?;

    let mut catalog = ActiveToolCatalog {
        canonical_schemas: vec![crate::agent_tools::WireFunctionDef {
            name: "shell".into(),
            description: "Run shell command".into(),
            parameters: crate::agent_tools::WireSchema::from_value(
                &json!({"type": "object", "properties": {"command": {"type": "string"}}}),
            ),
        }],
        trust_preset: TrustPreset::UnchainedSandbox,
        workspace_root: Some(ws.clone()),
        workspace_roots: vec![ws],
        permissions: HashMap::from([("shell".to_owned(), ToolPermission::Allow)]),
        ..ActiveToolCatalog::default()
    };
    catalog.capability_token = Some(services.broker.mint_turn_capability(
        &engine.storage,
        &catalog,
        "t-cancel",
        "r-cancel",
        "turn:cancel".to_owned(),
        services.now_unix_ms(),
    )?);

    let cmd = if cfg!(windows) {
        "echo READY & ping -n 60 127.0.0.1 >nul"
    } else {
        "echo READY; exec sleep 60"
    };
    let args = json!({ "command": cmd, "timeout_secs": 60 });
    let (progress_tx, mut progress_rx) = tokio::sync::mpsc::channel(16);
    let cancel = CancellationToken::new();
    let cancel_trigger = cancel.clone();

    let started = Instant::now();
    let (res, ()) = tokio::join!(
        dispatch_single_tool(
            &engine.storage,
            &services,
            &catalog,
            "t-cancel",
            "r-cancel",
            None,
            "shell",
            &args,
            Some(progress_tx),
            &cancel,
        ),
        async move {
            let mut seen = Vec::new();
            while let Some(chunk) = progress_rx.recv().await {
                seen.extend_from_slice(&chunk);
                if String::from_utf8_lossy(&seen).contains("READY") {
                    cancel_trigger.cancel();
                    break;
                }
            }
        }
    );

    assert!(
        started.elapsed() < Duration::from_secs(10),
        "cancellation must abort promptly instead of waiting for 60s timeout"
    );
    let err = res.err();
    assert_eq!(
        err.as_ref().and_then(|e| e.detail_code.as_deref()),
        Some("cancelled")
    );
    Ok(())
}

#[tokio::test]
async fn background_shell_rejects_secret_path_commands_fail_closed()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let ws = dir.path().join("ws");
    std::fs::create_dir_all(&ws)?;

    let client = bistre_platform::http_clients::provider_client()?;
    let engine = crate::InProcessEngine::open_for_test(dir.path(), client)?;
    let services = engine.stream_services(&Arc::new(tokio::sync::Notify::new()))?;
    let stop = Arc::new(crate::AtomicStopSignal::new());

    let res = services
        .bg_tasks
        .run_or_background_shell(
            &ws,
            "t-sec",
            "r-sec",
            "cat .env",
            None,
            crate::bg_tasks::ShellLaunchMode::from_flags(None, None, Some(1000)),
            &stop,
        )
        .await;
    assert_eq!(
        res.err().and_then(|e| e.detail_code),
        Some("tier3_shell_blocked".to_owned())
    );
    Ok(())
}
