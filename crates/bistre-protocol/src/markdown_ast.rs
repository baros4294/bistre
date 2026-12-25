//! Typed Markdown-to-AST projection powered by `pulldown-cmark`.
//!
//! Produces serializable block and inline AST nodes for thin UI renderers,
//! preserving Mermaid diagrams, inline SVG blocks, and LaTeX display/inline
//! math as first-class typed variants.

use serde::{Deserialize, Serialize};

/// Schema version of the projected Markdown AST payload.
pub const MARKDOWN_AST_SCHEMA_VERSION: u32 = 1;

/// Top-level projected Markdown document.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct MarkdownDocument {
    pub schema_version: u32,
    pub blocks: Vec<MarkdownBlock>,
}

/// Column alignment in a Markdown table.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MarkdownTableAlignment {
    #[default]
    None,
    Left,
    Center,
    Right,
    #[serde(other)]
    Unknown,
}

/// A single table row consisting of cells of inline nodes.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct MarkdownTableRow {
    pub cells: Vec<Vec<MarkdownInline>>,
}

/// A single list item containing block children and an optional task checkbox state.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct MarkdownListItem {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub checked: Option<bool>,
    pub blocks: Vec<MarkdownBlock>,
}

/// Typed block-level Markdown AST node.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum MarkdownBlock {
    Heading {
        level: u8,
        inlines: Vec<MarkdownInline>,
    },
    Paragraph {
        inlines: Vec<MarkdownInline>,
    },
    CodeBlock {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        language: Option<String>,
        code: String,
    },
    MermaidBlock {
        source: String,
    },
    SvgBlock {
        source: String,
    },
    LatexBlock {
        expression: String,
    },
    BlockQuote {
        blocks: Vec<MarkdownBlock>,
    },
    List {
        ordered: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        start: Option<u64>,
        items: Vec<MarkdownListItem>,
    },
    Table {
        alignments: Vec<MarkdownTableAlignment>,
        header: Vec<Vec<MarkdownInline>>,
        rows: Vec<MarkdownTableRow>,
    },
    ThematicBreak,
    #[serde(other)]
    Unknown,
}

/// Typed inline-level Markdown AST node.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum MarkdownInline {
    Text {
        text: String,
    },
    Code {
        code: String,
    },
    Latex {
        expression: String,
    },
    Emphasis {
        children: Vec<MarkdownInline>,
    },
    Strong {
        children: Vec<MarkdownInline>,
    },
    Strikethrough {
        children: Vec<MarkdownInline>,
    },
    Link {
        url: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        title: Option<String>,
        children: Vec<MarkdownInline>,
    },
    Image {
        url: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        title: Option<String>,
        alt: String,
    },
    SoftBreak,
    HardBreak,
    #[serde(other)]
    Unknown,
}

#[cfg(feature = "markdown")]
pub use parser::parse_markdown_ast;

#[cfg(feature = "markdown")]
mod parser {
    use super::{
        MARKDOWN_AST_SCHEMA_VERSION, MarkdownBlock, MarkdownDocument, MarkdownInline,
        MarkdownListItem, MarkdownTableAlignment, MarkdownTableRow,
    };
    use pulldown_cmark::{
        Alignment, CodeBlockKind, Event, HeadingLevel, Options, Parser, Tag, TagEnd,
    };

    enum BlockFrame {
        Document(Vec<MarkdownBlock>),
        Heading {
            level: u8,
            inlines: Vec<MarkdownInline>,
        },
        Paragraph(Vec<MarkdownInline>),
        CodeBlock {
            language: Option<String>,
            buf: String,
        },
        BlockQuote(Vec<MarkdownBlock>),
        List {
            ordered: bool,
            start: Option<u64>,
            items: Vec<MarkdownListItem>,
        },
        ListItem {
            checked: Option<bool>,
            blocks: Vec<MarkdownBlock>,
            pending_inlines: Vec<MarkdownInline>,
        },
        Table {
            alignments: Vec<MarkdownTableAlignment>,
            header: Vec<Vec<MarkdownInline>>,
            rows: Vec<MarkdownTableRow>,
            in_head: bool,
            current_row: Vec<Vec<MarkdownInline>>,
            current_cell: Vec<MarkdownInline>,
        },
    }

    enum InlineFrame {
        Emphasis(Vec<MarkdownInline>),
        Strong(Vec<MarkdownInline>),
        Strikethrough(Vec<MarkdownInline>),
        Link {
            url: String,
            title: Option<String>,
            children: Vec<MarkdownInline>,
        },
        Image {
            url: String,
            title: Option<String>,
            alt: String,
        },
    }

    /// Parses `markdown` into a typed [`MarkdownDocument`] using `pulldown-cmark`.
    #[must_use]
    pub fn parse_markdown_ast(markdown: &str) -> MarkdownDocument {
        let mut options = Options::empty();
        options.insert(Options::ENABLE_TABLES);
        options.insert(Options::ENABLE_STRIKETHROUGH);
        options.insert(Options::ENABLE_TASKLISTS);
        options.insert(Options::ENABLE_MATH);

        let mut block_stack: Vec<BlockFrame> = vec![BlockFrame::Document(Vec::new())];
        let mut inline_stack: Vec<InlineFrame> = Vec::new();

        for event in Parser::new_ext(markdown, options) {
            match event {
                Event::Start(tag) => handle_start(tag, &mut block_stack, &mut inline_stack),
                Event::End(tag_end) => handle_end(tag_end, &mut block_stack, &mut inline_stack),
                Event::Text(text) => push_text(text.as_ref(), &mut block_stack, &mut inline_stack),
                Event::Code(code) => push_inline(
                    MarkdownInline::Code {
                        code: code.into_string(),
                    },
                    &mut block_stack,
                    &mut inline_stack,
                ),
                Event::InlineMath(expr) => push_inline(
                    MarkdownInline::Latex {
                        expression: expr.into_string(),
                    },
                    &mut block_stack,
                    &mut inline_stack,
                ),
                Event::DisplayMath(expr) => {
                    let block = MarkdownBlock::LatexBlock {
                        expression: expr.into_string(),
                    };
                    if matches!(block_stack.last(), Some(BlockFrame::Paragraph(v)) if v.is_empty())
                    {
                        block_stack.pop();
                        push_block(block, &mut block_stack);
                        block_stack.push(BlockFrame::Paragraph(Vec::new()));
                    } else {
                        push_block(block, &mut block_stack);
                    }
                }
                Event::Html(html) | Event::InlineHtml(html) => {
                    let raw = html.as_ref();
                    let trimmed = raw.trim();
                    if trimmed.starts_with("<svg") && trimmed.ends_with("</svg>") {
                        push_block(
                            MarkdownBlock::SvgBlock {
                                source: trimmed.to_owned(),
                            },
                            &mut block_stack,
                        );
                    } else if inline_stack.is_empty()
                        && matches!(
                            block_stack.last(),
                            Some(BlockFrame::Document(_) | BlockFrame::BlockQuote(_))
                        )
                    {
                        if !trimmed.is_empty() {
                            push_block(
                                MarkdownBlock::Paragraph {
                                    inlines: vec![MarkdownInline::Text {
                                        text: trimmed.to_owned(),
                                    }],
                                },
                                &mut block_stack,
                            );
                        }
                    } else {
                        push_text(raw, &mut block_stack, &mut inline_stack);
                    }
                }
                Event::SoftBreak => push_inline(
                    MarkdownInline::SoftBreak,
                    &mut block_stack,
                    &mut inline_stack,
                ),
                Event::HardBreak => push_inline(
                    MarkdownInline::HardBreak,
                    &mut block_stack,
                    &mut inline_stack,
                ),
                Event::Rule => push_block(MarkdownBlock::ThematicBreak, &mut block_stack),
                Event::TaskListMarker(checked) => {
                    if let Some(BlockFrame::ListItem { checked: slot, .. }) = block_stack.last_mut()
                    {
                        *slot = Some(checked);
                    }
                }
                Event::FootnoteReference(label) => push_inline(
                    MarkdownInline::Text {
                        text: format!("[^{label}]"),
                    },
                    &mut block_stack,
                    &mut inline_stack,
                ),
            }
        }

        let blocks = match block_stack.into_iter().next() {
            Some(BlockFrame::Document(blocks)) => blocks,
            _ => Vec::new(),
        };

        MarkdownDocument {
            schema_version: MARKDOWN_AST_SCHEMA_VERSION,
            blocks,
        }
    }

    fn heading_level_u8(level: HeadingLevel) -> u8 {
        match level {
            HeadingLevel::H1 => 1,
            HeadingLevel::H2 => 2,
            HeadingLevel::H3 => 3,
            HeadingLevel::H4 => 4,
            HeadingLevel::H5 => 5,
            HeadingLevel::H6 => 6,
        }
    }

    fn map_alignment(a: Alignment) -> MarkdownTableAlignment {
        match a {
            Alignment::None => MarkdownTableAlignment::None,
            Alignment::Left => MarkdownTableAlignment::Left,
            Alignment::Center => MarkdownTableAlignment::Center,
            Alignment::Right => MarkdownTableAlignment::Right,
        }
    }

    fn non_empty_opt(s: &str) -> Option<String> {
        let trimmed = s.trim();
        (!trimmed.is_empty()).then(|| trimmed.to_owned())
    }

    fn handle_start(
        tag: Tag<'_>,
        block_stack: &mut Vec<BlockFrame>,
        inline_stack: &mut Vec<InlineFrame>,
    ) {
        match tag {
            Tag::Heading { level, .. } => block_stack.push(BlockFrame::Heading {
                level: heading_level_u8(level),
                inlines: Vec::new(),
            }),
            Tag::Paragraph => block_stack.push(BlockFrame::Paragraph(Vec::new())),
            Tag::CodeBlock(kind) => {
                let language = match kind {
                    CodeBlockKind::Fenced(info) => {
                        info.split_whitespace().next().and_then(non_empty_opt)
                    }
                    CodeBlockKind::Indented => None,
                };
                block_stack.push(BlockFrame::CodeBlock {
                    language,
                    buf: String::new(),
                });
            }
            Tag::BlockQuote(_) => block_stack.push(BlockFrame::BlockQuote(Vec::new())),
            Tag::List(start) => block_stack.push(BlockFrame::List {
                ordered: start.is_some(),
                start,
                items: Vec::new(),
            }),
            Tag::Item => block_stack.push(BlockFrame::ListItem {
                checked: None,
                blocks: Vec::new(),
                pending_inlines: Vec::new(),
            }),
            Tag::Table(aligns) => block_stack.push(BlockFrame::Table {
                alignments: aligns.into_iter().map(map_alignment).collect(),
                header: Vec::new(),
                rows: Vec::new(),
                in_head: false,
                current_row: Vec::new(),
                current_cell: Vec::new(),
            }),
            Tag::TableHead => {
                if let Some(BlockFrame::Table { in_head, .. }) = block_stack.last_mut() {
                    *in_head = true;
                }
            }
            Tag::TableRow => {
                if let Some(BlockFrame::Table { current_row, .. }) = block_stack.last_mut() {
                    current_row.clear();
                }
            }
            Tag::TableCell => {
                if let Some(BlockFrame::Table { current_cell, .. }) = block_stack.last_mut() {
                    current_cell.clear();
                }
            }
            Tag::Emphasis => inline_stack.push(InlineFrame::Emphasis(Vec::new())),
            Tag::Strong => inline_stack.push(InlineFrame::Strong(Vec::new())),
            Tag::Strikethrough => inline_stack.push(InlineFrame::Strikethrough(Vec::new())),
            Tag::Link {
                dest_url, title, ..
            } => inline_stack.push(InlineFrame::Link {
                url: dest_url.into_string(),
                title: non_empty_opt(title.as_ref()),
                children: Vec::new(),
            }),
            Tag::Image {
                dest_url, title, ..
            } => inline_stack.push(InlineFrame::Image {
                url: dest_url.into_string(),
                title: non_empty_opt(title.as_ref()),
                alt: String::new(),
            }),
            _ => {}
        }
    }

    fn build_code_block(language: Option<String>, code: String) -> MarkdownBlock {
        match language.as_deref().map(str::to_ascii_lowercase).as_deref() {
            Some("mermaid") => MarkdownBlock::MermaidBlock { source: code },
            Some("svg") => MarkdownBlock::SvgBlock { source: code },
            Some("math" | "latex" | "tex") => MarkdownBlock::LatexBlock { expression: code },
            _ => MarkdownBlock::CodeBlock { language, code },
        }
    }

    fn handle_end(
        tag_end: TagEnd,
        block_stack: &mut Vec<BlockFrame>,
        inline_stack: &mut Vec<InlineFrame>,
    ) {
        match tag_end {
            TagEnd::Heading(_) => {
                if let Some(BlockFrame::Heading { level, inlines }) = block_stack.pop() {
                    push_block(MarkdownBlock::Heading { level, inlines }, block_stack);
                }
            }
            TagEnd::Paragraph => {
                if let Some(BlockFrame::Paragraph(inlines)) = block_stack.pop()
                    && !inlines.is_empty()
                {
                    push_block(MarkdownBlock::Paragraph { inlines }, block_stack);
                }
            }
            TagEnd::CodeBlock => {
                if let Some(BlockFrame::CodeBlock { language, buf }) = block_stack.pop() {
                    push_block(build_code_block(language, buf), block_stack);
                }
            }
            TagEnd::BlockQuote(_) => {
                if let Some(BlockFrame::BlockQuote(blocks)) = block_stack.pop() {
                    push_block(MarkdownBlock::BlockQuote { blocks }, block_stack);
                }
            }
            TagEnd::List(_) => {
                if let Some(BlockFrame::List {
                    ordered,
                    start,
                    items,
                }) = block_stack.pop()
                {
                    push_block(
                        MarkdownBlock::List {
                            ordered,
                            start,
                            items,
                        },
                        block_stack,
                    );
                }
            }
            TagEnd::Item => {
                if let Some(BlockFrame::ListItem {
                    checked,
                    mut blocks,
                    pending_inlines,
                }) = block_stack.pop()
                {
                    if !pending_inlines.is_empty() {
                        blocks.push(MarkdownBlock::Paragraph {
                            inlines: pending_inlines,
                        });
                    }
                    if let Some(BlockFrame::List { items, .. }) = block_stack.last_mut() {
                        items.push(MarkdownListItem { checked, blocks });
                    }
                }
            }
            TagEnd::TableCell => {
                if let Some(BlockFrame::Table {
                    in_head,
                    header,
                    current_row,
                    current_cell,
                    ..
                }) = block_stack.last_mut()
                {
                    let cell = std::mem::take(current_cell);
                    if *in_head {
                        header.push(cell);
                    } else {
                        current_row.push(cell);
                    }
                }
            }
            TagEnd::TableHead => {
                if let Some(BlockFrame::Table { in_head, .. }) = block_stack.last_mut() {
                    *in_head = false;
                }
            }
            TagEnd::TableRow => {
                if let Some(BlockFrame::Table {
                    rows, current_row, ..
                }) = block_stack.last_mut()
                {
                    let cells = std::mem::take(current_row);
                    if !cells.is_empty() {
                        rows.push(MarkdownTableRow { cells });
                    }
                }
            }
            TagEnd::Table => {
                if let Some(BlockFrame::Table {
                    alignments,
                    header,
                    rows,
                    ..
                }) = block_stack.pop()
                {
                    push_block(
                        MarkdownBlock::Table {
                            alignments,
                            header,
                            rows,
                        },
                        block_stack,
                    );
                }
            }
            TagEnd::Emphasis => {
                if let Some(InlineFrame::Emphasis(children)) = inline_stack.pop() {
                    push_inline(
                        MarkdownInline::Emphasis { children },
                        block_stack,
                        inline_stack,
                    );
                }
            }
            TagEnd::Strong => {
                if let Some(InlineFrame::Strong(children)) = inline_stack.pop() {
                    push_inline(
                        MarkdownInline::Strong { children },
                        block_stack,
                        inline_stack,
                    );
                }
            }
            TagEnd::Strikethrough => {
                if let Some(InlineFrame::Strikethrough(children)) = inline_stack.pop() {
                    push_inline(
                        MarkdownInline::Strikethrough { children },
                        block_stack,
                        inline_stack,
                    );
                }
            }
            TagEnd::Link => {
                if let Some(InlineFrame::Link {
                    url,
                    title,
                    children,
                }) = inline_stack.pop()
                {
                    push_inline(
                        MarkdownInline::Link {
                            url,
                            title,
                            children,
                        },
                        block_stack,
                        inline_stack,
                    );
                }
            }
            TagEnd::Image => {
                if let Some(InlineFrame::Image { url, title, alt }) = inline_stack.pop() {
                    push_inline(
                        MarkdownInline::Image { url, title, alt },
                        block_stack,
                        inline_stack,
                    );
                }
            }
            _ => {}
        }
    }

    fn push_block(block: MarkdownBlock, block_stack: &mut [BlockFrame]) {
        match block_stack.last_mut() {
            Some(BlockFrame::Document(blocks) | BlockFrame::BlockQuote(blocks)) => {
                blocks.push(block);
            }
            Some(BlockFrame::ListItem {
                blocks,
                pending_inlines,
                ..
            }) => {
                if !pending_inlines.is_empty() {
                    let inlines = std::mem::take(pending_inlines);
                    blocks.push(MarkdownBlock::Paragraph { inlines });
                }
                blocks.push(block);
            }
            _ => {}
        }
    }

    fn push_text(text: &str, block_stack: &mut [BlockFrame], inline_stack: &mut [InlineFrame]) {
        if let Some(BlockFrame::CodeBlock { buf, .. }) = block_stack.last_mut() {
            buf.push_str(text);
            return;
        }
        if let Some(InlineFrame::Image { alt, .. }) = inline_stack.last_mut() {
            alt.push_str(text);
            return;
        }
        push_inline(
            MarkdownInline::Text {
                text: text.to_owned(),
            },
            block_stack,
            inline_stack,
        );
    }

    fn push_inline(
        node: MarkdownInline,
        block_stack: &mut [BlockFrame],
        inline_stack: &mut [InlineFrame],
    ) {
        if let Some(frame) = inline_stack.last_mut() {
            match frame {
                InlineFrame::Emphasis(v)
                | InlineFrame::Strong(v)
                | InlineFrame::Strikethrough(v)
                | InlineFrame::Link { children: v, .. } => v.push(node),
                InlineFrame::Image { alt, .. } => {
                    if let MarkdownInline::Text { text } = node {
                        alt.push_str(&text);
                    }
                }
            }
            return;
        }
        if let Some(
            BlockFrame::Heading { inlines, .. }
            | BlockFrame::Paragraph(inlines)
            | BlockFrame::ListItem {
                pending_inlines: inlines,
                ..
            }
            | BlockFrame::Table {
                current_cell: inlines,
                ..
            },
        ) = block_stack.last_mut()
        {
            inlines.push(node);
        }
    }
}

#[cfg(all(test, feature = "markdown"))]
mod tests {
    use super::*;

    #[test]
    fn projects_headings_mermaid_svg_latex_and_inline_math() {
        let md = "# Title\n\nInline $E=mc^2$ and **bold**.\n\n```mermaid\ngraph TD;\nA-->B;\n```\n\n```svg\n<svg></svg>\n```\n\n$$\n\\int_0^1 x dx\n$$\n";
        let doc = parse_markdown_ast(md);
        assert_eq!(doc.schema_version, MARKDOWN_AST_SCHEMA_VERSION);
        assert!(matches!(
            doc.blocks.first(),
            Some(MarkdownBlock::Heading { level: 1, .. })
        ));
        assert!(doc.blocks.iter().any(|b| matches!(
            b,
            MarkdownBlock::MermaidBlock { source } if source.contains("graph TD;")
        )));
        assert!(doc.blocks.iter().any(|b| matches!(
            b,
            MarkdownBlock::SvgBlock { source } if source.contains("<svg>")
        )));
        assert!(doc.blocks.iter().any(|b| matches!(
            b,
            MarkdownBlock::LatexBlock { expression } if expression.contains("\\int_0^1")
        )));
        let has_inline_math = doc.blocks.iter().any(|b| {
            if let MarkdownBlock::Paragraph { inlines } = b {
                inlines.iter().any(
                    |i| matches!(i, MarkdownInline::Latex { expression } if expression == "E=mc^2"),
                )
            } else {
                false
            }
        });
        assert!(has_inline_math);
    }

    #[test]
    fn projects_tables_and_task_lists() -> Result<(), Box<dyn std::error::Error>> {
        let md = "| A | B |\n| :--- | ---: |\n| 1 | 2 |\n\n- [x] Done\n- [ ] Todo\n";
        let doc = parse_markdown_ast(md);
        assert!(doc.blocks.iter().any(|b| matches!(
            b,
            MarkdownBlock::Table { alignments, header, rows }
            if alignments.len() == 2 && header.len() == 2 && rows.len() == 1
        )));
        assert!(doc.blocks.iter().any(|b| matches!(
            b,
            MarkdownBlock::List { ordered: false, items, .. }
            if items.len() == 2
                && items.first().and_then(|i| i.checked) == Some(true)
                && items.get(1).and_then(|i| i.checked) == Some(false)
        )));
        let json = serde_json::to_string(&doc)?;
        let decoded: MarkdownDocument = serde_json::from_str(&json)?;
        assert_eq!(decoded, doc);
        Ok(())
    }
}
