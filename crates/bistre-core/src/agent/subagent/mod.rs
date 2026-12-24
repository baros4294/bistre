//! Worktree-isolated subagents, adaptive host-RAM scheduling, monotonic privilege attenuation,
//! and symmetric dual-actor resumable control (`4B-2`, `4A-1`).

pub(crate) mod control;
pub(crate) mod journal;
pub(crate) mod profiles;
pub(crate) mod runner;
pub(crate) mod runtime;
pub(crate) mod scheduler;
pub(crate) mod tool_exec;
pub(crate) mod transcript;
pub(crate) mod worktree;
pub(crate) mod worktree_overlay;

pub(crate) use control::{SubagentRuntimeRegistry, reconcile_stopped_transcript};
pub(crate) use scheduler::{AdaptiveScheduler, WorkspaceEnvRegistry};

#[cfg(test)]
mod crash_resilience_tests;
#[cfg(test)]
mod tool_exec_policy_tests;
