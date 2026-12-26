//! Shared SSE stream drain and finalization helpers.

use std::collections::HashSet;

use bistre_protocol::{BistreResult, ProviderDialect};
use serde_json::Value;

use crate::finish::FinishKind;
use crate::wire_stream::StreamState;

/// Extracts declared tool names from dialect-formatted `tools_wire` definitions.
#[must_use]
pub(crate) fn extract_allowed_tool_names(tools_wire: Option<&[Value]>) -> Option<HashSet<String>> {
    let tools = tools_wire?;
    let mut names = HashSet::new();
    for t in tools {
        if let Some(n) = t
            .get("name")
            .or_else(|| t.pointer("/function/name"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        {
            names.insert(n.to_owned());
        }
        if let Some(decls) = t.get("functionDeclarations").and_then(Value::as_array) {
            for d in decls {
                if let Some(n) = d
                    .get("name")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                {
                    names.insert(n.to_owned());
                }
            }
        }
    }
    (!names.is_empty()).then_some(names)
}

/// Finalizes stream-end error/EOF state without multi-tier background continuation hops.
pub(crate) fn finish_stream(dialect: ProviderDialect, state: &mut StreamState) -> BistreResult<()> {
    if let Some(FinishKind::Error { retryable, code }) = state.out.finish.clone()
        && !state.out.cancelled
    {
        let no_output = state.out.full_text.is_empty()
            && state.out.thinking_text.is_empty()
            && state.out.tool_calls.is_empty()
            && !state.has_media();
        if no_output {
            let mut detail = format!(
                "stream_error:{}",
                crate::finish::sanitize_reason(&crate::diag_log::redact_secrets(&code))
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
        state.out.interrupted = true;
    }
    if !state.out.cancelled && !state.terminal.is_seen() {
        state.out.interrupted = true;
    }
    state.finalize(dialect);
    if !state.out.cancelled
        && !state.terminal.is_seen()
        && state.out.full_text.is_empty()
        && state.out.thinking_text.is_empty()
        && state.out.tool_calls.is_empty()
        && !state.has_media()
    {
        return Err(crate::tool_spill::err_stream("eof_before_output"));
    }
    Ok(())
}
