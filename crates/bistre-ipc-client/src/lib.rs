//! Thin local IPC transport connecting desktop UIs to persistent `bistre-daemon` without
//! pulling `bistre-core`, `rusqlite`, `reqwest`, `rustls`, `tiktoken`, or `regex`.
//!
//! Provides:
//! - Owner-verified Named Pipe / Unix Domain Socket streams (`client`)
//! - Persistent multiplexed unary RPC pool with `D5-6` non-replay safety (`pool`)
//! - Single-flight relaunch, crash-loop circuit breaker, protocol handshake,
//!   and cursor-replaying event follower with cancellation (`relaunch`)
//! - Cross-process `StartupLock`, `WriterLock`, and `bundled_daemon_exe` discovery (`locks`)
//! - Thin untyped JSON/binary client (`raw_client::IpcRawClient`) for desktop `bistre-ffi`

pub mod client;
pub mod framing;
mod handshake;
pub mod locks;
pub mod pool;
mod pool_conn;
mod pool_reader;
pub mod raw_client;
pub mod relaunch;
pub use bistre_runtime::task_spawn;

pub(crate) use locks::emit_event;
pub use locks::{CORE_VERSION, DaemonRelauncher, SUBSCRIBE_EVENTS};

#[cfg(test)]
mod upgrade_tests;
