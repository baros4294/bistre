//! Catalog- and preference-driven STT model and dictation provider resolution.

use bistre_protocol::ThinDeserialize;
use std::borrow::Cow;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ProviderDialect, ProviderProfile};
use bistre_storage::StorageHandle;
use serde_json::value::RawValue;

use crate::{
    provider_prefs::load_default_models,
    registry::{CatalogScope, Modality, ModelRates, RateTable},
};

#[derive(ThinDeserialize)]
struct CachedModelsPayload<'a> {
    #[thin_serde(borrow, default)]
    models: Vec<&'a RawValue>,
}

#[derive(ThinDeserialize)]
struct CachedModelIdEntry<'a> {
    #[thin_serde(borrow)]
    id: Cow<'a, str>,
}

fn load_cached_provider_model_ids(storage: &StorageHandle, provider_id: &str) -> Vec<String> {
    let key = format!("provider.cached_models:{provider_id}");
    let raw = match storage.get_kv_meta(&key) {
        Ok(Some(v)) if !v.trim().is_empty() => v,
        Ok(_) => return Vec::new(),
        Err(err) => {
            tracing::debug!(key = err.key.as_key(), "cached models lookup skipped");
            return Vec::new();
        }
    };
    let Ok(payload) = serde_json::from_str::<CachedModelsPayload<'_>>(&raw) else {
        return Vec::new();
    };
    payload
        .models
        .into_iter()
        .filter_map(
            |item| match serde_json::from_str::<CachedModelIdEntry<'_>>(item.get()) {
                Ok(entry) => {
                    let trimmed = entry.id.trim();
                    (!trimmed.is_empty()).then(|| trimmed.to_owned())
                }
                Err(_) => None,
            },
        )
        .collect()
}

fn is_catalog_transcription_model(rates: &ModelRates) -> bool {
    let reads_audio = rates
        .input_modalities
        .is_some_and(|m| m.contains(Modality::Audio) && !m.contains(Modality::Video));
    let writes_text_only = rates
        .output_modalities
        .is_some_and(|m| m.contains(Modality::Text) && !m.contains(Modality::Audio));
    reads_audio && writes_text_only
}

fn has_stt_capability_keyword(model_id: &str) -> bool {
    let lower = model_id.to_ascii_lowercase();
    lower
        .split(|c: char| !c.is_ascii_alphanumeric())
        .any(|seg| matches!(seg, "transcribe" | "transcription" | "stt" | "asr"))
}

/// Resolves the STT model for `provider` from persisted `DefaultModelsPrefs`, discovered
/// catalog/cached audio-transcription metadata, or `provider.default_model` (never hardcoded).
pub(crate) fn resolve_stt_model(
    storage: &StorageHandle,
    provider: &ProviderProfile,
    pricing: Option<&RateTable>,
) -> Option<String> {
    let defaults = load_default_models(storage);
    let configured = defaults.stt_model_id.trim();
    if !configured.is_empty()
        && (defaults.stt_provider_id.is_empty() || defaults.stt_provider_id == provider.id)
    {
        return Some(configured.to_owned());
    }
    if matches!(
        provider.dialect,
        ProviderDialect::OpenAi | ProviderDialect::CustomOpenAi
    ) {
        let cached = load_cached_provider_model_ids(storage, &provider.id);
        if let Some(table) = pricing {
            let scope = CatalogScope::of(provider);
            if let Some(found) = cached.iter().find(|id| {
                table
                    .lookup(&scope, id)
                    .as_ref()
                    .is_some_and(is_catalog_transcription_model)
            }) {
                return Some(found.clone());
            }
        }
        if let Some(found) = cached.iter().find(|id| has_stt_capability_keyword(id)) {
            return Some(found.clone());
        }
    }
    let fallback = provider.default_model.trim();
    (!fallback.is_empty()).then(|| fallback.to_owned())
}

fn is_audio_usable(p: &ProviderProfile) -> bool {
    p.is_enabled
        && matches!(
            p.dialect,
            ProviderDialect::OpenAi | ProviderDialect::GoogleGemini | ProviderDialect::CustomOpenAi
        )
        && (!p.requires_api_key() || p.has_api_key)
}

/// Resolves the provider and STT model for desktop dictation, preferring Settings > Default
/// models > Speech to text when configured.
pub(crate) fn resolve_dictation_provider(
    storage: &StorageHandle,
    profiles: &[ProviderProfile],
    pricing: &RateTable,
) -> BistreResult<(ProviderProfile, String)> {
    let defaults = load_default_models(storage);
    let pinned = defaults.stt_provider_id.trim();
    if !pinned.is_empty() {
        let chosen = profiles
            .iter()
            .find(|p| p.id == pinned && is_audio_usable(p))
            .cloned()
            .ok_or_else(|| BistreError::new(DiagnosticKey::ProviderPinnedUnavailable))?;
        let model = resolve_stt_model(storage, &chosen, Some(pricing))
            .ok_or_else(|| BistreError::new(DiagnosticKey::ProviderModelRequired))?;
        return Ok((chosen, model));
    }
    for p in profiles {
        if !is_audio_usable(p) {
            continue;
        }
        if let Some(model) = resolve_stt_model(storage, p, Some(pricing)) {
            return Ok((p.clone(), model));
        }
    }
    Err(BistreError::new(DiagnosticKey::ProviderNotConfigured))
}
