//! Zero-copy-fast-path TeX delimiter normalization and streaming tail stabilization.

use std::borrow::Cow;
use std::collections::HashMap;

/// Converts `\[...\]` and `\(...\)` TeX delimiters in prose segments only into
/// `$$...$$` / `$...$`, preserving backtick fences, tilde fences (`~~~`), and
/// arbitrary-length inline backtick code spans verbatim in linear time.
///
/// Returns [`Cow::Borrowed`] without allocating whenever no prose TeX delimiter
/// actually rewrites.
pub(in super::super) fn normalize_tex_delimiters(source: &str) -> Cow<'_, str> {
    if !source.contains(r"\(") && !source.contains(r"\[") {
        return Cow::Borrowed(source);
    }
    if !source.contains('`') && !source.contains("~~~") {
        return normalize_prose_tex(source);
    }

    let mut out: Option<String> = None;
    let len = source.len();
    let mut pos = 0;
    let mut prose_start = 0;

    while pos < len {
        let line_end = find_line_end(source, pos);
        if let Some((fence_char, fence_len)) = match_fence_open(source, pos, line_end) {
            if pos > prose_start
                && let Some(prose) = source.get(prose_start..pos)
            {
                append_normalized_prose_chunk(source, prose_start, prose, &mut out);
            }
            let scan = scan_past_fence(source, line_end, fence_char, fence_len);
            if let Some(buf) = out.as_mut()
                && let Some(fenced) = source.get(pos..scan)
            {
                buf.push_str(fenced);
            }
            pos = scan;
            prose_start = scan;
        } else {
            pos = if line_end < len { line_end + 1 } else { len };
        }
    }

    if prose_start < len
        && let Some(tail) = source.get(prose_start..)
    {
        append_normalized_prose_chunk(source, prose_start, tail, &mut out);
    }
    match out {
        Some(owned) => Cow::Owned(owned),
        None => Cow::Borrowed(source),
    }
}

fn scan_past_fence(source: &str, open_line_end: usize, fence_char: u8, fence_len: usize) -> usize {
    let len = source.len();
    let mut scan = if open_line_end < len {
        open_line_end + 1
    } else {
        len
    };
    while scan < len {
        let next_end = find_line_end(source, scan);
        let is_close = is_fence_close(source, scan, next_end, fence_char, fence_len);
        scan = if next_end < len { next_end + 1 } else { len };
        if is_close {
            break;
        }
    }
    scan
}

fn find_line_end(source: &str, start: usize) -> usize {
    source
        .get(start..)
        .and_then(|s| s.find('\n'))
        .map_or(source.len(), |rel| start + rel)
}

fn match_fence_open(source: &str, line_start: usize, line_end: usize) -> Option<(u8, usize)> {
    let bytes = source.as_bytes();
    let mut i = line_start;
    let mut spaces = 0;
    while i < line_end && spaces < 3 && bytes.get(i) == Some(&b' ') {
        i += 1;
        spaces += 1;
    }
    let &ch = bytes.get(i).filter(|_| i < line_end)?;
    if ch != b'`' && ch != b'~' {
        return None;
    }
    let mut count = 0;
    while i < line_end && bytes.get(i) == Some(&ch) {
        i += 1;
        count += 1;
    }
    if count < 3 {
        return None;
    }
    // CommonMark: backtick fence info strings cannot contain backticks.
    if ch == b'`'
        && bytes
            .get(i..line_end)
            .is_some_and(|rest| rest.contains(&b'`'))
    {
        return None;
    }
    Some((ch, count))
}

fn is_fence_close(
    source: &str,
    line_start: usize,
    line_end: usize,
    fence_char: u8,
    min_len: usize,
) -> bool {
    let bytes = source.as_bytes();
    let mut i = line_start;
    let mut spaces = 0;
    while i < line_end && spaces < 3 && bytes.get(i) == Some(&b' ') {
        i += 1;
        spaces += 1;
    }
    let mut count = 0;
    while i < line_end && bytes.get(i) == Some(&fence_char) {
        i += 1;
        count += 1;
    }
    if count < min_len {
        return false;
    }
    bytes
        .get(i..line_end)
        .is_some_and(|rest| rest.iter().all(|b| matches!(b, b' ' | b'\t' | b'\r')))
}

fn append_normalized_prose_chunk(
    source: &str,
    chunk_offset: usize,
    chunk: &str,
    out: &mut Option<String>,
) {
    if !chunk.contains(r"\(") && !chunk.contains(r"\[") {
        if let Some(buf) = out.as_mut() {
            buf.push_str(chunk);
        }
        return;
    }
    if !chunk.contains('`') {
        push_normalized_prose_tex(source, chunk_offset, chunk, out);
        return;
    }

    // Split on blank lines so an unclosed backtick in one paragraph cannot
    // swallow TeX delimiters in a later paragraph.
    let len = chunk.len();
    let mut para_start = 0;
    let mut pos = 0;
    while pos < len {
        let line_end = find_line_end(chunk, pos);
        let next_pos = if line_end < len { line_end + 1 } else { len };
        if is_blank_line(chunk, pos, line_end) {
            if pos > para_start
                && let Some(para) = chunk.get(para_start..pos)
            {
                append_normalized_paragraph(source, chunk_offset + para_start, para, out);
            }
            if let Some(buf) = out.as_mut()
                && let Some(blank) = chunk.get(pos..next_pos)
            {
                buf.push_str(blank);
            }
            para_start = next_pos;
        }
        pos = next_pos;
    }
    if para_start < len
        && let Some(tail) = chunk.get(para_start..)
    {
        append_normalized_paragraph(source, chunk_offset + para_start, tail, out);
    }
}

fn is_blank_line(source: &str, start: usize, end: usize) -> bool {
    source.as_bytes().get(start..end).is_some_and(|line| {
        line.iter()
            .all(|b| matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
    })
}

fn index_backtick_runs(bytes: &[u8]) -> HashMap<usize, Vec<usize>> {
    let mut runs_by_len: HashMap<usize, Vec<usize>> = HashMap::new();
    let len = bytes.len();
    let mut scan = 0;
    while scan < len {
        if bytes.get(scan) == Some(&b'`') {
            let start = scan;
            while scan < len && bytes.get(scan) == Some(&b'`') {
                scan += 1;
            }
            runs_by_len.entry(scan - start).or_default().push(start);
        } else {
            scan += 1;
        }
    }
    runs_by_len
}

fn append_normalized_paragraph(
    source: &str,
    para_offset: usize,
    para: &str,
    out: &mut Option<String>,
) {
    if !para.contains(r"\(") && !para.contains(r"\[") {
        if let Some(buf) = out.as_mut() {
            buf.push_str(para);
        }
        return;
    }
    if !para.contains('`') {
        push_normalized_prose_tex(source, para_offset, para, out);
        return;
    }

    // Pre-index all backtick runs by length for amortized O(1) closer lookup.
    let bytes = para.as_bytes();
    let len = bytes.len();
    let runs_by_len = index_backtick_runs(bytes);
    let mut cursors: HashMap<usize, usize> = HashMap::new();
    let mut prose_start = 0;
    let mut i = 0;
    while i < len {
        let Some(&b) = bytes.get(i) else {
            break;
        };
        if b == b'\\' && bytes.get(i + 1) == Some(&b'`') {
            i += 2;
            continue;
        }
        if b == b'`' {
            let open_start = i;
            while i < len && bytes.get(i) == Some(&b'`') {
                i += 1;
            }
            let tick_len = i - open_start;
            if let Some(close_start) =
                next_backtick_closer(&runs_by_len, &mut cursors, tick_len, open_start)
            {
                let close_end = close_start + tick_len;
                if open_start > prose_start
                    && let Some(prose) = para.get(prose_start..open_start)
                {
                    push_normalized_prose_tex(source, para_offset + prose_start, prose, out);
                }
                if let Some(buf) = out.as_mut()
                    && let Some(code_span) = para.get(open_start..close_end)
                {
                    buf.push_str(code_span);
                }
                i = close_end;
                prose_start = close_end;
            }
            continue;
        }
        i += 1;
    }

    if prose_start < len
        && let Some(tail) = para.get(prose_start..)
    {
        push_normalized_prose_tex(source, para_offset + prose_start, tail, out);
    }
}

fn next_backtick_closer(
    runs_by_len: &HashMap<usize, Vec<usize>>,
    cursors: &mut HashMap<usize, usize>,
    tick_len: usize,
    open_start: usize,
) -> Option<usize> {
    let runs = runs_by_len.get(&tick_len)?;
    let cursor = cursors.entry(tick_len).or_insert(0);
    while let Some(&pos) = runs.get(*cursor) {
        if pos <= open_start {
            *cursor += 1;
        } else {
            break;
        }
    }
    runs.get(*cursor).copied()
}

fn push_normalized_prose_tex(source: &str, seg_offset: usize, seg: &str, out: &mut Option<String>) {
    match normalize_prose_tex(seg) {
        Cow::Borrowed(unchanged) => {
            if let Some(buf) = out.as_mut() {
                buf.push_str(unchanged);
            }
        }
        Cow::Owned(rewritten) => {
            let buf = out.get_or_insert_with(|| {
                let mut s = String::with_capacity(source.len() + 16);
                if let Some(prefix) = source.get(..seg_offset) {
                    s.push_str(prefix);
                }
                s
            });
            buf.push_str(&rewritten);
        }
    }
}

fn normalize_prose_tex(prose: &str) -> Cow<'_, str> {
    if !prose.contains(r"\(") && !prose.contains(r"\[") {
        return Cow::Borrowed(prose);
    }
    match replace_delimited(prose, r"\[", r"\]", "\n\n$$", "$$\n\n", true) {
        Cow::Borrowed(unchanged) => replace_delimited(unchanged, r"\(", r"\)", "$", "$", false),
        Cow::Owned(step1) => match replace_delimited(&step1, r"\(", r"\)", "$", "$", false) {
            Cow::Borrowed(_) => Cow::Owned(step1),
            Cow::Owned(step2) => Cow::Owned(step2),
        },
    }
}

fn replace_delimited<'a>(
    input: &'a str,
    open: &str,
    close: &str,
    rep_open: &str,
    rep_close: &str,
    allow_newline: bool,
) -> Cow<'a, str> {
    if !input.contains(open) {
        return Cow::Borrowed(input);
    }
    let mut out: Option<String> = None;
    let mut consumed = 0usize;
    let mut rest = input;
    while let Some(start) = rest.find(open) {
        let after_open = rest.get(start + open.len()..).unwrap_or("");
        if let Some(end) = after_open.find(close) {
            let inner = after_open.get(..end).unwrap_or("");
            if !inner.is_empty() && (allow_newline || !inner.contains('\n')) {
                let buf = out.get_or_insert_with(|| {
                    let mut s = String::with_capacity(input.len() + 16);
                    if let Some(prefix) = input.get(..consumed) {
                        s.push_str(prefix);
                    }
                    s
                });
                if let Some(before) = rest.get(..start) {
                    buf.push_str(before);
                }
                buf.push_str(rep_open);
                buf.push_str(inner);
                buf.push_str(rep_close);
                let advance = start + open.len() + end + close.len();
                consumed += advance;
                rest = after_open.get(end + close.len()..).unwrap_or("");
                continue;
            }
        }
        let advance = start + open.len();
        if let Some(buf) = out.as_mut()
            && let Some(skipped) = rest.get(..advance)
        {
            buf.push_str(skipped);
        }
        consumed += advance;
        rest = after_open;
    }
    match out {
        Some(mut buf) => {
            buf.push_str(rest);
            Cow::Owned(buf)
        }
        None => Cow::Borrowed(input),
    }
}

fn streaming_tail_suffix(source: &str) -> &'static str {
    let tail = source
        .rfind("\n\n")
        .and_then(|pos| source.get(pos + 2..))
        .unwrap_or(source);
    if tail.bytes().filter(|&b| b == b'`').count() % 2 == 1 {
        return "`";
    }
    let odd_bold = tail.matches("**").count() % 2 == 1;
    let odd_strike = tail.matches("~~").count() % 2 == 1;
    match (odd_bold, odd_strike) {
        (true, true) => "**~~",
        (true, false) => "**",
        (false, true) => "~~",
        (false, false) => "",
    }
}

/// Closes unbalanced inline `` ` ``, `**`, or `~~` markers in the active streaming tail paragraph.
///
/// Returns [`Cow::Borrowed`] without allocating when all tail markers are balanced.
pub(in super::super) fn stabilize_streaming_tail(source: &str) -> Cow<'_, str> {
    let suffix = streaming_tail_suffix(source);
    if suffix.is_empty() {
        return Cow::Borrowed(source);
    }
    let mut out = String::with_capacity(source.len() + suffix.len());
    out.push_str(source);
    out.push_str(suffix);
    Cow::Owned(out)
}

/// Appends closing inline markers in-place on an owned buffer during streaming.
pub(super) fn stabilize_streaming_tail_in_place(buf: &mut String) {
    let suffix = streaming_tail_suffix(buf);
    if !suffix.is_empty() {
        buf.push_str(suffix);
    }
}
