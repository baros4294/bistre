//! Linear-time `CommonMark` Markdown link extractor (`O(N)` worst case, zero regexes).
//!
//! Enforces strict bounds (`MAX_LABEL_CHARS = 200`, `MAX_URL_BYTES = 2_048`, `MAX_LINKS = 64`),
//! `CommonMark` fenced code block skipping, inline backtick code spans with lazy `O(N)` run
//! indexing, backslash escapes, balanced-parenthesis URL parsing, and monotonic per-region
//! structural cursors guaranteeing `T(64KB) / T(16KB) <= 5.0x` across adversarial inputs.

use std::collections::{HashMap, HashSet};

use super::markdown_links_url::{build_label, parse_url};

/// Maximum Unicode scalar values allowed in an extracted Markdown link label.
pub(crate) const MAX_LABEL_CHARS: usize = 200;
/// Maximum UTF-8 bytes allowed in an extracted `http(s)` URL.
pub(crate) const MAX_URL_BYTES: usize = 2_048;
/// Maximum links extracted from a single reply.
pub(crate) const MAX_LINKS: usize = 64;
/// Minimum possible length of `[a](http://a)` (`13` bytes; valid host/path >= `14` or `[a](http://a.b)`).
const MIN_LINK_BYTES: usize = 14;

/// Streams up to [`MAX_LINKS`] bounded Markdown `(label, url)` pairs in linear time without
/// intermediate `Vec` copies.
pub(crate) fn for_each_markdown_link(text: &str, mut on_link: impl FnMut(&str, &str)) {
    if text.len() < MIN_LINK_BYTES || !has_candidate_markers(text) {
        return;
    }
    let mut emitted = 0_usize;
    for_each_non_fenced_region(text, |region| {
        if emitted >= MAX_LINKS || region.len() < MIN_LINK_BYTES {
            return;
        }
        if region.len() != text.len() && (!region.contains("](") || !region.contains(')')) {
            return;
        }
        scan_region(region, &mut emitted, &mut on_link);
    });
}

fn has_candidate_markers(text: &str) -> bool {
    text.contains("](") && (text.contains("https://") || text.contains("http://"))
}

/// Single-pass `O(N)` line-boundary `CommonMark` fenced code block splitter.
fn for_each_non_fenced_region(text: &str, mut on_region: impl FnMut(&str)) {
    if !text.contains('`') && !text.contains('~') {
        on_region(text);
        return;
    }
    let bytes = text.as_bytes();
    let len = bytes.len();
    let mut line_start = 0_usize;
    let mut region_start = 0_usize;
    let mut active_fence: Option<(u8, usize)> = None;

    while line_start < len {
        let rel_nl = text.get(line_start..).and_then(|s| s.find('\n'));
        let line_end = rel_nl.map_or(len, |p| line_start + p);
        let next_line = rel_nl.map_or(len, |p| line_start + p + 1);
        let raw_line = bytes.get(line_start..line_end).unwrap_or(&[]);
        let line = raw_line.strip_suffix(b"\r").unwrap_or(raw_line);

        match active_fence {
            None => {
                if let Some(fence) = parse_opening_fence(line) {
                    if region_start < line_start
                        && let Some(seg) = text.get(region_start..line_start)
                    {
                        on_region(seg);
                    }
                    active_fence = Some(fence);
                }
            }
            Some((ch, fence_len)) if is_closing_fence(line, ch, fence_len) => {
                active_fence = None;
                region_start = next_line;
            }
            Some(_) => {}
        }
        line_start = next_line;
    }

    if active_fence.is_none()
        && region_start < len
        && let Some(seg) = text.get(region_start..len)
    {
        on_region(seg);
    }
}

fn strip_fence_indent(line: &[u8]) -> Option<&[u8]> {
    let lead = line.iter().take_while(|&&b| b == b' ').count();
    (lead <= 3).then(|| line.get(lead..)).flatten()
}

fn parse_opening_fence(line: &[u8]) -> Option<(u8, usize)> {
    let rest = strip_fence_indent(line)?;
    let ch = *rest.first()?;
    if ch != b'`' && ch != b'~' {
        return None;
    }
    let count = rest.iter().take_while(|&&b| b == ch).count();
    if count < 3 || (ch == b'`' && rest.get(count..).unwrap_or(&[]).contains(&b'`')) {
        return None;
    }
    Some((ch, count))
}

fn is_closing_fence(line: &[u8], fence_char: u8, min_len: usize) -> bool {
    let Some(rest) = strip_fence_indent(line) else {
        return false;
    };
    let count = rest.iter().take_while(|&&b| b == fence_char).count();
    count >= min_len
        && rest
            .get(count..)
            .unwrap_or(&[])
            .iter()
            .all(|&b| b == b' ' || b == b'\t')
}

const C_CLOSE: usize = 0;
const C_OPEN: usize = 1;
const C_NL: usize = 2;
const C_CR: usize = 3;
const C_TICK: usize = 4;
const C_ESC: usize = 5;
const C_RPAREN: usize = 6;

/// Monotonic per-region structural byte cursors preventing quadratic rescans.
#[derive(Default)]
struct RegionCursors([usize; 7]);

impl RegionCursors {
    fn next(&mut self, slot: usize, region: &str, from: usize, needle: u8) -> usize {
        let bytes = region.as_bytes();
        debug_assert!(
            from <= bytes.len() && region.is_char_boundary(from),
            "RegionCursors::next requires a UTF-8 char boundary"
        );
        let Some(cursor) = self.0.get_mut(slot) else {
            return bytes.len();
        };
        if *cursor < from || (*cursor < bytes.len() && bytes.get(*cursor) != Some(&needle)) {
            *cursor = region
                .get(from..)
                .and_then(|s| s.find(char::from(needle)))
                .map_or(bytes.len(), |pos| from + pos);
        }
        *cursor
    }
}

/// Lazy `O(N)` backtick-run index built once per region on the first unclosed backtick run.
#[derive(Default)]
struct BacktickIndex {
    built: bool,
    runs: HashMap<usize, Vec<usize>>,
    failed_lens: HashSet<usize>,
}

impl BacktickIndex {
    fn build(&mut self, bytes: &[u8]) {
        if self.built {
            return;
        }
        self.built = true;
        let mut p = 0_usize;
        while p < bytes.len() {
            let Some(rel) = bytes
                .get(p..)
                .and_then(|s| s.iter().position(|&b| b == b'`'))
            else {
                break;
            };
            let start = p + rel;
            let run_len = count_byte_run(bytes, start, b'`');
            self.runs.entry(run_len).or_default().push(start);
            p = start + run_len;
        }
    }

    /// Finds the next backtick run of exact length `run_len` starting in `[from..limit)`.
    fn find_closing(
        &mut self,
        bytes: &[u8],
        from: usize,
        limit: usize,
        run_len: usize,
    ) -> Option<usize> {
        if self.failed_lens.contains(&run_len) {
            return None;
        }
        if !self.built {
            if let Some(found) = scan_matching_backticks(bytes, from, limit, run_len) {
                return Some(found);
            }
            self.build(bytes);
        }
        let Some(positions) = self.runs.get(&run_len) else {
            self.failed_lens.insert(run_len);
            return None;
        };
        let idx = positions.partition_point(|&pos| pos < from);
        match positions.get(idx).copied() {
            Some(pos) if pos < limit => Some(pos),
            Some(_) => None,
            None => {
                self.failed_lens.insert(run_len);
                None
            }
        }
    }
}

fn count_byte_run(bytes: &[u8], start: usize, needle: u8) -> usize {
    bytes
        .get(start..)
        .map_or(0, |s| s.iter().take_while(|&&b| b == needle).count())
}

fn scan_matching_backticks(
    bytes: &[u8],
    from: usize,
    limit: usize,
    target_len: usize,
) -> Option<usize> {
    let mut p = from;
    while p < limit {
        let rel = bytes
            .get(p..limit)
            .and_then(|s| s.iter().position(|&b| b == b'`'))?;
        let start = p + rel;
        let run_len = count_byte_run(bytes, start, b'`');
        if run_len == target_len {
            return Some(start);
        }
        p = start + run_len;
    }
    None
}

pub(super) const fn is_label_escapable(b: u8) -> bool {
    matches!(b, b'\\' | b'[' | b']' | b'(' | b')' | b'`' | b'~')
}

enum LabelScan {
    Found { close_idx: usize, has_escape: bool },
    JumpTo(usize),
}

fn step_escape(bytes: &[u8], idx: usize) -> (usize, bool) {
    if bytes.get(idx + 1).copied().is_some_and(is_label_escapable) {
        (idx + 2, true)
    } else {
        (idx + 1, false)
    }
}

fn skip_backtick_run(
    bytes: &[u8],
    start: usize,
    limit: usize,
    bt_index: &mut BacktickIndex,
) -> usize {
    let run_len = count_byte_run(bytes, start, b'`');
    let after = start + run_len;
    bt_index
        .find_closing(bytes, after, limit, run_len)
        .map_or(after, |close_bt| close_bt + run_len)
}

fn scan_label(
    region: &str,
    bytes: &[u8],
    open_idx: usize,
    cursors: &mut RegionCursors,
    bt_index: &mut BacktickIndex,
) -> LabelScan {
    let mut pos = open_idx + 1;
    let mut has_escape = false;
    while pos < bytes.len() {
        let next_close = cursors.next(C_CLOSE, region, pos, b']');
        if next_close == bytes.len() {
            return LabelScan::JumpTo(bytes.len());
        }
        let next_open = cursors.next(C_OPEN, region, pos, b'[');
        let next_nl = cursors.next(C_NL, region, pos, b'\n');
        let next_cr = cursors.next(C_CR, region, pos, b'\r');
        let next_tick = cursors.next(C_TICK, region, pos, b'`');
        let next_escape = cursors.next(C_ESC, region, pos, b'\\');
        let earliest = next_close
            .min(next_open)
            .min(next_nl)
            .min(next_cr)
            .min(next_tick)
            .min(next_escape);

        if earliest == next_escape {
            let (next_pos, escaped) = step_escape(bytes, earliest);
            has_escape |= escaped;
            pos = next_pos;
        } else if earliest == next_tick {
            let line_end = cursors
                .next(C_NL, region, earliest + 1, b'\n')
                .min(cursors.next(C_CR, region, earliest + 1, b'\r'));
            pos = skip_backtick_run(bytes, earliest, line_end, bt_index);
        } else if earliest == next_nl || earliest == next_cr {
            return LabelScan::JumpTo(earliest + 1);
        } else if earliest == next_open {
            return LabelScan::JumpTo(earliest);
        } else {
            return LabelScan::Found {
                close_idx: next_close,
                has_escape,
            };
        }
    }
    LabelScan::JumpTo(bytes.len())
}

fn scan_region(region: &str, emitted: &mut usize, on_link: &mut impl FnMut(&str, &str)) {
    let bytes = region.as_bytes();
    let len = bytes.len();
    let mut cursors = RegionCursors::default();
    let mut bt_index = BacktickIndex::default();
    let mut i = 0_usize;

    while i < len && *emitted < MAX_LINKS {
        let next_open = cursors.next(C_OPEN, region, i, b'[');
        if next_open == len {
            break;
        }
        let next_tick = cursors.next(C_TICK, region, i, b'`');
        let next_escape = cursors.next(C_ESC, region, i, b'\\');
        if next_escape < next_open && next_escape < next_tick {
            i = step_escape(bytes, next_escape).0;
            continue;
        }
        if next_tick < next_open {
            i = skip_backtick_run(bytes, next_tick, len, &mut bt_index);
            continue;
        }

        let (close_idx, has_escape) =
            match scan_label(region, bytes, next_open, &mut cursors, &mut bt_index) {
                LabelScan::Found {
                    close_idx,
                    has_escape,
                } => (close_idx, has_escape),
                LabelScan::JumpTo(next_i) => {
                    i = next_i;
                    continue;
                }
            };
        if bytes.get(close_idx + 1) != Some(&b'(') {
            i = close_idx + 1;
            continue;
        }
        let url_start = close_idx + 2;
        let next_rparen = cursors.next(C_RPAREN, region, url_start, b')');
        if next_rparen == len {
            break;
        }
        if let Some((url, end_paren)) = parse_url(region, url_start, next_rparen) {
            if let Some(label) = build_label(region, next_open + 1, close_idx, has_escape) {
                on_link(&label, &url);
                *emitted += 1;
            }
            i = end_paren + 1;
        } else {
            i = url_start;
        }
    }
}
