//! Incremental `O(delta)` streaming Markdown frame projector.
//!
//! Tracks UTF-16 code-unit offsets alongside UTF-8 byte offsets so Flutter's `LiveTextRope`
//! can zero-copy slice top-level code fences while Rust emits only changed [`DisplayFrameOp`]
//! deltas on every streaming token arrival.

use super::markdown::{count_code_lines, project_markdown_blocks};
use super::stream_lex::{
    BlockStarter, NonFenceKind, classify_non_fence_line, is_fence_close, is_special_fence_lang,
    starts_with_svg_tag,
};
use super::{
    DISPLAY_FRAME_SCHEMA_VERSION, DisplayBlock, DisplayBlockKind, DisplayFrameDelta,
    DisplayFrameOp, TextDir, detect_text_dir,
};

/// Computes the UTF-16 code-unit length of `s` with an O(1) ASCII fast path.
#[inline]
fn utf16_len(s: &str) -> usize {
    if s.is_ascii() {
        s.len()
    } else {
        s.encode_utf16().count()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct LineSpan {
    start_utf8: usize,
    end_utf8: usize,
    start_utf16: usize,
    end_utf16: usize,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct PendingBlank {
    end_utf8: usize,
    end_utf16: usize,
}

#[derive(Debug, Default, PartialEq, Eq)]
enum ActiveBlockState {
    #[default]
    Idle,
    Paragraph,
    List {
        pending_blank: Option<PendingBlank>,
    },
    BlockQuote,
    DisplayMath,
}

#[derive(Debug, PartialEq, Eq)]
struct TopLevelCodeFence {
    language: String,
    code_start_utf16: usize,
    line_count: u32,
    is_svg: bool,
}

impl TopLevelCodeFence {
    fn to_block(&self, is_open: bool, code_end_utf16: usize, extra_lines: u32) -> DisplayBlock {
        DisplayBlock {
            id: format!("c:{}", self.code_start_utf16),
            kind: DisplayBlockKind::CodeBlock {
                language: self.language.clone(),
                code: String::new(),
                line_count: self.line_count.saturating_add(extra_lines).max(1),
                is_open,
                is_svg: self.is_svg,
                code_start_utf16: self.code_start_utf16,
                code_end_utf16,
            },
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
enum FenceMode {
    TopLevelCode(TopLevelCodeFence),
    Ast,
}

#[derive(Debug, PartialEq, Eq)]
struct FenceState {
    ch: u8,
    len: usize,
    mode: FenceMode,
}

/// Stateful incremental Markdown projector emitting `O(delta)` [`DisplayFrameDelta`] frames.
#[derive(Debug, Default)]
pub struct StreamFrameProjector {
    frame_seq: u64,
    content_dir: TextDir,
    pending_buf: String,
    scan_utf8_in_pending: usize,
    scan_utf16_in_pending: usize,
    trailing_has_non_ws: bool,
    total_utf16: usize,
    pending_base_utf16: usize,
    committed_utf16: usize,
    block_state: ActiveBlockState,
    fence: Option<FenceState>,
    details_depth: usize,
    committed_count: usize,
    newly_committed: Vec<DisplayBlock>,
    active_tail: Vec<DisplayBlock>,
    tail_dirty: bool,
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

    /// Releases transient scratch capacities retained across idle periods.
    pub fn shrink_scratch(&mut self) {
        self.newly_committed.clear();
        self.newly_committed.shrink_to_fit();
        if self.pending_buf.is_empty() {
            self.pending_buf.shrink_to_fit();
        }
        if self.active_tail.is_empty() {
            self.active_tail.shrink_to_fit();
        }
    }

    /// Pushes the next UTF-8 delta chunk and returns a minimal [`DisplayFrameDelta`].
    pub fn push_delta(&mut self, delta: &str) -> DisplayFrameDelta {
        self.frame_seq = self.frame_seq.saturating_add(1);
        if self.content_dir == TextDir::Auto && !delta.is_empty() {
            self.content_dir = detect_text_dir(delta);
        }

        let prev_committed_len = self.committed_count;
        let prev_total_len = prev_committed_len + self.active_tail.len();
        let prev_pending_len = self.pending_buf.len();

        if !delta.is_empty() {
            self.pending_buf.push_str(delta);
            self.tail_dirty = true;
            self.total_utf16 = self.total_utf16.saturating_add(utf16_len(delta));
        }

        self.scan_completed_lines(prev_pending_len, delta);

        let tail_slice_len = self.refresh_tail();
        self.build_delta(prev_committed_len, prev_total_len, tail_slice_len)
    }

    fn scan_completed_lines(&mut self, prev_pending_len: usize, delta: &str) {
        let mut scan_pos = self.scan_utf8_in_pending;
        let mut scan_utf16 = self.scan_utf16_in_pending;
        let mut search_pos = prev_pending_len;
        let mut saw_newline = false;

        while let Some(tail) = self.pending_buf.get(search_pos..) {
            let Some(nl_rel) = tail.find('\n') else {
                break;
            };
            saw_newline = true;
            let end_utf8 = search_pos + nl_rel + 1;
            let line_utf16 = self
                .pending_buf
                .get(scan_pos..end_utf8)
                .map_or(0, utf16_len);
            let start_utf16 = self.pending_base_utf16.saturating_add(scan_utf16);
            let span = LineSpan {
                start_utf8: scan_pos,
                end_utf8,
                start_utf16,
                end_utf16: start_utf16.saturating_add(line_utf16),
            };

            let consumed = self.process_complete_line(span);
            scan_pos = end_utf8.saturating_sub(consumed);
            search_pos = scan_pos;
            scan_utf16 = span.end_utf16.saturating_sub(self.pending_base_utf16);
        }

        self.scan_utf8_in_pending = scan_pos;
        self.scan_utf16_in_pending = scan_utf16;
        if saw_newline {
            self.trailing_has_non_ws = self
                .pending_buf
                .get(scan_pos..)
                .is_some_and(|s| !s.trim().is_empty());
        } else if !self.trailing_has_non_ws {
            self.trailing_has_non_ws = !delta.trim().is_empty();
        }
    }

    fn process_complete_line(&mut self, span: LineSpan) -> usize {
        if self.fence.is_some() {
            return self.handle_in_fence_line(span);
        }

        let classified = classify_non_fence_line(
            self.pending_buf
                .get(span.start_utf8..span.end_utf8)
                .unwrap_or(""),
        );
        if classified.kind == NonFenceKind::Blank {
            return self.handle_blank_line(span.end_utf8, span.end_utf16);
        }

        let mut consumed = self.resolve_pending_list_blank(classified.is_list_continuation);
        let adj = LineSpan {
            start_utf8: span.start_utf8.saturating_sub(consumed),
            end_utf8: span.end_utf8.saturating_sub(consumed),
            ..span
        };

        if self.block_state == ActiveBlockState::DisplayMath {
            if classified.kind == NonFenceKind::DisplayMathDelim {
                consumed += self.commit_ast_prefix(adj.end_utf8, adj.end_utf16);
                self.block_state = ActiveBlockState::Idle;
            }
            return consumed;
        }

        match classified.kind {
            NonFenceKind::Blank => consumed,
            NonFenceKind::DisplayMathDelim => {
                self.block_state = ActiveBlockState::DisplayMath;
                consumed
            }
            NonFenceKind::FenceOpen { ch, len, lang } => {
                consumed + self.handle_fence_open(ch, len, lang, adj)
            }
            NonFenceKind::Content {
                details_open,
                details_close,
                starter,
            } => self.handle_content_line(details_open, details_close, starter, adj, consumed),
        }
    }

    fn handle_in_fence_line(&mut self, span: LineSpan) -> usize {
        let line = self
            .pending_buf
            .get(span.start_utf8..span.end_utf8)
            .unwrap_or("");
        let is_closing = self
            .fence
            .as_ref()
            .is_some_and(|fence| is_fence_close(line, fence.ch, fence.len));

        if is_closing {
            let Some(fence) = self.fence.take() else {
                return 0;
            };
            if let FenceMode::TopLevelCode(code_fence) = fence.mode {
                let block = code_fence.to_block(false, span.start_utf16, 0);
                self.newly_committed.push(block);
                self.committed_count = self.committed_count.saturating_add(1);
                let drained = self.drain_pending_prefix(span.end_utf8, span.end_utf16);
                self.block_state = ActiveBlockState::Idle;
                return drained;
            }
            if self.is_top_level_container() {
                let drained = self.commit_ast_prefix(span.end_utf8, span.end_utf16);
                self.block_state = ActiveBlockState::Idle;
                return drained;
            }
            return 0;
        }

        let starts_svg = starts_with_svg_tag(line);
        if let Some(FenceState {
            mode: FenceMode::TopLevelCode(code_fence),
            ..
        }) = self.fence.as_mut()
        {
            code_fence.line_count = code_fence.line_count.saturating_add(1);
            if code_fence.line_count == 1 && !code_fence.is_svg {
                code_fence.is_svg = starts_svg;
            }
            return self.discard_fence_prefix(span.end_utf8, span.end_utf16);
        }
        0
    }

    fn handle_blank_line(&mut self, end_utf8: usize, end_utf16: usize) -> usize {
        if self.block_state == ActiveBlockState::DisplayMath || self.details_depth > 0 {
            return 0;
        }
        match self.block_state {
            ActiveBlockState::List {
                ref mut pending_blank,
            } => {
                *pending_blank = Some(PendingBlank {
                    end_utf8,
                    end_utf16,
                });
                0
            }
            ActiveBlockState::Idle => self.drain_pending_prefix(end_utf8, end_utf16),
            ActiveBlockState::Paragraph | ActiveBlockState::BlockQuote => {
                let drained = self.commit_ast_prefix(end_utf8, end_utf16);
                self.block_state = ActiveBlockState::Idle;
                drained
            }
            ActiveBlockState::DisplayMath => 0,
        }
    }

    fn resolve_pending_list_blank(&mut self, is_continuation: bool) -> usize {
        let ActiveBlockState::List {
            ref mut pending_blank,
        } = self.block_state
        else {
            return 0;
        };
        let Some(blank) = *pending_blank else {
            return 0;
        };
        if is_continuation {
            *pending_blank = None;
            return 0;
        }
        let consumed = self.commit_ast_prefix(blank.end_utf8, blank.end_utf16);
        self.block_state = ActiveBlockState::Idle;
        consumed
    }

    fn handle_fence_open(&mut self, ch: u8, len: usize, language: String, span: LineSpan) -> usize {
        let mut consumed = 0;
        let top_level = self.is_top_level_container();
        let is_special = is_special_fence_lang(&language);
        if top_level && self.block_state != ActiveBlockState::Idle && span.start_utf8 > 0 {
            consumed = self.commit_ast_prefix(span.start_utf8, span.start_utf16);
            self.block_state = ActiveBlockState::Idle;
        }

        let mode = if top_level && !is_special {
            let is_svg = language.eq_ignore_ascii_case("svg");
            FenceMode::TopLevelCode(TopLevelCodeFence {
                language,
                code_start_utf16: span.end_utf16,
                line_count: 0,
                is_svg,
            })
        } else {
            FenceMode::Ast
        };

        self.fence = Some(FenceState { ch, len, mode });
        if self.block_state == ActiveBlockState::Idle {
            self.block_state = ActiveBlockState::Paragraph;
        }
        consumed
    }

    fn handle_content_line(
        &mut self,
        details_open: bool,
        details_close: bool,
        starter: BlockStarter,
        span: LineSpan,
        consumed: usize,
    ) -> usize {
        if details_open {
            self.details_depth = self.details_depth.saturating_add(1);
        }
        if details_close {
            self.details_depth = self.details_depth.saturating_sub(1);
            if self.is_top_level_container() {
                let drained = self.commit_ast_prefix(span.end_utf8, span.end_utf16);
                self.block_state = ActiveBlockState::Idle;
                return consumed + drained;
            }
        }
        if self.block_state == ActiveBlockState::Idle {
            self.block_state = match starter {
                BlockStarter::Paragraph => ActiveBlockState::Paragraph,
                BlockStarter::List => ActiveBlockState::List {
                    pending_blank: None,
                },
                BlockStarter::BlockQuote => ActiveBlockState::BlockQuote,
            };
        }
        consumed
    }

    fn is_top_level_container(&self) -> bool {
        self.details_depth == 0
            && !matches!(
                self.block_state,
                ActiveBlockState::List { .. } | ActiveBlockState::BlockQuote
            )
    }

    fn commit_ast_prefix(&mut self, prefix_utf8: usize, target_utf16: usize) -> usize {
        let slice = self.pending_buf.get(..prefix_utf8).unwrap_or("");
        if !slice.trim().is_empty() {
            let id_prefix = format!("b:{}", self.committed_utf16);
            let blocks = project_markdown_blocks(slice, false, &id_prefix);
            self.committed_count = self.committed_count.saturating_add(blocks.len());
            self.newly_committed.extend(blocks);
        }
        self.drain_pending_prefix(prefix_utf8, target_utf16)
    }

    fn drain_pending_prefix(&mut self, prefix_utf8: usize, target_utf16: usize) -> usize {
        let clamped = prefix_utf8.min(self.pending_buf.len());
        self.pending_buf.drain(..clamped);
        self.pending_base_utf16 = target_utf16;
        self.committed_utf16 = target_utf16;
        if clamped > 0 {
            self.tail_dirty = true;
        }
        clamped
    }

    fn discard_fence_prefix(&mut self, prefix_utf8: usize, target_utf16: usize) -> usize {
        let clamped = prefix_utf8.min(self.pending_buf.len());
        self.pending_buf.drain(..clamped);
        self.pending_base_utf16 = target_utf16;
        clamped
    }

    fn refresh_tail(&mut self) -> usize {
        if let Some(FenceState {
            mode: FenceMode::TopLevelCode(code_fence),
            ..
        }) = &self.fence
        {
            let extra = u32::from(self.trailing_has_non_ws);
            self.active_tail = vec![code_fence.to_block(true, self.total_utf16, extra)];
            self.tail_dirty = false;
            return 0;
        }

        if self.pending_buf.trim().is_empty() {
            self.active_tail.clear();
            self.tail_dirty = false;
            return 0;
        }

        let tail_len = self.pending_buf.len();
        if self.tail_dirty {
            self.tail_dirty = false;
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
        &mut self,
        prev_committed_len: usize,
        prev_total_len: usize,
        tail_slice_len: usize,
    ) -> DisplayFrameDelta {
        let mut ops = Vec::new();
        let new_committed_len = self.committed_count;
        let new_total_len = new_committed_len + self.active_tail.len();

        if new_committed_len > prev_committed_len {
            if prev_total_len > prev_committed_len {
                ops.push(DisplayFrameOp::Truncate {
                    keep_count: prev_committed_len,
                });
            }
            for block in self.newly_committed.drain(..) {
                ops.push(DisplayFrameOp::Append { block });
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
