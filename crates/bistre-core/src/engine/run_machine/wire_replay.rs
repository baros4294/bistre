//! Thin wire-level record-and-replay driver bridging `bistre-protocol::replay` into
//! `bistre-core`'s real SSE framer, dialect wire parser, and tool dispatch boundary.

use std::sync::atomic::AtomicBool;
use std::sync::{Arc, Mutex};

use bistre_protocol::replay::{
    ExchangeTerminal, ProviderExchangeQuery, RecordedProviderExchange, RecordedToolExecution,
    RecordedToolOutcome, RecordedWireFrame, ReplayBundle, ReplayCursor, ReplayRecorder,
    ReplayedProviderTurn, RequestFingerprint, ToolExecutionQuery, digest_canonical_json,
    fingerprint_request,
};
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, NodeRecord, ProviderDialect, ToolRiskTier,
    lock_or_recover,
};
use serde_json::Value;

use crate::BoxFuture;
use crate::engine::run_machine::{ProviderStreamRequest, ProviderStreamTransport};
use crate::replay_policy::StoredToolCall;
use crate::sse::{SseFrame, SseFramer};
use crate::tools::{OutputTrustPolicy, ToolExecutionOutput};
use crate::wire_stream::{StreamOutcome, StreamState};

/// Injectable tool execution seam for deterministic offline replay.
pub trait ToolExecutionTransport: Send + Sync {
    fn execute_tool<'a>(
        &'a self,
        call: &'a StoredToolCall,
        args: &'a Value,
        risk: ToolRiskTier,
        cancel_flag: &'a AtomicBool,
    ) -> BoxFuture<'a, BistreResult<ToolExecutionOutput>>;
}

/// Computes the canonical [`RequestFingerprint`] for a [`NodeRecord`] history slice.
#[must_use]
pub fn fingerprint_history_request(
    dialect: ProviderDialect,
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    previous_server_id: Option<&str>,
) -> RequestFingerprint {
    let pairs: Vec<(bistre_protocol::NodeRole, &str)> = history
        .iter()
        .map(|n| (n.role, n.content.as_str()))
        .collect();
    fingerprint_request(
        dialect,
        model,
        system_prompt,
        &pairs,
        "",
        previous_server_id,
    )
}

/// Deterministic offline replay driver implementing both [`ProviderStreamTransport`] and
/// [`ToolExecutionTransport`] against a BLAKE3-verified [`ReplayCursor`].
#[derive(Clone)]
pub struct WireReplayDriver {
    cursor: Arc<Mutex<ReplayCursor>>,
}

impl std::fmt::Debug for WireReplayDriver {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("WireReplayDriver").finish_non_exhaustive()
    }
}

impl WireReplayDriver {
    /// Verifies `bundle` integrity via BLAKE3 and creates a strict replay driver.
    pub fn new(bundle: ReplayBundle) -> BistreResult<Self> {
        let cursor = ReplayCursor::new(bundle).map_err(BistreError::from)?;
        Ok(Self::from_cursor(cursor))
    }

    /// Wraps an already-verified [`ReplayCursor`] (for example with fault injections configured).
    #[must_use]
    pub fn from_cursor(cursor: ReplayCursor) -> Self {
        Self {
            cursor: Arc::new(Mutex::new(cursor)),
        }
    }

    #[must_use]
    pub fn remaining_exchanges(&self) -> usize {
        lock_or_recover(&self.cursor, "wire_replay_cursor").remaining_exchanges()
    }

    #[must_use]
    pub fn remaining_tools(&self) -> usize {
        lock_or_recover(&self.cursor, "wire_replay_cursor").remaining_tools()
    }

    /// Fails loudly if any recorded provider exchanges or tool executions were not consumed.
    pub fn assert_exhausted(&self) -> BistreResult<()> {
        lock_or_recover(&self.cursor, "wire_replay_cursor")
            .assert_exhausted()
            .map_err(BistreError::from)
    }
}

/// Feeds a [`ReplayedProviderTurn`] through Bistre's real `SseFramer`, `StreamState`, and
/// `long_decode::finish_stream` with zero network I/O.
pub fn replay_turn_through_wire_parser(turn: &ReplayedProviderTurn) -> BistreResult<StreamOutcome> {
    if let ExchangeTerminal::HttpError {
        status,
        diagnostic_key,
        detail_code,
        ..
    } = &turn.terminal
    {
        return Err(BistreError {
            key: *diagnostic_key,
            detail_code: detail_code
                .clone()
                .or_else(|| Some(format!("http_{status}"))),
        });
    }

    let mut state = StreamState::default();
    state.out.dispatched = true;
    let mut noop_delta = |_: &str| {};
    let mut noop_thinking = |_: &str| {};

    for frame in &turn.frames {
        if frame.is_plain_json {
            state.out.plain_json_response = true;
            let mut framer = SseFramer::new();
            for parsed in framer.push_frames(frame.data.as_bytes())? {
                state.handle_frame(turn.dialect, &parsed, &mut noop_delta, &mut noop_thinking);
            }
            for parsed in framer.finish_frames() {
                state.handle_frame(turn.dialect, &parsed, &mut noop_delta, &mut noop_thinking);
            }
        } else {
            let sse_frame = SseFrame {
                event: frame.event.clone(),
                id: frame.id.clone(),
                data: frame.data.clone(),
            };
            state.handle_frame(
                turn.dialect,
                &sse_frame,
                &mut noop_delta,
                &mut noop_thinking,
            );
        }
        if state.terminal.is_hard() {
            break;
        }
    }

    let tail = state.text_norm.finish();
    if !tail.is_empty() {
        state.out.full_text.push_str(&tail);
    }

    apply_turn_terminal(turn, &mut state)?;
    crate::long_decode::finish_stream(turn.dialect, &mut state)?;
    Ok(state.out)
}

fn apply_turn_terminal(turn: &ReplayedProviderTurn, state: &mut StreamState) -> BistreResult<()> {
    match &turn.terminal {
        ExchangeTerminal::Completed | ExchangeTerminal::HttpError { .. } => Ok(()),
        ExchangeTerminal::Cancelled { .. } => {
            state.out.cancelled = true;
            Ok(())
        }
        ExchangeTerminal::MidStreamEof { .. } => {
            state.out.interrupted = true;
            Ok(())
        }
        ExchangeTerminal::StreamError {
            diagnostic_key,
            detail_code,
            retryable,
            ..
        } => {
            let no_output = state.out.full_text.is_empty()
                && state.out.thinking_text.is_empty()
                && state.out.tool_calls.is_empty()
                && !state.has_media();
            if no_output {
                let key = if *retryable {
                    DiagnosticKey::ProviderStreamInterrupted
                } else {
                    *diagnostic_key
                };
                return Err(BistreError {
                    key,
                    detail_code: detail_code.clone(),
                });
            }
            state.out.interrupted = true;
            Ok(())
        }
    }
}

impl ProviderStreamTransport for WireReplayDriver {
    fn stream_turn<'a>(
        &'a self,
        request: &'a ProviderStreamRequest,
    ) -> BoxFuture<'a, BistreResult<StreamOutcome>> {
        Box::pin(async move {
            let query = ProviderExchangeQuery {
                dialect: request.dialect,
                model: request.model.clone(),
                fingerprint: fingerprint_history_request(
                    request.dialect,
                    &request.model,
                    &request.system_prompt,
                    &request.history,
                    request.previous_server_id.as_deref(),
                ),
            };
            let turn = lock_or_recover(&self.cursor, "wire_replay_cursor")
                .next_provider_exchange(&query)
                .map_err(BistreError::from)?;
            replay_turn_through_wire_parser(&turn)
        })
    }
}

fn trust_policy_from_recorded(
    untrusted_source: Option<String>,
    untrusted_max_bytes: Option<usize>,
    already_framed: bool,
) -> OutputTrustPolicy {
    if already_framed {
        OutputTrustPolicy::AlreadyFramed
    } else if let Some(source) = untrusted_source {
        OutputTrustPolicy::Untrusted {
            source,
            max_bytes: untrusted_max_bytes,
        }
    } else {
        OutputTrustPolicy::TrustedControl
    }
}

impl ToolExecutionTransport for WireReplayDriver {
    fn execute_tool<'a>(
        &'a self,
        call: &'a StoredToolCall,
        args: &'a Value,
        risk: ToolRiskTier,
        cancel_flag: &'a AtomicBool,
    ) -> BoxFuture<'a, BistreResult<ToolExecutionOutput>> {
        Box::pin(async move {
            let query = ToolExecutionQuery {
                tool_name: call.name.clone(),
                call_id: call.call_id.clone(),
                arguments_digest: digest_canonical_json(args),
            };
            let outcome = lock_or_recover(&self.cursor, "wire_replay_cursor")
                .next_tool_execution(&query)
                .map_err(BistreError::from)?;
            match outcome {
                RecordedToolOutcome::Succeeded {
                    summary,
                    output_text,
                    diff_text,
                    checkpoint_id,
                    duration_ms,
                    media_attachments,
                    untrusted_source,
                    untrusted_max_bytes,
                    already_framed,
                } => Ok(ToolExecutionOutput {
                    tool_name: call.name.clone(),
                    risk_tier: risk,
                    ok: true,
                    summary,
                    output_text,
                    diff_text,
                    checkpoint_id,
                    duration_ms,
                    media_attachments,
                    trust_policy: trust_policy_from_recorded(
                        untrusted_source,
                        untrusted_max_bytes,
                        already_framed,
                    ),
                }),
                RecordedToolOutcome::FailedOutput {
                    summary,
                    output_text,
                    duration_ms,
                    untrusted_source,
                    untrusted_max_bytes,
                    already_framed,
                } => Ok(ToolExecutionOutput {
                    tool_name: call.name.clone(),
                    risk_tier: risk,
                    ok: false,
                    summary,
                    output_text,
                    diff_text: None,
                    checkpoint_id: None,
                    duration_ms,
                    media_attachments: Vec::new(),
                    trust_policy: trust_policy_from_recorded(
                        untrusted_source,
                        untrusted_max_bytes,
                        already_framed,
                    ),
                }),
                RecordedToolOutcome::Error {
                    diagnostic_key,
                    detail_code,
                } => Err(BistreError {
                    key: diagnostic_key,
                    detail_code,
                }),
                RecordedToolOutcome::Cancelled { detail, .. } => {
                    crate::providers::trigger_cancel(cancel_flag);
                    Err(crate::tool_spill::err_stream(
                        detail.unwrap_or_else(|| "cancelled".to_owned()),
                    ))
                }
            }
        })
    }
}

/// Records one completed tool dispatch into `recorder`.
pub(crate) fn record_tool_outcome(
    recorder: &Arc<Mutex<ReplayRecorder>>,
    call: &StoredToolCall,
    args: &Value,
    risk: ToolRiskTier,
    result: &BistreResult<ToolExecutionOutput>,
    cancelled: bool,
) {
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
                    summary: out.summary.clone(),
                    output_text: out.output_text.clone(),
                    diff_text: out.diff_text.clone(),
                    checkpoint_id: out.checkpoint_id.clone(),
                    duration_ms: out.duration_ms,
                    media_attachments: out.media_attachments.clone(),
                    untrusted_source,
                    untrusted_max_bytes,
                    already_framed,
                }
            } else {
                RecordedToolOutcome::FailedOutput {
                    summary: out.summary.clone(),
                    output_text: out.output_text.clone(),
                    duration_ms: out.duration_ms,
                    untrusted_source,
                    untrusted_max_bytes,
                    already_framed,
                }
            }
        }
        Err(err) if cancelled => RecordedToolOutcome::Cancelled {
            indeterminate: !matches!(risk, ToolRiskTier::Tier0ReadOnly),
            detail: err.detail_code.clone(),
        },
        Err(err) => RecordedToolOutcome::Error {
            diagnostic_key: err.key,
            detail_code: err.detail_code.clone(),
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

/// Records one live provider wire exchange into `recorder`.
pub(crate) fn record_wire_exchange(
    recorder: &Arc<Mutex<ReplayRecorder>>,
    request_id: &str,
    fingerprint: RequestFingerprint,
    http_status: u16,
    frames: Vec<RecordedWireFrame>,
    terminal: ExchangeTerminal,
) {
    let dialect = fingerprint.dialect;
    let model = fingerprint.model.clone();
    lock_or_recover(recorder, "replay_recorder").push_exchange(RecordedProviderExchange {
        exchange_index: 0,
        request_id: request_id.to_owned(),
        dialect,
        model,
        request_fingerprint: fingerprint,
        http_status,
        response_headers: Vec::new(),
        frames,
        terminal,
    });
}
