//! `EngineClient` implementation for `InProcessEngine` (FFI-facing operations).

use crate::{
    AgentRunRecord, AppHealthSnapshot, AppSettings, AssistantPatch, AssistantRecord,
    AttachmentInput, BistreError, BistreResult, BoxFuture, CORE_VERSION, CheckpointMetadata,
    CronJobRecord, CursorEventRecord, DiagnosticKey, DraftRecord, EngineClient, EngineEvent,
    InProcessEngine, MemoryEntryRecord, ModelCatalogInfo, MoneyMicros, NodeRecord, NodeRole,
    Ordering, Path, PowerGuardStatus, PowerLeasePolicy, ProviderDialect, ProviderModelInfo,
    ProviderPatch, ProviderProfile, RunStepRecord, SearchHit, SearchNodesFilter, SteeringLane,
    SteeringMessage, StorageFileEntry, StorageStats, SystemPowerEvent, ThreadMode,
    ThreadNodeSummary, ThreadPatch, ThreadSummary, TreeOutlineNode, UnreadDoneEntry,
    UpdateCheckResult, broadcast, credentials, hooks, mcp, skills,
};
use crate::{
    chat_files::ChatFile,
    context_breakdown::{ContextBreakdown, InspectedRequest},
    context_prune::PruneThreadContextResult,
    engine_grounding::NodeGrounding,
    engine_runs::utc_day_start_unix_ms,
    events::emit,
    goal::ThreadGoal,
    mcp_registry::McpRegistryPage,
    off_worker::off_worker,
    raw_exchange::RawExchange,
    storage_files,
};
#[cfg(feature = "desktop-host")]
use crate::{ota, ota_install};
use bistre_protocol::{
    BackgroundTaskRecord, BootSnapshot, ContextMentionRequest, CreateTodoInput, PurposeUsage,
    ResolveContextResponse, RestoreDatabaseResult, SkillStateEntry, SubagentControlRequest,
    SubagentControlResult, SubagentInspectMode, SubagentTranscriptSlice, TodoItemRecord,
    ToolApprovalResponse, UpdateTodoPatch, WalletSpendBreakdown,
};

/// Longest direction a guided Regenerate sends, in characters.
pub(crate) const MAX_REPLY_GUIDANCE_CHARS: usize = 2_000;

macro_rules! async_methods {
    ($($this:ident . $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty => $body:expr;)*) => {
        $(pub fn $name(&$this $(, $arg: $ty)*) -> BoxFuture<'_, BistreResult<$ret>> {
            Box::pin(async move { $body })
        })*
    };
}
pub(crate) use async_methods;

impl InProcessEngine {
    async_methods! {
        self.get_provider_api_keys(provider_id: String) -> Vec<String> => self.get_provider_api_keys_inner(&provider_id);
        self.lookup_model_catalog_info(provider_id: String, model_id: String) -> Option<ModelCatalogInfo> => self.lookup_model_catalog_info_inner(&provider_id, &model_id).await;
        self.resolve_provider_model_catalog(provider_id: String, model_ids: Vec<String>) -> std::collections::BTreeMap<String, ModelCatalogInfo> => self.resolve_provider_model_catalog_inner(&provider_id, &model_ids);
        self.fetch_provider_models(provider_id: String) -> Vec<ProviderModelInfo> => self.fetch_provider_models_inner(provider_id).await;
        self.delete_provider(provider_id: String) -> () => self.delete_provider_inner(provider_id).await;
        self.list_assistants() -> Vec<AssistantRecord> => self.storage.list_assistants();
        self.create_assistant(name: String, role_subtitle: String, system_prompt: String, default_mode: ThreadMode, badge_code: String) -> AssistantRecord => self.storage.create_assistant(&name, &role_subtitle, &system_prompt, default_mode, &badge_code);
        self.update_assistant(assistant_id: String, patch: AssistantPatch) -> AssistantRecord => self.storage.update_assistant(assistant_id, patch);
        self.delete_thread(thread_id: String) -> () => self.delete_thread_inner(thread_id).await;
        self.update_thread(thread_id: String, patch: ThreadPatch) -> ThreadSummary => { let revoke = patch.workspace_id.is_some() || patch.mode.is_some(); let updated = self.storage.update_thread(thread_id, patch)?; if revoke { self.revoke_approvals(); } Ok(updated) };
        self.move_threads_to_project_batch(thread_ids: Vec<String>, project_id: Option<String>) -> u32 => { let moved = self.storage.move_threads_to_project_batch(thread_ids, project_id)?; if moved > 0 { self.revoke_approvals(); } Ok(moved) };
        self.set_threads_pinned_batch(thread_ids: Vec<String>, is_pinned: bool) -> u32 => self.storage.set_threads_pinned_batch(thread_ids, is_pinned);
        self.delete_threads_batch(thread_ids: Vec<String>) -> u32 => self.delete_threads_batch_inner(thread_ids).await;
        self.list_threads(workspace_id: Option<String>) -> Vec<ThreadSummary> => off_worker(&self.storage, move |s| s.list_threads(workspace_id.as_deref())).await;
        self.list_threads_page(workspace_id: Option<String>, limit: usize, offset: usize) -> Vec<ThreadSummary> => off_worker(&self.storage, move |s| s.list_threads_page(workspace_id.as_deref(), limit, offset)).await;
        self.synthesize_speech(provider_id: String, model_id: String, text: String, voice: Option<String>) -> Vec<u8> => self.synthesize_speech_inner(&provider_id, &model_id, &text, voice.as_deref()).await;
        self.start_live_voice_session(provider_id: String, model_id: String, voice: String, system_prompt: String) -> String => self.start_live_voice_session_inner(&provider_id, &model_id, voice, system_prompt).await;
        self.send_live_voice_pcm_chunk(session_id: String, pcm_base64: String) -> () => self.live_voice().send_pcm_chunk(&session_id, pcm_base64);
        self.stop_live_voice_session(session_id: String) -> () => { if let Some(lv) = self.live_voice.get() { lv.stop_session(&session_id); } Ok(()) };
        self.delete_node(thread_id: String, node_id: String) -> () => self.storage.delete_node(thread_id, node_id);
        self.delete_from_node(thread_id: String, node_id: String) -> () => { self.stop_previous_run(&thread_id).await; self.storage.delete_from_node(thread_id, node_id) };
        self.clear_thread_messages(thread_id: String) -> () => { self.stop_previous_run(&thread_id).await; self.storage.clear_thread_messages(thread_id) };
        self.wallet_daily_spend_micros() -> MoneyMicros => self.storage.sum_wallet_spend_since_micros(utc_day_start_unix_ms());
        self.search_mcp_registry(query: String, cursor: Option<String>) -> McpRegistryPage => crate::mcp_registry::search_registry(self.web(), &query, cursor.as_deref()).await;
        self.thread_spend_micros(thread_id: String) -> MoneyMicros => self.storage.thread_spend_micros(&thread_id);
        self.wallet_usage_by_purpose(since_unix_ms: i64) -> Vec<PurposeUsage> => off_worker(&self.storage, move |s| s.wallet_usage_by_purpose(since_unix_ms)).await;
        self.wallet_spend_breakdown(since_unix_ms: i64) -> WalletSpendBreakdown => off_worker(&self.storage, move |s| s.wallet_spend_breakdown(since_unix_ms)).await;
        self.load_draft(thread_id: String) -> Option<DraftRecord> => self.storage.load_draft(&thread_id);
        self.load_settings() -> AppSettings => self.storage.load_settings();
        self.wallet_spend_micros() -> MoneyMicros => self.storage.sum_wallet_spend_micros();
        self.import_threads_json(raw_json: String) -> u32 => off_worker(&self.storage, move |s| storage_files::import_threads_json(s, &raw_json)).await;
        self.export_settings_json() -> String => off_worker(&self.storage, storage_files::export_settings_json).await;
        self.export_thread(thread_id: String, format: String, branch_scope: Option<String>, include_thinking: Option<bool>, include_tools: Option<bool>) -> String => off_worker(&self.storage, move |s| s.export_thread_with_options(&thread_id, &format, bistre_storage::ThreadExportOptions::from_rpc(branch_scope.as_deref(), include_thinking, include_tools))).await;
        self.backup_database(dest_path: String) -> () => { let _maint = self.maintenance_lock.lock().await; off_worker(&self.storage, move |s| s.backup_database(Path::new(&dest_path))).await };
        self.restore_database(src_path: String) -> RestoreDatabaseResult => self.restore_database_inner(src_path).await;
        self.list_nodes(thread_id: String) -> Vec<NodeRecord> => off_worker(&self.storage, move |s| s.list_nodes(&thread_id)).await;
        self.search_nodes(query: String, thread_id: Option<String>, limit: u32) -> Vec<SearchHit> => off_worker(&self.storage, move |s| s.search_nodes(&query, thread_id.as_deref(), limit)).await;
        self.list_providers() -> Vec<ProviderProfile> => self.hydrated_providers();
        self.clear_provider_api_key(provider_id: String) -> ProviderProfile => { self.vault.delete(&Self::vault_key(&provider_id))?; self.exact_token_cache.invalidate_provider(&provider_id); let patch = ProviderPatch { key_hint: Some(String::new()), ..ProviderPatch::default() }; Ok(self.hydrate_provider(self.storage.update_provider(provider_id, patch)?)) };
        self.delete_assistant(assistant_id: String) -> () => { self.storage.delete_assistant(assistant_id.clone())?; self.storage.delete_kv_meta(format!("{}{assistant_id}", crate::chat_extras::GREETING_KEY_PREFIX)) };
        self.create_thread(workspace_id: Option<String>, title: String, mode: ThreadMode, topic: Option<String>, assistant_id: Option<String>) -> ThreadSummary => crate::chat_extras::open_with_greeting(&self.storage, self.storage.create_thread(workspace_id, &title, mode, topic.as_deref(), assistant_id.as_deref())?);
        self.append_node(thread_id: String, parent_id: Option<String>, role: NodeRole, content: String, provider_meta_json: Option<String>) -> NodeRecord => { let node = self.storage.append_node(thread_id, parent_id, role, content, provider_meta_json)?; emit(&self.events_tx, EngineEvent::NodeCommitted { node: node.clone() }); Ok(node) };
        self.send_and_stream_reply(thread_id: String, parent_id: Option<String>, user_content: String) -> NodeRecord => self.send_and_stream_reply_with_context(thread_id, parent_id, user_content, Vec::new(), Vec::new()).await;
        self.send_and_stream_reply_with_attachments(thread_id: String, parent_id: Option<String>, user_content: String, attachments: Vec<AttachmentInput>) -> NodeRecord => self.send_and_stream_reply_with_context(thread_id, parent_id, user_content, attachments, Vec::new()).await;
        self.send_and_stream_reply_with_context(thread_id: String, parent_id: Option<String>, user_content: String, attachments: Vec<AttachmentInput>, context_items: Vec<bistre_protocol::ResolvedContextItem>) -> NodeRecord => { self.refresh_stale_mcp_tools(); self.stop_previous_run(&thread_id).await; self.send_with_attachments_and_context_inner(thread_id, parent_id, &user_content, &attachments, &context_items) };
        self.import_settings_json(raw_json: String, allow_loosening: bool) -> AppSettings => self.import_settings_json_inner(raw_json, allow_loosening).await;
        self.regenerate_reply(thread_id: String, user_node_id: String) -> String => self.regenerate_reply_guided(thread_id, user_node_id, String::new(), None, None).await;
        self.pending_update_version() -> Option<String> => self.pending_update_version_inner().await;
        self.stage_update(expected_version: String) -> String => self.stage_update_inner(expected_version, false).await;
        self.reinstall_update(expected_version: String) -> String => self.stage_update_inner(expected_version, true).await;
        self.retry_run_now(thread_id: String) -> bool => { let active = self.storage.list_agent_runs(Some(&thread_id), true, 10)?; Ok(!active.iter().any(|r| r.status == bistre_protocol::RunStatus::WaitingForTasks) && self.wake_run(&thread_id)) };
        self.save_draft(thread_id: String, text: String) -> DraftRecord => { let draft = self.storage.save_draft(thread_id.clone(), text)?; emit(&self.events_tx, EngineEvent::DraftSaved { thread_id, updated_at_ms: draft.updated_at_ms }); Ok(draft) };
        self.fork_thread(thread_id: String, node_id: String) -> ThreadSummary => { let data_dir = self.data_dir.clone(); off_worker(&self.storage, move |s| { let forked = s.fork_thread(&thread_id, &node_id, &[crate::context_exclusion::KEY_PREFIX, crate::context_prune::MASKED_TOOL_KEY_PREFIX, crate::goal::KEY_PREFIX])?; let copied = crate::tool_spill::copy_thread_blobs_for_fork(&data_dir, &thread_id, &forked.id); tracing::debug!(%thread_id, forked_id = %forked.id, copied, "fork blob copy completed"); Ok(forked) }).await };
        self.storage_stats() -> StorageStats => { let (data_dir, active_runs) = (self.data_dir.to_string_lossy().into_owned(), std::sync::Arc::clone(&self.active_runs)); off_worker(&self.storage, move |s| { let h = s.health()?; Ok(StorageStats { data_dir, db_size_bytes: s.storage_file_size_bytes(), core_version: CORE_VERSION.to_owned(), schema_version: h.schema_version, wal_mode_active: h.wal_mode_active, thread_count: h.thread_count, node_count: h.node_count, active_runs: active_runs.load(Ordering::Relaxed) }) }).await };
        self.install_staged_update() -> crate::engine_client::StagedInstall => self.install_staged_update_inner().await;
        self.cancel_active_run(thread_id: String) -> bool => { self.bg_tasks.kill_thread_tasks(&thread_id); Ok(self.run_registry.cancel_and_wake(&thread_id)) };
        self.save_settings(settings: AppSettings) -> AppSettings => { let saved = self.storage.save_settings(settings)?; self.revoke_approvals(); let status = self.power.update_policy(PowerLeasePolicy { keep_awake_while_running: saved.keep_awake_while_running, windows_keep_awake_on_battery: saved.windows_keep_awake_on_battery }); emit(&self.events_tx, EngineEvent::PowerStatusChanged { status }); Ok(saved) };
        self.update_provider(provider_id: String, patch: ProviderPatch) -> ProviderProfile => { let sets_default = matches!(&patch.default_model, Some(m) if !m.trim().is_empty()); let updated = self.storage.update_provider(provider_id, patch)?; self.exact_token_cache.invalidate_provider(&updated.id); if crate::provider_prefs::drop_headers_if_origin_changed(&self.storage, &updated.id, &updated.base_url)? { crate::events::emit_diag(&self.events_tx, DiagnosticKey::ProviderHeadersCleared, None); }
            if sets_default { self.activate_provider_if_unset(&updated.id, &updated.default_model, false)?; } Ok(self.hydrate_provider(updated)) };
        self.set_provider_api_key(provider_id: String, api_key: String) -> ProviderProfile => { self.require_hydrated_provider(&provider_id)?; let updated = self.store_provider_keys(&provider_id, &api_key, true)?.ok_or_else(|| crate::tool_spill::err_invalid("empty_api_key"))?; self.activate_provider_if_unset(&provider_id, &updated.default_model, true)?; Ok(self.hydrate_provider(updated)) };
        self.check_for_updates(feed_url_override: Option<String>) -> UpdateCheckResult => self.check_for_updates_inner(feed_url_override).await;
    }

    async fn pending_update_version_inner(&self) -> BistreResult<Option<String>> {
        #[cfg(feature = "desktop-host")]
        {
            let dir = self.data_dir.clone();
            crate::off_worker::blocking(move || {
                Ok(ota_install::pending_staged_update(&dir, CORE_VERSION)?.map(|r| r.version))
            })
            .await
        }
        #[cfg(not(feature = "desktop-host"))]
        {
            std::future::ready(Ok(None)).await
        }
    }

    async fn stage_update_inner(
        &self,
        expected_version: String,
        allow_reinstall: bool,
    ) -> BistreResult<String> {
        #[cfg(feature = "desktop-host")]
        {
            self.stage_verified_update(expected_version, allow_reinstall)
                .await
        }
        #[cfg(not(feature = "desktop-host"))]
        {
            drop((expected_version, allow_reinstall));
            std::future::ready(Err(crate::tool_spill::err_invalid("ota_unavailable"))).await
        }
    }

    async fn install_staged_update_inner(
        &self,
    ) -> BistreResult<crate::engine_client::StagedInstall> {
        #[cfg(feature = "desktop-host")]
        {
            let (dir, active) = (
                self.data_dir.clone(),
                self.active_runs.load(Ordering::Relaxed),
            );
            let install = crate::off_worker::blocking(move || {
                ota_install::install_staged_update(&dir, CORE_VERSION, active)
            })
            .await?;
            if install.android_apk_path.is_empty() {
                self.update_handed_over.store(true, Ordering::SeqCst);
            }
            Ok(install)
        }
        #[cfg(not(feature = "desktop-host"))]
        {
            std::future::ready(Err(crate::tool_spill::err_invalid("ota_unavailable"))).await
        }
    }

    async fn check_for_updates_inner(
        &self,
        feed_url_override: Option<String>,
    ) -> BistreResult<UpdateCheckResult> {
        #[cfg(feature = "desktop-host")]
        {
            let settings = self.storage.load_settings()?;
            let feed_url = feed_url_override
                .map(|u| u.trim().to_owned())
                .filter(|u| !u.is_empty())
                .unwrap_or(settings.ota_feed_url);
            let ota_http = self.ota_http_client()?;
            let (summary, verified) = ota::check_for_updates_on_channel(
                &ota_http,
                &feed_url,
                CORE_VERSION,
                &settings.ota_channel,
                self.active_runs.load(Ordering::Relaxed),
                self.ota_release_key.get().map(String::as_str),
                *self
                    .ota_target
                    .get_or_init(crate::ota_manifest::OtaTarget::current),
            )
            .await?;
            *bistre_protocol::lock_or_recover(&self.verified_update, "verified_update") =
                Some(verified);
            Ok(summary)
        }
        #[cfg(not(feature = "desktop-host"))]
        {
            drop(feed_url_override);
            std::future::ready(Err(crate::tool_spill::err_invalid("ota_unavailable"))).await
        }
    }

    async fn import_settings_json_inner(
        &self,
        raw_json: String,
        allow_loosening: bool,
    ) -> BistreResult<AppSettings> {
        let previous_mcp = mcp::mcp_engine::read_stored_servers(&self.storage);
        let imported = off_worker(&self.storage, move |s| {
            storage_files::import_settings_json(s, &raw_json, allow_loosening)
        })
        .await?;
        let current_mcp = mcp::mcp_engine::read_stored_servers(&self.storage);
        if previous_mcp != current_mcp {
            mcp::mcp_engine::reconcile_mcp_servers_after_import(
                &previous_mcp,
                &current_mcp,
                &self.vault,
                self.mcp_http(),
            )?;
        }
        self.revoke_approvals();
        Ok(imported)
    }

    async fn restore_database_inner(
        &self,
        src_path: String,
    ) -> BistreResult<RestoreDatabaseResult> {
        let _maint = self.maintenance_lock.lock().await;
        let _barrier = self
            .maintenance_barrier
            .try_write()
            .map_err(|_| crate::tool_spill::err_running("restore_active_runs"))?;
        let previous_mcp = mcp::mcp_engine::read_stored_servers(&self.storage);
        #[cfg(feature = "desktop-host")]
        let (_, _) = tokio::join!(
            self.bg_tasks
                .terminate_all_tasks(crate::mcp_stdio::STDIO_SHUTDOWN_GRACE),
            crate::mcp_stdio::close_all_stdio_sessions_within(
                crate::mcp_stdio::STDIO_SHUTDOWN_GRACE
            ),
        );
        #[cfg(not(feature = "desktop-host"))]
        let _bg_clean = self
            .bg_tasks
            .terminate_all_tasks(std::time::Duration::from_secs(2))
            .await;
        crate::mcp_listen::stop_all();
        if !previous_mcp.is_empty() {
            mcp::mcp_engine::close_all_http_sessions(&previous_mcp, &self.vault, self.mcp_http());
        }
        let res = off_worker(&self.storage, move |s| {
            s.restore_database(Path::new(&src_path))
        })
        .await?;
        self.on_database_swapped();
        Ok(res)
    }

    fn on_database_swapped(&self) {
        self.revoke_approvals();
        self.exact_token_cache.clear();
        if let Err(err) =
            crate::durability::recover_interrupted_runs(&self.storage, &self.events_tx)
        {
            crate::events::warn_err(&err, "restore recovery of interrupted agent runs failed");
        }
        crate::events::note_write(
            "restore_reconcile_background_tasks",
            self.storage
                .reconcile_stale_background_tasks(crate::turn_context::utc_now_unix_ms()),
        );
        #[cfg(feature = "desktop-host")]
        crate::cron::notify_cron_scheduler();
        self.tray_config_changed.notify_waiters();
        emit(&self.events_tx, EngineEvent::EventStreamRestored);
    }

    pub(crate) fn revoke_approvals(&self) {
        crate::agent_approvals::invalidate_all_approvals(&self.broker, &self.thread_auto_approvals);
    }

    /// Revokes permits and chat grants when `key` changes workspace or tool policy.
    pub(crate) fn revoke_approvals_for_key(&self, key: &str) {
        crate::agent_approvals::invalidate_approvals(
            &self.broker,
            &self.thread_auto_approvals,
            key,
        );
    }

    pub(crate) fn store_provider_keys(
        &self,
        id: &str,
        raw_key: &str,
        enable: bool,
    ) -> BistreResult<Option<ProviderProfile>> {
        let keys = credentials::parse_api_keys(raw_key);
        let clean = credentials::encode_api_keys(&keys);
        if clean.is_empty() {
            return Ok(None);
        }
        self.vault.put(&Self::vault_key(id), clean.as_bytes())?;
        let patch = ProviderPatch {
            key_hint: Some(credentials::key_hint_for(&keys)),
            is_enabled: enable.then_some(true),
            ..ProviderPatch::default()
        };
        self.storage.update_provider(id.to_owned(), patch).map(Some)
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "Explicit provider creation fields map directly across EngineClient implementations."
    )]
    pub fn create_provider(
        &self,
        name: String,
        dialect: ProviderDialect,
        base_url: String,
        default_model: String,
        icon_slug: String,
        custom_icon_path: String,
        api_key: Option<String>,
    ) -> BoxFuture<'_, BistreResult<ProviderProfile>> {
        Box::pin(async move {
            let mut created = self.storage.create_provider(
                &name,
                dialect,
                &base_url,
                &default_model,
                &icon_slug,
                &custom_icon_path,
            )?;
            if let Some(raw_key) = api_key
                && let Some(updated) = self.store_provider_keys(&created.id, &raw_key, false)?
            {
                created = updated;
            }
            self.activate_provider_if_unset(&created.id, &created.default_model, false)?;
            Ok(self.hydrate_provider(created))
        })
    }

    fn activate_provider_if_unset(
        &self,
        provider_id: &str,
        default_model: &str,
        refresh_pricing: bool,
    ) -> BistreResult<()> {
        let mut settings = self.storage.load_settings()?;
        if refresh_pricing && settings.pricing_auto_refresh {
            self.pricing().ensure_fresh(self.web());
        }
        let model = default_model.trim();
        let active = settings.active_provider_id.trim();
        let backfill = active == provider_id && settings.active_model_id.trim().is_empty();
        if active.is_empty() || (backfill && !model.is_empty()) {
            if active.is_empty() {
                provider_id.clone_into(&mut settings.active_provider_id);
            }
            if !model.is_empty() {
                model.clone_into(&mut settings.active_model_id);
            }
            self.storage.save_settings(settings)?;
        }
        Ok(())
    }

    async_methods! {
        self.continue_turn(thread_id: String, assistant_node_id: String) -> String => { let turn = self.prepare_thread_turn(&thread_id, (None, None))?; let target = self.storage.get_node(&thread_id, &assistant_node_id)?.filter(|n| n.role == NodeRole::Assistant).ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?; let parent_id = target.parent_id.unwrap_or(target.id); self.stop_previous_run(&thread_id).await; self.spawn_prepared_stream(turn, parent_id, crate::agent::RunApprovalPolicy::INTERACTIVE) };
        self.edit_user_node_and_stream(thread_id: String, node_id: String, new_content: String) -> NodeRecord => { let original = self.storage.get_node(&thread_id, &node_id)?.ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?; let preserved = crate::attachments::parse_node_attachments(original.provider_meta_json.as_deref()); self.stop_previous_run(&thread_id).await; self.send_with_stored_attachments_inner(thread_id, original.parent_id, &new_content, &preserved, crate::agent::RunApprovalPolicy::INTERACTIVE) };
        self.resolve_context_mentions(thread_id: String, mentions: Vec<ContextMentionRequest>) -> ResolveContextResponse => crate::context::resolvers::resolve_context_mentions(&self.storage, &thread_id, mentions).await;
        self.list_todos_for_branch(thread_id: String, head_node_id: Option<String>) -> Vec<TodoItemRecord> => off_worker(&self.storage, move |s| s.list_todos_for_branch(&thread_id, head_node_id.as_deref())).await;
        self.create_todo(input: CreateTodoInput) -> TodoItemRecord => off_worker(&self.storage, move |s| s.create_todo(input)).await;
        self.update_todo(id: String, patch: UpdateTodoPatch) -> TodoItemRecord => off_worker(&self.storage, move |s| s.update_todo(id, patch)).await;
        self.delete_todo(id: String) -> bool => off_worker(&self.storage, move |s| s.delete_todo(id)).await;
    }

    pub fn update_handed_over(&self) -> bool {
        self.update_handed_over.load(Ordering::SeqCst)
    }
}

/// Each `EngineClient` method runs the inherent method of the same name. The table in
/// `engine_rpc.rs` lists them all, so none can be missed: a missing one would call itself,
/// which the `unconditional_recursion` lint rejects.
macro_rules! in_process_methods {
    ($($wait:ident $mutability:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
        $(fn $name(&self, $($arg: $ty),*) -> BoxFuture<'_, BistreResult<$ret>> { InProcessEngine::$name(self, $($arg),*) })*
    };
}

macro_rules! companion_engine_trait {
    ($trait_name:ident; $($wait:ident $mutability:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
        pub trait $trait_name: Send + Sync { $(fn $name(&self, $($arg: $ty),*) -> BoxFuture<'_, BistreResult<$ret>>;)* }
        impl $trait_name for InProcessEngine { $(fn $name(&self, $($arg: $ty),*) -> BoxFuture<'_, BistreResult<$ret>> { InProcessEngine::$name(self $(, $arg)*) })* }
    };
}
pub(crate) use companion_engine_trait;

impl EngineClient for InProcessEngine {
    crate::engine_rpc::with_engine_rpc_table!(in_process_methods);
    in_process_methods! {
        Work Mutating fn synthesize_speech(provider_id: String, model_id: String, text: String, voice: Option<String>) -> Vec<u8>;
        Reply Idempotent fn get_checkpoint_blob(checkpoint_id: String) -> Option<Vec<u8>>;
        Work Mutating fn transcribe_dictation_audio(wav_bytes: Vec<u8>) -> String;
    }

    fn subscribe_events(&self) -> broadcast::Receiver<EngineEvent> {
        InProcessEngine::subscribe_events(self)
    }

    fn shutdown(&self) -> BoxFuture<'_, BistreResult<()>> {
        InProcessEngine::shutdown(self)
    }
}
