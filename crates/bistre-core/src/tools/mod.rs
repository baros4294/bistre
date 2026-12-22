pub(crate) mod assistant_tools;
pub(crate) mod computer_use;
mod dispatch;
pub(crate) mod engine_ops;
pub(crate) mod fs_tools;
pub(crate) mod paid_tools;
pub(crate) mod rewind;
pub mod secret_paths;
pub(crate) mod shell_progress;
pub mod skill_archive;
pub(crate) mod skill_install;
pub mod skills;
pub(crate) mod tool_call_ids;
pub(crate) mod tool_spill;
pub(crate) mod web_search;
pub(crate) mod web_search_parse;
pub(crate) mod web_tools;

pub(crate) use dispatch::*;
pub use dispatch::{
    ToolExecutionOutput, classify_tool_risk, tool_glob, tool_grep, tool_read_with_media,
};

impl ToolExecutionOutput {
    /// Constructs a text tool result with no diff, checkpoint, or media attachments.
    pub(crate) fn simple(
        tool_name: impl Into<String>,
        risk_tier: bistre_protocol::ToolRiskTier,
        ok: bool,
        summary: impl Into<String>,
        output_text: impl Into<String>,
        duration_ms: i64,
    ) -> Self {
        Self {
            tool_name: tool_name.into(),
            risk_tier,
            ok,
            summary: summary.into(),
            output_text: output_text.into(),
            diff_text: None,
            checkpoint_id: None,
            duration_ms,
            media_attachments: Vec::new(),
        }
    }
}
