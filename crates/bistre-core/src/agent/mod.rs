pub(crate) mod agent_approvals;
pub(crate) mod agent_context;
pub(crate) mod agent_tools;
pub(crate) mod approval;
pub(crate) mod bg_task_io;
pub(crate) mod bg_tasks;
pub mod cron;
pub(crate) mod delegate;
pub mod goal;
pub mod hooks;
pub(crate) mod prefix;
pub(crate) mod reactive_wakeup;
mod runner;
pub mod shell_exec;
pub(crate) mod shell_launch;
pub(crate) mod shell_prefix_allowlist;
pub(crate) mod subagent;
pub(crate) mod subagents;
pub(crate) mod tool_batch;
pub(crate) mod tool_prefetch;

pub(crate) use runner::*;

#[cfg(test)]
#[path = "../tests/approval_prefix_tests.rs"]
mod approval_prefix_tests;
