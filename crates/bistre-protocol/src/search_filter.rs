use serde::Serialize;

use crate::NodeRole;

/// UTF-16 code-unit highlight range `[start, end)` within a [`SearchHit::snippet`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct SearchHighlightRange {
    pub start: u32,
    pub end: u32,
}

/// Full-text search match returned by `search_nodes` and `search_nodes_filtered`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct SearchHit {
    pub node_id: String,
    pub thread_id: String,
    #[serde(default)]
    pub thread_title: String,
    #[serde(default)]
    pub workspace_id: String,
    pub role: NodeRole,
    pub snippet: String,
    #[serde(default)]
    pub highlight_ranges: Vec<SearchHighlightRange>,
    pub created_at_ms: i64,
}

/// Optional SQLite FTS5 pre-limit filters for `search_nodes_filtered`.
#[derive(
    Debug, Clone, Default, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize,
)]
pub struct SearchNodesFilter {
    #[serde(default)]
    pub workspace_id: Option<String>,
    #[serde(default)]
    pub role: Option<NodeRole>,
    #[serde(default)]
    pub created_after_ms: Option<i64>,
    #[serde(default)]
    pub created_before_ms: Option<i64>,
}

impl SearchNodesFilter {
    /// Returns `true` when no filter constraints are set.
    #[must_use]
    pub const fn is_empty(&self) -> bool {
        self.workspace_id.is_none()
            && self.role.is_none()
            && self.created_after_ms.is_none()
            && self.created_before_ms.is_none()
    }
}
