//! Pure unit tests for FFI error formatting, UI metadata projection, `DeltaBatch` coalescing,
//! and pre-attached startup event buffering.

use bistre_protocol::{
    AGENT_RUN_PARTIAL_TEXT_MAX_CHARS, AGENT_RUN_PARTIAL_THINKING_MAX_CHARS, AgentRunRecord,
    BinaryRpcPayload, BistreError, DiagnosticKey, EngineEvent, MoneyMicros, NodeRecord, NodeRole,
    ProviderDialect, ProviderProfile, RunStatus, SequencedEngineEvent, StreamChunk, ThreadMode,
    UnattendedPolicy, decode_projected_agent_run, decode_projected_agent_runs,
    decode_projected_nodes, decode_projected_providers, encode_projected_agent_run,
    encode_projected_agent_runs, encode_projected_nodes, encode_projected_providers,
};
use serde_json::{Value, json};

use crate::api::{
    EventFrame, buffer_deltas_with, buffer_thinking_with, flush_pending_with, provider_presets_json,
};
use crate::state::ffi_err;

fn sample_provider(id: &str, dialect: ProviderDialect, base_url: &str) -> ProviderProfile {
    ProviderProfile {
        id: id.to_owned(),
        name: id.to_owned(),
        dialect,
        base_url: base_url.to_owned(),
        default_model: "test-chat-model".to_owned(),
        key_hint: String::new(),
        has_api_key: false,
        is_enabled: true,
        is_builtin: false,
        use_server_state_cache: false,
        icon_slug: String::new(),
        custom_icon_path: String::new(),
        created_at_ms: 1,
        updated_at_ms: 2,
    }
}

fn sample_agent_run(id: &str, text: String, thinking: String) -> AgentRunRecord {
    AgentRunRecord {
        id: id.to_owned(),
        thread_id: "t-1".to_owned(),
        parent_run_id: Some("parent-1".to_owned()),
        root_node_id: Some("n-1".to_owned()),
        mode: ThreadMode::Act,
        status: RunStatus::Running,
        step_index: 3,
        max_steps: 20,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: Some("/tmp/wt".to_owned()),
        retry_after_ms: Some(1_700_000_005_000),
        last_heartbeat_ms: 1_700_000_001_000,
        partial_text_buffer: text,
        partial_thinking_buffer: thinking,
        cost_micros: MoneyMicros::from_micros(12_345),
        error_key: None,
        created_at_ms: 1_700_000_000_000,
        updated_at_ms: 1_700_000_002_000,
        spawn_depth: 1,
        sub_run_id: Some("sub-1".to_owned()),
        worktree_owner: Some("worker".to_owned()),
        held_by: None,
        stop_reason: None,
        base_commit_sha: Some("abc123".to_owned()),
        conflict_diff: None,
        profile_name: Some("default".to_owned()),
    }
}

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

    let providers = vec![
        sample_provider(
            "ds",
            ProviderDialect::CustomOpenAi,
            "https://api.deepseek.com/v1",
        ),
        sample_provider(
            "gq",
            ProviderDialect::Unknown,
            "https://api.groq.com/openai/v1",
        ),
        sample_provider(
            "ol",
            ProviderDialect::CustomOpenAi,
            "http://127.0.0.1:11434/v1",
        ),
    ];
    let wire = encode_projected_providers(&providers)?;
    let projected = decode_projected_providers(&wire)?;
    assert_eq!(projected.len(), 3);
    assert_eq!(
        projected.first().map(|p| (p.dialect, p.requires_api_key)),
        Some((ProviderDialect::CustomOpenAi, true))
    );
    assert_eq!(
        projected.get(1).map(|p| (p.dialect, p.requires_api_key)),
        Some((ProviderDialect::CustomOpenAi, true))
    );
    assert_eq!(
        projected.get(2).map(|p| (p.is_local, p.requires_api_key)),
        Some((true, false))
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
fn binary_node_projection_preserves_fields_without_leaking_hidden_keys()
-> Result<(), Box<dyn std::error::Error>> {
    let raw_meta = json!({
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
        }],
        "context_attachments": [{
            "kind": "file",
            "target": "src/lib.rs",
            "label": "lib.rs",
            "content": "pub fn ok() {}",
            "truncated": true,
            "ok": true
        }]
    })
    .to_string();
    let nodes = vec![NodeRecord {
        id: "n-1".to_owned(),
        thread_id: "t-1".to_owned(),
        parent_id: Some("n-0".to_owned()),
        role: NodeRole::Assistant,
        content: "hello".to_owned(),
        provider_meta_json: Some(raw_meta),
        created_at_ms: 1_700_000_000_000,
    }];
    let mut wire = Vec::new();
    encode_projected_nodes(&nodes, &mut wire)?;
    let decoded = decode_projected_nodes(&wire)?;
    let first = decoded.first().ok_or("expected projected node")?;
    assert!(first.interrupted);
    assert!(!first.truncated);
    assert_eq!(first.attachments.len(), 1);
    assert_eq!(first.context_chips.len(), 1);
    let slim = first.provider_meta_json.as_deref().unwrap_or_default();
    assert!(slim.contains("test-chat-model"));
    assert!(!slim.contains("reasoning_blocks"));
    assert!(!slim.contains("context_attachments"));
    assert_eq!(
        BinaryRpcPayload::ProjectedNodesBytes(wire)
            .to_json_string()
            .err()
            .and_then(|e| e.detail_code),
        Some("rpc_bin_required".to_owned())
    );
    Ok(())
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
    let (tx, mut rx) = tokio::sync::broadcast::channel::<EngineEvent>(4);
    for idx in 0..3_u32 {
        assert!(
            tx.send(EngineEvent::DraftSaved {
                thread_id: format!("t-{idx}"),
                updated_at_ms: i64::from(idx),
            })
            .is_ok()
        );
    }
    let mut ids = Vec::new();
    while let Ok(EngineEvent::DraftSaved { thread_id, .. }) = rx.try_recv() {
        ids.push(thread_id);
    }
    assert_eq!(ids, vec!["t-0", "t-1", "t-2"]);

    for idx in 0..10_u32 {
        assert!(
            tx.send(EngineEvent::DraftSaved {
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
    let frame = crate::api::encode_event_frame(SequencedEngineEvent {
        daemon_epoch: Some(99),
        event_seq: Some(250),
        event: EngineEvent::SubagentMailboxUpdated {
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
fn projected_agent_run_binary_codec_clips_buffers_on_utf8_boundaries()
-> Result<(), Box<dyn std::error::Error>> {
    let long_text = "é".repeat(AGENT_RUN_PARTIAL_TEXT_MAX_CHARS + 50);
    let long_thinking = "日".repeat(AGENT_RUN_PARTIAL_THINKING_MAX_CHARS + 40);
    let run = sample_agent_run("run-1", long_text, long_thinking);

    let single_wire = encode_projected_agent_run(&run)?;
    let decoded_single = decode_projected_agent_run(&single_wire)?;
    assert_eq!(decoded_single.id, "run-1");
    assert_eq!(
        decoded_single.partial_text_buffer.chars().count(),
        AGENT_RUN_PARTIAL_TEXT_MAX_CHARS
    );
    assert_eq!(
        decoded_single.partial_thinking_buffer.chars().count(),
        AGENT_RUN_PARTIAL_THINKING_MAX_CHARS
    );
    assert_eq!(decoded_single.cost_micros, MoneyMicros::from_micros(12_345));
    assert_eq!(decoded_single.status, RunStatus::Running);

    let list_wire = encode_projected_agent_runs(&[run])?;
    let decoded_list = decode_projected_agent_runs(&list_wire)?;
    assert_eq!(decoded_list.len(), 1);
    assert_eq!(decoded_list.first(), Some(&decoded_single));
    assert_eq!(
        BinaryRpcPayload::AgentRunsBytes(list_wire)
            .to_json_string()
            .err()
            .and_then(|e| e.detail_code),
        Some("rpc_bin_required".to_owned())
    );
    Ok(())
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
fn encode_event_frame_clips_run_state_changed_buffers_without_value_dom()
-> Result<(), Box<dyn std::error::Error>> {
    let run = sample_agent_run(
        "run-evt",
        "a".repeat(AGENT_RUN_PARTIAL_TEXT_MAX_CHARS + 64),
        "b".repeat(AGENT_RUN_PARTIAL_THINKING_MAX_CHARS + 32),
    );
    let frame = crate::api::encode_event_frame(SequencedEngineEvent {
        daemon_epoch: Some(42),
        event_seq: Some(100),
        event: EngineEvent::RunStateChanged { run },
    })
    .ok_or("expected JSON event frame for RunStateChanged")?;
    assert_eq!(frame.kind, 2);
    let parsed: Value = serde_json::from_str(&frame.text)?;
    assert_eq!(
        parsed.get("kind").and_then(Value::as_str),
        Some("run_state_changed")
    );
    assert_eq!(parsed.get("event_seq").and_then(Value::as_u64), Some(100));
    assert_eq!(parsed.get("daemon_epoch").and_then(Value::as_u64), Some(42));
    assert_eq!(
        parsed
            .pointer("/run/partial_text_buffer")
            .and_then(Value::as_str)
            .map(|s| s.chars().count()),
        Some(AGENT_RUN_PARTIAL_TEXT_MAX_CHARS)
    );
    assert_eq!(
        parsed
            .pointer("/run/partial_thinking_buffer")
            .and_then(Value::as_str)
            .map(|s| s.chars().count()),
        Some(AGENT_RUN_PARTIAL_THINKING_MAX_CHARS)
    );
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
