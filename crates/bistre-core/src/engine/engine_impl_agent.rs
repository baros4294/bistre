//! The engine calls for agent runs, tools, MCP, memory, skills, and schedules
//! (split out of `engine_impl.rs`; `EngineClient` delegates to them).

#[cfg(feature = "desktop-host")]
use crate::cron;
use crate::engine_runs::{execute_durable_stream_loop, utc_day_start_unix_ms, utc_now_unix_ms};
use crate::events::{emit, emit_logged};
use crate::off_worker::{in_place, off_worker};
use crate::{
    AgentRunRecord, BistreResult, BoxFuture, CheckpointMetadata, CronJobRecord, CursorEventRecord,
    EngineEvent, InProcessEngine, MemoryEntryRecord, NodeRecord, Path, PowerGuardStatus,
    RunStepRecord, SteeringLane, SteeringMessage, SystemPowerEvent, ThreadSummary, Uuid, agent,
    broadcast, hooks, mcp, skills,
};
use bistre_protocol::lock_or_recover;

impl InProcessEngine {
    super::engine_impl::async_methods! {
        self.list_agent_runs(thread_id: Option<String>, only_active: bool, limit: u32) -> Vec<AgentRunRecord> => off_worker(&self.storage, move |s| s.list_agent_runs(thread_id.as_deref(), only_active, limit)).await;
        self.list_run_steps(run_id: String) -> Vec<RunStepRecord> => off_worker(&self.storage, move |s| s.list_run_steps(&run_id)).await;
        self.list_pending_steering(thread_id: String) -> Vec<SteeringMessage> => self.storage.list_pending_steering(&thread_id);
        self.delete_steering(steering_id: String) -> () => self.storage.delete_steering_message(steering_id);
        self.enqueue_steering(thread_id: String, content: String, lane: SteeringLane, attachments: Vec<crate::AttachmentInput>, context_items: Vec<bistre_protocol::ResolvedContextItem>) -> SteeringMessage => self.enqueue_steering_inner(&thread_id, &content, lane, &attachments, &context_items);
        self.promote_steering(steering_id: String) -> Option<SteeringMessage> => { let p = self.storage.promote_steering_lane(steering_id, SteeringLane::Steer)?; if let Some(ref m) = p { self.emit_steering_queue_changed(&m.thread_id, true)?; } Ok(p) };
        self.take_steering_message(thread_id: String, steering_id: Option<String>) -> Option<SteeringMessage> => { let p = self.storage.take_pending_steering_message(thread_id.clone(), steering_id)?; if p.is_some() { self.emit_steering_queue_changed(&thread_id, false)?; } Ok(p) };
        self.power_guard_status() -> PowerGuardStatus => Ok(self.power.status());
        self.resolve_indeterminate_run(run_id: String, confirm_completed: bool) -> AgentRunRecord => { let run = agent::resolve_indeterminate_run(&self.storage, &self.events_tx, &run_id, confirm_completed)?; self.resume_auto_resumed_run(&run.id, &run.thread_id); Ok(run) };
        self.replay_events_after(after_cursor: u64, limit: u32) -> Vec<CursorEventRecord> => match self.storage.try_replay_live_events_from_ring(after_cursor, limit) { Some(records) => Ok(records), None => off_worker(&self.storage, move |s| s.replay_persisted_events_after(after_cursor, limit)).await };
        self.latest_event_cursor() -> bistre_protocol::EventStreamCursor => self.storage.latest_event_cursor();
        self.refresh_prices() -> () => { self.pricing.force_refresh(&self.web); Ok(()) };
        self.allow_unpriced_once(thread_id: String) -> () => { lock_or_recover(&self.unpriced_allowed, "unpriced_allowed").insert(thread_id); Ok(()) };
        self.save_provider_overrides(provider_id: String, headers_json: String, body_json: String) -> () => self.save_provider_overrides_inner(&provider_id, &headers_json, &body_json);
        self.pending_tool_approvals() -> Vec<EngineEvent> => Ok(crate::agent_approvals::pending_approval_requests(&self.pending_approvals));
        self.get_context_start_pin(thread_id: String) -> Option<String> => self.storage.get_kv_meta(&format!("thread_context_start:{thread_id}"));
        self.get_kv_meta(key: String) -> Option<String> => self.storage.get_kv_meta(&key);
        self.list_memory_entries(scope: Option<String>) -> Vec<MemoryEntryRecord> => off_worker(&self.storage, move |s| s.list_memory_entries(scope.as_deref())).await;
        self.delete_memory_entry(entry_id: String) -> () => self.storage.delete_memory_entry(entry_id);
        self.discover_skills(thread_id: Option<String>) -> Vec<skills::SkillIndexEntry> => { let dir = self.data_dir.clone(); off_worker(&self.storage, move |s| Ok(skills::discover_skills_for_thread(s, &dir, thread_id.as_deref()))).await };
        self.load_skill_body(thread_id: Option<String>, skill_path: String) -> String => { let dir = self.data_dir.clone(); off_worker(&self.storage, move |s| skills::load_skill_body_for_thread(s, &dir, thread_id.as_deref(), Path::new(&skill_path))).await };
        self.workspace_hooks_status(workspace_root: String) -> Option<hooks::WorkspaceHooksStatus> => in_place(|| self.workspace_hooks_status_inner(Path::new(&workspace_root)));
        self.approve_workspace_hooks(workspace_root: String, digest: String) -> () => in_place(|| self.approve_workspace_hooks_inner(Path::new(&workspace_root), &digest));
        self.list_cron_jobs() -> Vec<CronJobRecord> => off_worker(&self.storage, bistre_storage::StorageHandle::list_cron_jobs).await;
        self.inspect_next_request(thread_id: String, draft: String) -> crate::context_breakdown::InspectedRequest => in_place(|| self.inspect_next_request_inner(&thread_id, &draft));
        self.transcribe_dictation_audio(wav_bytes: Vec<u8>) -> String => self.transcribe_dictation_audio_inner(wav_bytes).await;
        self.list_background_tasks(thread_id: Option<String>, limit: u32) -> Vec<bistre_protocol::BackgroundTaskRecord> => self.bg_tasks.list_tasks(thread_id.as_deref(), usize::try_from(limit).unwrap_or(50));
        self.kill_background_task(task_id: String) -> bool => Ok(self.bg_tasks.kill_task(&task_id));
        self.generate_thread_title(thread_id: String) -> ThreadSummary => self.generate_thread_title_inner(&thread_id).await;
        self.translate_node(thread_id: String, node_id: String, target_language: Option<String>) -> NodeRecord => self.translate_node_inner(&thread_id, &node_id, target_language.as_deref()).await;
        self.list_nodes_window(thread_id: String, before_node_id: Option<String>, limit: usize) -> Vec<NodeRecord> => off_worker(&self.storage, move |s| s.list_nodes_window(&thread_id, before_node_id.as_deref(), limit)).await;
        self.thread_history_rev(thread_id: String) -> i64 => self.thread_history_rev_inner(&thread_id);
        self.set_android_power_state(fgs_active: bool, battery_unrestricted: bool) -> PowerGuardStatus => { self.power.set_android_power_state(fgs_active, battery_unrestricted); let status = self.power.status(); emit(&self.events_tx, EngineEvent::PowerStatusChanged { status: status.clone() }); Ok(status) };
        self.model_context_tokens(provider_id: String, model: String) -> Option<u32> => { let scope = self.catalog_scope(&provider_id)?; let base = self.pricing.snapshot().lookup(&scope, &model); Ok(crate::provider_prefs::load_provider_advanced(&self.storage, &provider_id).context_tokens(&model, base)) };
        self.respond_tool_approval(thread_id: String, run_id: String, call_id: String, response: bistre_protocol::ToolApprovalResponse) -> bool => Ok(crate::agent_tools::deliver_tool_approval(&self.pending_approvals, &crate::agent_tools::ApprovalKey { thread_id, run_id, call_id }, response));
        self.respond_host_action(request_id: String, ok: bool, output_text: String, image_base64: Option<String>) -> bool => Ok(self.host_actions.deliver(&request_id, crate::computer_use::HostActionResponse { ok, output_text, image_base64 }));
        self.list_checkpoints(thread_id: String, limit: u32) -> Vec<CheckpointMetadata> => self.list_checkpoints_metadata(thread_id, limit).await;
        self.set_context_start_pin(thread_id: String, node_id: Option<String>) -> Option<String> => { let key = format!("thread_context_start:{thread_id}"); if let Some(id) = node_id.map(|s| s.trim().to_owned()).filter(|s| !s.is_empty()) { self.storage.set_kv_meta(key, id.clone())?; Ok(Some(id)) } else { self.storage.delete_kv_meta(key)?; Ok(None) } };
        self.upsert_memory_entry(id: Option<String>, scope: String, scope_id: String, key: String, content: String, pinned: bool) -> MemoryEntryRecord => self.storage.upsert_memory_entry(id, scope, scope_id, key, content, None, pinned);
        self.list_thread_grounding(thread_id: String) -> Vec<crate::engine_grounding::NodeGrounding> => self.list_thread_grounding_inner(thread_id).await;
        self.upsert_cron_job(job: CronJobRecord) -> CronJobRecord => upsert_cron_job_impl(&self.storage, job);
        self.delete_cron_job(job_id: String) -> () => delete_cron_job_impl(&self.storage, job_id);
        self.set_mcp_token(server_id: String, token: String) -> () => { let (s, v, t) = (std::sync::Arc::clone(&self.storage), std::sync::Arc::clone(&self.vault), self.mcp_http.clone()); crate::off_worker::blocking(move || mcp::mcp_engine::rotate_mcp_token(&s, &v, &t, &server_id, &token)).await };
        self.has_mcp_token(server_id: String) -> bool => { let v = std::sync::Arc::clone(&self.vault); crate::off_worker::blocking(move || v.contains(&mcp::bearer_vault_key(&server_id))).await };
        self.set_mcp_env_var(server_id: String, key: String, value: String) -> Vec<String> => { let (s, v) = (std::sync::Arc::clone(&self.storage), std::sync::Arc::clone(&self.vault)); crate::off_worker::blocking(move || mcp::mcp_engine::set_mcp_env_var(&s, &v, &server_id, &key, &value)).await };
        self.list_mcp_env_keys(server_id: String) -> Vec<String> => { let s = std::sync::Arc::clone(&self.storage); crate::off_worker::blocking(move || Ok(mcp::mcp_engine::list_mcp_env_keys(&s, &server_id))).await };
        self.discover_mcp_server(server: mcp::McpServerConfig) -> mcp::McpDiscoveryReport => { let r = mcp::discover_mcp_server_with_vault(&self.mcp_http, &server, &self.vault).await?; let sb = self.load_mcp_bearer(&server.id); let eff = crate::mcp_refresh::effective_bearer_token(&self.vault, &server.id, sb.as_deref()); crate::mcp_refresh::store_tools(&self.storage, &server.id, &r.tools, utc_now_unix_ms(), &crate::mcp_refresh::auth_context(eff.as_deref())); Ok(r) };
        self.set_kv_meta(key: String, value: String) -> () => { self.revoke_approvals_for_key(&key); let v = if key == "agent.mcp_servers" { mcp::mcp_engine::prepare_mcp_servers_kv_write(&self.storage, &self.vault, &self.mcp_http, value)? } else { value }; let tray = matches!(key.as_str(), "settings.ui_prefs" | "settings.tray_labels"); self.storage.set_kv_meta(key, v)?; if tray { self.tray_config_changed.notify_waiters(); } Ok(()) };
        self.shutdown() -> () => self.shutdown_inner().await;
        self.notify_power_event(event: SystemPowerEvent) -> u32 => self.notify_power_event_inner(event).await;
        self.context_breakdown(thread_id: String, leaf_node_id: String, draft: String) -> crate::ContextBreakdown => self.context_breakdown_inner(thread_id, leaf_node_id, draft).await;
        self.prune_thread_context(thread_id: String, keep_recent_turns: u32, target_tokens: Option<u64>) -> crate::PruneThreadContextResult => { let prices = self.pricing.snapshot(); let dir = self.data_dir.clone(); off_worker(&self.storage, move |s| { let rates = |m: &str| prices.lookup(&crate::registry::CatalogScope::ANY, m); crate::context_prune::prune_thread_context(s, Some(&dir), &thread_id, keep_recent_turns, target_tokens, &rates) }).await };
    }

    #[cfg(not(feature = "desktop-host"))]
    pub fn start_scheduled_run(&self, _job: CronJobRecord) -> BoxFuture<'_, BistreResult<String>> {
        Box::pin(async { Err(crate::tool_spill::err_invalid("cron_unavailable")) })
    }

    pub(crate) fn emit_steering_queue_changed(
        &self,
        thread_id: &str,
        wake: bool,
    ) -> BistreResult<()> {
        let pending_count =
            u32::try_from(self.storage.list_pending_steering(thread_id)?.len()).unwrap_or(u32::MAX);
        emit_logged(
            &self.storage,
            &self.events_tx,
            Some(thread_id.to_owned()),
            EngineEvent::SteeringQueueChanged {
                thread_id: thread_id.to_owned(),
                pending_count,
            },
        );
        if wake && self.wake_run(thread_id) {
            tracing::debug!(thread_id, "woke suspended run for steer message");
        }
        Ok(())
    }

    async fn notify_power_event_inner(&self, event: SystemPowerEvent) -> BistreResult<u32> {
        if matches!(
            event,
            SystemPowerEvent::WillSuspend | SystemPowerEvent::OsTimeoutImminent
        ) {
            self.quiesce_workers_for_suspend_async().await;
        }
        let (power, storage, events_tx) = (
            std::sync::Arc::clone(&self.power),
            std::sync::Arc::clone(&self.storage),
            self.events_tx.clone(),
        );
        let live_threads = self.live_worker_threads();
        let actions = crate::off_worker::blocking(move || {
            reconcile_power_event_parts(&power, &storage, &events_tx, event, &live_threads)
        })
        .await?;
        Ok(self.finish_power_reconcile(&actions))
    }

    /// Reconciles durable runs and publishes `PowerStatusChanged` without re-broadcasting to
    /// `PowerCoordinator::subscribe()` so OS watcher tasks never feed back into themselves.
    pub fn reconcile_power_event(&self, event: SystemPowerEvent) -> BistreResult<u32> {
        if matches!(
            event,
            SystemPowerEvent::WillSuspend | SystemPowerEvent::OsTimeoutImminent
        ) {
            self.quiesce_workers_for_suspend_sync();
        }
        let live_threads = self.live_worker_threads();
        let actions = reconcile_power_event_parts(
            &self.power,
            &self.storage,
            &self.events_tx,
            event,
            &live_threads,
        )?;
        Ok(self.finish_power_reconcile(&actions))
    }

    fn live_worker_threads(&self) -> std::collections::HashSet<String> {
        self.run_registry.live_thread_ids()
    }

    fn suspendable_live_threads(&self) -> Vec<String> {
        let live = self.live_worker_threads();
        if live.is_empty() {
            return Vec::new();
        }
        let now_ms = utc_now_unix_ms();
        match self.storage.list_agent_runs(None, true, 100) {
            Ok(runs) => runs
                .into_iter()
                .filter(|run| {
                    live.contains(&run.thread_id)
                        && (run.status == bistre_protocol::RunStatus::Running
                            || (run.status == bistre_protocol::RunStatus::BackoffWait
                                && run.retry_after_ms.is_none_or(|t| t <= now_ms)))
                })
                .map(|run| run.thread_id)
                .collect(),
            Err(_) => live.into_iter().collect(),
        }
    }

    fn signal_suspend_workers(
        &self,
        threads: &[String],
    ) -> Vec<tokio::sync::watch::Receiver<bool>> {
        self.run_registry.signal_suspend_workers(threads)
    }

    async fn quiesce_workers_for_suspend_async(&self) {
        let threads = self.suspendable_live_threads();
        let waiters = self.signal_suspend_workers(&threads);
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

    fn quiesce_workers_for_suspend_sync(&self) {
        let threads = self.suspendable_live_threads();
        let waiters = self.signal_suspend_workers(&threads);
        #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
        if !waiters.is_empty()
            && let Ok(handle) = tokio::runtime::Handle::try_current()
            && handle.runtime_flavor() == tokio::runtime::RuntimeFlavor::MultiThread
        {
            tokio::task::block_in_place(|| {
                handle.block_on(async {
                    let deadline = tokio::time::Instant::now() + SUSPEND_QUIESCE_TIMEOUT;
                    for mut done in waiters {
                        if tokio::time::timeout_at(deadline, done.wait_for(|d| *d))
                            .await
                            .is_err()
                        {
                            tracing::warn!(
                                "live run worker did not quiesce before suspend grace elapsed"
                            );
                            break;
                        }
                    }
                });
            });
        }
        #[cfg(not(all(feature = "desktop-host", not(target_os = "android"))))]
        drop(waiters);
    }

    fn finish_power_reconcile(&self, actions: &[agent::RecoveryAction]) -> u32 {
        for action in actions {
            if let agent::RecoveryAction::AutoResume { run_id, thread_id } = action {
                self.resume_auto_resumed_run(run_id, thread_id);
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

    pub(crate) fn load_mcp_bearer(&self, server_id: &str) -> Option<String> {
        let raw = crate::events::ok_or_warn(
            self.vault.get(&mcp::bearer_vault_key(server_id)),
            "mcp bearer lookup failed",
        )?;
        let s = crate::ok_opt(String::from_utf8(raw?.to_vec()))?;
        (!s.trim().is_empty()).then_some(s)
    }

    pub fn subscribe_events(&self) -> broadcast::Receiver<EngineEvent> {
        self.events_tx.subscribe()
    }

    pub(crate) async fn shutdown_inner_with_timeouts(
        &self,
        run_drain_timeout: std::time::Duration,
        stdio_grace: Option<std::time::Duration>,
    ) -> BistreResult<()> {
        self.live_voice.stop_all();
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
        let tail_bg_clean = self.bg_tasks.terminate_all_tasks(run_drain_timeout).await;
        crate::mcp_listen::stop_all();
        self.pricing.stop_sync().await;
        let clean_teardown = runs_clean && bg_clean && stdio_clean && tail_bg_clean;
        self.storage.shutdown_with_clean_marker(clean_teardown)?;
        Ok(())
    }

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
        match self.spawn_run_worker_with_permit(turn, durable_run, parent_user_node_id, permit) {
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

    pub(crate) fn resume_auto_resumed_run(&self, run_id: &str, thread_id: &str) {
        if self.run_registry.is_active(thread_id) {
            return;
        }
        if tokio::runtime::Handle::try_current().is_err() {
            let err = crate::BistreError::new(crate::DiagnosticKey::RunInterrupted);
            fail_auto_resume_with(&self.storage, &self.events_tx, run_id, thread_id, &err);
            return;
        }
        let prepared = (|| -> BistreResult<(
            crate::engine::engine_queries::PreparedTurn,
            AgentRunRecord,
            String,
        )> {
            let durable_run = self
                .storage
                .get_agent_run(run_id)?
                .ok_or_else(|| crate::BistreError::new(crate::DiagnosticKey::StorageNotFound))?;
            let turn = self.prepare_thread_turn(thread_id, (None, None))?;
            let nodes = self.storage.list_nodes(thread_id)?;
            let parent_node_id = resolve_latest_branch_node(
                &nodes,
                durable_run.root_node_id.as_deref(),
            )
            .ok_or_else(|| {
                crate::tool_spill::err_not_found("missing_root_node_for_auto_resume")
            })?;
            Ok((turn, durable_run, parent_node_id))
        })();
        match prepared {
            Ok((turn, durable_run, parent_node_id)) => {
                if let Err(err) = self.spawn_durable_run_worker(turn, durable_run, parent_node_id) {
                    fail_auto_resume_with(&self.storage, &self.events_tx, run_id, thread_id, &err);
                }
            }
            Err(err) => {
                let storage = std::sync::Arc::clone(&self.storage);
                let events_tx = self.events_tx.clone();
                let rid = run_id.to_owned();
                let tid = thread_id.to_owned();
                let mut tasks = lock_or_recover(&self.run_tasks, "run_tasks");
                while tasks.try_join_next().is_some() {}
                tasks.spawn(async move {
                    fail_auto_resume_with(&storage, &events_tx, &rid, &tid, &err);
                });
            }
        }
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
}

#[cfg(feature = "desktop-host")]
fn upsert_cron_job_impl(
    storage: &bistre_storage::StorageHandle,
    mut job: CronJobRecord,
) -> BistreResult<CronJobRecord> {
    if job.next_run_ms <= 0 {
        job.next_run_ms = cron::compute_next_run_unix_ms(&job.schedule_expr, utc_now_unix_ms())?;
    }
    let saved = storage.upsert_cron_job(job)?;
    cron::notify_cron_scheduler();
    Ok(saved)
}

#[cfg(not(feature = "desktop-host"))]
fn upsert_cron_job_impl(
    _storage: &bistre_storage::StorageHandle,
    _job: CronJobRecord,
) -> BistreResult<CronJobRecord> {
    Err(crate::tool_spill::err_invalid("cron_unavailable"))
}

#[cfg(feature = "desktop-host")]
fn delete_cron_job_impl(
    storage: &bistre_storage::StorageHandle,
    job_id: String,
) -> BistreResult<()> {
    storage.delete_cron_job(job_id)?;
    cron::notify_cron_scheduler();
    Ok(())
}

#[cfg(not(feature = "desktop-host"))]
fn delete_cron_job_impl(
    _storage: &bistre_storage::StorageHandle,
    _job_id: String,
) -> BistreResult<()> {
    Err(crate::tool_spill::err_invalid("cron_unavailable"))
}

pub(crate) fn resolve_latest_branch_node(
    nodes: &[NodeRecord],
    root_id: Option<&str>,
) -> Option<String> {
    let Some(root) = root_id else {
        return nodes.last().map(|n| n.id.clone());
    };
    let mut reachable = std::collections::HashSet::new();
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

const SUSPEND_QUIESCE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(2);

fn reconcile_power_event_parts(
    power: &crate::PowerCoordinator,
    storage: &bistre_storage::StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    event: SystemPowerEvent,
    live_worker_threads: &std::collections::HashSet<String>,
) -> BistreResult<Vec<agent::RecoveryAction>> {
    power.record_system_event(event);
    let settings = storage.load_settings()?;
    let spent = storage.sum_wallet_spend_since_micros(utc_day_start_unix_ms())?;
    agent::handle_power_event(
        storage,
        &settings,
        events_tx,
        event,
        spent,
        live_worker_threads,
    )
}

impl InProcessEngine {
    pub(crate) fn spawn_durable_run_worker(
        &self,
        turn: crate::engine::engine_queries::PreparedTurn,
        durable_run: AgentRunRecord,
        parent_user_node_id: String,
    ) -> BistreResult<String> {
        let permit = self.try_acquire_maintenance_read("run_store_swap_in_progress")?;
        self.spawn_run_worker_with_permit(turn, durable_run, parent_user_node_id, permit)
    }

    fn spawn_run_worker_with_permit(
        &self,
        turn: crate::engine::engine_queries::PreparedTurn,
        durable_run: AgentRunRecord,
        parent_user_node_id: String,
        maintenance_permit: tokio::sync::OwnedRwLockReadGuard<()>,
    ) -> BistreResult<String> {
        let pending_id = Uuid::now_v7().to_string();
        let max_steps = durable_run.max_steps;
        let hydration = crate::run_machine::interpreter::RunMachineHydration::from_run(
            &self.storage,
            &durable_run,
        )?;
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

        let mut tasks = lock_or_recover(&self.run_tasks, "run_tasks");
        // Reap finished runs so the set stays bounded by the number of live runs.
        while tasks.try_join_next().is_some() {}
        tasks.spawn(run_worker_task(guard, input));

        Ok(pending_id)
    }

    fn acquire_active_run_guard(
        &self,
        thread: (&str, &str),
        durable_run: AgentRunRecord,
        stream_node_id: String,
        maintenance_permit: tokio::sync::OwnedRwLockReadGuard<()>,
    ) -> BistreResult<Box<ActiveRunGuard>> {
        use std::sync::Arc;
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
struct ActiveRunState {
    run_registry: std::sync::Arc<super::thread_run_registry::ThreadRunRegistry>,
    active_runs: std::sync::Arc<std::sync::atomic::AtomicU32>,
    services: crate::engine_runs::StreamServices,
    storage: std::sync::Arc<bistre_storage::StorageHandle>,
    events_tx: broadcast::Sender<EngineEvent>,
    power: std::sync::Arc<crate::PowerCoordinator>,
    cancel_flag: std::sync::Arc<std::sync::atomic::AtomicBool>,
    thread_id: String,
    run_id: String,
    stream_node_id: String,
    maintenance_permit: tokio::sync::OwnedRwLockReadGuard<()>,
    power_lease: crate::power::PowerRunLease,
    done_tx: std::sync::Arc<tokio::sync::watch::Sender<bool>>,
}

impl ActiveRunState {
    fn teardown(self, final_node_id: (String, bool, bool), finalize_abandoned: bool) {
        use std::sync::atomic::Ordering;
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
struct ActiveRunGuard {
    state: Option<ActiveRunState>,
}

impl ActiveRunGuard {
    #[inline(never)]
    fn finish(mut self, final_node_id: (String, bool, bool)) {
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
        let cancelled = state.cancel_flag.load(std::sync::atomic::Ordering::SeqCst);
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

struct RunWorkerInput {
    provider: crate::ProviderProfile,
    api_key: crate::KeyRing,
    model: String,
    system_prompt: String,
    gen_params: crate::GenerationParams,
    stateless_default: bool,
    parent_user_node_id: String,
    max_steps: u32,
    hydration: crate::run_machine::interpreter::RunMachineHydration,
}

async fn run_worker_task(guard: Box<ActiveRunGuard>, input: Box<RunWorkerInput>) {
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
        let Some(state) = guard.state.as_ref() else {
            return;
        };
        Box::pin(execute_durable_stream_loop(
            &state.storage,
            &state.services,
            &state.events_tx,
            &state.cancel_flag,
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
    (*guard).finish(final_node_id);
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

/// Transitions a newly created `agent_runs` row to `Failed` if worker spawn fails or unwinds.
struct PendingRunRollbackGuard<'a> {
    storage: &'a bistre_storage::StorageHandle,
    events_tx: &'a broadcast::Sender<EngineEvent>,
    run_id: String,
    thread_id: String,
    error_key: Option<String>,
    armed: bool,
}

impl PendingRunRollbackGuard<'_> {
    fn disarm(&mut self) {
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
        if let Err(tx_err) = crate::run_machine::transitions::transition_agent_run_emitting(
            self.storage,
            self.events_tx,
            Some(self.thread_id.clone()),
            &self.run_id,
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
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn discover_and_load_skill_body_confines_thread_roots()
    -> Result<(), Box<dyn std::error::Error>> {
        let data = tempfile::tempdir()?;
        let ws1 = tempfile::tempdir()?;
        let ws2 = tempfile::tempdir()?;
        let outside = tempfile::tempdir()?;
        let engine =
            InProcessEngine::open_for_test(data.path(), crate::http_clients::provider_client()?)?;

        let app_skill_dir = data.path().join("skills").join("app-notes");
        std::fs::create_dir_all(&app_skill_dir)?;
        let app_skill_file = app_skill_dir.join("SKILL.md");
        bistre_protocol::atomic_write_bytes(
            &app_skill_file,
            b"---\nname: app-notes\ndescription: App notes\n---\nApp changelog body.",
        )?;

        let outside_skill = outside.path().join("SKILL.md");
        bistre_protocol::atomic_write_bytes(&outside_skill, b"Should never load")?;

        let app_path = app_skill_file.to_string_lossy().into_owned();
        let outside_path = outside_skill.to_string_lossy().into_owned();

        // App skill discovers and loads even when no workspace root is mounted.
        let discovered_no_ws = engine.discover_skills(None).await?;
        assert!(discovered_no_ws.iter().any(|s| s.name == "app-notes"));
        let app_body = engine.load_skill_body(None, app_path).await?;
        assert!(app_body.contains("App changelog body."));

        // Outside path is rejected with ToolPathDenied even with no workspace root.
        let err_outside = engine
            .load_skill_body(None, outside_path.clone())
            .await
            .map_err(|e| e.key);
        assert_eq!(
            err_outside,
            Err(bistre_protocol::DiagnosticKey::ToolPathDenied)
        );

        // Mounting primary + secondary workspace roots discovers and loads both.
        let ws2_skill_dir = ws2.path().join(".agents").join("skills").join("ws2-check");
        std::fs::create_dir_all(&ws2_skill_dir)?;
        let ws2_skill_file = ws2_skill_dir.join("SKILL.md");
        bistre_protocol::atomic_write_bytes(
            &ws2_skill_file,
            b"---\nname: ws2-check\ndescription: Secondary\n---\nSecondary workspace body.",
        )?;
        engine
            .set_kv_meta(
                "agent.workspace_root".to_owned(),
                ws1.path().display().to_string(),
            )
            .await?;
        engine
            .set_kv_meta(
                "agent.workspace_folders".to_owned(),
                serde_json::to_string(&[ws1.path(), ws2.path()])?,
            )
            .await?;

        let discovered_ws = engine.discover_skills(None).await?;
        assert!(discovered_ws.iter().any(|s| s.name == "ws2-check"));
        let ws2_body = engine
            .load_skill_body(None, ws2_skill_file.to_string_lossy().into_owned())
            .await?;
        assert!(ws2_body.contains("Secondary workspace body."));
        assert_eq!(
            engine
                .load_skill_body(None, outside_path)
                .await
                .map_err(|e| e.key),
            Err(bistre_protocol::DiagnosticKey::ToolPathDenied)
        );
        Ok(())
    }

    #[tokio::test]
    async fn spawn_stream_rolls_back_setup_error() -> Result<(), Box<dyn std::error::Error>> {
        let data = tempfile::tempdir()?;
        let engine =
            InProcessEngine::open_for_test(data.path(), crate::http_clients::provider_client()?)?;
        let provider = engine
            .create_provider(
                "Mock".to_owned(),
                bistre_protocol::ProviderDialect::OpenAi,
                "http://127.0.0.1:1/v1".to_owned(),
                "test-chat-model".to_owned(),
                "openai".to_owned(),
                String::new(),
                Some("sk-test".to_owned()),
            )
            .await?;
        let thread = engine.storage.create_thread(
            None,
            "spawn-rollback",
            bistre_protocol::ThreadMode::Act,
            Some(&provider.id),
            Some("test-chat-model"),
        )?;
        let user_node = engine.storage.append_node(
            thread.id.clone(),
            None,
            bistre_protocol::NodeRole::User,
            "hello".to_owned(),
            None,
        )?;
        let turn = engine.prepare_thread_turn(&thread.id, (None, None))?;
        let active_before = engine.active_runs.load(std::sync::atomic::Ordering::SeqCst);

        engine.http.set_fail_get_for_test(true);
        let err = engine
            .spawn_prepared_stream(turn, user_node.id, agent::RunApprovalPolicy::INTERACTIVE)
            .err()
            .ok_or("expected spawn_prepared_stream failure")?;
        assert_eq!(
            engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
            active_before
        );
        assert!(engine.run_registry.is_empty());
        let runs = engine
            .storage
            .list_agent_runs(Some(&thread.id), false, 10)?;
        assert_eq!(runs.len(), 1);
        let run = runs.first().ok_or("missing agent_runs row")?;
        assert_eq!(run.status, bistre_protocol::RunStatus::Failed);
        assert_eq!(run.error_key.as_deref(), Some(err.key.as_key()));
        Ok(())
    }

    fn setup_guard_test_run(
        engine: &InProcessEngine,
        title: &str,
        node_id: &str,
    ) -> Result<(String, String, Box<ActiveRunGuard>), Box<dyn std::error::Error>> {
        let thread = engine.storage.create_thread(
            None,
            title,
            bistre_protocol::ThreadMode::Act,
            None,
            None,
        )?;
        let run = engine
            .storage
            .create_agent_run(crate::CreateAgentRunParams {
                thread_id: thread.id.clone(),
                parent_run_id: None,
                root_node_id: None,
                mode: bistre_protocol::ThreadMode::Act,
                max_steps: 4,
                unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
                worktree_path: None,
            })?;
        let run_id = run.id.clone();
        let permit = engine.try_acquire_maintenance_read("test_guard")?;
        let guard = engine.acquire_active_run_guard(
            (&thread.id, &thread.title),
            run,
            node_id.to_owned(),
            permit,
        )?;
        Ok((thread.id, run_id, guard))
    }

    fn has_run_finished_event(
        rx: &mut broadcast::Receiver<EngineEvent>,
        thread_id: &str,
        node_id: &str,
        cancelled: bool,
        failed: bool,
    ) -> bool {
        let mut matched = false;
        while let Ok(ev) = rx.try_recv() {
            if matches!(
                ev,
                EngineEvent::RunFinished {
                    thread_id: ref tid,
                    node_id: ref nid,
                    cancelled: c,
                    failed: f,
                } if tid == thread_id && nid == node_id && c == cancelled && f == failed
            ) {
                matched = true;
            }
        }
        matched
    }

    #[tokio::test]
    async fn active_run_guard_unregisters_on_drop() -> Result<(), Box<dyn std::error::Error>> {
        let data = tempfile::tempdir()?;
        let engine =
            InProcessEngine::open_for_test(data.path(), crate::http_clients::provider_client()?)?;
        let mut events_rx = engine.subscribe_events();
        let (thread_id, run_id, guard) = setup_guard_test_run(&engine, "guard-drop", "node-drop")?;
        let mut done_rx = engine
            .run_registry
            .done_receiver(&thread_id)
            .ok_or("missing done_rx")?;
        assert_eq!(
            engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
            1
        );
        drop(guard);
        done_rx.wait_for(|d| *d).await?;

        assert_eq!(
            engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
            0
        );
        assert!(engine.run_registry.is_empty());
        assert!(engine.live_worker_threads().is_empty());
        assert!(has_run_finished_event(
            &mut events_rx,
            &thread_id,
            "node-drop",
            false,
            true
        ));
        let stored = engine
            .storage
            .get_agent_run(&run_id)?
            .ok_or("missing agent_run row")?;
        assert_eq!(stored.status, bistre_protocol::RunStatus::Failed);
        assert_eq!(engine.clean_unused_storage_files().await?, 0);
        Ok(())
    }

    #[tokio::test]
    async fn active_run_guard_finish_cleans_up() -> Result<(), Box<dyn std::error::Error>> {
        let data = tempfile::tempdir()?;
        let engine =
            InProcessEngine::open_for_test(data.path(), crate::http_clients::provider_client()?)?;
        let mut events_rx = engine.subscribe_events();
        let (thread_id, run_id, guard) = setup_guard_test_run(&engine, "guard-finish", "node-fin")?;
        (*guard).finish(("node-final".to_owned(), false, false));

        assert_eq!(
            engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
            0
        );
        assert!(engine.run_registry.is_empty());
        assert!(has_run_finished_event(
            &mut events_rx,
            &thread_id,
            "node-final",
            false,
            false
        ));
        let stored = engine
            .storage
            .get_agent_run(&run_id)?
            .ok_or("missing agent_run row")?;
        assert_eq!(stored.status, bistre_protocol::RunStatus::Running);
        Ok(())
    }

    #[tokio::test]
    async fn active_run_guard_panic_cleans_up() -> Result<(), Box<dyn std::error::Error>> {
        let data = tempfile::tempdir()?;
        let engine =
            InProcessEngine::open_for_test(data.path(), crate::http_clients::provider_client()?)?;
        let mut events_rx = engine.subscribe_events();
        let (thread_id, run_id, guard) =
            setup_guard_test_run(&engine, "guard-panic", "node-panic")?;
        let mut done_rx = engine
            .run_registry
            .done_receiver(&thread_id)
            .ok_or("missing done_rx")?;
        let handle = tokio::spawn(async move {
            let _guard = guard;
            std::panic::resume_unwind(Box::new("simulated worker panic"));
        });
        let join_err = handle.await.err().ok_or("expected panic join error")?;
        assert!(join_err.is_panic());
        done_rx.wait_for(|d| *d).await?;

        assert_eq!(
            engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
            0
        );
        assert!(engine.run_registry.is_empty());
        assert!(engine.live_worker_threads().is_empty());
        assert!(has_run_finished_event(
            &mut events_rx,
            &thread_id,
            "node-panic",
            false,
            true
        ));
        let stored = engine
            .storage
            .get_agent_run(&run_id)?
            .ok_or("missing agent_run row")?;
        assert_eq!(stored.status, bistre_protocol::RunStatus::Failed);
        assert_eq!(engine.clean_unused_storage_files().await?, 0);
        Ok(())
    }

    #[tokio::test]
    async fn active_run_guard_abort_cleans_up() -> Result<(), Box<dyn std::error::Error>> {
        let data = tempfile::tempdir()?;
        let engine =
            InProcessEngine::open_for_test(data.path(), crate::http_clients::provider_client()?)?;
        let mut events_rx = engine.subscribe_events();
        let (thread_id, run_id, guard) =
            setup_guard_test_run(&engine, "guard-abort", "node-abort")?;
        let mut done_rx = engine
            .run_registry
            .done_receiver(&thread_id)
            .ok_or("missing done_rx")?;
        let started = std::sync::Arc::new(tokio::sync::Notify::new());
        let started_tx = std::sync::Arc::clone(&started);
        let mut set = tokio::task::JoinSet::new();
        set.spawn(async move {
            let _guard = guard;
            started_tx.notify_one();
            std::future::pending::<()>().await;
        });
        started.notified().await;
        set.shutdown().await;
        done_rx.wait_for(|d| *d).await?;

        assert_eq!(
            engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
            0
        );
        assert!(engine.run_registry.is_empty());
        assert!(engine.live_worker_threads().is_empty());
        assert!(has_run_finished_event(
            &mut events_rx,
            &thread_id,
            "node-abort",
            false,
            true
        ));
        let stored = engine
            .storage
            .get_agent_run(&run_id)?
            .ok_or("missing agent_run row")?;
        assert_eq!(stored.status, bistre_protocol::RunStatus::Failed);
        assert_eq!(engine.clean_unused_storage_files().await?, 0);
        Ok(())
    }

    #[tokio::test]
    async fn active_run_guard_preserves_newer_run() -> Result<(), Box<dyn std::error::Error>> {
        let data = tempfile::tempdir()?;
        let engine =
            InProcessEngine::open_for_test(data.path(), crate::http_clients::provider_client()?)?;
        let (thread_id, _run1_id, guard1) =
            setup_guard_test_run(&engine, "guard-race", "node-old")?;
        let mut done1_rx = engine
            .run_registry
            .done_receiver(&thread_id)
            .ok_or("missing done1_rx")?;
        let run2 = engine
            .storage
            .create_agent_run(crate::CreateAgentRunParams {
                thread_id: thread_id.clone(),
                parent_run_id: None,
                root_node_id: None,
                mode: bistre_protocol::ThreadMode::Act,
                max_steps: 4,
                unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
                worktree_path: None,
            })?;
        let permit2 = engine.try_acquire_maintenance_read("test_guard_2")?;
        let guard2 = engine.acquire_active_run_guard(
            (&thread_id, "guard-race"),
            run2,
            "node-new".to_owned(),
            permit2,
        )?;
        drop(guard1);
        done1_rx.wait_for(|d| *d).await?;

        assert_eq!(
            engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
            1
        );
        assert!(engine.run_registry.is_active(&thread_id));

        (*guard2).finish(("node-new".to_owned(), false, false));
        assert_eq!(
            engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
            0
        );
        assert!(engine.run_registry.is_empty());
        Ok(())
    }

    struct SqliteWriteBarrier {
        release_tx: std::sync::mpsc::Sender<()>,
        thread: std::thread::JoinHandle<BistreResult<()>>,
    }

    impl SqliteWriteBarrier {
        fn spawn(
            storage: std::sync::Arc<bistre_storage::StorageHandle>,
        ) -> Result<Self, Box<dyn std::error::Error>> {
            let (entered_tx, entered_rx) = std::sync::mpsc::channel();
            let (release_tx, release_rx) = std::sync::mpsc::channel();
            let thread = std::thread::spawn(move || {
                storage.hold_write_barrier_for_test(
                    move || {
                        if entered_tx.send(()).is_err() {
                            tracing::debug!("barrier test receiver dropped early");
                        }
                    },
                    move || {
                        if release_rx.recv().is_err() {
                            tracing::debug!("barrier test sender dropped early");
                        }
                    },
                )
            });
            entered_rx.recv()?;
            Ok(Self { release_tx, thread })
        }

        fn release_and_join(self) -> Result<(), Box<dyn std::error::Error>> {
            self.release_tx.send(())?;
            self.thread
                .join()
                .map_err(|_| "barrier thread panicked")??;
            Ok(())
        }
    }

    #[tokio::test]
    async fn teardown_sqlite_write_barrier_blocks_overlapping_workers()
    -> Result<(), Box<dyn std::error::Error>> {
        let data = tempfile::tempdir()?;
        let engine =
            InProcessEngine::open_for_test(data.path(), crate::http_clients::provider_client()?)?;
        let mut events_rx = engine.subscribe_events();
        let (thread_id, run_id, guard) =
            setup_guard_test_run(&engine, "barrier-race", "node-barrier")?;
        let done_rx = engine
            .run_registry
            .done_receiver(&thread_id)
            .ok_or("missing done_rx")?;

        let barrier = SqliteWriteBarrier::spawn(std::sync::Arc::clone(&engine.storage))?;
        drop(guard);

        let engine_for_stop = std::sync::Arc::clone(&engine);
        let tid_for_stop = thread_id.clone();
        let stop_task = tokio::spawn(async move {
            engine_for_stop.stop_previous_run(&tid_for_stop).await;
        });
        tokio::task::yield_now().await;

        assert!(engine.run_registry.is_active(&thread_id));
        assert!(!*done_rx.borrow());
        assert!(!stop_task.is_finished());
        engine.resume_auto_resumed_run(&run_id, &thread_id);
        assert_eq!(
            engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
            1
        );

        barrier.release_and_join()?;
        stop_task.await?;

        assert!(engine.run_registry.is_empty());
        assert_eq!(
            engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
            0
        );
        assert!(has_run_finished_event(
            &mut events_rx,
            &thread_id,
            "node-barrier",
            false,
            true
        ));
        let stored = engine
            .storage
            .get_agent_run(&run_id)?
            .ok_or("missing agent_run row")?;
        assert_eq!(stored.status, bistre_protocol::RunStatus::Failed);
        Ok(())
    }

    #[tokio::test]
    async fn abort_preserves_resumable_parked_statuses() -> Result<(), Box<dyn std::error::Error>> {
        let data = tempfile::tempdir()?;
        let engine =
            InProcessEngine::open_for_test(data.path(), crate::http_clients::provider_client()?)?;
        let parked_statuses = [
            bistre_protocol::RunStatus::SleepPaused,
            bistre_protocol::RunStatus::WaitingApproval,
            bistre_protocol::RunStatus::BackoffWait,
        ];
        for parked in parked_statuses {
            let label = format!("parked-{}", parked.as_str());
            let (thread_id, run_id, guard) = setup_guard_test_run(&engine, &label, &label)?;
            let mut done_rx = engine
                .run_registry
                .done_receiver(&thread_id)
                .ok_or("missing done_rx")?;
            crate::run_machine::transitions::transition_agent_run(
                &engine.storage,
                &run_id,
                crate::AgentRunUpdate {
                    status: Some(parked),
                    ..crate::AgentRunUpdate::default()
                },
            )?;
            let started = std::sync::Arc::new(tokio::sync::Notify::new());
            let started_tx = std::sync::Arc::clone(&started);
            let mut set = tokio::task::JoinSet::new();
            set.spawn(async move {
                let _guard = guard;
                started_tx.notify_one();
                std::future::pending::<()>().await;
            });
            started.notified().await;
            set.shutdown().await;
            done_rx.wait_for(|d| *d).await?;

            let stored = engine
                .storage
                .get_agent_run(&run_id)?
                .ok_or("missing agent_run row")?;
            assert_eq!(stored.status, parked);
            assert!(engine.run_registry.is_empty());
        }
        assert_eq!(
            engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
            0
        );
        Ok(())
    }

    #[tokio::test]
    async fn cancel_flag_drop_records_cancelled() -> Result<(), Box<dyn std::error::Error>> {
        let data = tempfile::tempdir()?;
        let engine =
            InProcessEngine::open_for_test(data.path(), crate::http_clients::provider_client()?)?;
        let mut events_rx = engine.subscribe_events();
        let (thread_id, run_id, guard) =
            setup_guard_test_run(&engine, "guard-cancel", "node-cancel")?;
        let mut done_rx = engine
            .run_registry
            .done_receiver(&thread_id)
            .ok_or("missing done_rx")?;

        assert!(engine.cancel_active_run(thread_id.clone()).await?);
        drop(guard);
        done_rx.wait_for(|d| *d).await?;

        let stored = engine
            .storage
            .get_agent_run(&run_id)?
            .ok_or("missing agent_run row")?;
        assert_eq!(stored.status, bistre_protocol::RunStatus::Cancelled);
        assert_eq!(stored.error_key, None);
        assert!(has_run_finished_event(
            &mut events_rx,
            &thread_id,
            "node-cancel",
            true,
            false
        ));
        assert!(engine.run_registry.is_empty());
        Ok(())
    }

    #[tokio::test(flavor = "current_thread")]
    async fn abnormal_drop_runs_off_tokio_worker_and_signals_after_commit()
    -> Result<(), Box<dyn std::error::Error>> {
        let data = tempfile::tempdir()?;
        let engine =
            InProcessEngine::open_for_test(data.path(), crate::http_clients::provider_client()?)?;
        let mut events_rx = engine.subscribe_events();
        let (thread_id, run_id, guard) =
            setup_guard_test_run(&engine, "guard-offload", "node-offload")?;
        let mut done_rx = engine
            .run_registry
            .done_receiver(&thread_id)
            .ok_or("missing done_rx")?;

        let barrier = SqliteWriteBarrier::spawn(std::sync::Arc::clone(&engine.storage))?;

        // On a current_thread runtime, synchronous SQLite I/O inside Drop would deadlock here.
        drop(guard);

        assert!(engine.run_registry.is_active(&thread_id));
        assert!(!*done_rx.borrow());
        assert_eq!(
            engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
            1
        );

        barrier.release_and_join()?;
        done_rx.wait_for(|d| *d).await?;

        assert!(engine.run_registry.is_empty());
        assert_eq!(
            engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
            0
        );
        assert!(has_run_finished_event(
            &mut events_rx,
            &thread_id,
            "node-offload",
            false,
            true
        ));
        let stored = engine
            .storage
            .get_agent_run(&run_id)?
            .ok_or("missing agent_run row")?;
        assert_eq!(stored.status, bistre_protocol::RunStatus::Failed);
        Ok(())
    }
}
