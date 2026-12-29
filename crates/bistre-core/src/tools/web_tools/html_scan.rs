//! Pure linear-time HTML scanner, entity decoder, attribute parser, and focus-region extractor.

const MAX_ATTR_QUOTE_LOOKAHEAD: usize = 256;
const MIN_FOCUS_REGION_BYTES: usize = 200;

pub(crate) const RAW_TAGS: &[&str] = &["script", "style", "noscript"];

pub(crate) fn is_any_tag(tag: &str, list: &[&str]) -> bool {
    list.iter().any(|n| tag.eq_ignore_ascii_case(n))
}

pub(crate) struct HtmlTag<'a> {
    pub(crate) name: &'a str,
    pub(crate) attrs: &'a str,
    pub(crate) is_close: bool,
    pub(crate) self_closing: bool,
    pub(crate) start: usize,
    pub(crate) end: usize,
}

pub(crate) enum HtmlToken<'a> {
    Text(&'a str),
    Skip,
    Tag(HtmlTag<'a>),
}

pub(crate) struct HtmlScanner<'a> {
    src: &'a str,
    pos: usize,
}

impl<'a> HtmlScanner<'a> {
    pub(crate) fn new(src: &'a str) -> Self {
        Self { src, pos: 0 }
    }

    pub(crate) fn skip_raw_element(&mut self, tag: &str) {
        self.pos = find_closing_raw_tag(self.src.as_bytes(), self.pos, tag.as_bytes());
    }

    pub(crate) fn next_token(&mut self) -> Option<HtmlToken<'a>> {
        let bytes = self.src.as_bytes();
        if self.pos >= bytes.len() {
            return None;
        }
        let start = self.pos;
        let mut i = start;
        while let Some(&ch) = bytes.get(i) {
            if ch != b'<' {
                i += bytes
                    .get(i..)
                    .and_then(|s| s.iter().position(|&b| b == b'<'))
                    .unwrap_or(bytes.len() - i);
                continue;
            }
            if let Some((tok, next)) = self.scan_construct(bytes, i) {
                if i > start {
                    self.pos = i;
                    return Some(HtmlToken::Text(self.src.get(start..i).unwrap_or("")));
                }
                self.pos = next;
                return Some(tok);
            }
            i += 1;
        }
        self.pos = bytes.len();
        Some(HtmlToken::Text(self.src.get(start..).unwrap_or("")))
    }

    fn scan_construct(&self, bytes: &[u8], start: usize) -> Option<(HtmlToken<'a>, usize)> {
        let &after = bytes.get(start + 1)?;
        if bytes.get(start..start + 4) == Some(b"<!--") {
            let end = bytes
                .get(start + 4..)
                .and_then(|r| r.windows(3).position(|w| w == b"-->"))
                .map_or(bytes.len(), |rel| start + 4 + rel + 3);
            return Some((HtmlToken::Skip, end));
        }
        if matches!(after, b'!' | b'?') {
            return Some((HtmlToken::Skip, find_tag_end(bytes, start + 2)));
        }
        let is_close = after == b'/' && bytes.get(start + 2).is_some_and(u8::is_ascii_alphabetic);
        if !after.is_ascii_alphabetic() && !is_close {
            return None;
        }
        let name_start = start + 1 + usize::from(is_close);
        let mut name_end = name_start;
        while bytes
            .get(name_end)
            .is_some_and(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b':'))
        {
            name_end += 1;
        }
        let end = find_tag_end(bytes, name_end);
        let closed = end > name_end && bytes.get(end - 1) == Some(&b'>');
        let inner_end = if closed { end - 1 } else { end };
        let self_closing =
            !is_close && closed && bytes.get(inner_end.saturating_sub(1)) == Some(&b'/');
        let attr_end = inner_end.saturating_sub(usize::from(self_closing));
        let tag = HtmlTag {
            name: self.src.get(name_start..name_end).unwrap_or(""),
            attrs: self.src.get(name_end..attr_end).unwrap_or(""),
            is_close,
            self_closing,
            start,
            end,
        };
        Some((HtmlToken::Tag(tag), end))
    }
}

fn find_tag_end(bytes: &[u8], mut i: usize) -> usize {
    while let Some(&b) = bytes.get(i) {
        if b == b'>' {
            return i + 1;
        }
        if matches!(b, b'"' | b'\'') {
            let win = bytes.get(i + 1..(i + 1 + MAX_ATTR_QUOTE_LOOKAHEAD).min(bytes.len()));
            if let Some(rel) = win.and_then(|s| s.iter().position(|&c| c == b)) {
                i += rel + 2;
                continue;
            }
        }
        i += 1;
    }
    bytes.len()
}

fn find_closing_raw_tag(bytes: &[u8], mut i: usize, tag: &[u8]) -> usize {
    let n = tag.len();
    while let Some(&b) = bytes.get(i) {
        let matches_close = b == b'<'
            && bytes.get(i + 1) == Some(&b'/')
            && bytes
                .get(i + 2..i + 2 + n)
                .is_some_and(|s| s.eq_ignore_ascii_case(tag))
            && bytes
                .get(i + 2 + n)
                .is_none_or(|c| c.is_ascii_whitespace() || matches!(c, b'>' | b'/'));
        if matches_close {
            return find_tag_end(bytes, i + 2 + n);
        }
        i += 1;
    }
    bytes.len()
}

pub(crate) fn extract_html_title(raw: &str) -> Option<String> {
    let mut scanner = HtmlScanner::new(raw);
    let mut title_start = None;
    while let Some(tok) = scanner.next_token() {
        let HtmlToken::Tag(t) = tok else {
            continue;
        };
        if !t.is_close && !t.self_closing && is_any_tag(t.name, RAW_TAGS) {
            scanner.skip_raw_element(t.name);
            continue;
        }
        if !t.name.eq_ignore_ascii_case("title") {
            continue;
        }
        if !t.is_close && !t.self_closing && title_start.is_none() {
            title_start = Some(t.end);
        } else if t.is_close
            && let Some(from) = title_start
        {
            let cleaned = strip_html_tags(raw.get(from..t.start).unwrap_or(""));
            return (!cleaned.is_empty()).then(|| cleaned.chars().take(200).collect());
        }
    }
    None
}

pub(crate) fn strip_html_tags(raw: &str) -> String {
    let decoded = decode_html_entities(&strip_html_raw(raw, " "));
    let mut out = String::with_capacity(decoded.len());
    push_collapsed_ws(&mut out, &decoded);
    out
}

fn strip_html_raw(raw: &str, sep: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut scanner = HtmlScanner::new(raw);
    while let Some(tok) = scanner.next_token() {
        match tok {
            HtmlToken::Text(text) => out.push_str(text),
            HtmlToken::Tag(t) => {
                if !t.is_close && !t.self_closing && is_any_tag(t.name, RAW_TAGS) {
                    scanner.skip_raw_element(t.name);
                }
                push_sep_if_needed(&mut out, sep);
            }
            HtmlToken::Skip => push_sep_if_needed(&mut out, sep),
        }
    }
    out
}

fn push_sep_if_needed(out: &mut String, sep: &str) {
    if !sep.is_empty() && !out.is_empty() && !out.ends_with(sep) {
        out.push_str(sep);
    }
}

/// Decodes common HTML named and numeric character references in `O(N)` time.
#[must_use]
pub(crate) fn decode_html_entities(raw: &str) -> String {
    if !raw.contains('&') {
        return raw.to_owned();
    }
    let mut out = String::with_capacity(raw.len());
    push_decoded_entities(&mut out, raw);
    out
}

pub(crate) fn push_decoded_entities(out: &mut String, mut rest: &str) {
    while let Some((before, tail)) = rest.split_once('&') {
        out.push_str(before);
        let win = tail.as_bytes().get(..tail.len().min(12)).unwrap_or(&[]);
        if let Some(semi) = win.iter().position(|&b| b == b';')
            && semi > 0
            && let Some(entity) = tail.get(..semi)
            && push_one_entity(out, entity)
        {
            rest = tail.get(semi + 1..).unwrap_or("");
            continue;
        }
        out.push('&');
        rest = tail;
    }
    out.push_str(rest);
}

fn push_one_entity(out: &mut String, entity: &str) -> bool {
    if let Some(num) = entity.strip_prefix('#') {
        let cp = match num.strip_prefix(['x', 'X']) {
            Some(hex) => u32::from_str_radix(hex, 16),
            None => num.parse::<u32>(),
        };
        if let Ok(v) = cp
            && v != 0
            && let Some(ch) = char::from_u32(v)
        {
            out.push(ch);
            return true;
        }
        return false;
    }
    let mut lower = [0_u8; 12];
    let bytes = entity.as_bytes();
    let Some(dst_slice) = lower.get_mut(..bytes.len()) else {
        return false;
    };
    for (dst, &src) in dst_slice.iter_mut().zip(bytes) {
        *dst = src.to_ascii_lowercase();
    }
    let mapped = match &*dst_slice {
        b"amp" => "&",
        b"lt" => "<",
        b"gt" => ">",
        b"quot" | b"ldquo" | b"rdquo" => "\"",
        b"apos" | b"lsquo" | b"rsquo" => "'",
        b"nbsp" => " ",
        b"mdash" => " - ",
        b"ndash" => "-",
        b"hellip" => "...",
        _ => return false,
    };
    out.push_str(mapped);
    true
}

#[derive(Default)]
struct RegionTracker {
    depth: usize,
    start: Option<usize>,
}

impl RegionTracker {
    fn step<'a>(&mut self, html: &'a str, t: &HtmlTag<'_>) -> Option<&'a str> {
        if !t.is_close && !t.self_closing {
            if self.depth == 0 {
                self.start = Some(t.end);
            }
            self.depth += 1;
            return None;
        }
        if !t.is_close || self.depth == 0 {
            return None;
        }
        self.depth -= 1;
        if self.depth == 0
            && let Some(from) = self.start.take()
            && t.start.saturating_sub(from) >= MIN_FOCUS_REGION_BYTES
        {
            return html.get(from..t.start);
        }
        None
    }
}

pub(crate) fn find_focus_region(html: &str) -> &str {
    let mut scanner = HtmlScanner::new(html);
    let (mut main_r, mut art_r, mut best_art) =
        (RegionTracker::default(), RegionTracker::default(), None);
    while let Some(tok) = scanner.next_token() {
        let HtmlToken::Tag(t) = tok else {
            continue;
        };
        if !t.is_close && !t.self_closing && is_any_tag(t.name, RAW_TAGS) {
            scanner.skip_raw_element(t.name);
        } else if t.name.eq_ignore_ascii_case("main") {
            if let Some(slice) = main_r.step(html, &t) {
                return slice;
            }
        } else if t.name.eq_ignore_ascii_case("article")
            && best_art.is_none()
            && let Some(slice) = art_r.step(html, &t)
        {
            best_art = Some(slice);
        }
    }
    best_art.unwrap_or(html)
}

pub(crate) fn extract_attr<'a>(mut rest: &'a str, target: &str) -> Option<&'a str> {
    while !rest.is_empty() {
        rest = rest.trim_start();
        let name_end = rest
            .bytes()
            .position(|b| !(b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b':')))
            .unwrap_or(rest.len());
        let Some((name, tail)) = (name_end > 0)
            .then(|| rest.split_at_checked(name_end))
            .flatten()
        else {
            let mut chars = rest.chars();
            chars.next();
            rest = chars.as_str();
            continue;
        };
        let Some(after_eq) = tail.trim_start().strip_prefix('=') else {
            rest = tail;
            continue;
        };
        let (val, next) = split_attr_value(after_eq.trim_start())?;
        if name.eq_ignore_ascii_case(target) {
            return Some(val);
        }
        rest = next;
    }
    None
}

fn split_attr_value(after_eq: &str) -> Option<(&str, &str)> {
    match after_eq.as_bytes().first() {
        Some(&q @ (b'"' | b'\'')) => {
            let inner = after_eq.get(1..).unwrap_or("");
            Some(inner.split_once(char::from(q)).unwrap_or((inner, "")))
        }
        Some(_) => {
            let end = after_eq
                .bytes()
                .position(|b| b.is_ascii_whitespace())
                .unwrap_or(after_eq.len());
            Some(after_eq.split_at_checked(end).unwrap_or((after_eq, "")))
        }
        None => None,
    }
}

pub(crate) fn push_collapsed_ws(out: &mut String, raw: &str) {
    for (idx, word) in raw.split_whitespace().enumerate() {
        if idx > 0 {
            out.push(' ');
        }
        out.push_str(word);
    }
}
