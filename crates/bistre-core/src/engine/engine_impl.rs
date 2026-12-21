//! `EngineClient` implementation for `InProcessEngine` (FFI-facing operations).

use crate::chat_files::ChatFile;
use crate::context_breakdown::{ContextBreakdown, InspectedRequest};
use crate::engine_grounding::NodeGrounding;
use crate::engine_runs::utc_day_start_unix_ms;
use crate::events::emit;
use crate::goal::ThreadGoal;
use crate::mcp_registry::McpRegistryPage;
use crate::off_worker::off_worker;
use crate::providers::fetch_models_with_auth;
use crate::raw_exchange::RawExchange;
use crate::storage_files;
use crate::{
    AgentRunRecord, AppHealthSnapshot, AppSettings, AssistantPatch, AssistantRecord,
    AttachmentInput, BistreError, BistreResult, BoxFuture, CORE_VERSION, CheckpointMetadata,
    CronJobRecord, CursorEventRecord, DiagnosticKey, DraftRecord, EngineClient, EngineEvent,
    InProcessEngine, MemoryEntryRecord, ModelCatalogInfo, MoneyMicros, NodeRecord, NodeRole,
    Ordering, Path, PowerGuardStatus, PowerLeasePolicy, ProjectRecord, ProviderDialect,
    ProviderModelInfo, ProviderPatch, ProviderProfile, RunStepRecord, SearchHit, SteeringMessage,
    StorageFileEntry, StorageStats, SystemPowerEvent, ThreadMode, ThreadNodeSummary, ThreadPatch,
    ThreadSummary, TreeOutlineNode, UnreadDoneEntry, UpdateCheckResult, broadcast, credentials,
    hooks, mcp, ota, ota_install, providers, skills,
};
use bistre_protocol::{
    BackgroundTaskRecord, BootSnapshot, PurposeUsage, ToolApprovalDecision, WalletSpendBreakdown,
    lock_or_recover,
};

/// Longest direction a guided Regenerate sends, in characters.
pub(crate) const MAX_REPLY_GUIDANCE_CHARS: usize = 2_000;

impl InProcessEngine {
    pub fn health(&self) -> BoxFuture<'_, BistreResult<AppHealthSnapshot>> {
        Box::pin(async move {
            let h = self.storage.health()?;
            Ok(AppHealthSnapshot {
                core_version: CORE_VERSION.to_owned(),
                schema_version: h.schema_version,
                wal_mode_active: h.wal_mode_active,
                thread_count: h.thread_count,
                node_count: h.node_count,
                active_runs: self.active_runs.load(Ordering::Relaxed),
                status_key: DiagnosticKey::Ok,
            })
        })
    }

    pub fn list_providers(&self) -> BoxFuture<'_, BistreResult<Vec<ProviderProfile>>> {
        Box::pin(async move {
            let list = self.storage.list_providers()?;
            Ok(list.into_iter().map(|p| self.hydrate_provider(p)).collect())
        })
    }

    pub fn update_provider(
        &self,
        provider_id: String,
        patch: ProviderPatch,
    ) -> BoxFuture<'_, BistreResult<ProviderProfile>> {
        Box::pin(async move {
            let sets_default = matches!(&patch.default_model, Some(m) if !m.trim().is_empty());
            let updated = self.storage.update_provider(provider_id, patch)?;
            // Saved custom headers belong to one server: a new origin clears them.
            if crate::provider_prefs::drop_headers_if_origin_changed(
                &self.storage,
                &updated.id,
                &updated.base_url,
            )? {
                emit(
                    &self.events_tx,
                    EngineEvent::DiagnosticRaised {
                        key: DiagnosticKey::ProviderHeadersCleared,
                        detail_code: None,
                    },
                );
            }
            if sets_default {
                self.activate_provider_if_unset(&updated.id, &updated.default_model, false)?;
            }
            Ok(self.hydrate_provider(updated))
        })
    }

    fn store_provider_keys(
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

    pub fn set_provider_api_key(
        &self,
        provider_id: String,
        api_key: String,
    ) -> BoxFuture<'_, BistreResult<ProviderProfile>> {
        Box::pin(async move {
            // Several keys may be pasted at once (one per line); each is sanitized of
            // control/zero-width characters and they rotate round-robin per request.
            self.storage
                .get_provider(&provider_id)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            let updated = self
                .store_provider_keys(&provider_id, &api_key, true)?
                .ok_or_else(|| {
                    BistreError::with_detail(DiagnosticKey::InvalidInput, "empty_api_key")
                })?;

            // Auto-select this provider if none is currently active, and trigger pricing
            // refresh now that a real provider is configured.
            self.activate_provider_if_unset(&provider_id, &updated.default_model, true)?;

            Ok(self.hydrate_provider(updated))
        })
    }

    pub fn clear_provider_api_key(
        &self,
        provider_id: String,
    ) -> BoxFuture<'_, BistreResult<ProviderProfile>> {
        Box::pin(async move {
            self.vault.delete(&Self::vault_key(&provider_id))?;
            let patch = ProviderPatch {
                key_hint: Some(String::new()),
                ..ProviderPatch::default()
            };
            let updated = self.storage.update_provider(provider_id, patch)?;
            Ok(self.hydrate_provider(updated))
        })
    }

    pub fn get_provider_api_keys(
        &self,
        provider_id: String,
    ) -> BoxFuture<'_, BistreResult<Vec<String>>> {
        Box::pin(async move { self.get_provider_api_keys_inner(&provider_id) })
    }

    pub fn lookup_model_catalog_info(
        &self,
        provider_id: String,
        model_id: String,
    ) -> BoxFuture<'_, BistreResult<Option<ModelCatalogInfo>>> {
        Box::pin(async move {
            self.lookup_model_catalog_info_inner(&provider_id, &model_id)
                .await
        })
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
            self.pricing.ensure_fresh(&self.web);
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

    pub fn delete_provider(&self, provider_id: String) -> BoxFuture<'_, BistreResult<()>> {
        Box::pin(async move { self.delete_provider_inner(provider_id).await })
    }

    pub fn fetch_provider_models(
        &self,
        provider_id: String,
    ) -> BoxFuture<'_, BistreResult<Vec<ProviderModelInfo>>> {
        Box::pin(async move {
            let raw = self
                .storage
                .get_provider(&provider_id)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            let adv = crate::provider_prefs::load_provider_advanced(&self.storage, &provider_id);
            let profile = adv.speaking(&self.hydrate_provider(raw));
            let keys = self.load_key_ring(&provider_id)?;
            let http = self.http_client()?;
            fetch_models_with_auth(
                &http,
                &profile,
                &keys,
                adv.auth_mode,
                adv.allow_insecure_http,
            )
            .await
        })
    }

    pub fn list_assistants(&self) -> BoxFuture<'_, BistreResult<Vec<AssistantRecord>>> {
        Box::pin(async move { self.storage.list_assistants() })
    }

    pub fn create_assistant(
        &self,
        name: String,
        role_subtitle: String,
        system_prompt: String,
        default_mode: ThreadMode,
        badge_code: String,
    ) -> BoxFuture<'_, BistreResult<AssistantRecord>> {
        Box::pin(async move {
            self.storage.create_assistant(
                &name,
                &role_subtitle,
                &system_prompt,
                default_mode,
                &badge_code,
            )
        })
    }

    pub fn update_assistant(
        &self,
        assistant_id: String,
        patch: AssistantPatch,
    ) -> BoxFuture<'_, BistreResult<AssistantRecord>> {
        Box::pin(async move { self.storage.update_assistant(assistant_id, patch) })
    }

    pub fn delete_assistant(&self, assistant_id: String) -> BoxFuture<'_, BistreResult<()>> {
        Box::pin(async move {
            self.storage.delete_assistant(assistant_id.clone())?;
            self.storage.delete_kv_meta(format!(
                "{}{assistant_id}",
                crate::chat_extras::GREETING_KEY_PREFIX
            ))
        })
    }

    pub fn create_thread(
        &self,
        workspace_id: Option<String>,
        title: String,
        mode: ThreadMode,
        topic: Option<String>,
        assistant_id: Option<String>,
    ) -> BoxFuture<'_, BistreResult<ThreadSummary>> {
        Box::pin(async move {
            let thread = self.storage.create_thread(
                workspace_id,
                &title,
                mode,
                topic.as_deref(),
                assistant_id.as_deref(),
            )?;
            crate::chat_extras::open_with_greeting(&self.storage, thread)
        })
    }

    pub fn delete_thread(&self, thread_id: String) -> BoxFuture<'_, BistreResult<()>> {
        let data_dir = self.data_dir.clone();
        Box::pin(async move {
            let res = self.delete_thread_inner(thread_id.clone()).await;
            if res.is_ok() {
                let removed = crate::tool_spill::gc_thread_blobs(&data_dir, &thread_id);
                tracing::debug!(%thread_id, removed, "thread blob gc completed");
            }
            res
        })
    }

    pub fn list_threads(
        &self,
        workspace_id: Option<String>,
    ) -> BoxFuture<'_, BistreResult<Vec<ThreadSummary>>> {
        Box::pin(async move { self.storage.list_threads(workspace_id.as_deref()) })
    }

    pub fn append_node(
        &self,
        thread_id: String,
        parent_id: Option<String>,
        role: NodeRole,
        content: String,
        provider_meta_json: Option<String>,
    ) -> BoxFuture<'_, BistreResult<NodeRecord>> {
        Box::pin(async move {
            let node = self.storage.append_node(
                thread_id,
                parent_id,
                role,
                content,
                provider_meta_json,
            )?;
            emit(
                &self.events_tx,
                EngineEvent::NodeCommitted { node: node.clone() },
            );
            Ok(node)
        })
    }

    pub fn send_and_stream_reply(
        &self,
        thread_id: String,
        parent_id: Option<String>,
        user_content: String,
    ) -> BoxFuture<'_, BistreResult<NodeRecord>> {
        self.send_and_stream_reply_with_attachments(thread_id, parent_id, user_content, Vec::new())
    }

    pub fn send_and_stream_reply_with_attachments(
        &self,
        thread_id: String,
        parent_id: Option<String>,
        user_content: String,
        attachments: Vec<AttachmentInput>,
    ) -> BoxFuture<'_, BistreResult<NodeRecord>> {
        Box::pin(async move {
            self.refresh_stale_mcp_tools();
            self.stop_previous_run(&thread_id).await;
            self.send_with_attachments_inner(thread_id, parent_id, &user_content, &attachments)
        })
    }

    pub fn steer_active_run_now(
        &self,
        thread_id: String,
        content: String,
    ) -> BoxFuture<'_, BistreResult<NodeRecord>> {
        Box::pin(async move { self.steer_active_run_now_inner(thread_id, &content).await })
    }

    pub fn import_threads_json(&self, raw_json: String) -> BoxFuture<'_, BistreResult<u32>> {
        Box::pin(off_worker(&self.storage, move |s| {
            storage_files::import_threads_json(s, &raw_json)
        }))
    }

    pub fn export_settings_json(&self) -> BoxFuture<'_, BistreResult<String>> {
        Box::pin(off_worker(
            &self.storage,
            storage_files::export_settings_json,
        ))
    }

    pub fn import_settings_json(
        &self,
        raw_json: String,
        allow_loosening: bool,
    ) -> BoxFuture<'_, BistreResult<AppSettings>> {
        Box::pin(async move {
            let imported = off_worker(&self.storage, move |s| {
                storage_files::import_settings_json(s, &raw_json, allow_loosening)
            })
            .await?;
            // Imported trust and tool settings revoke every outstanding permit and chat grant at once.
            self.revoke_approvals();
            Ok(imported)
        })
    }

    pub fn synthesize_speech(
        &self,
        provider_id: String,
        model_id: String,
        text: String,
        voice: Option<String>,
    ) -> BoxFuture<'_, BistreResult<Vec<u8>>> {
        Box::pin(async move {
            self.synthesize_speech_inner(&provider_id, &model_id, &text, voice.as_deref())
                .await
        })
    }

    pub fn start_live_voice_session(
        &self,
        provider_id: String,
        model_id: String,
        voice: String,
        system_prompt: String,
    ) -> BoxFuture<'_, BistreResult<String>> {
        Box::pin(async move {
            self.start_live_voice_session_inner(&provider_id, &model_id, voice, system_prompt)
                .await
        })
    }

    pub fn send_live_voice_pcm_chunk(
        &self,
        session_id: String,
        pcm_base64: String,
    ) -> BoxFuture<'_, BistreResult<()>> {
        Box::pin(async move { self.live_voice.send_pcm_chunk(&session_id, pcm_base64) })
    }

    pub fn stop_live_voice_session(&self, session_id: String) -> BoxFuture<'_, BistreResult<()>> {
        Box::pin(async move {
            self.live_voice.stop_session(&session_id);
            Ok(())
        })
    }

    pub fn regenerate_reply(
        &self,
        thread_id: String,
        user_node_id: String,
    ) -> BoxFuture<'_, BistreResult<String>> {
        self.regenerate_reply_guided(thread_id, user_node_id, String::new())
    }

    /// Regenerate whose reply follows `guidance` (at most `MAX_REPLY_GUIDANCE_CHARS`), sent
    /// with this reply's instructions only; empty guidance is a plain Regenerate.
    pub fn regenerate_reply_guided(
        &self,
        thread_id: String,
        user_node_id: String,
        guidance: String,
    ) -> BoxFuture<'_, BistreResult<String>> {
        Box::pin(async move {
            let guidance = guidance.trim();
            if guidance.chars().count() > MAX_REPLY_GUIDANCE_CHARS {
                return Err(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    "guidance_length",
                ));
            }
            let mut turn = self.prepare_thread_turn(&thread_id)?;
            if self.storage.get_node(&thread_id, &user_node_id)?.is_none() {
                return Err(BistreError::new(DiagnosticKey::StorageNotFound));
            }
            if !guidance.is_empty() {
                turn.system_prompt
                    .push_str("\n\n[Direction for this reply]\n");
                turn.system_prompt.push_str(guidance);
            }
            self.stop_previous_run(&thread_id).await;
            self.spawn_prepared_stream(
                turn,
                user_node_id,
                crate::agent::RunApprovalPolicy::INTERACTIVE,
                None,
            )
        })
    }

    /// Continues an incomplete or interrupted assistant reply directly without adding a user bubble.
    /// Carries forward partial text or bounded planning notes when the prior turn stopped after thinking.
    pub fn continue_turn(
        &self,
        thread_id: String,
        assistant_node_id: String,
    ) -> BoxFuture<'_, BistreResult<String>> {
        Box::pin(async move {
            let turn = self.prepare_thread_turn(&thread_id)?;
            let target = self
                .storage
                .get_node(&thread_id, &assistant_node_id)?
                .filter(|n| n.role == NodeRole::Assistant)
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            let (parent_id, seed) = crate::continuation::build_continuation_seed(target)?;
            self.stop_previous_run(&thread_id).await;
            self.spawn_prepared_stream(
                turn,
                parent_id,
                crate::agent::RunApprovalPolicy::INTERACTIVE,
                Some(seed),
            )
        })
    }

    pub fn edit_user_node_and_stream(
        &self,
        thread_id: String,
        node_id: String,
        new_content: String,
    ) -> BoxFuture<'_, BistreResult<NodeRecord>> {
        Box::pin(async move {
            let original = self
                .storage
                .get_node(&thread_id, &node_id)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            let preserved =
                crate::attachments::parse_node_attachments(original.provider_meta_json.as_deref());
            self.stop_previous_run(&thread_id).await;
            self.send_with_stored_attachments_inner(
                thread_id,
                original.parent_id,
                &new_content,
                &preserved,
                crate::agent::RunApprovalPolicy::INTERACTIVE,
            )
        })
    }

    pub fn delete_node(
        &self,
        thread_id: String,
        node_id: String,
    ) -> BoxFuture<'_, BistreResult<()>> {
        Box::pin(async move { self.storage.delete_node(thread_id, node_id) })
    }

    /// Copies the branch ending at `node_id` into a new chat (`StorageHandle::fork_thread`).
    pub fn fork_thread(
        &self,
        thread_id: String,
        node_id: String,
    ) -> BoxFuture<'_, BistreResult<ThreadSummary>> {
        let data_dir = self.data_dir.clone();
        Box::pin(off_worker(&self.storage, move |s| {
            let forked = s.fork_thread(
                &thread_id,
                &node_id,
                &[
                    crate::context_exclusion::KEY_PREFIX,
                    crate::context_prune::MASKED_TOOL_KEY_PREFIX,
                    crate::goal::KEY_PREFIX,
                ],
            )?;
            let copied =
                crate::tool_spill::copy_thread_blobs_for_fork(&data_dir, &thread_id, &forked.id);
            tracing::debug!(%thread_id, forked_id = %forked.id, copied, "fork blob copy completed");
            Ok(forked)
        }))
    }

    /// Removes `node_id` and every message after it, stopping the chat's reply first.
    pub fn delete_from_node(
        &self,
        thread_id: String,
        node_id: String,
    ) -> BoxFuture<'_, BistreResult<()>> {
        Box::pin(async move {
            self.stop_previous_run(&thread_id).await;
            self.storage.delete_from_node(thread_id, node_id)
        })
    }

    /// Removes every message of a chat and keeps the chat, stopping its reply first.
    pub fn clear_thread_messages(&self, thread_id: String) -> BoxFuture<'_, BistreResult<()>> {
        Box::pin(async move {
            self.stop_previous_run(&thread_id).await;
            self.storage.clear_thread_messages(thread_id)
        })
    }

    pub fn export_thread(
        &self,
        thread_id: String,
        format: String,
    ) -> BoxFuture<'_, BistreResult<String>> {
        Box::pin(off_worker(&self.storage, move |s| {
            s.export_thread(&thread_id, &format)
        }))
    }

    pub fn backup_database(&self, dest_path: String) -> BoxFuture<'_, BistreResult<()>> {
        Box::pin(off_worker(&self.storage, move |s| {
            s.backup_database(Path::new(&dest_path))
        }))
    }

    pub fn storage_stats(&self) -> BoxFuture<'_, BistreResult<StorageStats>> {
        Box::pin(async move {
            let h = self.storage.health()?;
            Ok(StorageStats {
                data_dir: self.data_dir.to_string_lossy().into_owned(),
                db_size_bytes: self.storage.storage_file_size_bytes(),
                core_version: CORE_VERSION.to_owned(),
                schema_version: h.schema_version,
                wal_mode_active: h.wal_mode_active,
                thread_count: h.thread_count,
                node_count: h.node_count,
                active_runs: self.active_runs.load(Ordering::Relaxed),
            })
        })
    }

    pub fn wallet_daily_spend_micros(&self) -> BoxFuture<'_, BistreResult<MoneyMicros>> {
        Box::pin(async move {
            self.storage
                .sum_wallet_spend_since_micros(utc_day_start_unix_ms())
        })
    }

    pub fn search_mcp_registry(
        &self,
        query: String,
        cursor: Option<String>,
    ) -> BoxFuture<'_, BistreResult<McpRegistryPage>> {
        Box::pin(async move {
            crate::mcp_registry::search_registry(&self.web, &query, cursor.as_deref()).await
        })
    }

    pub fn thread_spend_micros(
        &self,
        thread_id: String,
    ) -> BoxFuture<'_, BistreResult<MoneyMicros>> {
        Box::pin(async move { self.storage.thread_spend_micros(&thread_id) })
    }

    pub fn wallet_usage_by_purpose(
        &self,
        since_unix_ms: i64,
    ) -> BoxFuture<'_, BistreResult<Vec<PurposeUsage>>> {
        Box::pin(async move { self.storage.wallet_usage_by_purpose(since_unix_ms) })
    }

    pub fn wallet_spend_breakdown(
        &self,
        since_unix_ms: i64,
    ) -> BoxFuture<'_, BistreResult<WalletSpendBreakdown>> {
        Box::pin(async move { self.storage.wallet_spend_breakdown(since_unix_ms) })
    }

    pub fn check_for_updates(
        &self,
        feed_url_override: Option<String>,
    ) -> BoxFuture<'_, BistreResult<UpdateCheckResult>> {
        Box::pin(async move {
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
            *lock_or_recover(&self.verified_update, "verified_update") = Some(verified);
            Ok(summary)
        })
    }

    pub fn pending_update_version(&self) -> BoxFuture<'_, BistreResult<Option<String>>> {
        Box::pin(async move {
            let dir = self.data_dir.clone();
            crate::off_worker::blocking(move || {
                Ok(ota_install::pending_staged_update(&dir, CORE_VERSION)?.map(|r| r.version))
            })
            .await
        })
    }

    pub fn install_staged_update(&self) -> BoxFuture<'_, BistreResult<ota_install::StagedInstall>> {
        Box::pin(async move {
            let dir = self.data_dir.clone();
            let active = self.active_runs.load(Ordering::Relaxed);
            let install = crate::off_worker::blocking(move || {
                ota_install::install_staged_update(&dir, CORE_VERSION, active)
            })
            .await?;
            if install.android_apk_path.is_empty() {
                self.update_handed_over.store(true, Ordering::SeqCst);
            }
            Ok(install)
        })
    }

    pub fn update_handed_over(&self) -> bool {
        self.update_handed_over.load(Ordering::SeqCst)
    }

    pub fn stage_update(&self, expected_version: String) -> BoxFuture<'_, BistreResult<String>> {
        self.stage_verified_update(expected_version, false)
    }

    pub fn reinstall_update(
        &self,
        expected_version: String,
    ) -> BoxFuture<'_, BistreResult<String>> {
        self.stage_verified_update(expected_version, true)
    }

    pub fn cancel_active_run(&self, thread_id: String) -> BoxFuture<'_, BistreResult<bool>> {
        Box::pin(async move {
            self.bg_tasks.kill_thread_tasks(&thread_id);
            let guard = lock_or_recover(&self.cancellations, "cancellations");
            if let Some(flag) = guard.get(&thread_id) {
                providers::trigger_cancel(flag);
                self.wake_run(&thread_id);
                return Ok(true);
            }
            Ok(false)
        })
    }

    pub fn retry_run_now(&self, thread_id: String) -> BoxFuture<'_, BistreResult<bool>> {
        Box::pin(async move {
            let active = self.storage.list_agent_runs(Some(&thread_id), true, 10)?;
            if active
                .iter()
                .any(|r| r.status == bistre_protocol::RunStatus::WaitingForTasks)
            {
                return Ok(false);
            }
            Ok(self.wake_run(&thread_id))
        })
    }

    pub fn list_nodes(&self, thread_id: String) -> BoxFuture<'_, BistreResult<Vec<NodeRecord>>> {
        Box::pin(off_worker(&self.storage, move |s| s.list_nodes(&thread_id)))
    }

    pub fn save_draft(
        &self,
        thread_id: String,
        text: String,
    ) -> BoxFuture<'_, BistreResult<DraftRecord>> {
        Box::pin(async move {
            let draft = self.storage.save_draft(thread_id.clone(), text)?;
            emit(
                &self.events_tx,
                EngineEvent::DraftSaved {
                    thread_id,
                    updated_at_ms: draft.updated_at_ms,
                },
            );
            Ok(draft)
        })
    }

    pub fn load_draft(
        &self,
        thread_id: String,
    ) -> BoxFuture<'_, BistreResult<Option<DraftRecord>>> {
        Box::pin(async move { self.storage.load_draft(&thread_id) })
    }

    pub fn load_settings(&self) -> BoxFuture<'_, BistreResult<AppSettings>> {
        Box::pin(async move { self.storage.load_settings() })
    }

    pub fn save_settings(&self, settings: AppSettings) -> BoxFuture<'_, BistreResult<AppSettings>> {
        Box::pin(async move {
            let saved = self.storage.save_settings(settings)?;
            // Any settings change may alter tool permissions: revoke permits and chat grants now.
            self.revoke_approvals();
            let status = self.power.update_policy(PowerLeasePolicy {
                keep_awake_while_running: saved.keep_awake_while_running,
                windows_keep_awake_on_battery: saved.windows_keep_awake_on_battery,
            });
            emit(&self.events_tx, EngineEvent::PowerStatusChanged { status });
            Ok(saved)
        })
    }

    pub fn wallet_spend_micros(&self) -> BoxFuture<'_, BistreResult<MoneyMicros>> {
        Box::pin(async move { self.storage.sum_wallet_spend_micros() })
    }

    pub fn search_nodes(
        &self,
        query: String,
        thread_id: Option<String>,
        limit: u32,
    ) -> BoxFuture<'_, BistreResult<Vec<SearchHit>>> {
        Box::pin(off_worker(&self.storage, move |s| {
            s.search_nodes(&query, thread_id.as_deref(), limit)
        }))
    }
}

/// Each `EngineClient` method runs the inherent method of the same name. The table in
/// `engine_rpc.rs` lists them all, so none can be missed: a missing one would call itself,
/// which the `unconditional_recursion` lint rejects.
macro_rules! in_process_methods {
    ($($wait:ident $mutability:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
        $(fn $name(&self, $($arg: $ty),*) -> BoxFuture<'_, BistreResult<$ret>> {
            InProcessEngine::$name(self, $($arg),*)
        })*
    };
}

use bistre_protocol::{
    SkillStateEntry, SubagentControlRequest, SubagentControlResult, SubagentInspectMode,
    SubagentTranscriptSlice, WorktreeConflictResult,
};

impl EngineClient for InProcessEngine {
    crate::engine_rpc::with_engine_rpc_table!(in_process_methods);

    fn synthesize_speech(
        &self,
        provider_id: String,
        model_id: String,
        text: String,
        voice: Option<String>,
    ) -> BoxFuture<'_, BistreResult<Vec<u8>>> {
        InProcessEngine::synthesize_speech(self, provider_id, model_id, text, voice)
    }

    fn get_checkpoint_blob(
        &self,
        checkpoint_id: String,
    ) -> BoxFuture<'_, BistreResult<Option<Vec<u8>>>> {
        InProcessEngine::get_checkpoint_blob(self, checkpoint_id)
    }

    fn subscribe_events(&self) -> broadcast::Receiver<EngineEvent> {
        InProcessEngine::subscribe_events(self)
    }

    fn shutdown(&self) -> BoxFuture<'_, BistreResult<()>> {
        InProcessEngine::shutdown(self)
    }
}
