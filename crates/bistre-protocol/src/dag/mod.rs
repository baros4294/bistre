//! Pure, storage-independent Content-Addressed Node DAG primitive.
//!
//! Unifies conversational turns, subagent transcripts, plans, diffs, tool calls,
//! artifacts, session metadata, and branch folds into one canonical data structure.

pub mod encoding;
pub mod fold;
#[cfg(test)]
mod fold_tests;
pub mod graph;
pub mod migrate;
pub mod replay;
#[cfg(test)]
mod tests;

use core::fmt;
use serde::{Deserialize, Serialize};

use crate::{BistreError, BistreResult, DiagnosticKey, NodeRole, ToolRiskTier};

pub use encoding::{compute_node_id, decode_hex_bytes, encode_canonical_payload, encode_hex_bytes};
pub use fold::{
    DEFAULT_FOLD_SUMMARY_CHARS, FoldBranchRequest, FoldBudget, FoldOutcome, FoldPlan,
    build_branch_fold_node, default_dag_node_tokens, deterministic_fold_summary,
    fold_branch_in_dag, partition_dag_turn_groups, plan_branch_fold, truncate_summary_chars,
};
pub use graph::InMemoryDag;
pub use replay::{
    LegacyFoldSpanInput, dag_node_to_record, fold_legacy_span_in_dag, project_dag_nodes_to_records,
    project_dag_ref_records, project_folded_context, unfold_branch,
};

/// Content-addressed 64-character lowercase hex BLAKE3 digest identifying a [`DagNode`].
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct NodeId(String);

impl NodeId {
    /// Parses and validates a 64-character lowercase hex BLAKE3 digest.
    pub fn parse(raw: &str) -> BistreResult<Self> {
        let valid = raw.len() == 64 && raw.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'));
        if !valid {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "invalid_node_id",
            ));
        }
        Ok(Self(raw.to_owned()))
    }

    /// Constructs a [`NodeId`] directly from a computed BLAKE3 hash.
    #[must_use]
    pub fn from_hash(hash: blake3::Hash) -> Self {
        Self(hash.to_hex().to_string())
    }

    /// Returns the 64-character lowercase hex string slice.
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for NodeId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl AsRef<str> for NodeId {
    fn as_ref(&self) -> &str {
        &self.0
    }
}

/// Discriminator for the canonical unified Node DAG payload variants.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NodeKind {
    Message,
    Plan,
    Diff,
    ToolCall,
    Artifact,
    SessionMeta,
    BranchFold,
    #[serde(other)]
    Unknown,
}

impl NodeKind {
    /// Stable `snake_case` identifier persisted in SQLite and canonical hash inputs.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Message => "message",
            Self::Plan => "plan",
            Self::Diff => "diff",
            Self::ToolCall => "tool_call",
            Self::Artifact => "artifact",
            Self::SessionMeta => "session_meta",
            Self::BranchFold => "branch_fold",
            Self::Unknown => "unknown",
        }
    }

    /// Parses a persisted `snake_case` kind string, mapping unrecognized values to `Unknown`.
    #[must_use]
    pub fn parse(raw: &str) -> Self {
        match raw {
            "message" => Self::Message,
            "plan" => Self::Plan,
            "diff" => Self::Diff,
            "tool_call" => Self::ToolCall,
            "artifact" => Self::Artifact,
            "session_meta" => Self::SessionMeta,
            "branch_fold" => Self::BranchFold,
            _ => Self::Unknown,
        }
    }
}

/// Scope of a unified [`NodePayload::Plan`] node (goals, checklists, or custom plans).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PlanScope {
    Goal,
    Todos,
    #[serde(other)]
    Custom,
}

/// Typed payload carried by a canonical [`DagNode`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum NodePayload {
    Message {
        role: NodeRole,
        content: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        provider_meta_json: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        sub_run_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        legacy_node_id: Option<String>,
    },
    Plan {
        scope: PlanScope,
        title: String,
        status: String,
        body_json: String,
    },
    Diff {
        file_path: String,
        before_blake3: String,
        after_blake3: String,
        pre_image_hex: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        run_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        legacy_checkpoint_id: Option<String>,
    },
    ToolCall {
        run_id: String,
        step_index: u32,
        tool_name: String,
        risk_tier: ToolRiskTier,
        idempotency_key: String,
        status: String,
        input_json: String,
        output_json: String,
        duration_ms: i64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        completed_at_ms: Option<i64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        legacy_step_id: Option<String>,
    },
    Artifact {
        artifact_kind: String,
        filename: String,
        mime_type: String,
        byte_len: u64,
        sha256: String,
        storage_rel_path: String,
        extracted_text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        legacy_attachment_id: Option<String>,
    },
    SessionMeta {
        key: String,
        value: String,
    },
    BranchFold {
        summary: String,
        folded_branch_head: NodeId,
        folded_count: u32,
    },
}

impl NodePayload {
    /// Returns the matching [`NodeKind`] discriminator for this payload.
    #[must_use]
    pub const fn kind(&self) -> NodeKind {
        match self {
            Self::Message { .. } => NodeKind::Message,
            Self::Plan { .. } => NodeKind::Plan,
            Self::Diff { .. } => NodeKind::Diff,
            Self::ToolCall { .. } => NodeKind::ToolCall,
            Self::Artifact { .. } => NodeKind::Artifact,
            Self::SessionMeta { .. } => NodeKind::SessionMeta,
            Self::BranchFold { .. } => NodeKind::BranchFold,
        }
    }

    /// Returns any legacy silo identifier embedded in this payload for migration traceability.
    #[must_use]
    pub fn legacy_id(&self) -> Option<&str> {
        match self {
            Self::Message { legacy_node_id, .. } => legacy_node_id.as_deref(),
            Self::Diff {
                legacy_checkpoint_id,
                ..
            } => legacy_checkpoint_id.as_deref(),
            Self::ToolCall { legacy_step_id, .. } => legacy_step_id.as_deref(),
            Self::Artifact {
                legacy_attachment_id,
                ..
            } => legacy_attachment_id.as_deref(),
            Self::Plan { .. } | Self::SessionMeta { .. } | Self::BranchFold { .. } => None,
        }
    }
}

/// Canonical content-addressed node in the unified Bistre Node DAG.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DagNode {
    pub id: NodeId,
    pub thread_id: String,
    pub parents: Vec<NodeId>,
    pub kind: NodeKind,
    pub payload: NodePayload,
    pub created_at_ms: i64,
}

impl DagNode {
    /// Constructs a new [`DagNode`] with a deterministically computed content-addressed [`NodeId`].
    pub fn new(
        thread_id: String,
        parents: Vec<NodeId>,
        payload: NodePayload,
        created_at_ms: i64,
    ) -> BistreResult<Self> {
        let kind = payload.kind();
        let id = compute_node_id(kind, &parents, &payload)?;
        Ok(Self {
            id,
            thread_id,
            parents,
            kind,
            payload,
            created_at_ms,
        })
    }

    /// Verifies that `self.id` matches the canonical BLAKE3 digest of `(kind, parents, payload)`
    /// and that `self.kind` matches `self.payload.kind()`.
    pub fn verify_id(&self) -> BistreResult<()> {
        if self.kind != self.payload.kind() {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "dag_kind_mismatch",
            ));
        }
        let expected = compute_node_id(self.kind, &self.parents, &self.payload)?;
        if self.id != expected {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "dag_node_id_mismatch",
            ));
        }
        Ok(())
    }
}

/// Lightweight named branch or head reference pointing into a thread's Node DAG.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DagRef {
    pub thread_id: String,
    pub ref_name: String,
    pub head_node_id: NodeId,
    pub updated_at_ms: i64,
}

/// Summary counts produced by the idempotent legacy-to-DAG migration.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct DagMigrationReport {
    pub messages_migrated: u64,
    pub subagent_messages_migrated: u64,
    pub plans_migrated: u64,
    pub diffs_migrated: u64,
    pub tool_calls_migrated: u64,
    pub artifacts_migrated: u64,
    pub session_meta_migrated: u64,
    pub refs_updated: u64,
}

impl DagMigrationReport {
    /// Total number of nodes migrated across all legacy silos.
    #[must_use]
    pub const fn total_nodes(&self) -> u64 {
        self.messages_migrated
            + self.subagent_messages_migrated
            + self.plans_migrated
            + self.diffs_migrated
            + self.tool_calls_migrated
            + self.artifacts_migrated
            + self.session_meta_migrated
    }
}
