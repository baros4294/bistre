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
