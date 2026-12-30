//! Persisted default model slot routing preferences (`kv_meta['settings.default_models']`).

use crate::ThinDeserialize;
use serde::Serialize;

const DEFAULT_TRANSLATION_LANGUAGE: &str = "English";

const fn default_true() -> bool {
    true
}

fn default_translation_target_language() -> String {
    DEFAULT_TRANSLATION_LANGUAGE.to_owned()
}

/// Canonical Rust representation of `kv_meta['settings.default_models']`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
#[serde(rename_all = "camelCase")]
pub struct DefaultModelsPrefs {
    #[serde(default)]
    pub global_provider_id: String,
    #[serde(default)]
    pub global_model_id: String,
    #[serde(default = "default_true")]
    pub title_follow_global: bool,
    #[serde(default)]
    pub title_provider_id: String,
    #[serde(default)]
    pub title_model_id: String,
    #[serde(default)]
    pub title_prompt_template: String,
    #[serde(default = "default_true")]
    pub summary_follow_global: bool,
    #[serde(default)]
    pub summary_provider_id: String,
    #[serde(default)]
    pub summary_model_id: String,
    #[serde(default = "default_true")]
    pub translation_follow_global: bool,
    #[serde(default)]
    pub translation_provider_id: String,
    #[serde(default)]
    pub translation_model_id: String,
    #[serde(default = "default_translation_target_language")]
    pub translation_target_language: String,
    #[serde(default)]
    pub speech_provider_id: String,
    #[serde(default)]
    pub speech_model_id: String,
    #[serde(default)]
    pub stt_provider_id: String,
    #[serde(default)]
    pub stt_model_id: String,
}

impl Default for DefaultModelsPrefs {
    fn default() -> Self {
        Self {
            global_provider_id: String::new(),
            global_model_id: String::new(),
            title_follow_global: true,
            title_provider_id: String::new(),
            title_model_id: String::new(),
            title_prompt_template: String::new(),
            summary_follow_global: true,
            summary_provider_id: String::new(),
            summary_model_id: String::new(),
            translation_follow_global: true,
            translation_provider_id: String::new(),
            translation_model_id: String::new(),
            translation_target_language: default_translation_target_language(),
            speech_provider_id: String::new(),
            speech_model_id: String::new(),
            stt_provider_id: String::new(),
            stt_model_id: String::new(),
        }
    }
}

fn trim_in_place(s: &mut String) {
    let trimmed = s.trim();
    if trimmed.len() != s.len() {
        *s = trimmed.to_owned();
    }
}

impl DefaultModelsPrefs {
    /// Parses persisted `settings.default_models` JSON using canonical defaults for missing
    /// or malformed input, without allocating a `serde_json::Value` DOM.
    #[must_use]
    pub fn from_json(raw: Option<&str>) -> Self {
        let Some(text) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
            return Self::default();
        };
        let Ok(mut prefs) = serde_json::from_str::<Self>(text) else {
            return Self::default();
        };
        trim_in_place(&mut prefs.global_provider_id);
        trim_in_place(&mut prefs.global_model_id);
        trim_in_place(&mut prefs.title_provider_id);
        trim_in_place(&mut prefs.title_model_id);
        trim_in_place(&mut prefs.title_prompt_template);
        trim_in_place(&mut prefs.summary_provider_id);
        trim_in_place(&mut prefs.summary_model_id);
        trim_in_place(&mut prefs.translation_provider_id);
        trim_in_place(&mut prefs.translation_model_id);
        trim_in_place(&mut prefs.translation_target_language);
        if prefs.translation_target_language.is_empty() {
            prefs.translation_target_language = default_translation_target_language();
        }
        trim_in_place(&mut prefs.speech_provider_id);
        trim_in_place(&mut prefs.speech_model_id);
        trim_in_place(&mut prefs.stt_provider_id);
        trim_in_place(&mut prefs.stt_model_id);
        prefs
    }
}
