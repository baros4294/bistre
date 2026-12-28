//! Thin wire-level record-and-replay driver bridging `bistre-protocol::replay` into
//! `bistre-core`'s real SSE framer, dialect wire parser, idle tracker, and tool dispatch boundary.

use crate::providers::AtomicStopSignal;
use std::collections::HashSet;
use std::sync::{Arc, Mutex};

use bistre_protocol::replay::{
    ExchangeTerminal, ProviderExchangeQuery, RecordedToolOutcome, RecordedWireFrame, ReplayBundle,
    ReplayCursor, ReplayedProviderTurn, RequestFingerprint, ToolExecutionQuery,
    digest_canonical_json, digest_canonical_json_slice, fingerprint_request,
};
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, NodeRecord, ProviderDialect, ReasoningEffort,
    ToolRiskTier, lock_or_recover,
};
use serde_json::Value;

use crate::BoxFuture;
use crate::engine::run_machine::{ProviderStreamRequest, ProviderStreamTransport};
use crate::providers::idle_timeout::StreamIdleTracker;
use crate::replay_policy::StoredToolCall;
use crate::sse::SseFramer;
use crate::tools::{OutputTrustPolicy, ToolExecutionOutput};
use crate::wire_stream::{ResponseFraming, StreamDisposition, StreamOutcome, StreamState};

pub(crate) use super::wire_tap::record_tool_outcome;

/// Injectable tool execution seam for deterministic offline replay.
pub trait ToolExecutionTransport: Send + Sync {
    fn execute_tool<'a>(
        &'a self,
        call: &'a StoredToolCall,
        args: &'a Value,
        risk: ToolRiskTier,
        cancel_flag: &'a AtomicStopSignal,
    ) -> BoxFuture<'a, BistreResult<ToolExecutionOutput>>;
}

/// Computes the canonical [`RequestFingerprint`] for a [`NodeRecord`] history slice and
/// canonical `tools_hash`.
#[must_use]
pub fn fingerprint_history_request(
    dialect: ProviderDialect,
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    tools_hash: &str,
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
        tools_hash,
        previous_server_id,
    )
}

/// Deterministic offline replay driver implementing both [`ProviderStreamTransport`] and
/// [`ToolExecutionTransport`] against a BLAKE3-verified [`ReplayCursor`].
#[derive(Clone)]
pub struct WireReplayDriver {
    cursor: Arc<Mutex<ReplayCursor>>,
    observed_idle_phases: Arc<Mutex<Vec<&'static str>>>,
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
            observed_idle_phases: Arc::new(Mutex::new(Vec::new())),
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

    /// Returns the distinct [`StreamIdleTracker`] phases observed across replayed frames.
    #[must_use]
    pub fn observed_idle_phases(&self) -> Vec<&'static str> {
        lock_or_recover(&self.observed_idle_phases, "wire_replay_idle_phases").clone()
    }

    /// Fails loudly if any recorded provider exchanges or tool executions were not consumed.
    pub fn assert_exhausted(&self) -> BistreResult<()> {
        lock_or_recover(&self.cursor, "wire_replay_cursor")
            .assert_exhausted()
            .map_err(BistreError::from)
    }
}

fn encode_sse_frame_bytes(frame: &RecordedWireFrame) -> Vec<u8> {
    let mut buf = Vec::with_capacity(frame.data.len().saturating_add(64));
    if let Some(ref ev) = frame.event {
        buf.extend_from_slice(b"event: ");
        buf.extend_from_slice(ev.as_bytes());
        buf.push(b'\n');
    }
    if let Some(ref id) = frame.id {
        buf.extend_from_slice(b"id: ");
        buf.extend_from_slice(id.as_bytes());
        buf.push(b'\n');
    }
    for line in frame.data.split('\n') {
        buf.extend_from_slice(b"data: ");
        buf.extend_from_slice(line.as_bytes());
        buf.push(b'\n');
    }
    buf.push(b'\n');
    buf
}

fn record_phase_transition(phases: &mut Vec<&'static str>, phase: &'static str) {
    if phases.last().copied() != Some(phase) {
        phases.push(phase);
    }
}

/// Feeds a [`ReplayedProviderTurn`] through Bistre's real `SseFramer`, `StreamIdleTracker`,
/// `StreamState`, and `long_decode::finish_stream` with zero network I/O.
pub fn replay_turn_through_wire_parser(turn: &ReplayedProviderTurn) -> BistreResult<StreamOutcome> {
    let mut noop_delta = |_: &str| {};
    let mut noop_thinking = |_: &str| {};
    let mut phases = Vec::new();
    replay_turn_with_pipeline(
        turn,
        None,
        &ReasoningEffort::default(),
        &mut noop_delta,
        &mut noop_thinking,
        &mut phases,
    )
}

fn replay_turn_with_pipeline(
    turn: &ReplayedProviderTurn,
    allowed_tool_names: Option<HashSet<String>>,
    effort: &ReasoningEffort,
    mut on_delta: &mut (dyn FnMut(&str) + Send),
    mut on_thinking: &mut (dyn FnMut(&str) + Send),
    observed_phases: &mut Vec<&'static str>,
) -> BistreResult<StreamOutcome> {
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
            retry_meta: Some(bistre_protocol::HttpRetryMeta {
                status: *status,
                transient: matches!(*status, 408 | 429 | 500..=599),
                retry_after_ms: None,
                reason: None,
            }),
        });
    }

    let mut state = StreamState::for_dialect(turn.dialect);
    state.out.dispatched = true;
    state.allowed_tool_names = allowed_tool_names;
    let mut idle_tracker = StreamIdleTracker::for_effort(effort, tokio::time::Instant::now());
    record_phase_transition(observed_phases, idle_tracker.phase().as_str());
    let mut framer = SseFramer::new();

    for frame in &turn.frames {
        let wire_bytes = if frame.is_plain_json {
            state.out.response_framing = ResponseFraming::PlainJson;
            frame.data.as_bytes().to_vec()
        } else {
            encode_sse_frame_bytes(frame)
        };
        for parsed in framer.push_frames(&wire_bytes)? {
            let before = state.semantic_delta_count;
            state.handle_frame(turn.dialect, &parsed, &mut on_delta, &mut on_thinking);
            idle_tracker.observe_frame(&state, before);
            record_phase_transition(observed_phases, idle_tracker.phase().as_str());
        }
        if state.terminal.is_hard() {
            break;
        }
    }

    for parsed in framer.finish_frames() {
        let before = state.semantic_delta_count;
        state.handle_frame(turn.dialect, &parsed, &mut on_delta, &mut on_thinking);
        idle_tracker.observe_frame(&state, before);
        record_phase_transition(observed_phases, idle_tracker.phase().as_str());
    }

    let tail = state.text_norm.finish();
    if !tail.is_empty() {
        state.out.full_text.push_str(&tail);
        on_delta(&tail);
    }

    apply_turn_terminal(turn, &mut state)?;
    crate::long_decode::finish_stream(turn.dialect, &mut state)?;
    Ok(state.out)
}

fn apply_turn_terminal(turn: &ReplayedProviderTurn, state: &mut StreamState) -> BistreResult<()> {
    match &turn.terminal {
        ExchangeTerminal::Completed | ExchangeTerminal::HttpError { .. } => Ok(()),
        ExchangeTerminal::Cancelled { .. } => {
            state.out.disposition = StreamDisposition::Cancelled;
            Ok(())
        }
        ExchangeTerminal::MidStreamEof { .. } => {
            state.out.disposition = StreamDisposition::Interrupted;
            Ok(())
        }
        ExchangeTerminal::StreamError {
            diagnostic_key,
            detail_code,
            retryable,
            ..
        } => {
            if state.can_safely_retry() {
                let key = if *retryable {
                    DiagnosticKey::ProviderStreamInterrupted
                } else {
                    *diagnostic_key
                };
                return Err(BistreError {
                    key,
                    detail_code: detail_code.clone(),
                    retry_meta: None,
                });
            }
            state.out.disposition = StreamDisposition::Interrupted;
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
            let mut noop_delta = |_: &str| {};
            let mut noop_thinking = |_: &str| {};
            self.stream_turn_with_callbacks(request, &mut noop_delta, &mut noop_thinking)
                .await
        })
    }

    fn stream_turn_with_callbacks<'a>(
        &'a self,
        request: &'a ProviderStreamRequest,
        on_delta: &'a mut (dyn FnMut(&str) + Send),
        on_thinking: &'a mut (dyn FnMut(&str) + Send),
    ) -> BoxFuture<'a, BistreResult<StreamOutcome>> {
        Box::pin(async move {
            let tools_hash = digest_canonical_json_slice(&request.tools_wire);
            let allowed_tool_names = extract_replay_allowed_tool_names(&request.tools_wire);
            let query = ProviderExchangeQuery {
                dialect: request.dialect,
                model: request.model.clone(),
                fingerprint: fingerprint_history_request(
                    request.dialect,
                    &request.model,
                    &request.system_prompt,
                    &request.history,
                    &tools_hash,
                    request.previous_server_id.as_deref(),
                ),
            };
            let turn = lock_or_recover(&self.cursor, "wire_replay_cursor")
                .next_provider_exchange(&query)
                .map_err(BistreError::from)?;
            let mut phases = Vec::new();
            let result = replay_turn_with_pipeline(
                &turn,
                allowed_tool_names,
                &request.reasoning_effort,
                on_delta,
                on_thinking,
                &mut phases,
            );
            let mut recorded =
                lock_or_recover(&self.observed_idle_phases, "wire_replay_idle_phases");
            for phase in phases {
                record_phase_transition(&mut recorded, phase);
            }
            result
        })
    }
}

fn extract_replay_allowed_tool_names(tools: &[Value]) -> Option<HashSet<String>> {
    let mut names = HashSet::new();
    for entry in tools {
        if let Some(name) = entry
            .get("name")
            .or_else(|| entry.pointer("/function/name"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        {
            names.insert(name.to_owned());
        }
    }
    (!names.is_empty()).then_some(names)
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
        cancel_flag: &'a AtomicStopSignal,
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
                    retry_meta: None,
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
