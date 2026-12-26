//! Round-trip, UI projection parity, and fail-closed corruption tests for
//! binary `boot_snapshot` and `load_thread_snapshot` codecs.

use std::collections::BTreeMap;

use crate::{
    AppHealthSnapshot, AppSettings, AssistantRecord, BackgroundTaskRecord, BackgroundTaskStatus,
    BootSnapshot, ChatFile, CheckpointMetadata, DaemonRpcResponse, DefaultModelsPrefs,
    DiagnosticKey, GoalStatus, GroundingSource, MoneyMicros, NodeGrounding, NodeRecord, NodeRole,
    ProviderDialect, ProviderProfile, RenderProjectionInput, RenderProjectionRequest, SearchHit,
    SteeringLane, SteeringMessage, ThreadGoal, ThreadMode, ThreadNodeSummary, ThreadSnapshot,
    ThreadSummary, TodoItemRecord, TodoProofKind, TodoProofLink, TodoStatus, TreeOutlineNode,
    UiPrefsRecord, VaultState, project_thread_render_rows,
};

use super::{
    BinaryIpcFrame, BinaryRpcPayload, SNAPSHOT_BIN_VERSION, decode_boot_snapshot_ui,
    decode_thread_snapshot_ui, encode_boot_snapshot_ui, encode_thread_snapshot_ui,
};

fn sample_nodes() -> Vec<NodeRecord> {
    let rich_meta = serde_json::json!({
        "model": "test-chat-model",
        "interrupted": true,
        "truncated": false,
        "origin": "hidden_origin",
        "attachments": [{
            "id": "att-1",
            "name": "spec.md",
            "mime_type": "text/markdown",
            "blob_rel_path": "attachments/ab/spec.md",
            "size_bytes": 512,
            "blake3_hex": "deadbeef"
        }]
    })
    .to_string();
    vec![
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
    ]
}

fn sample_render_projection(nodes: &[NodeRecord]) -> crate::RenderProjection {
    let req = RenderProjectionRequest {
        thread_id: "t-1".into(),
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
    project_thread_render_rows(&RenderProjectionInput {
        request: &req,
        nodes,
        branch_folds: &[],
        excluded_node_ids: &[],
        pinned_context_node_id: None,
        pinned_reply_ids: &[],
        has_earlier: false,
    })
}

fn sample_providers() -> Vec<ProviderProfile> {
    vec![
        ProviderProfile {
            id: "openai".into(),
            name: "OpenAI".into(),
            dialect: ProviderDialect::OpenAi,
            base_url: "https://api.openai.com/v1".into(),
            default_model: "gpt-4o".into(),
            key_hint: "sk-...1234".into(),
            has_api_key: true,
            is_enabled: true,
            is_builtin: true,
            use_server_state_cache: false,
            icon_slug: "openai".into(),
            custom_icon_path: String::new(),
            created_at_ms: 100,
            updated_at_ms: 200,
        },
        ProviderProfile {
            id: "ollama".into(),
            name: "Ollama".into(),
            dialect: ProviderDialect::CustomOpenAi,
            base_url: "http://127.0.0.1:11434/v1".into(),
            default_model: "llama3".into(),
            key_hint: String::new(),
            has_api_key: false,
            is_enabled: true,
            is_builtin: false,
            use_server_state_cache: true,
            icon_slug: "ollama".into(),
            custom_icon_path: "/tmp/icon.png".into(),
            created_at_ms: 300,
            updated_at_ms: 400,
        },
    ]
}

fn sample_boot_snapshot() -> BootSnapshot {
    let nodes = sample_nodes();
    let render = sample_render_projection(&nodes);
    BootSnapshot {
        health: AppHealthSnapshot {
            core_version: "2.8.0".into(),
            schema_version: 1,
            wal_mode_active: true,
            thread_count: 1,
            node_count: 2,
            active_runs: 0,
            status_key: DiagnosticKey::Ok,
            vault_state: VaultState::Unlocked,
            vault_detail: Some("ready".into()),
        },
        settings: AppSettings::default(),
        providers: sample_providers(),
        assistants: vec![AssistantRecord {
            id: "default_assistant".into(),
            name: "Bistre".into(),
            role_subtitle: "General".into(),
            system_prompt: "Be helpful.".into(),
            default_mode: ThreadMode::Plan,
            badge_code: "BI".into(),
            icon_slug: "bistre".into(),
            default_provider_id: "openai".into(),
            default_model_id: "gpt-4o".into(),
            temperature_milli: Some(700),
            max_output_tokens: Some(4096),
            top_p_milli: Some(950),
            is_builtin: true,
            created_at_ms: 10,
        }],
        threads: vec![ThreadSummary {
            id: "t-1".into(),
            workspace_id: "w-1".into(),
            title: "Boot Thread".into(),
            mode: ThreadMode::Act,
            topic: "rust".into(),
            assistant_id: "default_assistant".into(),
            is_pinned: true,
            active_head_node_id: Some("n-2".into()),
            provider_id_override: Some("openai".into()),
            model_id_override: Some("gpt-4o".into()),
            system_prompt_override: None,
            temperature_milli: Some(500),
            max_output_tokens: None,
            top_p_milli: None,
            created_at_ms: 100,
            updated_at_ms: 200,
        }],
        ui_prefs: UiPrefsRecord::from_json(Some(
            r##"{"chatDensity":"compact","sidebarTab":"assistant","customTheme":{"bgCanvas":"#1A2B3C","autoContrast":false}}"##,
        )),
        default_models: DefaultModelsPrefs {
            global_provider_id: "openai".into(),
            global_model_id: "test-chat-model".into(),
            title_follow_global: false,
            title_provider_id: "anthropic".into(),
            title_model_id: "test-title-model".into(),
            title_prompt_template: "Summarize in 4 words".into(),
            summary_follow_global: true,
            translation_follow_global: false,
            translation_provider_id: "gemini".into(),
            translation_model_id: "test-translate-model".into(),
            translation_target_language: "French".into(),
            speech_provider_id: "openai".into(),
            speech_model_id: "test-tts-model".into(),
            stt_provider_id: "openai".into(),
            stt_model_id: "test-stt-model".into(),
            ..DefaultModelsPrefs::default()
        },
        active_thread_id: Some("t-1".into()),
        active_nodes: nodes.clone(),
        active_has_earlier_nodes: true,
        active_thread_spend_micros: Some(12_345),
        active_pending_steering: vec![SteeringMessage {
            id: "st-1".into(),
            thread_id: "t-1".into(),
            run_id: Some("r-1".into()),
            content: "focus on tests".into(),
            attachments_json: "[]".into(),
            status: "pending".into(),
            lane: SteeringLane::Steer,
            created_at_ms: 500,
        }],
        active_context_start_pin: Some("n-1".into()),
        active_checkpoints: vec![CheckpointMetadata {
            id: "cp-1".into(),
            thread_id: "t-1".into(),
            run_id: Some("r-1".into()),
            node_id: Some("n-2".into()),
            file_path: "src/lib.rs".into(),
            before_blake3: "aaaa".into(),
            after_blake3: "bbbb".into(),
            pre_image_bytes: 1024,
            created_at_ms: 600,
        }],
        active_draft: Some("draft text".into()),
        active_render_projection: Some(render),
        active_history_rev: 7,
        active_pinned_node_ids: vec!["n-1".into()],
        active_pinned_nodes: nodes.iter().take(1).cloned().collect(),
        active_reply_prefill: Some("prefill".into()),
        active_spend_limit_micros: Some(500_000),
        active_excluded_node_ids: vec!["n-9".into()],
        active_persistent_override: Some(true),
        active_todos: vec![TodoItemRecord {
            id: "td-1".into(),
            thread_id: "t-1".into(),
            title: "ship binary codec".into(),
            details: "end to end".into(),
            status: TodoStatus::InProgress,
            priority: 1,
            position: 0,
            created_at_node_id: Some("n-1".into()),
            completed_at_node_id: None,
            proof_links: vec![TodoProofLink {
                kind: TodoProofKind::Command,
                target: "cargo test".into(),
                label: Some("tests".into()),
            }],
            created_at_ms: 650,
            updated_at_ms: 700,
        }],
        active_background_tasks: vec![BackgroundTaskRecord {
            id: "bg-1".into(),
            thread_id: "t-1".into(),
            run_id: Some("r-1".into()),
            label: "build".into(),
            command: "cargo build".into(),
            status: BackgroundTaskStatus::Running,
            is_daemon: false,
            exit_code: None,
            output_tail: "Compiling...".into(),
            output_overflow_path: None,
            started_at_ms: 800,
            finished_at_ms: None,
        }],
        active_goal: Some(ThreadGoal {
            objective: "Ship v2".into(),
            completed: false,
            summary: "in progress".into(),
            verification: "cargo test".into(),
            status: GoalStatus::Active,
            check_count: 1,
            max_checks: 5,
            updated_at_ms: 1500,
        }),
        event_cursor: 42,
    }
}

fn sample_thread_snapshot() -> ThreadSnapshot {
    let nodes = sample_nodes();
    let render = sample_render_projection(&nodes);
    ThreadSnapshot {
        thread_id: "t-1".into(),
        nodes: nodes.clone(),
        has_earlier_nodes: false,
        thread_spend_micros: Some(9_999),
        history_rev: 11,
        pending_steering: vec![SteeringMessage {
            id: "st-2".into(),
            thread_id: "t-1".into(),
            run_id: None,
            content: "next step".into(),
            attachments_json: "[]".into(),
            status: "pending".into(),
            lane: SteeringLane::FollowUp,
            created_at_ms: 501,
        }],
        context_start_pin: None,
        checkpoints: Vec::new(),
        draft: None,
        pinned_node_ids: vec!["n-2".into()],
        pinned_nodes: nodes.iter().skip(1).take(1).cloned().collect(),
        reply_prefill: "continue".into(),
        spend_limit_micros: None,
        excluded_node_ids: vec!["n-0".into()],
        goal: Some(ThreadGoal {
            objective: "Verify binary RPC".into(),
            completed: false,
            summary: "running tests".into(),
            verification: "cargo test".into(),
            status: GoalStatus::WaitingTasks,
            check_count: 2,
            max_checks: 8,
            updated_at_ms: 2000,
        }),
        persistent_override: Some(false),
        grounding: vec![NodeGrounding {
            node_id: "n-2".into(),
            sources: vec![GroundingSource {
                url: "https://example.com/doc".into(),
                title: "Example Doc".into(),
                cited_text: Some("binary codec".into()),
            }],
        }],
        todos: Vec::new(),
        chat_files: vec![ChatFile {
            node_id: "n-2".into(),
            from_user: false,
            name: "spec.md".into(),
            mime_type: "text/markdown".into(),
            size_bytes: 512,
            blob_rel_path: "attachments/ab/spec.md".into(),
            created_at_ms: 1_700_000_000_002,
        }],
        background_tasks: Vec::new(),
        render_projection: render,
        thread_summary: Some(ThreadNodeSummary {
            thread_id: "t-1".into(),
            total_nodes: 2,
            user_turns: 1,
            assistant_turns: 1,
            pinned_count: 1,
            total_input_tokens: 120,
            total_output_tokens: 240,
            settled_cost_micros: MoneyMicros(9_999),
            history_rev: 11,
        }),
        tree_outline: Some(vec![TreeOutlineNode {
            id: "n-1".into(),
            parent_id: None,
            role: NodeRole::User,
            preview: "Hello".into(),
            created_at_ms: 1_700_000_000_001,
        }]),
        search_hits: Some(vec![SearchHit {
            node_id: "n-2".into(),
            thread_id: "t-1".into(),
            thread_title: "Boot Thread".into(),
            workspace_id: "w-1".into(),
            role: NodeRole::Assistant,
            snippet: "Reply body".into(),
            highlight_ranges: vec![crate::SearchHighlightRange { start: 0, end: 5 }],
            created_at_ms: 1_700_000_000_002,
        }]),
    }
}

#[test]
fn boot_snapshot_binary_roundtrip_and_projection_parity() -> Result<(), Box<dyn std::error::Error>>
{
    let boot = sample_boot_snapshot();
    let bytes = encode_boot_snapshot_ui(&boot)?;
    assert_eq!(bytes.first().copied(), Some(SNAPSHOT_BIN_VERSION));

    let decoded = decode_boot_snapshot_ui(&bytes)?;
    assert_eq!(decoded.health, boot.health);
    assert_eq!(decoded.settings, boot.settings);
    assert_eq!(decoded.threads, boot.threads);
    assert_eq!(decoded.assistants, boot.assistants);
    assert_eq!(decoded.providers.len(), 2);
    let p0 = decoded.providers.first().ok_or("missing provider 0")?;
    let p1 = decoded.providers.get(1).ok_or("missing provider 1")?;
    assert!(!p0.is_local);
    assert!(p0.requires_api_key);
    assert!(p1.is_local);
    assert!(!p1.requires_api_key);
    assert_eq!(decoded.active_nodes.len(), 2);
    let n1 = decoded.active_nodes.get(1).ok_or("missing active node 1")?;
    assert!(n1.interrupted);
    assert_eq!(n1.attachments.len(), 1);
    let expected_render = crate::decode_render_projection(&crate::encode_render_projection(
        boot.active_render_projection
            .as_ref()
            .ok_or("missing render projection")?,
    )?)?;
    assert_eq!(decoded.active_render_projection, Some(expected_render));
    assert_eq!(decoded.active_goal, boot.active_goal);
    assert_eq!(decoded.event_cursor, 42);
    assert_eq!(decoded.ui_prefs, boot.ui_prefs);
    assert_eq!(decoded.default_models, boot.default_models);

    let resp = DaemonRpcResponse::ok_binary(501, BinaryRpcPayload::BootSnapshotBytes(bytes));
    let mut wire = Vec::new();
    resp.encode_binary(&mut wire)?;
    let wire_decoded = DaemonRpcResponse::decode_binary(&wire)?;
    assert_eq!(wire_decoded, resp);

    let json: serde_json::Value = serde_json::from_str(&wire_decoded.into_payload_json()?)?;
    assert_eq!(
        json.pointer("/providers/0/dialect"),
        Some(&serde_json::json!("openai"))
    );
    assert_eq!(
        json.pointer("/providers/0/requires_api_key"),
        Some(&serde_json::json!(true))
    );
    assert_eq!(
        json.pointer("/providers/1/is_local"),
        Some(&serde_json::json!(true))
    );
    assert_eq!(
        json.pointer("/providers/1/requires_api_key"),
        Some(&serde_json::json!(false))
    );
    assert_eq!(
        json.pointer("/active_nodes/1/interrupted"),
        Some(&serde_json::json!(true))
    );
    assert_eq!(
        json.pointer("/active_goal/objective"),
        Some(&serde_json::json!("Ship v2"))
    );
    Ok(())
}

#[test]
fn thread_snapshot_binary_roundtrip_and_framing() -> Result<(), Box<dyn std::error::Error>> {
    let snap = sample_thread_snapshot();
    let bytes = encode_thread_snapshot_ui(&snap)?;
    assert_eq!(bytes.first().copied(), Some(SNAPSHOT_BIN_VERSION));

    let decoded = decode_thread_snapshot_ui(&bytes)?;
    assert_eq!(decoded.thread_id, "t-1");
    assert_eq!(decoded.nodes.len(), 2);
    assert_eq!(decoded.pinned_nodes.len(), 1);
    assert_eq!(decoded.goal, snap.goal);
    assert_eq!(decoded.persistent_override, Some(false));
    assert_eq!(decoded.grounding, snap.grounding);
    assert_eq!(decoded.chat_files, snap.chat_files);
    let expected_render = crate::decode_render_projection(&crate::encode_render_projection(
        &snap.render_projection,
    )?)?;
    assert_eq!(decoded.render_projection, expected_render);
    assert_eq!(decoded.thread_summary, snap.thread_summary);
    assert_eq!(decoded.tree_outline, snap.tree_outline);
    assert_eq!(decoded.search_hits, snap.search_hits);

    let resp = DaemonRpcResponse::ok_binary(502, BinaryRpcPayload::ThreadSnapshotBytes(bytes));
    let mut wire = Vec::new();
    resp.encode_binary(&mut wire)?;
    let wire_decoded = DaemonRpcResponse::decode_binary(&wire)?;
    assert_eq!(wire_decoded, resp);

    let json: serde_json::Value = serde_json::from_str(&wire_decoded.into_payload_json()?)?;
    assert_eq!(json.pointer("/thread_id"), Some(&serde_json::json!("t-1")));
    assert_eq!(
        json.pointer("/goal/status"),
        Some(&serde_json::json!("waiting_tasks"))
    );
    assert_eq!(
        json.pointer("/grounding/0/sources/0/title"),
        Some(&serde_json::json!("Example Doc"))
    );
    Ok(())
}

#[test]
fn snapshot_binary_decoders_reject_corrupt_frames() -> Result<(), Box<dyn std::error::Error>> {
    let boot_bytes = encode_boot_snapshot_ui(&sample_boot_snapshot())?;
    let thread_bytes = encode_thread_snapshot_ui(&sample_thread_snapshot())?;

    assert!(decode_boot_snapshot_ui(&[]).is_err());
    assert!(decode_thread_snapshot_ui(&[]).is_err());

    let mut wrong_boot_ver = boot_bytes.clone();
    if let Some(first) = wrong_boot_ver.first_mut() {
        *first = SNAPSHOT_BIN_VERSION + 1;
    }
    assert!(decode_boot_snapshot_ui(&wrong_boot_ver).is_err());

    let mut wrong_thread_ver = thread_bytes.clone();
    if let Some(first) = wrong_thread_ver.first_mut() {
        *first = SNAPSHOT_BIN_VERSION + 1;
    }
    assert!(decode_thread_snapshot_ui(&wrong_thread_ver).is_err());

    let mut boot_trailing = boot_bytes.clone();
    boot_trailing.push(0xFF);
    assert!(decode_boot_snapshot_ui(&boot_trailing).is_err());

    let mut thread_trailing = thread_bytes.clone();
    thread_trailing.push(0xFF);
    assert!(decode_thread_snapshot_ui(&thread_trailing).is_err());

    if let Some(truncated) = boot_bytes.get(..boot_bytes.len().saturating_sub(1)) {
        assert!(decode_boot_snapshot_ui(truncated).is_err());
    }
    if let Some(truncated) = thread_bytes.get(..thread_bytes.len().saturating_sub(1)) {
        assert!(decode_thread_snapshot_ui(truncated).is_err());
    }
    Ok(())
}
