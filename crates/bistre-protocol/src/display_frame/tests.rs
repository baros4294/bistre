//! Unit tests for Rust-projected Display Frames, diff slicing, and incremental streaming deltas.

use super::*;

#[test]
fn diff_frame_slices_unified_hunks() {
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
fn detect_text_dir_identifies_rtl() {
    assert_eq!(detect_text_dir("مرحبا بالعالم"), TextDir::Rtl);
    assert_eq!(detect_text_dir("Hello world"), TextDir::Ltr);
    assert_eq!(detect_text_dir("12345 !@#"), TextDir::Auto);
}

#[test]
fn diff_render_rows_emit_patch() {
    let make_row = |key: &str, body: &str| RenderRow {
        key: key.to_owned(),
        slot_key: key.to_owned(),
        kind: crate::RenderRowKind::AssistantTurn,
        node_id: None,
        parent_id: None,
        node_index: None,
        covered_node_ids: Vec::new(),
        role: crate::RenderRowRole::Assistant,
        created_at_ms: 0,
        title: None,
        body: body.to_owned(),
        badges: Vec::new(),
        context_chips: Vec::new(),
        attachments: Vec::new(),
        provider_meta_json: None,
        actions: Vec::new(),
        style: crate::RenderRowStyle::default(),
        branch_pager: None,
        turn: None,
        ask_user: None,
        plan_approval: None,
        branch_fold: None,
        display_frame_bin: None,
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
fn md_frame_flattens_runs_callouts() {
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

    let bypass_frame = project_markdown_display_frame(
        "[tab](java\tscript:alert(1)) [nl](javascript\n:alert(1)) [rel](./dir/file:1)",
        false,
    );
    let bypass_runs = match bypass_frame.blocks.first().map(|b| &b.kind) {
        Some(DisplayBlockKind::Paragraph { runs, .. }) => runs.as_slice(),
        _ => &[],
    };
    assert!(
        !bypass_runs
            .iter()
            .any(|r| r.kind == DisplayRunKind::Link && r.text == "tab"),
        "control-character scheme smuggling must never become a clickable link"
    );
    assert!(
        !bypass_runs
            .iter()
            .any(|r| r.kind == DisplayRunKind::Link && r.text == "nl"),
        "newline scheme smuggling must never become a clickable link"
    );
    assert!(
        bypass_runs
            .iter()
            .any(|r| r.kind == DisplayRunKind::Link && r.url.as_deref() == Some("./dir/file:1")),
        "relative path containing colon after slash remains allowed"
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
fn md_frame_norm_tex_plain_text() {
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
fn strm_projector_emit_inc_ops() {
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
fn diff_display_frames_patches() {
    let f1 = project_markdown_display_frame("First\n\nSecond", false);
    let f2 = project_markdown_display_frame("First\n\nSecond edited", false);
    let delta = diff_display_frames(&f1.blocks, &f2.blocks, 2, TextDir::Ltr);
    assert_eq!(delta.ops.len(), 1);
    assert!(matches!(
        delta.ops.first(),
        Some(DisplayFrameOp::Patch { id, .. }) if id == "b:1"
    ));
}

#[cfg(feature = "markdown")]
#[test]
fn md_frame_keeps_tex_code_spans() {
    let md = concat!(
        "Run `grep '\\(foo\\)'` and `\\[bar\\]` or `` `\\(baz\\)` and \\[qux\\] `` now.\n\n",
        "```sh\necho '\\(tick_inline\\)'\necho '\\[tick_display\\]'\n```\n\n",
        "~~~sh\necho '\\(tilde_inline\\)'\necho '\\[tilde_display\\]'\n~~~\n\n",
        "Prose \\(a + b\\) and existing $e = mc^2$.\n\n",
        "\\[c^2 + d^2\\]\n"
    );
    let frame = project_markdown_display_frame(md, false);

    let first_codes: Vec<&str> = match frame.blocks.first().map(|b| &b.kind) {
        Some(DisplayBlockKind::Paragraph { runs, .. }) => runs
            .iter()
            .filter(|r| r.kind == DisplayRunKind::Code)
            .map(|r| r.text.as_str())
            .collect(),
        _ => Vec::new(),
    };
    assert_eq!(
        first_codes,
        vec![r"grep '\(foo\)'", r"\[bar\]", r"`\(baz\)` and \[qux\]",]
    );

    let code_blocks: Vec<&str> = frame
        .blocks
        .iter()
        .filter_map(|b| match &b.kind {
            DisplayBlockKind::CodeBlock { code, .. } => Some(code.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(code_blocks.len(), 2);
    assert!(
        code_blocks
            .first()
            .is_some_and(|c| c.contains(r"\(tick_inline\)"))
    );
    assert!(
        code_blocks
            .first()
            .is_some_and(|c| c.contains(r"\[tick_display\]"))
    );
    assert!(
        code_blocks
            .get(1)
            .is_some_and(|c| c.contains(r"\(tilde_inline\)"))
    );
    assert!(
        code_blocks
            .get(1)
            .is_some_and(|c| c.contains(r"\[tilde_display\]"))
    );

    let inline_latex: Vec<&str> = frame
        .blocks
        .iter()
        .flat_map(|b| match &b.kind {
            DisplayBlockKind::Paragraph { runs, .. } => runs
                .iter()
                .filter(|r| r.kind == DisplayRunKind::Latex)
                .map(|r| r.text.as_str())
                .collect::<Vec<_>>(),
            _ => Vec::new(),
        })
        .collect();
    assert_eq!(inline_latex, vec!["a + b", "e = mc^2"]);

    let display_latex: Vec<&str> = frame
        .blocks
        .iter()
        .filter_map(|b| match &b.kind {
            DisplayBlockKind::Latex { expression } => Some(expression.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(display_latex, vec!["c^2 + d^2"]);
}

#[cfg(feature = "markdown")]
#[test]
fn norm_tex_isolates_unclosed() {
    let md = "Unclosed `backtick here\n\nNext paragraph \\(x + 1\\) and \\`\\(y\\)\\`.";
    let normalized = markdown::normalize_tex_delimiters(md);
    assert!(normalized.contains("$x + 1$"));
    assert!(normalized.contains("$y$"));

    let mut pathological = String::new();
    for i in 1..=120 {
        for _ in 0..i {
            pathological.push('`');
        }
        pathological.push_str(" a ");
    }
    pathological.push_str(r"\(z\)");
    assert!(markdown::normalize_tex_delimiters(&pathological).ends_with("$z$"));
}

#[cfg(feature = "markdown")]
#[test]
fn bare_url_trimming_strips_punct() {
    let md = concat!(
        "Check https://example.com/a. Also https://example.com/b, ",
        "https://example.com/c: https://example.com/d; ",
        "https://example.com/e! https://example.com/f? ",
        "\"https://example.com/g\" ",
        "(https://en.wikipedia.org/wiki/Rust_(programming_language)). ",
        "[https://example.com/arr[0]]. ",
        "Scheme-only https://."
    );
    let frame = project_markdown_display_frame(md, false);
    let links: Vec<&str> = match frame.blocks.first().map(|b| &b.kind) {
        Some(DisplayBlockKind::Paragraph { runs, .. }) => runs
            .iter()
            .filter(|r| r.kind == DisplayRunKind::Link)
            .filter_map(|r| r.url.as_deref())
            .collect(),
        _ => Vec::new(),
    };
    assert_eq!(
        links,
        vec![
            "https://example.com/a",
            "https://example.com/b",
            "https://example.com/c",
            "https://example.com/d",
            "https://example.com/e",
            "https://example.com/f",
            "https://example.com/g",
            "https://en.wikipedia.org/wiki/Rust_(programming_language)",
            "https://example.com/arr[0]",
        ]
    );
}

#[cfg(feature = "markdown")]
#[test]
fn untitled_details_emit_nil_sum_ui() {
    let md = "<details>\n\nHidden body.\n\n</details>";
    let frame = project_markdown_display_frame(md, false);
    assert!(matches!(
        frame.blocks.first().map(|b| &b.kind),
        Some(DisplayBlockKind::Details { summary, blocks }) if summary.is_empty() && blocks.len() == 1
    ));
}

#[cfg(feature = "markdown")]
#[test]
fn norm_tex_delimiters_uses_zero() {
    use std::borrow::Cow;

    assert!(matches!(
        markdown::normalize_tex_delimiters("Plain **markdown** without math."),
        Cow::Borrowed("Plain **markdown** without math.")
    ));
    assert!(matches!(
        markdown::normalize_tex_delimiters(r"Unmatched \(x and \[y"),
        Cow::Borrowed(_)
    ));
    assert!(matches!(
        markdown::normalize_tex_delimiters(r"Empty \(\) and \[\]"),
        Cow::Borrowed(_)
    ));
    assert!(matches!(
        markdown::normalize_tex_delimiters("Multiline \\(a\nb\\)"),
        Cow::Borrowed(_)
    ));
    let code_only = "Inline `\\(x\\)` and\n```sh\necho '\\[y\\]'\n```\n~~~sh\necho '\\(z\\)'\n~~~";
    assert!(matches!(
        markdown::normalize_tex_delimiters(code_only),
        Cow::Borrowed(s) if s == code_only
    ));

    let mixed = "Keep `\\(code\\)` and convert \\(x + 1\\) plus \\[y\\].";
    let rewritten = markdown::normalize_tex_delimiters(mixed);
    assert!(matches!(rewritten, Cow::Owned(_)));
    assert_eq!(
        rewritten.as_ref(),
        "Keep `\\(code\\)` and convert $x + 1$ plus \n\n$$y$$\n\n."
    );
}

#[cfg(feature = "markdown")]
#[test]
fn stabilize_strm_tail_borrows() {
    use std::borrow::Cow;

    assert!(matches!(
        markdown::stabilize_streaming_tail("First **unclosed\n\nSecond **balanced** `ok`"),
        Cow::Borrowed(_)
    ));
    assert_eq!(
        markdown::stabilize_streaming_tail("Open `code **bold"),
        Cow::Owned::<str>("Open `code **bold`".to_owned())
    );
    assert_eq!(
        markdown::stabilize_streaming_tail("Open **bold"),
        Cow::Owned::<str>("Open **bold**".to_owned())
    );
    assert_eq!(
        markdown::stabilize_streaming_tail("Open ~~strike"),
        Cow::Owned::<str>("Open ~~strike~~".to_owned())
    );
    assert_eq!(
        markdown::stabilize_streaming_tail("Open **bold and ~~strike"),
        Cow::Owned::<str>("Open **bold and ~~strike**~~".to_owned())
    );
}

#[cfg(feature = "markdown")]
#[test]
fn table_exp_escaping_plain_text() {
    let md = "| Col,1 | Col \"2\" |\n|---|---|\n| a,b | c \"d\" |\n| e \\| f | g |";
    let frame = project_markdown_display_frame(md, false);
    assert!(matches!(
        frame.blocks.first().map(|b| &b.kind),
        Some(DisplayBlockKind::Table { csv, markdown, .. })
            if csv == "\"Col,1\",\"Col \"\"2\"\"\"\n\"a,b\",\"c \"\"d\"\"\"\ne | f,g"
                && markdown == "| Col,1 | Col \"2\" |\n| --- | --- |\n| a,b | c \"d\" |\n| e \\| f | g |"
    ));

    let rich = "# Heading\n\n> Quoted\n\n1. First\n2. Second\n\n- Bullet\n\n```rs\nlet a = 1;\n```\n\n| X | Y |\n|---|---|\n| 1 | 2 |";
    assert_eq!(
        project_markdown_plain_text(rich),
        "Heading\nQuoted\n1. First\n2. Second\n- Bullet\nlet a = 1;\nX Y\n1 2"
    );
    assert_eq!(project_markdown_plain_text("   \n\t  "), "");
}

#[cfg(feature = "markdown")]
#[test]
fn projects_headings_mermaid_svg() {
    let md = concat!(
        "# Title\n\n",
        "Inline $E=mc^2$ and **bold** and ~~strike~~.\n\n",
        "```mermaid\ngraph TD;\nA-->B;\n```\n\n",
        "```svg\n<svg></svg>\n```\n\n",
        "$$\n\\int_0^1 x dx\n$$\n\n",
        "```latex\na^2 + b^2 = c^2\n```\n"
    );
    let frame = project_markdown_display_frame(md, false);
    assert_eq!(frame.schema_version, DISPLAY_FRAME_SCHEMA_VERSION);
    assert!(matches!(
        frame.blocks.first().map(|b| &b.kind),
        Some(DisplayBlockKind::Heading { level: 1, plain, .. }) if plain == "Title"
    ));
    assert!(frame.blocks.iter().any(|b| matches!(
        &b.kind,
        DisplayBlockKind::Mermaid { source } if source.contains("graph TD;")
    )));
    assert!(frame.blocks.iter().any(|b| matches!(
        &b.kind,
        DisplayBlockKind::Svg { source } if source.contains("<svg>")
    )));
    let latex_blocks: Vec<&str> = frame
        .blocks
        .iter()
        .filter_map(|b| match &b.kind {
            DisplayBlockKind::Latex { expression } => Some(expression.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(latex_blocks.len(), 2);
    assert!(latex_blocks.iter().any(|e| e.contains("\\int_0^1")));
    assert!(latex_blocks.iter().any(|e| e.contains("a^2 + b^2")));
    let has_inline_math = frame.blocks.iter().any(|b| match &b.kind {
        DisplayBlockKind::Paragraph { runs, .. } => runs
            .iter()
            .any(|r| r.kind == DisplayRunKind::Latex && r.text == "E=mc^2"),
        _ => false,
    });
    assert!(has_inline_math);
}

#[cfg(feature = "markdown")]
#[test]
fn projects_tables_alignments_task() {
    let md = concat!(
        "| None | Left | Center | Right |\n",
        "| --- | :--- | :---: | ---: |\n",
        "| 0 | 1 | 2 | 3 |\n\n",
        "- [x] Done\n",
        "- [ ] Todo\n",
        "  - Nested item\n\n",
        "3. Third\n",
        "4. Fourth\n"
    );
    let frame = project_markdown_display_frame(md, false);
    assert!(frame.blocks.iter().any(|b| matches!(
        &b.kind,
        DisplayBlockKind::Table { alignments, header, rows, .. }
            if alignments == &[
                MarkdownTableAlignment::None,
                MarkdownTableAlignment::Left,
                MarkdownTableAlignment::Center,
                MarkdownTableAlignment::Right,
            ] && header.len() == 4 && rows.len() == 1
    )));
    assert!(frame.blocks.iter().any(|b| matches!(
        &b.kind,
        DisplayBlockKind::List { ordered: false, items, .. }
            if items.len() == 2
                && items.first().and_then(|i| i.checked) == Some(true)
                && items.get(1).and_then(|i| i.checked) == Some(false)
                && items.get(1).is_some_and(|i| i.blocks.len() == 2)
    )));
    assert!(frame.blocks.iter().any(|b| matches!(
        &b.kind,
        DisplayBlockKind::List { ordered: true, start: 3, items } if items.len() == 2
    )));
    assert_eq!(project_markdown_display_frame(md, false), frame);
}

#[cfg(feature = "markdown")]
#[test]
fn projects_callouts_details_nest() {
    let md = concat!(
        "> [!NOTE] Inline note **bold**\n\n",
        "> [!TIP]\n>\n> Separate paragraph\n\n",
        "> Outer\n> > Inner\n\n",
        "<details><summary>Single line</summary>\n\nBody A\n\n</details>\n\n",
        "<details>\n<summary>Unclosed</summary>\n\nBody B\n"
    );
    let frame = project_markdown_display_frame(md, true);
    assert!(matches!(
        frame.blocks.first().map(|b| &b.kind),
        Some(DisplayBlockKind::BlockQuote { callout: Some(CalloutKind::Note), blocks })
            if matches!(
                blocks.first().map(|b| &b.kind),
                Some(DisplayBlockKind::Paragraph { plain, .. }) if plain == "Inline note bold"
            )
    ));
    assert!(matches!(
        frame.blocks.get(1).map(|b| &b.kind),
        Some(DisplayBlockKind::BlockQuote { callout: Some(CalloutKind::Tip), blocks })
            if blocks.len() == 1
                && blocks.first().is_some_and(|b| b.id.ends_with(":q:0"))
    ));
    assert!(matches!(
        frame.blocks.get(2).map(|b| &b.kind),
        Some(DisplayBlockKind::BlockQuote { callout: None, blocks })
            if blocks.iter().any(|b| matches!(&b.kind, DisplayBlockKind::BlockQuote { .. }))
    ));
    assert!(matches!(
        frame.blocks.get(3).map(|b| &b.kind),
        Some(DisplayBlockKind::Details { summary, blocks })
            if summary == "Single line" && blocks.len() == 1
    ));
    assert!(matches!(
        frame.blocks.get(4).map(|b| &b.kind),
        Some(DisplayBlockKind::Details { summary, blocks })
            if summary == "Unclosed" && blocks.len() == 1
    ));
}

#[cfg(feature = "markdown")]
#[test]
fn plain_text_flattens_nest_lists() {
    let md = concat!(
        "See [docs](https://example.com \"Title\") and ![logo](https://example.com/a.png) plus $x+1$.\n\n",
        "- Outer\n  - Inner\n\n",
        "$$y = 2$$\n"
    );
    let plain = project_markdown_plain_text(md);
    assert_eq!(
        plain,
        "See docs and logo plus x+1.\n- Outer\n- Inner\ny = 2"
    );
}

#[test]
fn table_alignment_unknown_variant() -> Result<(), Box<dyn std::error::Error>> {
    let frame = DisplayFrame {
        schema_version: DISPLAY_FRAME_SCHEMA_VERSION,
        frame_seq: 1,
        content_dir: TextDir::Ltr,
        blocks: vec![DisplayBlock {
            id: "t1".to_owned(),
            kind: DisplayBlockKind::Table {
                alignments: vec![
                    MarkdownTableAlignment::Center,
                    MarkdownTableAlignment::Unknown,
                ],
                header: Vec::new(),
                rows: Vec::new(),
                csv: String::new(),
                markdown: String::new(),
            },
        }],
    };
    let mut encoded = encode_display_frame(&frame)?;
    let decoded = decode_display_frame(&encoded)?;
    assert_eq!(decoded, frame);
    // Replace the second alignment tag (4 = Unknown) with an unseen future wire tag (99).
    let align_offset = encoded
        .windows(2)
        .position(|w| w == [2, 4])
        .ok_or("alignment bytes not found")?
        + 1;
    if let Some(slot) = encoded.get_mut(align_offset) {
        *slot = 99;
    }
    let future_decoded = decode_display_frame(&encoded)?;
    assert_eq!(future_decoded, frame);
    Ok(())
}
