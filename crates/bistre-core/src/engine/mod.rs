pub(crate) mod background_resume;
pub(crate) mod chat_extras;
pub(crate) mod continuation_plan;
pub(crate) mod continuation_segments;
pub(crate) mod durability;
pub(crate) mod engine_client;
pub(crate) mod engine_extras;
#[cfg(feature = "desktop-ipc")]
pub(crate) mod engine_failover;
pub(crate) mod engine_grounding;
#[cfg(test)]
mod engine_grounding_tests;
pub(crate) mod engine_impl;
pub(crate) mod engine_impl_agent;
pub(crate) mod engine_impl_subagent;
pub(crate) mod engine_queries;
pub(crate) mod engine_rpc;
pub(crate) mod engine_runs;
pub(crate) mod engine_runs_outcome;
mod engine_runs_step;
#[cfg(test)]
pub(crate) mod engine_runs_step_tests;
mod engine_runs_stream;
pub(crate) mod events;
pub(crate) mod prefix;
pub(crate) mod render_projection;
#[cfg(test)]
mod render_projection_tests;
pub(crate) mod run_commit;
pub mod run_machine;
pub(crate) use bistre_protocol::stream_stitch;
pub(crate) mod wallet;
