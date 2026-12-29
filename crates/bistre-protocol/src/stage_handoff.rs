//! Compact, bounded stage-handoff ledgers (`Solved & Locked` and `Dismissed / Working-as-Intended`)
//! carried across compaction boundaries and subagent delegations (Spec 04).

mod parse;
#[cfg(test)]
mod tests;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::{BistreResult, NodeRecord, NodeRole};

pub use parse::extract_from_summary_node;
use parse::{
    classify_heading, clip_lines_to_budget, is_trusted_delegate_tool, push_normalized,
    split_ledger_sections,
};

pub const SOLVED_LOCKED_HEADING: &str = "## Solved & Locked";
pub const DISMISSED_HEADING: &str = "## Dismissed / Working-as-Intended";
pub const STAGE_HANDOFF_META_KEY: &str = "stage_handoff";
pub const MAX_SUBAGENT_SUMMARY_BYTES: usize = 4 * 1024;

pub const MAX_LEDGER_ENTRIES: usize = 12;
pub const MAX_LEDGER_ENTRY_CHARS: usize = 180;
pub const MAX_HANDOFF_RENDER_CHARS: usize = 2_400;

/// Explicit, compact stage-handoff ledgers carried across compaction and subagent boundaries.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct StageHandoffLedgers {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub solved_locked: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub dismissed: Vec<String>,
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
