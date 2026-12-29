pub(crate) mod agent_dispatch;
mod client;
pub(crate) mod http_era_store;
mod http_session;
mod http_session_lifecycle;
mod http_sse;
mod http_transport;
pub(crate) mod mcp_engine;
pub(crate) mod mcp_era;
pub(crate) mod mcp_listen;
mod mcp_listen_wire;
pub(crate) mod mcp_refresh;
pub(crate) mod mcp_registry;
mod mcp_registry_wire;
#[cfg(feature = "desktop-host")]
pub(crate) mod mcp_stdio;
pub(crate) mod mcp_support;
pub(crate) mod mcp_tasks;
pub(crate) mod mcp_vault;
pub(crate) mod mcp_wire;
pub(crate) mod sanitize;
mod sanitize_output;
#[cfg(feature = "desktop-host")]
mod stdio_framing;
#[cfg(feature = "desktop-host")]
mod stdio_io;

pub(crate) use mcp_support as mcp_cancel;

pub use client::*;
pub use sanitize::McpToolCallOutput;

#[cfg(all(test, feature = "desktop-host"))]
mod mcp_hardening_tests;
