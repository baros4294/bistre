//! In-process failover activation when `bistre-daemon` dies and cannot be relaunched.

use std::path::Path;
use std::sync::Arc;

use bistre_ipc_client::locks::WriterLock;
use bistre_protocol::BistreResult;
use tokio::sync::broadcast;

use crate::{EngineEvent, InProcessEngine};

pub(crate) type FailoverSlot = Arc<tokio::sync::RwLock<Option<(Arc<InProcessEngine>, WriterLock)>>>;

async fn open_in_process_after_wipe(
    data_dir: &Path,
) -> BistreResult<(Arc<InProcessEngine>, WriterLock)> {
    let dir = data_dir.to_path_buf();
    let _wiped = crate::off_worker::blocking(move || {
        let lock = WriterLock::try_acquire(&dir)?
            .ok_or_else(|| crate::tool_spill::err_running("data_folder_busy"))?;
        let wiped = crate::data_wipe::run_pending(&dir)?;
        drop(lock);
        Ok(wiped)
    })
    .await?;
    let key = crate::vault_key::resolve_vault_key(data_dir).await;
    let lock = WriterLock::try_acquire(data_dir)?
        .ok_or_else(|| crate::tool_spill::err_running("data_folder_busy"))?;
    Ok((InProcessEngine::open(data_dir, key)?, lock))
}

/// Acquires the folder's `WriterLock` and opens an in-process engine once when the daemon is
/// permanently gone, bridging its events into `events_tx`.
pub(crate) async fn activate_failover(
    data_dir: &Path,
    slot: &FailoverSlot,
    lock: &tokio::sync::Mutex<()>,
    events_tx: &broadcast::Sender<EngineEvent>,
) -> Option<Arc<InProcessEngine>> {
    let _guard = lock.lock().await;
    if let Some((existing, _)) = slot.read().await.as_ref() {
        return Some(Arc::clone(existing));
    }
    let (local, writer_lock) = crate::events::ok_or_warn(
        open_in_process_after_wipe(data_dir).await,
        "in-process failover unavailable while writer lock is held",
    )?;
    let mut rx = local.subscribe_events();
    let tx = events_tx.clone();
    crate::task_spawn::spawn_erased(async move {
        loop {
            match rx.recv().await {
                Ok(event) => {
                    if tx.send(event).is_err() {
                        tracing::trace!("failover event had no subscribers");
                    }
                }
                Err(broadcast::error::RecvError::Lagged(skipped)) => {
                    tracing::warn!(skipped, "failover event bridge lagged");
                }
                Err(broadcast::error::RecvError::Closed) => break,
            }
        }
    });
    tracing::warn!("daemon unreachable; failed over to in-process engine");
    *slot.write().await = Some((Arc::clone(&local), writer_lock));
    Some(local)
}
