//! Deterministic replay cursor and fault-injection state machine.
//!
//! Strictly advances through recorded provider exchanges and tool executions, failing
//! loudly with structured [`ReplayDiagnostic`] errors on any divergence, tampering,
//! out-of-order call, or unexpected extra call (zero silent fallbacks).

use core::fmt;
use serde::{Deserialize, Serialize};

use crate::{BistreError, DiagnosticKey, ProviderDialect};

use super::{
    ExchangeTerminal, RecordedProviderExchange, RecordedToolExecution, RecordedToolOutcome,
    RecordedWireFrame, ReplayBundle, RequestFingerprint,
};

/// Structured failure emitted by [`ReplayCursor`] on integrity or sequence divergence.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ReplayDiagnostic {
    IntegrityFailed {
        detail: String,
    },
    UnexpectedProviderCall {
        exchange_index: u32,
        dialect: ProviderDialect,
        model: String,
    },
    ProviderRequestMismatch {
        exchange_index: u32,
        field: String,
        expected: String,
        actual: String,
    },
    UnexpectedToolCall {
        execution_index: u32,
        tool_name: String,
        call_id: String,
    },
    ToolExecutionMismatch {
        execution_index: u32,
        field: String,
        expected: String,
        actual: String,
    },
    UnconsumedEntries {
        remaining_exchanges: usize,
        remaining_tools: usize,
    },
}

impl ReplayDiagnostic {
    #[must_use]
    pub fn into_bistre_error(self) -> BistreError {
        let key = match self {
            Self::IntegrityFailed { .. } => DiagnosticKey::CryptoSignatureInvalid,
            _ => DiagnosticKey::InvalidInput,
        };
        BistreError::with_detail(key, self.to_string())
    }
}

impl From<ReplayDiagnostic> for BistreError {
    fn from(diag: ReplayDiagnostic) -> Self {
        diag.into_bistre_error()
    }
}

impl fmt::Display for ReplayDiagnostic {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::IntegrityFailed { detail } => {
                write!(f, "replay_integrity_failed:{detail}")
            }
            Self::UnexpectedProviderCall {
                exchange_index,
                dialect,
                model,
            } => write!(
                f,
                "replay_unexpected_provider_call:index={exchange_index},dialect={},model={model}",
                dialect.as_str()
            ),
            Self::ProviderRequestMismatch {
                exchange_index,
                field,
                expected,
                actual,
            } => write!(
                f,
                "replay_provider_mismatch:index={exchange_index},field={field},expected={expected},actual={actual}"
            ),
            Self::UnexpectedToolCall {
                execution_index,
                tool_name,
                call_id,
            } => write!(
                f,
                "replay_unexpected_tool_call:index={execution_index},tool={tool_name},call_id={call_id}"
            ),
            Self::ToolExecutionMismatch {
                execution_index,
                field,
                expected,
                actual,
            } => write!(
                f,
                "replay_tool_mismatch:index={execution_index},field={field},expected={expected},actual={actual}"
            ),
            Self::UnconsumedEntries {
                remaining_exchanges,
                remaining_tools,
            } => write!(
                f,
                "replay_unconsumed_entries:exchanges={remaining_exchanges},tools={remaining_tools}"
            ),
        }
    }
}

impl std::error::Error for ReplayDiagnostic {}

/// Deterministic fault injection rule applied at an exact exchange/frame or tool index.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ReplayFault {
    CancelStreamAtFrame {
        exchange_index: u32,
        at_frame: u32,
    },
    EofStreamAtFrame {
        exchange_index: u32,
        at_frame: u32,
    },
    StreamErrorAtFrame {
        exchange_index: u32,
        at_frame: u32,
        diagnostic_key: DiagnosticKey,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        detail_code: Option<String>,
        #[serde(default)]
        retryable: bool,
    },
    CancelTool {
        execution_index: u32,
        indeterminate: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        detail: Option<String>,
    },
}

/// Incoming provider request checked against the next recorded exchange.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProviderExchangeQuery {
    pub dialect: ProviderDialect,
    pub model: String,
    pub fingerprint: RequestFingerprint,
}

/// Incoming tool invocation checked against the next recorded tool execution.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToolExecutionQuery {
    pub tool_name: String,
    pub call_id: String,
    pub arguments_digest: String,
}

/// Resolved provider exchange ready to feed into the wire parser after applying any faults.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReplayedProviderTurn {
    pub exchange_index: u32,
    pub dialect: ProviderDialect,
    pub model: String,
    pub http_status: u16,
    pub response_headers: Vec<(String, String)>,
    pub frames: Vec<RecordedWireFrame>,
    pub terminal: ExchangeTerminal,
}

/// Strict deterministic replay state machine backed by a verified [`ReplayBundle`].
#[derive(Debug, Clone)]
pub struct ReplayCursor {
    bundle: ReplayBundle,
    exchange_pos: usize,
    tool_pos: usize,
    faults: Vec<ReplayFault>,
    strict_fingerprint: bool,
}

impl ReplayCursor {
    /// Verifies the bundle's BLAKE3 content hash and constructs a strict replay cursor.
    pub fn new(bundle: ReplayBundle) -> Result<Self, ReplayDiagnostic> {
        bundle
            .verify_integrity()
            .map_err(|err| ReplayDiagnostic::IntegrityFailed {
                detail: err.to_string(),
            })?;
        Ok(Self {
            bundle,
            exchange_pos: 0,
            tool_pos: 0,
            faults: Vec::new(),
            strict_fingerprint: true,
        })
    }

    /// Configures whether the full request fingerprint digest is enforced (default `true`).
    #[must_use]
    pub const fn with_strict_fingerprint(mut self, strict: bool) -> Self {
        self.strict_fingerprint = strict;
        self
    }

    /// Registers a deterministic fault injection rule at an exact frame or tool index.
    #[must_use]
    pub fn with_fault(mut self, fault: ReplayFault) -> Self {
        self.faults.push(fault);
        self
    }

    #[must_use]
    pub fn bundle(&self) -> &ReplayBundle {
        &self.bundle
    }

    #[must_use]
    pub fn remaining_exchanges(&self) -> usize {
        self.bundle
            .exchanges
            .len()
            .saturating_sub(self.exchange_pos)
    }

    #[must_use]
    pub fn remaining_tools(&self) -> usize {
        self.bundle
            .tool_executions
            .len()
            .saturating_sub(self.tool_pos)
    }

    /// Strictly advances to the next recorded provider exchange and validates the query.
    pub fn next_provider_exchange(
        &mut self,
        query: &ProviderExchangeQuery,
    ) -> Result<ReplayedProviderTurn, ReplayDiagnostic> {
        let idx = u32::try_from(self.exchange_pos).unwrap_or(u32::MAX);
        let Some(recorded) = self.bundle.exchanges.get(self.exchange_pos) else {
            return Err(ReplayDiagnostic::UnexpectedProviderCall {
                exchange_index: idx,
                dialect: query.dialect,
                model: query.model.clone(),
            });
        };
        self.validate_provider_query(idx, recorded, query)?;
        self.exchange_pos = self.exchange_pos.saturating_add(1);
        Ok(self.apply_exchange_faults(idx, recorded))
    }

    fn validate_provider_query(
        &self,
        idx: u32,
        recorded: &RecordedProviderExchange,
        query: &ProviderExchangeQuery,
    ) -> Result<(), ReplayDiagnostic> {
        if recorded.dialect != query.dialect {
            return Err(ReplayDiagnostic::ProviderRequestMismatch {
                exchange_index: idx,
                field: "dialect".to_owned(),
                expected: recorded.dialect.as_str().to_owned(),
                actual: query.dialect.as_str().to_owned(),
            });
        }
        if recorded.model != query.model {
            return Err(ReplayDiagnostic::ProviderRequestMismatch {
                exchange_index: idx,
                field: "model".to_owned(),
                expected: recorded.model.clone(),
                actual: query.model.clone(),
            });
        }
        if self.strict_fingerprint
            && recorded.request_fingerprint.digest != query.fingerprint.digest
        {
            return Err(ReplayDiagnostic::ProviderRequestMismatch {
                exchange_index: idx,
                field: "request_fingerprint".to_owned(),
                expected: recorded.request_fingerprint.digest.clone(),
                actual: query.fingerprint.digest.clone(),
            });
        }
        Ok(())
    }

    fn apply_exchange_faults(
        &self,
        idx: u32,
        recorded: &RecordedProviderExchange,
    ) -> ReplayedProviderTurn {
        let mut frames = recorded.frames.clone();
        let mut terminal = recorded.terminal.clone();
        for fault in &self.faults {
            match fault {
                ReplayFault::CancelStreamAtFrame {
                    exchange_index,
                    at_frame,
                } if *exchange_index == idx => {
                    let cut = usize::try_from(*at_frame).unwrap_or(usize::MAX);
                    frames.truncate(cut);
                    terminal = ExchangeTerminal::Cancelled {
                        at_frame: Some(*at_frame),
                    };
                }
                ReplayFault::EofStreamAtFrame {
                    exchange_index,
                    at_frame,
                } if *exchange_index == idx => {
                    let cut = usize::try_from(*at_frame).unwrap_or(usize::MAX);
                    frames.truncate(cut);
                    terminal = ExchangeTerminal::MidStreamEof {
                        at_frame: *at_frame,
                    };
                }
                ReplayFault::StreamErrorAtFrame {
                    exchange_index,
                    at_frame,
                    diagnostic_key,
                    detail_code,
                    retryable,
                } if *exchange_index == idx => {
                    let cut = usize::try_from(*at_frame).unwrap_or(usize::MAX);
                    frames.truncate(cut);
                    terminal = ExchangeTerminal::StreamError {
                        at_frame: Some(*at_frame),
                        diagnostic_key: *diagnostic_key,
                        detail_code: detail_code.clone(),
                        retryable: *retryable,
                    };
                }
                _ => {}
            }
        }
        ReplayedProviderTurn {
            exchange_index: idx,
            dialect: recorded.dialect,
            model: recorded.model.clone(),
            http_status: recorded.http_status,
            response_headers: recorded.response_headers.clone(),
            frames,
            terminal,
        }
    }

    /// Strictly advances to the next recorded tool execution and validates tool name, call ID,
    /// and canonical argument digest.
    pub fn next_tool_execution(
        &mut self,
        query: &ToolExecutionQuery,
    ) -> Result<RecordedToolOutcome, ReplayDiagnostic> {
        let idx = u32::try_from(self.tool_pos).unwrap_or(u32::MAX);
        let Some(recorded) = self.bundle.tool_executions.get(self.tool_pos) else {
            return Err(ReplayDiagnostic::UnexpectedToolCall {
                execution_index: idx,
                tool_name: query.tool_name.clone(),
                call_id: query.call_id.clone(),
            });
        };
        validate_tool_query(idx, recorded, query)?;
        self.tool_pos = self.tool_pos.saturating_add(1);
        for fault in &self.faults {
            if let ReplayFault::CancelTool {
                execution_index,
                indeterminate,
                detail,
            } = fault
                && *execution_index == idx
            {
                return Ok(RecordedToolOutcome::Cancelled {
                    indeterminate: *indeterminate,
                    detail: detail.clone(),
                });
            }
        }
        Ok(recorded.outcome.clone())
    }

    /// Verifies every recorded provider exchange and tool execution was consumed.
    pub fn assert_exhausted(&self) -> Result<(), ReplayDiagnostic> {
        let remaining_exchanges = self.remaining_exchanges();
        let remaining_tools = self.remaining_tools();
        if remaining_exchanges > 0 || remaining_tools > 0 {
            return Err(ReplayDiagnostic::UnconsumedEntries {
                remaining_exchanges,
                remaining_tools,
            });
        }
        Ok(())
    }
}

fn validate_tool_query(
    idx: u32,
    recorded: &RecordedToolExecution,
    query: &ToolExecutionQuery,
) -> Result<(), ReplayDiagnostic> {
    if recorded.tool_name != query.tool_name {
        return Err(ReplayDiagnostic::ToolExecutionMismatch {
            execution_index: idx,
            field: "tool_name".to_owned(),
            expected: recorded.tool_name.clone(),
            actual: query.tool_name.clone(),
        });
    }
    if !recorded.call_id.is_empty() && recorded.call_id != query.call_id {
        return Err(ReplayDiagnostic::ToolExecutionMismatch {
            execution_index: idx,
            field: "call_id".to_owned(),
            expected: recorded.call_id.clone(),
            actual: query.call_id.clone(),
        });
    }
    if recorded.arguments_digest != query.arguments_digest {
        return Err(ReplayDiagnostic::ToolExecutionMismatch {
            execution_index: idx,
            field: "arguments_digest".to_owned(),
            expected: recorded.arguments_digest.clone(),
            actual: query.arguments_digest.clone(),
        });
    }
    Ok(())
}
