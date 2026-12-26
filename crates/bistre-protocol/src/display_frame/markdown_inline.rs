//! Flat inline run projection from `MarkdownInline` trees with bare-URL autolinking
//! and safe URL scheme filtering.

use crate::MarkdownInline;

use super::{DisplayRun, DisplayRunKind, RUN_STYLE_BOLD, RUN_STYLE_ITALIC, RUN_STYLE_STRIKE};

/// Flattens a slice of [`MarkdownInline`] nodes into compact [`DisplayRun`] slices
/// and accumulates the corresponding plain text in a single pass.
pub(super) fn flatten_inlines(inlines: &[MarkdownInline]) -> (Vec<DisplayRun>, String) {
    let mut runs = Vec::new();
    let mut plain = String::new();
    flatten_into(inlines, 0, &mut runs, &mut plain);
    (runs, plain)
}

/// Collects plain text from `inlines` without allocating runs.
pub(super) fn collect_plain_inlines(inlines: &[MarkdownInline], out: &mut String) {
    for node in inlines {
        match node {
            MarkdownInline::Text { text } => out.push_str(text),
            MarkdownInline::Code { code } => out.push_str(code),
            MarkdownInline::Latex { expression } => out.push_str(expression),
            MarkdownInline::Emphasis { children }
            | MarkdownInline::Strong { children }
            | MarkdownInline::Strikethrough { children }
            | MarkdownInline::Link { children, .. } => collect_plain_inlines(children, out),
            MarkdownInline::Image { alt, .. } => out.push_str(alt),
            MarkdownInline::SoftBreak => out.push(' '),
            MarkdownInline::HardBreak => out.push('\n'),
            MarkdownInline::Unknown => {}
        }
    }
}

fn flatten_into(
    inlines: &[MarkdownInline],
    style: u8,
    runs: &mut Vec<DisplayRun>,
    plain: &mut String,
) {
    let mut i = 0;
    while let Some(node) = inlines.get(i) {
        match node {
            MarkdownInline::Text { text } => {
                if matches!(inlines.get(i + 1), Some(MarkdownInline::Text { .. })) {
                    let mut combined = String::from(text.as_str());
                    while let Some(MarkdownInline::Text { text: next }) = inlines.get(i + 1) {
                        i += 1;
                        combined.push_str(next);
                    }
                    plain.push_str(&combined);
                    push_text_with_bare_urls(&combined, style, runs);
                } else {
                    plain.push_str(text);
                    push_text_with_bare_urls(text, style, runs);
                }
            }
            MarkdownInline::Code { code } => {
                plain.push_str(code);
                runs.push(DisplayRun {
                    kind: DisplayRunKind::Code,
                    text: code.clone(),
                    style,
                    url: None,
                    title: None,
                });
            }
            MarkdownInline::Latex { expression } => {
                plain.push_str(expression);
                runs.push(DisplayRun {
                    kind: DisplayRunKind::Latex,
                    text: expression.clone(),
                    style,
                    url: None,
                    title: None,
                });
            }
            MarkdownInline::Emphasis { children } => {
                flatten_into(children, style | RUN_STYLE_ITALIC, runs, plain);
            }
            MarkdownInline::Strong { children } => {
                flatten_into(children, style | RUN_STYLE_BOLD, runs, plain);
            }
            MarkdownInline::Strikethrough { children } => {
                flatten_into(children, style | RUN_STYLE_STRIKE, runs, plain);
            }
            MarkdownInline::Link {
                url,
                title,
                children,
            } => push_link_run(url, title.as_deref(), children, style, runs, plain),
            MarkdownInline::Image { url, title, alt } => {
                plain.push_str(alt);
                runs.push(DisplayRun {
                    kind: DisplayRunKind::Image,
                    text: alt.clone(),
                    style,
                    url: Some(url.clone()),
                    title: title.clone(),
                });
            }
            MarkdownInline::SoftBreak => {
                plain.push(' ');
                runs.push(DisplayRun {
                    kind: DisplayRunKind::SoftBreak,
                    ..DisplayRun::default()
                });
            }
            MarkdownInline::HardBreak => {
                plain.push('\n');
                runs.push(DisplayRun {
                    kind: DisplayRunKind::HardBreak,
                    ..DisplayRun::default()
                });
            }
            MarkdownInline::Unknown => {}
        }
        i += 1;
    }
}

fn push_link_run(
    url: &str,
    title: Option<&str>,
    children: &[MarkdownInline],
    style: u8,
    runs: &mut Vec<DisplayRun>,
    plain: &mut String,
) {
    let mut label = String::new();
    collect_plain_inlines(children, &mut label);
    if !is_allowed_link_scheme(url) {
        let literal = format!("[{label}]({url})");
        plain.push_str(&literal);
        runs.push(DisplayRun {
            kind: DisplayRunKind::Text,
            text: literal,
            style,
            url: None,
            title: None,
        });
        return;
    }
    plain.push_str(&label);
    let mut child_runs = Vec::new();
    let mut discard = String::new();
    flatten_into(children, style, &mut child_runs, &mut discard);
    if child_runs.is_empty() {
        runs.push(DisplayRun {
            kind: DisplayRunKind::Link,
            text: if label.is_empty() {
                url.to_owned()
            } else {
                label
            },
            style,
            url: Some(url.to_owned()),
            title: title.map(str::to_owned),
        });
        return;
    }
    for mut r in child_runs {
        r.kind = DisplayRunKind::Link;
        r.url = Some(url.to_owned());
        if r.title.is_none() {
            r.title = title.map(str::to_owned);
        }
        runs.push(r);
    }
}

/// Returns `true` when `url` uses an allowed link scheme (`http`, `https`, `mailto`, or relative).
pub(super) fn is_allowed_link_scheme(url: &str) -> bool {
    let trimmed = url.trim();
    let Some((scheme, _)) = trimmed.split_once(':') else {
        return true;
    };
    if !scheme
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
    {
        return true;
    }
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
