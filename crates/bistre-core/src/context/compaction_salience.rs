//! Unified native UTF-8 salience, template-frequency noise collapsing, structural fact-atom
//! extraction, and Minoux lazy-greedy submodular compaction engine (`D4-3`).
//!
//! Operates in a single linear UTF-8 pass without duplicated ASCII/UTF-8 code paths or
//! benchmark-vocabulary literal filters:
//! - 14-bit lexical/structural bitmask salience (`0x3FFF`)
//! - `O(N)` cross-turn template-frequency collapsing for repetitive error-free log/status lines
//! - Structural fact-atom extraction capped at `<= 10` units/turn and `<= 220` candidates
//! - Minoux lazy-greedy submodular packing into one chronological summary

mod submodular;

use std::collections::HashSet;

pub(crate) use submodular::synthesize_local_summary_evolved;

const BIT_ERROR: u16 = 1 << 0;
const BIT_WARN: u16 = 1 << 1;
const BIT_ASSERT: u16 = 1 << 2;
const BIT_DECISION: u16 = 1 << 3;
const BIT_CONSTRAINT: u16 = 1 << 4;
const BIT_PATH: u16 = 1 << 5;
const BIT_DIFF: u16 = 1 << 6;
const BIT_SYMBOL: u16 = 1 << 7;
const BIT_MEASURE: u16 = 1 << 8;
const BIT_CONFIG: u16 = 1 << 9;
const BIT_DIRECTIVE: u16 = 1 << 10;
const BIT_REF: u16 = 1 << 11;
const BIT_OUTCOME: u16 = 1 << 12;
const BIT_STRUCTURED: u16 = 1 << 13;

/// Bits that exempt a repetitive line from template-frequency collapsing.
const SIGNAL_PROTECTED_MASK: u16 =
    BIT_ERROR | BIT_WARN | BIT_ASSERT | BIT_DECISION | BIT_CONSTRAINT;

const MAX_TEMPLATE_KEY_CHARS: usize = 128;

const PATH_EXTS: [&str; 14] = [
    ".rs", ".dart", ".py", ".ts", ".js", ".go", ".sql", ".toml", ".json", ".yaml", ".yml", ".md",
    ".c", ".h",
];

/// Computes the 14-bit lexical/structural salience bitmask in one native UTF-8 scan.
#[must_use]
pub(crate) fn score_lexical_mask(line: &str) -> u16 {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return 0;
    }
    let mut mask: u16 = 0;
    if trimmed.starts_with("# ") || trimmed.starts_with("- ") || trimmed.contains(": ") {
        mask |= BIT_STRUCTURED;
    }
    if trimmed.contains('?') {
        mask |= BIT_DIRECTIVE;
    }
    if trimmed.contains("-->")
        || trimmed.starts_with("diff ")
        || trimmed.starts_with("@@")
        || trimmed.starts_with("+++ ")
        || trimmed.starts_with("--- ")
    {
        mask |= BIT_DIFF;
    }
    if trimmed.contains("::") || trimmed.contains("->") {
        mask |= BIT_SYMBOL;
    }
    if trimmed.contains("==")
        || trimmed.contains("!=")
        || trimmed.contains("<=")
        || trimmed.contains(">=")
        || trimmed.contains('=')
    {
        mask |= BIT_CONFIG;
    }
    if !trimmed.is_ascii() {
        mask |= BIT_STRUCTURED;
    }
    for raw in trimmed.split(|c: char| {
        c.is_whitespace()
            || matches!(
                c,
                '(' | ')' | '[' | ']' | '{' | '}' | ',' | ';' | '"' | '\'' | '`'
            )
    }) {
        if raw.is_empty() {
            continue;
        }
        mask |= classify_utf8_token(raw);
    }
    mask
}

fn classify_utf8_token(raw: &str) -> u16 {
    let lower = raw.to_lowercase();
    let word = lower.trim_matches(|c: char| {
        !c.is_alphanumeric() && !matches!(c, '_' | '-' | ':' | '.' | '/' | '\\' | '%')
    });
    if word.is_empty() {
        return 0;
    }
    classify_signal_word(word) | classify_structure_word(word)
}

fn classify_signal_word(word: &str) -> u16 {
    let mut m: u16 = 0;
    if matches!(
        word,
        "error"
            | "err"
            | "fail"
            | "failed"
            | "failure"
            | "panic"
            | "panicked"
            | "exception"
            | "traceback"
            | "fatal"
            | "abort"
            | "denied"
            | "timeout"
            | "bug"
            | "crash"
    ) || word.starts_with("error[")
        || word.starts_with("error:")
    {
        m |= BIT_ERROR;
    }
    if matches!(
        word,
        "warn"
            | "warning"
            | "deprecated"
            | "retry"
            | "retrying"
            | "fallback"
            | "mismatch"
            | "mismatched"
            | "conflict"
    ) {
        m |= BIT_WARN;
    }
    if matches!(
        word,
        "assert"
            | "assertion"
            | "expected"
            | "actual"
            | "test"
            | "tests"
            | "passed"
            | "verified"
            | "invariant"
            | "check"
    ) {
        m |= BIT_ASSERT;
    }
    if matches!(
        word,
        "fix"
            | "fixed"
            | "resolved"
            | "root"
            | "cause"
            | "decision"
            | "decided"
            | "chosen"
            | "switched"
            | "migrated"
    ) {
        m |= BIT_DECISION;
    }
    if matches!(
        word,
        "must"
            | "never"
            | "always"
            | "only"
            | "forbid"
            | "require"
            | "required"
            | "limit"
            | "cap"
            | "budget"
            | "deadline"
            | "constraint"
            | "critical"
    ) {
        m |= BIT_CONSTRAINT;
    }
    m
}

fn classify_structure_word(word: &str) -> u16 {
    let mut m: u16 = 0;
    if matches!(
        word,
        "fn" | "pub"
            | "struct"
            | "enum"
            | "trait"
            | "impl"
            | "class"
            | "def"
            | "const"
            | "type"
            | "interface"
            | "mod"
            | "static"
    ) {
        m |= BIT_SYMBOL;
    }
    if matches!(
        word,
        "modified" | "created" | "deleted" | "renamed" | "diff"
    ) {
        m |= BIT_DIFF;
    }
    if matches!(
        word,
        "config" | "pragma" | "schema" | "version" | "env" | "flag"
    ) {
        m |= BIT_CONFIG;
    }
    if matches!(
        word,
        "goal"
            | "objective"
            | "implement"
            | "build"
            | "add"
            | "remove"
            | "update"
            | "refactor"
            | "keep"
            | "preserve"
    ) {
        m |= BIT_DIRECTIVE;
    }
    if matches!(
        word,
        "summary"
            | "result"
            | "outcome"
            | "total"
            | "completed"
            | "blocked"
            | "remaining"
            | "next"
            | "open"
    ) {
        m |= BIT_OUTCOME;
    }
    if word.starts_with("blob:")
        || word.starts_with("http://")
        || word.starts_with("https://")
        || matches!(
            word,
            "node" | "thread" | "run_id" | "call_id" | "sha" | "blake3"
        )
    {
        m |= BIT_REF;
    }
    if looks_like_path(word) {
        m |= BIT_PATH;
    }
    if looks_like_measurement(word) {
        m |= BIT_MEASURE;
    }
    m
}

fn looks_like_path(tok: &str) -> bool {
    let base = tok.split(':').next().unwrap_or(tok);
    let has_ext = PATH_EXTS.iter().any(|ext| base.ends_with(ext));
    has_ext
        || ((tok.contains('/') || tok.contains('\\')) && tok.len() >= 4 && !tok.starts_with("http"))
}

fn looks_like_measurement(tok: &str) -> bool {
    let has_digit = tok.chars().any(|c| c.is_ascii_digit());
    if !has_digit {
        return false;
    }
    tok.ends_with('%')
        || tok.ends_with("ms")
        || tok.ends_with("kb")
        || tok.ends_with("mb")
        || tok.ends_with("gb")
        || tok.ends_with("mib")
        || tok.ends_with("gib")
        || tok.ends_with("px")
        || tok.ends_with("bps")
        || (tok.starts_with('v') && tok.chars().nth(1).is_some_and(|c| c.is_ascii_digit()))
}

const fn bit_w(mask: u16, bit: u16, weight: u16) -> u16 {
    if (mask & bit) != 0 { weight } else { 0 }
}

/// Converts a 14-bit salience bitmask into a weighted salience score.
#[must_use]
pub(crate) const fn score_mask_weight(mask: u16) -> u16 {
    bit_w(mask, BIT_ERROR, 24)
        + bit_w(mask, BIT_CONSTRAINT, 18)
        + bit_w(mask, BIT_ASSERT, 16)
        + bit_w(mask, BIT_DECISION, 14)
        + bit_w(mask, BIT_PATH, 14)
        + bit_w(mask, BIT_WARN, 12)
        + bit_w(mask, BIT_DIFF, 12)
        + bit_w(mask, BIT_SYMBOL, 10)
        + bit_w(mask, BIT_MEASURE, 10)
        + bit_w(mask, BIT_DIRECTIVE, 8)
        + bit_w(mask, BIT_OUTCOME, 8)
        + bit_w(mask, BIT_CONFIG, 6)
        + bit_w(mask, BIT_REF, 6)
        + bit_w(mask, BIT_STRUCTURED, 4)
}

/// Scores one line for structural/lexical salience using the 14-bit UTF-8 bitmask.
#[must_use]
pub(crate) fn score_salience_line(line: &str) -> u16 {
    score_mask_weight(score_lexical_mask(line))
}

/// Scores a multi-line snippet or recalled text block for signal-density ranking.
#[must_use]
pub(crate) fn score_salience_text(text: &str) -> u16 {
    let mut union_mask: u16 = 0;
    let mut peak: u16 = 0;
    for line in text.lines().take(32) {
        let mask = score_lexical_mask(line);
        union_mask |= mask;
        peak = peak.max(score_mask_weight(mask));
    }
    peak.max(score_mask_weight(union_mask))
}

/// Normalizes numbers, UUIDs, hex hashes, and timestamps into structural placeholders in one
/// linear UTF-8 pass so repetitive error-free log/status templates collapse in `O(N)`.
#[must_use]
pub(crate) fn normalize_template_line(line: &str) -> String {
    let mut out = String::with_capacity(line.len().min(MAX_TEMPLATE_KEY_CHARS));
    let mut count = 0_usize;
    for tok in line.split_whitespace() {
        if count >= MAX_TEMPLATE_KEY_CHARS {
            break;
        }
        if !out.is_empty() {
            out.push(' ');
            count += 1;
        }
        let replacement = normalize_template_token(tok);
        let piece = replacement.as_deref().unwrap_or(tok);
        for ch in piece.chars() {
            if count >= MAX_TEMPLATE_KEY_CHARS {
                break;
            }
            out.push(ch);
            count += 1;
        }
    }
    out
}

fn normalize_template_token(tok: &str) -> Option<String> {
    let trimmed = tok.trim_matches(|c: char| matches!(c, ',' | ';' | ':' | '(' | ')' | '[' | ']'));
    if trimmed.is_empty() {
        return None;
    }
    if is_timestamp_like(trimmed) {
        return Some("<TS>".to_owned());
    }
    if is_uuid_or_hex_id(trimmed) {
        return Some("<ID>".to_owned());
    }
    if is_number_like(trimmed) {
        return Some("<N>".to_owned());
    }
    if trimmed.chars().any(|c| c.is_ascii_digit()) {
        let mut norm = String::with_capacity(trimmed.len());
        let mut in_digits = false;
        for ch in trimmed.chars() {
            if ch.is_ascii_digit() {
                if !in_digits {
                    norm.push('#');
                    in_digits = true;
                }
            } else {
                in_digits = false;
                norm.push(ch);
            }
        }
        return Some(norm);
    }
    None
}

fn is_timestamp_like(s: &str) -> bool {
    let b = s.as_bytes();
    (b.len() >= 8
        && b.get(2) == Some(&b':')
        && b.get(5) == Some(&b':')
        && b.first().is_some_and(u8::is_ascii_digit))
        || (b.len() >= 10
            && b.get(4) == Some(&b'-')
            && b.get(7) == Some(&b'-')
            && b.first().is_some_and(u8::is_ascii_digit))
}

fn is_uuid_or_hex_id(s: &str) -> bool {
    let hex_body = s.strip_prefix("0x").unwrap_or(s);
    if hex_body.len() < 8 {
        return false;
    }
    let mut has_digit = false;
    let mut hex_chars = 0_usize;
    for b in hex_body.bytes() {
        if b.is_ascii_digit() {
            has_digit = true;
            hex_chars += 1;
        } else if b.is_ascii_hexdigit() {
            hex_chars += 1;
        } else if b != b'-' {
            return false;
        }
    }
    has_digit && hex_chars >= 8
}

fn is_number_like(s: &str) -> bool {
    let body = s.strip_prefix(['+', '-']).unwrap_or(s);
    let mut digits = 0_usize;
    for b in body.bytes() {
        if b.is_ascii_digit() {
            digits += 1;
        } else if b != b'.' && b != b'_' && b != b',' {
            return false;
        }
    }
    digits > 0
}

fn collapse_ws_clip(s: &str, max_chars: usize) -> String {
    let mut out = String::with_capacity(max_chars.min(s.len()));
    let mut chars_written = 0_usize;
    for tok in s.split_whitespace() {
        if chars_written >= max_chars {
            break;
        }
        if chars_written > 0 {
            out.push(' ');
            chars_written += 1;
        }
        for ch in tok.chars() {
            if chars_written >= max_chars {
                break;
            }
            out.push(ch);
            chars_written += 1;
        }
    }
    out
}

fn format_compacted_marker(
    node_id: &str,
    orig_chars: usize,
    history_open_available: bool,
) -> String {
    if history_open_available {
        format!(
            "[tool output compacted ({orig_chars} chars original; history_open(\"{node_id}\") restores)]"
        )
    } else {
        format!("[tool output compacted ({orig_chars} chars original; node {node_id})]")
    }
}

fn select_salient_lines(
    lines: &[&str],
    mut scored: Vec<(u16, usize)>,
    effective_cap: usize,
    marker_len: usize,
) -> String {
    scored.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
    let max_score = scored.first().map_or(0, |(s, _)| *s);
    let min_keep = if max_score >= 38 {
        max_score.saturating_sub(12).max(24)
    } else {
        18
    };
    let line_clip = if effective_cap <= 256 { 88 } else { 180 };
    let effective_budget = effective_cap.saturating_sub(marker_len.saturating_add(2));
    let mut chosen: Vec<(usize, String)> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    let mut used = 0_usize;
    for (s, idx) in scored {
        if s < min_keep {
            break;
        }
        let Some(&line) = lines.get(idx) else {
            continue;
        };
        let clipped = collapse_ws_clip(line, line_clip);
        if clipped.is_empty() || !seen.insert(clipped.clone()) {
            continue;
        }
        let add_len = clipped.chars().count().saturating_add(1);
        if used.saturating_add(add_len) <= effective_budget || chosen.is_empty() {
            used = used.saturating_add(add_len);
            chosen.push((idx, clipped));
        }
    }
    chosen.sort_by_key(|(idx, _)| *idx);
    chosen
        .into_iter()
        .map(|(_, t)| t)
        .collect::<Vec<_>>()
        .join("\n")
}

/// Salience-scored tool output compaction preserving `node_id`, original line order, and UTF-8
/// boundaries. Only emits a `history_open` hint when `history_open_available` is `true` (`D4-2`).
#[must_use]
pub(crate) fn compact_tool_salience_with_hint(
    content: &str,
    node_id: &str,
    char_budget: usize,
    history_open_available: bool,
) -> String {
    let effective_cap = char_budget.max(128);
    let orig_chars = content.chars().count();
    if orig_chars <= effective_cap {
        return content.to_owned();
    }
    let lines: Vec<&str> = content.lines().collect();
    let marker = format_compacted_marker(node_id, orig_chars, history_open_available);
    let scored: Vec<(u16, usize)> = lines
        .iter()
        .enumerate()
        .filter_map(|(i, ln)| {
            let s = score_salience_line(ln);
            (s >= 18).then_some((s, i))
        })
        .collect();
    if scored.is_empty() {
        let half = (effective_cap / 2)
            .saturating_sub(marker.len() / 2 + 4)
            .max(48);
        let head: String = content.chars().take(half).collect();
        let tail: String = content
            .chars()
            .skip(orig_chars.saturating_sub(half))
            .collect();
        let out = format!("{head}\n{marker}\n{tail}");
        return if out.len() < content.len() {
            out
        } else {
            content.to_owned()
        };
    }
    let mut out = select_salient_lines(&lines, scored, effective_cap, marker.len());
    if !out.contains(node_id) {
        if !out.is_empty() {
            out.push('\n');
        }
        out.push_str(&marker);
    }
    if out.len() < content.len() {
        out
    } else {
        content.to_owned()
    }
}
