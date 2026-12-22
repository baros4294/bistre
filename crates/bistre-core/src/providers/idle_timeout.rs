//! Monotonic 3-state semantic-delta idle timeout tracker for provider SSE streams.
//!
//! Deadlines advance strictly from the last *semantic delta* (visible text, thinking delta,
//! or tool-call delta) — never on SSE `: ping` keepalives or non-content control frames
//! (`message_start`, `response.created`). Supports bidirectional `InVisibleText <-> InThinking`
//! transitions for interleaved thinking models.

use std::time::Duration;

use bistre_protocol::ReasoningEffort;
use tokio::time::Instant;

/// First-delta idle timeout for standard / adaptive reasoning efforts (300 s).
pub(crate) const IDLE_AWAITING_DEFAULT: Duration = Duration::from_secs(300);
/// First-delta idle timeout for deep reasoning efforts (`high`, `xhigh`, `max`: 600 s).
pub(crate) const IDLE_AWAITING_HIGH_EFFORT: Duration = Duration::from_secs(600);
/// Idle timeout while streaming thinking tokens (240 s).
pub(crate) const IDLE_IN_THINKING: Duration = Duration::from_secs(240);
/// Idle timeout while streaming visible text or tool-call arguments (120 s).
pub(crate) const IDLE_IN_VISIBLE_TEXT: Duration = Duration::from_secs(120);

/// Active semantic phase of an in-flight provider stream.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum IdlePhase {
    /// Before the first semantic delta (thinking, text, or tool-call delta) arrives.
    AwaitingFirstDelta,
    /// Currently receiving thinking/reasoning deltas.
    InThinking,
    /// Currently receiving visible text or tool-call argument deltas.
    InVisibleText,
}

/// Monotonic deadline tracker keyed to semantic stream phases.
#[derive(Debug, Clone)]
pub(crate) struct StreamIdleTracker {
    phase: IdlePhase,
    awaiting_budget: Duration,
    thinking_budget: Duration,
    visible_budget: Duration,
    last_semantic_at: Instant,
    paused_at: Option<Instant>,
}

impl StreamIdleTracker {
    /// Creates a tracker sized for `effort` starting monotonically from `now`.
    #[must_use]
    pub(crate) fn for_effort(effort: &ReasoningEffort, now: Instant) -> Self {
        let is_high = matches!(
            effort,
            ReasoningEffort::High | ReasoningEffort::ExtraHigh | ReasoningEffort::Max
        ) || matches!(
            effort.as_str().trim().to_ascii_lowercase().as_str(),
            "high" | "xhigh" | "max"
        );
        let awaiting_budget = if is_high {
            IDLE_AWAITING_HIGH_EFFORT
        } else {
            IDLE_AWAITING_DEFAULT
        };
        Self {
            phase: IdlePhase::AwaitingFirstDelta,
            awaiting_budget,
            thinking_budget: IDLE_IN_THINKING,
            visible_budget: IDLE_IN_VISIBLE_TEXT,
            last_semantic_at: now,
            paused_at: None,
        }
    }

    /// Updates phase and server-tool pause state after processing one SSE frame.
    pub(crate) fn observe_frame(&mut self, state: &crate::wire_stream::StreamState, before: u64) {
        let now = Instant::now();
        if state.semantic_delta_count > before
            && let Some(phase) = state.last_semantic_phase
        {
            self.on_semantic_phase(phase, now);
        }
        self.sync_server_tool_pause(state.server_tool_active, now);
    }

    /// Synchronizes pause state with `StreamState::server_tool_active`.
    pub(crate) fn sync_server_tool_pause(&mut self, active: bool, now: Instant) {
        if active {
            self.paused_at.get_or_insert(now);
        } else if let Some(started) = self.paused_at.take() {
            self.last_semantic_at += now.saturating_duration_since(started);
        }
    }

    /// Awaits a chunk future, suspending idle timeout while paused for a server-side tool.
    pub(crate) async fn next_chunk<T>(
        &self,
        fut: impl Future<Output = T>,
    ) -> Result<T, tokio::time::error::Elapsed> {
        if self.paused_at.is_some() {
            Ok(fut.await)
        } else {
            tokio::time::timeout_at(self.deadline(), fut).await
        }
    }

    #[cfg(test)]
    #[must_use]
    pub(crate) const fn is_paused(&self) -> bool {
        self.paused_at.is_some()
    }

    /// Records a thinking delta (supports `AwaitingFirstDelta -> InThinking` and
    /// interleaved `InVisibleText -> InThinking`).
    pub(crate) fn on_thinking_delta(&mut self, now: Instant) {
        self.paused_at = None;
        self.phase = IdlePhase::InThinking;
        self.last_semantic_at = now;
    }

    /// Records a visible text or tool-call argument delta (supports
    /// `AwaitingFirstDelta -> InVisibleText` and `InThinking -> InVisibleText`).
    pub(crate) fn on_visible_delta(&mut self, now: Instant) {
        self.paused_at = None;
        self.phase = IdlePhase::InVisibleText;
        self.last_semantic_at = now;
    }

    /// Updates phase and semantic timestamp from a semantic phase reported by `StreamState`.
    pub(crate) fn on_semantic_phase(&mut self, phase: IdlePhase, now: Instant) {
        match phase {
            IdlePhase::InThinking => self.on_thinking_delta(now),
            IdlePhase::InVisibleText => self.on_visible_delta(now),
            IdlePhase::AwaitingFirstDelta => {}
        }
    }

    #[cfg(test)]
    #[must_use]
    pub(crate) const fn phase(&self) -> IdlePhase {
        self.phase
    }

    #[must_use]
    pub(crate) const fn current_budget(&self) -> Duration {
        match self.phase {
            IdlePhase::AwaitingFirstDelta => self.awaiting_budget,
            IdlePhase::InThinking => self.thinking_budget,
            IdlePhase::InVisibleText => self.visible_budget,
        }
    }

    /// Absolute monotonic deadline before the stream is declared idle-timed-out.
    #[must_use]
    pub(crate) fn deadline(&self) -> Instant {
        self.last_semantic_at + self.current_budget()
    }

    /// Remaining time until `deadline()` from `now` (`Duration::ZERO` if already expired).
    #[cfg(test)]
    #[must_use]
    pub(crate) fn remaining(&self, now: Instant) -> Duration {
        let effective_now = self.paused_at.unwrap_or(now);
        self.deadline().saturating_duration_since(effective_now)
    }

    /// Returns `true` when `now` has reached or passed the current semantic deadline.
    #[cfg(test)]
    #[must_use]
    pub(crate) fn is_expired(&self, now: Instant) -> bool {
        self.paused_at.is_none() && now >= self.deadline()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test(start_paused = true)]
    async fn effort_selects_initial_budget_and_transitions_bidirectionally() {
        let t0 = Instant::now();
        let high = StreamIdleTracker::for_effort(&ReasoningEffort::High, t0);
        let xhigh = StreamIdleTracker::for_effort(&ReasoningEffort::ExtraHigh, t0);
        let max = StreamIdleTracker::for_effort(&ReasoningEffort::Max, t0);
        let mut std = StreamIdleTracker::for_effort(&ReasoningEffort::Medium, t0);

        assert_eq!(high.current_budget(), IDLE_AWAITING_HIGH_EFFORT);
        assert_eq!(xhigh.current_budget(), IDLE_AWAITING_HIGH_EFFORT);
        assert_eq!(max.current_budget(), IDLE_AWAITING_HIGH_EFFORT);
        assert_eq!(std.current_budget(), IDLE_AWAITING_DEFAULT);
        assert_eq!(std.phase(), IdlePhase::AwaitingFirstDelta);

        let t1 = t0 + Duration::from_secs(100);
        assert_eq!(std.remaining(t1), Duration::from_secs(200));

        std.on_thinking_delta(t1);
        assert_eq!(std.phase(), IdlePhase::InThinking);
        assert_eq!(std.current_budget(), IDLE_IN_THINKING);
        assert_eq!(std.deadline(), t1 + Duration::from_secs(240));

        let t2 = t1 + Duration::from_secs(50);
        std.on_visible_delta(t2);
        assert_eq!(std.phase(), IdlePhase::InVisibleText);
        assert_eq!(std.current_budget(), IDLE_IN_VISIBLE_TEXT);
        assert_eq!(std.deadline(), t2 + Duration::from_secs(120));

        // Interleaved thinking switches back from visible text to thinking cleanly.
        let t3 = t2 + Duration::from_secs(30);
        std.on_thinking_delta(t3);
        assert_eq!(std.phase(), IdlePhase::InThinking);
        assert_eq!(std.deadline(), t3 + Duration::from_secs(240));
        assert!(!std.is_expired(t3 + Duration::from_secs(239)));
        assert!(std.is_expired(t3 + Duration::from_secs(240)));
    }

    #[tokio::test(start_paused = true)]
    async fn server_tool_pause_freezes_expiration_and_resumes_budget() {
        let t0 = Instant::now();
        let mut tracker = StreamIdleTracker::for_effort(&ReasoningEffort::Medium, t0);
        tracker.on_visible_delta(t0);
        assert_eq!(tracker.current_budget(), IDLE_IN_VISIBLE_TEXT);

        let t1 = t0 + Duration::from_secs(50);
        tracker.sync_server_tool_pause(true, t1);
        assert!(tracker.is_paused());

        // Long server-side tool execution exceeds the 120 s visible-text budget without expiring.
        let t2 = t1 + Duration::from_secs(400);
        assert!(!tracker.is_expired(t2));
        assert_eq!(tracker.remaining(t2), Duration::from_secs(70));

        // After completion, counting resumes with the remaining 70 s.
        tracker.sync_server_tool_pause(false, t2);
        assert!(!tracker.is_paused());
        assert!(!tracker.is_expired(t2 + Duration::from_secs(69)));
        assert!(tracker.is_expired(t2 + Duration::from_secs(70)));
    }
}
