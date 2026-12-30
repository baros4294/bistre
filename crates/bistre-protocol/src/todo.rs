//! DAG-Anchored Shared Todo Ledger protocol types and pure branch/rewind-aware resolution.
//!
//! Each todo item belongs to a thread and may be anchored to a creation node (`created_at_node_id`)
//! and a completion node (`completed_at_node_id`) along with structured proof-of-done links.
//! Resolving todos against an active branch's ancestor set automatically hides todos created on
//! other/rewound branches and reverts completions made after a rewind point back to `Pending`.

use crate::ThinDeserialize;
use std::collections::HashSet;

use serde::{Deserialize, Serialize};

/// Lifecycle status of a DAG-anchored todo item.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TodoStatus {
    #[default]
    Pending,
    InProgress,
    Completed,
    Cancelled,
    #[serde(other)]
    Unknown,
}

impl TodoStatus {
    /// Stable `snake_case` representation persisted in SQLite.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Pending => "pending",
            Self::InProgress => "in_progress",
            Self::Completed => "completed",
            Self::Cancelled => "cancelled",
            Self::Unknown => "unknown",
        }
    }

    /// Strict parse returning `None` for unrecognized todo statuses.
    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "pending" => Some(Self::Pending),
            "in_progress" => Some(Self::InProgress),
            "completed" => Some(Self::Completed),
            "cancelled" => Some(Self::Cancelled),
            _ => None,
        }
    }

    /// Parses a persisted status string, defaulting unrecognized values to `Unknown`.
    #[must_use]
    pub fn parse(raw: &str) -> Self {
        Self::try_parse(raw).unwrap_or(Self::Unknown)
    }
}

impl TryFrom<&str> for TodoStatus {
    type Error = crate::BistreError;

    fn try_from(raw: &str) -> crate::BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            crate::BistreError::with_detail(
                crate::DiagnosticKey::InvalidInput,
                "invalid_todo_status",
            )
        })
    }
}

/// Kind of evidence attached to a todo item as proof of completion.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TodoProofKind {
    Node,
    File,
    Command,
    Url,
    #[default]
    Note,
    #[serde(other)]
    Unknown,
}

/// Structured proof-of-done link attached to a [`TodoItemRecord`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
pub struct TodoProofLink {
    pub kind: TodoProofKind,
    pub target: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
}

/// Canonical DAG-anchored todo item persisted in Schema v1 `todo_items`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
pub struct TodoItemRecord {
    pub id: String,
    pub thread_id: String,
    pub title: String,
    #[serde(default)]
    pub details: String,
    pub status: TodoStatus,
    #[serde(default)]
    pub priority: u8,
    #[serde(default)]
    pub position: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created_at_node_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub completed_at_node_id: Option<String>,
    #[serde(default)]
    pub proof_links: Vec<TodoProofLink>,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
}

/// Input payload for creating a new DAG-anchored todo item.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, ThinDeserialize)]
pub struct CreateTodoInput {
    pub thread_id: String,
    pub title: String,
    #[serde(default)]
    pub details: String,
    #[serde(default)]
    pub status: TodoStatus,
    #[serde(default)]
    pub priority: u8,
    #[serde(default)]
    pub position: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created_at_node_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub completed_at_node_id: Option<String>,
    #[serde(default)]
    pub proof_links: Vec<TodoProofLink>,
}

/// Partial update patch for an existing [`TodoItemRecord`].
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, ThinDeserialize)]
pub struct UpdateTodoPatch {
    pub title: Option<String>,
    pub details: Option<String>,
    pub status: Option<TodoStatus>,
    pub priority: Option<u8>,
    pub position: Option<i64>,
    /// `Some(Some(id))` sets completion anchor; `Some(None)` clears it; `None` leaves unchanged.
    pub completed_at_node_id: Option<Option<String>>,
    pub proof_links: Option<Vec<TodoProofLink>>,
}

/// Resolves `items` against the active branch's ancestor node IDs (`branch_node_ids`).
///
/// Rules:
/// - Items with `created_at_node_id == None` are thread-wide and always visible.
/// - Items with `created_at_node_id == Some(id)` are visible only if `id` is in `branch_node_ids`.
/// - Visible items marked `Completed` whose `completed_at_node_id == Some(cid)` is NOT in
///   `branch_node_ids` (e.g. after a rewind or branch switch) resolve to `TodoStatus::Pending`
///   with `completed_at_node_id = None`.
#[must_use]
pub fn resolve_branch_todos<S: std::hash::BuildHasher>(
    items: Vec<TodoItemRecord>,
    branch_node_ids: &HashSet<String, S>,
) -> Vec<TodoItemRecord> {
    let mut out = Vec::with_capacity(items.len());
    for mut item in items {
        if let Some(created_node) = item.created_at_node_id.as_deref()
            && !branch_node_ids.contains(created_node)
        {
            continue;
        }
        if item.status == TodoStatus::Completed
            && let Some(completed_node) = item.completed_at_node_id.as_deref()
            && !branch_node_ids.contains(completed_node)
        {
            item.status = TodoStatus::Pending;
            item.completed_at_node_id = None;
        }
        out.push(item);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_todo(
        id: &str,
        status: TodoStatus,
        created: Option<&str>,
        completed: Option<&str>,
    ) -> TodoItemRecord {
        TodoItemRecord {
            id: id.to_owned(),
            thread_id: "t1".to_owned(),
            title: format!("Task {id}"),
            details: String::new(),
            status,
            priority: 0,
            position: 0,
            created_at_node_id: created.map(str::to_owned),
            completed_at_node_id: completed.map(str::to_owned),
            proof_links: vec![TodoProofLink {
                kind: TodoProofKind::Node,
                target: "n2".to_owned(),
                label: Some("proof".to_owned()),
            }],
            created_at_ms: 100,
            updated_at_ms: 100,
        }
    }

    #[test]
    fn resolve_branch_todos_respects_creation_and_rewind_anchors() {
        let items = vec![
            sample_todo("global", TodoStatus::Pending, None, None),
            sample_todo(
                "done-on-branch",
                TodoStatus::Completed,
                Some("n1"),
                Some("n2"),
            ),
            sample_todo(
                "done-after-rewind",
                TodoStatus::Completed,
                Some("n1"),
                Some("n3"),
            ),
            sample_todo("other-branch", TodoStatus::Pending, Some("n9"), None),
        ];
        let branch: HashSet<String> = ["n1", "n2"].into_iter().map(str::to_owned).collect();
        let resolved = resolve_branch_todos(items, &branch);
        assert_eq!(resolved.len(), 3);
        assert_eq!(resolved.first().map(|t| t.id.as_str()), Some("global"));
        assert_eq!(
            resolved
                .get(1)
                .map(|t| (t.status, t.completed_at_node_id.as_deref())),
            Some((TodoStatus::Completed, Some("n2")))
        );
        assert_eq!(
            resolved
                .get(2)
                .map(|t| (t.status, t.completed_at_node_id.as_deref())),
            Some((TodoStatus::Pending, None))
        );
    }
}
