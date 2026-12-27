//! Durable agent run spawning, auto-resume, stopping, and shutdown draining.

use std::collections::HashSet;
use std::sync::Arc;
use std::time::{Duration, Instant};

use super::run_guard::{
    AsyncPendingRunRollbackGuard, PendingRunRollbackGuard, RunWorkerInput,
    rollback_pending_run_async, run_worker_task,
};
use crate::{
    AgentRunRecord, BistreResult, EngineEvent, InProcessEngine, NodeRecord, Uuid, agent, broadcast,
};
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
        self.run_registry.cancel_and_wake_all();
        let mut runs = std::mem::take(&mut *lock_or_recover(&self.run_tasks, "run_tasks"));
        #[cfg(feature = "desktop-host")]
        let (runs_clean, bg_clean, stdio_clean) = {
            let grace = stdio_grace.unwrap_or(crate::mcp_stdio::STDIO_SHUTDOWN_GRACE);
            tokio::join!(
                agent::bg_task_io::drain_join_set(&mut runs, run_drain_timeout, "runs"),
                self.bg_tasks.terminate_all_tasks(run_drain_timeout),
                crate::mcp_stdio::close_all_stdio_sessions_within(grace),
            )
        };
        #[cfg(not(feature = "desktop-host"))]
        let (runs_clean, bg_clean, stdio_clean) = {
            let (runs_clean, bg_clean) = tokio::join!(
                agent::bg_task_io::drain_join_set(&mut runs, run_drain_timeout, "runs"),
                self.bg_tasks.terminate_all_tasks(run_drain_timeout),
            );
            (
                runs_clean,
                bg_clean,
                stdio_grace.is_none() || stdio_grace.is_some(),
            )
        };
        let mut tail_runs = std::mem::take(&mut *lock_or_recover(&self.run_tasks, "run_tasks"));
        let tail_runs_clean = if tail_runs.is_empty() {
            true
        } else {
            let remaining = run_drain_timeout.saturating_sub(shutdown_started.elapsed());
            agent::bg_task_io::drain_join_set(&mut tail_runs, remaining, "tail_runs").await
        };
        let tail_bg_clean = self.bg_tasks.terminate_all_tasks(run_drain_timeout).await;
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
        match prepared {
            Ok((turn, durable_run, parent_node_id, hydration)) => {
                if let Err(err) =
                    self.spawn_hydrated_run_worker(turn, durable_run, parent_node_id, hydration)
                {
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
            Err(err) => {
                self.spawn_tracked_run_task(fail_auto_resume_async(
                    Arc::clone(&self.storage),
                    self.events_tx.clone(),
                    run_id.to_owned(),
                    thread_id.to_owned(),
                    err,
                ));
            }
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
        match prepare_auto_resume_blocking(&deps, run_id, thread_id) {
            Ok((turn, durable_run, parent_node_id, hydration)) => {
                if let Err(err) =
                    self.spawn_hydrated_run_worker(turn, durable_run, parent_node_id, hydration)
                {
                    fail_auto_resume_with(&self.storage, &self.events_tx, run_id, thread_id, &err);
                }
            }
            Err(err) => {
                self.spawn_tracked_run_task(fail_auto_resume_async(
                    Arc::clone(&self.storage),
                    self.events_tx.clone(),
                    run_id.to_owned(),
                    thread_id.to_owned(),
                    err,
                ));
            }
        }
    }

    /// Cancels a live worker on `thread_id` (setting `UserCancel`), or if no worker is live,
    /// transitions any `SleepPaused` durable run on that thread to `Cancelled`.
    pub(crate) fn cancel_active_run_inner(&self, thread_id: &str) -> BistreResult<bool> {
        self.bg_tasks.kill_thread_tasks(thread_id);
        if self.run_registry.cancel_and_wake(thread_id) {
            return Ok(true);
        }
        let mut cancelled_any = false;
        for run in self.storage.list_agent_runs(Some(thread_id), true, 10)? {
            if run.status == bistre_protocol::RunStatus::SleepPaused {
                crate::run_machine::transitions::transition_agent_run_emitting(
                    &self.storage,
                    &self.events_tx,
                    Some(thread_id.to_owned()),
                    &run.id,
                    crate::AgentRunUpdate {
                        status: Some(bistre_protocol::RunStatus::Cancelled),
                        ..crate::AgentRunUpdate::default()
                    },
                    true,
                )?;
                cancelled_any = true;
            }
        }
        Ok(cancelled_any)
    }

    /// Cancels a run still going in `thread_id` and waits, at most
    /// [`crate::PREVIOUS_RUN_STOP_TIMEOUT`], until it has finished and committed, so a new run
    /// (send, edit, regenerate) never overlaps it or commits after it.
    pub(crate) async fn stop_previous_run(&self, thread_id: &str) {
        self.bg_tasks.kill_thread_tasks(thread_id);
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
    }

    fn spawn_hydrated_run_worker(
        &self,
        turn: crate::engine::engine_queries::PreparedTurn,
        durable_run: AgentRunRecord,
        parent_user_node_id: String,
        hydration: crate::run_machine::interpreter::RunMachineHydration,
    ) -> BistreResult<String> {
        let permit = self.try_acquire_maintenance_read("run_store_swap_in_progress")?;
        self.spawn_hydrated_run_worker_with_permit(
            turn,
            durable_run,
            parent_user_node_id,
            hydration,
            permit,
        )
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

fn prepare_auto_resume_blocking(
    deps: &crate::engine::execution_target::ExecutionTargetDeps,
    run_id: &str,
    thread_id: &str,
) -> BistreResult<(
    crate::engine::engine_queries::PreparedTurn,
    AgentRunRecord,
    String,
    crate::run_machine::interpreter::RunMachineHydration,
)> {
    let durable_run = deps
        .storage
        .get_agent_run(run_id)?
        .ok_or_else(|| crate::BistreError::new(crate::DiagnosticKey::StorageNotFound))?;
    let turn = deps.prepare_thread_turn(thread_id, (None, None))?;
    let nodes = deps.storage.list_nodes(thread_id)?;
    let parent_node_id = resolve_latest_branch_node(&nodes, durable_run.root_node_id.as_deref())
        .ok_or_else(|| crate::tool_spill::err_not_found("missing_root_node_for_auto_resume"))?;
    let hydration = crate::run_machine::interpreter::RunMachineHydration::from_run(
        &deps.storage,
        &durable_run,
    )?;
    Ok((turn, durable_run, parent_node_id, hydration))
}

async fn fail_auto_resume_async(
    storage: Arc<bistre_storage::StorageHandle>,
    events_tx: broadcast::Sender<EngineEvent>,
    run_id: String,
    thread_id: String,
    err: crate::BistreError,
) {
    if let Err(join_err) = crate::off_worker::blocking(move || {
        fail_auto_resume_with(&storage, &events_tx, &run_id, &thread_id, &err);
        Ok(())
    })
    .await
    {
        crate::events::warn_err(
            &join_err,
            "failed to offload auto-resume failure transition",
        );
    }
}

pub(crate) fn resolve_latest_branch_node(
    nodes: &[NodeRecord],
    root_id: Option<&str>,
) -> Option<String> {
    let Some(root) = root_id else {
        return nodes.last().map(|n| n.id.clone());
    };
    let mut reachable = HashSet::new();
    reachable.insert(root);
    let mut latest = root.to_owned();
    for node in nodes {
        if node
            .parent_id
            .as_deref()
            .is_some_and(|parent| reachable.contains(parent))
        {
            reachable.insert(node.id.as_str());
            latest.clone_from(&node.id);
        }
    }
    Some(latest)
}

fn fail_auto_resume_with(
    storage: &bistre_storage::StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    run_id: &str,
    thread_id: &str,
    err: &crate::BistreError,
) {
    if let Err(tx_err) = crate::run_machine::transitions::transition_agent_run_emitting(
        storage,
        events_tx,
        Some(thread_id.to_owned()),
        run_id,
        crate::AgentRunUpdate {
            status: Some(bistre_protocol::RunStatus::Failed),
            error_key: Some(Some(err.key.as_key().to_owned())),
            ..crate::AgentRunUpdate::default()
        },
        true,
    ) {
        crate::events::warn_err(
            &tx_err,
            "failed to transition unspawnable auto-resumed run to Failed",
        );
    }
}
