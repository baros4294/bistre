//! Tokenization and native host handler parsers for `host-channel-method-parity`.

use std::collections::{BTreeMap, BTreeSet};

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum TokKind {
    Ident(String),
    Str(String),
    Punct(char),
}

#[derive(Debug, Clone)]
pub(crate) struct Tok {
    pub(crate) kind: TokKind,
    pub(crate) line: usize,
}

pub(crate) fn tok_is_punct(toks: &[Tok], idx: usize, ch: char) -> bool {
    toks.get(idx).is_some_and(|t| t.kind == TokKind::Punct(ch))
}

pub(crate) fn tok_ident(toks: &[Tok], idx: usize) -> Option<&str> {
    match toks.get(idx).map(|t| &t.kind) {
        Some(TokKind::Ident(s)) => Some(s.as_str()),
        _ => None,
    }
}

pub(crate) fn tok_str(toks: &[Tok], idx: usize) -> Option<&str> {
    match toks.get(idx).map(|t| &t.kind) {
        Some(TokKind::Str(s)) => Some(s.as_str()),
        _ => None,
    }
}

/// Tokenizes C-like source (Dart, Kotlin, C/C++), stripping `//` and `/* */` comments.
pub(crate) fn tokenize_code(src: &str, allow_single_quoted_strings: bool) -> Vec<Tok> {
    let bytes = src.as_bytes();
    let mut out = Vec::new();
    let mut i = 0;
    let mut line = 1usize;

    while let Some(&b) = bytes.get(i) {
        if b == b'\n' {
            line += 1;
            i += 1;
        } else if b.is_ascii_whitespace() {
            i += 1;
        } else if b == b'/' && bytes.get(i + 1) == Some(&b'/') {
            i = skip_line_comment(bytes, i + 2);
        } else if b == b'/' && bytes.get(i + 1) == Some(&b'*') {
            i = skip_block_comment(bytes, i + 2, &mut line);
        } else if b == b'"' || (allow_single_quoted_strings && b == b'\'') {
            let (tok, next) = read_string_tok(bytes, i, b, &mut line);
            out.push(tok);
            i = next;
        } else if b.is_ascii_alphabetic() || b == b'_' {
            let start = i;
            i += 1;
            while bytes
                .get(i)
                .is_some_and(|c| c.is_ascii_alphanumeric() || *c == b'_')
            {
                i += 1;
            }
            if let Some(ident) = src.get(start..i) {
                out.push(Tok {
                    kind: TokKind::Ident(ident.to_owned()),
                    line,
                });
            }
        } else {
            out.push(Tok {
                kind: TokKind::Punct(b as char),
                line,
            });
            i += 1;
        }
    }
    out
}

fn skip_line_comment(bytes: &[u8], mut i: usize) -> usize {
    while bytes.get(i).is_some_and(|&c| c != b'\n') {
        i += 1;
    }
    i
}

fn skip_block_comment(bytes: &[u8], mut i: usize, line: &mut usize) -> usize {
    while let Some(&c) = bytes.get(i) {
        if c == b'*' && bytes.get(i + 1) == Some(&b'/') {
            return i + 2;
        }
        if c == b'\n' {
            *line += 1;
        }
        i += 1;
    }
    bytes.len()
}

fn read_string_tok(bytes: &[u8], start: usize, quote: u8, line: &mut usize) -> (Tok, usize) {
    let start_line = *line;
    let mut i = start + 1;
    let mut val = String::new();
    while let Some(&cur) = bytes.get(i) {
        if cur == b'\\'
            && let Some(&next) = bytes.get(i + 1)
        {
            if next == b'\n' {
                *line += 1;
            }
            val.push(next as char);
            i += 2;
            continue;
        }
        if cur == quote {
            i += 1;
            break;
        }
        if cur == b'\n' {
            *line += 1;
        }
        val.push(cur as char);
        i += 1;
    }
    (
        Tok {
            kind: TokKind::Str(val),
            line: start_line,
        },
        i,
    )
}

pub(crate) fn resolve_const(name: &str, consts: &BTreeMap<String, String>) -> Option<String> {
    let mut cur = name;
    for _ in 0..8 {
        if let Some(val) = consts.get(cur) {
            if let Some(target) = val.strip_prefix('@') {
                cur = target;
                continue;
            }
            return Some(val.clone());
        }
        if let Some((_, short)) = cur.rsplit_once('.')
            && let Some(val) = consts.get(short)
        {
            if let Some(target) = val.strip_prefix('@') {
                cur = target;
                continue;
            }
            return Some(val.clone());
        }
        return None;
    }
    None
}

pub(crate) fn parse_const_string_decls(toks: &[Tok], out: &mut BTreeMap<String, String>) {
    let mut i = 0;
    while i + 2 < toks.len() {
        let Some(lhs) = tok_ident(toks, i) else {
            i += 1;
            continue;
        };
        if !tok_is_punct(toks, i + 1, '=') {
            i += 1;
            continue;
        }
        if let Some(val) = tok_str(toks, i + 2) {
            out.insert(lhs.to_owned(), val.to_owned());
            i += 3;
        } else if let Some(rhs_a) = tok_ident(toks, i + 2)
            && tok_is_punct(toks, i + 3, '.')
            && let Some(rhs_b) = tok_ident(toks, i + 4)
        {
            out.insert(lhs.to_owned(), format!("@{rhs_a}.{rhs_b}"));
            i += 5;
        } else {
            i += 2;
        }
    }
}

pub(crate) fn extract_str_or_const(
    toks: &[Tok],
    idx: usize,
    consts: &BTreeMap<String, String>,
) -> Option<String> {
    if let Some(s) = tok_str(toks, idx) {
        return Some(s.to_owned());
    }
    let a = tok_ident(toks, idx)?;
    if tok_is_punct(toks, idx + 1, '.')
        && let Some(b) = tok_ident(toks, idx + 2)
    {
        return resolve_const(&format!("{a}.{b}"), consts).or_else(|| resolve_const(b, consts));
    }
    resolve_const(a, consts)
}

pub(crate) fn split_top_level_args(toks: &[Tok], open_paren: usize) -> Option<Vec<(usize, usize)>> {
    if !tok_is_punct(toks, open_paren, '(') {
        return None;
    }
    let mut args = Vec::new();
    let mut i = open_paren + 1;
    let mut start = i;
    let (mut paren, mut brace, mut bracket, mut angle) = (0usize, 0usize, 0usize, 0usize);
    while let Some(tok) = toks.get(i) {
        match tok.kind {
            TokKind::Punct('(') => paren += 1,
            TokKind::Punct(')') if paren == 0 && brace == 0 && bracket == 0 => {
                if start < i {
                    args.push((start, i));
                }
                return Some(args);
            }
            TokKind::Punct(')') => paren = paren.saturating_sub(1),
            TokKind::Punct('{') => brace += 1,
            TokKind::Punct('}') => brace = brace.saturating_sub(1),
            TokKind::Punct('[') => bracket += 1,
            TokKind::Punct(']') => bracket = bracket.saturating_sub(1),
            TokKind::Punct('<') => angle += 1,
            TokKind::Punct('>') => angle = angle.saturating_sub(1),
            TokKind::Punct(',') if paren == 0 && brace == 0 && bracket == 0 && angle == 0 => {
                args.push((start, i));
                start = i + 1;
            }
            _ => {}
        }
        i += 1;
    }
    None
}

pub(crate) fn parse_windows_handled_methods(src: &str, out: &mut BTreeSet<String>) {
    let toks = tokenize_code(src, false);
    let mut i = 0;
    while i + 3 < toks.len() {
        if matches!(tok_ident(&toks, i), Some("method" | "method_name")) {
            let mut j = i + 1;
            if tok_is_punct(&toks, j, '(') && tok_is_punct(&toks, j + 1, ')') {
                j += 2;
            }
            if tok_is_punct(&toks, j, '=')
                && tok_is_punct(&toks, j + 1, '=')
                && let Some(name) = tok_str(&toks, j + 2)
            {
                out.insert(name.to_owned());
                i = j + 3;
                continue;
            }
        }
        i += 1;
    }
}

pub(crate) fn parse_linux_handled_methods(src: &str, out: &mut BTreeSet<String>) {
    let toks = tokenize_code(src, false);
    let mut i = 0;
    while i + 5 < toks.len() {
        if matches!(tok_ident(&toks, i), Some("g_strcmp0" | "strcmp"))
            && tok_is_punct(&toks, i + 1, '(')
            && tok_ident(&toks, i + 2) == Some("method")
            && tok_is_punct(&toks, i + 3, ',')
            && let Some(name) = tok_str(&toks, i + 4)
        {
            out.insert(name.to_owned());
            i += 5;
            continue;
        }
        i += 1;
    }
}

pub(crate) fn parse_android_handled_methods(
    kotlin_sources: &[(String, String)],
    monitored: &[&str],
    out: &mut BTreeMap<String, BTreeSet<String>>,
) {
    let mut consts = BTreeMap::new();
    let tokenized: Vec<Vec<Tok>> = kotlin_sources
        .iter()
        .map(|(_, src)| {
            let toks = tokenize_code(src, false);
            parse_const_string_decls(&toks, &mut consts);
            toks
        })
        .collect();

    for toks in &tokenized {
        let mut active_channel: Option<String> = None;
        let mut i = 0;
        while i < toks.len() {
            if tok_ident(toks, i) == Some("MethodChannel")
                && let Some(args) = split_top_level_args(toks, i + 1)
                && let Some(&(ch_start, _)) = args.get(1)
                && let Some(ch) = extract_str_or_const(toks, ch_start, &consts)
                && monitored.contains(&ch.as_str())
            {
                active_channel = Some(ch);
            }

            if tok_ident(toks, i) == Some("when")
                && is_when_call_method(toks, i)
                && let Some(ch) = active_channel.as_ref()
            {
                let mut open = i + 1;
                while open < toks.len() && !tok_is_punct(toks, open, '{') {
                    open += 1;
                }
                if open < toks.len() {
                    let entry = out.entry(ch.clone()).or_default();
                    i = extract_when_arms(toks, open, &consts, entry);
                    continue;
                }
            }
            i += 1;
        }
    }
}

fn is_when_call_method(toks: &[Tok], when_idx: usize) -> bool {
    tok_is_punct(toks, when_idx + 1, '(')
        && tok_ident(toks, when_idx + 2) == Some("call")
        && tok_is_punct(toks, when_idx + 3, '.')
        && tok_ident(toks, when_idx + 4) == Some("method")
        && tok_is_punct(toks, when_idx + 5, ')')
}

fn extract_when_arms(
    toks: &[Tok],
    open_brace: usize,
    consts: &BTreeMap<String, String>,
    out: &mut BTreeSet<String>,
) -> usize {
    let mut depth = 0usize;
    let mut i = open_brace;
    while let Some(tok) = toks.get(i) {
        match tok.kind {
            TokKind::Punct('{') => depth += 1,
            TokKind::Punct('}') => {
                depth = depth.saturating_sub(1);
                if depth == 0 {
                    return i + 1;
                }
            }
            TokKind::Punct('-') if depth == 1 && tok_is_punct(toks, i + 1, '>') => {
                record_when_arm(toks, i, consts, out);
                i += 2;
                continue;
            }
            _ => {}
        }
        i += 1;
    }
    i
}

fn record_when_arm(
    toks: &[Tok],
    arrow_idx: usize,
    consts: &BTreeMap<String, String>,
    out: &mut BTreeSet<String>,
) {
    let Some(prev) = arrow_idx.checked_sub(1) else {
        return;
    };
    if let Some(name) = tok_str(toks, prev) {
        out.insert(name.to_owned());
        return;
    }
    if arrow_idx >= 3
        && tok_is_punct(toks, arrow_idx - 2, '.')
        && let (Some(a), Some(b)) = (tok_ident(toks, arrow_idx - 3), tok_ident(toks, prev))
        && let Some(resolved) =
            resolve_const(&format!("{a}.{b}"), consts).or_else(|| resolve_const(b, consts))
    {
        out.insert(resolved);
        return;
    }
    if let Some(id) = tok_ident(toks, prev)
        && id != "else"
        && let Some(resolved) = resolve_const(id, consts)
    {
        out.insert(resolved);
    }
}
