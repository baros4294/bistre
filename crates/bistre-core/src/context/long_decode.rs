//! Shared SSE stream drain and finalization helpers.

use std::collections::HashSet;

use bistre_protocol::{BistreResult, ProviderDialect};

use crate::agent_tools::WireTool;
use crate::finish::FinishKind;
use crate::wire_stream::{StreamDisposition, StreamState};

/// Extracts declared tool names from dialect-formatted `tools_wire` definitions.
#[must_use]
pub(crate) fn extract_allowed_tool_names(
    tools_wire: Option<&[WireTool]>,
) -> Option<HashSet<String>> {
    let tools = tools_wire?;
    let mut names = HashSet::with_capacity(tools.len());
    for tool in tools {
        let name = tool.name();
        if !name.is_empty() {
            names.insert(name.to_owned());
        }
    }
    (!names.is_empty()).then_some(names)
}

/// Finalizes stream-end error/EOF state without multi-tier background continuation hops.
pub(crate) fn finish_stream(dialect: ProviderDialect, state: &mut StreamState) -> BistreResult<()> {
    if state.out.is_cancelled() {
        state.finalize(dialect);
        return Ok(());
    }
    if let Some(FinishKind::Error { retryable, code }) = state.out.finish.clone() {
        if state.can_safely_retry() {
            let mut detail = format!(
                "stream_error:{}",
                crate::finish::sanitize_reason(&bistre_platform::diag_log::redact_secrets(&code))
            );
            if let Some(reason) = state.out.error_reason.as_deref() {
                detail.push_str(";reason=");
                detail.push_str(reason);
            }
            let key = if retryable {
                bistre_protocol::DiagnosticKey::ProviderStreamInterrupted
            } else {
                bistre_protocol::DiagnosticKey::ProviderRequestFailed
            };
            return Err(bistre_protocol::BistreError::with_detail(key, detail));
        }
        state.out.disposition = StreamDisposition::Interrupted;
    }
    if !state.terminal.is_seen() {
        state.out.disposition = StreamDisposition::Interrupted;
    }
    state.finalize(dialect);
    if !state.terminal.is_seen() && state.can_safely_retry() {
        return Err(crate::tool_spill::err_stream("eof_before_output"));
    }
    Ok(())
}
