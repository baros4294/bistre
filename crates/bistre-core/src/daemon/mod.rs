#[cfg(feature = "desktop-ipc")]
pub(crate) mod daemon_events;
#[cfg(feature = "desktop-ipc")]
pub mod daemon_launch;
#[cfg(feature = "desktop-ipc")]
pub mod daemon_serve;
#[cfg(feature = "desktop-ipc")]
pub(crate) mod host_rpc;
#[cfg(feature = "desktop-ipc")]
pub use bistre_ipc_client::client as ipc_client;
#[cfg(feature = "desktop-ipc")]
pub(crate) use bistre_ipc_client::{pool as ipc_pool, relaunch as ipc_relaunch};
pub(crate) mod off_worker;
pub mod power;
