//! Direct single-pass Markdown-to-`DisplayFrame` projection powered by `pulldown-cmark`.
//!
//! Normalizes TeX delimiters, stabilizes open streaming inline markers, detects
//! GitHub callouts and `<details>` disclosures, pre-formats table CSV/Markdown
//! exports, and projects events directly into compact [`super::DisplayBlock`] and
//! [`super::DisplayRun`] lists without an intermediate AST.

mod blocks;
mod helpers;
mod normalize;
mod plain;
mod table;

use std::borrow::Cow;

use pulldown_cmark::Options;

use super::{DISPLAY_FRAME_SCHEMA_VERSION, DisplayBlock, DisplayFrame, detect_text_dir};

pub(super) use helpers::count_code_lines;
pub(super) use normalize::{normalize_tex_delimiters, stabilize_streaming_tail};

pub(super) fn parser_options() -> Options {
    let mut options = Options::empty();
    options.insert(Options::ENABLE_TABLES);
    options.insert(Options::ENABLE_STRIKETHROUGH);
    options.insert(Options::ENABLE_TASKLISTS);
    options.insert(Options::ENABLE_MATH);
    options
}

/// Projects `markdown` into a flat, stable-keyed [`DisplayFrame`] ready for thin-glass rendering.
#[must_use]
pub fn project_markdown_display_frame(markdown: &str, is_streaming: bool) -> DisplayFrame {
    if markdown.is_empty() {
        return DisplayFrame {
            schema_version: DISPLAY_FRAME_SCHEMA_VERSION,
            frame_seq: 1,
            content_dir: super::TextDir::Auto,
            blocks: Vec::new(),
        };
    }
    let prepared = prepare_markdown(markdown, is_streaming);
    let blocks = blocks::project_markdown_events(&prepared, "b");
    DisplayFrame {
        schema_version: DISPLAY_FRAME_SCHEMA_VERSION,
        frame_seq: 1,
        content_dir: detect_text_dir(markdown),
        blocks,
    }
}

/// Projects a Markdown slice with a caller-supplied ID prefix (used by streaming chunks).
pub(super) fn project_markdown_blocks(
    markdown: &str,
    is_streaming: bool,
    id_prefix: &str,
) -> Vec<DisplayBlock> {
    if markdown.is_empty() {
        return Vec::new();
    }
    let prepared = prepare_markdown(markdown, is_streaming);
    blocks::project_markdown_events(&prepared, id_prefix)
}

/// Flattens `markdown` to clean plain text directly from `pulldown-cmark` events.
#[must_use]
pub fn project_markdown_plain_text(markdown: &str) -> String {
    if markdown.trim().is_empty() {
        return String::new();
    }
    let normalized = normalize_tex_delimiters(markdown);
    let mut out = String::with_capacity(normalized.len());
    plain::flatten_markdown_plain(&normalized, &mut out);
    out.trim().to_owned()
}

fn prepare_markdown(markdown: &str, is_streaming: bool) -> Cow<'_, str> {
    let normalized = normalize_tex_delimiters(markdown);
    if !is_streaming {
        return normalized;
    }
    match normalized {
        Cow::Borrowed(source) => stabilize_streaming_tail(source),
        Cow::Owned(mut owned) => {
            normalize::stabilize_streaming_tail_in_place(&mut owned);
            Cow::Owned(owned)
        }
    }
}
