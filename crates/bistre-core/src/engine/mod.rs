pub(crate) mod agent;
pub(crate) mod bin_rpc;
mod bin_rpc_codecs;
mod bin_rpc_codecs_harness;
mod bin_rpc_extra;
pub(crate) mod chat_extras;
pub(crate) mod crash_resume;
pub(crate) mod durability;
pub(crate) mod engine_client;
pub(crate) mod engine_extras;
#[cfg(feature = "desktop-ipc")]
pub(crate) mod engine_failover;
pub(crate) mod engine_grounding;
#[cfg(test)]
mod engine_grounding_tests;
pub(crate) mod engine_impl;
mod engine_impl_providers;
pub(crate) mod engine_impl_subagent;
pub(crate) mod engine_queries;
pub(crate) mod engine_rpc;
pub(crate) mod engine_runs;
mod engine_runs_effects;
#[cfg(test)]
mod engine_runs_offload_tests;
pub(crate) mod engine_runs_outcome;
mod engine_runs_step;
mod engine_runs_step_budget;
#[cfg(test)]
pub(crate) mod engine_runs_step_tests;
mod engine_runs_stream;
mod engine_voice;
pub(crate) mod events;
pub(crate) mod execution_target;
pub(crate) mod prefix;
pub(crate) mod render_projection;
#[cfg(test)]
mod render_projection_tests;
pub(crate) mod run_commit;
pub mod run_machine;
pub(crate) use bistre_protocol::stream_stitch;
pub(crate) mod thread_run_registry;
pub(crate) mod thread_snapshot;
pub(crate) mod wallet;
