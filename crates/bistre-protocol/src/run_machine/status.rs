//! Exhaustive `RunStatus` lifecycle classifier and shared SQL status-list helpers.
//!
//! Every predicate in this module matches all [`RunStatus`] variants exhaustively without
//! wildcard arms so adding a new variant fails to compile until every classification is
//! explicitly decided.

use crate::RunStatus;

/// Complete list of all [`RunStatus`] variants in declaration order.
pub const ALL_RUN_STATUSES: &[RunStatus] = &[
    RunStatus::Running,
    RunStatus::WaitingApproval,
    RunStatus::WaitingForTasks,
    RunStatus::BackoffWait,
    RunStatus::SleepPaused,
    RunStatus::IndeterminateHalt,
    RunStatus::Completed,
    RunStatus::Incomplete,
    RunStatus::Cancelled,
    RunStatus::Stopped,
    RunStatus::Interrupted,
    RunStatus::ReviewPending,
    RunStatus::ConflictPreserved,
    RunStatus::Failed,
];

/// SQL `IN (...)` literal list for [`RunStatus::is_active`].
#[macro_export]
macro_rules! active_run_status_sql_list {
    () => {
        "'running', 'waiting_approval', 'waiting_for_tasks', 'backoff_wait', 'sleep_paused', 'indeterminate_halt'"
    };
}

/// SQL `IN (...)` literal list for [`RunStatus::is_daemon_keep_alive`].
#[macro_export]
macro_rules! daemon_keep_alive_run_status_sql_list {
    () => {
        "'running', 'waiting_approval', 'waiting_for_tasks', 'backoff_wait', 'sleep_paused'"
    };
}

/// SQL `NOT IN (...)` literal list for [`RunStatus::is_unread_done_excluded`].
#[macro_export]
macro_rules! unread_done_excluded_run_status_sql_list {
    () => {
        "'running', 'waiting_approval', 'waiting_for_tasks', 'backoff_wait', 'sleep_paused', 'indeterminate_halt', 'cancelled'"
    };
}

/// SQL `IN (...)` literal list for [`RunStatus::is_worktree_protected`].
#[macro_export]
macro_rules! worktree_protected_run_status_sql_list {
    () => {
        "'running', 'waiting_approval', 'waiting_for_tasks', 'backoff_wait', 'sleep_paused', 'indeterminate_halt', 'stopped', 'review_pending', 'conflict_preserved'"
    };
}

/// Static SQL literal list for [`RunStatus::is_active`].
pub const ACTIVE_RUN_STATUS_SQL_LIST: &str = crate::active_run_status_sql_list!();

/// Static SQL literal list for [`RunStatus::is_daemon_keep_alive`].
pub const DAEMON_KEEP_ALIVE_RUN_STATUS_SQL_LIST: &str =
    crate::daemon_keep_alive_run_status_sql_list!();

/// Static SQL literal list for [`RunStatus::is_unread_done_excluded`].
pub const UNREAD_DONE_EXCLUDED_RUN_STATUS_SQL_LIST: &str =
    crate::unread_done_excluded_run_status_sql_list!();

/// Static SQL literal list for [`RunStatus::is_worktree_protected`].
pub const WORKTREE_PROTECTED_RUN_STATUS_SQL_LIST: &str =
    crate::worktree_protected_run_status_sql_list!();

impl RunStatus {
    /// Returns `true` when `self` is a terminal status that admits no further transitions.
    #[must_use]
    pub const fn is_terminal(self) -> bool {
        match self {
            Self::Completed | Self::Incomplete | Self::Failed | Self::Cancelled => true,
            Self::Running
            | Self::WaitingApproval
            | Self::WaitingForTasks
            | Self::BackoffWait
            | Self::SleepPaused
            | Self::IndeterminateHalt
            | Self::Stopped
            | Self::Interrupted
            | Self::ReviewPending
            | Self::ConflictPreserved => false,
        }
    }

    /// Returns `true` when `self` represents an active or recoverable non-finished run.
    #[must_use]
    pub const fn is_active(self) -> bool {
        match self {
            Self::Running
            | Self::WaitingApproval
            | Self::WaitingForTasks
            | Self::BackoffWait
            | Self::SleepPaused
            | Self::IndeterminateHalt => true,
            Self::Completed
            | Self::Incomplete
            | Self::Cancelled
            | Self::Stopped
            | Self::Interrupted
            | Self::ReviewPending
            | Self::ConflictPreserved
            | Self::Failed => false,
        }
    }

    /// Returns `true` when a run in `self` keeps an active-scoped daemon alive.
    #[must_use]
    pub const fn is_daemon_keep_alive(self) -> bool {
        match self {
            Self::Running
            | Self::WaitingApproval
            | Self::WaitingForTasks
            | Self::BackoffWait
            | Self::SleepPaused => true,
            Self::IndeterminateHalt
            | Self::Completed
            | Self::Incomplete
            | Self::Cancelled
            | Self::Stopped
            | Self::Interrupted
            | Self::ReviewPending
            | Self::ConflictPreserved
            | Self::Failed => false,
        }
    }

    /// Returns `true` when a parked (non-live) run in `self` can be cancelled by user stop.
    #[must_use]
    pub const fn is_parked_cancellable(self) -> bool {
        match self {
            Self::WaitingApproval
            | Self::BackoffWait
            | Self::SleepPaused
            | Self::IndeterminateHalt => true,
            Self::Running
            | Self::WaitingForTasks
            | Self::Completed
            | Self::Incomplete
            | Self::Cancelled
            | Self::Stopped
            | Self::Interrupted
            | Self::ReviewPending
            | Self::ConflictPreserved
            | Self::Failed => false,
        }
    }

    /// Returns `true` when worker teardown preserves `self` on non-cancel exits instead of
    /// marking the run `Failed`.
    #[must_use]
    pub const fn is_preserved_exiting(self) -> bool {
        match self {
            Self::SleepPaused
            | Self::WaitingApproval
            | Self::BackoffWait
            | Self::Interrupted
            | Self::Stopped
            | Self::IndeterminateHalt
            | Self::ReviewPending
            | Self::ConflictPreserved => true,
            Self::Running
            | Self::WaitingForTasks
            | Self::Completed
            | Self::Incomplete
            | Self::Cancelled
            | Self::Failed => false,
        }
    }

    /// Returns `true` when auto-resume hydration is allowed to spawn a worker for `self`.
    #[must_use]
    pub const fn is_resumable(self) -> bool {
        match self {
            Self::Running | Self::BackoffWait | Self::SleepPaused => true,
            Self::WaitingApproval
            | Self::WaitingForTasks
            | Self::IndeterminateHalt
            | Self::Completed
            | Self::Incomplete
            | Self::Cancelled
            | Self::Stopped
            | Self::Interrupted
            | Self::ReviewPending
            | Self::ConflictPreserved
            | Self::Failed => false,
        }
    }

    /// Returns `true` when `self` must be excluded from unread-done thread indicators.
    #[must_use]
    pub const fn is_unread_done_excluded(self) -> bool {
        match self {
            Self::Running
            | Self::WaitingApproval
            | Self::WaitingForTasks
            | Self::BackoffWait
            | Self::SleepPaused
            | Self::IndeterminateHalt
            | Self::Cancelled => true,
            Self::Completed
            | Self::Incomplete
            | Self::Stopped
            | Self::Interrupted
            | Self::ReviewPending
            | Self::ConflictPreserved
            | Self::Failed => false,
        }
    }

    /// Returns `true` when a worktree owned by a run in `self` must be protected from GC.
    #[must_use]
    pub const fn is_worktree_protected(self) -> bool {
        match self {
            Self::Running
            | Self::WaitingApproval
            | Self::WaitingForTasks
            | Self::BackoffWait
            | Self::SleepPaused
            | Self::IndeterminateHalt
            | Self::Stopped
            | Self::ReviewPending
            | Self::ConflictPreserved => true,
            Self::Completed
            | Self::Incomplete
            | Self::Cancelled
            | Self::Interrupted
            | Self::Failed => false,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sql_list_for(pred: fn(RunStatus) -> bool) -> String {
        ALL_RUN_STATUSES
            .iter()
            .copied()
            .filter(|s| pred(*s))
            .map(|s| format!("'{}'", s.as_str()))
            .collect::<Vec<_>>()
            .join(", ")
    }

    #[test]
    fn sql_status_lists_match_exhaustive_predicates() {
        assert_eq!(
            ACTIVE_RUN_STATUS_SQL_LIST,
            sql_list_for(RunStatus::is_active)
        );
        assert_eq!(
            DAEMON_KEEP_ALIVE_RUN_STATUS_SQL_LIST,
            sql_list_for(RunStatus::is_daemon_keep_alive)
        );
        assert_eq!(
            UNREAD_DONE_EXCLUDED_RUN_STATUS_SQL_LIST,
            sql_list_for(RunStatus::is_unread_done_excluded)
        );
        assert_eq!(
            WORKTREE_PROTECTED_RUN_STATUS_SQL_LIST,
            sql_list_for(RunStatus::is_worktree_protected)
        );
    }

    #[test]
    fn parked_and_unread_classifications_cover_waiting_states() {
        assert!(RunStatus::WaitingApproval.is_parked_cancellable());
        assert!(RunStatus::WaitingForTasks.is_unread_done_excluded());
        assert!(RunStatus::WaitingForTasks.is_active());
        assert!(!RunStatus::Cancelled.is_resumable());
        assert!(!RunStatus::Completed.is_resumable());
        assert!(!RunStatus::WaitingApproval.is_resumable());
        assert!(RunStatus::Running.is_resumable());
        assert!(RunStatus::BackoffWait.is_resumable());
        assert!(RunStatus::SleepPaused.is_resumable());
    }

    #[test]
    fn terminal_predicates_match_transition_table() {
        for &status in ALL_RUN_STATUSES {
            let allows_any = ALL_RUN_STATUSES.iter().any(|&to| {
                crate::run_machine::transitions::validate_run_status_transition("r", status, to)
                    .is_ok()
            });
            assert_eq!(status.is_terminal(), !allows_any, "status={status:?}");
        }
    }
}
