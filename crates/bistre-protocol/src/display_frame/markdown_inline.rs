//! Direct single-pass inline run accumulator from `pulldown-cmark` events with
//! bare-URL autolinking and safe URL scheme filtering.

use super::{DisplayRun, DisplayRunKind, RUN_STYLE_BOLD, RUN_STYLE_ITALIC, RUN_STYLE_STRIKE};

struct LinkFrame {
    url: String,
    title: Option<String>,
    outer_style: u8,
    runs: Vec<DisplayRun>,
    label: String,
}

struct ImageFrame {
    url: String,
    title: Option<String>,
    alt: String,
}

/// Accumulates `pulldown-cmark` inline events directly into flat [`DisplayRun`]
/// lists and plain text without constructing an intermediate inline AST.
#[derive(Default)]
pub(super) struct InlineAccumulator {
    runs: Vec<DisplayRun>,
    plain: String,
    bold_depth: u16,
    italic_depth: u16,
    strike_depth: u16,
    pending_text: String,
    pending_text_style: u8,
    link_stack: Vec<LinkFrame>,
    image_stack: Vec<ImageFrame>,
}

impl InlineAccumulator {
    pub(super) fn new() -> Self {
        Self::default()
    }

    pub(super) fn is_empty(&self) -> bool {
        self.runs.is_empty()
            && self.pending_text.is_empty()
            && self.link_stack.is_empty()
            && self.image_stack.is_empty()
    }

    pub(super) fn has_open_inline(&self) -> bool {
        self.bold_depth > 0
            || self.italic_depth > 0
            || self.strike_depth > 0
            || !self.link_stack.is_empty()
            || !self.image_stack.is_empty()
    }

    pub(super) fn clear(&mut self) {
        self.runs.clear();
        self.plain.clear();
        self.bold_depth = 0;
        self.italic_depth = 0;
        self.strike_depth = 0;
        self.pending_text.clear();
        self.pending_text_style = 0;
        self.link_stack.clear();
        self.image_stack.clear();
    }

    pub(super) fn finish(&mut self) -> (Vec<DisplayRun>, String) {
        self.flush_pending_text();
        while !self.image_stack.is_empty() {
            self.end_image();
        }
        while !self.link_stack.is_empty() {
            self.end_link();
        }
        self.bold_depth = 0;
        self.italic_depth = 0;
        self.strike_depth = 0;
        self.pending_text_style = 0;
        (
            std::mem::take(&mut self.runs),
            std::mem::take(&mut self.plain),
        )
    }

    fn current_style(&self) -> u8 {
        let mut style = 0;
        if self.bold_depth > 0 {
            style |= RUN_STYLE_BOLD;
        }
        if self.italic_depth > 0 {
            style |= RUN_STYLE_ITALIC;
        }
        if self.strike_depth > 0 {
            style |= RUN_STYLE_STRIKE;
        }
        style
    }

    fn target_mut(&mut self) -> (&mut Vec<DisplayRun>, &mut String) {
        if let Some(link) = self.link_stack.last_mut() {
            (&mut link.runs, &mut link.label)
        } else {
            (&mut self.runs, &mut self.plain)
        }
    }

    fn flush_pending_text(&mut self) {
        if self.pending_text.is_empty() {
            return;
        }
        let text = std::mem::take(&mut self.pending_text);
        let style = self.pending_text_style;
        let (runs, plain) = self.target_mut();
        plain.push_str(&text);
        push_text_with_bare_urls(&text, style, runs);
    }

    pub(super) fn push_text(&mut self, text: &str) {
        if let Some(image) = self.image_stack.last_mut() {
            image.alt.push_str(text);
            return;
        }
        let style = self.current_style();
        if !self.pending_text.is_empty() && self.pending_text_style != style {
            self.flush_pending_text();
        }
        self.pending_text_style = style;
        self.pending_text.push_str(text);
    }

    pub(super) fn push_code(&mut self, code: String) {
        if !self.image_stack.is_empty() {
            return;
        }
        self.flush_pending_text();
        let style = self.current_style();
        let (runs, plain) = self.target_mut();
        plain.push_str(&code);
        runs.push(DisplayRun {
            kind: DisplayRunKind::Code,
            text: code,
            style,
            url: None,
            title: None,
        });
    }

    pub(super) fn push_latex(&mut self, expression: String) {
        if !self.image_stack.is_empty() {
            return;
        }
        self.flush_pending_text();
        let style = self.current_style();
        let (runs, plain) = self.target_mut();
        plain.push_str(&expression);
        runs.push(DisplayRun {
            kind: DisplayRunKind::Latex,
            text: expression,
            style,
            url: None,
            title: None,
        });
    }

    pub(super) fn push_soft_break(&mut self) {
        if !self.image_stack.is_empty() {
            return;
        }
        self.flush_pending_text();
        let (runs, plain) = self.target_mut();
        plain.push(' ');
        runs.push(DisplayRun {
            kind: DisplayRunKind::SoftBreak,
            ..DisplayRun::default()
        });
    }

    pub(super) fn push_hard_break(&mut self) {
        if !self.image_stack.is_empty() {
            return;
        }
        self.flush_pending_text();
        let (runs, plain) = self.target_mut();
        plain.push('\n');
        runs.push(DisplayRun {
            kind: DisplayRunKind::HardBreak,
            ..DisplayRun::default()
        });
    }

    pub(super) fn start_tag(&mut self, tag: pulldown_cmark::Tag<'_>) {
        match tag {
            pulldown_cmark::Tag::Emphasis => {
                self.flush_pending_text();
                self.italic_depth = self.italic_depth.saturating_add(1);
            }
            pulldown_cmark::Tag::Strong => {
                self.flush_pending_text();
                self.bold_depth = self.bold_depth.saturating_add(1);
            }
            pulldown_cmark::Tag::Strikethrough => {
                self.flush_pending_text();
                self.strike_depth = self.strike_depth.saturating_add(1);
            }
            pulldown_cmark::Tag::Link {
                dest_url, title, ..
            } => {
                self.flush_pending_text();
                let outer_style = self.current_style();
                self.link_stack.push(LinkFrame {
                    url: dest_url.into_string(),
                    title: non_empty_title(title.as_ref()),
                    outer_style,
                    runs: Vec::new(),
                    label: String::new(),
                });
            }
            pulldown_cmark::Tag::Image {
                dest_url, title, ..
            } => {
                self.flush_pending_text();
                self.image_stack.push(ImageFrame {
                    url: dest_url.into_string(),
                    title: non_empty_title(title.as_ref()),
                    alt: String::new(),
                });
            }
            _ => {}
        }
    }

    pub(super) fn end_tag(&mut self, tag_end: pulldown_cmark::TagEnd) {
        match tag_end {
            pulldown_cmark::TagEnd::Emphasis => {
                self.flush_pending_text();
                self.italic_depth = self.italic_depth.saturating_sub(1);
            }
            pulldown_cmark::TagEnd::Strong => {
                self.flush_pending_text();
                self.bold_depth = self.bold_depth.saturating_sub(1);
            }
            pulldown_cmark::TagEnd::Strikethrough => {
                self.flush_pending_text();
                self.strike_depth = self.strike_depth.saturating_sub(1);
            }
            pulldown_cmark::TagEnd::Link => self.end_link(),
            pulldown_cmark::TagEnd::Image => self.end_image(),
            _ => {}
        }
    }

    fn end_link(&mut self) {
        self.flush_pending_text();
        let Some(frame) = self.link_stack.pop() else {
            return;
        };
        if !self.image_stack.is_empty() {
            return;
        }
        let (runs, plain) = self.target_mut();
        if !is_allowed_link_scheme(&frame.url) {
            let literal = format!("[{}]({})", frame.label, frame.url);
            plain.push_str(&literal);
            runs.push(DisplayRun {
                kind: DisplayRunKind::Text,
                text: literal,
                style: frame.outer_style,
                url: None,
                title: None,
            });
            return;
        }
        plain.push_str(&frame.label);
        if frame.runs.is_empty() {
            runs.push(DisplayRun {
                kind: DisplayRunKind::Link,
                text: if frame.label.is_empty() {
                    frame.url.clone()
                } else {
                    frame.label
                },
                style: frame.outer_style,
                url: Some(frame.url),
                title: frame.title,
            });
            return;
        }
        let mut frame = frame;
        if frame.runs.len() == 1 {
            if let Some(mut single) = frame.runs.pop() {
                single.kind = DisplayRunKind::Link;
                single.url = Some(frame.url);
                if single.title.is_none() {
                    single.title = frame.title;
                }
                runs.push(single);
            }
            return;
        }
        for mut run in frame.runs {
            run.kind = DisplayRunKind::Link;
            run.url = Some(frame.url.clone());
            if run.title.is_none() {
                run.title.clone_from(&frame.title);
            }
            runs.push(run);
        }
    }

    fn end_image(&mut self) {
        let Some(frame) = self.image_stack.pop() else {
            return;
        };
        if let Some(parent_img) = self.image_stack.last_mut() {
            parent_img.alt.push_str(&frame.alt);
            return;
        }
        let style = self.current_style();
        let (runs, plain) = self.target_mut();
        plain.push_str(&frame.alt);
        runs.push(DisplayRun {
            kind: DisplayRunKind::Image,
            text: frame.alt,
            style,
            url: Some(frame.url),
            title: frame.title,
        });
    }
}

/// Flattens a single plain text string into runs with bare-URL autolinking.
pub(super) fn flatten_plain_text(text: &str) -> (Vec<DisplayRun>, String) {
    let mut runs = Vec::new();
    push_text_with_bare_urls(text, 0, &mut runs);
    (runs, text.to_owned())
}

fn non_empty_title(s: &str) -> Option<String> {
    let trimmed = s.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}

/// Returns `true` when `url` uses an allowed link scheme (`http`, `https`, `mailto`, or relative).
/// Rejects ASCII control characters (including tabs/newlines that browsers strip before parsing
/// schemes such as `java\tscript:`) and any non-allowlisted scheme before the first `/`, `?`, or `#`.
pub(super) fn is_allowed_link_scheme(url: &str) -> bool {
    let trimmed = url.trim();
    if trimmed.bytes().any(|b| b < 0x20 || b == 0x7F) {
        return false;
    }
    let prefix_end = trimmed.find(['/', '?', '#']).unwrap_or(trimmed.len());
    let head = trimmed.get(..prefix_end).unwrap_or(trimmed);
    let Some((scheme, _)) = head.split_once(':') else {
        return true;
    };
    scheme.eq_ignore_ascii_case("http")
        || scheme.eq_ignore_ascii_case("https")
        || scheme.eq_ignore_ascii_case("mailto")
}

fn push_text_with_bare_urls(text: &str, style: u8, runs: &mut Vec<DisplayRun>) {
    let mut rest = text;
    while let Some(rel_idx) = find_http_start(rest) {
        if let Some(prefix) = rest.get(..rel_idx)
            && !prefix.is_empty()
        {
            runs.push(DisplayRun {
                kind: DisplayRunKind::Text,
                text: prefix.to_owned(),
                style,
                url: None,
                title: None,
            });
        }
        let Some(after) = rest.get(rel_idx..) else {
            break;
        };
        let token_len = after.find(char::is_whitespace).unwrap_or(after.len());
        let Some(raw_token) = after.get(..token_len) else {
            break;
        };
        let trimmed = trim_bare_url(raw_token);
        if trimmed.is_empty() {
            runs.push(DisplayRun {
                kind: DisplayRunKind::Text,
                text: raw_token.to_owned(),
                style,
                url: None,
                title: None,
            });
            rest = after.get(token_len..).unwrap_or("");
        } else {
            runs.push(DisplayRun {
                kind: DisplayRunKind::Link,
                text: trimmed.to_owned(),
                style,
                url: Some(trimmed.to_owned()),
                title: None,
            });
            rest = after.get(trimmed.len()..).unwrap_or("");
        }
    }
    if !rest.is_empty() {
        runs.push(DisplayRun {
            kind: DisplayRunKind::Text,
            text: rest.to_owned(),
            style,
            url: None,
            title: None,
        });
    }
}

/// Trims trailing sentence punctuation and unmatched closing delimiters from a
/// bare URL candidate while preserving balanced parentheses, brackets, and
/// braces inside the URL.
///
/// Returns an empty slice if trimming leaves only the `http://` or `https://`
/// scheme with no authority/path.
pub(super) fn trim_bare_url(candidate: &str) -> &str {
    let mut open_paren: usize = 0;
    let mut close_paren: usize = 0;
    let mut open_bracket: usize = 0;
    let mut close_bracket: usize = 0;
    let mut open_brace: usize = 0;
    let mut close_brace: usize = 0;

    for ch in candidate.chars() {
        match ch {
            '(' => open_paren += 1,
            ')' => close_paren += 1,
            '[' => open_bracket += 1,
            ']' => close_bracket += 1,
            '{' => open_brace += 1,
            '}' => close_brace += 1,
            _ => {}
        }
    }

    let mut end = candidate.len();
    while let Some(last) = candidate.get(..end).and_then(|s| s.chars().next_back()) {
        if is_trailing_sentence_punctuation(last) {
            end -= last.len_utf8();
        } else if last == ')' && close_paren > open_paren {
            close_paren -= 1;
            end -= 1;
        } else if last == ']' && close_bracket > open_bracket {
            close_bracket -= 1;
            end -= 1;
        } else if last == '}' && close_brace > open_brace {
            close_brace -= 1;
            end -= 1;
        } else {
            break;
        }
    }

    let min_len = if candidate.starts_with("https://") {
        8
    } else {
        7
    };
    if end <= min_len {
        return "";
    }
    candidate.get(..end).unwrap_or("")
}

const fn is_trailing_sentence_punctuation(ch: char) -> bool {
    matches!(
        ch,
        '.' | ',' | ':' | ';' | '!' | '?' | '"' | '\'' | '\u{201D}' | '\u{2019}'
    )
}

fn find_http_start(text: &str) -> Option<usize> {
    let tls_idx = text.find("https://");
    let plain_idx = text.find("http://");
    match (tls_idx, plain_idx) {
        (Some(lhs), Some(rhs)) => Some(lhs.min(rhs)),
        (Some(lhs), None) => Some(lhs),
        (None, Some(rhs)) => Some(rhs),
        (None, None) => None,
    }
}
