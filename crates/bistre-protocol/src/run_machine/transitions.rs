//! Pure validated `RunStatus` transition table and typed error.

use std::fmt;

use crate::{BistreError, DiagnosticKey, RunStatus};

/// Typed error returned when an illegal `RunStatus` transition is attempted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RunTransitionError {
    pub run_id: String,
    pub from: RunStatus,
    pub to: RunStatus,
}

impl fmt::Display for RunTransitionError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "illegal agent run transition for {}: {} -> {}",
            self.run_id,
            self.from.as_str(),
            self.to.as_str()
        )
    }
}

impl std::error::Error for RunTransitionError {}

impl From<RunTransitionError> for BistreError {
    fn from(err: RunTransitionError) -> Self {
        Self::with_detail(
            DiagnosticKey::InvalidInput,
            format!(
                "invalid_run_transition:{}->{}",
                err.from.as_str(),
                err.to.as_str()
            ),
        )
    }
}

/// Pure transition table validating `from -> to` for durable `RunStatus` values.
pub fn validate_run_status_transition(
    run_id: &str,
    from: RunStatus,
    to: RunStatus,
) -> Result<(), RunTransitionError> {
    use RunStatus as S;
    let allowed = match from {
        S::Running => true,
        S::WaitingApproval | S::WaitingForTasks => matches!(
            to,
            S::Running
                | S::WaitingApproval
                | S::WaitingForTasks
                | S::SleepPaused
                | S::Failed
                | S::Cancelled
                | S::Stopped
                | S::Interrupted
        ),
        S::BackoffWait => matches!(
            to,
            S::Running
                | S::BackoffWait
                | S::SleepPaused
                | S::IndeterminateHalt
                | S::Failed
                | S::Cancelled
                | S::Stopped
                | S::Interrupted
        ),
        S::SleepPaused => matches!(
            to,
            S::Running
                | S::SleepPaused
                | S::BackoffWait
                | S::WaitingApproval
                | S::WaitingForTasks
                | S::IndeterminateHalt
                | S::Completed
                | S::Incomplete
                | S::Failed
                | S::Cancelled
                | S::Stopped
                | S::Interrupted
        ),
        S::IndeterminateHalt => matches!(
            to,
            S::Running
                | S::IndeterminateHalt
                | S::Failed
                | S::Cancelled
                | S::Stopped
                | S::Interrupted
        ),
        S::Stopped => matches!(
            to,
            S::Running | S::Stopped | S::Completed | S::Failed | S::Cancelled
        ),
        S::Interrupted => matches!(
            to,
            S::Running | S::Interrupted | S::Failed | S::Cancelled | S::Stopped
        ),
        S::ReviewPending => matches!(
            to,
            S::ReviewPending
                | S::ConflictPreserved
                | S::Completed
                | S::Failed
                | S::Cancelled
                | S::Stopped
        ),
        S::ConflictPreserved => {
            matches!(
                to,
                S::ConflictPreserved | S::Completed | S::Failed | S::Cancelled | S::Stopped
            )
        }
        S::Completed | S::Incomplete | S::Failed | S::Cancelled => false,
    };
    if allowed {
        Ok(())
    } else {
        Err(RunTransitionError {
            run_id: run_id.to_owned(),
            from,
            to,
        })
    }
}
