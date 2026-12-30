//! The engine calls for agent runs, tools, MCP, memory, skills, and schedules
//! (split out of `engine_impl.rs`; `EngineClient` delegates to them).

mod power;
mod resume_hydration;
mod run_guard;
mod run_rollback;
mod runs;
#[cfg(test)]
mod tests;

#[cfg(feature = "desktop-host")]
use crate::cron;
use crate::engine_runs::utc_now_unix_ms;
use crate::events::{emit, emit_logged};
use crate::off_worker::off_worker;
use crate::{
    AgentRunRecord, BistreResult, BoxFuture, CheckpointMetadata, CronJobRecord, CursorEventRecord,
    EngineEvent, InProcessEngine, MemoryEntryRecord, NodeRecord, Path, PowerGuardStatus,
    RunStepRecord, SteeringLane, SteeringMessage, SystemPowerEvent, ThreadSummary, agent,
    broadcast, hooks, mcp, skills,
};
use bistre_protocol::lock_or_recover;

pub(crate) use resume_hydration::resolve_latest_branch_node;

impl InProcessEngine {
    super::engine_impl::async_methods! {
        self.list_agent_runs(thread_id: Option<String>, only_active: bool, limit: u32) -> Vec<AgentRunRecord> => off_worker(&self.storage, move |s| s.list_agent_runs(thread_id.as_deref(), only_active, limit)).await;
        self.list_run_steps(run_id: String) -> Vec<RunStepRecord> => off_worker(&self.storage, move |s| s.list_run_steps(&run_id)).await;
        self.list_pending_steering(thread_id: String) -> Vec<SteeringMessage> => off_worker(&self.storage, move |s| s.list_pending_steering(&thread_id)).await;
        self.delete_steering(steering_id: String) -> () => off_worker(&self.storage, move |s| s.delete_steering_message(steering_id)).await;
        self.enqueue_steering(thread_id: String, content: String, lane: SteeringLane, attachments: Vec<crate::AttachmentInput>, context_items: Vec<bistre_protocol::ResolvedContextItem>) -> SteeringMessage => self.enqueue_steering_inner(thread_id, content, lane, attachments, context_items).await;
        self.promote_steering(steering_id: String) -> Option<SteeringMessage> => { let events_tx = self.events_tx.clone(); let p = off_worker(&self.storage, move |s| { let p = s.promote_steering_lane(steering_id, SteeringLane::Steer)?; if let Some(ref m) = p { emit_steering_queue_changed_on(s, &events_tx, &m.thread_id)?; } Ok(p) }).await?; if let Some(ref m) = p && self.wake_run(&m.thread_id) { tracing::debug!(thread_id = m.thread_id, "woke suspended run for steer message"); } Ok(p) };
        self.take_steering_message(thread_id: String, steering_id: Option<String>) -> Option<SteeringMessage> => { let events_tx = self.events_tx.clone(); off_worker(&self.storage, move |s| { let p = s.take_pending_steering_message(thread_id.clone(), steering_id)?; if p.is_some() { emit_steering_queue_changed_on(s, &events_tx, &thread_id)?; } Ok(p) }).await };
        self.power_guard_status() -> PowerGuardStatus => Ok(self.power.status());
        self.resolve_indeterminate_run(run_id: String, confirm_completed: bool) -> AgentRunRecord => { let events_tx = self.events_tx.clone(); let run = off_worker(&self.storage, move |s| agent::resolve_indeterminate_run(s, &events_tx, &run_id, confirm_completed)).await?; self.resume_auto_resumed_run_async(&run.id, &run.thread_id).await; Ok(run) };
        self.replay_events_after(after_cursor: u64, limit: u32) -> Vec<CursorEventRecord> => match self.storage.try_replay_live_events_from_ring(after_cursor, limit) { Some(records) => Ok(records), None => off_worker(&self.storage, move |s| s.replay_persisted_events_after(after_cursor, limit)).await };
        self.latest_event_cursor() -> bistre_protocol::EventStreamCursor => off_worker(&self.storage, bistre_storage::StorageHandle::latest_event_cursor).await;
        self.refresh_prices() -> () => self.pricing().refresh_and_wait(self.web()).await;
        self.allow_unpriced_once(thread_id: String) -> () => { lock_or_recover(&self.unpriced_allowed, "unpriced_allowed").insert(thread_id); Ok(()) };
        self.save_provider_overrides(provider_id: String, headers_json: String, body_json: String) -> () => self.save_provider_overrides_inner(provider_id, headers_json, body_json).await;
        self.pending_tool_approvals() -> Vec<EngineEvent> => Ok(crate::agent_approvals::pending_approval_requests(&self.pending_approvals));
        self.get_context_start_pin(thread_id: String) -> Option<String> => off_worker(&self.storage, move |s| s.get_kv_meta(&format!("thread_context_start:{thread_id}"))).await;
        self.get_kv_meta(key: String) -> Option<String> => off_worker(&self.storage, move |s| s.get_kv_meta(&key)).await;
        self.list_memory_entries(scope: Option<String>) -> Vec<MemoryEntryRecord> => {
            let scope = match scope {
                Some(raw) => Some(
                    bistre_protocol::MemoryScopeKind::try_parse(&raw)
                        .ok_or_else(|| crate::tool_spill::err_invalid("invalid_memory_scope"))?,
                ),
                None => None,
            };
            off_worker(&self.storage, move |s| s.list_memory_entries(scope)).await
        };
        self.delete_memory_entry(entry_id: String) -> () => off_worker(&self.storage, move |s| s.delete_memory_entry(entry_id)).await;
        self.discover_skills(thread_id: Option<String>) -> Vec<skills::SkillIndexEntry> => { let dir = self.data_dir.clone(); off_worker(&self.storage, move |s| Ok(skills::discover_skills_for_thread(s, &dir, thread_id.as_deref()))).await };
        self.load_skill_body(thread_id: Option<String>, skill_path: String) -> String => { let dir = self.data_dir.clone(); off_worker(&self.storage, move |s| skills::load_skill_body_for_thread(s, &dir, thread_id.as_deref(), Path::new(&skill_path))).await };
        self.workspace_hooks_status(workspace_root: String) -> Option<hooks::WorkspaceHooksStatus> => self.workspace_hooks_status_inner(workspace_root).await;
        self.approve_workspace_hooks(workspace_root: String, digest: String) -> () => self.approve_workspace_hooks_inner(workspace_root, digest).await;
        self.list_cron_jobs() -> Vec<CronJobRecord> => off_worker(&self.storage, bistre_storage::StorageHandle::list_cron_jobs).await;
        self.inspect_next_request(thread_id: String, draft: String) -> crate::context_breakdown::InspectedRequest => self.inspect_next_request_inner(thread_id, draft).await;
        self.transcribe_dictation_audio(wav_bytes: Vec<u8>) -> String => self.transcribe_dictation_audio_inner(wav_bytes).await;
        self.list_background_tasks(thread_id: Option<String>, limit: u32) -> Vec<bistre_protocol::BackgroundTaskRecord> => {
            let lim = usize::try_from(limit).unwrap_or(50);
            #[cfg(feature = "desktop-host")]
            if let Some(bg) = self.bg_tasks_if_init().cloned() {
                return crate::off_worker::blocking(move || bg.list_tasks(thread_id.as_deref(), lim)).await;
            }
            off_worker(&self.storage, move |s| s.list_background_tasks(thread_id.as_deref(), lim)).await
        };
        self.kill_background_task(task_id: String) -> bool => {
            #[cfg(feature = "desktop-host")]
            {
                Ok(self.bg_tasks_if_init().is_some_and(|bg| bg.kill_task(&task_id)))
            }
            #[cfg(not(feature = "desktop-host"))]
            {
                drop(task_id);
                Ok(false)
            }
        };
        self.generate_thread_title(thread_id: String) -> ThreadSummary => self.generate_thread_title_inner(&thread_id).await;
        self.translate_node(thread_id: String, node_id: String, target_language: Option<String>) -> NodeRecord => self.translate_node_inner(&thread_id, &node_id, target_language.as_deref()).await;
        self.list_nodes_window(thread_id: String, before_node_id: Option<String>, limit: usize) -> Vec<NodeRecord> => off_worker(&self.storage, move |s| s.list_nodes_window(&thread_id, before_node_id.as_deref(), limit)).await;
        self.thread_history_rev(thread_id: String) -> i64 => off_worker(&self.storage, move |s| s.thread_history_rev(&thread_id)).await;
        self.set_android_power_state(fgs_active: bool, battery_unrestricted: bool) -> PowerGuardStatus => { self.power.set_android_power_state(fgs_active, battery_unrestricted); let status = self.power.status(); emit(&self.events_tx, EngineEvent::PowerStatusChanged { status: status.clone() }); Ok(status) };
        self.model_context_tokens(provider_id: String, model: String) -> Option<u32> => { let snap = self.pricing().snapshot(); off_worker(&self.storage, move |s| { let scope = crate::catalog::engine_catalog::catalog_scope_from_storage(s, &provider_id)?; let base = snap.lookup(&scope, &model); Ok(crate::provider_prefs::load_provider_advanced(s, &provider_id).context_tokens(&model, base)) }).await };
        self.respond_tool_approval(thread_id: String, run_id: String, call_id: String, response: bistre_protocol::ToolApprovalResponse) -> bool => Ok(crate::agent_tools::deliver_tool_approval(&self.pending_approvals, &crate::agent_tools::ApprovalKey { thread_id, run_id, call_id }, response));
        self.respond_host_action(request_id: String, ok: bool, output_text: String, image_base64: Option<String>) -> bool => Ok(self.host_actions().deliver(&request_id, crate::computer_use::HostActionResponse { ok, output_text, image_base64 }));
        self.list_checkpoints(thread_id: String, limit: u32) -> Vec<CheckpointMetadata> => self.list_checkpoints_metadata(thread_id, limit).await;
        self.set_context_start_pin(thread_id: String, node_id: Option<String>) -> Option<String> => { let key = format!("thread_context_start:{thread_id}"); off_worker(&self.storage, move |s| if let Some(id) = node_id.map(|v| v.trim().to_owned()).filter(|v| !v.is_empty()) { s.set_kv_meta(key, id.clone())?; Ok(Some(id)) } else { s.delete_kv_meta(key)?; Ok(None) }).await };
        self.upsert_memory_entry(id: Option<String>, scope: String, scope_id: String, key: String, content: String, pinned: bool) -> MemoryEntryRecord => {
            let scope = bistre_protocol::MemoryScopeKind::try_parse(&scope)
                .ok_or_else(|| crate::tool_spill::err_invalid("invalid_memory_scope"))?;
            off_worker(&self.storage, move |s| s.upsert_memory_entry(id, scope, scope_id, key, content, None, pinned)).await
        };
        self.list_thread_grounding(thread_id: String) -> Vec<crate::engine_grounding::NodeGrounding> => self.list_thread_grounding_inner(thread_id).await;
        self.upsert_cron_job(job: CronJobRecord) -> CronJobRecord => off_worker(&self.storage, move |s| upsert_cron_job_impl(s, job)).await;
        self.delete_cron_job(job_id: String) -> () => off_worker(&self.storage, move |s| delete_cron_job_impl(s, job_id)).await;
        self.set_mcp_token(server_id: String, token: String) -> () => { let (s, v, t) = (std::sync::Arc::clone(&self.storage), self.vault(), self.mcp_http().clone()); crate::off_worker::blocking(move || mcp::mcp_engine::rotate_mcp_token(&s, &v, &t, &server_id, &token)).await };
        self.has_mcp_token(server_id: String) -> bool => { let v = self.vault(); crate::off_worker::blocking(move || v.contains(&mcp::bearer_vault_key(&server_id))).await };
        self.set_mcp_env_var(server_id: String, key: String, value: String) -> Vec<String> => { let (s, v) = (std::sync::Arc::clone(&self.storage), self.vault()); crate::off_worker::blocking(move || mcp::mcp_engine::set_mcp_env_var(&s, &v, &server_id, &key, &value)).await };
        self.list_mcp_env_keys(server_id: String) -> Vec<String> => { let s = std::sync::Arc::clone(&self.storage); crate::off_worker::blocking(move || Ok(mcp::mcp_engine::list_mcp_env_keys(&s, &server_id))).await };
        self.discover_mcp_server(server: mcp::McpServerConfig) -> mcp::McpDiscoveryReport => { let v = self.vault(); let r = mcp::discover_mcp_server_with_vault(self.mcp_http(), &server, &v).await?; let (s, sid, tools) = (std::sync::Arc::clone(&self.storage), server.id.clone(), r.tools.clone()); crate::off_worker::blocking(move || { let sb = load_mcp_bearer_from_vault(&v, &sid); let eff = crate::mcp_refresh::effective_bearer_token(&v, &sid, sb.as_deref()); let auth = crate::mcp_refresh::auth_context(eff.as_deref())?; crate::mcp_refresh::store_tools(&s, &sid, &tools, utc_now_unix_ms(), &auth); Ok(()) }).await?; Ok(r) };
        self.set_kv_meta(key: String, value: String) -> () => { self.revoke_approvals_for_key(&key); let tray = matches!(key.as_str(), "settings.ui_prefs" | "settings.tray_labels"); let (s, vault, http) = (std::sync::Arc::clone(&self.storage), self.vault(), self.mcp_http().clone()); crate::off_worker::blocking(move || { let v = if key == "agent.mcp_servers" { mcp::mcp_engine::prepare_mcp_servers_kv_write(&s, &vault, &http, value)? } else { value }; s.set_kv_meta(key, v) }).await?; if tray { self.tray_config_changed.notify_waiters(); } Ok(()) };
        self.shutdown() -> () => self.shutdown_inner().await;
        self.notify_power_event(event: SystemPowerEvent) -> u32 => self.notify_power_event_inner(event).await;
        self.context_breakdown(thread_id: String, leaf_node_id: String, draft: String) -> crate::ContextBreakdown => self.context_breakdown_inner(thread_id, leaf_node_id, draft).await;
        self.prune_thread_context(thread_id: String, keep_recent_turns: u32, target_tokens: Option<u64>) -> crate::PruneThreadContextResult => { let prices = self.pricing().snapshot(); let dir = self.data_dir.clone(); off_worker(&self.storage, move |s| { let rates = |m: &str| prices.lookup(&crate::registry::CatalogScope::ANY, m); crate::context_prune::prune_thread_context(s, Some(&dir), &thread_id, keep_recent_turns, target_tokens, &rates) }).await };
    }

    #[cfg(not(feature = "desktop-host"))]
    pub fn start_scheduled_run(&self, _job: CronJobRecord) -> BoxFuture<'_, BistreResult<String>> {
        Box::pin(async { Err(crate::tool_spill::err_invalid("cron_unavailable")) })
    }

    pub(crate) fn load_mcp_bearer(&self, server_id: &str) -> Option<String> {
        load_mcp_bearer_from_vault(&self.vault(), server_id)
    }

    pub fn subscribe_events(&self) -> crate::EngineEventReceiver {
        crate::EngineEventReceiver::from_broadcast(self.events_tx.subscribe())
    }
}

fn emit_steering_queue_changed_on(
    storage: &bistre_storage::StorageHandle,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    thread_id: &str,
) -> BistreResult<()> {
    let pending_count =
        u32::try_from(storage.list_pending_steering(thread_id)?.len()).unwrap_or(u32::MAX);
    emit_logged(
        storage,
        events_tx,
        Some(thread_id.to_owned()),
        EngineEvent::SteeringQueueChanged {
            thread_id: thread_id.to_owned(),
            pending_count,
        },
    );
    Ok(())
}

fn load_mcp_bearer_from_vault(vault: &crate::LocalSecretVault, server_id: &str) -> Option<String> {
    let raw = crate::events::ok_or_warn(
        vault.get(&mcp::bearer_vault_key(server_id)),
        "mcp bearer lookup failed",
    )?;
    let s = crate::ok_opt(String::from_utf8(raw?.to_vec()))?;
    (!s.trim().is_empty()).then_some(s)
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
