//! Direct single-pass `pulldown-cmark` event-to-`DisplayBlock` projector.

use pulldown_cmark::{CodeBlockKind, Event, Parser, Tag, TagEnd};

use super::super::markdown_inline::{InlineAccumulator, flatten_plain_text};
use super::super::{
    CalloutKind, DisplayBlock, DisplayBlockKind, DisplayListItem, DisplayRun, detect_text_dir,
};
use super::helpers::{
    build_code_block_kind, heading_level_u8, is_details_close, non_empty_opt, parse_details_open,
    parse_summary_tag, rebuild_plain_from_runs, strip_callout_from_runs,
};
use super::parser_options;
use super::table::TableFrame;

struct ContainerState {
    prefix: String,
    counter: u32,
    blocks: Vec<DisplayBlock>,
}

impl ContainerState {
    fn new(prefix: String) -> Self {
        Self {
            prefix,
            counter: 0,
            blocks: Vec::new(),
        }
    }

    fn next_id(&mut self) -> String {
        let id = self.counter;
        self.counter = self.counter.saturating_add(1);
        format!("{}:{id}", self.prefix)
    }
}

enum BlockFrame {
    Document(ContainerState),
    Heading {
        level: u8,
        inlines: InlineAccumulator,
    },
    Paragraph(InlineAccumulator),
    CodeBlock {
        language: Option<String>,
        buf: String,
    },
    BlockQuote {
        id: String,
        callout: Option<CalloutKind>,
        checked_callout: bool,
        inner: ContainerState,
    },
    Details {
        id: String,
        summary: String,
        inner: ContainerState,
    },
    List {
        id: String,
        ordered: bool,
        start: u64,
        items: Vec<DisplayListItem>,
    },
    ListItem {
        checked: Option<bool>,
        inner: ContainerState,
        pending_inlines: InlineAccumulator,
    },
    Table(TableFrame),
}

/// Projects `markdown` directly from `pulldown-cmark` events into stable-keyed [`DisplayBlock`]s.
pub(super) fn project_markdown_events(markdown: &str, prefix: &str) -> Vec<DisplayBlock> {
    let mut stack = vec![BlockFrame::Document(ContainerState::new(prefix.to_owned()))];
    for event in Parser::new_ext(markdown, parser_options()) {
        handle_event(event, &mut stack);
    }
    close_open_details(&mut stack);
    match stack.into_iter().next() {
        Some(BlockFrame::Document(doc)) => doc.blocks,
        _ => Vec::new(),
    }
}

fn handle_event(event: Event<'_>, stack: &mut Vec<BlockFrame>) {
    match event {
        Event::Start(tag) => handle_start(tag, stack),
        Event::End(tag_end) => handle_end(tag_end, stack),
        Event::Text(text) => handle_text(text.as_ref(), stack),
        Event::Code(code) => {
            if let Some(acc) = active_inlines_mut(stack) {
                acc.push_code(code.into_string());
            }
        }
        Event::InlineMath(expr) => {
            if let Some(acc) = active_inlines_mut(stack) {
                acc.push_latex(expr.into_string());
            }
        }
        Event::DisplayMath(expr) => handle_display_math(expr.into_string(), stack),
        Event::Html(html) | Event::InlineHtml(html) => handle_html(html.as_ref(), stack),
        Event::SoftBreak => {
            if let Some(acc) = active_inlines_mut(stack) {
                acc.push_soft_break();
            }
        }
        Event::HardBreak => {
            if let Some(acc) = active_inlines_mut(stack) {
                acc.push_hard_break();
            }
        }
        Event::Rule => push_block_kind(DisplayBlockKind::Divider, stack),
        Event::TaskListMarker(checked) => {
            if let Some(BlockFrame::ListItem { checked: slot, .. }) = stack.last_mut() {
                *slot = Some(checked);
            }
        }
        Event::FootnoteReference(label) => {
            if let Some(acc) = active_inlines_mut(stack) {
                acc.push_text(&format!("[^{label}]"));
            }
        }
    }
}

fn handle_start(tag: Tag<'_>, stack: &mut Vec<BlockFrame>) {
    match tag {
        Tag::Heading { level, .. } => {
            flush_list_item_inlines(stack);
            stack.push(BlockFrame::Heading {
                level: heading_level_u8(level),
                inlines: InlineAccumulator::new(),
            });
        }
        Tag::Paragraph => {
            flush_list_item_inlines(stack);
            stack.push(BlockFrame::Paragraph(InlineAccumulator::new()));
        }
        Tag::CodeBlock(kind) => start_code_block(kind, stack),
        Tag::BlockQuote(_) => {
            flush_list_item_inlines(stack);
            let id = alloc_next_id(stack);
            let inner = ContainerState::new(format!("{id}:q"));
            stack.push(BlockFrame::BlockQuote {
                id,
                callout: None,
                checked_callout: false,
                inner,
            });
        }
        Tag::List(start) => {
            flush_list_item_inlines(stack);
            let id = alloc_next_id(stack);
            stack.push(BlockFrame::List {
                id,
                ordered: start.is_some(),
                start: start.unwrap_or(1),
                items: Vec::new(),
            });
        }
        Tag::Item => {
            let prefix = match stack.last() {
                Some(BlockFrame::List { id, items, .. }) => format!("{id}:li:{}", items.len()),
                _ => String::from("li:0"),
            };
            stack.push(BlockFrame::ListItem {
                checked: None,
                inner: ContainerState::new(prefix),
                pending_inlines: InlineAccumulator::new(),
            });
        }
        Tag::Table(aligns) => {
            flush_list_item_inlines(stack);
            stack.push(BlockFrame::Table(TableFrame::new(aligns)));
        }
        Tag::TableHead | Tag::TableRow | Tag::TableCell => {
            if let Some(BlockFrame::Table(table)) = stack.last_mut() {
                table.start_part(&tag);
            }
        }
        Tag::Emphasis | Tag::Strong | Tag::Strikethrough | Tag::Link { .. } | Tag::Image { .. } => {
            if let Some(acc) = active_inlines_mut(stack) {
                acc.start_tag(tag);
            }
        }
        _ => {}
    }
}

fn start_code_block(kind: CodeBlockKind<'_>, stack: &mut Vec<BlockFrame>) {
    flush_list_item_inlines(stack);
    let language = match kind {
        CodeBlockKind::Fenced(info) => info.split_whitespace().next().and_then(non_empty_opt),
        CodeBlockKind::Indented => None,
    };
    stack.push(BlockFrame::CodeBlock {
        language,
        buf: String::new(),
    });
}

fn handle_end(tag_end: TagEnd, stack: &mut Vec<BlockFrame>) {
    match tag_end {
        TagEnd::Heading(_) => {
            if let Some(BlockFrame::Heading { level, mut inlines }) = stack.pop() {
                let (runs, plain) = inlines.finish();
                let kind = DisplayBlockKind::Heading {
                    level: level.clamp(1, 6),
                    dir: detect_text_dir(&plain),
                    runs,
                    plain,
                };
                push_block_kind(kind, stack);
            }
        }
        TagEnd::Paragraph => {
            if let Some(BlockFrame::Paragraph(mut inlines)) = stack.pop() {
                let (runs, plain) = inlines.finish();
                if !runs.is_empty() {
                    emit_paragraph_or_details(runs, plain, stack);
                }
            }
        }
        TagEnd::CodeBlock => {
            if let Some(BlockFrame::CodeBlock { language, buf }) = stack.pop() {
                push_block_kind(build_code_block_kind(language, buf), stack);
            }
        }
        TagEnd::BlockQuote(_) => {
            close_open_details(stack);
            if let Some(BlockFrame::BlockQuote {
                id, callout, inner, ..
            }) = stack.pop()
            {
                let kind = DisplayBlockKind::BlockQuote {
                    callout,
                    blocks: inner.blocks,
                };
                push_prebuilt_block(DisplayBlock { id, kind }, stack);
            }
        }
        TagEnd::List(_) => {
            if let Some(BlockFrame::List {
                id,
                ordered,
                start,
                items,
            }) = stack.pop()
            {
                let kind = DisplayBlockKind::List {
                    ordered,
                    start,
                    items,
                };
                push_prebuilt_block(DisplayBlock { id, kind }, stack);
            }
        }
        TagEnd::Item => {
            flush_list_item_inlines(stack);
            close_open_details(stack);
            if let Some(BlockFrame::ListItem { checked, inner, .. }) = stack.pop()
                && let Some(BlockFrame::List { items, .. }) = stack.last_mut()
            {
                items.push(DisplayListItem {
                    checked,
                    blocks: inner.blocks,
                });
            }
        }
        TagEnd::TableCell | TagEnd::TableHead | TagEnd::TableRow => {
            if let Some(BlockFrame::Table(table)) = stack.last_mut() {
                table.end_part(tag_end);
            }
        }
        TagEnd::Table => {
            if let Some(BlockFrame::Table(table)) = stack.pop() {
                push_block_kind(table.finish(), stack);
            }
        }
        TagEnd::Emphasis
        | TagEnd::Strong
        | TagEnd::Strikethrough
        | TagEnd::Link
        | TagEnd::Image => {
            if let Some(acc) = active_inlines_mut(stack) {
                acc.end_tag(tag_end);
            }
        }
        _ => {}
    }
}

fn handle_text(text: &str, stack: &mut [BlockFrame]) {
    if let Some(BlockFrame::CodeBlock { buf, .. }) = stack.last_mut() {
        buf.push_str(text);
        return;
    }
    if let Some(acc) = active_inlines_mut(stack) {
        acc.push_text(text);
    }
}

fn handle_display_math(expression: String, stack: &mut Vec<BlockFrame>) {
    let kind = DisplayBlockKind::Latex { expression };
    if matches!(stack.last(), Some(BlockFrame::Paragraph(inlines)) if inlines.is_empty()) {
        stack.pop();
        push_block_kind(kind, stack);
        stack.push(BlockFrame::Paragraph(InlineAccumulator::new()));
    } else {
        push_block_kind(kind, stack);
    }
}

fn handle_html(raw: &str, stack: &mut Vec<BlockFrame>) {
    let trimmed = raw.trim();
    if trimmed.starts_with("<svg") && trimmed.ends_with("</svg>") {
        push_block_kind(
            DisplayBlockKind::Svg {
                source: trimmed.to_owned(),
            },
            stack,
        );
        return;
    }
    let at_block_container = matches!(
        stack.last(),
        Some(BlockFrame::Document(_) | BlockFrame::BlockQuote { .. } | BlockFrame::Details { .. })
    );
    let has_open_inline = active_inlines_mut(stack).is_some_and(|acc| acc.has_open_inline());
    if !has_open_inline && at_block_container {
        if !trimmed.is_empty() {
            let (runs, plain) = flatten_plain_text(trimmed);
            emit_paragraph_or_details(runs, plain, stack);
        }
    } else {
        handle_text(raw, stack);
    }
}

fn emit_paragraph_or_details(runs: Vec<DisplayRun>, plain: String, stack: &mut Vec<BlockFrame>) {
    if let Some(summary) = parse_details_open(&plain) {
        let id = alloc_next_id(stack);
        let inner = ContainerState::new(format!("{id}:d"));
        stack.push(BlockFrame::Details { id, summary, inner });
        return;
    }
    if let Some(BlockFrame::Details { summary, .. }) = stack.last_mut() {
        if is_details_close(&plain) {
            if let Some(BlockFrame::Details { id, summary, inner }) = stack.pop() {
                let kind = DisplayBlockKind::Details {
                    summary,
                    blocks: inner.blocks,
                };
                push_prebuilt_block(DisplayBlock { id, kind }, stack);
            }
            return;
        }
        if summary.is_empty()
            && let Some(found) = parse_summary_tag(&plain)
        {
            *summary = found;
            return;
        }
    }
    let kind = DisplayBlockKind::Paragraph {
        dir: detect_text_dir(&plain),
        runs,
        plain,
    };
    push_block_kind(kind, stack);
}

fn close_open_details(stack: &mut Vec<BlockFrame>) {
    while matches!(stack.last(), Some(BlockFrame::Details { .. })) {
        if let Some(BlockFrame::Details { id, summary, inner }) = stack.pop() {
            let kind = DisplayBlockKind::Details {
                summary,
                blocks: inner.blocks,
            };
            push_prebuilt_block(DisplayBlock { id, kind }, stack);
        }
    }
}

fn flush_list_item_inlines(stack: &mut Vec<BlockFrame>) {
    let finished = match stack.last_mut() {
        Some(BlockFrame::ListItem {
            pending_inlines, ..
        }) if !pending_inlines.is_empty() => Some(pending_inlines.finish()),
        _ => None,
    };
    if let Some((runs, plain)) = finished
        && !runs.is_empty()
    {
        emit_paragraph_or_details(runs, plain, stack);
    }
}

fn container_mut(stack: &mut [BlockFrame]) -> Option<&mut ContainerState> {
    match stack.last_mut() {
        Some(
            BlockFrame::Document(c)
            | BlockFrame::BlockQuote { inner: c, .. }
            | BlockFrame::Details { inner: c, .. }
            | BlockFrame::ListItem { inner: c, .. },
        ) => Some(c),
        _ => None,
    }
}

fn alloc_next_id(stack: &mut [BlockFrame]) -> String {
    container_mut(stack).map_or_else(|| String::from("b:0"), ContainerState::next_id)
}

fn push_block_kind(mut kind: DisplayBlockKind, stack: &mut Vec<BlockFrame>) {
    flush_list_item_inlines(stack);
    if let Some(BlockFrame::BlockQuote {
        callout,
        checked_callout,
        ..
    }) = stack.last_mut()
        && !*checked_callout
    {
        *checked_callout = true;
        if let DisplayBlockKind::Paragraph { runs, .. } = &mut kind
            && let Some(detected) = strip_callout_from_runs(runs)
        {
            *callout = Some(detected);
            if runs.is_empty() {
                return;
            }
            let updated_plain = rebuild_plain_from_runs(runs);
            let dir = detect_text_dir(&updated_plain);
            kind = DisplayBlockKind::Paragraph {
                dir,
                runs: std::mem::take(runs),
                plain: updated_plain,
            };
        }
    }
    let id = alloc_next_id(stack);
    push_prebuilt_block(DisplayBlock { id, kind }, stack);
}

fn push_prebuilt_block(block: DisplayBlock, stack: &mut [BlockFrame]) {
    if let Some(c) = container_mut(stack) {
        c.blocks.push(block);
    }
}

fn active_inlines_mut(stack: &mut [BlockFrame]) -> Option<&mut InlineAccumulator> {
    match stack.last_mut() {
        Some(
            BlockFrame::Heading { inlines, .. }
            | BlockFrame::Paragraph(inlines)
            | BlockFrame::ListItem {
                pending_inlines: inlines,
                ..
            },
        ) => Some(inlines),
        Some(BlockFrame::Table(table)) => Some(table.current_cell_mut()),
        _ => None,
    }
}
