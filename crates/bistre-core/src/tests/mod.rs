#[path = "agent/agent_memory_scope_tests.rs"]
mod agent_memory_scope_tests;
mod attachment_send_tests;
mod core_tests;
#[cfg(feature = "desktop-ipc")]
mod daemon_ipc_tests;
mod desktop_host_gating_tests;
pub(crate) mod egress_tests;
mod engine;
mod gemini_signature_tests;
#[cfg(feature = "desktop-ipc")]
mod ipc_hardening_tests;
mod lazy_boot_tests;
mod markdown_links_tests;
pub(crate) mod media_pipeline_tests;
mod off_worker_engine_tests;
pub(crate) mod off_worker_rpc_tests;
mod prompt_surface_tests;
mod shutdown_drain_tests;
mod slot_agent_tests;
mod steering;
mod storage_gc_safety_tests;
#[cfg(feature = "desktop-ipc")]
mod storage_ipc_tests;
pub(crate) mod test_support;
mod untrusted_framing_tests;
pub(crate) mod wallet_flow_tests;
mod wallet_resilience_tests;
mod wire_integrity_tests;
mod wire_quirks_replay_tests;
