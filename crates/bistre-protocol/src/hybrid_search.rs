//! Zero-dependency, deterministic hybrid search types and ranker over canonical DAG nodes
//! and persistent `memory_entries`.
//!
//! Ranking formula:
//! `total = W_BM25 * bm25_lexical + W_ANCESTRY * branch_ancestry + W_RECENCY * recency
//!        + W_PINNED * pinned_boost + W_TOOL_OUTCOME * tool_outcome`
//!
//! Deterministic tie-breaking order:
//! 1. `score.total` descending (`f64::total_cmp`)
//! 2. `created_at_ms` descending
//! 3. `id` ascending
//! 4. `source_kind` ascending

use serde::{Deserialize, Serialize};

use crate::NodeRole;

/// Weight applied to normalized FTS5 BM25 lexical relevance (`[0.0, 1.0]`).
pub const WEIGHT_BM25: f64 = 0.50;
/// Weight applied to DAG branch ancestry or memory scope proximity (`[0.0, 1.0]`).
pub const WEIGHT_ANCESTRY: f64 = 0.25;
/// Weight applied to hyperbolic recency decay (`(0.0, 1.0]`).
pub const WEIGHT_RECENCY: f64 = 0.10;
/// Weight applied to pinned status (`0.0` or `1.0`).
pub const WEIGHT_PINNED: f64 = 0.15;
/// Weight applied to explicit tool-result outcome signal (`[-0.75, +0.50]`).
pub const WEIGHT_TOOL_OUTCOME: f64 = 0.20;
/// Recency half-life in days (`recency(14d) = 0.5`).
pub const RECENCY_HALF_LIFE_DAYS: f64 = 14.0;

const MS_PER_DAY: f64 = 86_400_000.0;

/// Origin store of a unified hybrid search hit.
#[derive(
    Debug,
    Clone,
    Copy,
    PartialEq,
    Eq,
    PartialOrd,
    Ord,
    Hash,
    Serialize,
    bistre_protocol_macros::MapDeserialize,
)]
#[serde(rename_all = "snake_case")]
pub enum HybridSourceKind {
    DagNode,
    MemoryEntry,
    #[serde(other)]
    Unknown,
}

impl HybridSourceKind {
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::DagNode => "dag_node",
            Self::MemoryEntry => "memory_entry",
            Self::Unknown => "unknown",
        }
    }
}

/// Scope tier of a persistent `memory_entries` row.
#[derive(
    Debug,
    Clone,
    Copy,
    PartialEq,
    Eq,
    PartialOrd,
    Ord,
    Hash,
    Serialize,
    bistre_protocol_macros::MapDeserialize,
)]
#[serde(rename_all = "snake_case")]
pub enum MemoryScopeKind {
    Thread,
    Workspace,
    #[serde(other)]
    Global,
}

impl TryFrom<&str> for MemoryScopeKind {
    type Error = crate::BistreError;

    fn try_from(raw: &str) -> crate::BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            crate::BistreError::with_detail(
                crate::DiagnosticKey::InvalidInput,
                "invalid_memory_scope",
            )
        })
    }
}

impl MemoryScopeKind {
    /// Parses a canonical memory scope string (`"thread"`, `"workspace"`, `"global"`), failing
    /// closed with `None` on unknown or empty inputs.
    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "thread" => Some(Self::Thread),
            "workspace" => Some(Self::Workspace),
            "global" => Some(Self::Global),
            _ => None,
        }
    }

    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Thread => "thread",
            Self::Workspace => "workspace",
            Self::Global => "global",
        }
    }
}

/// Canonical DAG ancestry or memory scope tier relative to the active thread and head.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DagBranchRelation {
    /// Node lies on the active branch ancestry (including unfolded `BranchFold` ancestors).
    ActiveBranchAncestor,
    /// Persistent memory entry scoped to the caller's thread, workspace, or global scope.
    MemoryScoped(MemoryScopeKind),
    /// Node belongs to the active thread on a sibling or archived branch outside active ancestry.
    SiblingBranch,
    /// Node belongs to another non-private thread in the same workspace.
    SameWorkspaceThread,
}

impl DagBranchRelation {
    /// Deterministic ancestry proximity score in `[0.0, 1.0]`.
    #[must_use]
    pub const fn weight(self) -> f64 {
        match self {
            Self::ActiveBranchAncestor => 1.00,
            Self::MemoryScoped(MemoryScopeKind::Thread) => 0.80,
            Self::MemoryScoped(MemoryScopeKind::Workspace) => 0.65,
            Self::SiblingBranch => 0.60,
            Self::MemoryScoped(MemoryScopeKind::Global) => 0.40,
            Self::SameWorkspaceThread => 0.25,
        }
    }
}

/// Explicit ground-truth tool-result outcome signal from DAG node metadata or masking state.
#[derive(
    Debug,
    Clone,
    Copy,
    PartialEq,
    Eq,
    PartialOrd,
    Ord,
    Hash,
    Serialize,
    bistre_protocol_macros::MapDeserialize,
)]
#[serde(rename_all = "snake_case")]
pub enum ToolOutcomeSignal {
    /// Verified/successful tool output (`is_error == false` and unmasked).
    Success,
    /// Tool output explicitly masked or spilled to disk (still recallable, lower priority).
    Masked,
    /// Tool output with explicit error outcome (`is_error == true`).
    Error,
    /// Non-tool message, memory entry, or unrecognized forward-version signal.
    #[serde(other)]
    NotTool,
}

impl ToolOutcomeSignal {
    /// Raw signal value multiplied by [`WEIGHT_TOOL_OUTCOME`].
    #[must_use]
    pub const fn weight(self) -> f64 {
        match self {
            Self::Success => 0.50,
            Self::NotTool => 0.00,
            Self::Masked => -0.35,
            Self::Error => -0.75,
        }
    }
}

/// Transparent per-signal score breakdown for a ranked hybrid search hit.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct HybridScoreBreakdown {
    pub bm25_lexical: f64,
    pub branch_ancestry: f64,
    pub tool_outcome: f64,
    pub pinned_boost: f64,
    pub recency: f64,
    pub total: f64,
}

/// Unified search hit returned by DAG-native hybrid search across `nodes` and `memory_entries`.
#[derive(Debug, Clone, PartialEq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct HybridSearchHit {
    pub id: String,
    pub source_kind: HybridSourceKind,
    pub thread_id: String,
    #[serde(default)]
    pub thread_title: String,
    #[serde(default)]
    pub workspace_id: String,
    #[serde(default)]
    pub role: Option<NodeRole>,
    #[serde(default)]
    pub memory_scope: Option<MemoryScopeKind>,
    #[serde(default)]
    pub memory_key: Option<String>,
    pub snippet: String,
    pub created_at_ms: i64,
    pub is_pinned: bool,
    pub branch_relation: DagBranchRelation,
    pub tool_outcome: ToolOutcomeSignal,
    pub score: HybridScoreBreakdown,
}

/// Raw candidate passed into [`score_hybrid_candidate`] or [`rank_hybrid_candidates`].
#[derive(Debug, Clone)]
pub struct HybridCandidate {
    pub id: String,
    pub source_kind: HybridSourceKind,
    pub thread_id: String,
    pub thread_title: String,
    pub workspace_id: String,
    pub role: Option<NodeRole>,
    pub memory_scope: Option<MemoryScopeKind>,
    pub memory_key: Option<String>,
    pub snippet: String,
    pub created_at_ms: i64,
    pub is_pinned: bool,
    pub branch_relation: DagBranchRelation,
    pub tool_outcome: ToolOutcomeSignal,
    /// Normalized lexical relevance in `[0.0, 1.0]` (from [`normalize_fts5_bm25`] or [`scan_lexical_relevance`]).
    pub bm25_lexical: f64,
}

#[inline]
fn sanitize_unit(v: f64) -> f64 {
    if v.is_finite() {
        v.clamp(0.0, 1.0)
    } else {
        0.0
    }
}

/// Normalizes a raw SQLite FTS5 `bm25()` / `rank` value (more negative = stronger match)
/// into a deterministic `[0.0, 1.0]` lexical relevance score via `mag / (1.0 + mag)`.
///
/// In SQLite FTS5, `bm25()` is `<= 0.0` (e.g. `-8.5` is stronger than `-1.2`). When `bm25_raw`
/// is non-finite or `>= 0.0`, this returns `0.0` (or `0.05` floor only for positive-sign edge
/// values if needed; strict zero avoids silent heuristics).
#[must_use]
pub fn normalize_fts5_bm25(bm25_raw: f64) -> f64 {
    if !bm25_raw.is_finite() {
        return 0.0;
    }
    let mag = (-bm25_raw).max(0.0);
    if mag == 0.0 {
        return 0.0;
    }
    mag / (1.0 + mag)
}

/// Deterministic lexical relevance in `[0.0, 1.0]` for bounded `LIKE` scan fallbacks when FTS5
/// is stale or unavailable.
#[must_use]
pub fn scan_lexical_relevance(text: &str, query_lower: &str, terms_lower: &[String]) -> f64 {
    if terms_lower.is_empty() {
        return 0.0;
    }
    let lower = text.to_lowercase();
    let matched = terms_lower
        .iter()
        .filter(|t| !t.is_empty() && lower.contains(t.as_str()))
        .count();
    if matched == 0 {
        return 0.0;
    }
    let denom = f64::from(u32::try_from(terms_lower.len()).unwrap_or(u32::MAX).max(1));
    let coverage = f64::from(u32::try_from(matched).unwrap_or(u32::MAX)) / denom;
    let phrase_bonus = if !query_lower.is_empty() && lower.contains(query_lower) {
        0.20
    } else {
        0.0
    };
    sanitize_unit(0.70 * coverage + phrase_bonus)
}

/// Deterministic hyperbolic recency decay in `(0.0, 1.0]` relative to `reference_time_ms`.
///
/// Uses `1.0 / (1.0 + age_days / RECENCY_HALF_LIFE_DAYS)` with zero transcendental float drift.
#[must_use]
pub fn recency_decay(timestamp_ms: i64, reference_time_ms: i64) -> f64 {
    let age_ms = reference_time_ms.saturating_sub(timestamp_ms).max(0);
    let age_days =
        f64::from(u32::try_from(age_ms / 1_000).unwrap_or(u32::MAX)) / (MS_PER_DAY / 1_000.0);
    1.0 / (1.0 + (age_days / RECENCY_HALF_LIFE_DAYS))
}

/// Classifies explicit ground-truth tool outcome from DAG node role, metadata, payload, content,
/// and active-thread masked tool IDs.
#[must_use]
pub fn classify_tool_outcome(
    role: NodeRole,
    provider_meta_json: Option<&str>,
    payload_json: Option<&str>,
    content: &str,
    is_masked_id: bool,
) -> ToolOutcomeSignal {
    if role != NodeRole::Tool {
        return ToolOutcomeSignal::NotTool;
    }
    if is_masked_id
        || content.contains("[tool output masked;")
        || content.contains("[tool output spilled:")
    {
        return ToolOutcomeSignal::Masked;
    }
    if let Some(is_err) = extract_tool_is_error(provider_meta_json, payload_json) {
        return if is_err {
            ToolOutcomeSignal::Error
        } else {
            ToolOutcomeSignal::Success
        };
    }
    ToolOutcomeSignal::Success
}

#[derive(bistre_protocol_macros::MapDeserialize)]
struct ProviderMetaToolResult {
    #[serde(default)]
    tool_result: Option<ToolResultErrorFlag>,
}

#[derive(bistre_protocol_macros::MapDeserialize)]
struct ToolResultErrorFlag {
    #[serde(default)]
    is_error: Option<bool>,
}

#[derive(bistre_protocol_macros::MapDeserialize)]
struct PayloadErrorFlag {
    #[serde(default)]
    is_error: Option<bool>,
}

fn extract_tool_is_error(
    provider_meta_json: Option<&str>,
    payload_json: Option<&str>,
) -> Option<bool> {
    if let Some(raw) = provider_meta_json
        && (raw.contains("\"is_error\"") || raw.contains("\\u"))
        && let Ok(meta) = serde_json::from_str::<ProviderMetaToolResult>(raw)
        && let Some(flag) = meta.tool_result.and_then(|tr| tr.is_error)
    {
        return Some(flag);
    }
    if let Some(raw) = payload_json
        && (raw.contains("\"is_error\"") || raw.contains("\\u"))
        && let Ok(payload) = serde_json::from_str::<PayloadErrorFlag>(raw)
        && let Some(flag) = payload.is_error
    {
        return Some(flag);
    }
    None
}

/// Computes the deterministic [`HybridScoreBreakdown`] for a single candidate.
#[must_use]
pub fn score_hybrid_candidate(
    bm25_lexical: f64,
    branch_relation: DagBranchRelation,
    tool_outcome: ToolOutcomeSignal,
    is_pinned: bool,
    created_at_ms: i64,
    reference_time_ms: i64,
) -> HybridScoreBreakdown {
    let bm25 = sanitize_unit(bm25_lexical);
    let ancestry = branch_relation.weight();
    let outcome = tool_outcome.weight();
    let pinned = if is_pinned { 1.0 } else { 0.0 };
    let recency = recency_decay(created_at_ms, reference_time_ms);
    let raw_total = WEIGHT_BM25 * bm25
        + WEIGHT_ANCESTRY * ancestry
        + WEIGHT_RECENCY * recency
        + WEIGHT_PINNED * pinned
        + WEIGHT_TOOL_OUTCOME * outcome;
    let total = if raw_total.is_finite() {
        raw_total
    } else {
        0.0
    };
    HybridScoreBreakdown {
        bm25_lexical: bm25,
        branch_ancestry: ancestry,
        tool_outcome: outcome,
        pinned_boost: pinned,
        recency,
        total,
    }
}

/// Scores, sorts deterministically, and truncates `candidates` into [`HybridSearchHit`] results.
#[must_use]
pub fn rank_hybrid_candidates(
    candidates: Vec<HybridCandidate>,
    reference_time_ms: i64,
    limit: usize,
) -> Vec<HybridSearchHit> {
    let mut hits: Vec<HybridSearchHit> = candidates
        .into_iter()
        .map(|c| {
            let score = score_hybrid_candidate(
                c.bm25_lexical,
                c.branch_relation,
                c.tool_outcome,
                c.is_pinned,
                c.created_at_ms,
                reference_time_ms,
            );
            HybridSearchHit {
                id: c.id,
                source_kind: c.source_kind,
                thread_id: c.thread_id,
                thread_title: c.thread_title,
                workspace_id: c.workspace_id,
                role: c.role,
                memory_scope: c.memory_scope,
                memory_key: c.memory_key,
                snippet: c.snippet,
                created_at_ms: c.created_at_ms,
                is_pinned: c.is_pinned,
                branch_relation: c.branch_relation,
                tool_outcome: c.tool_outcome,
                score,
            }
        })
        .collect();
    crate::sort_by_thin(&mut hits, &mut |a, b| {
        b.score
            .total
            .total_cmp(&a.score.total)
            .then_with(|| b.created_at_ms.cmp(&a.created_at_ms))
            .then_with(|| a.id.cmp(&b.id))
            .then_with(|| a.source_kind.cmp(&b.source_kind))
    });
    hits.truncate(limit);
    hits
}

#[cfg(test)]
#[path = "hybrid_search_tests.rs"]
mod tests;
