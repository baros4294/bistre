//! Durable agent run spawning, auto-resume, stopping, and shutdown draining.

use std::sync::Arc;
use std::time::{Duration, Instant};

use super::resume_hydration::{
    cancel_parked_runs_for_thread_async, fail_auto_resume_async, fail_auto_resume_with,
    prepare_auto_resume_blocking,
};
use super::run_guard::{
    AsyncPendingRunRollbackGuard, PendingRunRollbackGuard, RunWorkerInput,
    rollback_pending_run_async, run_worker_task,
};
use crate::{AgentRunRecord, BistreResult, InProcessEngine, Uuid, agent};
use bistre_protocol::lock_or_recover;

impl InProcessEngine {
    pub(crate) fn spawn_tracked_run_task<F>(&self, fut: F)
    where
        F: Future<Output = ()> + Send + 'static,
    {
        let mut tasks = lock_or_recover(&self.run_tasks, "run_tasks");
        // Reap finished tasks so the set stays bounded by live runs and completion watchers.
        while tasks.try_join_next().is_some() {}
        tasks.spawn(fut);
    }

    pub(crate) async fn shutdown_inner_with_timeouts(
        &self,
        run_drain_timeout: Duration,
        stdio_grace: Option<Duration>,
    ) -> BistreResult<()> {
        let shutdown_started = Instant::now();
        if let Some(live_voice) = self.live_voice.get() {
            live_voice.stop_all();
        }
        if let Some(local_stt) = self.local_stt.get() {
            local_stt.unload().await;
        }
        self.run_registry.cancel_and_wake_all();
        let mut runs = std::mem::take(&mut *lock_or_recover(&self.run_tasks, "run_tasks"));
        #[cfg(feature = "desktop-host")]
        let (runs_clean, bg_clean, stdio_clean) = {
            let grace = stdio_grace.unwrap_or(crate::mcp_stdio::STDIO_SHUTDOWN_GRACE);
            tokio::join!(
                crate::task_spawn::drain_join_set(&mut runs, run_drain_timeout, "runs"),
                async {
                    match self.bg_tasks_if_init() {
                        Some(bg) => bg.terminate_all_tasks(run_drain_timeout).await,
                        None => true,
                    }
                },
                crate::mcp_stdio::close_all_stdio_sessions_within(grace),
            )
        };
        #[cfg(not(feature = "desktop-host"))]
        let (runs_clean, bg_clean, stdio_clean) = {
            let runs_clean =
                crate::task_spawn::drain_join_set(&mut runs, run_drain_timeout, "runs").await;
            (
                runs_clean,
                true,
                stdio_grace.is_none() || stdio_grace.is_some(),
            )
        };
        let mut tail_runs = std::mem::take(&mut *lock_or_recover(&self.run_tasks, "run_tasks"));
        let tail_runs_clean = if tail_runs.is_empty() {
            true
        } else {
            let remaining = run_drain_timeout.saturating_sub(shutdown_started.elapsed());
            crate::task_spawn::drain_join_set(&mut tail_runs, remaining, "tail_runs").await
        };
        #[cfg(feature = "desktop-host")]
        let tail_bg_clean = match self.bg_tasks_if_init() {
            Some(bg) => bg.terminate_all_tasks(run_drain_timeout).await,
            None => true,
        };
        #[cfg(not(feature = "desktop-host"))]
        let tail_bg_clean = true;
        crate::mcp_listen::stop_all();
        if let Some(pricing) = self.pricing.get() {
            pricing.stop_sync().await;
        }
        let clean_teardown =
            runs_clean && bg_clean && stdio_clean && tail_runs_clean && tail_bg_clean;
        crate::off_worker::off_worker(&self.storage, move |storage| {
            storage.shutdown_with_clean_marker(clean_teardown)
        })
        .await?;
        Ok(())
    }

    pub(crate) async fn spawn_prepared_stream_async(
        &self,
        turn: crate::engine::engine_queries::PreparedTurn,
        parent_user_node_id: String,
        origin: agent::RunApprovalPolicy,
    ) -> BistreResult<String> {
        self.await_boot_housekeeping().await;
        let permit = self.try_acquire_maintenance_read("run_store_swap_in_progress")?;
        let params = crate::CreateAgentRunParams {
            thread_id: turn.thread.id.clone(),
            parent_run_id: None,
            root_node_id: Some(parent_user_node_id.clone()),
            mode: turn.thread.mode,
            max_steps: crate::engine_runs::UNLIMITED_RUN_STEPS,
            unattended_policy: origin.policy,
            worktree_path: origin.sandbox.map(|p| p.display().to_string()),
        };
        let events_tx = self.events_tx.clone();
        let (durable_run, hydration) = crate::off_worker::off_worker(&self.storage, move |s| {
            let durable_run = s.create_agent_run(params)?;
            let mut guard = PendingRunRollbackGuard {
                storage: s,
                events_tx: &events_tx,
                run_id: durable_run.id.clone(),
                thread_id: durable_run.thread_id.clone(),
                error_key: None,
                armed: true,
            };
            match crate::run_machine::interpreter::RunMachineHydration::from_run(s, &durable_run) {
                Ok(hydration) => {
                    guard.disarm();
                    Ok((durable_run, hydration))
                }
                Err(err) => {
                    guard.error_key = Some(err.key.as_key().to_owned());
                    Err(err)
                }
            }
        })
        .await?;
        let (run_id, thread_id) = (durable_run.id.clone(), turn.thread.id.clone());
        let mut unwind_guard = AsyncPendingRunRollbackGuard {
            storage: Arc::clone(&self.storage),
            events_tx: self.events_tx.clone(),
            run_id: run_id.clone(),
            thread_id: thread_id.clone(),
            armed: true,
        };
        match self.spawn_hydrated_run_worker_with_permit(
            turn,
            durable_run,
            parent_user_node_id,
            hydration,
            permit,
        ) {
            Ok(pending_id) => {
                unwind_guard.armed = false;
                Ok(pending_id)
            }
            Err(err) => {
                unwind_guard.armed = false;
                rollback_pending_run_async(
                    Arc::clone(&self.storage),
                    self.events_tx.clone(),
                    run_id,
                    thread_id,
                    err.key.as_key().to_owned(),
                )
                .await;
                Err(err)
            }
        }
    }

    #[cfg(test)]
    pub(crate) fn spawn_prepared_stream(
        &self,
        turn: crate::engine::engine_queries::PreparedTurn,
        parent_user_node_id: String,
        origin: agent::RunApprovalPolicy,
    ) -> BistreResult<String> {
        let permit = self.try_acquire_maintenance_read("run_store_swap_in_progress")?;
        let durable_run = self.storage.create_agent_run(crate::CreateAgentRunParams {
            thread_id: turn.thread.id.clone(),
            parent_run_id: None,
            root_node_id: Some(parent_user_node_id.clone()),
            mode: turn.thread.mode,
            max_steps: crate::engine_runs::UNLIMITED_RUN_STEPS,
            unattended_policy: origin.policy,
            worktree_path: origin.sandbox.map(|p| p.display().to_string()),
        })?;
        let mut run_guard = PendingRunRollbackGuard {
            storage: &self.storage,
            events_tx: &self.events_tx,
            run_id: durable_run.id.clone(),
            thread_id: turn.thread.id.clone(),
            error_key: None,
            armed: true,
        };
        let spawned = crate::run_machine::interpreter::RunMachineHydration::from_run(
            &self.storage,
            &durable_run,
        )
        .and_then(|hydration| {
            self.spawn_hydrated_run_worker_with_permit(
                turn,
                durable_run,
                parent_user_node_id,
                hydration,
                permit,
            )
        });
        match spawned {
            Ok(pending_id) => {
                run_guard.disarm();
                Ok(pending_id)
            }
            Err(err) => {
                run_guard.error_key = Some(err.key.as_key().to_owned());
                Err(err)
            }
        }
    }

    pub(crate) async fn resume_auto_resumed_run_async(&self, run_id: &str, thread_id: &str) {
        if self.run_registry.is_active(thread_id) {
            return;
        }
        let deps = self.execution_target_deps();
        let (rid, tid) = (run_id.to_owned(), thread_id.to_owned());
        let prepared =
            crate::off_worker::blocking(move || prepare_auto_resume_blocking(&deps, &rid, &tid))
                .await;
        let result = prepared.and_then(|maybe| match maybe {
            Some((turn, durable_run, parent_node_id, hydration)) => {
                self.spawn_auto_resumed_run_worker(turn, durable_run, parent_node_id, hydration)
            }
            None => Ok(None),
        });
        if let Err(err) = result {
            fail_auto_resume_async(
                Arc::clone(&self.storage),
                self.events_tx.clone(),
                run_id.to_owned(),
                thread_id.to_owned(),
                err,
            )
            .await;
        }
    }

    pub(crate) fn resume_auto_resumed_run(&self, run_id: &str, thread_id: &str) {
        if self.run_registry.is_active(thread_id) {
            return;
        }
        if tokio::runtime::Handle::try_current().is_err() {
            let err = crate::BistreError::new(crate::DiagnosticKey::RunInterrupted);
            fail_auto_resume_with(&self.storage, &self.events_tx, run_id, thread_id, &err);
            return;
        }
        let deps = self.execution_target_deps();
        let result =
            prepare_auto_resume_blocking(&deps, run_id, thread_id).and_then(|maybe| match maybe {
                Some((turn, durable_run, parent_node_id, hydration)) => {
                    self.spawn_auto_resumed_run_worker(turn, durable_run, parent_node_id, hydration)
                }
                None => Ok(None),
            });
        if let Err(err) = result {
            fail_auto_resume_with(&self.storage, &self.events_tx, run_id, thread_id, &err);
        }
    }

    /// Cancels a live worker on `thread_id` (setting `UserCancel`), or if no worker is live,
    /// transitions any parked `SleepPaused`, `BackoffWait`, or `IndeterminateHalt` run to
    /// `Cancelled`, clearing `retry_after_ms` and failing unfinished tool intents.
    pub(crate) async fn cancel_active_run_inner(&self, thread_id: &str) -> BistreResult<bool> {
        #[cfg(feature = "desktop-host")]
        if let Some(bg) = self.bg_tasks_if_init() {
            bg.kill_thread_tasks(thread_id);
        }
        if self.run_registry.cancel_and_wake(thread_id) {
            return Ok(true);
        }
        let now_ms = self.engine_now_unix_ms();
        cancel_parked_runs_for_thread_async(&self.storage, &self.events_tx, thread_id, now_ms).await
    }

    /// Cancels a run still going in `thread_id` and waits, at most
    /// [`crate::PREVIOUS_RUN_STOP_TIMEOUT`], until it has finished and committed, then cancels
    /// any parked `SleepPaused`, `BackoffWait`, or `IndeterminateHalt` runs in SQLite so a new
    /// run or thread mutation (send, edit, regenerate, continue, delete, clear) never overlaps
    /// an earlier run.
    pub(crate) async fn stop_previous_run(&self, thread_id: &str) -> BistreResult<()> {
        #[cfg(feature = "desktop-host")]
        if let Some(bg) = self.bg_tasks_if_init() {
            bg.kill_thread_tasks(thread_id);
        }
        if let Some(mut done) = self.run_registry.cancel_wake_and_waiter(thread_id)
            && tokio::time::timeout(crate::PREVIOUS_RUN_STOP_TIMEOUT, done.wait_for(|d| *d))
                .await
                .is_err()
        {
            tracing::warn!(
                thread_id,
                "previous run did not stop in time; starting the new run anyway"
            );
        }
        let now_ms = self.engine_now_unix_ms();
        cancel_parked_runs_for_thread_async(&self.storage, &self.events_tx, thread_id, now_ms)
            .await?;
        Ok(())
    }

    fn spawn_auto_resumed_run_worker(
        &self,
        turn: crate::engine::engine_queries::PreparedTurn,
        durable_run: AgentRunRecord,
        parent_user_node_id: String,
        hydration: crate::run_machine::interpreter::RunMachineHydration,
    ) -> BistreResult<Option<String>> {
        let permit = self.try_acquire_maintenance_read("run_store_swap_in_progress")?;
        let pending_id = Uuid::now_v7().to_string();
        let max_steps = durable_run.max_steps;
        let Some(guard) = self.try_acquire_active_run_guard_if_vacant(
            (&turn.thread.id, &turn.thread.title),
            durable_run,
            pending_id.clone(),
            permit,
        )?
        else {
            return Ok(None);
        };
        let input = Box::new(RunWorkerInput {
            provider: turn.provider,
            api_key: turn.api_key,
            model: turn.model,
            system_prompt: turn.system_prompt,
            gen_params: turn.gen_params,
            stateless_default: turn.stateless_default,
            parent_user_node_id,
            max_steps,
            hydration,
        });
        self.spawn_tracked_run_task(run_worker_task(guard, input));
        Ok(Some(pending_id))
    }

    fn spawn_hydrated_run_worker_with_permit(
        &self,
        turn: crate::engine::engine_queries::PreparedTurn,
        durable_run: AgentRunRecord,
        parent_user_node_id: String,
        hydration: crate::run_machine::interpreter::RunMachineHydration,
        maintenance_permit: tokio::sync::OwnedRwLockReadGuard<()>,
    ) -> BistreResult<String> {
        let pending_id = Uuid::now_v7().to_string();
        let max_steps = durable_run.max_steps;
        let guard = self.acquire_active_run_guard(
            (&turn.thread.id, &turn.thread.title),
            durable_run,
            pending_id.clone(),
            maintenance_permit,
        )?;
        let input = Box::new(RunWorkerInput {
            provider: turn.provider,
            api_key: turn.api_key,
            model: turn.model,
            system_prompt: turn.system_prompt,
            gen_params: turn.gen_params,
            stateless_default: turn.stateless_default,
            parent_user_node_id,
            max_steps,
            hydration,
        });

        self.spawn_tracked_run_task(run_worker_task(guard, input));

        Ok(pending_id)
    }
}
