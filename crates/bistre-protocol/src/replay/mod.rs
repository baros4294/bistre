//! Pure DAG-native deterministic record-and-replay fixture types and recorder.
//!
//! Captures provider wire frames (SSE and plain-JSON fallback) alongside tool execution
//! outcomes as BLAKE3 content-addressed bundles anchored to Bistre's DAG lineage so any
//! agent run can be replayed offline in milliseconds with zero network I/O.

pub mod canonical;
mod canonical_ser;
pub mod cursor;
mod de;
#[cfg(test)]
mod tests;

use serde::{Deserialize, Serialize};

use crate::{
    BistreResult, DiagnosticKey, NodeRole, ProviderDialect, StoredAttachment, ToolRiskTier,
};

pub use canonical::{
    REPLAY_BUNDLE_DOMAIN_TAG, REPLAY_REQUEST_DOMAIN_TAG, canonicalize_json_value,
    compute_bundle_content_hash, compute_request_fingerprint, digest_canonical_json,
    digest_canonical_json_bytes, digest_canonical_json_slice, verify_bundle_integrity,
};
pub use cursor::{
    ProviderExchangeQuery, ReplayCursor, ReplayDiagnostic, ReplayFault, ReplayedProviderTurn,
    ToolExecutionQuery,
};

/// Current schema version for serialized [`ReplayBundle`] fixtures.
pub const REPLAY_BUNDLE_SCHEMA_VERSION: u32 = 1;

/// DAG lineage anchor tying a replay fixture bundle to its originating thread, run, and nodes.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReplayLineage {
    pub thread_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub root_node_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_node_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub run_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    /// Ordered DAG node identifiers (legacy UUIDs or 64-char BLAKE3 `NodeId` digests).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub dag_node_ids: Vec<String>,
}

/// Canonical, credential-free BLAKE3 fingerprint of a provider stream request.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RequestFingerprint {
    /// 64-character lowercase hex BLAKE3 digest over all canonical request fields.
    pub digest: String,
    pub dialect: ProviderDialect,
    pub model: String,
    pub system_prompt_hash: String,
    pub history_hash: String,
    pub tools_hash: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub previous_server_id: Option<String>,
    pub message_count: u32,
}

/// One ordered raw SSE or plain-JSON wire frame captured from a provider response.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RecordedWireFrame {
    pub index: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub event: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    pub data: String,
    /// True when the provider returned a single non-streaming JSON body instead of SSE frames.
    #[serde(default)]
    pub is_plain_json: bool,
}

/// Explicit terminal boundary marker for a recorded provider wire exchange.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ExchangeTerminal {
    /// Stream reached a normal terminal frame or clean EOF.
    Completed,
    /// Cooperative cancellation triggered before or at `at_frame`.
    Cancelled {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        at_frame: Option<u32>,
    },
    /// Connection dropped mid-stream at `at_frame` without a terminal frame.
    MidStreamEof { at_frame: u32 },
    /// Transport or protocol stream error occurred at `at_frame`.
    StreamError {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        at_frame: Option<u32>,
        diagnostic_key: DiagnosticKey,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        detail_code: Option<String>,
        #[serde(default)]
        retryable: bool,
    },
    /// Non-2xx HTTP status returned before streaming began.
    HttpError {
        status: u16,
        diagnostic_key: DiagnosticKey,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        detail_code: Option<String>,
        #[serde(default)]
        body: String,
    },
}

/// One recorded provider HTTP/SSE exchange.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RecordedProviderExchange {
    pub exchange_index: u32,
    pub request_id: String,
    pub dialect: ProviderDialect,
    pub model: String,
    pub request_fingerprint: RequestFingerprint,
    pub http_status: u16,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub response_headers: Vec<(String, String)>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub frames: Vec<RecordedWireFrame>,
    pub terminal: ExchangeTerminal,
}

/// Recorded outcome of one tool invocation, preserving untrusted framing metadata.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum RecordedToolOutcome {
    /// Tool returned `Ok(ToolExecutionOutput)` with `ok == true`.
    Succeeded {
        summary: String,
        output_text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        diff_text: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        checkpoint_id: Option<String>,
        #[serde(default)]
        duration_ms: i64,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        media_attachments: Vec<StoredAttachment>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        untrusted_source: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        untrusted_max_bytes: Option<usize>,
        #[serde(default)]
        already_framed: bool,
    },
    /// Tool returned `Ok(ToolExecutionOutput)` with `ok == false`.
    FailedOutput {
        summary: String,
        output_text: String,
        #[serde(default)]
        duration_ms: i64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        untrusted_source: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        untrusted_max_bytes: Option<usize>,
        #[serde(default)]
        already_framed: bool,
    },
    /// Tool dispatch returned a structured `Err(BistreError)`.
    Error {
        diagnostic_key: DiagnosticKey,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        detail_code: Option<String>,
    },
    /// Tool execution was cancelled mid-flight, optionally leaving an indeterminate side effect.
    Cancelled {
        #[serde(default)]
        indeterminate: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        detail: Option<String>,
    },
}

/// One recorded tool call and its normalized outcome.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RecordedToolExecution {
    pub execution_index: u32,
    pub tool_name: String,
    pub call_id: String,
    /// 64-character lowercase hex BLAKE3 digest of the canonically sorted JSON arguments.
    pub arguments_digest: String,
    pub risk_tier: ToolRiskTier,
    pub outcome: RecordedToolOutcome,
}

/// Self-verifying BLAKE3 content-addressed replay bundle anchored to DAG lineage.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReplayBundle {
    pub schema_version: u32,
    pub bundle_id: String,
    pub lineage: ReplayLineage,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub exchanges: Vec<RecordedProviderExchange>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tool_executions: Vec<RecordedToolExecution>,
    /// 64-character lowercase hex BLAKE3 digest sealing all fields above.
    pub content_hash: String,
}

impl ReplayBundle {
    /// Computes and writes the canonical BLAKE3 `content_hash` for this bundle.
    pub fn seal(mut self) -> BistreResult<Self> {
        self.schema_version = REPLAY_BUNDLE_SCHEMA_VERSION;
        self.content_hash = compute_bundle_content_hash(&self)?;
        Ok(self)
    }

    /// Verifies `schema_version` and recomputes the BLAKE3 digest, failing loudly on mismatch.
    pub fn verify_integrity(&self) -> BistreResult<()> {
        verify_bundle_integrity(self)
    }

    /// Serializes this verified bundle to pretty JSON after checking integrity.
    pub fn to_verified_json(&self) -> BistreResult<String> {
        self.verify_integrity()?;
        let compact = serde_json::to_vec(self).map_err(|_| {
            crate::BistreError::with_detail(DiagnosticKey::InternalError, "replay_bundle_encode")
        })?;
        Ok(crate::indent_compact_json(&compact))
    }

    /// Parses a JSON fixture and immediately verifies its BLAKE3 content hash.
    pub fn from_verified_json(raw: &str) -> BistreResult<Self> {
        let bundle: Self = serde_json::from_str(raw).map_err(|_| {
            crate::BistreError::with_detail(DiagnosticKey::InvalidInput, "replay_bundle_decode")
        })?;
        bundle.verify_integrity()?;
        Ok(bundle)
    }
}

/// Ordered in-memory recorder that captures provider exchanges and tool executions into a
/// sealed [`ReplayBundle`].
#[derive(Debug, Clone)]
pub struct ReplayRecorder {
    bundle_id: String,
    lineage: ReplayLineage,
    exchanges: Vec<RecordedProviderExchange>,
    tool_executions: Vec<RecordedToolExecution>,
}

impl ReplayRecorder {
    #[must_use]
    pub fn new(bundle_id: impl Into<String>, lineage: ReplayLineage) -> Self {
        Self {
            bundle_id: bundle_id.into(),
            lineage,
            exchanges: Vec::new(),
            tool_executions: Vec::new(),
        }
    }

    /// Appends a DAG node identifier to the bundle lineage if not already present.
    pub fn record_dag_node(&mut self, node_id: impl Into<String>) {
        let id = node_id.into();
        if !id.is_empty() && !self.lineage.dag_node_ids.iter().any(|n| n == &id) {
            self.lineage.dag_node_ids.push(id);
        }
    }

    /// Records one completed or failed provider exchange, assigning its sequential `exchange_index`.
    pub fn push_exchange(&mut self, mut exchange: RecordedProviderExchange) -> u32 {
        let idx = u32::try_from(self.exchanges.len()).unwrap_or(u32::MAX);
        exchange.exchange_index = idx;
        for (i, frame) in exchange.frames.iter_mut().enumerate() {
            frame.index = u32::try_from(i).unwrap_or(u32::MAX);
        }
        self.exchanges.push(exchange);
        idx
    }

    /// Records one tool execution outcome, assigning its sequential `execution_index`.
    pub fn push_tool_execution(&mut self, mut execution: RecordedToolExecution) -> u32 {
        let idx = u32::try_from(self.tool_executions.len()).unwrap_or(u32::MAX);
        execution.execution_index = idx;
        self.tool_executions.push(execution);
        idx
    }

    #[must_use]
    pub fn exchange_count(&self) -> usize {
        self.exchanges.len()
    }

    #[must_use]
    pub fn tool_execution_count(&self) -> usize {
        self.tool_executions.len()
    }

    /// Builds and seals a BLAKE3-verified [`ReplayBundle`] from all recorded events.
    pub fn seal(self) -> BistreResult<ReplayBundle> {
        ReplayBundle {
            schema_version: REPLAY_BUNDLE_SCHEMA_VERSION,
            bundle_id: self.bundle_id,
            lineage: self.lineage,
            exchanges: self.exchanges,
            tool_executions: self.tool_executions,
            content_hash: String::new(),
        }
        .seal()
    }
}

/// Convenience helper for building a [`RequestFingerprint`] from borrowed `(NodeRole, &str)` pairs.
#[must_use]
pub fn fingerprint_request(
    dialect: ProviderDialect,
    model: &str,
    system_prompt: &str,
    history: &[(NodeRole, &str)],
    tools_hash: &str,
    previous_server_id: Option<&str>,
) -> RequestFingerprint {
    compute_request_fingerprint(
        dialect,
        model,
        system_prompt,
        history,
        tools_hash,
        previous_server_id,
    )
}
