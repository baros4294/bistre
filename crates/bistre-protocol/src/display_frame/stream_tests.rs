//! Unit and scaling tests for [`StreamFrameProjector`] parity and `O(delta)` complexity.

use std::time::Instant;

use super::*;

fn apply_delta(blocks: &mut Vec<DisplayBlock>, delta: &DisplayFrameDelta) {
    for op in &delta.ops {
        match op {
            DisplayFrameOp::Append { block } => blocks.push(block.clone()),
            DisplayFrameOp::Patch { id, block } => {
                if let Some(existing) = blocks.iter_mut().rev().find(|b| b.id == *id) {
                    *existing = block.clone();
                } else {
                    blocks.push(block.clone());
                }
            }
            DisplayFrameOp::Replace { blocks: next } => {
                blocks.clear();
                blocks.extend(next.iter().cloned());
            }
            DisplayFrameOp::Truncate { keep_count } => {
                blocks.truncate(*keep_count);
            }
            DisplayFrameOp::Unknown => {}
        }
    }
}

fn stream_in_chunks(markdown: &str, chunk_chars: usize) -> (Vec<DisplayBlock>, DisplayFrameDelta) {
    let mut projector = StreamFrameProjector::new();
    let mut blocks = Vec::new();
    let mut last_delta = DisplayFrameDelta::default();
    let mut start = 0;
    let mut count = 0;

    for (idx, ch) in markdown.char_indices() {
        count += 1;
        if count >= chunk_chars {
            let end = idx + ch.len_utf8();
            if let Some(chunk) = markdown.get(start..end) {
                last_delta = projector.push_delta(chunk);
                apply_delta(&mut blocks, &last_delta);
            }
            start = end;
            count = 0;
        }
    }
    if start < markdown.len()
        && let Some(chunk) = markdown.get(start..)
    {
        last_delta = projector.push_delta(chunk);
        apply_delta(&mut blocks, &last_delta);
    }
    (blocks, last_delta)
}

fn slice_utf16(markdown: &str, start_u16: usize, end_u16: usize) -> String {
    let units: Vec<u16> = markdown.encode_utf16().collect();
    String::from_utf16_lossy(units.get(start_u16..end_u16).unwrap_or(&[]))
}

fn normalize_block_for_parity(block: &DisplayBlock, full_markdown: &str) -> DisplayBlockKind {
    match &block.kind {
        DisplayBlockKind::CodeBlock {
            language,
            code,
            line_count,
            is_svg,
            code_start_utf16,
            code_end_utf16,
            ..
        } => {
            let resolved_code = if code.is_empty() && code_end_utf16 > code_start_utf16 {
                let raw = slice_utf16(full_markdown, *code_start_utf16, *code_end_utf16);
                raw.strip_suffix('\n').unwrap_or(&raw).to_owned()
            } else {
                code.clone()
            };
            DisplayBlockKind::CodeBlock {
                language: language.clone(),
                code: resolved_code,
                line_count: *line_count,
                is_open: false,
                is_svg: *is_svg,
                code_start_utf16: 0,
                code_end_utf16: 0,
            }
        }
        DisplayBlockKind::BlockQuote { callout, blocks } => DisplayBlockKind::BlockQuote {
            callout: *callout,
            blocks: blocks
                .iter()
                .map(|b| DisplayBlock {
                    id: String::new(),
                    kind: normalize_block_for_parity(b, full_markdown),
                })
                .collect(),
        },
        DisplayBlockKind::Details { summary, blocks } => DisplayBlockKind::Details {
            summary: summary.clone(),
            blocks: blocks
                .iter()
                .map(|b| DisplayBlock {
                    id: String::new(),
                    kind: normalize_block_for_parity(b, full_markdown),
                })
                .collect(),
        },
        DisplayBlockKind::List {
            ordered,
            start,
            items,
        } => DisplayBlockKind::List {
            ordered: *ordered,
            start: *start,
            items: items
                .iter()
                .map(|item| DisplayListItem {
                    checked: item.checked,
                    blocks: item
                        .blocks
                        .iter()
                        .map(|b| DisplayBlock {
                            id: String::new(),
                            kind: normalize_block_for_parity(b, full_markdown),
                        })
                        .collect(),
                })
                .collect(),
        },
        other => other.clone(),
    }
}

#[test]
fn stream_parity_multibyte_utf8_surrogate_pair_utf16_offsets() {
    let md = concat!(
        "Intro 😀🚀 日本語 café\n\n",
        "```rust\n",
        "let emoji = \"👨‍👩‍👧‍👦🎉\";\n",
        "let cjk = \"漢字\";\n",
        "```\n\n",
        "After 🦀 prose.\n\n",
        "~~~~python\n",
        "print(\"```not closing``` 🐍\")\n",
        "~~~~\n\n"
    );

    let expected = project_markdown_display_frame(md, false);
    let expected_kinds: Vec<DisplayBlockKind> = expected
        .blocks
        .iter()
        .map(|b| normalize_block_for_parity(b, md))
        .collect();

    for chunk_size in [1, 2, 3, 7, 19] {
        let (streamed, last_delta) = stream_in_chunks(md, chunk_size);
        let actual_kinds: Vec<DisplayBlockKind> = streamed
            .iter()
            .map(|b| normalize_block_for_parity(b, md))
            .collect();
        assert_eq!(actual_kinds, expected_kinds);
        assert_eq!(last_delta.committed_count, expected.blocks.len());
        assert_eq!(last_delta.committed_utf16_offset, md.encode_utf16().count());
    }

    let (streamed_1, _) = stream_in_chunks(md, 1);
    let rust_code = streamed_1.get(1).map(|b| &b.kind);
    assert!(matches!(
        rust_code,
        Some(DisplayBlockKind::CodeBlock {
            code_start_utf16,
            code_end_utf16,
            is_open: false,
            line_count: 2,
            ..
        }) if slice_utf16(md, *code_start_utf16, *code_end_utf16)
            == "let emoji = \"👨‍👩‍👧‍👦🎉\";\nlet cjk = \"漢字\";\n"
    ));
}

#[test]
fn stream_parity_nested_fences_math_details_lists_blockquotes() {
    let md = concat!(
        "$$\n\\sum_{i=1}^n i = \\frac{n(n+1)}{2}\n$$\n\n",
        "<details>\n<summary>Inspect</summary>\n\n",
        "Inside details:\n\n",
        "```js\nconsole.log('hi');\n```\n\n",
        "</details>\n\n",
        "- item one\n\n  continuation line\n\n- item two\n\n",
        "> [!NOTE]\n> Quoted line\n> ```txt\n> inner fence\n> ```\n\n",
        "```mermaid\ngraph TD;\nA-->B;\n```\n\n",
        "```xml\n<svg viewBox=\"0 0 10 10\"></svg>\n```\n\n"
    );

    let expected = project_markdown_display_frame(md, false);
    let expected_kinds: Vec<DisplayBlockKind> = expected
        .blocks
        .iter()
        .map(|b| normalize_block_for_parity(b, md))
        .collect();

    for chunk_size in [1, 5, 17] {
        let (streamed, last_delta) = stream_in_chunks(md, chunk_size);
        let actual_kinds: Vec<DisplayBlockKind> = streamed
            .iter()
            .map(|b| normalize_block_for_parity(b, md))
            .collect();
        assert_eq!(actual_kinds, expected_kinds);
        assert_eq!(last_delta.committed_count, expected.blocks.len());
    }

    let (streamed, _) = stream_in_chunks(md, 4);
    assert!(matches!(
        streamed.last().map(|b| &b.kind),
        Some(DisplayBlockKind::CodeBlock {
            is_svg: true,
            is_open: false,
            ..
        })
    ));
}

#[test]
fn stream_empty_delta_reset_preserve_idempotency() {
    let mut projector = StreamFrameProjector::new();
    let d1 = projector.push_delta("Hello **world");
    assert_eq!(d1.frame_seq, 1);
    assert_eq!(d1.committed_count, 0);
    assert_eq!(d1.tail_slice_len, "Hello **world".len());

    let d2 = projector.push_delta("");
    assert_eq!(d2.frame_seq, 2);
    assert_eq!(d2.committed_count, 0);
    assert_eq!(d2.tail_slice_len, "Hello **world".len());
    assert_eq!(d2.ops.len(), 1);

    projector.reset();
    let d3 = projector.push_delta("Fresh\n\n");
    assert_eq!(d3.frame_seq, 1);
    assert_eq!(d3.committed_count, 1);
    assert_eq!(
        d3.committed_utf16_offset,
        "Fresh\n\n".encode_utf16().count()
    );
    assert_eq!(d3.tail_slice_len, 0);
}

#[test]
fn stream_long_unwrapped_fence_line_scales_linearly() {
    fn bench_unwrapped_tokens(token_count: usize) -> u128 {
        let mut projector = StreamFrameProjector::new();
        let _open = projector.push_delta("```rust\n");
        let start = Instant::now();
        let mut last_end = 0;
        for _ in 0..token_count {
            let delta = projector.push_delta("a😀");
            if let Some(DisplayFrameOp::Patch { block, .. } | DisplayFrameOp::Append { block }) =
                delta.ops.first()
                && let DisplayBlockKind::CodeBlock { code_end_utf16, .. } = block.kind
            {
                last_end = code_end_utf16;
            }
        }
        let elapsed = start.elapsed().as_nanos();
        assert_eq!(last_end, 8 + token_count * 3);
        elapsed
    }

    // Warm up allocator and caches before measuring N vs 4N.
    let _warm = bench_unwrapped_tokens(512);

    let n = 2_000;
    let mut elapsed_base = u128::MAX;
    let mut elapsed_quad = u128::MAX;
    for _ in 0..3 {
        elapsed_base = elapsed_base.min(bench_unwrapped_tokens(n));
        elapsed_quad = elapsed_quad.min(bench_unwrapped_tokens(n * 4));
    }

    // Linear O(delta) yields ~4x for 4N; quadratic O(L^2) yields ~16x.
    // Allow generous CI jitter headroom while still rejecting quadratic scaling.
    let threshold = elapsed_base.saturating_mul(10).max(5_000_000);
    assert!(
        elapsed_quad <= threshold,
        "expected linear scaling for 4N tokens: base={elapsed_base}ns, quad={elapsed_quad}ns"
    );
}

#[test]
fn stream_projector_retains_zero_committed_blocks_and_shrinks_scratch() {
    let mut projector = StreamFrameProjector::new();
    for i in 0..100 {
        let delta = projector.push_delta(&format!("Paragraph {i}\n\n"));
        assert_eq!(delta.committed_count, i + 1);
        assert_eq!(delta.ops.len(), 1);
        assert!(matches!(
            delta.ops.first(),
            Some(DisplayFrameOp::Append { .. })
        ));
    }
    projector.shrink_scratch();
    let tail = projector.push_delta("Tail");
    assert_eq!(tail.committed_count, 100);
    assert_eq!(tail.tail_slice_len, 4);
}
