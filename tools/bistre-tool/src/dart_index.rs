//! Single-pass parallel Dart lexical fact index shared across `bistre-tool` guards.
//!
//! Lexes every `.dart` file under `apps/bistre_app/lib/` once in parallel to extract:
//! - ASCII code identifiers (outside comments and strings) for `dead-settings-field`
//! - `L10nKey.<ident>` references, `L10nKey` byte offsets, and `t(`/`tr(` call sites for `i18n`
//! - Dotted string literals for `i18n-unused-key` and `settings-ui-parity`
//! - `BistreUiIcon.<ident>` references for `flutter-icon-unused`
//! - `MethodChannel` / host-bridge reference flag for `host-channel-method-parity`

use std::collections::{BTreeMap, BTreeSet};

use crate::scan_util::skip_c_comment;
use crate::workspace::worker_count;

/// Compact `Send + Sync` lexical facts extracted from a single Dart file in one pass.
#[derive(Debug, Default)]
pub(crate) struct DartFileIndex {
    pub(crate) code_idents: BTreeSet<String>,
    pub(crate) l10n_key_idents: BTreeSet<String>,
    pub(crate) ui_icon_idents: BTreeSet<String>,
    pub(crate) dotted_string_literals: BTreeSet<String>,
    pub(crate) l10n_key_offsets: Vec<usize>,
    pub(crate) t_call_spans: Vec<(usize, usize)>,
    pub(crate) has_method_channel_ref: bool,
}

/// Indexes all `.dart` files under `apps/bistre_app/lib/` in parallel.
pub(crate) fn build_dart_index(
    files: &BTreeMap<String, String>,
) -> Result<BTreeMap<String, DartFileIndex>, String> {
    let entries: Vec<(&str, &str)> = files
        .iter()
        .filter_map(|(rel, src)| {
            (rel.starts_with("apps/bistre_app/lib/")
                && std::path::Path::new(rel)
                    .extension()
                    .is_some_and(|e| e.eq_ignore_ascii_case("dart")))
            .then_some((rel.as_str(), src.as_str()))
        })
        .collect();
    if entries.is_empty() {
        return Ok(BTreeMap::new());
    }

    let workers = worker_count(entries.len());
    let chunk_size = entries.len().div_ceil(workers).max(1);
    let mut out = BTreeMap::new();
    std::thread::scope(|scope| -> Result<(), String> {
        let handles: Vec<_> = entries
            .chunks(chunk_size)
            .map(|chunk| {
                scope.spawn(move || {
                    chunk
                        .iter()
                        .map(|&(rel, src)| (rel.to_owned(), index_dart_file(src)))
                        .collect::<Vec<_>>()
                })
            })
            .collect();

        for handle in handles {
            let part = handle
                .join()
                .map_err(|_| "dart index worker thread panicked".to_owned())?;
            for (rel, idx) in part {
                out.insert(rel, idx);
            }
        }
        Ok(())
    })?;
    Ok(out)
}

/// Lexes a single Dart source file in one pass and extracts all shared guard facts.
#[must_use]
pub(crate) fn index_dart_file(src: &str) -> DartFileIndex {
    let bytes = src.as_bytes();
    let mut idx = DartFileIndex::default();
    let mut interp_stack: Vec<(u8, bool, usize)> = Vec::new();
    let mut i = 0;

    while let Some(&b) = bytes.get(i) {
        let next_comment = skip_c_comment(bytes, i);
        if next_comment > i {
            i = next_comment;
            continue;
        }

        if let Some(top) = interp_stack.last_mut() {
            if b == b'{' {
                top.2 += 1;
                i += 1;
                continue;
            }
            if b == b'}' {
                top.2 -= 1;
                if top.2 == 0 {
                    let (quote, triple, _) = interp_stack.pop().unwrap_or((b'\'', false, 0));
                    i = continue_dart_string(
                        src,
                        bytes,
                        i + 1,
                        quote,
                        triple,
                        &mut interp_stack,
                        &mut idx,
                    );
                    continue;
                }
                i += 1;
                continue;
            }
        }

        if let Some(next_i) = scan_dart_string_literal(src, bytes, i, &mut interp_stack, &mut idx) {
            i = next_i;
            continue;
        }

        if b.is_ascii_alphabetic() || b == b'_' {
            let start = i;
            i += 1;
            while bytes
                .get(i)
                .is_some_and(|c| c.is_ascii_alphanumeric() || *c == b'_')
            {
                i += 1;
            }
            let Some(ident) = src.get(start..i) else {
                continue;
            };
            idx.code_idents.insert(ident.to_owned());

            match ident {
                "L10nKey" => {
                    idx.l10n_key_offsets.push(start);
                    if bytes.get(i) == Some(&b'.') {
                        let m_start = i + 1;
                        let m_end = scan_ident_end(bytes, m_start);
                        if m_end > m_start
                            && let Some(member) = src.get(m_start..m_end)
                        {
                            idx.l10n_key_idents.insert(member.to_owned());
                        }
                    }
                }
                "BistreUiIcon" => {
                    if bytes.get(i) == Some(&b'.') {
                        let m_start = i + 1;
                        let m_end = scan_ident_end(bytes, m_start);
                        if m_end > m_start
                            && let Some(member) = src.get(m_start..m_end)
                        {
                            idx.ui_icon_idents.insert(member.to_owned());
                        }
                    }
                }
                "t" | "tr" => {
                    let prev = start.checked_sub(1).and_then(|p| bytes.get(p).copied());
                    let eligible = ident == "t" || prev != Some(b'.');
                    if eligible {
                        let after = skip_ws_and_comments(bytes, i);
                        if bytes.get(after) == Some(&b'(') {
                            idx.t_call_spans.push((start, after));
                        }
                    }
                }
                "MethodChannel" | "invokeHostChannel" | "invokeChannelBool"
                | "_invokePowerState" | "phoneUseChannel" => {
                    idx.has_method_channel_ref = true;
                }
                _ => {}
            }
            continue;
        }

        i += 1;
    }

    idx
}

fn scan_ident_end(bytes: &[u8], start: usize) -> usize {
    let mut i = start;
    while bytes
        .get(i)
        .is_some_and(|&b| b.is_ascii_alphanumeric() || b == b'_')
    {
        i += 1;
    }
    i
}

fn skip_ws_and_comments(bytes: &[u8], mut i: usize) -> usize {
    while i < bytes.len() {
        if bytes.get(i).is_some_and(u8::is_ascii_whitespace) {
            i += 1;
            continue;
        }
        let next = skip_c_comment(bytes, i);
        if next > i {
            i = next;
            continue;
        }
        break;
    }
    i
}

fn record_string_segment(lit: &str, idx: &mut DartFileIndex) {
    if is_dotted_key_literal(lit) {
        idx.dotted_string_literals.insert(lit.to_owned());
    }
    if lit.contains("dev.bistre.app/") || lit.contains("bistre/desktop_host") {
        idx.has_method_channel_ref = true;
    }
}

/// Scans a Dart string literal starting at `i`, entering `${...}` interpolations in-place.
fn scan_dart_string_literal(
    src: &str,
    bytes: &[u8],
    i: usize,
    interp_stack: &mut Vec<(u8, bool, usize)>,
    idx: &mut DartFileIndex,
) -> Option<usize> {
    let allow_raw = i == 0
        || !bytes
            .get(i - 1)
            .is_some_and(|&p| p.is_ascii_alphanumeric() || p == b'_' || p == b'$');
    let (raw, q_pos) = if allow_raw
        && bytes.get(i) == Some(&b'r')
        && matches!(bytes.get(i + 1), Some(b'\'' | b'"'))
    {
        (true, i + 1)
    } else if matches!(bytes.get(i), Some(b'\'' | b'"')) {
        (false, i)
    } else {
        return None;
    };
    let quote = *bytes.get(q_pos)?;
    let triple = bytes.get(q_pos + 1) == Some(&quote) && bytes.get(q_pos + 2) == Some(&quote);
    let content_start = if triple { q_pos + 3 } else { q_pos + 1 };
    if raw {
        let mut j = content_start;
        while let Some(&b) = bytes.get(j) {
            if triple {
                if b == quote
                    && bytes.get(j + 1) == Some(&quote)
                    && bytes.get(j + 2) == Some(&quote)
                {
                    if let Some(lit) = src.get(content_start..j) {
                        record_string_segment(lit, idx);
                    }
                    return Some(j + 3);
                }
            } else if b == quote {
                if let Some(lit) = src.get(content_start..j) {
                    record_string_segment(lit, idx);
                }
                return Some(j + 1);
            }
            j += 1;
        }
        return Some(bytes.len());
    }
    Some(continue_dart_string(
        src,
        bytes,
        content_start,
        quote,
        triple,
        interp_stack,
        idx,
    ))
}

fn continue_dart_string(
    src: &str,
    bytes: &[u8],
    content_start: usize,
    quote: u8,
    triple: bool,
    interp_stack: &mut Vec<(u8, bool, usize)>,
    idx: &mut DartFileIndex,
) -> usize {
    let mut j = content_start;
    while let Some(&b) = bytes.get(j) {
        if b == b'\\' {
            j += 2;
            continue;
        }
        if b == b'$' && bytes.get(j + 1) == Some(&b'{') {
            if let Some(lit) = src.get(content_start..j)
                && (lit.contains("dev.bistre.app/") || lit.contains("bistre/desktop_host"))
            {
                idx.has_method_channel_ref = true;
            }
            interp_stack.push((quote, triple, 1));
            return j + 2;
        }
        if triple {
            if b == quote && bytes.get(j + 1) == Some(&quote) && bytes.get(j + 2) == Some(&quote) {
                if let Some(lit) = src.get(content_start..j) {
                    record_string_segment(lit, idx);
                }
                return j + 3;
            }
        } else if b == quote {
            if let Some(lit) = src.get(content_start..j) {
                record_string_segment(lit, idx);
            }
            return j + 1;
        }
        j += 1;
    }
    bytes.len()
}

fn is_dotted_key_literal(s: &str) -> bool {
    let bytes = s.as_bytes();
    if bytes.len() < 3 || bytes.first() == Some(&b'.') || bytes.last() == Some(&b'.') {
        return false;
    }
    let mut has_dot = false;
    for &b in bytes {
        if b == b'.' {
            has_dot = true;
        } else if !(b.is_ascii_alphanumeric() || b == b'_' || b == b'-') {
            return false;
        }
    }
    has_dot
}
