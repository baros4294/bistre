//! Extended `InProcessEngine` use cases (multi-key reveal, catalog lookup, multimodal attachments,
//! immediate steering, storage file manager, export/import, and live voice/TTS).

#[cfg(feature = "desktop-host")]
use std::path::Path;
use std::sync::{Arc, atomic::Ordering};

use bistre_protocol::{
    AppSettings, AttachmentInput, BistreError, BistreResult, DiagnosticKey, EngineEvent,
    NodeRecord, NodeRole, StorageFileEntry,
};

use crate::engine::execution_target::load_key_ring_from_vault;
use crate::events::{emit, emit_logged, note_write};
use crate::{
    off_worker::blocking,
    {BoxFuture, InProcessEngine, attachments, storage_files},
};

impl InProcessEngine {
    pub(crate) async fn get_provider_api_keys_inner(
        &self,
        provider_id: String,
    ) -> BistreResult<Vec<String>> {
        let vault = self.vault();
        blocking(move || Ok(load_key_ring_from_vault(&vault, &provider_id)?.all_keys())).await
    }

    pub(crate) async fn enqueue_steering_inner(
        &self,
        thread_id: String,
        content: String,
        lane: bistre_protocol::SteeringLane,
        attachment_inputs: Vec<AttachmentInput>,
        context_items: Vec<bistre_protocol::ResolvedContextItem>,
    ) -> BistreResult<bistre_protocol::SteeringMessage> {
        let trimmed = content.trim().to_owned();
        if trimmed.is_empty() && attachment_inputs.is_empty() {
            return Err(crate::tool_spill::err_invalid("empty_steering_message"));
        }
        let (data_dir, storage, events_tx, tid) = (
            self.data_dir.clone(),
            Arc::clone(&self.storage),
            self.events_tx.clone(),
            thread_id.clone(),
        );
        let (msg, active_status, pending_count) = blocking(move || {
            let mut stored = Vec::with_capacity(attachment_inputs.len());
            for input in &attachment_inputs {
                stored.push(attachments::ingest_attachment(&data_dir, input)?);
            }
            let sanitized_ctx = sanitize_context_attachments(&context_items);
            let attachments_json =
                crate::turn_context::encode_steering_payload(&stored, &sanitized_ctx);
            let active_run = storage
                .list_agent_runs(Some(&tid), true, 1)?
                .into_iter()
                .next();
            let run_id = active_run.as_ref().map(|r| r.id.clone());
            let mut active_status = active_run.map(|r| r.status);
            let msg = storage.enqueue_steering_message(
                tid.clone(),
                run_id,
                &trimmed,
                attachments_json,
                lane,
            )?;
            if lane == bistre_protocol::SteeringLane::FollowUp
                && active_status != Some(bistre_protocol::RunStatus::WaitingForTasks)
            {
                active_status = storage
                    .list_agent_runs(Some(&tid), true, 1)?
                    .into_iter()
                    .next()
                    .map(|r| r.status);
            }
            let pending_count =
                u32::try_from(storage.list_pending_steering(&tid)?.len()).unwrap_or(u32::MAX);
            emit_logged(
                &storage,
                &events_tx,
                Some(tid.clone()),
                EngineEvent::SteeringQueueChanged {
                    thread_id: tid,
                    pending_count,
                },
            );
            Ok((msg, active_status, pending_count))
        })
        .await?;
        let should_wake = match lane {
            bistre_protocol::SteeringLane::Steer => true,
            bistre_protocol::SteeringLane::FollowUp => {
                active_status == Some(bistre_protocol::RunStatus::WaitingForTasks)
                    && pending_count > 0
            }
        };
        if should_wake && self.wake_run(&thread_id) {
            tracing::debug!(
                thread_id = %thread_id,
                ?lane,
                "woke suspended run for steering message"
            );
        }
        Ok(msg)
    }

    pub(crate) async fn send_attachments_context_inner(
        &self,
        thread_id: String,
        parent_id: Option<String>,
        user_content: String,
        attachment_inputs: Vec<AttachmentInput>,
        context_items: Vec<bistre_protocol::ResolvedContextItem>,
    ) -> BistreResult<NodeRecord> {
        let trimmed = user_content.trim().to_owned();
        if trimmed.is_empty() && attachment_inputs.is_empty() {
            return Err(crate::tool_spill::err_invalid("empty_prompt"));
        }
        let data_dir = self.data_dir.clone();
        let stored_attachments = blocking(move || {
            let mut stored = Vec::with_capacity(attachment_inputs.len());
            for input in &attachment_inputs {
                stored.push(attachments::ingest_attachment(&data_dir, input)?);
            }
            Ok(stored)
        })
        .await?;
        let sanitized_ctx = sanitize_context_attachments(&context_items);
        self.send_stored_files_context_inner(
            thread_id,
            parent_id,
            trimmed,
            stored_attachments,
            sanitized_ctx,
            crate::agent::RunApprovalPolicy::INTERACTIVE,
        )
        .await
    }

    pub(crate) async fn send_stored_attachments_inner(
        &self,
        thread_id: String,
        parent_id: Option<String>,
        trimmed_content: String,
        stored_attachments: Vec<bistre_protocol::StoredAttachment>,
        origin: crate::agent::RunApprovalPolicy,
    ) -> BistreResult<NodeRecord> {
        self.send_stored_files_context_inner(
            thread_id,
            parent_id,
            trimmed_content,
            stored_attachments,
            Vec::new(),
            origin,
        )
        .await
    }

    async fn send_stored_files_context_inner(
        &self,
        thread_id: String,
        parent_id: Option<String>,
        trimmed_content: String,
        stored_attachments: Vec<bistre_protocol::StoredAttachment>,
        context_attachments: Vec<bistre_protocol::ResolvedContextItem>,
        origin: crate::agent::RunApprovalPolicy,
    ) -> BistreResult<NodeRecord> {
        let trimmed = trimmed_content.trim().to_owned();
        if trimmed.is_empty() && stored_attachments.is_empty() {
            return Err(crate::tool_spill::err_invalid("empty_prompt"));
        }
        self.await_boot_housekeeping().await;
        let deps = self.execution_target_deps();
        let events_tx = self.events_tx.clone();
        let (turn, user_node) = blocking(move || {
            let turn = deps.prepare_thread_turn(&thread_id, (None, None))?;
            let meta_json = Some(build_user_turn_meta(
                &stored_attachments,
                &context_attachments,
            ));
            let effective_text = if trimmed.is_empty() {
                crate::turn_context::fallback_attachment_text(&stored_attachments)
            } else {
                trimmed
            };
            let user_node = deps.storage.append_node(
                thread_id.clone(),
                parent_id,
                NodeRole::User,
                effective_text,
                meta_json,
            )?;
            emit(
                &events_tx,
                EngineEvent::NodeCommitted {
                    node: user_node.clone(),
                },
            );
            note_write(
                "draft_clear",
                deps.storage.save_draft(thread_id, String::new()),
            );
            Ok((turn, user_node))
        })
        .await?;
        self.spawn_prepared_stream_async(turn, user_node.id.clone(), origin)
            .await?;
        Ok(user_node)
    }

    super::engine_impl::async_methods! {
        self.reset_user_settings() -> AppSettings => { let storage = Arc::clone(&self.storage); let reset = blocking(move || storage_files::reset_user_settings(&storage)).await?; self.revoke_approvals(); Ok(reset) };
        self.list_storage_files() -> Vec<StorageFileEntry> => { let data_dir = self.data_dir.clone(); blocking(move || Ok(storage_files::list_storage_files(&data_dir))).await };
        self.delete_storage_file(rel_path: String) -> bool => { let data_dir = self.data_dir.clone(); blocking(move || storage_files::delete_storage_file(&data_dir, &rel_path)).await };
        self.clean_unused_storage_files() -> u64 => {
            if self.active_runs.load(Ordering::SeqCst) > 0 {
                return Err(crate::tool_spill::err_running("storage_gc_active_runs"));
            }
            let Ok(maint) = Arc::clone(&self.maintenance_lock).try_lock_owned() else {
                return Err(crate::tool_spill::err_running("storage_gc_maintenance_busy"));
            };
            let permit = self.try_acquire_maintenance_read("storage_gc_store_swap_in_progress")?;
            let (data_dir, storage) = (self.data_dir.clone(), Arc::clone(&self.storage));
            blocking(move || {
                let (_maint, _permit) = (maint, permit);
                storage_files::clean_unused_storage_files(&data_dir, &storage)
            })
            .await
        };
    }

    /// The workspace's hooks, their digest, and whether exactly this file is approved.
    #[cfg(feature = "desktop-host")]
    pub(crate) fn workspace_hooks_status_inner(
        &self,
        workspace_root: String,
    ) -> crate::off_worker::OffWorkerFuture<Option<crate::hooks::WorkspaceHooksStatus>> {
        crate::off_worker::off_worker(&self.storage, move |storage| {
            let root = Path::new(&workspace_root);
            let Some(file) = crate::hooks::load_workspace_hooks(root)? else {
                return Ok(None);
            };
            let approved = storage.get_kv_meta(&crate::hooks::hooks_approval_key(root))?;
            Ok(Some(crate::hooks::WorkspaceHooksStatus {
                approved: approved.as_deref() == Some(file.digest.as_str()),
                hooks: file.hooks,
                digest: file.digest,
            }))
        })
    }

    /// Non-desktop builds do not execute workspace lifecycle hooks.
    #[cfg(not(feature = "desktop-host"))]
    pub(crate) async fn workspace_hooks_status_inner(
        &self,
        _workspace_root: String,
    ) -> BistreResult<Option<crate::hooks::WorkspaceHooksStatus>> {
        std::future::ready(Ok(None)).await
    }

    /// Approves the hooks file the user reviewed; a file changed since is refused.
    #[cfg(feature = "desktop-host")]
    pub(crate) fn approve_workspace_hooks_inner(
        &self,
        workspace_root: String,
        digest: String,
    ) -> crate::off_worker::OffWorkerFuture<()> {
        crate::off_worker::off_worker(&self.storage, move |storage| {
            let root = Path::new(&workspace_root);
            let current = crate::hooks::load_workspace_hooks(root)?.map(|f| f.digest);
            if current.as_deref() != Some(digest.as_str()) {
                return Err(crate::tool_spill::err_invalid("hooks_changed"));
            }
            storage.set_kv_meta(crate::hooks::hooks_approval_key(root), digest)
        })
    }

    /// Non-desktop builds do not execute workspace lifecycle hooks.
    #[cfg(not(feature = "desktop-host"))]
    pub(crate) async fn approve_workspace_hooks_inner(
        &self,
        _workspace_root: String,
        _digest: String,
    ) -> BistreResult<()> {
        std::future::ready(Err(crate::tool_spill::err_invalid("desktop_host_required"))).await
    }

    /// Validates and saves a provider's custom headers and body, bound to its origin.
    pub(crate) async fn save_provider_overrides_inner(
        &self,
        provider_id: String,
        headers_json: String,
        body_json: String,
    ) -> BistreResult<()> {
        let pid = provider_id.clone();
        let res = crate::off_worker::off_worker(&self.storage, move |s| {
            let raw = s
                .get_provider(&pid)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            crate::provider_prefs::save_provider_overrides(
                s,
                &pid,
                &raw.base_url,
                &headers_json,
                &body_json,
            )
        })
        .await;
        if res.is_ok() {
            self.exact_token_cache.invalidate_provider(&provider_id);
        }
        res
    }

    pub(crate) async fn shutdown_inner(&self) -> BistreResult<()> {
        const RUN_DRAIN_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);
        self.shutdown_inner_with_timeouts(RUN_DRAIN_TIMEOUT, None)
            .await
    }
}

fn sanitize_context_attachments(
    items: &[bistre_protocol::ResolvedContextItem],
) -> Vec<bistre_protocol::ResolvedContextItem> {
    const MAX_ITEM_BYTES: usize = crate::context::resolvers::MAX_RESOLVED_BYTES + 1024;
    let mut out = Vec::new();
    for item in items
        .iter()
        .take(crate::context::resolvers::MAX_MENTIONS_PER_CALL)
    {
        let content = item.content.trim();
        if !item.ok || content.is_empty() {
            continue;
        }
        let clipped = if content.len() > MAX_ITEM_BYTES {
            let end = content.floor_char_boundary(MAX_ITEM_BYTES);
            content.get(..end).unwrap_or("").to_owned()
        } else {
            content.to_owned()
        };
        out.push(bistre_protocol::ResolvedContextItem {
            kind: item.kind,
            target: item.target.trim().to_owned(),
            label: item.label.trim().to_owned(),
            content: clipped,
            truncated: item.truncated || content.len() > MAX_ITEM_BYTES,
            ok: true,
            error_detail: None,
        });
    }
    out
}

#[derive(serde::Serialize)]
struct UserTurnMeta<'a> {
    origin: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    attachments: Option<&'a [bistre_protocol::StoredAttachment]>,
    #[serde(skip_serializing_if = "Option::is_none")]
    context_attachments: Option<&'a [bistre_protocol::ResolvedContextItem]>,
}

fn build_user_turn_meta(
    stored_attachments: &[bistre_protocol::StoredAttachment],
    context_attachments: &[bistre_protocol::ResolvedContextItem],
) -> String {
    if stored_attachments.is_empty() && context_attachments.is_empty() {
        return crate::goal::human_turn_meta();
    }
    let meta = UserTurnMeta {
        origin: crate::goal::ORIGIN_HUMAN,
        attachments: (!stored_attachments.is_empty()).then_some(stored_attachments),
        context_attachments: (!context_attachments.is_empty()).then_some(context_attachments),
    };
    match serde_json::to_string(&meta) {
        Ok(json) => json,
        Err(err) => {
            tracing::warn!(%err, "failed to serialize user turn metadata");
            crate::goal::human_turn_meta()
        }
    }
}
