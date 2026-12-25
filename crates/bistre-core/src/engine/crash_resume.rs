//! Unified crash / power-sleep disposition and incomplete-stream classification.
//!
//! Replaces the legacy 6-tier continuation/resume stack (~2.8k LOC) with one deterministic
//! terminal disposition classifier and incomplete-turn detector anchored to Schema v1 `agent_runs`.

use bistre_protocol::RunStatus;

/// Exhaustive terminal disposition for an agent run.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum RunDisposition {
    Completed,
    Cancelled,
    Interrupted { reason: Option<String> },
    Failed { error_key: String },
}

impl RunDisposition {
    #[must_use]
    pub(crate) const fn run_status(&self) -> RunStatus {
        match self {
            Self::Completed => RunStatus::Completed,
            Self::Cancelled => RunStatus::Cancelled,
            Self::Interrupted { .. } => RunStatus::Interrupted,
            Self::Failed { .. } => RunStatus::Failed,
        }
    }

    #[must_use]
    pub(crate) fn error_key(&self) -> Option<String> {
        match self {
            Self::Completed | Self::Cancelled => None,
            Self::Interrupted { reason } => reason.clone(),
            Self::Failed { error_key } => Some(error_key.clone()),
        }
    }

    #[must_use]
    pub(crate) const fn is_stopped_or_failed(&self) -> bool {
        !matches!(self, Self::Completed)
    }

    #[must_use]
    pub(crate) const fn is_failed(&self) -> bool {
        matches!(self, Self::Failed { .. })
    }

    #[must_use]
    pub(crate) fn classify(
        cancelled: bool,
        failed_key: Option<String>,
        incomplete_reason: Option<bistre_protocol::run_machine::IncompleteReason>,
    ) -> Self {
        if cancelled {
            return Self::Cancelled;
        }
        if let Some(error_key) = failed_key {
            return Self::Failed { error_key };
        }
        if let Some(reason) = incomplete_reason {
            return Self::Interrupted {
                reason: Some(reason.diagnostic_key().as_key().to_owned()),
            };
        }
        Self::Completed
    }
}

/// Classifies whether a completed [`crate::wire_stream::StreamOutcome`] ended incompletely.
#[must_use]
pub(crate) fn classify_incomplete(
    outcome: &crate::wire_stream::StreamOutcome,
) -> Option<bistre_protocol::run_machine::IncompleteReason> {
    use bistre_protocol::run_machine::IncompleteReason;
    if outcome.cancelled {
        return None;
    }
    if outcome.interrupted {
        return Some(IncompleteReason::StreamInterrupted);
    }
    match outcome.finish {
        Some(crate::finish::FinishKind::Length) => Some(IncompleteReason::LengthTruncated),
        Some(crate::finish::FinishKind::ContextWindowExceeded) => {
            Some(IncompleteReason::ContextWindowExceeded)
        }
        _ => {
            if !outcome.thinking_text.trim().is_empty()
                && outcome.full_text.trim().is_empty()
                && outcome.tool_calls.is_empty()
                && outcome.media.is_empty()
            {
                Some(IncompleteReason::ThinkingOnlyStop)
            } else {
                None
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use bistre_protocol::run_machine::IncompleteReason;

    #[test]
    fn disposition_classifies_completed_cancelled_interrupted_and_failed() {
        assert_eq!(
            RunDisposition::classify(false, None, None).run_status(),
            RunStatus::Completed
        );
        assert_eq!(
            RunDisposition::classify(true, Some("err".to_owned()), None).run_status(),
            RunStatus::Cancelled
        );
        assert_eq!(
            RunDisposition::classify(false, Some("provider_request_failed".to_owned()), None)
                .run_status(),
            RunStatus::Failed
        );
        assert_eq!(
            RunDisposition::classify(false, None, Some(IncompleteReason::StreamInterrupted))
                .run_status(),
            RunStatus::Interrupted
        );
    }

    #[test]
    fn classify_incomplete_detects_length_and_thinking_only_stops() {
        let out = crate::wire_stream::StreamOutcome {
            finish: Some(crate::finish::FinishKind::Length),
            ..Default::default()
        };
        assert_eq!(
            classify_incomplete(&out),
            Some(IncompleteReason::LengthTruncated)
        );

        let thinking_only = crate::wire_stream::StreamOutcome {
            thinking_text: "reasoning without output".to_owned(),
            ..Default::default()
        };
        assert_eq!(
            classify_incomplete(&thinking_only),
            Some(IncompleteReason::ThinkingOnlyStop)
        );
    }
}
