//! Pure unit tests for FFI error formatting, UI metadata projection, `DeltaBatch` coalescing,
//! and pre-attached startup event buffering.

use bistre_protocol::{
    BinaryRpcPayload, BistreError, DiagnosticKey, NodeRecord, NodeRole, StreamChunk,
    encode_projected_nodes,
};
use serde_json::{Value, json};

use crate::api::{
    EventFrame, buffer_deltas_with, buffer_thinking_with, flush_pending_with, project_node_json,
    project_ui_response, provider_presets_json,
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
fn projected_nodes_bytes_to_json_matches_value_dom_projection()
-> Result<(), Box<dyn std::error::Error>> {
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
    let mut bytes = Vec::new();
    encode_projected_nodes(&nodes, &mut bytes)?;
    let direct_json = BinaryRpcPayload::ProjectedNodesBytes(bytes).to_json_string()?;
    let direct_val: Value = serde_json::from_str(&direct_json)?;

    let mut dom_val = serde_json::to_value(&nodes)?;
    project_ui_response("list_nodes", &mut dom_val);
    assert_eq!(direct_val, dom_val);
    Ok(())
}

struct TestBinReader<'a> {
    rem: &'a [u8],
}

impl<'a> TestBinReader<'a> {
    const fn new(bytes: &'a [u8]) -> Self {
        Self { rem: bytes }
    }

    fn take(&mut self, n: usize) -> Result<&'a [u8], Box<dyn std::error::Error>> {
        let Some((head, tail)) = self.rem.split_at_checked(n) else {
            return Err("truncated test binary frame".into());
        };
        self.rem = tail;
        Ok(head)
    }

    fn u8(&mut self) -> Result<u8, Box<dyn std::error::Error>> {
        self.take(1)?
            .first()
            .copied()
            .ok_or_else(|| "empty u8 slice".into())
    }

    fn bool(&mut self) -> Result<bool, Box<dyn std::error::Error>> {
        match self.u8()? {
            0 => Ok(false),
            1 => Ok(true),
            other => Err(format!("invalid bool tag {other}").into()),
        }
    }

    fn u32(&mut self) -> Result<u32, Box<dyn std::error::Error>> {
        let raw: [u8; 4] = self.take(4)?.try_into()?;
        Ok(u32::from_le_bytes(raw))
    }

    fn u64(&mut self) -> Result<u64, Box<dyn std::error::Error>> {
        let raw: [u8; 8] = self.take(8)?.try_into()?;
        Ok(u64::from_le_bytes(raw))
    }

    fn i64(&mut self) -> Result<i64, Box<dyn std::error::Error>> {
        let raw: [u8; 8] = self.take(8)?.try_into()?;
        Ok(i64::from_le_bytes(raw))
    }

    fn opt_u64(&mut self) -> Result<Option<u64>, Box<dyn std::error::Error>> {
        match self.u8()? {
            0 => Ok(None),
            1 => Ok(Some(self.u64()?)),
            other => Err(format!("invalid opt_u64 tag {other}").into()),
        }
    }

    fn str(&mut self) -> Result<&'a str, Box<dyn std::error::Error>> {
        let len = usize::try_from(self.u32()?)?;
        Ok(std::str::from_utf8(self.take(len)?)?)
    }

    fn opt_str(&mut self) -> Result<Option<&'a str>, Box<dyn std::error::Error>> {
        match self.u8()? {
            0 => Ok(None),
            1 => Ok(Some(self.str()?)),
            other => Err(format!("invalid opt_str tag {other}").into()),
        }
    }

    fn finish(self) -> Result<(), Box<dyn std::error::Error>> {
        if self.rem.is_empty() {
            Ok(())
        } else {
            Err(format!("{} trailing bytes", self.rem.len()).into())
        }
    }
}

#[test]
fn encode_event_frame_encodes_all_nine_hot_events_as_binary_kind_4()
-> Result<(), Box<dyn std::error::Error>> {
    use bistre_protocol::{EngineEvent, SequencedEngineEvent, ToolRiskTier};

    use crate::api::event_bin::{
        HOT_EVENT_WIRE_VERSION, OP_CONTEXT_STATE_INVALIDATED, OP_DIAGNOSTIC_RAISED, OP_DRAFT_SAVED,
        OP_EVENT_STREAM_RESTORED, OP_NODE_COMMITTED, OP_RUN_FINISHED, OP_RUN_STARTED,
        OP_STEERING_QUEUE_CHANGED, OP_TOOL_EXECUTION_UPDATED,
    };

    // 1. RunStarted
    let f = crate::api::encode_event_frame(SequencedEngineEvent {
        daemon_epoch: Some(7),
        event_seq: Some(11),
        event: EngineEvent::RunStarted {
            thread_id: "t1".to_owned(),
            node_id: "n1".to_owned(),
        },
    })
    .ok_or("expected RunStarted frame")?;
    assert_eq!(f.kind, 4);
    assert_eq!(f.text, "");
    let mut r = TestBinReader::new(&f.payload);
    assert_eq!(r.u8()?, HOT_EVENT_WIRE_VERSION);
    assert_eq!(r.u8()?, OP_RUN_STARTED);
    assert_eq!(r.opt_u64()?, Some(11));
    assert_eq!(r.opt_u64()?, Some(7));
    assert_eq!(r.str()?, "t1");
    assert_eq!(r.str()?, "n1");
    r.finish()?;

    // 2. RunFinished
    let f = crate::api::encode_event_frame(SequencedEngineEvent {
        daemon_epoch: None,
        event_seq: Some(12),
        event: EngineEvent::RunFinished {
            thread_id: "t1".to_owned(),
            node_id: "n2".to_owned(),
            cancelled: true,
            failed: true,
        },
    })
    .ok_or("expected RunFinished frame")?;
    assert_eq!(f.kind, 4);
    let mut r = TestBinReader::new(&f.payload);
    assert_eq!(r.u8()?, HOT_EVENT_WIRE_VERSION);
    assert_eq!(r.u8()?, OP_RUN_FINISHED);
    assert_eq!(r.opt_u64()?, Some(12));
    assert_eq!(r.opt_u64()?, None);
    assert_eq!(r.str()?, "t1");
    assert_eq!(r.str()?, "n2");
    assert_eq!(r.u8()?, 0b11);
    r.finish()?;

    // 3. NodeCommitted with hidden keys stripped and attachments/chips/flags preserved
    let raw_meta = json!({
        "model_id": "test-model",
        "interrupted": true,
        "truncated": true,
        "reasoning_blocks": [{"kind": "plain_reasoning", "text": "hidden"}],
        "attachments": [{
            "id": "a1",
            "name": "notes.md",
            "mime_type": "text/markdown",
            "blob_rel_path": "attachments/notes.md",
            "size_bytes": 512,
            "blake3_hex": "abcdef"
        }],
        "context_attachments": [{
            "kind": "file",
            "target": "src/main.rs",
            "label": "main.rs",
            "content": "fn main() {}",
            "truncated": true,
            "ok": true
        }]
    })
    .to_string();
    let f = crate::api::encode_event_frame(SequencedEngineEvent {
        daemon_epoch: Some(3),
        event_seq: Some(13),
        event: EngineEvent::NodeCommitted {
            node: NodeRecord {
                id: "n3".to_owned(),
                thread_id: "t1".to_owned(),
                parent_id: Some("n2".to_owned()),
                role: NodeRole::Assistant,
                content: "reply body".to_owned(),
                provider_meta_json: Some(raw_meta),
                created_at_ms: 1_700_000_000_123,
            },
        },
    })
    .ok_or("expected NodeCommitted frame")?;
    assert_eq!(f.kind, 4);
    let mut r = TestBinReader::new(&f.payload);
    assert_eq!(r.u8()?, HOT_EVENT_WIRE_VERSION);
    assert_eq!(r.u8()?, OP_NODE_COMMITTED);
    assert_eq!(r.opt_u64()?, Some(13));
    assert_eq!(r.opt_u64()?, Some(3));
    assert_eq!(r.str()?, "n3");
    assert_eq!(r.str()?, "t1");
    assert_eq!(r.opt_str()?, Some("n2"));
    assert_eq!(r.str()?, "assistant");
    assert_eq!(r.str()?, "reply body");
    let slim = r.opt_str()?.ok_or("expected slim_meta_json")?;
    assert!(slim.contains("test-model"));
    assert!(!slim.contains("reasoning_blocks"));
    assert!(!slim.contains("context_attachments"));
    assert_eq!(r.i64()?, 1_700_000_000_123);
    assert_eq!(r.u32()?, 1);
    assert_eq!(r.str()?, "notes.md");
    assert_eq!(r.str()?, "text/markdown");
    assert_eq!(r.u64()?, 512);
    assert_eq!(r.str()?, "attachments/notes.md");
    assert_eq!(r.u32()?, 1);
    assert_eq!(r.str()?, "file");
    assert_eq!(r.str()?, "src/main.rs");
    assert_eq!(r.str()?, "main.rs");
    assert!(r.bool()?);
    assert!(r.bool()?);
    assert!(r.bool()?);
    r.finish()?;

    // 4. ToolExecutionUpdated
    let f = crate::api::encode_event_frame(SequencedEngineEvent {
        daemon_epoch: Some(3),
        event_seq: Some(14),
        event: EngineEvent::ToolExecutionUpdated {
            thread_id: "t1".to_owned(),
            run_id: "r1".to_owned(),
            call_id: "c1".to_owned(),
            tool_name: "edit_file".to_owned(),
            arguments_json: r#"{"path":"a.rs"}"#.to_owned(),
            risk_tier: ToolRiskTier::Tier1ReversibleEdit,
            status: "completed".to_owned(),
            summary: "edited a.rs".to_owned(),
            output_text: "ok".to_owned(),
            diff_text: Some("+line".to_owned()),
            checkpoint_id: Some("cp-1".to_owned()),
            duration_ms: 42,
        },
    })
    .ok_or("expected ToolExecutionUpdated frame")?;
    assert_eq!(f.kind, 4);
    let mut r = TestBinReader::new(&f.payload);
    assert_eq!(r.u8()?, HOT_EVENT_WIRE_VERSION);
    assert_eq!(r.u8()?, OP_TOOL_EXECUTION_UPDATED);
    assert_eq!(r.opt_u64()?, Some(14));
    assert_eq!(r.opt_u64()?, Some(3));
    assert_eq!(r.str()?, "t1");
    assert_eq!(r.str()?, "r1");
    assert_eq!(r.str()?, "c1");
    assert_eq!(r.str()?, "edit_file");
    assert_eq!(r.str()?, r#"{"path":"a.rs"}"#);
    assert_eq!(r.u8()?, 1);
    assert_eq!(r.str()?, "completed");
    assert_eq!(r.str()?, "edited a.rs");
    assert_eq!(r.str()?, "ok");
    assert_eq!(r.opt_str()?, Some("+line"));
    assert_eq!(r.opt_str()?, Some("cp-1"));
    assert_eq!(r.i64()?, 42);
    r.finish()?;

    // 5. DiagnosticRaised
    let f = crate::api::encode_event_frame(SequencedEngineEvent {
        daemon_epoch: Some(3),
        event_seq: Some(15),
        event: EngineEvent::DiagnosticRaised {
            key: DiagnosticKey::WalletCeilingExceeded,
            detail_code: Some("daily_cap".to_owned()),
        },
    })
    .ok_or("expected DiagnosticRaised frame")?;
    assert_eq!(f.kind, 4);
    let mut r = TestBinReader::new(&f.payload);
    assert_eq!(r.u8()?, HOT_EVENT_WIRE_VERSION);
    assert_eq!(r.u8()?, OP_DIAGNOSTIC_RAISED);
    assert_eq!(r.opt_u64()?, Some(15));
    assert_eq!(r.opt_u64()?, Some(3));
    assert_eq!(r.str()?, "diag.wallet.ceiling_exceeded");
    assert_eq!(r.opt_str()?, Some("daily_cap"));
    r.finish()?;

    // 6. DraftSaved
    let f = crate::api::encode_event_frame(SequencedEngineEvent {
        daemon_epoch: Some(3),
        event_seq: Some(16),
        event: EngineEvent::DraftSaved {
            thread_id: "t1".to_owned(),
            updated_at_ms: 9_876_543,
        },
    })
    .ok_or("expected DraftSaved frame")?;
    assert_eq!(f.kind, 4);
    let mut r = TestBinReader::new(&f.payload);
    assert_eq!(r.u8()?, HOT_EVENT_WIRE_VERSION);
    assert_eq!(r.u8()?, OP_DRAFT_SAVED);
    assert_eq!(r.opt_u64()?, Some(16));
    assert_eq!(r.opt_u64()?, Some(3));
    assert_eq!(r.str()?, "t1");
    assert_eq!(r.i64()?, 9_876_543);
    r.finish()?;

    // 7. SteeringQueueChanged
    let f = crate::api::encode_event_frame(SequencedEngineEvent {
        daemon_epoch: Some(3),
        event_seq: Some(17),
        event: EngineEvent::SteeringQueueChanged {
            thread_id: "t1".to_owned(),
            pending_count: 4,
        },
    })
    .ok_or("expected SteeringQueueChanged frame")?;
    assert_eq!(f.kind, 4);
    let mut r = TestBinReader::new(&f.payload);
    assert_eq!(r.u8()?, HOT_EVENT_WIRE_VERSION);
    assert_eq!(r.u8()?, OP_STEERING_QUEUE_CHANGED);
    assert_eq!(r.opt_u64()?, Some(17));
    assert_eq!(r.opt_u64()?, Some(3));
    assert_eq!(r.str()?, "t1");
    assert_eq!(r.u32()?, 4);
    r.finish()?;

    // 8. ContextStateInvalidated
    let f = crate::api::encode_event_frame(SequencedEngineEvent {
        daemon_epoch: None,
        event_seq: None,
        event: EngineEvent::ContextStateInvalidated {
            thread_id: None,
            domain: "memory".to_owned(),
        },
    })
    .ok_or("expected ContextStateInvalidated frame")?;
    assert_eq!(f.kind, 4);
    let mut r = TestBinReader::new(&f.payload);
    assert_eq!(r.u8()?, HOT_EVENT_WIRE_VERSION);
    assert_eq!(r.u8()?, OP_CONTEXT_STATE_INVALIDATED);
    assert_eq!(r.opt_u64()?, None);
    assert_eq!(r.opt_u64()?, None);
    assert_eq!(r.opt_str()?, None);
    assert_eq!(r.str()?, "memory");
    r.finish()?;

    // 9. EventStreamRestored
    let f = crate::api::encode_event_frame(SequencedEngineEvent {
        daemon_epoch: Some(8),
        event_seq: Some(18),
        event: EngineEvent::EventStreamRestored,
    })
    .ok_or("expected EventStreamRestored frame")?;
    assert_eq!(f.kind, 4);
    let mut r = TestBinReader::new(&f.payload);
    assert_eq!(r.u8()?, HOT_EVENT_WIRE_VERSION);
    assert_eq!(r.u8()?, OP_EVENT_STREAM_RESTORED);
    assert_eq!(r.opt_u64()?, Some(18));
    assert_eq!(r.opt_u64()?, Some(8));
    r.finish()?;

    // Cold event remains kind = 2 JSON
    let cold = crate::api::encode_event_frame(SequencedEngineEvent {
        daemon_epoch: Some(8),
        event_seq: Some(19),
        event: EngineEvent::WindowActionRequested {
            action: "focus".to_owned(),
            activation_token: Some("tok".to_owned()),
        },
    })
    .ok_or("expected cold JSON event frame")?;
    assert_eq!(cold.kind, 2);
    assert_eq!(cold.payload, Vec::<u8>::new());
    let parsed: Value = serde_json::from_str(&cold.text)?;
    assert_eq!(
        parsed.get("kind").and_then(Value::as_str),
        Some("window_action_requested")
    );
    assert_eq!(parsed.get("event_seq").and_then(Value::as_u64), Some(19));
    assert_eq!(parsed.get("daemon_epoch").and_then(Value::as_u64), Some(8));
    Ok(())
}
