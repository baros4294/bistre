//! Incremental `O(delta)` streaming Markdown frame projector and block-level frame differ.
//!
//! Tracks UTF-16 code-unit offsets alongside UTF-8 byte offsets so Flutter's `LiveTextRope`
//! can zero-copy slice top-level code fences while Rust emits only changed [`DisplayFrameOp`]
//! deltas on every streaming token arrival.

use super::markdown::{count_code_lines, project_markdown_blocks};
use super::{
    DISPLAY_FRAME_SCHEMA_VERSION, DisplayBlock, DisplayBlockKind, DisplayFrameDelta,
    DisplayFrameOp, TextDir, detect_text_dir,
};

/// Computes a minimal block-level [`DisplayFrameDelta`] between two [`DisplayBlock`] slices.
#[must_use]
pub fn diff_display_frames(
    prev: &[DisplayBlock],
    next: &[DisplayBlock],
    frame_seq: u64,
    content_dir: TextDir,
) -> DisplayFrameDelta {
    let common = prev.len().min(next.len());
    let mut keys_match = true;
    for i in 0..common {
        if let (Some(p), Some(n)) = (prev.get(i), next.get(i))
            && p.id != n.id
        {
            keys_match = false;
            break;
        }
    }
    if !keys_match {
        return DisplayFrameDelta {
            schema_version: DISPLAY_FRAME_SCHEMA_VERSION,
            frame_seq,
            content_dir,
            ops: vec![DisplayFrameOp::Replace {
                blocks: next.to_vec(),
            }],
            committed_count: 0,
            committed_utf16_offset: 0,
            tail_slice_len: 0,
        };
    }

    let mut ops = Vec::new();
    for i in 0..common {
        if let (Some(p), Some(n)) = (prev.get(i), next.get(i))
            && p != n
        {
            ops.push(DisplayFrameOp::Patch {
                id: n.id.clone(),
                block: n.clone(),
            });
        }
    }
    if next.len() > prev.len() {
        for block in next.iter().skip(prev.len()) {
            ops.push(DisplayFrameOp::Append {
                block: block.clone(),
            });
        }
    } else if next.len() < prev.len() {
        ops.push(DisplayFrameOp::Truncate {
            keep_count: next.len(),
        });
    }

    DisplayFrameDelta {
        schema_version: DISPLAY_FRAME_SCHEMA_VERSION,
        frame_seq,
        content_dir,
        ops,
        committed_count: 0,
        committed_utf16_offset: 0,
        tail_slice_len: 0,
    }
}

/// Stateful incremental Markdown projector emitting `O(delta)` [`DisplayFrameDelta`] frames.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Independent incremental Markdown lexer states for top-level block boundary detection."
)]
#[derive(Debug, Default)]
pub struct StreamFrameProjector {
    frame_seq: u64,
    content_dir: TextDir,
    pending_buf: String,
    scan_utf8_in_pending: usize,
    total_utf16: usize,
    committed_utf16: usize,
    has_non_blank_since_commit: bool,
    in_fence: bool,
    fence_is_top_level_code: bool,
    fence_char: u8,
    fence_len: usize,
    fence_code_start_utf16: usize,
    fence_language: String,
    fence_line_count: u32,
    fence_is_svg: bool,
    in_display_math: bool,
    details_depth: usize,
    in_list: bool,
    in_blockquote: bool,
    pending_list_blank_end_utf8: Option<usize>,
    pending_list_blank_end_utf16: usize,
    committed_blocks: Vec<DisplayBlock>,
    active_tail: Vec<DisplayBlock>,
    last_tail_slice: String,
}

impl StreamFrameProjector {
    /// Creates an empty incremental stream projector.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// Resets all streaming state for a new message or stream restart.
    pub fn reset(&mut self) {
        *self = Self::default();
    }

    /// Pushes the next UTF-8 delta chunk and returns a minimal [`DisplayFrameDelta`].
    pub fn push_delta(&mut self, delta: &str) -> DisplayFrameDelta {
        self.frame_seq = self.frame_seq.saturating_add(1);
        if self.content_dir == TextDir::Auto && !delta.is_empty() {
            self.content_dir = detect_text_dir(delta);
        }

        let prev_committed_len = self.committed_blocks.len();
        let prev_tail_len = self.active_tail.len();
        let prev_total_len = prev_committed_len + prev_tail_len;

        self.pending_buf.push_str(delta);
        let delta_utf16 = delta.encode_utf16().count();
        let mut cursor_utf16 = self.total_utf16;
        self.total_utf16 = self.total_utf16.saturating_add(delta_utf16);

        let mut scan_pos = self.scan_utf8_in_pending;
        // Adjust cursor_utf16 back to the start of the unscanned incomplete line.
        if let Some(unscanned) = self.pending_buf.get(scan_pos..) {
            let unscanned_utf16 = unscanned.encode_utf16().count();
            cursor_utf16 = self.total_utf16.saturating_sub(unscanned_utf16);
        }

        while let Some(slice) = self.pending_buf.get(scan_pos..) {
            let Some(nl_rel) = slice.find('\n') else {
                break;
            };
            let line_end_utf8 = scan_pos + nl_rel + 1;
            let line = self
                .pending_buf
                .get(scan_pos..line_end_utf8)
                .unwrap_or("")
                .to_owned();
            let line_utf16 = line.encode_utf16().count();
            let line_start_utf16 = cursor_utf16;
            let line_end_utf16 = cursor_utf16.saturating_add(line_utf16);

            let consumed_prefix_utf8 = self.process_complete_line(
                &line,
                scan_pos,
                line_end_utf8,
                line_start_utf16,
                line_end_utf16,
            );
            cursor_utf16 = line_end_utf16;
            scan_pos = line_end_utf8.saturating_sub(consumed_prefix_utf8);
        }
        self.scan_utf8_in_pending = scan_pos;

        let tail_slice_len = self.refresh_tail();
        self.build_delta(prev_committed_len, prev_total_len, tail_slice_len)
    }

    fn process_complete_line(
        &mut self,
        line: &str,
        line_start_utf8: usize,
        line_end_utf8: usize,
        line_start_utf16: usize,
        line_end_utf16: usize,
    ) -> usize {
        if self.in_fence {
            return self.handle_in_fence_line(
                line,
                line_end_utf8,
                line_start_utf16,
                line_end_utf16,
            );
        }

        let trimmed = line.trim();
        if trimmed.is_empty() {
            return self.handle_blank_line(line_end_utf8, line_end_utf16);
        }

        let mut consumed = 0;
        if let Some(pending_end_utf8) = self.pending_list_blank_end_utf8 {
            if is_list_continuation(line) {
                self.pending_list_blank_end_utf8 = None;
            } else {
                consumed =
                    self.commit_ast_prefix(pending_end_utf8, self.pending_list_blank_end_utf16);
                self.reset_block_flags();
            }
        }
        let adj_line_start = line_start_utf8.saturating_sub(consumed);
        let adj_line_end = line_end_utf8.saturating_sub(consumed);

        if self.in_display_math {
            if trimmed == "$$" {
                self.in_display_math = false;
                consumed += self.commit_ast_prefix(adj_line_end, line_end_utf16);
                self.reset_block_flags();
            }
            return consumed;
        }

        if let Some((f_char, f_len, info)) = parse_fence_open(line) {
            return consumed
                + self.handle_fence_open(
                    f_char,
                    f_len,
                    info,
                    adj_line_start,
                    line_start_utf16,
                    line_end_utf16,
                );
        }

        self.update_non_fence_state(line, trimmed, adj_line_end, line_end_utf16, consumed)
    }

    fn handle_in_fence_line(
        &mut self,
        line: &str,
        line_end_utf8: usize,
        line_start_utf16: usize,
        line_end_utf16: usize,
    ) -> usize {
        if is_fence_close(line, self.fence_char, self.fence_len) {
            let is_top_code = self.fence_is_top_level_code;
            self.in_fence = false;
            self.fence_is_top_level_code = false;
            if is_top_code {
                let block = DisplayBlock {
                    id: format!("c:{}", self.fence_code_start_utf16),
                    kind: DisplayBlockKind::CodeBlock {
                        language: self.fence_language.clone(),
                        code: String::new(),
                        line_count: self.fence_line_count.max(1),
                        is_open: false,
                        is_svg: self.fence_is_svg,
                        code_start_utf16: self.fence_code_start_utf16,
                        code_end_utf16: line_start_utf16,
                    },
                };
                self.committed_blocks.push(block);
                let drained = self.drain_pending_prefix(line_end_utf8, line_end_utf16);
                self.reset_block_flags();
                return drained;
            }
            if self.details_depth == 0 && !self.in_list && !self.in_blockquote {
                let drained = self.commit_ast_prefix(line_end_utf8, line_end_utf16);
                self.reset_block_flags();
                return drained;
            }
            return 0;
        }
        if self.fence_is_top_level_code {
            self.fence_line_count = self.fence_line_count.saturating_add(1);
            if self.fence_line_count == 1 && !self.fence_is_svg {
                self.fence_is_svg = line.trim_start().to_ascii_lowercase().starts_with("<svg");
            }
        }
        0
    }

    fn handle_blank_line(&mut self, line_end_utf8: usize, line_end_utf16: usize) -> usize {
        if self.in_display_math || self.details_depth > 0 {
            return 0;
        }
        if self.in_list {
            self.pending_list_blank_end_utf8 = Some(line_end_utf8);
            self.pending_list_blank_end_utf16 = line_end_utf16;
            return 0;
        }
        if self.has_non_blank_since_commit {
            let drained = self.commit_ast_prefix(line_end_utf8, line_end_utf16);
            self.reset_block_flags();
            return drained;
        }
        self.drain_pending_prefix(line_end_utf8, line_end_utf16)
    }

    fn handle_fence_open(
        &mut self,
        f_char: u8,
        f_len: usize,
        info: &str,
        line_start_utf8: usize,
        line_start_utf16: usize,
        line_end_utf16: usize,
    ) -> usize {
        let mut consumed = 0;
        let top_level = self.details_depth == 0 && !self.in_list && !self.in_blockquote;
        let lang = info.split_whitespace().next().unwrap_or("").to_owned();
        let is_special = matches!(
            lang.to_ascii_lowercase().as_str(),
            "mermaid" | "svg" | "math" | "latex" | "tex"
        );
        if top_level && self.has_non_blank_since_commit && line_start_utf8 > 0 {
            consumed = self.commit_ast_prefix(line_start_utf8, line_start_utf16);
            self.reset_block_flags();
        }
        self.in_fence = true;
        self.fence_char = f_char;
        self.fence_len = f_len;
        self.fence_is_top_level_code = top_level && !is_special;
        self.fence_language = lang;
        self.fence_code_start_utf16 = line_end_utf16;
        self.fence_line_count = 0;
        self.fence_is_svg = self.fence_language.eq_ignore_ascii_case("svg");
        self.has_non_blank_since_commit = true;
        consumed
    }

    fn update_non_fence_state(
        &mut self,
        line: &str,
        trimmed: &str,
        line_end_utf8: usize,
        line_end_utf16: usize,
        consumed: usize,
    ) -> usize {
        if trimmed == "$$" {
            self.in_display_math = true;
            self.has_non_blank_since_commit = true;
            return consumed;
        }
        let lower = trimmed.to_ascii_lowercase();
        if lower.contains("<details") {
            self.details_depth = self.details_depth.saturating_add(1);
        }
        if lower.contains("</details>") {
            self.details_depth = self.details_depth.saturating_sub(1);
            if self.details_depth == 0 && !self.in_list && !self.in_blockquote {
                let drained = self.commit_ast_prefix(line_end_utf8, line_end_utf16);
                self.reset_block_flags();
                return consumed + drained;
            }
        }
        if !self.has_non_blank_since_commit {
            self.in_list = is_list_marker(line);
            self.in_blockquote = trimmed.starts_with('>');
        }
        self.has_non_blank_since_commit = true;
        consumed
    }

    fn commit_ast_prefix(&mut self, prefix_utf8: usize, target_utf16: usize) -> usize {
        let slice = self.pending_buf.get(..prefix_utf8).unwrap_or("");
        if !slice.trim().is_empty() {
            let id_prefix = format!("b:{}", self.committed_utf16);
            let blocks = project_markdown_blocks(slice, false, &id_prefix);
            self.committed_blocks.extend(blocks);
        }
        self.drain_pending_prefix(prefix_utf8, target_utf16)
    }

    fn drain_pending_prefix(&mut self, prefix_utf8: usize, target_utf16: usize) -> usize {
        let clamped = prefix_utf8.min(self.pending_buf.len());
        self.pending_buf.drain(..clamped);
        self.committed_utf16 = target_utf16;
        self.last_tail_slice.clear();
        clamped
    }

    fn reset_block_flags(&mut self) {
        self.has_non_blank_since_commit = false;
        self.in_list = false;
        self.in_blockquote = false;
        self.pending_list_blank_end_utf8 = None;
    }

    fn refresh_tail(&mut self) -> usize {
        if self.in_fence && self.fence_is_top_level_code {
            let trailing_line = self
                .pending_buf
                .get(self.scan_utf8_in_pending..)
                .unwrap_or("");
            let extra = u32::from(!trailing_line.trim().is_empty());
            let block = DisplayBlock {
                id: format!("c:{}", self.fence_code_start_utf16),
                kind: DisplayBlockKind::CodeBlock {
                    language: self.fence_language.clone(),
                    code: String::new(),
                    line_count: self.fence_line_count.saturating_add(extra).max(1),
                    is_open: true,
                    is_svg: self.fence_is_svg,
                    code_start_utf16: self.fence_code_start_utf16,
                    code_end_utf16: self.total_utf16,
                },
            };
            self.active_tail = vec![block];
            self.last_tail_slice.clear();
            return 0;
        }

        if self.pending_buf.trim().is_empty() {
            self.active_tail.clear();
            self.last_tail_slice.clear();
            return 0;
        }

        let tail_len = self.pending_buf.len();
        if self.pending_buf != self.last_tail_slice {
            self.last_tail_slice.clone_from(&self.pending_buf);
            let id_prefix = format!("t:{}", self.committed_utf16);
            self.active_tail = project_markdown_blocks(&self.pending_buf, true, &id_prefix);
            for b in &mut self.active_tail {
                if let DisplayBlockKind::CodeBlock {
                    ref code,
                    ref mut line_count,
                    ..
                } = b.kind
                {
                    *line_count = count_code_lines(code);
                }
            }
        }
        tail_len
    }

    fn build_delta(
        &self,
        prev_committed_len: usize,
        prev_total_len: usize,
        tail_slice_len: usize,
    ) -> DisplayFrameDelta {
        let mut ops = Vec::new();
        let new_committed_len = self.committed_blocks.len();
        let new_total_len = new_committed_len + self.active_tail.len();

        // Replace tail region if any new committed blocks arrived or tail count changed.
        if new_committed_len > prev_committed_len {
            if prev_total_len > prev_committed_len {
                ops.push(DisplayFrameOp::Truncate {
                    keep_count: prev_committed_len,
                });
            }
            for block in self.committed_blocks.iter().skip(prev_committed_len) {
                ops.push(DisplayFrameOp::Append {
                    block: block.clone(),
                });
            }
            for block in &self.active_tail {
                ops.push(DisplayFrameOp::Append {
                    block: block.clone(),
                });
            }
        } else {
            let prev_tail_len = prev_total_len.saturating_sub(prev_committed_len);
            let common_tail = prev_tail_len.min(self.active_tail.len());
            for block in self.active_tail.iter().take(common_tail) {
                ops.push(DisplayFrameOp::Patch {
                    id: block.id.clone(),
                    block: block.clone(),
                });
            }
            if self.active_tail.len() > prev_tail_len {
                for block in self.active_tail.iter().skip(prev_tail_len) {
                    ops.push(DisplayFrameOp::Append {
                        block: block.clone(),
                    });
                }
            } else if new_total_len < prev_total_len {
                ops.push(DisplayFrameOp::Truncate {
                    keep_count: new_total_len,
                });
            }
        }

        DisplayFrameDelta {
            schema_version: DISPLAY_FRAME_SCHEMA_VERSION,
            frame_seq: self.frame_seq,
            content_dir: self.content_dir,
            ops,
            committed_count: new_committed_len,
            committed_utf16_offset: self.committed_utf16,
            tail_slice_len,
        }
    }
}

fn parse_fence_open(line: &str) -> Option<(u8, usize, &str)> {
    let trimmed = line.trim_end_matches(['\r', '\n']);
    let bytes = trimmed.as_bytes();
    let mut indent = 0;
    while indent < 3 && bytes.get(indent) == Some(&b' ') {
        indent += 1;
    }
    let ch = *bytes.get(indent)?;
    if ch != b'`' && ch != b'~' {
        return None;
    }
    let mut len = 0;
    while bytes.get(indent + len) == Some(&ch) {
        len += 1;
    }
    if len < 3 {
        return None;
    }
    let info = trimmed.get(indent + len..)?.trim();
    if ch == b'`' && info.contains('`') {
        return None;
    }
    Some((ch, len, info))
}

fn is_fence_close(line: &str, fence_char: u8, fence_len: usize) -> bool {
    let trimmed = line.trim_end_matches(['\r', '\n']);
    let bytes = trimmed.as_bytes();
    let mut indent = 0;
    while indent < 3 && bytes.get(indent) == Some(&b' ') {
        indent += 1;
    }
    let mut count = 0;
    while bytes.get(indent + count) == Some(&fence_char) {
        count += 1;
    }
    if count < fence_len {
        return false;
    }
    trimmed
        .get(indent + count..)
        .is_some_and(|rest| rest.trim().is_empty())
}

fn is_list_marker(line: &str) -> bool {
    let bytes = line.as_bytes();
    let mut i = 0;
    while i < 3 && bytes.get(i) == Some(&b' ') {
        i += 1;
    }
    let Some(&first) = bytes.get(i) else {
        return false;
    };
    if matches!(first, b'-' | b'*' | b'+') {
        return bytes.get(i + 1).is_some_and(u8::is_ascii_whitespace);
    }
    if first.is_ascii_digit() {
        let mut digits = 0;
        while digits < 9 && bytes.get(i + digits).is_some_and(u8::is_ascii_digit) {
            digits += 1;
        }
        let punct = bytes.get(i + digits).copied();
        let after = bytes.get(i + digits + 1);
        return matches!(punct, Some(b'.' | b')')) && after.is_some_and(u8::is_ascii_whitespace);
    }
    false
}

fn is_list_continuation(line: &str) -> bool {
    is_list_marker(line) || line.starts_with("  ") || line.starts_with('\t')
}
