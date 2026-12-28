//! Fail-closed, secret-redacted wire tap and exchange-recording finalizer for
//! [`bistre_protocol::replay::ReplayRecorder`].

use std::sync::{Arc, Mutex};

use bistre_protocol::replay::{
    ExchangeTerminal, RecordedProviderExchange, RecordedToolExecution, RecordedToolOutcome,
    RecordedWireFrame, ReplayRecorder, RequestFingerprint, digest_canonical_json,
    digest_canonical_json_bytes,
};
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, NodeRecord, ProviderDialect, ToolRiskTier,
    lock_or_recover,
};
use serde_json::Value;

use crate::agent_tools::WireTool;

use crate::diag_log::{redact_secrets, redact_secrets_preserving_layout};
use crate::engine::run_machine::wire_replay::fingerprint_history_request;
use crate::http_types::{CONTENT_TYPE, HeaderMap, HeaderValue};
use crate::replay_policy::StoredToolCall;
use crate::sse::SseFrame;
use crate::tools::{OutputTrustPolicy, ToolExecutionOutput};

/// Computes the canonical BLAKE3 digest for a dialect-formatted `tools_wire` slice.
#[must_use]
pub fn hash_tools_wire(tools_wire: Option<&[WireTool]>) -> String {
    let tools = tools_wire.unwrap_or(&[]);
    let canonical = match serde_json::to_vec(tools) {
        Ok(bytes) => bytes,
        Err(err) => {
            tracing::warn!(%err, "failed to serialize wire tools for digest");
            b"[]".to_vec()
        }
    };
    digest_canonical_json_bytes(&canonical)
}

/// Determines whether an HTTP response `Content-Type` header indicates plain JSON
/// (`application/json` or `*+json`) rather than `text/event-stream`.
#[must_use]
pub(crate) fn content_type_is_plain_json(headers: &HeaderMap) -> bool {
    let Some(Ok(ct)) = headers.get(CONTENT_TYPE).map(HeaderValue::to_str) else {
        return false;
    };
    let mime = ct.split(';').next().unwrap_or("").trim();
    mime.eq_ignore_ascii_case("application/json")
        || (mime.len() > 5
            && mime
                .get(mime.len().saturating_sub(5)..)
                .is_some_and(|suffix| suffix.eq_ignore_ascii_case("+json")))
}

fn is_credential_header(name: &str) -> bool {
    matches!(
        name.to_ascii_lowercase().as_str(),
        "authorization"
            | "proxy-authorization"
            | "x-api-key"
            | "x-goog-api-key"
            | "cookie"
            | "set-cookie"
    )
}

/// Extracts response headers with credential headers scrubbed unconditionally and all other
/// header values passed through [`redact_secrets`].
#[must_use]
pub(crate) fn redact_response_headers(headers: &HeaderMap) -> Vec<(String, String)> {
    headers
        .iter()
        .map(|(name, value)| {
            let key = name.as_str().to_owned();
            let redacted = if is_credential_header(&key) {
                "[REDACTED]".to_owned()
            } else {
                let raw = match value.to_str() {
                    Ok(s) => s.to_owned(),
                    Err(_) => String::from_utf8_lossy(value.as_bytes()).into_owned(),
                };
                redact_secrets(&raw)
            };
            (key, redacted)
        })
        .collect()
}

fn redact_terminal(terminal: ExchangeTerminal) -> ExchangeTerminal {
    match terminal {
        ExchangeTerminal::Completed | ExchangeTerminal::Cancelled { .. } => terminal,
        ExchangeTerminal::MidStreamEof { at_frame } => ExchangeTerminal::MidStreamEof { at_frame },
        ExchangeTerminal::StreamError {
            at_frame,
            diagnostic_key,
            detail_code,
            retryable,
        } => ExchangeTerminal::StreamError {
            at_frame,
            diagnostic_key,
            detail_code: detail_code.map(|d| redact_secrets(&d)),
            retryable,
        },
        ExchangeTerminal::HttpError {
            status,
            diagnostic_key,
            detail_code,
            body,
        } => ExchangeTerminal::HttpError {
            status,
            diagnostic_key,
            detail_code: detail_code.map(|d| redact_secrets(&d)),
            body: redact_secrets(&body),
        },
    }
}

/// Unified, fail-closed provider exchange recorder invoked on every exit path of
/// `providers::client::stream_completion`.
pub(crate) struct WireExchangeTap<'a> {
    recorder: Option<Arc<Mutex<ReplayRecorder>>>,
    private_requests: bool,
    request_id: &'a str,
    dialect: ProviderDialect,
    model: &'a str,
    system_prompt: &'a str,
    history: &'a [NodeRecord],
    tools_hash: String,
    previous_server_id: Option<&'a str>,
    http_status: u16,
    response_headers: Vec<(String, String)>,
    is_plain_json: bool,
    frames: Vec<RecordedWireFrame>,
    finalized: bool,
}

/// Immutable request context for constructing a [`WireExchangeTap`].
pub(crate) struct WireTapInit<'a> {
    pub(crate) recorder: Option<Arc<Mutex<ReplayRecorder>>>,
    pub(crate) private_requests: bool,
    pub(crate) request_id: &'a str,
    pub(crate) dialect: ProviderDialect,
    pub(crate) model: &'a str,
    pub(crate) system_prompt: &'a str,
    pub(crate) history: &'a [NodeRecord],
    pub(crate) tools_wire: Option<&'a [WireTool]>,
    pub(crate) previous_server_id: Option<&'a str>,
}

impl<'a> WireExchangeTap<'a> {
    #[must_use]
    pub(crate) fn new(init: WireTapInit<'a>) -> Self {
        let active_recorder = if init.private_requests {
            None
        } else {
            init.recorder
        };
        let tools_hash = if active_recorder.is_some() {
            hash_tools_wire(init.tools_wire)
        } else {
            String::new()
        };
        Self {
            recorder: active_recorder,
            private_requests: init.private_requests,
            request_id: init.request_id,
            dialect: init.dialect,
            model: init.model,
            system_prompt: init.system_prompt,
            history: init.history,
            tools_hash,
            previous_server_id: init.previous_server_id,
            http_status: 0,
            response_headers: Vec::new(),
            is_plain_json: false,
            frames: Vec::new(),
            finalized: false,
        }
    }

    pub(crate) fn set_previous_server_id(&mut self, prev: Option<&'a str>) {
        self.previous_server_id = prev;
    }

    /// Captures the real HTTP status, redacted headers, dialect, and `Content-Type`-derived
    /// `is_plain_json` classification as soon as response headers arrive.
    pub(crate) fn set_response(
        &mut self,
        dialect: ProviderDialect,
        status: u16,
        headers: &HeaderMap,
    ) {
        self.dialect = dialect;
        self.http_status = status;
        self.is_plain_json = content_type_is_plain_json(headers);
        if self.recorder.is_some() {
            self.response_headers = redact_response_headers(headers);
        }
    }

    /// Buffers one redacted wire frame when recording is active.
    pub(crate) fn push_frame(&mut self, frame: &SseFrame) {
        if self.recorder.is_none() || self.private_requests {
            return;
        }
        self.frames.push(RecordedWireFrame {
            index: u32::try_from(self.frames.len()).unwrap_or(u32::MAX),
            event: frame.event.clone(),
            id: frame.id.clone(),
            data: redact_secrets_preserving_layout(&frame.data),
            is_plain_json: self.is_plain_json,
        });
    }

    pub(crate) fn finish_http_error(
        &mut self,
        dialect: ProviderDialect,
        status: u16,
        headers: &HeaderMap,
        err: &BistreError,
        body: &str,
    ) {
        self.set_response(dialect, status, headers);
        self.finalize(ExchangeTerminal::HttpError {
            status,
            diagnostic_key: err.key,
            detail_code: err.detail_code.clone(),
            body: body.to_owned(),
        });
    }

    pub(crate) fn finish_stream_error(&mut self, err: &BistreError, retryable: bool) {
        self.finalize(ExchangeTerminal::StreamError {
            at_frame: Some(u32::try_from(self.frames.len()).unwrap_or(u32::MAX)),
            diagnostic_key: err.key,
            detail_code: err.detail_code.clone(),
            retryable,
        });
    }

    pub(crate) fn finish_cancelled(&mut self) {
        self.finalize(ExchangeTerminal::Cancelled {
            at_frame: Some(u32::try_from(self.frames.len()).unwrap_or(u32::MAX)),
        });
    }

    pub(crate) fn finish_outcome(
        &mut self,
        cancelled: bool,
        interrupted: bool,
        finish_res: &BistreResult<()>,
    ) {
        let frame_count = u32::try_from(self.frames.len()).unwrap_or(u32::MAX);
        let terminal = if cancelled {
            ExchangeTerminal::Cancelled {
                at_frame: Some(frame_count),
            }
        } else if let Err(err) = finish_res {
            ExchangeTerminal::StreamError {
                at_frame: Some(frame_count),
                diagnostic_key: err.key,
                detail_code: err.detail_code.clone(),
                retryable: err.key == DiagnosticKey::ProviderStreamInterrupted,
            }
        } else if interrupted {
            ExchangeTerminal::MidStreamEof {
                at_frame: frame_count,
            }
        } else {
            ExchangeTerminal::Completed
        };
        self.finalize(terminal);
    }

    fn finalize(&mut self, terminal: ExchangeTerminal) {
        if self.finalized || self.private_requests {
            return;
        }
        self.finalized = true;
        let Some(rec) = self.recorder.take() else {
            return;
        };
        let fp = fingerprint_history_request(
            self.dialect,
            self.model,
            self.system_prompt,
            self.history,
            &self.tools_hash,
            self.previous_server_id,
        );
        record_wire_exchange(
            &rec,
            WireExchangeRecord {
                request_id: self.request_id,
                fingerprint: fp,
                http_status: self.http_status,
                response_headers: std::mem::take(&mut self.response_headers),
                frames: std::mem::take(&mut self.frames),
                terminal,
                private_requests: self.private_requests,
            },
        );
    }
}

/// Payload for [`record_wire_exchange`].
pub(crate) struct WireExchangeRecord<'a> {
    pub(crate) request_id: &'a str,
    pub(crate) fingerprint: RequestFingerprint,
    pub(crate) http_status: u16,
    pub(crate) response_headers: Vec<(String, String)>,
    pub(crate) frames: Vec<RecordedWireFrame>,
    pub(crate) terminal: ExchangeTerminal,
    pub(crate) private_requests: bool,
}

/// Records one live provider wire exchange into `recorder`, enforcing `private_requests`
/// fail-closed and scrubbing all frames, header values, and error details via [`redact_secrets`].
pub(crate) fn record_wire_exchange(
    recorder: &Arc<Mutex<ReplayRecorder>>,
    record: WireExchangeRecord<'_>,
) {
    if record.private_requests {
        return;
    }
    let dialect = record.fingerprint.dialect;
    let model = record.fingerprint.model.clone();
    let response_headers = record
        .response_headers
        .into_iter()
        .map(|(k, v)| {
            let clean = if is_credential_header(&k) {
                "[REDACTED]".to_owned()
            } else {
                redact_secrets(&v)
            };
            (k, clean)
        })
        .collect();
    let frames = record
        .frames
        .into_iter()
        .map(|mut frame| {
            frame.data = redact_secrets_preserving_layout(&frame.data);
            frame
        })
        .collect();
    lock_or_recover(recorder, "replay_recorder").push_exchange(RecordedProviderExchange {
        exchange_index: 0,
        request_id: record.request_id.to_owned(),
        dialect,
        model,
        request_fingerprint: record.fingerprint,
        http_status: record.http_status,
        response_headers,
        frames,
        terminal: redact_terminal(record.terminal),
    });
}

/// Records one completed tool dispatch into `recorder`, enforcing `private_requests`
/// fail-closed and redacting `summary`, `output_text`, `diff_text`, and error details.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit tool metadata, outcome, cancellation, and privacy gate at the recording boundary."
)]
pub(crate) fn record_tool_outcome(
    recorder: &Arc<Mutex<ReplayRecorder>>,
    call: &StoredToolCall,
    args: &Value,
    risk: ToolRiskTier,
    result: &BistreResult<ToolExecutionOutput>,
    cancelled: bool,
    private_requests: bool,
) {
    if private_requests {
        return;
    }
    let outcome = match result {
        Ok(out) => {
            let (untrusted_source, untrusted_max_bytes, already_framed) = match &out.trust_policy {
                OutputTrustPolicy::TrustedControl => (None, None, false),
                OutputTrustPolicy::AlreadyFramed => (None, None, true),
                OutputTrustPolicy::Untrusted { source, max_bytes } => {
                    (Some(source.clone()), *max_bytes, false)
                }
            };
            if out.ok {
                RecordedToolOutcome::Succeeded {
                    summary: redact_secrets(&out.summary),
                    output_text: redact_secrets_preserving_layout(&out.output_text),
                    diff_text: out
                        .diff_text
                        .as_deref()
                        .map(redact_secrets_preserving_layout),
                    checkpoint_id: out.checkpoint_id.clone(),
                    duration_ms: out.duration_ms,
                    media_attachments: out.media_attachments.clone(),
                    untrusted_source,
                    untrusted_max_bytes,
                    already_framed,
                }
            } else {
                RecordedToolOutcome::FailedOutput {
                    summary: redact_secrets(&out.summary),
                    output_text: redact_secrets_preserving_layout(&out.output_text),
                    duration_ms: out.duration_ms,
                    untrusted_source,
                    untrusted_max_bytes,
                    already_framed,
                }
            }
        }
        Err(err) if cancelled => RecordedToolOutcome::Cancelled {
            indeterminate: !matches!(risk, ToolRiskTier::Tier0ReadOnly),
            detail: err.detail_code.as_deref().map(redact_secrets),
        },
        Err(err) => RecordedToolOutcome::Error {
            diagnostic_key: err.key,
            detail_code: err.detail_code.as_deref().map(redact_secrets),
        },
    };
    lock_or_recover(recorder, "replay_recorder").push_tool_execution(RecordedToolExecution {
        execution_index: 0,
        tool_name: call.name.clone(),
        call_id: call.call_id.clone(),
        arguments_digest: digest_canonical_json(args),
        risk_tier: risk,
        outcome,
    });
}

#[cfg(test)]
#[path = "wire_tap_tests.rs"]
mod tests;
