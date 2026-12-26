//! Compact, storage-independent Display Frame primitives and incremental delta types
//! projected in Rust for thin-glass Flutter rendering across Bistre's 10 Ink primitives.

mod binary;
mod diff;
#[cfg(feature = "markdown")]
mod markdown;
#[cfg(feature = "markdown")]
mod markdown_inline;
#[cfg(feature = "markdown")]
mod stream;
#[cfg(test)]
mod tests;

use serde::{Deserialize, Serialize};

use crate::RenderRow;

pub use binary::{
    decode_diff_display_frame, decode_display_frame, decode_display_frame_delta,
    encode_diff_display_frame, encode_display_frame, encode_display_frame_delta,
};
pub use diff::{project_diff_frame, project_diff_summary};
#[cfg(feature = "markdown")]
pub use markdown::{project_markdown_display_frame, project_markdown_plain_text};
#[cfg(feature = "markdown")]
pub use stream::{StreamFrameProjector, diff_display_frames};

/// Schema version for [`DisplayFrame`] and [`DisplayFrameDelta`] payloads.
pub const DISPLAY_FRAME_SCHEMA_VERSION: u32 = 1;

/// Bitflag for bold inline runs in [`DisplayRun::style`].
pub const RUN_STYLE_BOLD: u8 = 1 << 0;
/// Bitflag for italic inline runs in [`DisplayRun::style`].
pub const RUN_STYLE_ITALIC: u8 = 1 << 1;
/// Bitflag for strikethrough inline runs in [`DisplayRun::style`].
pub const RUN_STYLE_STRIKE: u8 = 1 << 2;

/// Resolved text direction for a block or document.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TextDir {
    #[default]
    Auto,
    Ltr,
    Rtl,
    #[serde(other)]
    Unknown,
}

/// GitHub-flavored callout classification attached to a blockquote.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CalloutKind {
    Note,
    Tip,
    Important,
    Warning,
    Caution,
    #[serde(other)]
    Unknown,
}

/// Discriminator for a flat inline run inside a heading, paragraph, or table cell.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DisplayRunKind {
    #[default]
    Text,
    Code,
    Latex,
    Link,
    Image,
    SoftBreak,
    HardBreak,
    #[serde(other)]
    Unknown,
}

/// One flat, pre-styled inline run eliminating nested AST recursion in Dart.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct DisplayRun {
    pub kind: DisplayRunKind,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub text: String,
    #[serde(default, skip_serializing_if = "is_zero_u8")]
    pub style: u8,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
}

#[expect(
    clippy::trivially_copy_pass_by_ref,
    reason = "serde skip_serializing_if requires a reference argument."
)]
const fn is_zero_u8(v: &u8) -> bool {
    *v == 0
}

#[expect(
    clippy::trivially_copy_pass_by_ref,
    reason = "serde skip_serializing_if requires a reference argument."
)]
const fn is_false(v: &bool) -> bool {
    !*v
}

#[expect(
    clippy::trivially_copy_pass_by_ref,
    reason = "serde skip_serializing_if requires a reference argument."
)]
const fn is_zero_usize(v: &usize) -> bool {
    *v == 0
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

/// One table cell with flat runs, plain text for accessibility/export, and direction.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct DisplayTableCell {
    pub runs: Vec<DisplayRun>,
    pub plain: String,
    #[serde(default)]
    pub dir: TextDir,
}

/// One list item with optional task-list checkbox state and nested display blocks.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct DisplayListItem {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub checked: Option<bool>,
    pub blocks: Vec<DisplayBlock>,
}

/// Line classification inside a unified or split diff frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DiffLineKind {
    Header,
    Hunk,
    Added,
    Removed,
    #[default]
    Context,
    #[serde(other)]
    Unknown,
}

/// One classified line in a unified diff view.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiffLine {
    pub kind: DiffLineKind,
    pub text: String,
}

/// One paired row in a side-by-side split diff view.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SplitDiffRow {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub left: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub right: Option<String>,
    pub left_kind: DiffLineKind,
    pub right_kind: DiffLineKind,
    #[serde(default, skip_serializing_if = "is_false")]
    pub is_header: bool,
}

/// Compact summary of a unified diff (counts and new-file line range).
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct DiffSummary {
    pub added: u32,
    pub removed: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line_range: Option<String>,
}

/// Pre-sliced unified and split diff frame ready for virtualized rendering.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct DiffDisplayFrame {
    pub schema_version: u32,
    pub added: u32,
    pub removed: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line_range: Option<String>,
    pub lines: Vec<DiffLine>,
    pub split_rows: Vec<SplitDiffRow>,
}

/// Typed display block mapping directly to Bistre's 10 Ink primitives.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum DisplayBlockKind {
    Heading {
        level: u8,
        #[serde(default)]
        dir: TextDir,
        runs: Vec<DisplayRun>,
        plain: String,
    },
    Paragraph {
        #[serde(default)]
        dir: TextDir,
        runs: Vec<DisplayRun>,
        plain: String,
    },
    CodeBlock {
        language: String,
        #[serde(default, skip_serializing_if = "String::is_empty")]
        code: String,
        line_count: u32,
        #[serde(default, skip_serializing_if = "is_false")]
        is_open: bool,
        #[serde(default, skip_serializing_if = "is_false")]
        is_svg: bool,
        #[serde(default, skip_serializing_if = "is_zero_usize")]
        code_start_utf16: usize,
        #[serde(default, skip_serializing_if = "is_zero_usize")]
        code_end_utf16: usize,
    },
    DiffBlock {
        frame: DiffDisplayFrame,
    },
    Mermaid {
        source: String,
    },
    Svg {
        source: String,
    },
    Latex {
        expression: String,
    },
    BlockQuote {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        callout: Option<CalloutKind>,
        blocks: Vec<DisplayBlock>,
    },
    Details {
        summary: String,
        blocks: Vec<DisplayBlock>,
    },
    List {
        ordered: bool,
        start: u64,
        items: Vec<DisplayListItem>,
    },
    Table {
        alignments: Vec<MarkdownTableAlignment>,
        header: Vec<DisplayTableCell>,
        rows: Vec<Vec<DisplayTableCell>>,
        csv: String,
        markdown: String,
    },
    Divider,
    #[serde(other)]
    Unknown,
}

/// One stable-keyed display block inside a [`DisplayFrame`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DisplayBlock {
    pub id: String,
    #[serde(flatten)]
    pub kind: DisplayBlockKind,
}

/// Complete projected display frame for a Markdown document or message body.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct DisplayFrame {
    pub schema_version: u32,
    pub frame_seq: u64,
    #[serde(default)]
    pub content_dir: TextDir,
    pub blocks: Vec<DisplayBlock>,
}

/// One incremental patch operation applied to a Flutter display block list.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum DisplayFrameOp {
    Append {
        block: DisplayBlock,
    },
    Patch {
        id: String,
        block: DisplayBlock,
    },
    Replace {
        blocks: Vec<DisplayBlock>,
    },
    Truncate {
        keep_count: usize,
    },
    #[serde(other)]
    Unknown,
}

/// Incremental frame diff emitted during streaming so Flutter updates only changed slices.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct DisplayFrameDelta {
    pub schema_version: u32,
    pub frame_seq: u64,
    #[serde(default)]
    pub content_dir: TextDir,
    pub ops: Vec<DisplayFrameOp>,
    #[serde(default, skip_serializing_if = "is_zero_usize")]
    pub committed_count: usize,
    #[serde(default, skip_serializing_if = "is_zero_usize")]
    pub committed_utf16_offset: usize,
    #[serde(default, skip_serializing_if = "is_zero_usize")]
    pub tail_slice_len: usize,
}

/// One incremental patch operation for projected timeline [`RenderRow`] lists.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum TimelineDeltaOp {
    Append {
        row: Box<RenderRow>,
    },
    Patch {
        key: String,
        row: Box<RenderRow>,
    },
    Replace {
        rows: Vec<RenderRow>,
    },
    Truncate {
        keep_count: usize,
    },
    #[serde(other)]
    Unknown,
}

/// Incremental timeline diff keyed by stable `RenderRow::key`.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct TimelineFrameDelta {
    pub schema_version: u32,
    pub frame_seq: u64,
    pub ops: Vec<TimelineDeltaOp>,
}

/// Computes a minimal incremental diff between two projected [`RenderRow`] slices.
#[must_use]
pub fn diff_render_rows(
    prev: &[RenderRow],
    next: &[RenderRow],
    frame_seq: u64,
) -> TimelineFrameDelta {
    let common = prev.len().min(next.len());
    let mut prefix_keys_match = true;
    for i in 0..common {
        let Some(p) = prev.get(i) else {
            break;
        };
        let Some(n) = next.get(i) else {
            break;
        };
        if p.key != n.key {
            prefix_keys_match = false;
            break;
        }
    }

    if !prefix_keys_match {
        return TimelineFrameDelta {
            schema_version: DISPLAY_FRAME_SCHEMA_VERSION,
            frame_seq,
            ops: vec![TimelineDeltaOp::Replace {
                rows: next.to_vec(),
            }],
        };
    }

    let mut ops = Vec::new();
    for i in 0..common {
        if let (Some(p), Some(n)) = (prev.get(i), next.get(i))
            && p != n
        {
            ops.push(TimelineDeltaOp::Patch {
                key: n.key.clone(),
                row: Box::new(n.clone()),
            });
        }
    }
    if next.len() > prev.len() {
        for row in next.iter().skip(prev.len()) {
            ops.push(TimelineDeltaOp::Append {
                row: Box::new(row.clone()),
            });
        }
    } else if next.len() < prev.len() {
        ops.push(TimelineDeltaOp::Truncate {
            keep_count: next.len(),
        });
    }

    TimelineFrameDelta {
        schema_version: DISPLAY_FRAME_SCHEMA_VERSION,
        frame_seq,
        ops,
    }
}

/// Detects the first strong directional character (RTL vs LTR) in `text`.
#[must_use]
pub fn detect_text_dir(text: &str) -> TextDir {
    for ch in text.chars() {
        if is_rtl_char(ch) {
            return TextDir::Rtl;
        }
        if is_ltr_char(ch) {
            return TextDir::Ltr;
        }
    }
    TextDir::Auto
}

fn is_rtl_char(ch: char) -> bool {
    let cp = ch as u32;
    matches!(
        cp,
        0x0590..=0x05FF
            | 0x0600..=0x06FF
            | 0x0750..=0x077F
            | 0x08A0..=0x08FF
            | 0xFB50..=0xFDFF
            | 0xFE70..=0xFEFF
    )
}

fn is_ltr_char(ch: char) -> bool {
    ch.is_ascii_alphabetic()
        || matches!(
            ch as u32,
            0x00C0..=0x024F | 0x0370..=0x052F | 0x1E00..=0x1EFF | 0x3040..=0x9FFF | 0xAC00..=0xD7AF
        )
}
