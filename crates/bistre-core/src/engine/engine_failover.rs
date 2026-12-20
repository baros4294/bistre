//! In-process failover activation when `bistre-daemon` dies and cannot be relaunched.

use std::sync::Arc;

use tokio::sync::broadcast;

use crate::EngineEvent;

pub(crate) type FailoverSlot = Arc<
    tokio::sync::RwLock<
        Option<(
            Arc<crate::InProcessEngine>,
            crate::daemon_launch::WriterLock,
        )>,
    >,
>;

/// Acquires the folder's `WriterLock` and opens an in-process engine once when the daemon is
/// permanently gone, bridging its events into `events_tx`.
pub(crate) async fn activate_failover(
    data_dir: &std::path::Path,
    slot: &FailoverSlot,
    lock: &tokio::sync::Mutex<()>,
    events_tx: &broadcast::Sender<EngineEvent>,
) -> Option<Arc<crate::InProcessEngine>> {
    let _guard = lock.lock().await;
    if let Some((existing, _)) = slot.read().await.as_ref() {
        return Some(Arc::clone(existing));
    }
    let key = crate::vault_key::resolve_vault_key(data_dir).await;
    let opened = match crate::daemon_launch::open_in_process(data_dir, key) {
        Ok(engine) => engine,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "in-process failover unavailable while writer lock is held"
            );
            return None;
        }
    };
    let crate::daemon_launch::DesktopEngine::InProcess(local, writer_lock) = opened else {
        return None;
    };
    let mut rx = local.subscribe_events();
    let tx = events_tx.clone();
    tokio::spawn(async move {
        loop {
            match rx.recv().await {
                Ok(event) => crate::events::emit(&tx, event),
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
