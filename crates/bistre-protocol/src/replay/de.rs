//! Direct streaming `Deserialize` implementations for tagged replay protocol enums
//! without `serde::__private::de::Content` buffering.

use crate::{DiagnosticKey, ProviderDialect, StoredAttachment};

use super::cursor::{ReplayDiagnostic, ReplayFault};
use super::{ExchangeTerminal, RecordedToolOutcome};

crate::impl_tagged_deserialize!(
    ExchangeTerminal,
    tag = "kind",
    variants = {
        Completed => "completed",
        Cancelled => "cancelled" {
            #[default]
            at_frame: Option<u32>,
        },
        MidStreamEof => "mid_stream_eof" {
            at_frame: u32,
        },
        StreamError => "stream_error" {
            #[default]
            at_frame: Option<u32>,
            diagnostic_key: DiagnosticKey,
            #[default]
            detail_code: Option<String>,
            #[default]
            retryable: bool,
        },
        HttpError => "http_error" {
            status: u16,
            diagnostic_key: DiagnosticKey,
            #[default]
            detail_code: Option<String>,
            #[default]
            body: String,
        },
    }
);

crate::impl_tagged_deserialize!(
    RecordedToolOutcome,
    tag = "kind",
    variants = {
        Succeeded => "succeeded" {
            summary: String,
            output_text: String,
            #[default]
            diff_text: Option<String>,
            #[default]
            checkpoint_id: Option<String>,
            #[default]
            duration_ms: i64,
            #[default]
            media_attachments: Vec<StoredAttachment>,
            #[default]
            untrusted_source: Option<String>,
            #[default]
            untrusted_max_bytes: Option<usize>,
            #[default]
            already_framed: bool,
        },
        FailedOutput => "failed_output" {
            summary: String,
            output_text: String,
            #[default]
            duration_ms: i64,
            #[default]
            untrusted_source: Option<String>,
            #[default]
            untrusted_max_bytes: Option<usize>,
            #[default]
            already_framed: bool,
        },
        Error => "error" {
            diagnostic_key: DiagnosticKey,
            #[default]
            detail_code: Option<String>,
        },
        Cancelled => "cancelled" {
            #[default]
            indeterminate: bool,
            #[default]
            detail: Option<String>,
        },
    }
);

crate::impl_tagged_deserialize!(
    ReplayDiagnostic,
    tag = "kind",
    variants = {
        IntegrityFailed => "integrity_failed" {
            detail: String,
        },
        UnexpectedProviderCall => "unexpected_provider_call" {
            exchange_index: u32,
            dialect: ProviderDialect,
            model: String,
        },
        ProviderRequestMismatch => "provider_request_mismatch" {
            exchange_index: u32,
            field: String,
            expected: String,
            actual: String,
        },
        UnexpectedToolCall => "unexpected_tool_call" {
            execution_index: u32,
            tool_name: String,
            call_id: String,
        },
        ToolExecutionMismatch => "tool_execution_mismatch" {
            execution_index: u32,
            field: String,
            expected: String,
            actual: String,
        },
        UnconsumedEntries => "unconsumed_entries" {
            remaining_exchanges: usize,
            remaining_tools: usize,
        },
    }
);

crate::impl_tagged_deserialize!(
    ReplayFault,
    tag = "kind",
    variants = {
        CancelStreamAtFrame => "cancel_stream_at_frame" {
            exchange_index: u32,
            at_frame: u32,
        },
        EofStreamAtFrame => "eof_stream_at_frame" {
            exchange_index: u32,
            at_frame: u32,
        },
        StreamErrorAtFrame => "stream_error_at_frame" {
            exchange_index: u32,
            at_frame: u32,
            diagnostic_key: DiagnosticKey,
            #[default]
            detail_code: Option<String>,
            #[default]
            retryable: bool,
        },
        CancelTool => "cancel_tool" {
            execution_index: u32,
            indeterminate: bool,
            #[default]
            detail: Option<String>,
        },
    }
);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn replay_tagged_enums_round_trip_and_accept_out_of_order_keys() -> Result<(), serde_json::Error>
    {
        let term = ExchangeTerminal::HttpError {
            status: 503,
            diagnostic_key: DiagnosticKey::InvalidInput,
            detail_code: Some("upstream".to_owned()),
            body: "busy".to_owned(),
        };
        assert_eq!(
            serde_json::from_str::<ExchangeTerminal>(&serde_json::to_string(&term)?)?,
            term
        );
        let reordered_term: ExchangeTerminal =
            serde_json::from_str(r#"{"at_frame":4,"kind":"mid_stream_eof"}"#)?;
        assert_eq!(
            reordered_term,
            ExchangeTerminal::MidStreamEof { at_frame: 4 }
        );

        let outcome = RecordedToolOutcome::FailedOutput {
            summary: "fail".to_owned(),
            output_text: "err".to_owned(),
            duration_ms: 12,
            untrusted_source: None,
            untrusted_max_bytes: None,
            already_framed: true,
        };
        assert_eq!(
            serde_json::from_str::<RecordedToolOutcome>(&serde_json::to_string(&outcome)?)?,
            outcome
        );
        let reordered_outcome: RecordedToolOutcome =
            serde_json::from_str(r#"{"indeterminate":true,"kind":"cancelled"}"#)?;
        assert_eq!(
            reordered_outcome,
            RecordedToolOutcome::Cancelled {
                indeterminate: true,
                detail: None,
            }
        );

        let diag: ReplayDiagnostic = serde_json::from_str(
            r#"{"remaining_tools":2,"remaining_exchanges":1,"kind":"unconsumed_entries"}"#,
        )?;
        assert_eq!(
            diag,
            ReplayDiagnostic::UnconsumedEntries {
                remaining_exchanges: 1,
                remaining_tools: 2,
            }
        );

        let fault: ReplayFault = serde_json::from_str(
            r#"{"at_frame":3,"exchange_index":1,"kind":"eof_stream_at_frame"}"#,
        )?;
        assert_eq!(
            fault,
            ReplayFault::EofStreamAtFrame {
                exchange_index: 1,
                at_frame: 3,
            }
        );
        Ok(())
    }
}
