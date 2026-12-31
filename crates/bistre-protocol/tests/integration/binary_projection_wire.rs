//! Binary wire roundtrip tests for `DisplayFrame`, `RenderProjection`, and `SettingsProjection`.

use std::collections::BTreeMap;

use bistre_protocol::{
    ActionItemInput, ActionQueryRequest, ActionSourceKind, ActionTriggerKind, AppSettings,
    BranchCompareRequest, BranchSiblingInput, NodeRecord, NodeRole, RenderProjectionInput,
    RenderProjectionRequest, SettingId, SettingMutation, SettingMutationResult, SettingValue,
    TrustPreset, UiPrefsRecord, UnattendedPolicy, apply_setting_mutation_in_memory,
    decode_action_query_request, decode_action_stream_projection, decode_action_trigger_route,
    decode_branch_compare_frame, decode_branch_compare_request, decode_diff_display_frame,
    decode_render_projection, decode_setting_mutation_result, decode_settings_projection,
    encode_action_query_request, encode_action_stream_projection, encode_action_trigger_route,
    encode_branch_compare_frame, encode_branch_compare_request, encode_diff_display_frame,
    encode_render_projection, encode_setting_mutation_result, encode_settings_projection,
    parse_action_trigger, project_branch_compare, project_diff_frame, project_settings,
    project_thread_render_rows, query_action_stream,
};

#[cfg(feature = "markdown")]
use bistre_protocol::{
    StreamFrameProjector, decode_display_frame, decode_display_frame_delta, encode_display_frame,
    encode_display_frame_delta, encode_display_frame_delta_into, project_markdown_display_frame,
};

#[cfg(feature = "markdown")]
#[test]
fn display_frame_delta_binary_roundtrip() -> Result<(), Box<dyn std::error::Error>> {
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
    let d1_bytes = encode_display_frame_delta(&d1)?;
    let d1_dec = decode_display_frame_delta(&d1_bytes)?;
    assert_eq!(d1_dec, d1);
    let mut scratch = Vec::with_capacity(512);
    let ptr_before = scratch.as_ptr();
    encode_display_frame_delta_into(&d1, &mut scratch)?;
    assert_eq!(scratch, d1_bytes);
    let d2 = projector.push_delta("Paragraph two.");
    let d2_bytes = encode_display_frame_delta(&d2)?;
    let d2_dec = decode_display_frame_delta(&d2_bytes)?;
    assert_eq!(d2_dec, d2);
    encode_display_frame_delta_into(&d2, &mut scratch)?;
    assert_eq!(scratch, d2_bytes);
    assert_eq!(scratch.as_ptr(), ptr_before);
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
fn render_projection_binary_roundtrip_preserves_branch_pager()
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
fn settings_projection_mutation_binary_roundtrip() -> Result<(), Box<dyn std::error::Error>> {
    let settings = AppSettings::default();
    let ui_prefs = UiPrefsRecord::default();
    let proj = project_settings(&settings, &ui_prefs);
    let decoded_proj = decode_settings_projection(&encode_settings_projection(&proj)?)?;
    assert_eq!(decoded_proj, proj);
    assert_ne!(decoded_proj.sections.len(), 0);

    let mut next_settings = AppSettings {
        trust_preset: TrustPreset::GuidedCraft,
        unattended_policy: UnattendedPolicy::SandboxWorktreeAuto,
        ..settings
    };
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
        settings: next_settings.clone(),
        ui_prefs_json: serde_json::to_string(&next_ui)?,
        projection: next_proj,
    };
    let encoded_settings = bistre_protocol::encode_settings(&next_settings)?;
    let encoded_res = encode_setting_mutation_result(&res)?;
    assert_eq!(
        encoded_res.get(1..1 + encoded_settings.len()),
        Some(encoded_settings.as_slice())
    );
    let decoded_res = decode_setting_mutation_result(&encoded_res)?;
    assert_eq!(decoded_res, res);
    assert_eq!(decoded_res.settings.trust_preset, TrustPreset::GuidedCraft);
    assert_eq!(
        decoded_res.settings.unattended_policy,
        UnattendedPolicy::SandboxWorktreeAuto
    );
    Ok(())
}

#[test]
fn action_stream_binary_roundtrip() -> Result<(), Box<dyn std::error::Error>> {
    let route = parse_action_trigger("check @file:báo_cáo.rs trailing", Some(22));
    let decoded_route = decode_action_trigger_route(&encode_action_trigger_route(&route)?)?;
    assert_eq!(decoded_route, route);
    assert_eq!(decoded_route.replace_start, 6);
    assert_eq!(decoded_route.replace_end, 22);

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
fn action_stream_branch_compare_malformed_inputs_fail_closed()
-> Result<(), Box<dyn std::error::Error>> {
    let route_bytes = encode_action_trigger_route(&parse_action_trigger("/comp", None))?;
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
fn unfold_branch_binary_roundtrip_malformed_fail_closed() -> Result<(), Box<dyn std::error::Error>>
{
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

#[test]
fn binary_settings_ipc_reject_invalid_enum_wire_values() -> Result<(), Box<dyn std::error::Error>> {
    use bistre_protocol::binary_ipc::BinaryIpcFrame;
    use bistre_protocol::{
        ChoicePresentation, ControlSpec, DaemonEventFrame, EngineEvent, SettingPlatform,
        SettingRow, SettingSection, SettingTabId, SettingsProjection, ToolRiskTier, TrustPreset,
        UnattendedPolicy,
    };

    // 1. Invalid SettingPlatform byte in SettingsProjection must fail closed.
    let proj = SettingsProjection {
        schema_version: 1,
        sections: vec![SettingSection {
            id: "sec".to_owned(),
            tab: SettingTabId::Appearance,
            title_key: "t".to_owned(),
            rows: vec![SettingRow {
                id: SettingId::Locale,
                anchor_key: "a".to_owned(),
                tab: SettingTabId::Appearance,
                section_id: "sec".to_owned(),
                label_key: "l".to_owned(),
                description_key: None,
                platform: SettingPlatform::Desktop,
                control: ControlSpec::SegmentedChoice {
                    value: "dark".to_owned(),
                    choices: Vec::new(),
                    presentation: ChoicePresentation::Dropdown,
                },
                slash_verb: None,
            }],
        }],
    };
    let encoded_proj = encode_settings_projection(&proj)?;
    // Corrupt the SettingPlatform byte (right before ControlSpec tag `1`, value len `4`, "dark").
    let control_needle = [1_u8, 4, 0, 0, 0, b'd', b'a', b'r', b'k'];
    let ctrl_pos = encoded_proj
        .windows(control_needle.len())
        .position(|w| w == control_needle)
        .ok_or("control needle not found")?;
    let mut bad_platform = encoded_proj.clone();
    *bad_platform
        .get_mut(ctrl_pos - 1)
        .ok_or("platform byte index out of bounds")? = 99;
    assert!(decode_settings_projection(&bad_platform).is_err());

    // 2. Invalid ChoicePresentation byte in SegmentedChoice must fail closed.
    let mut bad_pres = encoded_proj;
    *bad_pres
        .get_mut(ctrl_pos + control_needle.len())
        .ok_or("presentation byte index out of bounds")? = 99;
    assert!(decode_settings_projection(&bad_pres).is_err());

    // 3. Invalid TrustPreset and UnattendedPolicy wire u8 tags in SettingMutationResult must fail closed.
    let mut_res = SettingMutationResult {
        settings: AppSettings {
            locale: "en-US".to_owned(),
            trust_preset: TrustPreset::Strict,
            unattended_policy: UnattendedPolicy::PauseAndNotify,
            reasoning_effort: "medium".to_owned(),
            ..AppSettings::default()
        },
        ui_prefs_json: "{}".to_owned(),
        projection: proj,
    };
    let encoded_mut = encode_setting_mutation_result(&mut_res)?;
    let locale_needle = [5_u8, 0, 0, 0, b'e', b'n', b'-', b'U', b'S'];
    let locale_pos = encoded_mut
        .windows(locale_needle.len())
        .position(|w| w == locale_needle)
        .ok_or("locale needle not found")?;
    let mut bad_trust = encoded_mut.clone();
    *bad_trust
        .get_mut(locale_pos + locale_needle.len())
        .ok_or("trust tag index out of bounds")? = 99;
    assert!(decode_setting_mutation_result(&bad_trust).is_err());

    let effort_needle = [6_u8, 0, 0, 0, b'm', b'e', b'd', b'i', b'u', b'm'];
    let effort_pos = encoded_mut
        .windows(effort_needle.len())
        .position(|w| w == effort_needle)
        .ok_or("reasoning_effort needle not found")?;
    let mut bad_policy = encoded_mut;
    *bad_policy
        .get_mut(effort_pos - 1)
        .ok_or("policy tag index out of bounds")? = 99;
    assert!(decode_setting_mutation_result(&bad_policy).is_err());

    // 4. Invalid ToolRiskTier byte in DaemonEventFrame ToolExecutionUpdated must fail closed.
    let frame = DaemonEventFrame {
        protocol_version: 1,
        daemon_epoch: 1,
        cursor: 7,
        event: Some(EngineEvent::ToolExecutionUpdated {
            thread_id: "t1".to_owned(),
            run_id: "r1".to_owned(),
            call_id: "c1".to_owned(),
            tool_name: "read".to_owned(),
            arguments_json: "{}".to_owned(),
            risk_tier: ToolRiskTier::Tier1ReversibleEdit,
            status: "ok".to_owned(),
            summary: "done".to_owned(),
            output_text: "out".to_owned(),
            diff_text: None,
            checkpoint_id: None,
            duration_ms: 12,
        }),
    };
    let mut ipc_bytes = Vec::new();
    frame.encode_binary(&mut ipc_bytes)?;
    let args_needle = [2_u8, 0, 0, 0, b'{', b'}', 1];
    let args_pos = ipc_bytes
        .windows(args_needle.len())
        .position(|w| w == args_needle)
        .ok_or("arguments_json + risk_tier needle not found")?;
    let mut bad_risk = ipc_bytes;
    *bad_risk
        .get_mut(args_pos + args_needle.len() - 1)
        .ok_or("risk byte index out of bounds")? = 99;
    assert!(DaemonEventFrame::decode_binary(&bad_risk).is_err());

    Ok(())
}
