//! Library surface for `bistre-daemon`: IPC framing server, event streaming, handshake, host
//! RPC dispatch, and single-writer startup lock helpers.

pub mod daemon_events;
pub mod daemon_handshake;
pub mod daemon_serve;
pub mod host_rpc;

/// Single-writer lock and pending-wipe helpers for desktop `bistre-daemon` startup.
pub mod daemon_launch {
    use std::path::Path;

    pub use bistre_ipc_client::locks::{PollBackoff, WriterLock, wait_for_daemon_stop};
    use bistre_protocol::BistreResult;
    use bistre_runtime::errors::err_running;

    /// Runs any pending data wipe under `WriterLock` and immediately drops the lock so subsequent
    /// async Secret Service calls never hold `daemon.lock`.
    pub async fn run_pending_wipe_under_lock(data_dir: &Path) -> BistreResult<bool> {
        let dir = data_dir.to_path_buf();
        bistre_runtime::blocking::blocking(move || {
            let lock =
                WriterLock::try_acquire(&dir)?.ok_or_else(|| err_running("data_folder_busy"))?;
            let wiped = bistre_core::data_wipe::run_pending(&dir)?;
            drop(lock);
            Ok(wiped)
        })
        .await
    }
}
