//! Live model catalog resolution, provider model enrichment, and batch catalog RPCs.

use std::collections::BTreeMap;
use std::sync::Arc;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, ModelCatalogInfo, ProviderModelInfo, ProviderProfile,
};
use bistre_storage::StorageHandle;

use crate::InProcessEngine;
use crate::provider_prefs::{ProviderAdvancedPrefs, load_provider_advanced};
use crate::providers::fetch_models_with_auth;
use crate::registry::{CatalogScope, Modality, ModelRates, RateTable};

const MAX_CATALOG_BATCH_MODELS: usize = 2_000;

impl InProcessEngine {
    /// Fetches a provider's `/models` list and enriches each entry with `PricingRegistry` metadata.
    pub(crate) async fn fetch_provider_models_inner(
        &self,
        provider_id: String,
    ) -> BistreResult<Vec<ProviderModelInfo>> {
        let storage = Arc::clone(&self.storage);
        let vault = self.vault();
        let (hydrated, adv, profile, keys) = crate::off_worker::blocking(move || {
            let raw = storage
                .get_provider(&provider_id)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            let hydrated =
                crate::engine::execution_target::hydrate_provider_with_vault(&vault, raw);
            let adv = load_provider_advanced(&storage, &provider_id);
            let profile = adv.speaking(&hydrated);
            let keys =
                crate::engine::execution_target::load_key_ring_from_vault(&vault, &provider_id)?;
            Ok((hydrated, adv, profile, keys))
        })
        .await?;
        let http = self.http_client()?;
        let models = fetch_models_with_auth(
            &http,
            &profile,
            &keys,
            adv.auth_mode,
            adv.allow_insecure_http,
        )
        .await?;
        Ok(self.enrich_provider_models_inner(&hydrated, &adv, models))
    }

    /// The catalog's entry for `model_id` as `provider_id` serves it.
    pub(crate) async fn lookup_model_catalog_info_inner(
        &self,
        provider_id: &str,
        model_id: &str,
    ) -> BistreResult<Option<ModelCatalogInfo>> {
        let clean = model_id.trim();
        if clean.is_empty() {
            return Ok(None);
        }
        let pid = provider_id.to_owned();
        let (scope, adv) = crate::off_worker::off_worker(&self.storage, move |storage| {
            let scope = catalog_scope_from_storage(storage, &pid)?;
            let adv = load_provider_advanced(storage, &pid);
            Ok((scope, adv))
        })
        .await?;
        let raw_rates = self.pricing().rates_for(&scope, clean).await;
        let snap = self.pricing().snapshot();
        Ok(build_model_catalog_info(&snap, &adv, clean, raw_rates))
    }

    /// Enriches a provider's fetched model list using the current `PricingRegistry` snapshot
    /// and saved provider overrides without making any extra network calls.
    pub(crate) fn enrich_provider_models_inner(
        &self,
        provider: &ProviderProfile,
        adv: &ProviderAdvancedPrefs,
        mut models: Vec<ProviderModelInfo>,
    ) -> Vec<ProviderModelInfo> {
        let scope = CatalogScope::of(provider);
        let snap = self.pricing().snapshot();
        for model in &mut models {
            let clean = model.id.trim();
            if !clean.is_empty() {
                let raw_rates = snap.lookup(&scope, clean);
                model.catalog = build_model_catalog_info(&snap, adv, clean, raw_rates);
            }
        }
        models
    }

    /// Batch-resolves catalog metadata for `model_ids` under `provider_id` from the current
    /// `PricingRegistry` snapshot and provider overrides without calling provider `/models`.
    pub(crate) fn resolve_provider_model_catalog_inner(
        &self,
        provider_id: &str,
        model_ids: &[String],
    ) -> BistreResult<BTreeMap<String, ModelCatalogInfo>> {
        let scope = self.catalog_scope(provider_id)?;
        let adv = load_provider_advanced(&self.storage, provider_id);
        let snap = self.pricing().snapshot();
        let mut out = BTreeMap::new();
        for raw_id in model_ids.iter().take(MAX_CATALOG_BATCH_MODELS) {
            let clean = raw_id.trim();
            if clean.is_empty() || out.contains_key(clean) {
                continue;
            }
            let raw_rates = snap.lookup(&scope, clean);
            if let Some(info) = build_model_catalog_info(&snap, &adv, clean, raw_rates) {
                out.insert(clean.to_owned(), info);
            }
        }
        Ok(out)
    }

    /// The catalog scope of a saved provider; an unknown id is an error.
    pub(crate) fn catalog_scope(&self, provider_id: &str) -> BistreResult<CatalogScope> {
        catalog_scope_from_storage(&self.storage, provider_id)
    }
}

pub(crate) fn catalog_scope_from_storage(
    storage: &StorageHandle,
    provider_id: &str,
) -> BistreResult<CatalogScope> {
    storage
        .list_providers()?
        .iter()
        .find(|p| p.id == provider_id)
        .map(CatalogScope::of)
        .ok_or_else(|| crate::tool_spill::err_not_found("provider_missing"))
}

fn build_model_catalog_info(
    snap: &RateTable,
    adv: &ProviderAdvancedPrefs,
    clean: &str,
    raw_rates: Option<ModelRates>,
) -> Option<ModelCatalogInfo> {
    let rates = adv.resolve_rates(clean, raw_rates);
    let out_override = adv.output_modalities(clean, rates.clone());
    if rates.is_none() && out_override.is_none() {
        return None;
    }
    let (default_voice, aspect_ratios, resolutions, durations_s) = snap.extras(clean).map_or_else(
        || (None, Vec::new(), Vec::new(), Vec::new()),
        |e| {
            (
                e.voice.clone(),
                e.aspect_ratios.clone(),
                e.resolutions.clone(),
                e.durations_s.clone(),
            )
        },
    );
    let has_rates = rates.is_some();
    let r = rates.unwrap_or_default();
    let out = out_override.or(r.output_modalities);
    let writes_text = out.is_none_or(|m| m.contains(Modality::Text));
    let writes_images = out.is_some_and(|m| m.contains(Modality::Image));
    let writes_video = out.is_some_and(|m| m.contains(Modality::Video));
    let writes_audio = out.is_some_and(|m| m.contains(Modality::Audio));
    let writes_embeddings = out.is_some_and(|m| m.contains(Modality::Embedding));
    // Pure media models have no token prices; text and embedding models report input token prices.
    Some(ModelCatalogInfo {
        context_window: has_rates.then_some(r.context_tokens).flatten(),
        max_output_tokens: has_rates.then_some(r.max_output_tokens).flatten(),
        input_per_mtok_micros: (has_rates && (writes_text || writes_embeddings))
            .then_some(r.input_per_mtok),
        output_per_mtok_micros: (has_rates && writes_text).then_some(r.output_per_mtok),
        cached_input_per_mtok_micros: has_rates.then_some(r.cached_input_per_mtok).flatten(),
        cache_write_per_mtok_micros: has_rates.then_some(r.cache_write_per_mtok).flatten(),
        cache_write_1h_per_mtok_micros: has_rates.then_some(r.cache_write_1h_per_mtok).flatten(),
        reasoning_per_mtok_micros: (has_rates && writes_text)
            .then_some(r.reasoning_per_mtok)
            .flatten(),
        reasoning: has_rates.then_some(r.reasoning).flatten(),
        supports_tools: has_rates.then_some(r.supports_tools).flatten(),
        effort_levels: r.effort_levels.map_or_else(Vec::new, |set| {
            set.levels().map(|l| l.as_str().to_owned()).collect()
        }),
        writes_text,
        writes_images,
        writes_video,
        writes_audio,
        writes_embeddings,
        default_voice,
        aspect_ratios,
        resolutions,
        durations_s,
        reads_images: r.input_modalities.map(|m| m.contains(Modality::Image)),
        reads_audio: r.input_modalities.map(|m| m.contains(Modality::Audio)),
        reads_video: r.input_modalities.map(|m| m.contains(Modality::Video)),
        reads_pdf: r.input_modalities.map(|m| m.contains(Modality::File)),
    })
}
