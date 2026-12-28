//! Compact, bounded stage-handoff ledgers (`Solved & Locked` and `Dismissed / Working-as-Intended`)
//! carried across compaction boundaries and subagent delegations (Spec 04).

use std::borrow::Cow;

use serde::Serialize;
use serde_json::Value;

use crate::{BistreResult, NodeRecord, NodeRole};

pub const SOLVED_LOCKED_HEADING: &str = "## Solved & Locked";
pub const DISMISSED_HEADING: &str = "## Dismissed / Working-as-Intended";
pub const STAGE_HANDOFF_META_KEY: &str = "stage_handoff";
pub const MAX_SUBAGENT_SUMMARY_BYTES: usize = 4 * 1024;

pub const MAX_LEDGER_ENTRIES: usize = 12;
pub const MAX_LEDGER_ENTRY_CHARS: usize = 180;
pub const MAX_HANDOFF_RENDER_CHARS: usize = 2_400;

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

/// Explicit, compact stage-handoff ledgers carried across compaction and subagent boundaries.
#[derive(
    Debug, Clone, Default, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize,
)]
pub struct StageHandoffLedgers {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub solved_locked: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub dismissed: Vec<String>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum LedgerSection {
    SolvedLocked,
    Dismissed,
}

impl StageHandoffLedgers {
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.solved_locked.is_empty() && self.dismissed.is_empty()
    }

    /// Merges `newer` entries, deduplicating case-insensitively and capping to [`MAX_LEDGER_ENTRIES`].
    pub fn merge_from(&mut self, newer: &Self) {
        for item in &newer.solved_locked {
            push_normalized(&mut self.solved_locked, item);
        }
        for item in &newer.dismissed {
            push_normalized(&mut self.dismissed, item);
        }
    }

    /// Parses optional `solved_locked` and `dismissed` string arrays from tool arguments.
    #[must_use]
    pub fn from_tool_args(args: &Value) -> Self {
        let mut out = Self::default();
        for (key, dest) in [
            ("solved_locked", &mut out.solved_locked),
            ("dismissed", &mut out.dismissed),
        ] {
            if let Some(arr) = args.get(key).and_then(Value::as_array) {
                for item in arr.iter().filter_map(Value::as_str) {
                    push_normalized(dest, item);
                }
            }
        }
        out
    }

    /// Parses `## Solved & Locked` and `## Dismissed / Working-as-Intended` sections from text.
    #[must_use]
    pub fn parse_from_text(text: &str) -> Self {
        split_ledger_sections(text).1
    }

    /// Renders canonical compact Markdown ledger sections within [`MAX_HANDOFF_RENDER_CHARS`].
    #[must_use]
    pub fn render_markdown(&self) -> String {
        let mut out = String::new();
        for (heading, entries) in [
            (SOLVED_LOCKED_HEADING, &self.solved_locked),
            (DISMISSED_HEADING, &self.dismissed),
        ] {
            if entries.is_empty() {
                continue;
            }
            if !out.is_empty() {
                out.push_str("\n\n");
            }
            out.push_str(heading);
            for entry in entries {
                out.push_str("\n- ");
                out.push_str(entry);
            }
        }
        clip_lines_to_budget(&out, MAX_HANDOFF_RENDER_CHARS)
    }

    /// Renders a compact `[Active Stage Handoff]` block for subagent prompt injection.
    #[must_use]
    pub fn render_subagent_handoff(&self) -> Option<String> {
        let body = self.render_markdown();
        if body.is_empty() {
            return None;
        }
        let full = format!(
            "[Active Stage Handoff]\n\
             Preserve Solved & Locked items without re-verifying or breaking them. \
             Do not repeat Dismissed / Working-as-Intended approaches.\n\n{body}"
        );
        Some(clip_lines_to_budget(&full, MAX_HANDOFF_RENDER_CHARS))
    }
}

/// Returns `true` when `text` contains at least one recognized stage-handoff ledger heading.
#[must_use]
pub fn has_stage_handoff_heading(text: &str) -> bool {
    text.lines().any(|ln| classify_heading(ln.trim()).is_some())
}

fn classify_heading(line: &str) -> Option<LedgerSection> {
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

fn push_normalized(dest: &mut Vec<String>, raw: &str) {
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

fn clip_lines_to_budget(text: &str, max_chars: usize) -> String {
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
fn split_ledger_sections(text: &str) -> (String, StageHandoffLedgers) {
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

#[derive(bistre_protocol_macros::MapDeserialize)]
struct BorrowedStageHandoffLedgers<'a> {
    #[serde(default, borrow)]
    solved_locked: Vec<Cow<'a, str>>,
    #[serde(default, borrow)]
    dismissed: Vec<Cow<'a, str>>,
}

#[derive(bistre_protocol_macros::MapDeserialize)]
struct SummaryStageHandoffMeta<'a> {
    #[serde(default, borrow)]
    stage_handoff: Option<BorrowedStageHandoffLedgers<'a>>,
}

#[derive(bistre_protocol_macros::MapDeserialize)]
struct ToolResultDelegateMeta<'a> {
    #[serde(default, borrow)]
    tool_result: Option<ToolResultDelegateName<'a>>,
}

#[derive(bistre_protocol_macros::MapDeserialize)]
struct ToolResultDelegateName<'a> {
    #[serde(default, borrow)]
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
    let Ok(meta) = serde_json::from_str::<SummaryStageHandoffMeta<'_>>(raw) else {
        return StageHandoffLedgers::default();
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

/// Merges `carried` ledgers with any ledger entries parsed from `base_body`, leaving `base_body`
/// untouched when both are empty.
#[must_use]
pub fn apply_ledgers_to_summary_body(
    base_body: String,
    carried: &StageHandoffLedgers,
) -> (String, StageHandoffLedgers) {
    let (cleaned, parsed) = split_ledger_sections(&base_body);
    let mut merged = carried.clone();
    merged.merge_from(&parsed);
    if merged.is_empty() {
        return (base_body, merged);
    }
    let rendered = merged.render_markdown();
    let body = if cleaned.is_empty() {
        rendered
    } else {
        format!("{cleaned}\n\n{rendered}")
    };
    (body, merged)
}

fn is_trusted_delegate_tool(node: &NodeRecord) -> bool {
    if node.role != NodeRole::Tool {
        return false;
    }
    let Some(raw) = node.provider_meta_json.as_deref() else {
        return false;
    };
    if !raw.contains("agent_delegate") && !raw.contains("\\u") {
        return false;
    }
    let Ok(meta) = serde_json::from_str::<ToolResultDelegateMeta<'_>>(raw) else {
        return false;
    };
    meta.tool_result.and_then(|tr| tr.name).as_deref() == Some("agent_delegate")
}

/// Collects and merges active stage-handoff ledgers chronologically from `System` fold summaries,
/// `Assistant`, and `agent_delegate` `Tool` nodes (ignoring untrusted workspace/web/MCP tools).
#[must_use]
pub fn collect_branch_ledgers(branch: &[NodeRecord]) -> StageHandoffLedgers {
    let mut merged = StageHandoffLedgers::default();
    for node in branch {
        if node.role == NodeRole::System {
            merged.merge_from(&extract_from_summary_node(node));
        } else if (node.role == NodeRole::Assistant || is_trusted_delegate_tool(node))
            && has_stage_handoff_heading(&node.content)
        {
            merged.merge_from(&StageHandoffLedgers::parse_from_text(&node.content));
        }
    }
    merged
}

/// Formats the initial user prompt for a delegated subagent with `[Active Stage Handoff]` if set.
#[must_use]
pub fn format_subagent_task_prompt(task: &str, ledgers: &StageHandoffLedgers) -> String {
    match ledgers.render_subagent_handoff() {
        Some(block) => format!("{block}\n\n[Task]\n{task}"),
        None => task.to_owned(),
    }
}

/// Bounds a subagent summary to [`MAX_SUBAGENT_SUMMARY_BYTES`] on a UTF-8 char boundary while
/// preserving any compact `Solved & Locked` / `Dismissed / Working-as-Intended` ledger sections.
#[must_use]
pub fn cap_subagent_summary(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.len() <= MAX_SUBAGENT_SUMMARY_BYTES {
        return trimmed.to_owned();
    }
    let ledger_block = StageHandoffLedgers::parse_from_text(trimmed).render_markdown();
    let suffix = if ledger_block.is_empty() {
        "\n...[truncated]".to_owned()
    } else {
        let cap = MAX_SUBAGENT_SUMMARY_BYTES / 3;
        let cut = ledger_block.floor_char_boundary(cap.min(ledger_block.len()));
        let bounded = ledger_block.get(..cut).unwrap_or(&ledger_block).trim_end();
        format!("\n...[truncated]\n\n{bounded}")
    };
    let cut = trimmed.floor_char_boundary(MAX_SUBAGENT_SUMMARY_BYTES.saturating_sub(suffix.len()));
    format!(
        "{}{suffix}",
        trimmed.get(..cut).unwrap_or(trimmed).trim_end()
    )
}

/// Formats parallel helper outputs in input order with capped per-helper summaries.
#[must_use]
pub fn format_helper_results(
    tasks: &[String],
    results: Vec<BistreResult<String>>,
    cancelled: bool,
) -> (bool, String) {
    let mut parts = Vec::with_capacity(tasks.len() + 1);
    let mut any_ok = false;
    for (index, (task, result)) in tasks.iter().zip(results).enumerate() {
        let title: String = task.chars().take(80).collect();
        let body = match result {
            Ok(s) => {
                any_ok = true;
                cap_subagent_summary(&s)
            }
            Err(err) => format!("Helper failed: {err}"),
        };
        parts.push(format!("## Helper {}: {title}\n{body}\n\n", index + 1));
    }
    if cancelled {
        parts.push("Stopped before every helper finished.\n".to_owned());
    }
    (any_ok, parts.concat().trim_end().to_owned())
}

#[cfg(test)]
#[path = "stage_handoff_tests.rs"]
mod tests;
