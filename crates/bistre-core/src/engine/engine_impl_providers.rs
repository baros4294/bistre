//! Blocking-pool (`off_worker`) helpers for provider, settings, thread, and draft mutations on `InProcessEngine`.

use bistre_crypto::LocalSecretVault;
use bistre_protocol::{
    AppSettings, BistreError, BistreResult, DiagnosticKey, DraftRecord, EngineEvent, NodeRecord,
    NodeRole, ProviderDialect, ProviderPatch, ProviderProfile, RunStatus, ThreadPatch,
    ThreadSummary,
};
use bistre_storage::StorageHandle;

use crate::{
    InProcessEngine, PowerLeasePolicy, credentials,
    engine::execution_target::{hydrate_provider_with_vault, load_key_ring_from_vault},
    events::{emit, emit_diag},
    off_worker::off_worker,
};

fn store_provider_keys_sync(
    storage: &StorageHandle,
    vault: &LocalSecretVault,
    id: &str,
    raw_key: &str,
    enable: bool,
) -> BistreResult<Option<ProviderProfile>> {
    let keys = credentials::parse_api_keys(raw_key);
    let clean = credentials::encode_api_keys(&keys);
    if clean.is_empty() {
        return Ok(None);
    }
    vault.put(&InProcessEngine::vault_key(id), clean.as_bytes())?;
    let patch = ProviderPatch {
        key_hint: Some(credentials::key_hint_for(&keys)),
        is_enabled: enable.then_some(true),
        ..ProviderPatch::default()
    };
    storage.update_provider(id.to_owned(), patch).map(Some)
}

/// Activates `provider_id` / `default_model` if no active provider is configured yet,
/// returning `settings.pricing_auto_refresh` so the caller can trigger async pricing refresh.
fn activate_provider_if_unset_sync(
    storage: &StorageHandle,
    provider_id: &str,
    default_model: &str,
) -> BistreResult<bool> {
    let mut settings = storage.load_settings()?;
    let pricing_auto_refresh = settings.pricing_auto_refresh;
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
        storage.save_settings(settings)?;
    }
    Ok(pricing_auto_refresh)
}

impl InProcessEngine {
    pub(crate) async fn list_providers_inner(&self) -> BistreResult<Vec<ProviderProfile>> {
        let vault = self.vault();
        off_worker(&self.storage, move |s| {
            Ok(s.list_providers()?
                .into_iter()
                .map(|p| hydrate_provider_with_vault(&vault, p))
                .collect())
        })
        .await
    }

    pub(crate) async fn clear_provider_api_key_inner(
        &self,
        provider_id: String,
    ) -> BistreResult<ProviderProfile> {
        let vault = self.vault();
        let pid = provider_id.clone();
        let res = off_worker(&self.storage, move |s| {
            vault.delete(&Self::vault_key(&pid))?;
            let patch = ProviderPatch {
                key_hint: Some(String::new()),
                ..ProviderPatch::default()
            };
            Ok(hydrate_provider_with_vault(
                &vault,
                s.update_provider(pid, patch)?,
            ))
        })
        .await;
        self.exact_token_cache.invalidate_provider(&provider_id);
        res
    }

    pub(crate) async fn update_provider_inner(
        &self,
        provider_id: String,
        patch: ProviderPatch,
    ) -> BistreResult<ProviderProfile> {
        let sets_default = matches!(&patch.default_model, Some(m) if !m.trim().is_empty());
        let vault = self.vault();
        let pid = provider_id.clone();
        let res = off_worker(&self.storage, move |s| {
            let updated = s.update_provider(pid, patch)?;
            let headers_cleared = crate::provider_prefs::drop_headers_if_origin_changed(
                s,
                &updated.id,
                &updated.base_url,
            )?;
            if sets_default {
                activate_provider_if_unset_sync(s, &updated.id, &updated.default_model)?;
            }
            Ok((
                hydrate_provider_with_vault(&vault, updated),
                headers_cleared,
            ))
        })
        .await;
        self.exact_token_cache.invalidate_provider(&provider_id);
        let (hydrated, headers_cleared) = res?;
        if headers_cleared {
            emit_diag(&self.events_tx, DiagnosticKey::ProviderHeadersCleared, None);
        }
        Ok(hydrated)
    }

    pub(crate) async fn set_provider_api_key_inner(
        &self,
        provider_id: String,
        api_key: String,
    ) -> BistreResult<ProviderProfile> {
        let vault = self.vault();
        let (hydrated, pricing_auto_refresh) = off_worker(&self.storage, move |s| {
            let _existing = s
                .get_provider(&provider_id)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            let updated = store_provider_keys_sync(s, &vault, &provider_id, &api_key, true)?
                .ok_or_else(|| crate::tool_spill::err_invalid("empty_api_key"))?;
            let auto_refresh =
                activate_provider_if_unset_sync(s, &provider_id, &updated.default_model)?;
            Ok((hydrate_provider_with_vault(&vault, updated), auto_refresh))
        })
        .await?;
        if pricing_auto_refresh {
            self.pricing().ensure_fresh(self.web());
        }
        Ok(hydrated)
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "Explicit provider creation fields map directly across EngineClient implementations."
    )]
    pub(crate) async fn create_provider_inner(
        &self,
        name: String,
        dialect: ProviderDialect,
        base_url: String,
        default_model: String,
        icon_slug: String,
        custom_icon_path: String,
        api_key: Option<String>,
    ) -> BistreResult<ProviderProfile> {
        let vault = self.vault();
        off_worker(&self.storage, move |s| {
            let mut created = s.create_provider(
                &name,
                dialect,
                &base_url,
                &default_model,
                &icon_slug,
                &custom_icon_path,
            )?;
            if let Some(raw_key) = api_key
                && let Some(updated) =
                    store_provider_keys_sync(s, &vault, &created.id, &raw_key, false)?
            {
                created = updated;
            }
            activate_provider_if_unset_sync(s, &created.id, &created.default_model)?;
            Ok(hydrate_provider_with_vault(&vault, created))
        })
        .await
    }

    pub(crate) async fn export_provider_share_code_inner(
        &self,
        provider_id: String,
        include_api_key: bool,
    ) -> BistreResult<String> {
        let vault = self.vault();
        off_worker(&self.storage, move |s| {
            let existing = s
                .get_provider(&provider_id)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            let profile = hydrate_provider_with_vault(&vault, existing);
            let adv = crate::provider_prefs::load_provider_advanced(s, &provider_id);
            let key_opt = if include_api_key {
                load_key_ring_from_vault(&vault, &provider_id)?
                    .rotation()
                    .first()
                    .copied()
                    .filter(|k| !k.is_empty())
                    .map(str::to_owned)
            } else {
                None
            };
            crate::providers::provider_share::export_provider_share_code(
                &profile,
                &adv,
                key_opt.as_deref(),
            )
        })
        .await
    }

    pub(crate) async fn import_provider_share_code_inner(
        &self,
        code: String,
    ) -> BistreResult<ProviderProfile> {
        let payload = crate::providers::provider_share::import_provider_share_code(&code)?;
        let dialect = ProviderDialect::parse(&payload.dialect);
        let adv_json = crate::providers::provider_share::adv_json_for_payload(&payload);
        let vault = self.vault();
        off_worker(&self.storage, move |s| {
            let created = s.create_provider(
                payload.name.trim(),
                dialect,
                payload.base_url.trim(),
                payload.default_model.trim(),
                "",
                "",
            )?;
            s.set_kv_meta(format!("provider.adv:{}", created.id), adv_json)?;
            let updated = match payload.api_key.as_deref() {
                Some(key) => store_provider_keys_sync(s, &vault, &created.id, key, true)?,
                None => None,
            };
            let profile = updated.unwrap_or(created);
            activate_provider_if_unset_sync(s, &profile.id, &profile.default_model)?;
            Ok(hydrate_provider_with_vault(&vault, profile))
        })
        .await
    }

    pub(crate) async fn save_settings_inner(
        &self,
        settings: AppSettings,
    ) -> BistreResult<AppSettings> {
        let saved = off_worker(&self.storage, move |s| s.save_settings(settings)).await?;
        self.revoke_approvals();
        let status = self.power.update_policy(PowerLeasePolicy {
            keep_awake_while_running: saved.keep_awake_while_running,
            windows_keep_awake_on_battery: saved.windows_keep_awake_on_battery,
        });
        emit(&self.events_tx, EngineEvent::PowerStatusChanged { status });
        Ok(saved)
    }

    pub(crate) async fn update_thread_inner(
        &self,
        thread_id: String,
        patch: ThreadPatch,
    ) -> BistreResult<ThreadSummary> {
        let revoke = patch.workspace_id.is_some() || patch.mode.is_some();
        let updated = off_worker(&self.storage, move |s| s.update_thread(thread_id, patch)).await?;
        if revoke {
            self.revoke_approvals();
        }
        Ok(updated)
    }

    pub(crate) async fn retry_run_now_inner(&self, thread_id: String) -> BistreResult<bool> {
        let tid = thread_id.clone();
        let active = off_worker(&self.storage, move |s| {
            s.list_agent_runs(Some(&tid), true, 10)
        })
        .await?;
        Ok(!active
            .iter()
            .any(|r| r.status == RunStatus::WaitingForTasks)
            && self.wake_run(&thread_id))
    }

    pub(crate) async fn save_draft_inner(
        &self,
        thread_id: String,
        text: String,
    ) -> BistreResult<DraftRecord> {
        let tid = thread_id.clone();
        let draft = off_worker(&self.storage, move |s| s.save_draft(tid, text)).await?;
        emit(
            &self.events_tx,
            EngineEvent::DraftSaved {
                thread_id,
                updated_at_ms: draft.updated_at_ms,
            },
        );
        Ok(draft)
    }

    pub(crate) async fn append_node_inner(
        &self,
        thread_id: String,
        parent_id: Option<String>,
        role: NodeRole,
        content: String,
        provider_meta_json: Option<String>,
    ) -> BistreResult<NodeRecord> {
        let node = off_worker(&self.storage, move |s| {
            s.append_node(thread_id, parent_id, role, content, provider_meta_json)
        })
        .await?;
        emit(
            &self.events_tx,
            EngineEvent::NodeCommitted { node: node.clone() },
        );
        Ok(node)
    }
}
