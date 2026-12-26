//! Direct single-pass plain-text flattening from `pulldown-cmark` events without
//! allocating intermediate blocks or runs.

use pulldown_cmark::{CodeBlockKind, Event, Parser, Tag, TagEnd};

use super::parser_options;

struct ListFrame {
    ordered: bool,
    next_num: u64,
}

#[derive(Default)]
enum ActiveLeaf {
    #[default]
    None,
    Heading,
    Paragraph {
        has_content: bool,
    },
    CodeBlock {
        is_special: bool,
        ended_with_nl: bool,
    },
    TableCell,
}

#[derive(Default)]
struct PlainFlattener {
    list_stack: Vec<ListFrame>,
    item_bufs: Vec<String>,
    leaf: ActiveLeaf,
    table_cell_idx: usize,
    table_row_has_cells: bool,
    image_depth: usize,
}

pub(super) fn flatten_markdown_plain(markdown: &str, out: &mut String) {
    let mut state = PlainFlattener::default();
    for event in Parser::new_ext(markdown, parser_options()) {
        state.handle_event(event, out);
    }
}

impl PlainFlattener {
    fn target<'a>(&'a mut self, out: &'a mut String) -> &'a mut String {
        self.item_bufs.last_mut().unwrap_or(out)
    }

    fn handle_event(&mut self, event: Event<'_>, out: &mut String) {
        match event {
            Event::Start(tag) => self.handle_start(tag, out),
            Event::End(tag_end) => self.handle_end(tag_end, out),
            Event::Text(text) => self.handle_text(text.as_ref(), out),
            Event::Code(code) | Event::InlineMath(code) => {
                if self.image_depth == 0 {
                    self.mark_inline_content();
                    self.target(out).push_str(code.as_ref());
                }
            }
            Event::DisplayMath(expr) => {
                let target = self.target(out);
                target.push_str(expr.as_ref());
                target.push('\n');
            }
            Event::Html(html) | Event::InlineHtml(html) => self.handle_html(html.as_ref(), out),
            Event::SoftBreak => {
                if self.image_depth == 0 {
                    self.mark_inline_content();
                    self.target(out).push(' ');
                }
            }
            Event::HardBreak => {
                if self.image_depth == 0 {
                    self.mark_inline_content();
                    self.target(out).push('\n');
                }
            }
            Event::FootnoteReference(label) => {
                self.mark_inline_content();
                let target = self.target(out);
                target.push_str("[^");
                target.push_str(label.as_ref());
                target.push(']');
            }
            Event::Rule | Event::TaskListMarker(_) => {}
        }
    }

    fn mark_inline_content(&mut self) {
        if let ActiveLeaf::Paragraph { has_content } = &mut self.leaf {
            *has_content = true;
        }
    }

    fn handle_text(&mut self, text: &str, out: &mut String) {
        if let ActiveLeaf::CodeBlock { ended_with_nl, .. } = &mut self.leaf {
            *ended_with_nl = text.ends_with('\n');
            self.target(out).push_str(text);
            return;
        }
        self.mark_inline_content();
        self.target(out).push_str(text);
    }

    fn handle_html(&mut self, raw: &str, out: &mut String) {
        let trimmed = raw.trim();
        if trimmed.starts_with("<svg") && trimmed.ends_with("</svg>") {
            let target = self.target(out);
            target.push_str(trimmed);
            target.push('\n');
            return;
        }
        let in_inline = matches!(
            self.leaf,
            ActiveLeaf::Heading | ActiveLeaf::Paragraph { .. } | ActiveLeaf::TableCell
        ) || self.image_depth > 0
            || !self.item_bufs.is_empty();
        if in_inline {
            self.mark_inline_content();
            self.target(out).push_str(raw);
        } else if !trimmed.is_empty() {
            let target = self.target(out);
            target.push_str(trimmed);
            target.push('\n');
        }
    }

    fn ensure_item_newline(&mut self) {
        if let Some(buf) = self.item_bufs.last_mut()
            && !buf.is_empty()
            && !buf.ends_with('\n')
        {
            buf.push('\n');
        }
    }

    fn handle_start(&mut self, tag: Tag<'_>, out: &mut String) {
        match tag {
            Tag::Heading { .. } => {
                self.ensure_item_newline();
                self.leaf = ActiveLeaf::Heading;
            }
            Tag::Paragraph => {
                self.ensure_item_newline();
                self.leaf = ActiveLeaf::Paragraph { has_content: false };
            }
            Tag::CodeBlock(kind) => {
                self.ensure_item_newline();
                let is_special = matches!(
                    kind,
                    CodeBlockKind::Fenced(ref info)
                        if info
                            .split_whitespace()
                            .next()
                            .is_some_and(|lang| matches!(
                                lang.to_ascii_lowercase().as_str(),
                                "mermaid" | "svg" | "math" | "latex" | "tex"
                            ))
                );
                self.leaf = ActiveLeaf::CodeBlock {
                    is_special,
                    ended_with_nl: false,
                };
            }
            Tag::List(start) => {
                self.ensure_item_newline();
                self.list_stack.push(ListFrame {
                    ordered: start.is_some(),
                    next_num: start.unwrap_or(1),
                });
            }
            Tag::BlockQuote(_) | Tag::Table(_) => self.ensure_item_newline(),
            Tag::Item => self.item_bufs.push(String::new()),
            Tag::TableHead | Tag::TableRow => {
                self.table_cell_idx = 0;
                self.table_row_has_cells = false;
            }
            Tag::TableCell => {
                if self.table_cell_idx > 0 {
                    self.target(out).push(' ');
                }
                self.table_cell_idx = self.table_cell_idx.saturating_add(1);
                self.table_row_has_cells = true;
                self.leaf = ActiveLeaf::TableCell;
            }
            Tag::Image { .. } => self.image_depth = self.image_depth.saturating_add(1),
            _ => {}
        }
    }

    fn handle_end(&mut self, tag_end: TagEnd, out: &mut String) {
        match tag_end {
            TagEnd::Heading(_) => {
                self.leaf = ActiveLeaf::None;
                self.target(out).push('\n');
            }
            TagEnd::Paragraph => {
                let had_content = matches!(self.leaf, ActiveLeaf::Paragraph { has_content: true });
                self.leaf = ActiveLeaf::None;
                if had_content {
                    self.target(out).push('\n');
                }
            }
            TagEnd::CodeBlock => {
                let needs_nl = matches!(
                    self.leaf,
                    ActiveLeaf::CodeBlock {
                        is_special: true,
                        ..
                    } | ActiveLeaf::CodeBlock {
                        ended_with_nl: false,
                        ..
                    }
                );
                self.leaf = ActiveLeaf::None;
                if needs_nl {
                    self.target(out).push('\n');
                }
            }
            TagEnd::List(_) => {
                self.list_stack.pop();
            }
            TagEnd::Item => self.finish_list_item(out),
            TagEnd::TableHead | TagEnd::TableRow => {
                if self.table_row_has_cells {
                    self.target(out).push('\n');
                }
                self.table_row_has_cells = false;
            }
            TagEnd::TableCell => self.leaf = ActiveLeaf::None,
            TagEnd::Image => self.image_depth = self.image_depth.saturating_sub(1),
            _ => {}
        }
    }

    fn finish_list_item(&mut self, out: &mut String) {
        let Some(buf) = self.item_bufs.pop() else {
            return;
        };
        let Some(list) = self.list_stack.last_mut() else {
            return;
        };
        let ordered = list.ordered;
        let num = list.next_num;
        list.next_num = list.next_num.saturating_add(1);

        let text = buf.trim();
        if text.is_empty() {
            return;
        }
        let target = self.target(out);
        if ordered {
            use std::fmt::Write;
            if write!(target, "{num}. ").is_err() {
                return;
            }
        } else {
            target.push_str("- ");
        }
        target.push_str(text);
        target.push('\n');
    }
}
