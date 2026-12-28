//! Incomplete-stream classification anchored to `bistre_protocol::run_machine::IncompleteReason`.

/// Classifies whether a completed [`crate::wire_stream::StreamOutcome`] ended incompletely.
#[must_use]
pub(crate) fn classify_incomplete(
    outcome: &crate::wire_stream::StreamOutcome,
) -> Option<bistre_protocol::run_machine::IncompleteReason> {
    use bistre_protocol::run_machine::IncompleteReason;
    if outcome.is_cancelled() {
        return None;
    }
    if outcome.is_interrupted() {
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
