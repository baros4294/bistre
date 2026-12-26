//! Pure unit tests for FFI error formatting, UI metadata projection, `DeltaBatch` coalescing,
//! and pre-attached startup event buffering.

use bistre_protocol::{BistreError, DiagnosticKey, NodeRecord, NodeRole, StreamChunk};
use serde_json::{Value, json};

use crate::api::{
    EventFrame, buffer_deltas_with, buffer_thinking_with, flush_pending_with, project_node_json,
    project_nodes_to_json, project_ui_response, provider_presets_json,
};
use crate::state::ffi_err;

#[test]
fn provider_presets_json_and_provider_projection_expose_curated_policy()
-> Result<(), Box<dyn std::error::Error>> {
    let presets: Value = serde_json::from_str(&provider_presets_json())?;
    let list = presets.as_array().ok_or("presets must be JSON array")?;
    assert_eq!(list.len(), 12);
    let ollama = list
        .iter()
        .find(|p| p.get("name").and_then(Value::as_str) == Some("Ollama"))
        .ok_or("missing Ollama preset")?;
    assert_eq!(
        ollama.get("default_base_url").and_then(Value::as_str),
        Some("http://127.0.0.1:11434/v1")
    );
    assert_eq!(
        ollama.get("requires_api_key").and_then(Value::as_bool),
        Some(false)
    );
    let lm_studio = list
        .iter()
        .find(|p| p.get("name").and_then(Value::as_str) == Some("LM Studio"))
        .ok_or("missing LM Studio preset")?;
    assert_eq!(
        lm_studio.get("default_base_url").and_then(Value::as_str),
        Some("http://127.0.0.1:1234/v1")
    );

    let mut providers = json!([
        {"id": "ds", "dialect": "custom_openai", "base_url": "https://api.deepseek.com/v1"},
        {"id": "gq", "dialect": "custom_openai", "base_url": "https://api.groq.com/openai/v1"},
        {"id": "ol", "dialect": "custom_openai", "base_url": "http://127.0.0.1:11434/v1"}
    ]);
    project_ui_response("list_providers", &mut providers);
    assert_eq!(
        providers
            .pointer("/0/requires_api_key")
            .and_then(Value::as_bool),
        Some(true)
    );
    assert_eq!(
        providers
            .pointer("/1/requires_api_key")
            .and_then(Value::as_bool),
        Some(true)
    );
    assert_eq!(
        providers
            .pointer("/2/requires_api_key")
            .and_then(Value::as_bool),
        Some(false)
    );
    assert_eq!(
        providers.pointer("/2/is_local").and_then(Value::as_bool),
        Some(true)
    );
    Ok(())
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

    let mut thread_snap = json!({
        "nodes": [single.clone()],
        "pinned_nodes": [{
            "id": "n-2",
            "provider_meta_json": json!({
                "model_id": "test-chat-model",
                "reasoning_blocks": [{"kind": "plain_reasoning", "text": "secret"}]
            }).to_string()
        }]
    });
    assert!(crate::api::needs_ui_projection("load_thread_snapshot"));
    project_ui_response("load_thread_snapshot", &mut thread_snap);
    let pinned_slim = thread_snap
        .pointer("/pinned_nodes/0/provider_meta_json")
        .and_then(Value::as_str)
        .unwrap_or_default();
    assert!(pinned_slim.contains("test-chat-model") && !pinned_slim.contains("reasoning_blocks"));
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

#[test]
fn encode_event_frame_emits_envelope_fields_distinct_from_subagent_mailbox_seq()
-> Result<(), Box<dyn std::error::Error>> {
    let frame = crate::api::encode_event_frame(bistre_protocol::SequencedEngineEvent {
        daemon_epoch: Some(99),
        event_seq: Some(250),
        event: bistre_protocol::EngineEvent::SubagentMailboxUpdated {
            thread_id: "t1".to_owned(),
            sub_run_id: "sub-a".to_owned(),
            seq: 4,
            sender: "parent".to_owned(),
            delivery_mode: "queued".to_owned(),
            consumed: false,
        },
    })
    .ok_or("expected JSON event frame")?;
    assert_eq!(frame.kind, 2);
    let parsed: Value = serde_json::from_str(&frame.text)?;
    assert_eq!(
        parsed.get("kind").and_then(Value::as_str),
        Some("subagent_mailbox_updated")
    );
    assert_eq!(parsed.get("seq").and_then(Value::as_i64), Some(4));
    assert_eq!(parsed.get("event_seq").and_then(Value::as_u64), Some(250));
    assert_eq!(parsed.get("daemon_epoch").and_then(Value::as_u64), Some(99));
    Ok(())
}

#[test]
fn needs_ui_projection_partitions_projected_and_passthrough_methods() {
    for projected in [
        "boot_snapshot",
        "append_node",
        "list_nodes",
        "list_providers",
        "create_provider",
        "list_agent_runs",
        "resolve_indeterminate_run",
    ] {
        assert!(
            crate::api::needs_ui_projection(projected),
            "{projected} must require UI projection"
        );
    }
    for passthrough in [
        "health",
        "list_threads",
        "load_settings",
        "get_draft",
        "get_wallet_summary",
        "list_assistants",
    ] {
        assert!(
            !crate::api::needs_ui_projection(passthrough),
            "{passthrough} must bypass Value DOM projection"
        );
    }
}

#[test]
fn thinking_deltas_coalesce_and_flush_on_kind_switch() {
    let mut pending = None;
    let mut out: Vec<EventFrame> = Vec::new();
    assert!(buffer_thinking_with(
        &mut pending,
        "t1",
        "n1".to_owned(),
        "step 1 ".to_owned(),
        &mut |f| {
            out.push(f);
            true
        }
    ));
    assert!(buffer_thinking_with(
        &mut pending,
        "t1",
        "n1".to_owned(),
        "step 2".to_owned(),
        &mut |f| {
            out.push(f);
            true
        }
    ));
    assert!(buffer_deltas_with(
        &mut pending,
        "t1",
        vec![StreamChunk {
            node_id: "n1".to_owned(),
            text_delta: "answer".to_owned(),
        }],
        &mut |f| {
            out.push(f);
            true
        }
    ));
    assert!(flush_pending_with(&mut pending, &mut |f| {
        out.push(f);
        true
    }));
    let delivered: Vec<(u8, &str, &str)> = out
        .iter()
        .map(|f| (f.kind, f.node_id.as_str(), f.text.as_str()))
        .collect();
    assert_eq!(
        delivered,
        vec![(1, "n1", "step 1 step 2"), (0, "n1", "answer")]
    );
}

#[test]
fn project_nodes_to_json_matches_value_dom_projection() -> Result<(), Box<dyn std::error::Error>> {
    let nodes = vec![NodeRecord {
        id: "n-1".to_owned(),
        thread_id: "t-1".to_owned(),
        parent_id: Some("n-0".to_owned()),
        role: NodeRole::Assistant,
        content: "hello".to_owned(),
        provider_meta_json: Some(
            r#"{"interrupted":true,"truncated":false,"attachments":[{"name":"a.txt","mime_type":"text/plain","size_bytes":12,"blob_rel_path":"blobs/a"}]}"#.to_owned(),
        ),
        created_at_ms: 1_700_000_000_000,
    }];
    let direct_json = project_nodes_to_json(&nodes)?;
    let direct_val: Value = serde_json::from_str(&direct_json)?;

    let mut dom_val = serde_json::to_value(&nodes)?;
    project_ui_response("list_nodes", &mut dom_val);
    assert_eq!(direct_val, dom_val);
    Ok(())
}
