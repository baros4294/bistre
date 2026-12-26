//! Unit tests for Rust-projected Display Frames, diff slicing, and incremental streaming deltas.

use super::*;

#[test]
fn diff_frame_slices_unified_hunks_split_rows() {
    let raw = "--- a/lib.rs\n+++ b/lib.rs\n@@ -1,3 +1,4 @@\n fn keep() {}\n-let old = 1;\n+let new = 2;\n+let extra = 3;\n tail();";
    let frame = project_diff_frame(raw);
    assert_eq!(frame.schema_version, DISPLAY_FRAME_SCHEMA_VERSION);
    assert_eq!(frame.added, 2);
    assert_eq!(frame.removed, 1);
    assert_eq!(frame.line_range.as_deref(), Some("L1-4"));
    assert_eq!(frame.lines.len(), 8);

    let headers: Vec<&str> = frame
        .split_rows
        .iter()
        .filter(|r| r.is_header)
        .filter_map(|r| r.left.as_deref())
        .collect();
    assert_eq!(
        headers,
        vec!["--- a/lib.rs", "+++ b/lib.rs", "@@ -1,3 +1,4 @@"]
    );

    let body: Vec<(Option<&str>, Option<&str>)> = frame
        .split_rows
        .iter()
        .filter(|r| !r.is_header)
        .map(|r| (r.left.as_deref(), r.right.as_deref()))
        .collect();
    assert_eq!(
        body,
        vec![
            (Some(" fn keep() {}"), Some(" fn keep() {}")),
            (Some("-let old = 1;"), Some("+let new = 2;")),
            (None, Some("+let extra = 3;")),
            (Some(" tail();"), Some(" tail();")),
        ]
    );

    let summary = project_diff_summary(raw);
    assert_eq!(summary.added, 2);
    assert_eq!(summary.removed, 1);
    assert_eq!(summary.line_range.as_deref(), Some("L1-4"));
}

#[test]
fn detect_text_dir_identifies_rtl_ltr() {
    assert_eq!(detect_text_dir("مرحبا بالعالم"), TextDir::Rtl);
    assert_eq!(detect_text_dir("Hello world"), TextDir::Ltr);
    assert_eq!(detect_text_dir("12345 !@#"), TextDir::Auto);
}

#[test]
fn diff_render_rows_emits_patch_append_truncate() {
    let make_row = |key: &str, body: &str| RenderRow {
        key: key.to_owned(),
        kind: crate::RenderRowKind::AssistantTurn,
        node_id: None,
        node_index: None,
        covered_node_ids: Vec::new(),
        role: crate::RenderRowRole::Assistant,
        created_at_ms: 0,
        title: None,
        body: body.to_owned(),
        badges: Vec::new(),
        context_chips: Vec::new(),
        actions: Vec::new(),
        style: crate::RenderRowStyle::default(),
        branch_pager: None,
        turn: None,
        ask_user: None,
        plan_approval: None,
        branch_fold: None,
    };

    let prev = vec![make_row("r1", "hello"), make_row("r2", "draft")];
    let next = vec![
        make_row("r1", "hello"),
        make_row("r2", "updated"),
        make_row("r3", "tail"),
    ];
    let delta = diff_render_rows(&prev, &next, 7);
    assert_eq!(delta.frame_seq, 7);
    assert_eq!(delta.ops.len(), 2);
    assert!(matches!(
        delta.ops.first(),
        Some(TimelineDeltaOp::Patch { key, .. }) if key == "r2"
    ));
    assert!(matches!(
        delta.ops.get(1),
        Some(TimelineDeltaOp::Append { row }) if row.key == "r3"
    ));
}

#[cfg(feature = "markdown")]
#[test]
fn markdown_frame_flattens_runs_callouts_tables_details() {
    let md = "# Title\n\n**Bold _both_** https://example.com [bad](javascript:alert(1))\n\n> [!WARNING]\n> Watch out\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\n---\n\n<details>\n<summary>More</summary>\n\nHidden body\n\n</details>";
    let frame = project_markdown_display_frame(md, false);
    assert_eq!(frame.schema_version, DISPLAY_FRAME_SCHEMA_VERSION);
    assert_eq!(frame.content_dir, TextDir::Ltr);
    assert_eq!(frame.blocks.len(), 6);

    assert!(matches!(
        frame.blocks.first().map(|b| &b.kind),
        Some(DisplayBlockKind::Heading { level: 1, plain, .. }) if plain == "Title"
    ));

    let para_runs = match frame.blocks.get(1).map(|b| &b.kind) {
        Some(DisplayBlockKind::Paragraph { runs, .. }) => runs.as_slice(),
        _ => &[],
    };
    assert!(
        para_runs
            .iter()
            .any(|r| r.style == (RUN_STYLE_BOLD | RUN_STYLE_ITALIC) && r.text == "both")
    );
    assert!(
        para_runs
            .iter()
            .any(|r| r.kind == DisplayRunKind::Link
                && r.url.as_deref() == Some("https://example.com"))
    );
    assert!(
        para_runs.iter().any(
            |r| r.kind == DisplayRunKind::Text && r.text.contains("[bad](javascript:alert(1))")
        )
    );

    assert!(matches!(
        frame.blocks.get(2).map(|b| &b.kind),
        Some(DisplayBlockKind::BlockQuote { callout: Some(CalloutKind::Warning), blocks }) if blocks.len() == 1
    ));
    assert!(matches!(
        frame.blocks.get(3).map(|b| &b.kind),
        Some(DisplayBlockKind::Table { csv, markdown, .. }) if csv == "A,B\n1,2" && markdown.contains("| A | B |")
    ));
    assert!(matches!(
        frame.blocks.get(4).map(|b| &b.kind),
        Some(DisplayBlockKind::Divider)
    ));
    assert!(matches!(
        frame.blocks.get(5).map(|b| &b.kind),
        Some(DisplayBlockKind::Details { summary, blocks }) if summary == "More" && blocks.len() == 1
    ));
}

#[cfg(feature = "markdown")]
#[test]
fn markdown_frame_normalizes_tex_plain_text() {
    let md = r"Inline \(x + 1\) and display \[y = 2\]";
    let frame = project_markdown_display_frame(md, false);
    let has_latex_inline = frame.blocks.iter().any(|b| match &b.kind {
        DisplayBlockKind::Paragraph { runs, .. } => runs
            .iter()
            .any(|r| r.kind == DisplayRunKind::Latex && r.text == "x + 1"),
        _ => false,
    });
    let has_latex_block = frame.blocks.iter().any(
        |b| matches!(&b.kind, DisplayBlockKind::Latex { expression } if expression == "y = 2"),
    );
    assert!(has_latex_inline);
    assert!(has_latex_block);

    let plain = project_markdown_plain_text("**Hello** `world`");
    assert_eq!(plain, "Hello world");
}

#[cfg(feature = "markdown")]
#[test]
fn stream_projector_emits_incremental_ops_utf16_fence() {
    let mut projector = StreamFrameProjector::new();
    let d1 = projector.push_delta("Intro 😀\n\n");
    assert_eq!(d1.frame_seq, 1);
    assert_eq!(d1.committed_count, 1);
    assert!(matches!(
        d1.ops.first(),
        Some(DisplayFrameOp::Append { block })
            if matches!(&block.kind, DisplayBlockKind::Paragraph { plain, .. } if plain == "Intro 😀")
    ));

    // UTF-16 offset after "Intro 😀\n\n" is 6 + 2 + 2 = 10; "```rust\n" adds 8 -> code starts at 18.
    let d2 = projector.push_delta("```rust\nlet x = 1;\n");
    assert_eq!(d2.committed_count, 1);
    assert!(matches!(
        d2.ops.first(),
        Some(DisplayFrameOp::Append { block })
            if matches!(
                &block.kind,
                DisplayBlockKind::CodeBlock {
                    language,
                    is_open: true,
                    code_start_utf16: 18,
                    code_end_utf16: 29,
                    ..
                } if language == "rust"
            )
    ));

    let d3 = projector.push_delta("let y = 2;\n```\n");
    assert_eq!(d3.committed_count, 2);
    assert!(d3.ops.iter().any(|op| matches!(
        op,
        DisplayFrameOp::Append { block }
            if matches!(
                &block.kind,
                DisplayBlockKind::CodeBlock {
                    is_open: false,
                    code_start_utf16: 18,
                    code_end_utf16: 40,
                    line_count: 2,
                    ..
                }
            )
    )));
}

#[cfg(feature = "markdown")]
#[test]
fn diff_display_frames_patches_only_changed_blocks() {
    let f1 = project_markdown_display_frame("First\n\nSecond", false);
    let f2 = project_markdown_display_frame("First\n\nSecond edited", false);
    let delta = diff_display_frames(&f1.blocks, &f2.blocks, 2, TextDir::Ltr);
    assert_eq!(delta.ops.len(), 1);
    assert!(matches!(
        delta.ops.first(),
        Some(DisplayFrameOp::Patch { id, .. }) if id == "b:1"
    ));
}
