//! Deterministic salience-aware tool output compaction and token estimation (AE-1).
//!
//! Production-adapted from the evolved KV-cache-preserving compaction policy:
//! - Preserves real diagnostics, errors, diffs, symbol signatures, and `file:line` coordinates.
//! - Keeps original line order within the character budget and always retains a `history_open` pointer.
//! - Uses conservative ~3.5 chars/token estimation for code/log headroom.

use std::collections::HashSet;
use std::sync::LazyLock;

use bistre_protocol::{NodeRecord, NodeRole};
use regex::Regex;

/// Production tool-output compaction character cap (wide enough for real source/error context).
#[cfg(test)]
const PROD_TOOL_COMPACT_CHAR_CAP: usize = 1_200;

const CRIT_KEYWORDS: [&str; 11] = [
    "error", "fail", "panic", "assert", "bug", "fix", "must", "critical", "summary", "expected",
    "actual",
];
const STRUCT_TOKENS: [&str; 8] = ["-->", "==", "!=", "::", "->", "# ", "diff ", "@@"];

static CRITICAL_PATTERNS: LazyLock<Option<Regex>> = LazyLock::new(|| {
    crate::compile_static_regex!(
        r"(error\[|error:|FAILED|panicked|assertion|Exception|Traceback|BUG|FIX|TODO|FIXME|NOTE|WARN|test .* \.\.\. FAILED|SUMMARY|expected|actual|pub fn |pub struct |pub enum |pub const |pub type |pub trait |\b[\w./-]+\.(?:rs|py|ts|js|go|c|h|toml|json|yaml|md):\d+)",
        "compaction_salience"
    )
});

static SALIENCE_PATTERNS: LazyLock<Option<Regex>> = LazyLock::new(|| {
    crate::compile_static_regex!(
        r"(-->|diff --git|@@ |fn |def |class |struct |enum |const |static |trait |impl |type |mod )",
        "compaction_salience"
    )
});

/// Scores one tool-output line for salience (20 / 8 / +18 / +4).
#[must_use]
pub(crate) fn score_salience_line(line: &str) -> u16 {
    let stripped = line.trim();
    if stripped.is_empty() {
        return 0;
    }
    let mut score: u16 = 0;
    if CRITICAL_PATTERNS
        .as_ref()
        .is_some_and(|re| re.is_match(stripped))
    {
        score = score.saturating_add(20);
    } else if SALIENCE_PATTERNS
        .as_ref()
        .is_some_and(|re| re.is_match(stripped))
    {
        score = score.saturating_add(8);
    }
    let lower = stripped.to_ascii_lowercase();
    if CRIT_KEYWORDS.iter().any(|k| lower.contains(k)) {
        score = score.saturating_add(18);
    }
    if STRUCT_TOKENS.iter().any(|k| stripped.contains(k)) {
        score = score.saturating_add(4);
    }
    score
}

fn collapse_ws_clip(s: &str, max_chars: usize) -> String {
    let mut out = String::with_capacity(max_chars.min(s.len()));
    let mut first = true;
    for tok in s.split_whitespace() {
        if !first {
            if out.len() >= max_chars {
                break;
            }
            out.push(' ');
        }
        first = false;
        let rem = max_chars.saturating_sub(out.len());
        if rem == 0 {
            break;
        }
        if tok.len() <= rem {
            out.push_str(tok);
        } else {
            let cut = tok.floor_char_boundary(rem);
            out.push_str(tok.get(..cut).unwrap_or_default());
            break;
        }
    }
    out
}

/// Salience-scored tool output compaction preserving `node_id` reversibility and original line order.
#[must_use]
pub(crate) fn compact_tool_salience(content: &str, node_id: &str, char_budget: usize) -> String {
    let effective_cap = char_budget.max(128);
    if content.len() <= effective_cap {
        return content.to_owned();
    }
    let lines: Vec<&str> = content.lines().collect();
    let mut scored: Vec<(u16, usize)> = lines
        .iter()
        .enumerate()
        .filter_map(|(i, ln)| {
            let s = score_salience_line(ln);
            (s >= 18).then_some((s, i))
        })
        .collect();

    if scored.is_empty() {
        let half = (effective_cap / 2).saturating_sub(32).max(64);
        let head_cut = content.floor_char_boundary(half.min(content.len()));
        let tail_start = content.ceil_char_boundary(content.len().saturating_sub(half));
        let out = format!(
            "{}\n[tool output compacted ({} chars original; history_open(\"{node_id}\") restores)]\n{}",
            content.get(..head_cut).unwrap_or_default(),
            content.chars().count(),
            content.get(tail_start..).unwrap_or_default()
        );
        return if out.len() < content.len() {
            out
        } else {
            content.to_owned()
        };
    }

    scored.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
    let max_score = scored.first().map_or(0, |(s, _)| *s);
    let min_keep = if max_score >= 38 {
        max_score.saturating_sub(12).max(26)
    } else {
        18
    };
    let line_clip = if effective_cap <= 256 { 88 } else { 180 };

    let mut chosen: Vec<(usize, String)> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    let mut used: usize = 0;
    let marker = format!(
        "[tool output compacted ({} chars original; history_open(\"{node_id}\") restores)]",
        content.chars().count()
    );
    let effective_budget = effective_cap.saturating_sub(marker.len().saturating_add(2));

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
        let add_len = clipped.len().saturating_add(1);
        if used.saturating_add(add_len) <= effective_budget || chosen.is_empty() {
            used = used.saturating_add(add_len);
            chosen.push((idx, clipped));
        }
    }

    chosen.sort_by_key(|(idx, _)| *idx);
    let mut out = String::with_capacity(used.saturating_add(marker.len()).saturating_add(4));
    for (i, (_, text)) in chosen.iter().enumerate() {
        if i > 0 {
            out.push('\n');
        }
        out.push_str(text);
    }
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

/// Deterministic Tier-2 local summary (`max_chars` bounded) preserving User directives
/// and top salient lines with source node IDs.
#[must_use]
pub(crate) fn synthesize_local_summary_evolved(nodes: &[&NodeRecord], max_chars: usize) -> String {
    let mut lines: Vec<String> = vec![format!(
        "Context summary ({} earlier messages condensed; original history preserved locally):",
        nodes.len()
    )];
    let mut salient: Vec<String> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();

    for n in nodes {
        if n.role == NodeRole::User {
            lines.push(format!(
                "- User ({}): {}",
                n.id,
                collapse_ws_clip(&n.content, 240)
            ));
        } else {
            for raw_ln in n.content.lines() {
                if score_salience_line(raw_ln) >= 10 {
                    let cleaned = collapse_ws_clip(raw_ln, 140);
                    if !cleaned.is_empty() && seen.insert(cleaned.clone()) {
                        salient.push(format!("* [{}] {cleaned}", n.id));
                    }
                }
            }
        }
    }
    if salient.len() > 18 {
        lines.extend(salient.iter().take(8).cloned());
        let tail_start = salient.len().saturating_sub(10);
        lines.extend(salient.into_iter().skip(tail_start));
    } else {
        lines.extend(salient);
    }
    let joined = lines.join("\n");
    if joined.len() <= max_chars {
        joined
    } else {
        let cut = joined.floor_char_boundary(max_chars);
        joined.get(..cut).unwrap_or_default().to_owned()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn salience_compaction_retains_errors_and_pointer_within_budget() {
        let mut big = String::new();
        for i in 0..80 {
            big.push_str("info line ");
            big.push_str(&i.to_string());
            big.push_str(": compiling routine object file...\n");
        }
        big.push_str("error[E0308]: mismatched types at crates/bistre-core/src/tools.rs:42\n");
        for i in 80..160 {
            big.push_str("info line ");
            big.push_str(&i.to_string());
            big.push_str(": still linking artifacts...\n");
        }
        let compacted = compact_tool_salience(&big, "node-42", PROD_TOOL_COMPACT_CHAR_CAP);
        assert!(compacted.len() < big.len());
        assert!(compacted.contains("error[E0308]"));
        assert!(compacted.contains("history_open(\"node-42\")"));
        assert!(compacted.len() <= PROD_TOOL_COMPACT_CHAR_CAP);
    }
}
