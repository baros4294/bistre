use super::{ExportBranchScope, ThreadExportOptions, filter_export_nodes, format_thread_markdown};
use crate::{NodeRecord, NodeRole, ThreadMode, ThreadSummary};

fn sample_thread(model_override: Option<&str>) -> ThreadSummary {
    ThreadSummary {
        id: "t1".to_owned(),
        workspace_id: String::new(),
        title: "Export Test".to_owned(),
        mode: ThreadMode::Act,
        topic: String::new(),
        assistant_id: String::new(),
        is_pinned: false,
        active_head_node_id: Some("n2".to_owned()),
        provider_id_override: None,
        model_id_override: model_override.map(str::to_owned),
        system_prompt_override: None,
        temperature_milli: None,
        max_output_tokens: None,
        top_p_milli: None,
        created_at_ms: 1_700_000_000_000,
        updated_at_ms: 1_700_000_000_000,
    }
}

fn sample_node(id: &str, role: NodeRole, content: &str, meta: Option<&str>) -> NodeRecord {
    NodeRecord {
        id: id.to_owned(),
        thread_id: "t1".to_owned(),
        parent_id: None,
        role,
        content: content.to_owned(),
        provider_meta_json: meta.map(str::to_owned),
        created_at_ms: 1_700_000_000_000,
    }
}

fn passthrough_meta(raw: Option<&str>) -> Option<String> {
    raw.map(str::to_owned)
}

#[test]
fn nested_continuation_segments_thinking_and_model_fallback() {
    let thread = sample_thread(Some("test-override-model"));
    let nodes = vec![
        sample_node(
            "n1",
            NodeRole::Assistant,
            "First answer",
            Some(
                r#"{"model_id":"test-primary-model","model":"test-secondary-model","thinking_text":"Step 1\nline 2","continuation_segments":[{"thinking_text":"  "},{"thinking_text":"Step 2"}]}"#,
            ),
        ),
        sample_node(
            "n2",
            NodeRole::Assistant,
            "Second answer",
            Some(r#"{"model_id":"  ","model":"test-fallback-model"}"#),
        ),
        sample_node("n3", NodeRole::Assistant, "Third answer", Some("{}")),
        sample_node("n4", NodeRole::User, "Question", None),
    ];
    let md = format_thread_markdown(
        &thread,
        nodes,
        ThreadExportOptions::default(),
        passthrough_meta,
    );
    assert!(md.contains("test-primary-model"));
    assert!(!md.contains("test-secondary-model"));
    assert!(md.contains("Step 1\nline 2\n\nStep 2"));
    assert!(md.contains("test-fallback-model"));
    assert!(md.contains("## Assistant · test-override-model"));
    assert!(!md.contains("## User · test-override-model"));
}

#[test]
fn malformed_meta_and_disabled_thinking_preserve_content() {
    let thread = sample_thread(Some("test-override-model"));
    let nodes = vec![
        sample_node("n1", NodeRole::Assistant, "Malformed meta", Some("{bad")),
        sample_node(
            "n2",
            NodeRole::Assistant,
            "Null segments",
            Some(r#"{"thinking_text":"Hidden","continuation_segments":null}"#),
        ),
    ];
    let opts = ThreadExportOptions {
        include_thinking: false,
        ..ThreadExportOptions::default()
    };
    let md = format_thread_markdown(&thread, nodes, opts, passthrough_meta);
    assert!(md.contains("Malformed meta"));
    assert!(md.contains("Null segments"));
    assert!(!md.contains("Hidden"));
}

#[test]
fn export_branch_scope_strict_parse_and_tool_cycle_detachment() {
    assert_eq!(
        ExportBranchScope::try_parse("all_branches"),
        Some(ExportBranchScope::AllBranches)
    );
    assert_eq!(
        ExportBranchScope::try_parse("active"),
        Some(ExportBranchScope::ActiveBranch)
    );
    assert!(ExportBranchScope::try_parse("bogus").is_none());
    assert!(ExportBranchScope::try_from("bogus").is_err());

    let mut tool_a = sample_node("ta", NodeRole::Tool, "a", None);
    tool_a.parent_id = Some("tb".to_owned());
    let mut tool_b = sample_node("tb", NodeRole::Tool, "b", None);
    tool_b.parent_id = Some("ta".to_owned());
    let mut child = sample_node("c1", NodeRole::Assistant, "reply", None);
    child.parent_id = Some("ta".to_owned());

    let filtered = filter_export_nodes(
        vec![tool_a, tool_b, child],
        ThreadExportOptions {
            include_tools: false,
            ..ThreadExportOptions::default()
        },
    );
    assert_eq!(filtered.len(), 1);
    assert_eq!(filtered.first().and_then(|n| n.parent_id.as_deref()), None);
}
