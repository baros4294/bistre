//! Binary wire roundtrip tests for `DisplayFrame`, `RenderProjection`, and `SettingsProjection`.

use std::collections::BTreeMap;

use bistre_protocol::{
    ActionItemInput, ActionQueryRequest, ActionSourceKind, ActionTriggerKind, AppSettings,
    BranchCompareRequest, BranchSiblingInput, NodeRecord, NodeRole, RenderProjectionInput,
    RenderProjectionRequest, SettingId, SettingMutation, SettingMutationResult, SettingValue,
    ShellBootState, ShellCommand, ShellDiagnosticScope, ShellModelCapabilityInput,
    ShellProviderInput, ShellReducer, ShellSidebarTab, UiPrefsRecord,
    apply_setting_mutation_in_memory, decode_action_query_request, decode_action_stream_projection,
    decode_action_trigger_route, decode_branch_compare_frame, decode_branch_compare_request,
    decode_diff_display_frame, decode_render_projection, decode_setting_mutation_result,
    decode_settings_projection, decode_shell_state_delta, decode_shell_state_snapshot,
    encode_action_query_request, encode_action_stream_projection, encode_action_trigger_route,
    encode_branch_compare_frame, encode_branch_compare_request, encode_diff_display_frame,
    encode_render_projection, encode_setting_mutation_result, encode_settings_projection,
    encode_shell_state_delta, encode_shell_state_snapshot, parse_action_trigger,
    project_branch_compare, project_diff_frame, project_settings, project_thread_render_rows,
    query_action_stream,
};

#[cfg(feature = "markdown")]
use bistre_protocol::{
    StreamFrameProjector, decode_display_frame, decode_display_frame_delta, encode_display_frame,
    encode_display_frame_delta, project_markdown_display_frame,
};

#[cfg(feature = "markdown")]
#[test]
fn display_frame_and_delta_binary_roundtrip() -> Result<(), Box<dyn std::error::Error>> {
    let md = "# Heading\n\nHello **bold** *italic* `code` [link](https://example.com) $x^2$\n\n\
              > [!NOTE]\n> Callout text\n\n\
              | Col A | Col B |\n| :--- | ---: |\n| 1 | 2 |\n\n\
              ```rust\nfn main() {}\n```\n\n- item 1\n- [x] item 2\n";
    let frame = project_markdown_display_frame(md, false);
    let encoded = encode_display_frame(&frame)?;
    let decoded = decode_display_frame(&encoded)?;
    assert_eq!(decoded, frame);
    assert!(decoded.blocks.len() >= 5);

    let mut projector = StreamFrameProjector::new();
    let d1 = projector.push_delta("Paragraph one.\n\n");
    let d1_dec = decode_display_frame_delta(&encode_display_frame_delta(&d1)?)?;
    assert_eq!(d1_dec, d1);
    let d2 = projector.push_delta("Paragraph two.");
    let d2_dec = decode_display_frame_delta(&encode_display_frame_delta(&d2)?)?;
    assert_eq!(d2_dec, d2);
    Ok(())
}

#[test]
fn diff_display_frame_binary_roundtrip() -> Result<(), Box<dyn std::error::Error>> {
    let diff =
        "--- a/foo.rs\n+++ b/foo.rs\n@@ -1,3 +1,3 @@\n fn a() {}\n-let x = 1;\n+let x = 2;\n";
    let frame = project_diff_frame(diff);
    let encoded = encode_diff_display_frame(&frame)?;
    let decoded = decode_diff_display_frame(&encoded)?;
    assert_eq!(decoded, frame);
    assert_eq!(decoded.added, 1);
    assert_eq!(decoded.removed, 1);
    Ok(())
}

#[test]
fn render_projection_binary_roundtrip_preserves_branch_pager_siblings()
-> Result<(), Box<dyn std::error::Error>> {
    let mk_node =
        |id: &str, parent_id: Option<&str>, role: NodeRole, content: &str, ts: i64| NodeRecord {
            id: id.to_owned(),
            thread_id: "t-bin".to_owned(),
            parent_id: parent_id.map(str::to_owned),
            role,
            content: content.to_owned(),
            provider_meta_json: None,
            created_at_ms: ts,
        };
    let nodes = vec![
        mk_node("n-1", None, NodeRole::User, "First question", 1000),
        mk_node(
            "n-2a",
            Some("n-1"),
            NodeRole::Assistant,
            "Branch A reply",
            2000,
        ),
        mk_node(
            "n-2b",
            Some("n-1"),
            NodeRole::Assistant,
            "Branch B reply",
            3000,
        ),
    ];
    let req = RenderProjectionRequest {
        thread_id: "t-bin".to_owned(),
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
    let proj = project_thread_render_rows(&RenderProjectionInput {
        request: &req,
        nodes: &nodes,
        branch_folds: &[],
        excluded_node_ids: &[],
        pinned_context_node_id: None,
        pinned_reply_ids: &[],
        has_earlier: true,
    });
    let encoded = encode_render_projection(&proj)?;
    let decoded = decode_render_projection(&encoded)?;
    assert_eq!(decoded, proj);
    let pager = decoded
        .rows
        .iter()
        .find_map(|r| r.branch_pager.as_ref())
        .ok_or("expected branch pager on assistant row")?;
    assert_eq!(pager.total, 2);
    assert_eq!(
        pager.sibling_ids,
        vec!["n-2a".to_owned(), "n-2b".to_owned()]
    );
    Ok(())
}

#[test]
fn settings_projection_and_mutation_binary_roundtrip() -> Result<(), Box<dyn std::error::Error>> {
    let settings = AppSettings::default();
    let ui_prefs = UiPrefsRecord::default();
    let proj = project_settings(&settings, &ui_prefs);
    let decoded_proj = decode_settings_projection(&encode_settings_projection(&proj)?)?;
    assert_eq!(decoded_proj, proj);
    assert_ne!(decoded_proj.sections.len(), 0);

    let mut next_settings = settings.clone();
    let mut next_ui = ui_prefs.clone();
    apply_setting_mutation_in_memory(
        &mut next_settings,
        &mut next_ui,
        &SettingMutation {
            id: SettingId::ShowUserAvatar,
            value: SettingValue::Bool(!ui_prefs.show_user_avatar),
        },
    )?;
    let next_proj = project_settings(&next_settings, &next_ui);
    let res = SettingMutationResult {
        settings: next_settings,
        ui_prefs_json: serde_json::to_string(&next_ui)?,
        projection: next_proj,
    };
    let decoded_res = decode_setting_mutation_result(&encode_setting_mutation_result(&res)?)?;
    assert_eq!(decoded_res, res);
    assert_eq!(decoded_res.settings.theme, res.settings.theme);
    Ok(())
}

#[test]
fn shell_state_snapshot_and_delta_binary_roundtrip() -> Result<(), Box<dyn std::error::Error>> {
    let mut reducer = ShellReducer::new();
    reducer.dispatch(ShellCommand::SyncCatalog {
        providers: vec![ShellProviderInput {
            id: "prov-a".to_owned(),
            default_model: "test-chat-model".to_owned(),
            is_enabled: true,
            is_ready: true,
        }],
        assistants: Vec::new(),
        default_models: bistre_protocol::ShellDefaultModelsInput::default(),
        fallback_assistant_id: Some("asst-1".to_owned()),
    });
    reducer.dispatch(ShellCommand::SetBootState {
        boot_state: ShellBootState::Ready,
        safe_mode: Some(true),
        low_memory_mode: Some(false),
    });
    reducer.dispatch(ShellCommand::SetSidebarTab {
        tab: ShellSidebarTab::Assistant,
    });
    reducer.dispatch(ShellCommand::SetModelCapabilities {
        capabilities: ShellModelCapabilityInput {
            provider_id: "prov-a".to_owned(),
            model_id: "test-chat-model".to_owned(),
            context_limit: Some(64_000),
            supports_vision: true,
            supports_tools: true,
            supports_thinking: true,
        },
    });
    reducer.dispatch(ShellCommand::SetDiagnostic {
        scope: ShellDiagnosticScope::Global,
        thread_id: None,
        raw_error: "diag.provider.auth_failed: reason=bad_key".to_owned(),
        explicit_detail: Some("detail-1".to_owned()),
        explicit_reason: Some("bad_key".to_owned()),
    });
    reducer.dispatch(ShellCommand::SetCrashReport {
        report: Some("crash-trace".to_owned()),
    });
    reducer.dispatch(ShellCommand::SetActiveThread {
        thread_id: Some("t-1".to_owned()),
        switching: false,
    });
    let delta = reducer.dispatch(ShellCommand::SetBackoff {
        thread_id: "t-1".to_owned(),
        retry_at_ms: Some(1_700_000_000_000),
        attempt: Some(2),
        reason_detail: Some("rate_limit".to_owned()),
    });

    let snap = reducer.snapshot();
    let decoded_snap = decode_shell_state_snapshot(&encode_shell_state_snapshot(&snap)?)?;
    assert_eq!(decoded_snap, snap);

    let decoded_delta = decode_shell_state_delta(&encode_shell_state_delta(&delta)?)?;
    assert_eq!(decoded_delta, delta);
    assert_eq!(
        decoded_delta
            .snapshot
            .banner
            .active_backoff
            .as_ref()
            .and_then(|b| b.attempt),
        Some(2)
    );
    Ok(())
}

#[test]
fn action_stream_binary_roundtrip() -> Result<(), Box<dyn std::error::Error>> {
    let route = parse_action_trigger("check @file:src/lib.rs");
    let decoded_route = decode_action_trigger_route(&encode_action_trigger_route(&route)?)?;
    assert_eq!(decoded_route, route);

    let req = ActionQueryRequest {
        trigger: ActionTriggerKind::Slash,
        query: "comp".to_owned(),
        raw_input: Some("  /comp".to_owned()),
        limit: 32,
        items: vec![
            ActionItemInput {
                id: "cmd-compare".to_owned(),
                trigger: ActionTriggerKind::Slash,
                source: ActionSourceKind::SlashCommand,
                command_text: "/compare".to_owned(),
                label: "Compare Branches".to_owned(),
                description: "Inspect sibling DAG branches".to_owned(),
                section: "Branching".to_owned(),
                badge: "DAG".to_owned(),
                shortcut: "Ctrl+Shift+B".to_owned(),
                keywords: vec!["diff".to_owned(), "fork".to_owned()],
                usage_count: 7,
                recency_ms: -42,
                is_key_combo: true,
                icon_key: "git_compare".to_owned(),
            },
            ActionItemInput {
                id: "cmd-clear".to_owned(),
                trigger: ActionTriggerKind::Palette,
                source: ActionSourceKind::BuiltinCommand,
                command_text: "/clear".to_owned(),
                label: "Clear".to_owned(),
                description: String::new(),
                section: String::new(),
                badge: String::new(),
                shortcut: String::new(),
                keywords: Vec::new(),
                usage_count: 0,
                recency_ms: 1_700_000_000_000,
                is_key_combo: false,
                icon_key: String::new(),
            },
        ],
    };
    let decoded_req = decode_action_query_request(&encode_action_query_request(&req)?)?;
    assert_eq!(decoded_req, req);

    let proj = query_action_stream(&req);
    let decoded_proj = decode_action_stream_projection(&encode_action_stream_projection(&proj)?)?;
    assert_eq!(decoded_proj, proj);
    assert_eq!(decoded_proj.total_matches, 1);
    Ok(())
}

#[test]
fn branch_compare_binary_roundtrip() -> Result<(), Box<dyn std::error::Error>> {
    let req = BranchCompareRequest {
        parent_key: "u-root".to_owned(),
        active_index: 1,
        compare_index: Some(0),
        siblings: vec![
            BranchSiblingInput {
                id: "b-1".to_owned(),
                role: "assistant".to_owned(),
                model_id: "test-chat-model".to_owned(),
                content: "Line one\nLine two\n".to_owned(),
                created_at_ms: 1_700_000_000_100,
                descendant_count: 2,
                input_tokens: 120,
                output_tokens: 45,
            },
            BranchSiblingInput {
                id: "b-2".to_owned(),
                role: "assistant".to_owned(),
                model_id: "test-chat-model".to_owned(),
                content: "Line one\nLine three\nLine four\n".to_owned(),
                created_at_ms: 1_700_000_000_200,
                descendant_count: 4,
                input_tokens: 150,
                output_tokens: 90,
            },
        ],
    };
    let decoded_req = decode_branch_compare_request(&encode_branch_compare_request(&req)?)?;
    assert_eq!(decoded_req, req);

    let frame = project_branch_compare(&req);
    let decoded_frame = decode_branch_compare_frame(&encode_branch_compare_frame(&frame)?)?;
    assert_eq!(decoded_frame, frame);
    assert_eq!(decoded_frame.word_delta, -2);
    assert_eq!(
        decoded_frame.siblings.first().map(|s| s.created_at_ms),
        Some(1_700_000_000_100)
    );
    assert_eq!(decoded_frame.diff_rows.len(), 4);

    let many_req = BranchCompareRequest {
        parent_key: "u-many".to_owned(),
        active_index: 70,
        compare_index: Some(5),
        siblings: (0..72)
            .map(|i| BranchSiblingInput {
                id: format!("b-{i}"),
                role: "assistant".to_owned(),
                model_id: "test-chat-model".to_owned(),
                content: format!("Sibling {i}\n"),
                created_at_ms: 1_700_000_000_000 + i64::from(i),
                descendant_count: 1,
                input_tokens: 10,
                output_tokens: 10,
            })
            .collect(),
    };
    let decoded_many = decode_branch_compare_request(&encode_branch_compare_request(&many_req)?)?;
    assert_eq!(decoded_many.siblings.len(), 72);
    let many_frame = project_branch_compare(&many_req);
    let decoded_many_frame =
        decode_branch_compare_frame(&encode_branch_compare_frame(&many_frame)?)?;
    assert_eq!(decoded_many_frame.siblings.len(), 72);
    Ok(())
}

#[test]
fn action_stream_and_branch_compare_malformed_inputs_fail_closed()
-> Result<(), Box<dyn std::error::Error>> {
    let route_bytes = encode_action_trigger_route(&parse_action_trigger("/comp"))?;
    let mut route_trailing = route_bytes.clone();
    route_trailing.push(0);
    let route_trunc = route_bytes
        .get(..route_bytes.len().saturating_sub(1))
        .ok_or("route_bytes non-empty")?;
    assert!(decode_action_trigger_route(&[]).is_err());
    assert!(decode_action_trigger_route(&[2, 0]).is_err());
    assert!(decode_action_trigger_route(route_trunc).is_err());
    assert!(decode_action_trigger_route(&route_trailing).is_err());
    assert!(decode_action_trigger_route(&[1, 99, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]).is_err());

    let empty_req = ActionQueryRequest {
        trigger: ActionTriggerKind::Palette,
        query: String::new(),
        raw_input: None,
        limit: 10,
        items: Vec::new(),
    };
    let req_bytes = encode_action_query_request(&empty_req)?;
    let mut req_trailing = req_bytes.clone();
    req_trailing.push(1);
    let req_trunc = req_bytes
        .get(..req_bytes.len().saturating_sub(1))
        .ok_or("req_bytes non-empty")?;
    assert!(decode_action_query_request(&[]).is_err());
    assert!(decode_action_query_request(req_trunc).is_err());
    assert!(decode_action_query_request(&req_trailing).is_err());
    assert!(decode_action_stream_projection(&[1, 1, 0, 0, 0, 99]).is_err());

    let cmp_req = BranchCompareRequest {
        parent_key: "u1".to_owned(),
        active_index: 0,
        compare_index: None,
        siblings: Vec::new(),
    };
    let cmp_bytes = encode_branch_compare_request(&cmp_req)?;
    let mut cmp_trailing = cmp_bytes.clone();
    cmp_trailing.push(0);
    let cmp_trunc = cmp_bytes
        .get(..cmp_bytes.len().saturating_sub(1))
        .ok_or("cmp_bytes non-empty")?;
    assert!(decode_branch_compare_request(&[]).is_err());
    assert!(decode_branch_compare_request(&[1, 0, 0, 0, 0]).is_err());
    assert!(decode_branch_compare_request(cmp_trunc).is_err());
    assert!(decode_branch_compare_request(&cmp_trailing).is_err());
    assert!(decode_branch_compare_frame(&[1, 1, 0, 0, 0]).is_err());
    assert!(decode_branch_compare_frame(&[99, 2, 0, 0, 0]).is_err());
    Ok(())
}

#[test]
fn unfold_branch_binary_roundtrip_and_malformed_fail_closed()
-> Result<(), Box<dyn std::error::Error>> {
    let nodes = vec![
        NodeRecord {
            id: "n-1".to_owned(),
            thread_id: "t-unfold".to_owned(),
            parent_id: None,
            role: NodeRole::User,
            content: "Earlier prompt".to_owned(),
            provider_meta_json: None,
            created_at_ms: 100,
        },
        NodeRecord {
            id: "n-2".to_owned(),
            thread_id: "t-unfold".to_owned(),
            parent_id: Some("n-1".to_owned()),
            role: NodeRole::Assistant,
            content: "Earlier reply".to_owned(),
            provider_meta_json: Some(r#"{"truncated":true}"#.to_owned()),
            created_at_ms: 200,
        },
    ];
    let req = RenderProjectionRequest {
        thread_id: "t-unfold".to_owned(),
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
    let proj = project_thread_render_rows(&RenderProjectionInput {
        request: &req,
        nodes: &nodes,
        branch_folds: &[],
        excluded_node_ids: &[],
        pinned_context_node_id: None,
        pinned_reply_ids: &[],
        has_earlier: false,
    });
    let resp = bistre_protocol::UnfoldBranchResponse {
        thread_id: "t-unfold".to_owned(),
        folded_branch_head: "n-2".to_owned(),
        fold_node_id: Some("fold-1".to_owned()),
        nodes,
        rows: proj.rows,
    };
    let encoded = bistre_protocol::encode_unfold_branch_response(&resp)?;
    let decoded = bistre_protocol::decode_unfold_branch_response(&encoded)?;
    let mut expected = resp;
    for row in &mut expected.rows {
        row.badges.clear();
    }
    assert_eq!(decoded, expected);

    let mut bad_ver = encoded.clone();
    if let Some(first) = bad_ver.first_mut() {
        *first = 99;
    }
    let mut trailing = encoded.clone();
    trailing.push(0xAA);
    let trunc = encoded
        .get(..encoded.len().saturating_sub(1))
        .ok_or("encoded non-empty")?;
    assert!(bistre_protocol::decode_unfold_branch_response(&[]).is_err());
    assert!(bistre_protocol::decode_unfold_branch_response(&bad_ver).is_err());
    assert!(bistre_protocol::decode_unfold_branch_response(trunc).is_err());
    assert!(bistre_protocol::decode_unfold_branch_response(&trailing).is_err());
    Ok(())
}
