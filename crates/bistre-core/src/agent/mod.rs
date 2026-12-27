pub(crate) mod agent_approvals;
pub(crate) mod agent_context;
pub(crate) mod agent_tools;
pub(crate) mod approval;
#[cfg(feature = "desktop-host")]
pub(crate) mod bg_task_io;
#[cfg(feature = "desktop-host")]
pub(crate) mod bg_tasks;
#[cfg(feature = "desktop-host")]
pub mod cron;
pub mod goal;
pub mod hooks;
mod indeterminate;
pub(crate) mod prefix;
pub(crate) mod reactive_wakeup;
mod runner;
#[cfg(feature = "desktop-host")]
pub mod shell_exec;
pub(crate) mod shell_launch;
pub(crate) mod shell_prefix_allowlist;
pub(crate) mod spawn_subagent;
pub(crate) mod spawn_subagent_policy;
pub(crate) mod tool_batch;
#[cfg(feature = "desktop-host")]
pub(crate) mod tool_prefetch;

pub(crate) use indeterminate::resolve_indeterminate_run;
pub(crate) use runner::*;

#[cfg(test)]
#[path = "../tests/approval_prefix_tests.rs"]
mod approval_prefix_tests;
