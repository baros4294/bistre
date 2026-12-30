//! Live tool-approval responses, `/goal` lifecycle status, and background task records.

use crate::ThinDeserialize;
use serde::{Deserialize, Serialize};

/// User's response to a live tool-approval request paused inside an agent run.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ToolApprovalDecision {
    /// Run this exact call once.
    ApproveOnce,
    /// Run this exact call, and allow the same call again in this chat (any arguments only for
    /// Tier-0 read tools).
    ApproveForThread,
    /// Refuse this call and stop the whole run.
    Stop,
    /// Refuse this call; the same call is refused again without asking for the rest of the run.
    #[serde(other)]
    Deny,
}

impl ToolApprovalDecision {
    /// Strict parse returning `None` for unrecognized approval decisions.
    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "approve_once" | "once" | "allow" => Some(Self::ApproveOnce),
            "approve_for_thread" | "thread" | "chat" | "allow_chat" => Some(Self::ApproveForThread),
            "stop" => Some(Self::Stop),
            "deny" => Some(Self::Deny),
            _ => None,
        }
    }

    pub fn parse(raw: &str) -> Self {
        Self::try_parse(raw).unwrap_or(Self::Deny)
    }
}

impl TryFrom<&str> for ToolApprovalDecision {
    type Error = crate::BistreError;

    fn try_from(raw: &str) -> crate::BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            crate::BistreError::with_detail(
                crate::DiagnosticKey::InvalidInput,
                "invalid_tool_approval_decision",
            )
        })
    }
}

/// Complete user response to a live tool-approval prompt: decision, optional steering feedback,
/// and whether to persist the verified shell command prefix in the workspace allowlist.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
pub struct ToolApprovalResponse {
    pub decision: ToolApprovalDecision,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub feedback: Option<String>,
    #[serde(default)]
    pub save_allowlist: bool,
}

impl ToolApprovalResponse {
    #[must_use]
    pub fn new(
        decision: ToolApprovalDecision,
        feedback: Option<String>,
        save_allowlist: bool,
    ) -> Self {
        let cleaned = feedback
            .map(|raw| raw.trim().to_owned())
            .filter(|s| !s.is_empty());
        Self {
            decision,
            feedback: cleaned,
            save_allowlist,
        }
    }
}

impl From<ToolApprovalDecision> for ToolApprovalResponse {
    fn from(decision: ToolApprovalDecision) -> Self {
        Self {
            decision,
            feedback: None,
            save_allowlist: false,
        }
    }
}

/// Lifecycle state of a chat's `/goal` objective (distinct from `todo_write` checklists).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GoalStatus {
    WaitingTasks,
    Checking,
    Completed,
    Stopped,
    #[default]
    #[serde(other)]
    Active,
}

impl GoalStatus {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Active => "active",
            Self::WaitingTasks => "waiting_tasks",
            Self::Checking => "checking",
            Self::Completed => "completed",
            Self::Stopped => "stopped",
        }
    }

    /// Strict parse returning `None` for unrecognized goal statuses.
    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "active" => Some(Self::Active),
            "waiting_tasks" => Some(Self::WaitingTasks),
            "checking" => Some(Self::Checking),
            "completed" => Some(Self::Completed),
            "stopped" => Some(Self::Stopped),
            _ => None,
        }
    }

    pub fn parse(raw: &str) -> Self {
        Self::try_parse(raw).unwrap_or(Self::Active)
    }
}

impl TryFrom<&str> for GoalStatus {
    type Error = crate::BistreError;

    fn try_from(raw: &str) -> crate::BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            crate::BistreError::with_detail(
                crate::DiagnosticKey::InvalidInput,
                "invalid_goal_status",
            )
        })
    }
}

/// Lifecycle state of a background shell or async task (`background_tasks` table).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BackgroundTaskStatus {
    #[default]
    Running,
    Completed,
    Killed,
    Interrupted,
    #[serde(other)]
    Failed,
}

impl BackgroundTaskStatus {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Running => "running",
            Self::Completed => "completed",
            Self::Failed => "failed",
            Self::Killed => "killed",
            Self::Interrupted => "interrupted",
        }
    }

    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "running" => Some(Self::Running),
            "completed" => Some(Self::Completed),
            "failed" => Some(Self::Failed),
            "killed" => Some(Self::Killed),
            "interrupted" => Some(Self::Interrupted),
            _ => None,
        }
    }
}

impl TryFrom<&str> for BackgroundTaskStatus {
    type Error = crate::BistreError;

    fn try_from(raw: &str) -> crate::BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            crate::BistreError::with_detail(
                crate::DiagnosticKey::InvalidInput,
                "invalid_background_task_status",
            )
        })
    }
}

/// Persisted background shell or async task linked to a chat thread (`background_tasks` table).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
pub struct BackgroundTaskRecord {
    pub id: String,
    pub thread_id: String,
    pub run_id: Option<String>,
    pub label: String,
    pub command: String,
    pub status: BackgroundTaskStatus,
    pub is_daemon: bool,
    pub exit_code: Option<i32>,
    pub output_tail: String,
    pub output_overflow_path: Option<String>,
    pub started_at_ms: i64,
    pub finished_at_ms: Option<i64>,
}
