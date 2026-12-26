//! Pure, deterministic lifecycle state machine and wakeup payload formatting for background tasks.
//!
//! State graph:
//! `Queued -> Running { promoted } -> Completing { promoted, exit_code } -> Terminal`
//! `Queued | Running | Completing -> Cancelling { promoted, reason } -> Terminal`

#[cfg(any(test, feature = "desktop-host"))]
use bistre_protocol::BackgroundTaskStatus;

/// Reason a background task transitioned into `Cancelling`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CancelReason {
    UserKill,
    ThreadStop,
    Shutdown,
    #[cfg(any(test, feature = "desktop-host"))]
    SyncCancel,
}

impl CancelReason {
    #[cfg(any(test, feature = "desktop-host"))]
    #[must_use]
    pub(crate) const fn terminal_status(self) -> BackgroundTaskStatus {
        match self {
            Self::UserKill | Self::ThreadStop | Self::Shutdown | Self::SyncCancel => {
                BackgroundTaskStatus::Killed
            }
        }
    }
}

/// Explicit lifecycle phase of a single supervised background task.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum TaskLifecycleState {
    Queued,
    #[cfg(any(test, feature = "desktop-host"))]
    Running {
        promoted: bool,
    },
    #[cfg(any(test, feature = "desktop-host"))]
    Completing {
        promoted: bool,
        exit_code: Option<i32>,
    },
    Cancelling {
        promoted: bool,
        reason: CancelReason,
    },
    #[cfg(any(test, feature = "desktop-host"))]
    Terminal {
        status: BackgroundTaskStatus,
        exit_code: Option<i32>,
        promoted: bool,
    },
}

/// Deterministic input events driving [`TaskLifecycleMachine`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum TaskLifecycleEvent {
    #[cfg(any(test, feature = "desktop-host"))]
    Start {
        promoted: bool,
    },
    #[cfg(any(test, feature = "desktop-host"))]
    Promote,
    RequestCancel {
        reason: CancelReason,
    },
    #[cfg(any(test, feature = "desktop-host"))]
    ChildExited {
        exit_code: Option<i32>,
    },
    #[cfg(any(test, feature = "desktop-host"))]
    PipesDrained,
    #[cfg(any(test, feature = "desktop-host"))]
    AbortCleanup,
}

/// Observable effect produced by a valid state transition.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum TransitionEffect {
    #[cfg(any(test, feature = "desktop-host"))]
    Started {
        promoted: bool,
    },
    #[cfg(any(test, feature = "desktop-host"))]
    Promoted,
    CancelRequested,
    #[cfg(any(test, feature = "desktop-host"))]
    Draining,
    #[cfg(any(test, feature = "desktop-host"))]
    Finalized {
        status: BackgroundTaskStatus,
        exit_code: Option<i32>,
        promoted: bool,
    },
    Noop,
}

/// Deterministic, fail-closed lifecycle state machine for one background task.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct TaskLifecycleMachine {
    state: TaskLifecycleState,
}

impl Default for TaskLifecycleMachine {
    fn default() -> Self {
        Self::new()
    }
}

impl TaskLifecycleMachine {
    #[must_use]
    pub(crate) const fn new() -> Self {
        Self {
            state: TaskLifecycleState::Queued,
        }
    }

    #[cfg(test)]
    #[must_use]
    pub(crate) const fn state(&self) -> TaskLifecycleState {
        self.state
    }

    #[cfg(any(test, feature = "desktop-host"))]
    #[must_use]
    pub(crate) const fn is_promoted(&self) -> bool {
        match self.state {
            TaskLifecycleState::Queued => false,
            TaskLifecycleState::Running { promoted }
            | TaskLifecycleState::Completing { promoted, .. }
            | TaskLifecycleState::Cancelling { promoted, .. }
            | TaskLifecycleState::Terminal { promoted, .. } => promoted,
        }
    }

    #[must_use]
    pub(crate) const fn is_terminal(&self) -> bool {
        #[cfg(any(test, feature = "desktop-host"))]
        {
            matches!(self.state, TaskLifecycleState::Terminal { .. })
        }
        #[cfg(not(any(test, feature = "desktop-host")))]
        {
            let _state = self.state;
            false
        }
    }

    /// Applies one lifecycle event and returns the resulting transition effect.
    pub(crate) fn apply(
        &mut self,
        event: TaskLifecycleEvent,
    ) -> Result<TransitionEffect, &'static str> {
        match event {
            #[cfg(any(test, feature = "desktop-host"))]
            TaskLifecycleEvent::Start { promoted } => self.on_start(promoted),
            #[cfg(any(test, feature = "desktop-host"))]
            TaskLifecycleEvent::Promote => self.on_promote(),
            TaskLifecycleEvent::RequestCancel { reason } => Ok(self.on_cancel(reason)),
            #[cfg(any(test, feature = "desktop-host"))]
            TaskLifecycleEvent::ChildExited { exit_code } => self.on_child_exit(exit_code),
            #[cfg(any(test, feature = "desktop-host"))]
            TaskLifecycleEvent::PipesDrained => self.on_pipes_drained(),
            #[cfg(any(test, feature = "desktop-host"))]
            TaskLifecycleEvent::AbortCleanup => Ok(self.on_abort_cleanup()),
        }
    }

    /// Replays a sequence of lifecycle events from `Queued` for deterministic verification.
    #[cfg(test)]
    pub(crate) fn replay(events: &[TaskLifecycleEvent]) -> Result<Self, &'static str> {
        let mut machine = Self::new();
        for &ev in events {
            let _effect = machine.apply(ev)?;
        }
        Ok(machine)
    }

    #[cfg(any(test, feature = "desktop-host"))]
    fn on_start(&mut self, promoted: bool) -> Result<TransitionEffect, &'static str> {
        if self.state != TaskLifecycleState::Queued {
            return Err("invalid_start_transition");
        }
        self.state = TaskLifecycleState::Running { promoted };
        Ok(TransitionEffect::Started { promoted })
    }

    #[cfg(any(test, feature = "desktop-host"))]
    fn on_promote(&mut self) -> Result<TransitionEffect, &'static str> {
        match self.state {
            TaskLifecycleState::Running { promoted: false } => {
                self.state = TaskLifecycleState::Running { promoted: true };
                Ok(TransitionEffect::Promoted)
            }
            TaskLifecycleState::Running { promoted: true } => Ok(TransitionEffect::Noop),
            TaskLifecycleState::Queued
            | TaskLifecycleState::Completing { .. }
            | TaskLifecycleState::Cancelling { .. }
            | TaskLifecycleState::Terminal { .. } => Err("cannot_promote_non_running"),
        }
    }

    fn on_cancel(&mut self, reason: CancelReason) -> TransitionEffect {
        match self.state {
            TaskLifecycleState::Queued => {
                self.state = TaskLifecycleState::Cancelling {
                    promoted: false,
                    reason,
                };
                TransitionEffect::CancelRequested
            }
            #[cfg(any(test, feature = "desktop-host"))]
            TaskLifecycleState::Running { promoted }
            | TaskLifecycleState::Completing { promoted, .. } => {
                self.state = TaskLifecycleState::Cancelling { promoted, reason };
                TransitionEffect::CancelRequested
            }
            TaskLifecycleState::Cancelling { .. } => TransitionEffect::Noop,
            #[cfg(any(test, feature = "desktop-host"))]
            TaskLifecycleState::Terminal { .. } => TransitionEffect::Noop,
        }
    }

    #[cfg(any(test, feature = "desktop-host"))]
    fn on_child_exit(&mut self, exit_code: Option<i32>) -> Result<TransitionEffect, &'static str> {
        match self.state {
            TaskLifecycleState::Running { promoted } => {
                self.state = TaskLifecycleState::Completing {
                    promoted,
                    exit_code,
                };
                Ok(TransitionEffect::Draining)
            }
            TaskLifecycleState::Cancelling { .. } => Ok(TransitionEffect::Draining),
            TaskLifecycleState::Queued
            | TaskLifecycleState::Completing { .. }
            | TaskLifecycleState::Terminal { .. } => Err("invalid_child_exit_transition"),
        }
    }

    #[cfg(any(test, feature = "desktop-host"))]
    fn on_pipes_drained(&mut self) -> Result<TransitionEffect, &'static str> {
        match self.state {
            TaskLifecycleState::Completing {
                promoted,
                exit_code,
            } => {
                let status = if exit_code == Some(0) {
                    BackgroundTaskStatus::Completed
                } else {
                    BackgroundTaskStatus::Failed
                };
                self.state = TaskLifecycleState::Terminal {
                    status,
                    exit_code,
                    promoted,
                };
                Ok(TransitionEffect::Finalized {
                    status,
                    exit_code,
                    promoted,
                })
            }
            TaskLifecycleState::Cancelling { promoted, reason } => {
                let status = reason.terminal_status();
                self.state = TaskLifecycleState::Terminal {
                    status,
                    exit_code: None,
                    promoted,
                };
                Ok(TransitionEffect::Finalized {
                    status,
                    exit_code: None,
                    promoted,
                })
            }
            TaskLifecycleState::Queued
            | TaskLifecycleState::Running { .. }
            | TaskLifecycleState::Terminal { .. } => Err("invalid_pipes_drained_transition"),
        }
    }

    #[cfg(any(test, feature = "desktop-host"))]
    fn on_abort_cleanup(&mut self) -> TransitionEffect {
        if self.is_terminal() {
            return TransitionEffect::Noop;
        }
        let promoted = self.is_promoted();
        let status = BackgroundTaskStatus::Killed;
        self.state = TaskLifecycleState::Terminal {
            status,
            exit_code: None,
            promoted,
        };
        TransitionEffect::Finalized {
            status,
            exit_code: None,
            promoted,
        }
    }
}

/// Completed background task payload delivered to wake up a paused run.
#[derive(Debug, Clone)]
pub(crate) struct CompletedWakeup {
    pub(crate) kind: WakeupKind,
    pub(crate) id: String,
    #[cfg(feature = "desktop-host")]
    pub(crate) label: String,
    #[cfg(feature = "desktop-host")]
    pub(crate) status: BackgroundTaskStatus,
    #[cfg(feature = "desktop-host")]
    pub(crate) exit_code: Option<i32>,
    #[cfg(feature = "desktop-host")]
    pub(crate) duration_ms: i64,
    #[cfg(feature = "desktop-host")]
    pub(crate) output_tail: String,
    #[cfg(feature = "desktop-host")]
    pub(crate) overflow_path: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum WakeupKind {
    #[cfg(feature = "desktop-host")]
    Shell,
}

impl CompletedWakeup {
    /// Formats a bounded, objective completion summary injected into the resumed turn.
    #[must_use]
    pub(crate) fn format_prompt_block(&self) -> String {
        #[cfg(not(feature = "desktop-host"))]
        {
            match self.kind {}
        }
        #[cfg(feature = "desktop-host")]
        {
            let kind_str = match self.kind {
                WakeupKind::Shell => "Background shell task",
            };
            let exit_part = self
                .exit_code
                .map_or_else(String::new, |c| format!(" (exit code {c})"));
            let mut out = format!(
                "[{kind_str} finished: {} ({}) | status: {}{exit_part} | {} ms]\n",
                self.label,
                self.id,
                self.status.as_str(),
                self.duration_ms
            );
            let tail = self.output_tail.trim();
            if tail.is_empty() {
                out.push_str("(no output)\n");
            } else {
                out.push_str(&crate::tools::untrusted::wrap_untrusted("shell", tail));
                out.push('\n');
            }
            if let Some(path) = &self.overflow_path {
                out.push_str("[Full log saved at ");
                out.push_str(path);
                out.push_str("]\n");
            }
            out
        }
    }
}
