//! RAII ownership and commit-first teardown for active agent runs.

use std::sync::Arc;
use std::sync::atomic::{AtomicU32, Ordering};

use crate::engine_runs::RunExitOutcome;
use crate::events::{emit, emit_logged};
use crate::providers::{AtomicStopSignal, RunStopReason};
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
        let mut services = self.stream_services(&wake)?;
        services.unpriced_allowed =
            lock_or_recover(&self.unpriced_allowed, "unpriced_allowed").remove(thread_id);
        let (done_tx, stop_signal, power_lease) =
            self.register_run_handles(thread_id, title, durable_run, &stream_node_id, &wake);
        Ok(self.build_active_run_guard(
            thread_id,
            run_id,
            stream_node_id,
            services,
            stop_signal,
            maintenance_permit,
            power_lease,
            done_tx,
        ))
    }

    pub(super) fn try_acquire_active_run_guard_if_vacant(
        &self,
        thread: (&str, &str),
        durable_run: AgentRunRecord,
        stream_node_id: String,
        maintenance_permit: tokio::sync::OwnedRwLockReadGuard<()>,
    ) -> BistreResult<Option<Box<ActiveRunGuard>>> {
        let (thread_id, title) = thread;
        let run_id = durable_run.id.clone();
        let wake = Arc::new(tokio::sync::Notify::new());
        let mut services = self.stream_services(&wake)?;
        let Some((done_tx, stop_signal, power_lease)) = self.try_register_run_handles_if_vacant(
            thread_id,
            title,
            durable_run,
            &stream_node_id,
            &wake,
        ) else {
            return Ok(None);
        };
        services.unpriced_allowed =
            lock_or_recover(&self.unpriced_allowed, "unpriced_allowed").remove(thread_id);
        Ok(Some(self.build_active_run_guard(
            thread_id,
            run_id,
            stream_node_id,
            services,
            stop_signal,
            maintenance_permit,
            power_lease,
            done_tx,
        )))
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "Assembles owned ActiveRunGuard handles after registry acquisition."
    )]
    fn build_active_run_guard(
        &self,
        thread_id: &str,
        run_id: String,
        stream_node_id: String,
        services: crate::engine_runs::StreamServices,
        stop_signal: Arc<AtomicStopSignal>,
        maintenance_permit: tokio::sync::OwnedRwLockReadGuard<()>,
        power_lease: crate::power::PowerRunLease,
        done_tx: Arc<tokio::sync::watch::Sender<bool>>,
    ) -> Box<ActiveRunGuard> {
        Box::new(ActiveRunGuard {
            state: Some(ActiveRunState {
                run_registry: Arc::clone(&self.run_registry),
                active_runs: Arc::clone(&self.active_runs),
                services,
                storage: Arc::clone(&self.storage),
                events_tx: self.events_tx.clone(),
                power: Arc::clone(&self.power),
                stop_signal,
                thread_id: thread_id.to_owned(),
                run_id,
                stream_node_id,
                maintenance_permit,
                power_lease,
                done_tx,
            }),
        })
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
    pub(super) stop_signal: Arc<AtomicStopSignal>,
    pub(super) thread_id: String,
    pub(super) run_id: String,
    pub(super) stream_node_id: String,
    maintenance_permit: tokio::sync::OwnedRwLockReadGuard<()>,
    power_lease: crate::power::PowerRunLease,
    done_tx: Arc<tokio::sync::watch::Sender<bool>>,
}

enum TeardownExit {
    Finished(RunExitOutcome),
    Dropped,
}

impl ActiveRunState {
    fn teardown(self, exit: TeardownExit) {
        let Self {
            run_registry,
            active_runs,
            services,
            storage,
            events_tx,
            power,
            stop_signal,
            thread_id,
            run_id,
            stream_node_id,
            maintenance_permit,
            power_lease,
            done_tx,
        } = self;

        // Detach the registry slot before sampling `stop_signal` and reconciling SQLite so any
        // concurrent `cancel_active_run_inner` either sets `UserCancel` before `detach_slot`
        // (observed below) or sees no slot and cancels parked runs directly in SQLite.
        let detached_slot = run_registry.detach_slot(&thread_id, &run_id, done_tx);
        let stop_reason = stop_signal.load();
        let exit = match exit {
            TeardownExit::Finished(outcome) => outcome,
            TeardownExit::Dropped => {
                let (cancelled, failed) = match stop_reason {
                    RunStopReason::UserCancel => (true, false),
                    RunStopReason::SuspendPause => (false, false),
                    RunStopReason::None => (false, true),
                };
                RunExitOutcome::new(stream_node_id, cancelled, failed)
            }
        };

        let (cancelled, failed) = reconcile_exiting_run(
            &storage,
            &events_tx,
            &thread_id,
            &run_id,
            stop_reason,
            &exit,
        );

        lock_or_recover(&services.thread_auto_approvals, "approval_memory").end_run(&run_id);
        services.host_actions.clear_run(&run_id);
        active_runs.fetch_sub(1, Ordering::SeqCst);
        drop(maintenance_permit);
        drop(power_lease);

        let fin = EngineEvent::RunFinished {
            thread_id: thread_id.clone(),
            node_id: exit.node_id,
            cancelled,
            failed,
        };
        emit_logged(&storage, &events_tx, Some(thread_id), fin);

        let status = power.status();
        emit(&events_tx, EngineEvent::PowerStatusChanged { status });
        detached_slot.complete();
    }
}

/// Owns all registered handles for an active run from registration through worker completion.
/// Both normal exit ([`ActiveRunGuard::finish`]) and early return, panic, or task abort
/// ([`Drop`]) run the same commit-first exit reconciliation in [`ActiveRunState::teardown`]
/// offloaded onto Tokio's blocking pool when invoked on an async thread.
pub(super) struct ActiveRunGuard {
    state: Option<ActiveRunState>,
}

impl ActiveRunGuard {
    pub(super) fn state(&self) -> Option<&ActiveRunState> {
        self.state.as_ref()
    }

    #[inline(never)]
    pub(super) async fn finish(mut self, exit: RunExitOutcome) {
        let Some(state) = self.state.take() else {
            return;
        };
        if let Err(join_err) = crate::off_worker::blocking(move || {
            state.teardown(TeardownExit::Finished(exit));
            Ok(())
        })
        .await
        {
            crate::events::warn_err(&join_err, "failed to offload ActiveRunGuard teardown");
        }
    }
}

impl Drop for ActiveRunGuard {
    fn drop(&mut self) {
        let Some(state) = self.state.take() else {
            return;
        };
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            drop(crate::task_spawn::spawn_blocking_on_erased(
                &handle,
                move || {
                    state.teardown(TeardownExit::Dropped);
                },
            ));
        } else {
            state.teardown(TeardownExit::Dropped);
        }
    }
}

fn reconcile_exiting_run(
    storage: &bistre_storage::StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    thread_id: &str,
    run_id: &str,
    stop_reason: RunStopReason,
    exit: &RunExitOutcome,
) -> (bool, bool) {
    let fallback = (exit.cancelled, exit.failed);
    let run = match storage.get_agent_run(run_id) {
        Ok(Some(run)) => run,
        Ok(None) => return fallback,
        Err(err) => {
            crate::events::warn_err(
                &err,
                "failed to inspect agent_run during ActiveRunGuard teardown",
            );
            return fallback;
        }
    };
    if run.status.is_terminal() {
        return match run.status {
            bistre_protocol::RunStatus::Cancelled => (true, false),
            bistre_protocol::RunStatus::Failed => (false, true),
            _ => (false, false),
        };
    }
    let user_cancelled = exit.cancelled || stop_reason == RunStopReason::UserCancel;
    if !user_cancelled && run.status.is_preserved_exiting() {
        return (false, false);
    }
    let (target_status, error_key, flags, label) = if user_cancelled {
        (
            bistre_protocol::RunStatus::Cancelled,
            None,
            (true, false),
            "failed to transition cancelled agent_run to Cancelled",
        )
    } else if stop_reason == RunStopReason::SuspendPause {
        (
            bistre_protocol::RunStatus::SleepPaused,
            None,
            (false, false),
            "failed to transition suspend-paused agent_run to SleepPaused",
        )
    } else {
        let diag_key = exit
            .error_key
            .unwrap_or(crate::DiagnosticKey::RunInterrupted);
        let error_key = run
            .error_key
            .is_none()
            .then(|| Some(diag_key.as_key().to_owned()));
        (
            bistre_protocol::RunStatus::Failed,
            error_key,
            (false, true),
            "failed to transition unfinished agent_run to Failed",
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
    flags
}

/// Transitions a newly created `agent_runs` row to `Failed` if worker spawn fails or unwinds.
pub(super) struct PendingRunRollbackGuard<'a> {
    pub(super) storage: &'a bistre_storage::StorageHandle,
    pub(super) events_tx: &'a broadcast::Sender<EngineEvent>,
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
    pub(super) events_tx: broadcast::Sender<EngineEvent>,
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
    events_tx: broadcast::Sender<EngineEvent>,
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

pub(super) struct RunWorkerInput {
    pub(super) provider: crate::ProviderProfile,
    pub(super) api_key: crate::KeyRing,
    pub(super) model: String,
    pub(super) system_prompt: String,
    pub(super) gen_params: crate::GenerationParams,
    pub(super) stateless_default: bool,
    pub(super) parent_user_node_id: String,
    pub(super) max_steps: u32,
    pub(super) hydration: crate::run_machine::interpreter::RunMachineHydration,
}

pub(super) async fn run_worker_task(guard: Box<ActiveRunGuard>, input: Box<RunWorkerInput>) {
    let RunWorkerInput {
        provider,
        api_key,
        model,
        system_prompt,
        gen_params,
        stateless_default,
        parent_user_node_id,
        max_steps,
        hydration,
    } = *input;
    let final_node_id = {
        let Some(state) = guard.state() else {
            return;
        };
        Box::pin(crate::engine_runs::execute_durable_stream_loop(
            &state.storage,
            &state.services,
            &state.events_tx,
            &state.stop_signal,
            &state.thread_id,
            &state.run_id,
            parent_user_node_id,
            state.stream_node_id.clone(),
            &provider,
            &api_key,
            &model,
            &system_prompt,
            gen_params,
            stateless_default,
            max_steps,
            hydration,
        ))
        .await
    };
    (*guard).finish(final_node_id).await;
}

fn rollback_pending_run(
    storage: &bistre_storage::StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    run_id: &str,
    thread_id: &str,
    error_key: String,
) {
    if let Err(tx_err) = crate::run_machine::transitions::transition_agent_run_emitting(
        storage,
        events_tx,
        Some(thread_id.to_owned()),
        run_id,
        crate::AgentRunUpdate {
            status: Some(bistre_protocol::RunStatus::Failed),
            error_key: Some(Some(error_key)),
            ..crate::AgentRunUpdate::default()
        },
        true,
    ) {
        crate::events::warn_err(&tx_err, "failed to roll back unspawned agent_run to Failed");
    }
}
