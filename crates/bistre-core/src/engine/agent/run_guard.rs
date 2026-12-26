//! RAII ownership and commit-first teardown for active agent runs.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};

use crate::events::{emit, emit_logged};
use crate::{AgentRunRecord, BistreResult, EngineEvent, InProcessEngine, broadcast};
use bistre_protocol::lock_or_recover;

impl InProcessEngine {
    pub(super) fn acquire_active_run_guard(
        &self,
        thread: (&str, &str),
        durable_run: AgentRunRecord,
        stream_node_id: String,
        maintenance_permit: tokio::sync::OwnedRwLockReadGuard<()>,
    ) -> BistreResult<Box<ActiveRunGuard>> {
        let (thread_id, title) = thread;
        let run_id = durable_run.id.clone();
        let wake = Arc::new(tokio::sync::Notify::new());
        let services = self.stream_services(&wake)?;
        let (done_tx, cancel_flag, power_lease) =
            self.register_run_handles(thread_id, title, durable_run, &stream_node_id, &wake);
        Ok(Box::new(ActiveRunGuard {
            state: Some(ActiveRunState {
                run_registry: Arc::clone(&self.run_registry),
                active_runs: Arc::clone(&self.active_runs),
                services,
                storage: Arc::clone(&self.storage),
                events_tx: self.events_tx.clone(),
                power: Arc::clone(&self.power),
                cancel_flag,
                thread_id: thread_id.to_owned(),
                run_id,
                stream_node_id,
                maintenance_permit,
                power_lease,
                done_tx,
            }),
        }))
    }
}

/// Owned runtime handles for an active run, consumed once during commit-first teardown.
pub(super) struct ActiveRunState {
    run_registry: Arc<crate::engine::thread_run_registry::ThreadRunRegistry>,
    active_runs: Arc<AtomicU32>,
    pub(super) services: crate::engine_runs::StreamServices,
    pub(super) storage: Arc<bistre_storage::StorageHandle>,
    pub(super) events_tx: broadcast::Sender<EngineEvent>,
    power: Arc<crate::PowerCoordinator>,
    pub(super) cancel_flag: Arc<AtomicBool>,
    pub(super) thread_id: String,
    pub(super) run_id: String,
    pub(super) stream_node_id: String,
    maintenance_permit: tokio::sync::OwnedRwLockReadGuard<()>,
    power_lease: crate::power::PowerRunLease,
    done_tx: Arc<tokio::sync::watch::Sender<bool>>,
}

impl ActiveRunState {
    fn teardown(self, final_node_id: (String, bool, bool), finalize_abandoned: bool) {
        let Self {
            run_registry,
            active_runs,
            services,
            storage,
            events_tx,
            power,
            thread_id,
            run_id,
            maintenance_permit,
            power_lease,
            done_tx,
            ..
        } = self;

        let (node_id, mut cancelled, mut failed) = final_node_id;
        if finalize_abandoned {
            (cancelled, failed) =
                finalize_abandoned_run(&storage, &events_tx, &thread_id, &run_id, cancelled);
        }

        let fin = EngineEvent::RunFinished {
            thread_id: thread_id.clone(),
            node_id,
            cancelled,
            failed,
        };
        emit_logged(&storage, &events_tx, Some(thread_id.clone()), fin);

        lock_or_recover(&services.thread_auto_approvals, "approval_memory").end_run(&run_id);
        lock_or_recover(&services.unpriced_allowed, "unpriced_allowed").remove(&thread_id);
        services.host_actions.clear_run(&run_id);
        active_runs.fetch_sub(1, Ordering::SeqCst);

        run_registry.complete_and_remove(&thread_id, &run_id, &done_tx);

        drop(maintenance_permit);
        drop(power_lease);
        let status = power.status();
        emit(&events_tx, EngineEvent::PowerStatusChanged { status });
    }
}

/// Owns all registered handles for an active run from registration through worker completion.
/// Normal exit calls [`ActiveRunGuard::finish`]; any early return, panic, or task abort runs
/// commit-first fallback teardown in [`Drop`] (offloaded via `spawn_blocking` inside Tokio).
pub(super) struct ActiveRunGuard {
    state: Option<ActiveRunState>,
}

impl ActiveRunGuard {
    pub(super) fn state(&self) -> Option<&ActiveRunState> {
        self.state.as_ref()
    }

    #[inline(never)]
    pub(super) fn finish(mut self, final_node_id: (String, bool, bool)) {
        if let Some(state) = self.state.take() {
            state.teardown(final_node_id, false);
        }
    }
}

impl Drop for ActiveRunGuard {
    fn drop(&mut self) {
        let Some(state) = self.state.take() else {
            return;
        };
        let cancelled = state.cancel_flag.load(Ordering::SeqCst);
        let stream_node_id = state.stream_node_id.clone();
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            drop(handle.spawn_blocking(move || {
                state.teardown((stream_node_id, cancelled, !cancelled), true);
            }));
        } else {
            state.teardown((stream_node_id, cancelled, !cancelled), true);
        }
    }
}

fn finalize_abandoned_run(
    storage: &bistre_storage::StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    thread_id: &str,
    run_id: &str,
    cancelled: bool,
) -> (bool, bool) {
    let run = match storage.get_agent_run(run_id) {
        Ok(Some(run)) => run,
        Ok(None) => return (cancelled, !cancelled),
        Err(err) => {
            crate::events::warn_err(
                &err,
                "failed to inspect agent_run during ActiveRunGuard drop",
            );
            return (cancelled, !cancelled);
        }
    };
    if is_terminal_run_status(run.status) {
        return match run.status {
            bistre_protocol::RunStatus::Cancelled => (true, false),
            bistre_protocol::RunStatus::Failed => (false, true),
            _ => (false, false),
        };
    }
    if is_resumable_parked_status(run.status) {
        return (cancelled, false);
    }
    let (target_status, error_key, label) = if cancelled {
        (
            bistre_protocol::RunStatus::Cancelled,
            None,
            "failed to transition cancelled agent_run to Cancelled",
        )
    } else {
        let error_key = run
            .error_key
            .is_none()
            .then(|| Some(crate::DiagnosticKey::RunInterrupted.as_key().to_owned()));
        (
            bistre_protocol::RunStatus::Failed,
            error_key,
            "failed to transition abnormally terminated agent_run to Failed",
        )
    };
    if let Err(err) = crate::run_machine::transitions::transition_agent_run_emitting(
        storage,
        events_tx,
        Some(thread_id.to_owned()),
        run_id,
        crate::AgentRunUpdate {
            status: Some(target_status),
            error_key,
            ..crate::AgentRunUpdate::default()
        },
        true,
    ) {
        crate::events::warn_err(&err, label);
    }
    (cancelled, !cancelled)
}

const fn is_terminal_run_status(status: bistre_protocol::RunStatus) -> bool {
    matches!(
        status,
        bistre_protocol::RunStatus::Completed
            | bistre_protocol::RunStatus::Incomplete
            | bistre_protocol::RunStatus::Failed
            | bistre_protocol::RunStatus::Cancelled
    )
}

const fn is_resumable_parked_status(status: bistre_protocol::RunStatus) -> bool {
    matches!(
        status,
        bistre_protocol::RunStatus::SleepPaused
            | bistre_protocol::RunStatus::WaitingApproval
            | bistre_protocol::RunStatus::BackoffWait
    )
}
