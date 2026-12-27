//! Zero-fork in-process Rust workspace tools, read ledger, risk classification,
//! and public re-exports for schema, read/edit, and search submodules (Spec 04 & 06).

#[cfg(feature = "desktop-host")]
use std::collections::VecDeque;
#[cfg(feature = "desktop-host")]
use std::path::Path;
#[cfg(feature = "desktop-host")]
use std::sync::Mutex;

use bistre_protocol::ToolRiskTier;
#[cfg(feature = "desktop-host")]
use bistre_protocol::{BistreResult, lock_or_recover};
use serde::{Deserialize, Serialize};
use serde_json::Value;

#[cfg(feature = "desktop-host")]
pub(crate) use crate::shell_progress::tool_shell_with_progress;
#[cfg(test)]
pub(crate) use crate::tool_call_ids::MAX_TOOL_CALL_ID_LEN;
pub(crate) use crate::tool_call_ids::sanitize_tool_call_id;
#[cfg(feature = "desktop-host")]
pub(crate) use crate::tools::diff::compute_unified_diff;
#[cfg(feature = "desktop-host")]
pub use crate::tools::read_edit::tool_read_with_media;
#[cfg(all(test, feature = "desktop-host"))]
pub(crate) use crate::tools::read_edit::{
    TRUNCATED_READ_FOOTER, tool_edit, tool_edit_with_mode, tool_read,
};
#[cfg(feature = "desktop-host")]
pub(crate) use crate::tools::read_edit::{apply_replacement_with_mode, run_workspace_edit};
#[cfg(feature = "desktop-host")]
pub(crate) use crate::tools::rewind::rewind_single_checkpoint as tool_rewind_checkpoint;
#[cfg(feature = "desktop-host")]
pub(crate) use crate::tools::schemas::task_control_schema;
pub(crate) use crate::tools::schemas::{builtin_tool_schemas, parse_schema};
#[cfg(feature = "desktop-host")]
pub use crate::tools::search::{tool_glob, tool_grep};
#[cfg(all(test, feature = "desktop-host"))]
pub(crate) use crate::tools::secret_paths::open_workspace_file_confined;
pub(crate) use crate::tools::secret_paths::{
    has_forbidden_tool_path, shell_command_targets_secret_path,
};
#[cfg(feature = "desktop-host")]
pub(crate) use crate::tools::secret_paths::{
    is_forbidden_secret_path, normalize_rel, normalize_rel_display,
    normalize_rel_key_with_case_fold, read_workspace_file_confined,
};
pub(crate) use crate::web_tools::tool_web_fetch;

#[cfg(feature = "desktop-host")]
pub(crate) const MAX_READ_FILE_BYTES: u64 = 2 * 1024 * 1024;
pub(crate) const MAX_TOOL_OUTPUT_BYTES: usize = 32 * 1024;
/// Maximum `(scope, path)` read fingerprints kept by [`ReadLedger`].
#[cfg(feature = "desktop-host")]
const MAX_READ_LEDGER_ENTRIES: usize = 512;

/// Run-scoped record of what each scope (thread/run) last read, keyed by workspace path.
///
/// An edit is rejected with `ToolStaleRead` when the file changed on disk after this scope read
/// it (another process, formatter, or the user edited it in between).
#[cfg(feature = "desktop-host")]
#[derive(Debug, Default)]
pub(crate) struct ReadLedger {
    entries: Mutex<VecDeque<(String, String, String)>>,
}

#[cfg(feature = "desktop-host")]
impl ReadLedger {
    /// Records the digest a scope observed for `rel_path` (bounded, oldest evicted).
    pub(crate) fn record(&self, scope: &str, rel_path: &str, digest: &str) {
        let mut entries = lock_or_recover(&self.entries, "read_ledger");
        let key = normalize_rel(rel_path);
        entries.retain(|(s, p, _)| !(s == scope && *p == key));
        if entries.len() >= MAX_READ_LEDGER_ENTRIES {
            entries.pop_front();
        }
        entries.push_back((scope.to_owned(), key, digest.to_owned()));
    }

    /// `Err(ToolStaleRead)` when this scope read `rel_path` and the file has changed since.
    pub(crate) fn check_fresh(
        &self,
        scope: &str,
        rel_path: &str,
        current_digest: &str,
    ) -> BistreResult<()> {
        let key = normalize_rel(rel_path);
        let stale = lock_or_recover(&self.entries, "read_ledger")
            .iter()
            .any(|(s, p, d)| s == scope && *p == key && d != current_digest);
        if stale {
            Err(crate::tool_spill::err_stale_read("file_changed_since_read"))
        } else {
            Ok(())
        }
    }

    /// Whether this scope has read `rel_path` (a whole-file overwrite requires it).
    pub(crate) fn has_read(&self, scope: &str, rel_path: &str) -> bool {
        let key = normalize_rel(rel_path);
        lock_or_recover(&self.entries, "read_ledger")
            .iter()
            .any(|(s, p, _)| s == scope && *p == key)
    }

    /// Removes cached read fingerprints for `rel_path` across scopes (e.g., after checkpoint rewind).
    pub(crate) fn invalidate_path(&self, rel_path: &str) {
        let key = normalize_rel(rel_path);
        lock_or_recover(&self.entries, "read_ledger").retain(|(_, p, _)| *p != key);
    }
}

/// Full `blake3` digest of a confined, bounded workspace file (`D2-05`).
#[cfg(feature = "desktop-host")]
pub(crate) fn file_digest(workspace_root: &Path, rel_path: &str) -> BistreResult<String> {
    let bytes =
        read_workspace_file_confined(workspace_root, rel_path, MAX_READ_FILE_BYTES, "read_io")?;
    Ok(bytes_blake3(&bytes))
}

/// Structured tool invocation parsed from native provider deltas or healed from leaked XML/JSON.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct ParsedToolCall {
    pub id: String,
    pub name: String,
    pub arguments: Value,
    pub healed_from_text: bool,
}

/// Explicit trust and framing policy for a [`ToolExecutionOutput`].
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OutputTrustPolicy {
    /// Engine-generated control or status output containing no untrusted external data.
    #[default]
    TrustedControl,
    /// Tool handler already wrapped untrusted content in a balanced randomized-nonce envelope.
    AlreadyFramed,
    /// Raw untrusted payload that must be truncated and wrapped at the tool batch boundary.
    Untrusted {
        source: String,
        #[serde(default)]
        max_bytes: Option<usize>,
    },
}

/// Result returned by executing a built-in workspace, web, or MCP tool.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ToolExecutionOutput {
    pub tool_name: String,
    pub risk_tier: ToolRiskTier,
    pub ok: bool,
    pub summary: String,
    pub output_text: String,
    pub diff_text: Option<String>,
    pub checkpoint_id: Option<String>,
    pub duration_ms: i64,
    /// Optional rich media attachments (e.g. screenshots or audio returned by MCP tools).
    #[serde(default)]
    pub media_attachments: Vec<bistre_protocol::StoredAttachment>,
    /// Explicit trust and framing policy enforced at the tool batch boundary.
    #[serde(default)]
    pub trust_policy: OutputTrustPolicy,
}

/// Statically + dynamically classifies a tool call into Risk Tiers 0..=3 (Spec 06).
pub fn classify_tool_risk(tool_name: &str, args: &Value) -> ToolRiskTier {
    if has_forbidden_tool_path(tool_name, args) {
        return ToolRiskTier::Tier3Blocked;
    }

    match tool_name {
        "read" | "fs_list" | "exit_plan_mode" | "grep" | "glob" | "diff" | "mcp_schema"
        | "mcp_search" | "attachment_read" | "blob_grep" | "ask_user" | "history_search"
        | "history_open" => ToolRiskTier::Tier0ReadOnly,
        "todo" => match args.get("action").and_then(Value::as_str) {
            Some("list") | None => ToolRiskTier::Tier0ReadOnly,
            _ => ToolRiskTier::Tier1ReversibleEdit,
        },
        "task_control" => match args.get("action").and_then(Value::as_str) {
            Some("list" | "status") | None => ToolRiskTier::Tier0ReadOnly,
            Some("send_input") => ToolRiskTier::Tier2ExternalSideEffect,
            _ => ToolRiskTier::Tier1ReversibleEdit,
        },
        "agent_memory" => {
            if matches!(
                args.get("action").and_then(Value::as_str),
                Some("list" | "search")
            ) {
                ToolRiskTier::Tier0ReadOnly
            } else {
                ToolRiskTier::Tier1ReversibleEdit
            }
        }
        "edit" | "write" | "fs_write" | "fs_multi_edit" | "fs_move" | "fs_delete"
        | "skill_load" | "skill_unload" | "context_prune" | "goal_complete" => {
            ToolRiskTier::Tier1ReversibleEdit
        }
        "shell" => {
            if args
                .get("command")
                .and_then(Value::as_str)
                .is_some_and(shell_command_targets_secret_path)
            {
                return ToolRiskTier::Tier3Blocked;
            }
            ToolRiskTier::Tier2ExternalSideEffect
        }
        #[cfg(feature = "desktop-host")]
        "speculative_edit" => {
            if crate::tools::speculative_edit::has_forbidden_speculative_args(args) {
                return ToolRiskTier::Tier3Blocked;
            }
            ToolRiskTier::Tier2ExternalSideEffect
        }
        #[cfg(not(feature = "desktop-host"))]
        "speculative_edit" => ToolRiskTier::Tier3Blocked,
        // Includes web_fetch, web_search, spawn_subagent, mcp_*, and unknown tools.
        _ => ToolRiskTier::Tier2ExternalSideEffect,
    }
}

/// Whether `tool_name` works on the workspace folder it is given.
pub(crate) fn works_in_workspace(tool_name: &str) -> bool {
    matches!(
        tool_name,
        "edit"
            | "write"
            | "fs_write"
            | "fs_multi_edit"
            | "fs_move"
            | "fs_delete"
            | "shell"
            | "speculative_edit"
    )
}

/// Computes an 8-character lowercase `blake3` hex anchor hash for a line slice.
#[cfg(feature = "desktop-host")]
pub(crate) fn line_range_blake3(slice: &str) -> String {
    let hex = blake3::hash(slice.as_bytes()).to_hex();
    let s = hex.as_str();
    s.get(..8).unwrap_or(s).to_owned()
}

/// Computes the full lowercase `blake3` hex digest for arbitrary bytes.
#[cfg(feature = "desktop-host")]
pub(crate) fn bytes_blake3(bytes: &[u8]) -> String {
    blake3::hash(bytes).to_hex().as_str().to_owned()
}

/// Appends one formatted line; formatting into a `String` cannot fail.
#[cfg(feature = "desktop-host")]
pub(crate) fn push_line(out: &mut String, line: std::fmt::Arguments<'_>) {
    out.push_str(&line.to_string());
    out.push('\n');
}

#[cfg(all(test, feature = "desktop-host"))]
use bistre_protocol::DiagnosticKey;
#[cfg(all(test, feature = "desktop-host"))]
use bistre_storage::StorageHandle;

#[cfg(all(test, feature = "desktop-host"))]
#[expect(
    clippy::disallowed_methods,
    reason = "tests map errors to empty values that the following assertions reject"
)]
#[path = "tools_tests.rs"]
mod tests;
