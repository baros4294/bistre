//! Power-event reconciliation and worker quiescing for `InProcessEngine`.

use std::collections::HashSet;
use std::sync::Arc;
use std::time::Duration;

use crate::events::emit;
use crate::{BistreResult, EngineEvent, InProcessEngine, SystemPowerEvent, agent, broadcast};

const SUSPEND_QUIESCE_TIMEOUT: Duration = Duration::from_secs(2);
const MS_PER_DAY: i64 = 86_400_000;

impl InProcessEngine {
    #[cfg(any(test, feature = "replay-harness"))]
    pub(super) fn engine_now_unix_ms(&self) -> i64 {
        if let Some(clock) = self.replay.clock.as_ref() {
            return clock.now_unix_ms();
        }
        crate::turn_context::utc_now_unix_ms()
    }

    #[cfg(not(any(test, feature = "replay-harness")))]
    #[expect(
        clippy::unused_self,
        reason = "Matches the replay-harness method signature for callers."
    )]
    pub(super) fn engine_now_unix_ms(&self) -> i64 {
        crate::turn_context::utc_now_unix_ms()
    }

    pub(super) async fn notify_power_event_inner(
        &self,
        event: SystemPowerEvent,
    ) -> BistreResult<u32> {
        let (power, storage, events_tx) = (
            Arc::clone(&self.power),
            Arc::clone(&self.storage),
            self.events_tx.clone(),
        );
        let live_threads = self.live_worker_threads();
        let now_ms = self.engine_now_unix_ms();
        let actions = crate::off_worker::blocking(move || {
            reconcile_power_event_parts(&power, &storage, &events_tx, event, &live_threads, now_ms)
        })
        .await?;
        if matches!(
            event,
            SystemPowerEvent::WillSuspend | SystemPowerEvent::OsTimeoutImminent
        ) {
            self.quiesce_workers_for_suspend_async().await;
        }
        Ok(self.finish_power_reconcile_async(&actions).await)
    }

    /// Reconciles durable runs on cold daemon or app startup using `ReconcileScope::ColdBoot`.
    pub fn reconcile_cold_boot(&self) -> BistreResult<u32> {
        let live_threads = self.live_worker_threads();
        let now_ms = self.engine_now_unix_ms();
        self.power.record_system_event(SystemPowerEvent::DidResume);
        let settings = self.storage.load_settings()?;
        let day_start = now_ms - now_ms.rem_euclid(MS_PER_DAY);
        let spent = self.storage.sum_wallet_spend_since_micros(day_start)?;
        let actions = agent::reconcile_cold_boot_at(
            &self.storage,
            &settings,
            &self.events_tx,
            spent,
            &live_threads,
            now_ms,
        )?;
        Ok(self.finish_power_reconcile(&actions))
    }

    /// Reconciles durable runs and publishes `PowerStatusChanged` without re-broadcasting to
    /// `PowerCoordinator::subscribe()` so OS watcher tasks never feed back into themselves.
    pub fn reconcile_power_event(&self, event: SystemPowerEvent) -> BistreResult<u32> {
        let live_threads = self.live_worker_threads();
        let now_ms = self.engine_now_unix_ms();
        let actions = reconcile_power_event_parts(
            &self.power,
            &self.storage,
            &self.events_tx,
            event,
            &live_threads,
            now_ms,
        )?;
        if matches!(
            event,
            SystemPowerEvent::WillSuspend | SystemPowerEvent::OsTimeoutImminent
        ) {
            self.quiesce_workers_for_suspend_sync();
        }
        Ok(self.finish_power_reconcile(&actions))
    }

    pub(super) fn live_worker_threads(&self) -> HashSet<String> {
        self.run_registry.live_thread_ids()
    }

    fn suspendable_live_threads(&self) -> Vec<String> {
        suspendable_live_threads_with(&self.storage, self.live_worker_threads())
    }

    async fn quiesce_workers_for_suspend_async(&self) {
        let live = self.live_worker_threads();
        if live.is_empty() {
            return;
        }
        let threads = match crate::off_worker::off_worker(&self.storage, move |storage| {
            Ok(suspendable_live_threads_with(storage, live))
        })
        .await
        {
            Ok(threads) => threads,
            Err(err) => {
                crate::events::warn_err(&err, "suspendable live threads lookup offload failed");
                self.live_worker_threads().into_iter().collect()
            }
        };
        let waiters = self.run_registry.signal_suspend_workers(&threads);
        wait_for_quiesce(waiters).await;
    }

    fn quiesce_workers_for_suspend_sync(&self) {
        let threads = self.suspendable_live_threads();
        let waiters = self.run_registry.signal_suspend_workers(&threads);
        #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
        if !waiters.is_empty()
            && let Ok(handle) = tokio::runtime::Handle::try_current()
            && handle.runtime_flavor() == tokio::runtime::RuntimeFlavor::MultiThread
        {
            #[expect(
                clippy::disallowed_methods,
                reason = "Audited synchronous OS suspend callback bridge waiting for worker quiesce."
            )]
            tokio::task::block_in_place(|| {
                handle.block_on(wait_for_quiesce(waiters));
            });
        }
        #[cfg(not(all(feature = "desktop-host", not(target_os = "android"))))]
        drop(waiters);
    }

    async fn finish_power_reconcile_async(&self, actions: &[agent::RecoveryAction]) -> u32 {
        for action in actions {
            match action {
                agent::RecoveryAction::AutoResume { run_id, thread_id }
                | agent::RecoveryAction::WaitUntil {
                    run_id, thread_id, ..
                } => {
                    self.resume_auto_resumed_run_async(run_id, thread_id).await;
                }
                agent::RecoveryAction::BlockedByWalletShield { .. }
                | agent::RecoveryAction::IndeterminateHalt { .. } => {}
            }
        }
        emit(
            &self.events_tx,
            EngineEvent::PowerStatusChanged {
                status: self.power.status(),
            },
        );
        u32::try_from(actions.len()).unwrap_or(u32::MAX)
    }

    fn finish_power_reconcile(&self, actions: &[agent::RecoveryAction]) -> u32 {
        for action in actions {
            match action {
                agent::RecoveryAction::AutoResume { run_id, thread_id }
                | agent::RecoveryAction::WaitUntil {
                    run_id, thread_id, ..
                } => {
                    self.resume_auto_resumed_run(run_id, thread_id);
                }
                agent::RecoveryAction::BlockedByWalletShield { .. }
                | agent::RecoveryAction::IndeterminateHalt { .. } => {}
            }
        }
        emit(
            &self.events_tx,
            EngineEvent::PowerStatusChanged {
                status: self.power.status(),
            },
        );
        u32::try_from(actions.len()).unwrap_or(u32::MAX)
    }
}

fn suspendable_live_threads_with(
    storage: &bistre_storage::StorageHandle,
    live: HashSet<String>,
) -> Vec<String> {
    if live.is_empty() {
        return Vec::new();
    }
    match storage.list_agent_runs(None, true, 100) {
        Ok(runs) => runs
            .into_iter()
            .filter(|run| {
                live.contains(&run.thread_id)
                    && run.status == bistre_protocol::RunStatus::SleepPaused
            })
            .map(|run| run.thread_id)
            .collect(),
        Err(_) => live.into_iter().collect(),
    }
}

async fn wait_for_quiesce(waiters: Vec<tokio::sync::watch::Receiver<bool>>) {
    if waiters.is_empty() {
        return;
    }
    let deadline = tokio::time::Instant::now() + SUSPEND_QUIESCE_TIMEOUT;
    for mut done in waiters {
        if tokio::time::timeout_at(deadline, done.wait_for(|d| *d))
            .await
            .is_err()
        {
            tracing::warn!("live run worker did not quiesce before suspend grace elapsed");
            break;
        }
    }
}

fn reconcile_power_event_parts(
    power: &crate::PowerCoordinator,
    storage: &bistre_storage::StorageHandle,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    event: SystemPowerEvent,
    live_worker_threads: &HashSet<String>,
    now_ms: i64,
) -> BistreResult<Vec<agent::RecoveryAction>> {
    power.record_system_event(event);
    let settings = storage.load_settings()?;
    let day_start = now_ms - now_ms.rem_euclid(MS_PER_DAY);
    let spent = storage.sum_wallet_spend_since_micros(day_start)?;
    agent::handle_power_event_at(
        storage,
        &settings,
        events_tx,
        event,
        spent,
        live_worker_threads,
        now_ms,
    )
}
