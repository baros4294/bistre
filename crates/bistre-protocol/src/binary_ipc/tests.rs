//! Round-trip, forward-compatibility, and fail-closed corruption tests for binary IPC frames.

use crate::{
    BistreError, DaemonEventFrame, DaemonRpcRequest, DaemonRpcResponse, DiagnosticKey, EngineEvent,
    IPC_PROTOCOL_VERSION, NodeRecord, NodeRole, StreamChunk, ThreadMode, ThreadSummary,
    ToolRiskTier, TreeOutlineNode,
};

use super::{
    BinaryIpcFrame, BinaryRpcPayload, FrameKind, decode_linux_clipboard, decode_node_records,
    decode_opt_raw_bytes, decode_thread_summaries, decode_tree_outline, encode_linux_clipboard,
    encode_node_records, encode_opt_raw_bytes, encode_rpc_request_bin_parts,
    encode_rpc_request_parts, encode_thread_summaries, encode_tree_outline,
};

fn sample_node(idx: i64) -> NodeRecord {
    NodeRecord {
        id: format!("node-{idx}"),
        thread_id: "thread-1".to_owned(),
        parent_id: (idx > 0).then(|| format!("node-{}", idx - 1)),
        role: if idx % 2 == 0 {
            NodeRole::User
        } else {
            NodeRole::Assistant
        },
        content: format!("Content with \"quotes\", newlines\nand unicode 日本語 #{idx}"),
        provider_meta_json: (idx % 2 == 1).then(|| r#"{"model":"test-chat-model"}"#.to_owned()),
        created_at_ms: 1_700_000_000_000 + idx,
    }
}

#[test]
fn rpc_request_and_response_variants_roundtrip() -> Result<(), Box<dyn std::error::Error>> {
    let req = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 42,
        method: "list_nodes_window".to_owned(),
        params: serde_json::value::RawValue::from_string(r#"["t1",null,50]"#.to_owned())?,
        binary_body: None,
    };
    let mut wire = Vec::new();
    req.encode_binary(&mut wire)?;
    let decoded = DaemonRpcRequest::decode_binary(&wire)?;
    assert_eq!(decoded, req);

    let mut fast_wire = Vec::new();
    encode_rpc_request_parts(
        &mut fast_wire,
        IPC_PROTOCOL_VERSION,
        42,
        "list_nodes_window",
        r#"["t1",null,50]"#,
    )?;
    assert_eq!(fast_wire, wire);

    let ok_json = DaemonRpcResponse::ok_json(
        42,
        serde_json::value::RawValue::from_string(r#"{"ok":true}"#.to_owned())?,
    );
    wire.clear();
    ok_json.encode_binary(&mut wire)?;
    assert_eq!(DaemonRpcResponse::decode_binary(&wire)?, ok_json);

    let err_resp = DaemonRpcResponse::from_error(
        42,
        BistreError::with_detail(DiagnosticKey::InvalidInput, "bad_arg"),
    );
    wire.clear();
    err_resp.encode_binary(&mut wire)?;
    assert_eq!(DaemonRpcResponse::decode_binary(&wire)?, err_resp);

    let sample_nodes = vec![sample_node(0), sample_node(1)];
    let mut nodes_bytes = Vec::new();
    super::encode_projected_nodes(&sample_nodes, &mut nodes_bytes)?;
    let bin_nodes = DaemonRpcResponse::ok_binary(
        43,
        BinaryRpcPayload::ProjectedNodesBytes(nodes_bytes.clone()),
    );
    wire.clear();
    bin_nodes.encode_binary(&mut wire)?;
    let decoded_nodes = DaemonRpcResponse::decode_binary(&wire)?;
    assert_eq!(decoded_nodes, bin_nodes);
    let roundtripped: Vec<NodeRecord> = super::decode_projected_nodes(&nodes_bytes)?
        .into_iter()
        .map(super::ProjectedNodeRecord::into_node_record)
        .collect();
    assert_eq!(roundtripped, sample_nodes);
    assert_eq!(
        decoded_nodes
            .into_payload_json()
            .err()
            .and_then(|e| e.detail_code),
        Some("rpc_bin_required".to_owned())
    );

    let mut threads_bytes = Vec::new();
    let sample_threads = vec![ThreadSummary {
        id: "t-1".into(),
        workspace_id: "w-1".into(),
        title: "Title".into(),
        mode: ThreadMode::Act,
        topic: String::new(),
        assistant_id: "a-1".into(),
        is_pinned: false,
        active_head_node_id: Some("node-1".into()),
        provider_id_override: None,
        model_id_override: None,
        system_prompt_override: None,
        temperature_milli: None,
        max_output_tokens: None,
        top_p_milli: None,
        created_at_ms: 10,
        updated_at_ms: 20,
    }];
    encode_thread_summaries(&sample_threads, &mut threads_bytes)?;
    let bin_threads =
        DaemonRpcResponse::ok_binary(44, BinaryRpcPayload::ThreadsBytes(threads_bytes.clone()));
    wire.clear();
    bin_threads.encode_binary(&mut wire)?;
    let decoded_threads = DaemonRpcResponse::decode_binary(&wire)?;
    assert_eq!(decoded_threads, bin_threads);
    assert_eq!(decode_thread_summaries(&threads_bytes)?, sample_threads);
    assert_eq!(
        decoded_threads
            .into_payload_json()
            .err()
            .and_then(|e| e.detail_code),
        Some("rpc_bin_required".to_owned())
    );

    let mut outline_bytes = Vec::new();
    let sample_outline = vec![TreeOutlineNode {
        id: "node-0".into(),
        parent_id: None,
        role: NodeRole::User,
        preview: "hi".into(),
        created_at_ms: 10,
    }];
    encode_tree_outline(&sample_outline, &mut outline_bytes)?;
    let bin_outline = DaemonRpcResponse::ok_binary(
        45,
        BinaryRpcPayload::TreeOutlineBytes(outline_bytes.clone()),
    );
    wire.clear();
    bin_outline.encode_binary(&mut wire)?;
    let decoded_outline = DaemonRpcResponse::decode_binary(&wire)?;
    assert_eq!(decoded_outline, bin_outline);
    assert_eq!(decode_tree_outline(&outline_bytes)?, sample_outline);
    assert_eq!(
        decoded_outline
            .into_payload_json()
            .err()
            .and_then(|e| e.detail_code),
        Some("rpc_bin_required".to_owned())
    );
    Ok(())
}

#[test]
fn hot_and_cold_event_frames_roundtrip_and_beat_json_wire_size()
-> Result<(), Box<dyn std::error::Error>> {
    let cases = vec![
        None,
        Some(EngineEvent::DeltaBatch {
            thread_id: "thread-0001".to_owned(),
            chunks: vec![StreamChunk {
                node_id: "node-0001".to_owned(),
                text_delta: "Hello \"world\"\nfrom streaming ring!".to_owned(),
            }],
        }),
        Some(EngineEvent::ThinkingDelta {
            thread_id: "thread-0001".to_owned(),
            node_id: "node-0001".to_owned(),
            delta: "Analyzing step 1...".to_owned(),
        }),
        Some(EngineEvent::NodeCommitted {
            node: sample_node(1),
        }),
        Some(EngineEvent::RunStarted {
            thread_id: "t1".to_owned(),
            node_id: "n1".to_owned(),
        }),
        Some(EngineEvent::RunFinished {
            thread_id: "t1".to_owned(),
            node_id: "n1".to_owned(),
            cancelled: true,
            failed: true,
        }),
        Some(EngineEvent::EventStreamRestored),
        Some(EngineEvent::ToolExecutionUpdated {
            thread_id: "t1".to_owned(),
            run_id: "r1".to_owned(),
            call_id: "c1".to_owned(),
            tool_name: "read_file".to_owned(),
            arguments_json: r#"{"path":"README.md"}"#.to_owned(),
            risk_tier: ToolRiskTier::Tier0ReadOnly,
            status: "completed".to_owned(),
            summary: "ok".to_owned(),
            output_text: "hello".to_owned(),
            diff_text: Some("+line".to_owned()),
            checkpoint_id: Some("cp-1".to_owned()),
            duration_ms: 17,
        }),
        Some(EngineEvent::DiagnosticRaised {
            key: DiagnosticKey::DaemonDisconnected,
            detail_code: Some("daemon_lost".to_owned()),
        }),
        Some(EngineEvent::DraftSaved {
            thread_id: "t1".to_owned(),
            updated_at_ms: 123_456,
        }),
        Some(EngineEvent::SteeringQueueChanged {
            thread_id: "t1".to_owned(),
            pending_count: 3,
        }),
        Some(EngineEvent::ContextStateInvalidated {
            thread_id: Some("t1".to_owned()),
            domain: "memory".to_owned(),
        }),
        Some(EngineEvent::WindowActionRequested {
            action: "focus".to_owned(),
            activation_token: Some("tok".to_owned()),
        }),
    ];

    let mut wire = Vec::new();
    for (idx, ev) in cases.into_iter().enumerate() {
        let frame = DaemonEventFrame {
            protocol_version: IPC_PROTOCOL_VERSION,
            daemon_epoch: 99,
            cursor: u64::try_from(idx)?,
            event: ev,
        };
        wire.clear();
        frame.encode_binary(&mut wire)?;
        let decoded = DaemonEventFrame::decode_binary(&wire)?;
        assert_eq!(decoded, frame);
        if matches!(
            frame.event,
            None | Some(EngineEvent::DeltaBatch { .. } | EngineEvent::ThinkingDelta { .. })
        ) {
            let json_len = serde_json::to_vec(&frame)?.len();
            assert!(
                wire.len() < json_len,
                "binary frame ({}) must be smaller than JSON ({json_len})",
                wire.len()
            );
        }
    }
    Ok(())
}

#[test]
fn history_dtos_roundtrip_and_reject_trailing_or_truncated_bytes()
-> Result<(), Box<dyn std::error::Error>> {
    let nodes = vec![sample_node(0), sample_node(1)];
    let mut buf = Vec::new();
    encode_node_records(&nodes, &mut buf)?;
    assert_eq!(decode_node_records(&buf)?, nodes);

    let threads = vec![ThreadSummary {
        id: "t1".into(),
        workspace_id: "w1".into(),
        title: "Title".into(),
        mode: ThreadMode::Plan,
        topic: "rust".into(),
        assistant_id: "a1".into(),
        is_pinned: true,
        active_head_node_id: Some("n1".into()),
        provider_id_override: None,
        model_id_override: Some("test-chat-model".into()),
        system_prompt_override: None,
        temperature_milli: Some(700),
        max_output_tokens: None,
        top_p_milli: Some(950),
        created_at_ms: 10,
        updated_at_ms: 20,
    }];
    buf.clear();
    encode_thread_summaries(&threads, &mut buf)?;
    assert_eq!(decode_thread_summaries(&buf)?, threads);

    let outline = vec![TreeOutlineNode {
        id: "n1".into(),
        parent_id: None,
        role: NodeRole::User,
        preview: "hi".into(),
        created_at_ms: 10,
    }];
    buf.clear();
    encode_tree_outline(&outline, &mut buf)?;
    assert_eq!(decode_tree_outline(&buf)?, outline);

    buf.push(0xAA);
    assert!(decode_tree_outline(&buf).is_err());
    assert!(decode_tree_outline(&[]).is_err());
    Ok(())
}

#[test]
fn forward_compat_unknown_event_opcode_and_corrupt_rejection()
-> Result<(), Box<dyn std::error::Error>> {
    let mut unknown_ev = Vec::new();
    unknown_ev.push(0x55);
    unknown_ev.extend_from_slice(&IPC_PROTOCOL_VERSION.to_le_bytes());
    unknown_ev.extend_from_slice(&7_u64.to_le_bytes());
    unknown_ev.extend_from_slice(&12_u64.to_le_bytes());
    unknown_ev.extend_from_slice(b"future_payload_bytes");
    let decoded = DaemonEventFrame::decode_binary(&unknown_ev)?;
    assert_eq!(decoded.protocol_version, IPC_PROTOCOL_VERSION);
    assert_eq!(decoded.daemon_epoch, 7);
    assert_eq!(decoded.cursor, 12);
    assert_eq!(decoded.event, Some(EngineEvent::Unknown));

    let mut bad_err = Vec::new();
    bad_err.push(FrameKind::RpcResponse as u8);
    bad_err.extend_from_slice(&IPC_PROTOCOL_VERSION.to_le_bytes());
    bad_err.extend_from_slice(&1_u64.to_le_bytes());
    bad_err.push(1);
    let key = b"diag.future.feature";
    bad_err.extend_from_slice(&u32::try_from(key.len())?.to_le_bytes());
    bad_err.extend_from_slice(key);
    bad_err.push(0);
    let resp = DaemonRpcResponse::decode_binary(&bad_err)?;
    assert_eq!(
        resp.error.as_ref().map(|e| e.key),
        Some(DiagnosticKey::Unknown)
    );

    assert!(DaemonEventFrame::decode_binary(&[FrameKind::RpcRequest as u8]).is_err());
    assert!(DaemonRpcRequest::decode_binary(&[FrameKind::RpcRequest as u8, 0, 0]).is_err());
    Ok(())
}

#[test]
fn projection_binary_rpc_payloads_roundtrip_and_convert_to_json()
-> Result<(), Box<dyn std::error::Error>> {
    use std::collections::BTreeMap;

    use crate::{
        AppSettings, RenderProjectionInput, RenderProjectionRequest, SettingId, SettingMutation,
        SettingMutationResult, SettingValue, UiPrefsRecord, apply_setting_mutation_in_memory,
        encode_render_projection, encode_setting_mutation_result, encode_settings_projection,
        project_settings, project_thread_render_rows,
    };

    let nodes = vec![sample_node(0), sample_node(1)];
    let req = RenderProjectionRequest {
        thread_id: "thread-1".to_owned(),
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
    let render_proj = project_thread_render_rows(&RenderProjectionInput {
        request: &req,
        nodes: &nodes,
        branch_folds: &[],
        excluded_node_ids: &[],
        pinned_context_node_id: None,
        pinned_reply_ids: &[],
        has_earlier: false,
    });
    let render_bytes = encode_render_projection(&render_proj)?;
    let expected_render_json =
        serde_json::to_string(&crate::decode_render_projection(&render_bytes)?)?;
    let unfold_resp = crate::UnfoldBranchResponse {
        thread_id: render_proj.thread_id.clone(),
        folded_branch_head: "n-1".to_owned(),
        fold_node_id: Some("f-1".to_owned()),
        nodes,
        rows: render_proj.rows.clone(),
    };
    let unfold_bytes = crate::encode_unfold_branch_response(&unfold_resp)?;
    let expected_unfold_json =
        serde_json::to_string(&crate::decode_unfold_branch_response(&unfold_bytes)?)?;

    let settings = AppSettings::default();
    let ui_prefs = UiPrefsRecord::default();
    let settings_proj = project_settings(&settings, &ui_prefs);
    let settings_bytes = encode_settings_projection(&settings_proj)?;

    let mut next_settings = settings;
    let mut next_ui = ui_prefs;
    let toggled_avatar = !next_ui.show_user_avatar;
    apply_setting_mutation_in_memory(
        &mut next_settings,
        &mut next_ui,
        &SettingMutation {
            id: SettingId::ShowUserAvatar,
            value: SettingValue::Bool(toggled_avatar),
        },
    )?;
    let mutation_res = SettingMutationResult {
        settings: next_settings.clone(),
        ui_prefs_json: serde_json::to_string(&next_ui)?,
        projection: project_settings(&next_settings, &next_ui),
    };
    let mutation_bytes = encode_setting_mutation_result(&mutation_res)?;

    let cases = [
        (
            BinaryRpcPayload::RenderProjectionBytes(render_bytes.clone()),
            expected_render_json,
        ),
        (
            BinaryRpcPayload::UnfoldBranchBytes(unfold_bytes.clone()),
            expected_unfold_json,
        ),
        (
            BinaryRpcPayload::SettingsProjectionBytes(settings_bytes.clone()),
            serde_json::to_string(&settings_proj)?,
        ),
        (
            BinaryRpcPayload::SettingMutationResultBytes(mutation_bytes.clone()),
            serde_json::to_string(&mutation_res)?,
        ),
    ];

    let mut wire = Vec::new();
    for (idx, (payload, expected_json)) in cases.into_iter().enumerate() {
        let resp = DaemonRpcResponse::ok_binary(u64::try_from(idx)? + 100, payload);
        wire.clear();
        resp.encode_binary(&mut wire)?;
        let decoded = DaemonRpcResponse::decode_binary(&wire)?;
        assert_eq!(decoded, resp);
        assert_eq!(
            decoded
                .clone()
                .into_payload_json()
                .err()
                .and_then(|e| e.detail_code),
            Some("rpc_bin_required".to_owned())
        );
        let decoded_json = match decoded.binary_payload {
            Some(BinaryRpcPayload::RenderProjectionBytes(b)) => {
                serde_json::to_string(&crate::decode_render_projection(&b)?)?
            }
            Some(BinaryRpcPayload::UnfoldBranchBytes(b)) => {
                serde_json::to_string(&crate::decode_unfold_branch_response(&b)?)?
            }
            Some(BinaryRpcPayload::SettingsProjectionBytes(b)) => {
                serde_json::to_string(&crate::decode_settings_projection(&b)?)?
            }
            Some(BinaryRpcPayload::SettingMutationResultBytes(b)) => {
                serde_json::to_string(&crate::decode_setting_mutation_result(&b)?)?
            }
            _ => return Err("unexpected binary payload variant".into()),
        };
        assert_eq!(decoded_json, expected_json);

        let mut trailing = wire.clone();
        trailing.push(0xFF);
        assert!(DaemonRpcResponse::decode_binary(&trailing).is_err());
        if let Some(truncated) = wire.get(..wire.len().saturating_sub(1)) {
            assert!(DaemonRpcResponse::decode_binary(truncated).is_err());
        }
    }
    Ok(())
}

#[test]
fn projected_nodes_roundtrip_and_reject_malformed_bytes() -> Result<(), Box<dyn std::error::Error>>
{
    use crate::{
        ContextAttachmentChip, ContextMentionKind, ProjectedNodeAttachment, ProjectedNodeRecord,
        decode_projected_nodes, encode_projected_nodes,
    };

    let rich_meta = serde_json::json!({
        "model": "test-chat-model",
        "interrupted": true,
        "truncated": true,
        "origin": "hidden_origin",
        "reasoning_blocks": [{"text": "secret"}],
        "attachments": [{
            "id": "att-1",
            "name": "notes.md",
            "mime_type": "text/markdown",
            "blob_rel_path": "attachments/ab/notes.md",
            "size_bytes": 4096,
            "blake3_hex": "deadbeef"
        }],
        "context_attachments": [
            {
                "kind": "file",
                "target": "src/lib.rs",
                "label": "lib.rs",
                "content": "fn main() {}",
                "truncated": true,
                "ok": true
            },
            {
                "kind": "diff",
                "target": "",
                "label": "ignored_failed",
                "content": "diff",
                "truncated": false,
                "ok": false
            }
        ]
    })
    .to_string();

    let nodes = vec![
        NodeRecord {
            id: "n-1".into(),
            thread_id: "t-1".into(),
            parent_id: None,
            role: NodeRole::User,
            content: "Hello 日本語".into(),
            provider_meta_json: None,
            created_at_ms: 1_700_000_000_001,
        },
        NodeRecord {
            id: "n-2".into(),
            thread_id: "t-1".into(),
            parent_id: Some("n-1".into()),
            role: NodeRole::Assistant,
            content: "Reply body".into(),
            provider_meta_json: Some(rich_meta),
            created_at_ms: 1_700_000_000_002,
        },
    ];

    let mut wire = Vec::new();
    encode_projected_nodes(&nodes, &mut wire)?;
    let decoded = decode_projected_nodes(&wire)?;
    assert_eq!(
        decoded,
        vec![
            ProjectedNodeRecord {
                id: "n-1".into(),
                thread_id: "t-1".into(),
                parent_id: None,
                role: NodeRole::User,
                content: "Hello 日本語".into(),
                provider_meta_json: None,
                created_at_ms: 1_700_000_000_001,
                attachments: Vec::new(),
                context_chips: Vec::new(),
                interrupted: false,
                truncated: false,
            },
            ProjectedNodeRecord {
                id: "n-2".into(),
                thread_id: "t-1".into(),
                parent_id: Some("n-1".into()),
                role: NodeRole::Assistant,
                content: "Reply body".into(),
                provider_meta_json: Some(
                    r#"{"interrupted":true,"model":"test-chat-model","truncated":true}"#.into(),
                ),
                created_at_ms: 1_700_000_000_002,
                attachments: vec![ProjectedNodeAttachment {
                    name: "notes.md".into(),
                    mime_type: "text/markdown".into(),
                    size_bytes: 4096,
                    blob_rel_path: "attachments/ab/notes.md".into(),
                }],
                context_chips: vec![ContextAttachmentChip {
                    kind: ContextMentionKind::File,
                    target: "src/lib.rs".into(),
                    label: "lib.rs".into(),
                    truncated: true,
                }],
                interrupted: true,
                truncated: true,
            },
        ]
    );

    let mut empty_wire = Vec::new();
    encode_projected_nodes(&[], &mut empty_wire)?;
    assert_eq!(decode_projected_nodes(&empty_wire)?, Vec::new());

    let mut trailing = wire.clone();
    trailing.push(0x00);
    assert!(decode_projected_nodes(&trailing).is_err());
    assert!(decode_projected_nodes(&[]).is_err());
    if let Some(truncated) = wire.get(..wire.len().saturating_sub(1)) {
        assert!(decode_projected_nodes(truncated).is_err());
    }
    let mut bad_bool = wire.clone();
    if let Some(last) = bad_bool.last_mut() {
        *last = 2;
    }
    assert!(decode_projected_nodes(&bad_bool).is_err());
    Ok(())
}

#[test]
fn rpc_request_bin_and_raw_blob_payloads_roundtrip() -> Result<(), Box<dyn std::error::Error>> {
    let raw_wav = vec![0x52, 0x49, 0x46, 0x46, 0x00, 0xFF, 0x80, 0x01];
    let req = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 99,
        method: "transcribe_dictation_audio".to_owned(),
        params: serde_json::value::RawValue::from_string("null".to_owned())?,
        binary_body: Some(raw_wav.clone()),
    };
    let mut wire = Vec::new();
    req.encode_binary(&mut wire)?;
    assert_eq!(wire.first().copied(), Some(FrameKind::RpcRequestBin as u8));
    assert_eq!(DaemonRpcRequest::decode_binary(&wire)?, req);

    let mut fast_wire = Vec::new();
    encode_rpc_request_bin_parts(
        &mut fast_wire,
        IPC_PROTOCOL_VERSION,
        99,
        "transcribe_dictation_audio",
        "null",
        &raw_wav,
    )?;
    assert_eq!(fast_wire, wire);
    assert!(DaemonEventFrame::decode_binary(&wire).is_err());

    let raw_resp = DaemonRpcResponse::ok_binary(10, BinaryRpcPayload::RawBytes(raw_wav.clone()));
    wire.clear();
    raw_resp.encode_binary(&mut wire)?;
    let decoded_raw = DaemonRpcResponse::decode_binary(&wire)?;
    assert_eq!(decoded_raw, raw_resp);
    assert!(decoded_raw.into_payload_json().is_err());

    let opt_some = encode_opt_raw_bytes(Some(&raw_wav))?;
    let opt_none = encode_opt_raw_bytes(None)?;
    assert_eq!(decode_opt_raw_bytes(&opt_some)?, Some(raw_wav.clone()));
    assert_eq!(decode_opt_raw_bytes(&opt_none)?, None);
    let opt_resp = DaemonRpcResponse::ok_binary(11, BinaryRpcPayload::OptRawBytes(opt_some));
    wire.clear();
    opt_resp.encode_binary(&mut wire)?;
    assert_eq!(DaemonRpcResponse::decode_binary(&wire)?, opt_resp);

    let clip_with_png = encode_linux_clipboard(&["/tmp/a.txt".to_owned()], Some(&raw_wav))?;
    let clip_no_png = encode_linux_clipboard(&[], None)?;
    assert_eq!(
        decode_linux_clipboard(&clip_with_png)?,
        (vec!["/tmp/a.txt".to_owned()], Some(raw_wav))
    );
    assert_eq!(decode_linux_clipboard(&clip_no_png)?, (Vec::new(), None));
    let clip_resp =
        DaemonRpcResponse::ok_binary(12, BinaryRpcPayload::LinuxClipboardBytes(clip_with_png));
    wire.clear();
    clip_resp.encode_binary(&mut wire)?;
    assert_eq!(DaemonRpcResponse::decode_binary(&wire)?, clip_resp);

    assert!(decode_opt_raw_bytes(&[2]).is_err());
    assert!(decode_opt_raw_bytes(&[0, 0]).is_err());
    assert!(decode_linux_clipboard(&[]).is_err());
    Ok(())
}
