#[cfg(feature = "daemon-server")]
pub(crate) mod daemon_events;
#[cfg(feature = "daemon-server")]
mod daemon_handshake;
#[cfg(feature = "daemon-server")]
pub mod daemon_launch;
#[cfg(feature = "daemon-server")]
pub mod daemon_serve;
#[cfg(feature = "daemon-server")]
pub(crate) mod host_rpc;
#[cfg(feature = "daemon-server")]
pub use bistre_ipc_client::client as ipc_client;
#[cfg(feature = "desktop-ipc")]
pub(crate) use bistre_ipc_client::{pool as ipc_pool, relaunch as ipc_relaunch};
pub(crate) mod off_worker;
pub mod power;
