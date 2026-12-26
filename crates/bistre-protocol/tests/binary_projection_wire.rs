//! Binary wire roundtrip tests for `DisplayFrame`, `RenderProjection`, and `SettingsProjection`.

use std::collections::BTreeMap;

use bistre_protocol::{
    AppSettings, NodeRecord, NodeRole, RenderProjectionInput, RenderProjectionRequest, SettingId,
    SettingMutation, SettingMutationResult, SettingValue, UiPrefsRecord,
    apply_setting_mutation_in_memory, decode_diff_display_frame, decode_render_projection,
    decode_setting_mutation_result, decode_settings_projection, encode_diff_display_frame,
    encode_render_projection, encode_setting_mutation_result, encode_settings_projection,
    project_diff_frame, project_settings, project_thread_render_rows,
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
