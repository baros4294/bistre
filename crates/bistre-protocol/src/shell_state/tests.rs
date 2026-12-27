//! Unit tests for the Rust-owned `ShellReducer` and diagnostic parser.

use super::*;

fn sample_providers() -> Vec<ShellProviderInput> {
    vec![
        ShellProviderInput {
            id: "prov_disabled".to_owned(),
            default_model: "disabled-model".to_owned(),
            is_enabled: false,
            is_ready: false,
        },
        ShellProviderInput {
            id: "prov_a".to_owned(),
            default_model: "test-chat-model-a".to_owned(),
            is_enabled: true,
            is_ready: true,
        },
        ShellProviderInput {
            id: "prov_b".to_owned(),
            default_model: "test-chat-model-b".to_owned(),
            is_enabled: true,
            is_ready: true,
        },
    ]
}

fn sample_assistants() -> Vec<ShellAssistantInput> {
    vec![
        ShellAssistantInput {
            id: "asst_default".to_owned(),
            name: "Atelier".to_owned(),
            role_subtitle: "General studio".to_owned(),
            badge_code: "AT".to_owned(),
            default_provider_id: String::new(),
            default_model_id: String::new(),
        },
        ShellAssistantInput {
            id: "asst_code".to_owned(),
            name: "Architect".to_owned(),
            role_subtitle: "Systems design".to_owned(),
            badge_code: "AR".to_owned(),
            default_provider_id: "prov_b".to_owned(),
            default_model_id: "test-code-model".to_owned(),
        },
    ]
}

#[test]
fn resolves_provider_and_model_with_canonical_precedence() {
    let mut r = ShellReducer::new();
    r.dispatch(ShellCommand::SyncCatalog {
        providers: sample_providers(),
        assistants: sample_assistants(),
        default_models: ShellDefaultModelsInput {
            global_provider_id: "prov_a".to_owned(),
            global_model_id: "test-global-model".to_owned(),
        },
        fallback_assistant_id: Some("asst_default".to_owned()),
    });
    let s1 = r.snapshot();
    assert_eq!(s1.active_provider_id.as_deref(), Some("prov_a"));
    assert_eq!(s1.active_model_id, "test-global-model");
    assert_eq!(s1.ready_provider_count, 2);
    assert!(s1.has_configured_provider);

    r.dispatch(ShellCommand::SyncThreads {
        threads: vec![ShellThreadInput {
            id: "t1".to_owned(),
            title: "Build".to_owned(),
            topic: "Rust".to_owned(),
            mode: "plan".to_owned(),
            is_pinned: false,
            updated_at_ms: 100,
            assistant_id: "asst_code".to_owned(),
            provider_id_override: String::new(),
            model_id_override: String::new(),
        }],
        active_thread_id: Some("t1".to_owned()),
        pinned_nodes: Vec::new(),
        partial_thread_spend_micros: None,
        loaded_nodes_spend_micros: 420,
    });
    let s2 = r.snapshot();
    assert_eq!(s2.active_assistant_id, "asst_code");
    assert_eq!(s2.active_provider_id.as_deref(), Some("prov_b"));
    assert_eq!(s2.active_model_id, "test-code-model");
    assert_eq!(s2.active_thread_mode, "plan");
    assert_eq!(s2.active_thread_spend_micros, 420);

    r.dispatch(ShellCommand::UpsertThread {
        thread: ShellThreadInput {
            id: "t1".to_owned(),
            title: "Build".to_owned(),
            topic: "Rust".to_owned(),
            mode: "act".to_owned(),
            is_pinned: true,
            updated_at_ms: 200,
            assistant_id: "asst_code".to_owned(),
            provider_id_override: "prov_disabled".to_owned(),
            model_id_override: "override-model".to_owned(),
        },
        reorder: true,
    });
    let s3 = r.snapshot();
    assert_eq!(s3.active_provider_id.as_deref(), Some("prov_disabled"));
    assert_eq!(s3.active_model_id, "override-model");
}

#[test]
fn sidebar_filter_isolates_changed_slices_and_projects_pinned() {
    let mut r = ShellReducer::new();
    r.dispatch(ShellCommand::SyncCatalog {
        providers: sample_providers(),
        assistants: sample_assistants(),
        default_models: ShellDefaultModelsInput::default(),
        fallback_assistant_id: None,
    });
    r.dispatch(ShellCommand::SyncThreads {
        threads: vec![
            ShellThreadInput {
                id: "t1".to_owned(),
                title: "Design Review".to_owned(),
                topic: "UI".to_owned(),
                mode: "act".to_owned(),
                is_pinned: true,
                updated_at_ms: 10,
                assistant_id: "asst_default".to_owned(),
                provider_id_override: String::new(),
                model_id_override: String::new(),
            },
            ShellThreadInput {
                id: "t2".to_owned(),
                title: "Kernel Audit".to_owned(),
                topic: "Rust".to_owned(),
                mode: "act".to_owned(),
                is_pinned: false,
                updated_at_ms: 20,
                assistant_id: "asst_code".to_owned(),
                provider_id_override: String::new(),
                model_id_override: String::new(),
            },
        ],
        active_thread_id: Some("t1".to_owned()),
        pinned_nodes: vec![
            ShellPinnedNodeInput {
                id: "n1".to_owned(),
                content: "Design token note".to_owned(),
            },
            ShellPinnedNodeInput {
                id: "n2".to_owned(),
                content: "Unrelated note".to_owned(),
            },
        ],
        partial_thread_spend_micros: Some(900),
        loaded_nodes_spend_micros: 100,
    });

    let delta = r.dispatch(ShellCommand::SetSidebarFilter {
        query: "design".to_owned(),
    });
    assert_eq!(delta.changed_slices, SLICE_SIDEBAR | SLICE_SIDEBAR_LIST);
    assert_eq!(delta.snapshot.sidebar.filtered_thread_ids, vec!["t1"]);
    assert_eq!(delta.snapshot.sidebar.pinned_thread_ids, vec!["t1"]);
    assert_eq!(delta.snapshot.sidebar.filtered_pinned_node_ids, vec!["n1"]);
    assert_eq!(
        delta.snapshot.sidebar.filtered_assistant_ids,
        vec!["asst_code"]
    );
    assert_eq!(delta.snapshot.active_thread_spend_micros, 900);

    let noop = r.dispatch(ShellCommand::SetSidebarFilter {
        query: "design".to_owned(),
    });
    assert_eq!(noop.changed_slices, 0);
    assert_eq!(noop.revision, delta.revision);
}

#[test]
fn diagnostic_parsing_and_run_streaming_projection() {
    let (key, detail, reason) = extract_diagnostic_fields(
        "RpcError(diag.provider.rate_limit: retry_in_ms=5000;reason=rpm)",
    );
    assert_eq!(key, "diag.provider.rate_limit");
    assert_eq!(detail.as_deref(), Some("retry_in_ms=5000;reason=rpm"));
    assert_eq!(reason.as_deref(), Some("rpm"));

    let mut r = ShellReducer::new();
    r.dispatch(ShellCommand::SetBootState {
        boot_state: ShellBootState::Ready,
        safe_mode: Some(false),
        low_memory_mode: Some(false),
    });
    r.dispatch(ShellCommand::SyncCatalog {
        providers: sample_providers(),
        assistants: sample_assistants(),
        default_models: ShellDefaultModelsInput::default(),
        fallback_assistant_id: None,
    });
    r.dispatch(ShellCommand::SetActiveThread {
        thread_id: Some("t1".to_owned()),
        switching: false,
    });
    let delta = r.dispatch(ShellCommand::SyncRuns {
        runs: vec![
            ShellRunInput {
                thread_id: "t1".to_owned(),
                is_active: true,
                is_subagent: false,
            },
            ShellRunInput {
                thread_id: "t2".to_owned(),
                is_active: true,
                is_subagent: false,
            },
            ShellRunInput {
                thread_id: "t3".to_owned(),
                is_active: true,
                is_subagent: true,
            },
        ],
        pending_start_thread_ids: vec!["t4".to_owned()],
        unread_done_thread_ids: vec!["t5".to_owned()],
        pending_steering_count: 2,
        event_stream_disconnected: false,
    });
    assert!(delta.snapshot.banner.is_active_thread_streaming);
    assert_eq!(delta.snapshot.banner.background_streaming_count, 2);
    assert_eq!(delta.snapshot.banner.active_run_count, 3);
    assert!(delta.snapshot.composer.can_submit);
    assert_eq!(delta.snapshot.composer.pending_steering_count, 2);
}

#[test]
fn diagnostic_lifecycle_appearance_diff_and_unicode_sidebar_filter() {
    let mut r = ShellReducer::new();
    r.dispatch(ShellCommand::SyncThreads {
        threads: vec![ShellThreadInput {
            id: "t1".to_owned(),
            title: "Café Notes".to_owned(),
            topic: "Rust".to_owned(),
            mode: "act".to_owned(),
            is_pinned: false,
            updated_at_ms: 10,
            assistant_id: "asst_default".to_owned(),
            provider_id_override: String::new(),
            model_id_override: String::new(),
        }],
        active_thread_id: Some("t1".to_owned()),
        pinned_nodes: Vec::new(),
        partial_thread_spend_micros: None,
        loaded_nodes_spend_micros: 0,
    });

    let matched = r.dispatch(ShellCommand::SetSidebarFilter {
        query: "CAFÉ".to_owned(),
    });
    assert_eq!(
        matched.snapshot.sidebar.filtered_thread_ids,
        Vec::<String>::new()
    );

    let matched_utf8 = r.dispatch(ShellCommand::SetSidebarFilter {
        query: "café".to_owned(),
    });
    assert_eq!(
        matched_utf8.snapshot.sidebar.filtered_thread_ids,
        vec!["t1"]
    );

    let too_long = r.dispatch(ShellCommand::SetSidebarFilter {
        query: "café notes extended query".to_owned(),
    });
    assert_eq!(
        too_long.snapshot.sidebar.filtered_thread_ids,
        Vec::<String>::new()
    );

    let set_diag = r.dispatch(ShellCommand::SetDiagnostic {
        scope: ShellDiagnosticScope::Thread,
        thread_id: None,
        raw_error: "diag.provider.timeout".to_owned(),
        explicit_detail: Some("attempt=2;reason=deadline".to_owned()),
        explicit_reason: None,
    });
    let diag = set_diag.snapshot.banner.active_diagnostic.as_ref();
    assert_eq!(
        diag.map(|d| d.diagnostic_key.as_str()),
        Some("diag.provider.timeout")
    );
    assert_eq!(diag.and_then(|d| d.reason.as_deref()), Some("deadline"));

    let cleared = r.dispatch(ShellCommand::ClearDiagnostic {
        scope: ShellDiagnosticScope::Thread,
        thread_id: None,
    });
    assert!(cleared.snapshot.banner.active_diagnostic.is_none());

    let theme_delta = r.dispatch(ShellCommand::SyncSettings {
        settings: ShellSettingsInput {
            theme: "night".to_owned(),
            sidebar_open: true,
            ..ShellSettingsInput::default()
        },
        system_is_dark: true,
    });
    assert_ne!(theme_delta.changed_slices & SLICE_APPEARANCE, 0);
}

#[test]
fn binary_shell_command_roundtrips_all_ui_local_commands_and_rejects_corrupt()
-> Result<(), Box<dyn std::error::Error>> {
    let commands = vec![
        ShellCommand::SetActiveThread {
            thread_id: Some("t1".to_owned()),
            switching: true,
        },
        ShellCommand::SetSwitchingThread { switching: false },
        ShellCommand::SetBootState {
            boot_state: ShellBootState::Ready,
            safe_mode: Some(false),
            low_memory_mode: Some(true),
        },
        ShellCommand::SetCrashReport {
            report: Some("crash".to_owned()),
        },
        ShellCommand::SetDiagnostic {
            scope: ShellDiagnosticScope::Settings,
            thread_id: Some("t1".to_owned()),
            raw_error: "diag.provider.timeout".to_owned(),
            explicit_detail: Some("attempt=1".to_owned()),
            explicit_reason: None,
        },
        ShellCommand::ClearDiagnostic {
            scope: ShellDiagnosticScope::Global,
            thread_id: None,
        },
        ShellCommand::SetBackoff {
            thread_id: "t1".to_owned(),
            retry_at_ms: Some(1_700_000_000_000),
            attempt: Some(2),
            reason_detail: Some("rpm".to_owned()),
        },
        ShellCommand::ClearBackoff {
            thread_id: "t1".to_owned(),
        },
        ShellCommand::SetSidebarFilter {
            query: "design".to_owned(),
        },
        ShellCommand::SetSidebarTab {
            tab: ShellSidebarTab::Assistant,
        },
        ShellCommand::SetSidebarOpen { open: false },
        ShellCommand::SetChromePanel {
            settings_open: Some(true),
            settings_opened_explicitly: Some(true),
            settings_tab: Some("providers".to_owned()),
            workbench_open: None,
            workbench_tab: None,
            search_panel_open: Some(false),
            global_search_open: None,
            command_palette_open: Some(true),
            pinned_panel_open: None,
            rewind_menu_open: Some(false),
        },
        ShellCommand::SetModelCapabilities {
            capabilities: ShellModelCapabilityInput {
                provider_id: "prov_a".to_owned(),
                model_id: "test-model".to_owned(),
                context_limit: Some(128_000),
                supports_vision: true,
                supports_tools: true,
                supports_thinking: false,
            },
        },
        ShellCommand::ClearThreadData {
            thread_id: "t1".to_owned(),
        },
    ];

    for cmd in &commands {
        let bytes = encode_shell_command(cmd)?;
        let decoded = decode_shell_command(&bytes)?;
        assert_eq!(format!("{cmd:?}"), format!("{decoded:?}"));
    }
    assert!(decode_shell_command(&[]).is_err());
    assert!(decode_shell_command(&[99, 1]).is_err());
    assert!(decode_shell_command(&[1, 250]).is_err());
    Ok(())
}

#[test]
fn hydrate_boot_and_thread_snapshots_directly() {
    use crate::{
        AppHealthSnapshot, AppSettings, BootSnapshot, DefaultModelsPrefs, DiagnosticKey,
        NodeRecord, NodeRole, ProviderDialect, ProviderProfile, RenderProjection, RenderRow,
        RenderRowKind, RenderRowRole, RenderRowStyle, RenderTurnPayload, RenderTurnUsage,
        ThreadMode, ThreadSnapshot, ThreadSummary, UiPrefsRecord, VaultState,
    };

    let proj = RenderProjection {
        schema_version: 1,
        thread_id: "t1".to_owned(),
        rows: vec![RenderRow {
            key: "node:n1".to_owned(),
            kind: RenderRowKind::AssistantTurn,
            node_id: Some("n1".to_owned()),
            parent_id: None,
            node_index: Some(0),
            covered_node_ids: vec!["n1".to_owned()],
            role: RenderRowRole::Assistant,
            created_at_ms: 10,
            title: None,
            body: "Hello".to_owned(),
            badges: Vec::new(),
            context_chips: Vec::new(),
            attachments: Vec::new(),
            provider_meta_json: None,
            actions: Vec::new(),
            style: RenderRowStyle::default(),
            branch_pager: None,
            turn: Some(RenderTurnPayload {
                usage: Some(RenderTurnUsage {
                    cost_micros: 550,
                    cost_known: true,
                    ..RenderTurnUsage::default()
                }),
                ..RenderTurnPayload::default()
            }),
            ask_user: None,
            plan_approval: None,
            branch_fold: None,
        }],
        visible_node_count: 1,
        nav_turn_count: 1,
        committed_tool_call_ids: Vec::new(),
        trailing_live_steps: Vec::new(),
        trailing_duration_ms: 0,
        trailing_has_signature: false,
        has_earlier: false,
        oldest_node_id: Some("n1".to_owned()),
    };
    let boot = BootSnapshot {
        health: AppHealthSnapshot {
            core_version: "2.8.0".into(),
            schema_version: 1,
            wal_mode_active: true,
            thread_count: 1,
            node_count: 1,
            active_runs: 0,
            status_key: DiagnosticKey::Ok,
            vault_state: VaultState::Unlocked,
            vault_detail: None,
        },
        settings: AppSettings::default(),
        providers: vec![ProviderProfile {
            id: "prov_a".into(),
            name: "OpenAI".into(),
            dialect: ProviderDialect::OpenAi,
            base_url: "https://api.openai.com/v1".into(),
            default_model: "gpt-4o".into(),
            key_hint: "sk-...1".into(),
            has_api_key: true,
            is_enabled: true,
            is_builtin: true,
            use_server_state_cache: false,
            icon_slug: "openai".into(),
            custom_icon_path: String::new(),
            created_at_ms: 0,
            updated_at_ms: 0,
        }],
        assistants: Vec::new(),
        threads: vec![ThreadSummary {
            id: "t1".into(),
            workspace_id: "w1".into(),
            title: "Design".into(),
            topic: "UI".into(),
            mode: ThreadMode::Plan,
            assistant_id: String::new(),
            is_pinned: true,
            active_head_node_id: Some("n1".into()),
            provider_id_override: None,
            model_id_override: None,
            system_prompt_override: None,
            temperature_milli: None,
            max_output_tokens: None,
            top_p_milli: None,
            created_at_ms: 10,
            updated_at_ms: 20,
        }],
        ui_prefs: UiPrefsRecord::default(),
        default_models: DefaultModelsPrefs::default(),
        active_thread_id: Some("t1".into()),
        active_nodes: Vec::new(),
        active_has_earlier_nodes: false,
        active_thread_spend_micros: None,
        active_pending_steering: Vec::new(),
        active_context_start_pin: None,
        active_checkpoints: Vec::new(),
        active_draft: None,
        active_render_projection: Some(proj.clone()),
        active_history_rev: 1,
        active_pinned_node_ids: vec!["n1".into()],
        active_pinned_nodes: vec![NodeRecord {
            id: "n1".into(),
            thread_id: "t1".into(),
            parent_id: None,
            role: NodeRole::Assistant,
            content: "Hello".into(),
            provider_meta_json: None,
            created_at_ms: 10,
        }],
        active_reply_prefill: None,
        active_spend_limit_micros: None,
        active_excluded_node_ids: Vec::new(),
        active_persistent_override: None,
        active_todos: Vec::new(),
        active_background_tasks: Vec::new(),
        active_goal: None,
        event_cursor: 0,
    };

    let mut r = ShellReducer::new();
    let boot_delta = r.hydrate_boot_snapshot(&boot);
    assert!(boot_delta.snapshot.has_configured_provider);
    assert_eq!(boot_delta.snapshot.active_thread_id.as_deref(), Some("t1"));
    assert_eq!(boot_delta.snapshot.active_thread_mode, "plan");
    assert_eq!(boot_delta.snapshot.active_thread_spend_micros, 550);
    assert_eq!(
        boot_delta.snapshot.sidebar.filtered_pinned_node_ids,
        vec!["n1"]
    );

    let thread_snap = ThreadSnapshot {
        thread_id: "t1".into(),
        nodes: Vec::new(),
        has_earlier_nodes: false,
        thread_spend_micros: Some(900),
        history_rev: 2,
        pending_steering: Vec::new(),
        context_start_pin: None,
        checkpoints: Vec::new(),
        draft: None,
        pinned_node_ids: Vec::new(),
        pinned_nodes: Vec::new(),
        reply_prefill: String::new(),
        spend_limit_micros: None,
        excluded_node_ids: Vec::new(),
        goal: None,
        persistent_override: None,
        grounding: Vec::new(),
        todos: Vec::new(),
        chat_files: Vec::new(),
        background_tasks: Vec::new(),
        render_projection: proj,
        thread_summary: None,
        tree_outline: None,
        search_hits: None,
    };
    let thread_delta = r.hydrate_thread_snapshot(&thread_snap);
    assert_eq!(thread_delta.snapshot.active_thread_spend_micros, 900);
}
