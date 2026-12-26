//! Owned, `'static + Send` execution-target resolution helpers shared by `InProcessEngine`
//! and blocking-pool (`off_worker`) request preparation.

use std::collections::HashSet;
use std::sync::{Arc, Mutex};

use bistre_crypto::LocalSecretVault;
use bistre_protocol::{
    AppSettings, AssistantRecord, BistreError, BistreResult, DiagnosticKey, GenerationParams,
    ProviderDialect, ProviderProfile, ReasoningEffort, ThreadSummary, lock_or_recover,
};
use bistre_storage::StorageHandle;
use zeroize::Zeroizing;

use crate::credentials::KeyRing;
use crate::{InProcessEngine, events, provider_prefs, registry};

fn non_empty(s: &str) -> Option<&str> {
    let t = s.trim();
    (!t.is_empty()).then_some(t)
}

/// Owned snapshot of engine handles needed to resolve a chat's execution target on a blocking
/// pool thread without borrowing `&InProcessEngine`.
pub(crate) struct ExecutionTargetDeps {
    pub(crate) storage: Arc<StorageHandle>,
    pub(crate) vault: Arc<LocalSecretVault>,
    pub(crate) prices: Arc<registry::RateTable>,
    pub(crate) reasoning_unsupported: Arc<Mutex<HashSet<(String, String)>>>,
}

/// Loads every stored key for a provider (one vault entry, newline separated).
fn load_key_ring_from_vault(vault: &LocalSecretVault, provider_id: &str) -> BistreResult<KeyRing> {
    let raw = vault.get(&InProcessEngine::vault_key(provider_id))?;
    match raw {
        Some(bytes) => {
            let s = Zeroizing::new(
                String::from_utf8(bytes.to_vec())
                    .map_err(|_| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?,
            );
            Ok(KeyRing::from_vault_text(&s))
        }
        None => Ok(KeyRing::default()),
    }
}

fn hydrate_provider_with_vault(
    vault: &LocalSecretVault,
    mut profile: ProviderProfile,
) -> ProviderProfile {
    let has_key = events::ok_or_warn(
        vault.contains(&InProcessEngine::vault_key(&profile.id)),
        "vault contains lookup failed",
    )
    .unwrap_or(false);
    profile.has_api_key = has_key;
    if !has_key {
        profile.key_hint.clear();
    }
    profile
}

fn hydrated_providers_with(
    storage: &StorageHandle,
    vault: &LocalSecretVault,
) -> BistreResult<Vec<ProviderProfile>> {
    Ok(storage
        .list_providers()?
        .into_iter()
        .map(|p| hydrate_provider_with_vault(vault, p))
        .collect())
}

impl ExecutionTargetDeps {
    pub(crate) fn load_key_ring(&self, provider_id: &str) -> BistreResult<KeyRing> {
        load_key_ring_from_vault(&self.vault, provider_id)
    }

    pub(crate) fn hydrated_providers(&self) -> BistreResult<Vec<ProviderProfile>> {
        hydrated_providers_with(&self.storage, &self.vault)
    }

    pub(crate) fn select_provider_profile(
        &self,
        settings: &AppSettings,
        default_models: &provider_prefs::DefaultModelsPrefs,
        pinned_provider_id: Option<&str>,
    ) -> BistreResult<(ProviderProfile, KeyRing)> {
        let profiles = self.hydrated_providers()?;
        if let Some(pid) = pinned_provider_id
            && !profiles
                .iter()
                .any(|p| p.id == pid && p.is_enabled && (!p.requires_api_key() || p.has_api_key))
        {
            return Err(BistreError::new(DiagnosticKey::ProviderPinnedUnavailable));
        }
        let requested_provider_id = pinned_provider_id
            .or_else(|| non_empty(&default_models.global_provider_id))
            .or_else(|| non_empty(&settings.active_provider_id));
        let selected = requested_provider_id
            .and_then(|pid| profiles.iter().find(|p| p.id == pid && p.is_enabled))
            .or_else(|| {
                profiles
                    .iter()
                    .find(|p| p.is_enabled && (!p.requires_api_key() || p.has_api_key))
            })
            .cloned()
            .ok_or_else(|| BistreError::new(DiagnosticKey::ProviderNotConfigured))?;
        let api_key = self.load_key_ring(&selected.id)?;
        if selected.requires_api_key() && api_key.is_empty() {
            return Err(BistreError::new(DiagnosticKey::ProviderNotConfigured));
        }
        Ok((selected, api_key))
    }

    pub(crate) fn resolve_execution_target(
        &self,
        settings: &AppSettings,
        thread: &ThreadSummary,
        assistant: Option<&AssistantRecord>,
        overrides: (Option<&str>, Option<&str>),
    ) -> BistreResult<(ProviderProfile, KeyRing, String, GenerationParams)> {
        let (explicit_provider, explicit_model) = (
            overrides.0.and_then(non_empty),
            overrides.1.and_then(non_empty),
        );
        let default_models = provider_prefs::load_default_models(&self.storage);
        // A provider pinned by the run override, chat, or assistant is used or the request fails:
        // falling back could send the chat to another, possibly paid, vendor.
        let pinned_provider_id = explicit_provider
            .or_else(|| thread.provider_id_override.as_deref().and_then(non_empty))
            .or_else(|| assistant.and_then(|a| non_empty(&a.default_provider_id)));
        let (selected, api_key) =
            self.select_provider_profile(settings, &default_models, pinned_provider_id)?;

        let matches_selected = |prov: &str| prov.is_empty() || prov == selected.id;
        let model = explicit_model
            .or_else(|| {
                explicit_provider.is_none().then(|| {
                    thread
                        .model_id_override
                        .as_deref()
                        .and_then(non_empty)
                        .or_else(|| assistant.and_then(|a| non_empty(&a.default_model_id)))
                        .or_else(|| {
                            matches_selected(&default_models.global_provider_id)
                                .then(|| non_empty(&default_models.global_model_id))
                                .flatten()
                        })
                        .or_else(|| {
                            matches_selected(&settings.active_provider_id)
                                .then(|| non_empty(&settings.active_model_id))
                                .flatten()
                        })
                })?
            })
            .unwrap_or(selected.default_model.trim())
            .to_owned();

        if model.is_empty() {
            return Err(BistreError::new(DiagnosticKey::ProviderModelRequired));
        }

        let prov_adv = provider_prefs::load_provider_advanced(&self.storage, &selected.id);
        let wired_dialect = prov_adv.speaking(&selected).dialect;
        let scope = registry::CatalogScope::of(&selected);
        let reasoning_effort = self.resolve_reasoning_effort(
            &scope,
            &selected.id,
            &model,
            &settings.reasoning_effort,
            &prov_adv.default_thinking_effort,
        );
        let gen_params = GenerationParams {
            temperature_milli: thread
                .temperature_milli
                .or_else(|| assistant.and_then(|a| a.temperature_milli)),
            max_output_tokens: thread
                .max_output_tokens
                .or_else(|| assistant.and_then(|a| a.max_output_tokens))
                .or_else(|| prov_adv.max_output_tokens(&model))
                .or_else(|| self.anthropic_output_limit(&scope, wired_dialect, &model)),
            top_p_milli: thread
                .top_p_milli
                .or_else(|| assistant.and_then(|a| a.top_p_milli)),
            reasoning_effort,
        };

        Ok((selected, api_key, model, gen_params))
    }

    /// Resolves the request's thinking effort: explicit global/composer choice wins over the
    /// provider's default effort without catalog clamping. Under `Adaptive`, models known not
    /// to support reasoning are suppressed to `Off`.
    pub(crate) fn resolve_reasoning_effort(
        &self,
        scope: &registry::CatalogScope,
        provider_id: &str,
        model: &str,
        global_effort: &str,
        provider_default: &ReasoningEffort,
    ) -> ReasoningEffort {
        let rates = self.prices.lookup(scope, model);
        let catalog_says_no = rates.and_then(|r| r.reasoning) == Some(false);
        let runtime_says_no = lock_or_recover(&self.reasoning_unsupported, "reasoning_unsupported")
            .contains(&(provider_id.to_owned(), model.to_owned()));
        let wanted = match ReasoningEffort::parse(global_effort) {
            ReasoningEffort::Adaptive => provider_default.clone(),
            explicit => explicit,
        };
        if matches!(wanted, ReasoningEffort::Adaptive) && (catalog_says_no || runtime_says_no) {
            return ReasoningEffort::Off;
        }
        wanted
    }

    /// Anthropic requires `max_tokens`; it is the model's own limit from the registry,
    /// never a fixed number (the request body keeps a fallback when the model is unknown).
    pub(crate) fn anthropic_output_limit(
        &self,
        scope: &registry::CatalogScope,
        dialect: ProviderDialect,
        model: &str,
    ) -> Option<u32> {
        (dialect == ProviderDialect::Anthropic)
            .then(|| {
                self.prices
                    .lookup(scope, model)
                    .and_then(|r| r.max_output_tokens)
            })
            .flatten()
    }
}

impl InProcessEngine {
    pub(crate) fn execution_target_deps(&self) -> ExecutionTargetDeps {
        ExecutionTargetDeps {
            storage: Arc::clone(&self.storage),
            vault: Arc::clone(&self.vault),
            prices: self.pricing().snapshot(),
            reasoning_unsupported: Arc::clone(&self.reasoning_unsupported),
        }
    }

    pub(crate) fn vault_key(provider_id: &str) -> String {
        format!("provider_api_key:{provider_id}")
    }

    pub(crate) fn load_key_ring(&self, provider_id: &str) -> BistreResult<KeyRing> {
        load_key_ring_from_vault(&self.vault, provider_id)
    }

    pub(crate) fn hydrate_provider(&self, profile: ProviderProfile) -> ProviderProfile {
        hydrate_provider_with_vault(&self.vault, profile)
    }

    pub(crate) fn hydrated_providers(&self) -> BistreResult<Vec<ProviderProfile>> {
        hydrated_providers_with(&self.storage, &self.vault)
    }

    pub(crate) fn resolve_execution_target(
        &self,
        settings: &AppSettings,
        thread: &ThreadSummary,
        assistant: Option<&AssistantRecord>,
        overrides: (Option<&str>, Option<&str>),
    ) -> BistreResult<(ProviderProfile, KeyRing, String, GenerationParams)> {
        self.execution_target_deps()
            .resolve_execution_target(settings, thread, assistant, overrides)
    }
}
