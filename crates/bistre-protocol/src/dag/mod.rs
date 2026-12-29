//! Pure, storage-independent Content-Addressed Node DAG primitive.
//!
//! Unifies conversational turns, subagent transcripts, plans, diffs, tool calls,
//! artifacts, session metadata, and branch folds into one canonical data structure.

pub mod encoding;
pub mod fold;
#[cfg(test)]
mod fold_tests;
pub mod graph;
pub mod parents;
pub mod replay;
#[cfg(test)]
mod tests;

use core::fmt;
use core::hash::{BuildHasherDefault, Hash, Hasher};
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use crate::{BistreError, BistreResult, DiagnosticKey, NodeRole, ToolRiskTier};

pub use encoding::{
    compute_node_id, compute_node_id_and_json, compute_node_id_from_digest, compute_payload_digest,
    decode_hex_bytes, encode_canonical_payload, encode_hex_bytes,
};
pub use fold::{
    DEFAULT_FOLD_SUMMARY_CHARS, FoldBranchRequest, FoldBudget, FoldOutcome, FoldPlan,
    FoldProjection, build_branch_fold_node, default_dag_node_tokens, deterministic_fold_summary,
    fold_and_project_branch_in_dag, fold_branch_in_dag, partition_dag_turn_groups,
    plan_branch_fold, truncate_summary_chars,
};
pub use graph::InMemoryDag;
pub use parents::NodeParents;
pub use replay::{
    ProjectedSlots, dag_node_to_record, project_dag_nodes_to_records, project_dag_ref_records,
    project_folded_context, unfold_branch, unfold_branch_until,
};

#[inline]
const fn hex_nibble_ascii(nibble: u8) -> u8 {
    if nibble < 10 {
        b'0' + nibble
    } else {
        b'a' + (nibble - 10)
    }
}

const fn lower_hex_nibble(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        _ => None,
    }
}

/// Stack-allocated 64-character lowercase hex representation of a [`NodeId`].
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct NodeIdHex([u8; 64]);

impl NodeIdHex {
    /// Returns the 64-character lowercase hex string slice.
    #[must_use]
    pub fn as_str(&self) -> &str {
        core::str::from_utf8(&self.0).unwrap_or("")
    }

    /// Returns the raw 64-byte ASCII lowercase hex buffer.
    #[must_use]
    pub const fn as_bytes(&self) -> &[u8; 64] {
        &self.0
    }
}

impl core::ops::Deref for NodeIdHex {
    type Target = str;

    fn deref(&self) -> &Self::Target {
        self.as_str()
    }
}

impl AsRef<str> for NodeIdHex {
    fn as_ref(&self) -> &str {
        self.as_str()
    }
}

impl fmt::Debug for NodeIdHex {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Debug::fmt(self.as_str(), f)
    }
}

impl fmt::Display for NodeIdHex {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Content-addressed 32-byte BLAKE3 digest identifying a [`DagNode`].
///
/// Serializes and displays as a 64-character lowercase hex string.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub struct NodeId([u8; 32]);

impl NodeId {
    /// Parses and validates a 64-character lowercase hex BLAKE3 digest.
    pub fn parse(raw: &str) -> BistreResult<Self> {
        let raw_bytes = raw.as_bytes();
        if raw_bytes.len() != 64 {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "invalid_node_id",
            ));
        }
        let mut out = [0_u8; 32];
        for (&[hi_b, lo_b], dst) in raw_bytes.as_chunks::<2>().0.iter().zip(out.iter_mut()) {
            let (Some(hi), Some(lo)) = (lower_hex_nibble(hi_b), lower_hex_nibble(lo_b)) else {
                return Err(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    "invalid_node_id",
                ));
            };
            *dst = (hi << 4) | lo;
        }
        Ok(Self(out))
    }

    /// Constructs a [`NodeId`] directly from a computed BLAKE3 hash.
    #[must_use]
    pub const fn from_hash(hash: blake3::Hash) -> Self {
        Self(*hash.as_bytes())
    }

    /// Returns the raw 32-byte BLAKE3 digest.
    #[must_use]
    pub const fn as_bytes(&self) -> &[u8; 32] {
        &self.0
    }

    /// Formats the digest into a stack-allocated 64-character lowercase hex string.
    #[must_use]
    #[inline]
    pub fn to_hex(&self) -> NodeIdHex {
        let mut out = [0_u8; 64];
        for (&byte, dst) in self.0.iter().zip(out.as_chunks_mut::<2>().0.iter_mut()) {
            *dst = [hex_nibble_ascii(byte >> 4), hex_nibble_ascii(byte & 0x0f)];
        }
        NodeIdHex(out)
    }
}

impl Hash for NodeId {
    #[inline]
    fn hash<H: Hasher>(&self, state: &mut H) {
        state.write(&self.0);
    }
}

impl fmt::Debug for NodeId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_tuple("NodeId")
            .field(&self.to_hex().as_str())
            .finish()
    }
}

impl fmt::Display for NodeId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.to_hex().as_str())
    }
}

impl Serialize for NodeId {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(self.to_hex().as_str())
    }
}

impl<'de> Deserialize<'de> for NodeId {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct NodeIdVisitor;

        impl serde::de::Visitor<'_> for NodeIdVisitor {
            type Value = NodeId;

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("a 64-character lowercase hex BLAKE3 digest")
            }

            fn visit_str<E: serde::de::Error>(self, value: &str) -> Result<Self::Value, E> {
                NodeId::parse(value).map_err(|_| E::custom("invalid_node_id"))
            }
        }

        deserializer.deserialize_str(NodeIdVisitor)
    }
}

/// Fast prefix hasher for [`NodeId`] keys whose 32 bytes are already a uniform BLAKE3 digest.
#[derive(Default)]
pub(super) struct NodeIdHasher(u64);

impl Hasher for NodeIdHasher {
    #[inline]
    fn finish(&self) -> u64 {
        self.0
    }

    #[inline]
    fn write(&mut self, bytes: &[u8]) {
        if let Some((first, _)) = bytes.split_first_chunk::<8>() {
            self.0 = u64::from_ne_bytes(*first);
        } else {
            for &b in bytes {
                self.0 = self.0.wrapping_mul(31).wrapping_add(u64::from(b));
            }
        }
    }
}

pub(super) type NodeIdBuildHasher = BuildHasherDefault<NodeIdHasher>;
pub(super) type NodeIdMap<V> = HashMap<NodeId, V, NodeIdBuildHasher>;
pub(super) type NodeIdSet = HashSet<NodeId, NodeIdBuildHasher>;
pub(super) type NodeIdRefSet<'a> = HashSet<&'a NodeId, NodeIdBuildHasher>;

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

    /// Strict parse returning `None` for unrecognized node kinds.
    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "message" => Some(Self::Message),
            "plan" => Some(Self::Plan),
            "diff" => Some(Self::Diff),
            "tool_call" => Some(Self::ToolCall),
            "artifact" => Some(Self::Artifact),
            "session_meta" => Some(Self::SessionMeta),
            "branch_fold" => Some(Self::BranchFold),
            _ => None,
        }
    }

    /// Parses a persisted `snake_case` kind string, mapping unrecognized values to `Unknown`.
    #[must_use]
    pub fn parse(raw: &str) -> Self {
        Self::try_parse(raw).unwrap_or(Self::Unknown)
    }
}

impl TryFrom<&str> for NodeKind {
    type Error = BistreError;

    fn try_from(raw: &str) -> BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_node_kind")
        })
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
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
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

crate::impl_tagged_deserialize!(
    NodePayload,
    tag = "kind",
    variants = {
        Message => "message" {
            role: NodeRole,
            content: String,
            #[default]
            provider_meta_json: Option<String>,
            #[default]
            sub_run_id: Option<String>,
            #[default]
            legacy_node_id: Option<String>,
        },
        Plan => "plan" {
            scope: PlanScope,
            title: String,
            status: String,
            body_json: String,
        },
        Diff => "diff" {
            file_path: String,
            before_blake3: String,
            after_blake3: String,
            pre_image_hex: String,
            #[default]
            run_id: Option<String>,
            #[default]
            legacy_checkpoint_id: Option<String>,
        },
        ToolCall => "tool_call" {
            run_id: String,
            step_index: u32,
            tool_name: String,
            risk_tier: ToolRiskTier,
            idempotency_key: String,
            status: String,
            input_json: String,
            output_json: String,
            duration_ms: i64,
            #[default]
            completed_at_ms: Option<i64>,
            #[default]
            legacy_step_id: Option<String>,
        },
        Artifact => "artifact" {
            artifact_kind: String,
            filename: String,
            mime_type: String,
            byte_len: u64,
            sha256: String,
            storage_rel_path: String,
            extracted_text: String,
            #[default]
            legacy_attachment_id: Option<String>,
        },
        SessionMeta => "session_meta" {
            key: String,
            value: String,
        },
        BranchFold => "branch_fold" {
            summary: String,
            folded_branch_head: NodeId,
            folded_count: u32,
        },
    }
);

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

mod arc_str_serde {
    use serde::{Deserialize, Deserializer, Serializer};
    use std::sync::Arc;

    pub(super) fn serialize<S: Serializer>(v: &Arc<str>, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(v.as_ref())
    }

    pub(super) fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Arc<str>, D::Error> {
        String::deserialize(d).map(Arc::from)
    }
}

mod arc_payload_serde {
    use serde::{Deserialize, Deserializer, Serialize, Serializer};
    use std::sync::Arc;

    use super::NodePayload;

    pub(super) fn serialize<S: Serializer>(v: &Arc<NodePayload>, s: S) -> Result<S::Ok, S::Error> {
        v.as_ref().serialize(s)
    }

    pub(super) fn deserialize<'de, D: Deserializer<'de>>(
        d: D,
    ) -> Result<Arc<NodePayload>, D::Error> {
        NodePayload::deserialize(d).map(Arc::new)
    }
}

/// Canonical content-addressed node in the unified Bistre Node DAG.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DagNode {
    pub id: NodeId,
    #[serde(with = "arc_str_serde")]
    pub thread_id: Arc<str>,
    pub parents: NodeParents,
    pub kind: NodeKind,
    #[serde(with = "arc_payload_serde")]
    pub payload: Arc<NodePayload>,
    pub created_at_ms: i64,
}

impl DagNode {
    /// Constructs a new [`DagNode`] with a deterministically computed thread-scoped
    /// content-addressed [`NodeId`].
    pub fn new(
        thread_id: impl Into<Arc<str>>,
        parents: Vec<NodeId>,
        payload: NodePayload,
        created_at_ms: i64,
    ) -> BistreResult<Self> {
        let thread_id: Arc<str> = thread_id.into();
        let parents = NodeParents::from(parents);
        let kind = payload.kind();
        let id = compute_node_id(&thread_id, kind, &parents, &payload)?;
        Ok(Self {
            id,
            thread_id,
            parents,
            kind,
            payload: Arc::new(payload),
            created_at_ms,
        })
    }

    /// Constructs a new [`DagNode`] alongside its canonical serialized `payload_json` so storage
    /// batch inserts can persist both without serializing or hashing a second time.
    pub fn new_with_payload_json(
        thread_id: impl Into<Arc<str>>,
        parents: Vec<NodeId>,
        payload: NodePayload,
        created_at_ms: i64,
    ) -> BistreResult<(Self, String)> {
        let thread_id: Arc<str> = thread_id.into();
        let parents = NodeParents::from(parents);
        let kind = payload.kind();
        let (id, payload_json) = compute_node_id_and_json(&thread_id, kind, &parents, &payload)?;
        Ok((
            Self {
                id,
                thread_id,
                parents,
                kind,
                payload: Arc::new(payload),
                created_at_ms,
            },
            payload_json,
        ))
    }

    /// Verifies that `self.id` matches the canonical BLAKE3 digest of
    /// `(thread_id, kind, parents, payload)` and that `self.kind` matches `self.payload.kind()`.
    pub fn verify_id(&self) -> BistreResult<()> {
        if self.kind != self.payload.kind() {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "dag_kind_mismatch",
            ));
        }
        let expected = compute_node_id(&self.thread_id, self.kind, &self.parents, &self.payload)?;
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
