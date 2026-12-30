//! Pre-spawn rollback guards for newly created `agent_runs` rows.
//!
//! Ensures any run row created before worker registration transitions atomically to `Failed`
//! if hydration, permit acquisition, or worker spawn returns an error or unwinds.

use std::sync::Arc;

use crate::broadcast;

/// Transitions a newly created `agent_runs` row to `Failed` if worker spawn fails or unwinds.
pub(super) struct PendingRunRollbackGuard<'a> {
    pub(super) storage: &'a bistre_storage::StorageHandle,
    pub(super) events_tx: &'a broadcast::Sender<crate::BroadcastEvent>,
    pub(super) run_id: String,
    pub(super) thread_id: String,
    pub(super) error_key: Option<String>,
    pub(super) armed: bool,
}

impl PendingRunRollbackGuard<'_> {
    pub(super) fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for PendingRunRollbackGuard<'_> {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let error_key = self
            .error_key
            .take()
            .unwrap_or_else(|| crate::DiagnosticKey::RunInterrupted.as_key().to_owned());
        rollback_pending_run(
            self.storage,
            self.events_tx,
            &self.run_id,
            &self.thread_id,
            error_key,
        );
    }
}

/// Unwind-safe rollback guard for async run spawning; offloads fallback rollback onto Tokio's
/// blocking pool if dropped while still armed.
pub(super) struct AsyncPendingRunRollbackGuard {
    pub(super) storage: Arc<bistre_storage::StorageHandle>,
    pub(super) events_tx: broadcast::Sender<crate::BroadcastEvent>,
    pub(super) run_id: String,
    pub(super) thread_id: String,
    pub(super) armed: bool,
}

impl Drop for AsyncPendingRunRollbackGuard {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let (storage, events_tx, run_id, thread_id) = (
            Arc::clone(&self.storage),
            self.events_tx.clone(),
            self.run_id.clone(),
            self.thread_id.clone(),
        );
        let key = crate::DiagnosticKey::RunInterrupted.as_key().to_owned();
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            drop(crate::task_spawn::spawn_blocking_on_erased(
                &handle,
                move || {
                    rollback_pending_run(&storage, &events_tx, &run_id, &thread_id, key);
                },
            ));
        } else {
            rollback_pending_run(&storage, &events_tx, &run_id, &thread_id, key);
        }
    }
}

pub(super) async fn rollback_pending_run_async(
    storage: Arc<bistre_storage::StorageHandle>,
    events_tx: broadcast::Sender<crate::BroadcastEvent>,
    run_id: String,
    thread_id: String,
    error_key: String,
) {
    if let Err(join_err) = crate::off_worker::blocking(move || {
        rollback_pending_run(&storage, &events_tx, &run_id, &thread_id, error_key);
        Ok(())
    })
    .await
    {
        crate::events::warn_err(&join_err, "failed to offload pending agent_run rollback");
    }
}

pub(super) fn rollback_pending_run(
    storage: &bistre_storage::StorageHandle,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    run_id: &str,
    thread_id: &str,
    error_key: String,
) {
    if let Err(tx_err) = crate::run_machine::transitions::transition_non_terminal_run_emitting(
        storage,
        events_tx,
        Some(thread_id.to_owned()),
        run_id,
        crate::AgentRunUpdate {
            status: Some(bistre_protocol::RunStatus::Failed),
            retry_after_ms: Some(None),
            error_key: Some(Some(error_key)),
            ..crate::AgentRunUpdate::default()
        },
        true,
    ) {
        crate::events::warn_err(&tx_err, "failed to roll back unspawned agent_run to Failed");
    }
}
