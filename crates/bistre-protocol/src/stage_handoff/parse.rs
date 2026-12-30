//! Section parsing, entry normalization, and zero-DOM metadata extraction for stage-handoff ledgers.

use crate::ThinDeserialize;
use std::borrow::Cow;

use super::{
    MAX_LEDGER_ENTRIES, MAX_LEDGER_ENTRY_CHARS, STAGE_HANDOFF_META_KEY, StageHandoffLedgers,
    has_stage_handoff_heading,
};
use crate::{NodeRecord, NodeRole};

const SOLVED_HEADINGS: &[&str] = &[
    "solved & locked",
    "solved and locked",
    "solved & locked baseline",
    "solved and locked baseline",
    "locked decisions",
    "verified & locked",
];
const DISMISSED_HEADINGS: &[&str] = &[
    "dismissed / working-as-intended",
    "dismissed / working as intended",
    "dismissed/working-as-intended",
    "dismissed & working-as-intended",
    "dismissed",
    "working-as-intended",
    "working as intended",
    "ruled out",
];
const PLACEHOLDERS: &[&str] = &[
    "", "none", "n/a", "na", "(none)", "none yet", "nothing", "-",
];

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum LedgerSection {
    SolvedLocked,
    Dismissed,
}

pub(super) fn classify_heading(line: &str) -> Option<LedgerSection> {
    let stripped = line
        .trim_start_matches('#')
        .trim()
        .trim_matches('*')
        .trim_end_matches(':')
        .trim();
    let norm = normalize_ws_lower(stripped);
    if SOLVED_HEADINGS.contains(&norm.as_str()) {
        Some(LedgerSection::SolvedLocked)
    } else if DISMISSED_HEADINGS.contains(&norm.as_str()) {
        Some(LedgerSection::Dismissed)
    } else {
        None
    }
}

fn is_section_boundary(t: &str) -> bool {
    [
        "#",
        "[provenance:",
        "[meter:",
        "[Active Stage Handoff]",
        "---",
    ]
    .iter()
    .any(|p| t.starts_with(p))
}

fn strip_bullet_prefix(t: &str) -> Option<&str> {
    for p in ["- ", "* ", "• "] {
        if let Some(rest) = t.strip_prefix(p) {
            return Some(rest.trim());
        }
    }
    let digits = t.bytes().take_while(u8::is_ascii_digit).count();
    (1..=2)
        .contains(&digits)
        .then(|| t.get(digits..))
        .flatten()
        .and_then(|s| s.strip_prefix(". ").or_else(|| s.strip_prefix(") ")))
        .map(str::trim)
}

fn normalize_ws_lower(input: &str) -> String {
    input
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

fn dedup_key(entry: &str) -> String {
    normalize_ws_lower(entry)
        .trim_end_matches(['.', ';', ':'])
        .trim()
        .to_owned()
}

pub(super) fn push_normalized(dest: &mut Vec<String>, raw: &str) {
    let trimmed = strip_bullet_prefix(raw.trim()).unwrap_or_else(|| raw.trim());
    let collapsed = trimmed
        .chars()
        .filter(|c| !c.is_control() || c.is_whitespace())
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    if PLACEHOLDERS.contains(&dedup_key(&collapsed).as_str()) {
        return;
    }
    let entry = collapsed
        .chars()
        .take(MAX_LEDGER_ENTRY_CHARS)
        .collect::<String>();
    let entry = entry.trim_end().to_owned();
    let key = dedup_key(&entry);
    if let Some(pos) = dest.iter().position(|e| dedup_key(e) == key) {
        dest.remove(pos);
    }
    dest.push(entry);
    if dest.len() > MAX_LEDGER_ENTRIES {
        dest.drain(..(dest.len() - MAX_LEDGER_ENTRIES));
    }
}

pub(super) fn clip_lines_to_budget(text: &str, max_chars: usize) -> String {
    if text.chars().count() <= max_chars {
        return text.to_owned();
    }
    let (mut out, mut used) = (String::with_capacity(max_chars), 0_usize);
    for line in text.lines() {
        let add = line.chars().count() + usize::from(!out.is_empty());
        if used.saturating_add(add) > max_chars {
            break;
        }
        if !out.is_empty() {
            out.push('\n');
        }
        out.push_str(line);
        used = used.saturating_add(add);
    }
    out.trim_end().to_owned()
}

/// Single-pass parser that returns `(body_without_ledger_sections, parsed_ledgers)`.
pub(super) fn split_ledger_sections(text: &str) -> (String, StageHandoffLedgers) {
    let (mut kept, mut out) = (Vec::new(), StageHandoffLedgers::default());
    let (mut active, mut saw_blank) = (None, false);
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            if active.is_some() {
                saw_blank = true;
            } else {
                kept.push(line);
            }
            continue;
        }
        if let Some(sec) = classify_heading(trimmed) {
            (active, saw_blank) = (Some(sec), false);
            continue;
        }
        let bullet = strip_bullet_prefix(trimmed);
        if active.is_some() && (is_section_boundary(trimmed) || (saw_blank && bullet.is_none())) {
            active = None;
            if !kept.is_empty() {
                kept.push("");
            }
        }
        saw_blank = false;
        match active {
            Some(LedgerSection::SolvedLocked) => {
                push_normalized(&mut out.solved_locked, bullet.unwrap_or(trimmed));
            }
            Some(LedgerSection::Dismissed) => {
                push_normalized(&mut out.dismissed, bullet.unwrap_or(trimmed));
            }
            None => kept.push(line),
        }
    }
    (kept.join("\n").trim().to_owned(), out)
}

#[derive(ThinDeserialize)]
struct BorrowedStageHandoffLedgers<'a> {
    #[thin_serde(default, borrow)]
    solved_locked: Vec<Cow<'a, str>>,
    #[thin_serde(default, borrow)]
    dismissed: Vec<Cow<'a, str>>,
}

#[derive(ThinDeserialize)]
struct SummaryStageHandoffMeta<'a> {
    #[thin_serde(default, borrow)]
    stage_handoff: Option<BorrowedStageHandoffLedgers<'a>>,
}

#[derive(ThinDeserialize)]
struct ToolResultDelegateMeta<'a> {
    #[thin_serde(default, borrow)]
    tool_result: Option<ToolResultDelegateName<'a>>,
}

#[derive(ThinDeserialize)]
struct ToolResultDelegateName<'a> {
    #[thin_serde(default, borrow)]
    name: Option<Cow<'a, str>>,
}

/// Extracts stage-handoff ledgers from a summary/fold `System` node, preferring explicit headings
/// in `node.content` (so user edits win) and falling back to `provider_meta_json["stage_handoff"]`.
#[must_use]
pub fn extract_from_summary_node(node: &NodeRecord) -> StageHandoffLedgers {
    if has_stage_handoff_heading(&node.content) {
        return StageHandoffLedgers::parse_from_text(&node.content);
    }
    let Some(raw) = node.provider_meta_json.as_deref() else {
        return StageHandoffLedgers::default();
    };
    if !raw.contains(STAGE_HANDOFF_META_KEY) && !raw.contains("\\u") {
        return StageHandoffLedgers::default();
    }
    let meta = match serde_json::from_str::<SummaryStageHandoffMeta<'_>>(raw) {
        Ok(meta) => meta,
        Err(err) => {
            tracing::debug!(error = %err, "stage_handoff summary metadata parse skipped");
            return StageHandoffLedgers::default();
        }
    };
    let Some(parsed) = meta.stage_handoff else {
        return StageHandoffLedgers::default();
    };
    let mut normalized = StageHandoffLedgers::default();
    for item in &parsed.solved_locked {
        push_normalized(&mut normalized.solved_locked, item);
    }
    for item in &parsed.dismissed {
        push_normalized(&mut normalized.dismissed, item);
    }
    normalized
}

pub(super) fn is_trusted_delegate_tool(node: &NodeRecord) -> bool {
    if node.role != NodeRole::Tool {
        return false;
    }
    let Some(raw) = node.provider_meta_json.as_deref() else {
        return false;
    };
    if !raw.contains("agent_delegate") && !raw.contains("\\u") {
        return false;
    }
    let meta = match serde_json::from_str::<ToolResultDelegateMeta<'_>>(raw) {
        Ok(meta) => meta,
        Err(err) => {
            tracing::debug!(error = %err, "stage_handoff delegate metadata parse skipped");
            return false;
        }
    };
    meta.tool_result.and_then(|tr| tr.name).as_deref() == Some("agent_delegate")
}
