//! Monotonic 4-state semantic-delta idle timeout tracker for provider SSE streams.
//!
//! Deadlines advance strictly from the last *semantic delta* (visible text, thinking delta,
//! or tool-call delta) or bounded server-tool phase transition, never on SSE `: ping`
//! keepalives or non-content control frames (`message_start`, `response.created`).
//! Supports bidirectional `InVisibleText <-> InThinking` transitions for interleaved
//! thinking models and restores the prior semantic phase after `InServerTool`.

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
/// Idle timeout while waiting on a provider-hosted server tool (600 s).
pub(crate) const IDLE_IN_SERVER_TOOL: Duration = Duration::from_secs(600);

/// Active semantic phase of an in-flight provider stream.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum IdlePhase {
    /// Before the first semantic delta (thinking, text, or tool-call delta) arrives.
    AwaitingFirstDelta,
    /// Currently receiving thinking/reasoning deltas.
    InThinking,
    /// Currently receiving visible text or tool-call argument deltas.
    InVisibleText,
    /// Waiting for a provider-hosted server tool to complete.
    InServerTool,
}

#[cfg(any(test, feature = "replay-harness"))]
impl IdlePhase {
    /// Canonical lowercase label for diagnostics and wire-replay introspection.
    #[must_use]
    pub(crate) const fn as_str(self) -> &'static str {
        match self {
            Self::AwaitingFirstDelta => "awaiting_first_delta",
            Self::InThinking => "in_thinking",
            Self::InVisibleText => "in_visible_text",
            Self::InServerTool => "in_server_tool",
        }
    }
}

/// Monotonic deadline tracker keyed to semantic stream phases.
#[derive(Debug, Clone)]
pub(crate) struct StreamIdleTracker {
    phase: IdlePhase,
    prior_phase: IdlePhase,
    awaiting_budget: Duration,
    thinking_budget: Duration,
    visible_budget: Duration,
    server_tool_budget: Duration,
    last_semantic_at: Instant,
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
            prior_phase: IdlePhase::AwaitingFirstDelta,
            awaiting_budget,
            thinking_budget: IDLE_IN_THINKING,
            visible_budget: IDLE_IN_VISIBLE_TEXT,
            server_tool_budget: IDLE_IN_SERVER_TOOL,
            last_semantic_at: now,
        }
    }

    /// Updates semantic phase and server-tool phase after processing one SSE frame.
    pub(crate) fn observe_frame(&mut self, state: &crate::wire_stream::StreamState, before: u64) {
        let semantic_advanced =
            state.semantic_delta_count > before && state.last_semantic_phase.is_some();
        let active_tool = state.has_active_server_tools();
        let tool_transition = active_tool != (self.phase == IdlePhase::InServerTool);
        if !semantic_advanced && !tool_transition {
            return;
        }
        let now = Instant::now();
        if semantic_advanced && let Some(phase) = state.last_semantic_phase {
            self.on_semantic_phase(phase, now);
        }
        self.observe_server_tool(active_tool, now);
    }

    /// Transitions into `InServerTool` or restores the prior semantic phase on completion.
    pub(crate) fn observe_server_tool(&mut self, active: bool, now: Instant) {
        if active {
            if self.phase != IdlePhase::InServerTool {
                self.prior_phase = self.phase;
                self.phase = IdlePhase::InServerTool;
                self.last_semantic_at = now;
            }
        } else if self.phase == IdlePhase::InServerTool {
            self.phase = self.prior_phase;
            self.last_semantic_at = now;
        }
    }

    /// Awaits a chunk future bounded by the current phase deadline.
    pub(crate) async fn next_chunk<T>(
        &self,
        fut: impl Future<Output = T>,
    ) -> Result<T, tokio::time::error::Elapsed> {
        tokio::time::timeout_at(self.deadline(), fut).await
    }

    /// Records a thinking delta (supports `AwaitingFirstDelta -> InThinking` and
    /// interleaved `InVisibleText -> InThinking`).
    pub(crate) fn on_thinking_delta(&mut self, now: Instant) {
        self.phase = IdlePhase::InThinking;
        self.prior_phase = IdlePhase::InThinking;
        self.last_semantic_at = now;
    }

    /// Records a visible text or tool-call argument delta (supports
    /// `AwaitingFirstDelta -> InVisibleText` and `InThinking -> InVisibleText`).
    pub(crate) fn on_visible_delta(&mut self, now: Instant) {
        self.phase = IdlePhase::InVisibleText;
        self.prior_phase = IdlePhase::InVisibleText;
        self.last_semantic_at = now;
    }

    /// Updates phase and semantic timestamp from a semantic phase reported by `StreamState`.
    pub(crate) fn on_semantic_phase(&mut self, phase: IdlePhase, now: Instant) {
        match phase {
            IdlePhase::InThinking => self.on_thinking_delta(now),
            IdlePhase::InVisibleText => self.on_visible_delta(now),
            IdlePhase::AwaitingFirstDelta | IdlePhase::InServerTool => {}
        }
    }

    #[cfg(any(test, feature = "replay-harness"))]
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
            IdlePhase::InServerTool => self.server_tool_budget,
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
        self.deadline().saturating_duration_since(now)
    }

    /// Returns `true` when `now` has reached or passed the current semantic deadline.
    #[cfg(test)]
    #[must_use]
    pub(crate) fn is_expired(&self, now: Instant) -> bool {
        now >= self.deadline()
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
        assert_eq!(std.deadline(), t1 + Duration::from_mins(4));

        let t2 = t1 + Duration::from_secs(50);
        std.on_visible_delta(t2);
        assert_eq!(std.phase(), IdlePhase::InVisibleText);
        assert_eq!(std.current_budget(), IDLE_IN_VISIBLE_TEXT);
        assert_eq!(std.deadline(), t2 + Duration::from_mins(2));

        // Interleaved thinking switches back from visible text to thinking cleanly.
        let t3 = t2 + Duration::from_secs(30);
        std.on_thinking_delta(t3);
        assert_eq!(std.phase(), IdlePhase::InThinking);
        assert_eq!(std.deadline(), t3 + Duration::from_mins(4));
        assert!(!std.is_expired(t3 + Duration::from_secs(239)));
        assert!(std.is_expired(t3 + Duration::from_mins(4)));
    }

    #[tokio::test(start_paused = true)]
    async fn server_tool_phase_bounds_wait() {
        let t0 = Instant::now();
        let mut tracker = StreamIdleTracker::for_effort(&ReasoningEffort::Medium, t0);
        tracker.on_visible_delta(t0);
        assert_eq!(tracker.current_budget(), IDLE_IN_VISIBLE_TEXT);

        let t1 = t0 + Duration::from_secs(50);
        tracker.observe_server_tool(true, t1);
        assert_eq!(tracker.phase(), IdlePhase::InServerTool);
        assert_eq!(tracker.current_budget(), IDLE_IN_SERVER_TOOL);
        assert_eq!(tracker.deadline(), t1 + IDLE_IN_SERVER_TOOL);

        // Repeated keepalive frames while active must not extend the server-tool deadline.
        tracker.observe_server_tool(true, t1 + Duration::from_secs(200));
        assert_eq!(tracker.deadline(), t1 + IDLE_IN_SERVER_TOOL);
        assert!(!tracker.is_expired(t1 + Duration::from_secs(599)));
        assert!(tracker.is_expired(t1 + IDLE_IN_SERVER_TOOL));
    }

    #[tokio::test(start_paused = true)]
    async fn server_tool_restores_prior_phase() {
        let t0 = Instant::now();
        let mut tracker = StreamIdleTracker::for_effort(&ReasoningEffort::Medium, t0);
        tracker.on_thinking_delta(t0);

        let t1 = t0 + Duration::from_secs(30);
        tracker.observe_server_tool(true, t1);
        assert_eq!(tracker.phase(), IdlePhase::InServerTool);

        // Non-semantic completion restores the prior semantic phase with a fresh deadline.
        let t2 = t1 + Duration::from_secs(250);
        tracker.observe_server_tool(false, t2);
        assert_eq!(tracker.phase(), IdlePhase::InThinking);
        assert_eq!(tracker.deadline(), t2 + IDLE_IN_THINKING);
        assert!(!tracker.is_expired(t2 + Duration::from_secs(239)));
        assert!(tracker.is_expired(t2 + IDLE_IN_THINKING));

        // Semantic delta during InServerTool transitions directly to the new semantic phase.
        let t3 = t2 + Duration::from_secs(10);
        tracker.observe_server_tool(true, t3);
        assert_eq!(tracker.phase(), IdlePhase::InServerTool);
        let t4 = t3 + Duration::from_secs(180);
        tracker.on_visible_delta(t4);
        assert_eq!(tracker.phase(), IdlePhase::InVisibleText);
        assert_eq!(tracker.deadline(), t4 + IDLE_IN_VISIBLE_TEXT);
    }
}
