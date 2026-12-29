//! Runtime loaders for persisted provider advanced flags (`provider.adv:<id>`),
//! custom header/body overrides (`provider.overrides:<id>`), default model slots
//! (`settings.default_models`), per-thread spend caps (`thread_spend_limit:<tid>`),
//! and per-thread assistant reply prefill (`thread_reply_prefill:<tid>`).

mod model_override;
mod parse;
mod store;

#[cfg(test)]
mod tests;

use std::collections::HashMap;

use bistre_protocol::ReasoningEffort;
use serde_json::{Map, Value};

use crate::{
    providers::AuthMode,
    registry::{ModalitySet, ModelRates},
};

/// Parsed `settings.default_models` slot routing configuration.
pub(crate) use bistre_protocol::DefaultModelsPrefs;
pub(crate) use model_override::ModelOverride;
pub(crate) use store::{
    drop_headers_if_origin_changed, load_default_models, load_provider_advanced,
    load_provider_overrides, load_thread_reply_prefill, load_thread_spend_limit,
    save_provider_overrides,
};

/// The API formats a Custom provider can speak, as saved under `customDialect` (any other value,
/// including the default `openai_chat`, means Chat Completions).
pub(crate) const CUSTOM_DIALECTS: [(&str, bistre_protocol::ProviderDialect); 3] = [
    ("openai_responses", bistre_protocol::ProviderDialect::OpenAi),
    (
        "anthropic_messages",
        bistre_protocol::ProviderDialect::Anthropic,
    ),
    (
        "gemini_interactions",
        bistre_protocol::ProviderDialect::GoogleGemini,
    ),
];

/// Parsed `provider.adv:<id>` preferences.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Independent per-provider wire-feature flags persisted in kv_meta JSON."
)]
#[derive(Debug, Clone)]
pub(crate) struct ProviderAdvancedPrefs {
    /// The wire format a Custom provider speaks (Advanced > API format); `None` keeps
    /// OpenAI-compatible Chat Completions.
    pub custom_dialect: Option<bistre_protocol::ProviderDialect>,
    /// A replacement request path after the base URL (Advanced > Endpoint path).
    pub endpoint_path: Option<String>,
    /// How the API key is sent (Advanced > Authentication).
    pub auth_mode: AuthMode,
    /// Per-provider default thinking effort used when the global effort is `Adaptive`.
    pub default_thinking_effort: ReasoningEffort,
    pub use_stateful_chaining: bool,
    pub use_legacy_fallback: bool,
    pub anthropic_cache_1h: bool,
    pub enable_server_compaction: bool,
    /// Advanced > the provider's own tools (Gemini `url_context` and `code_execution`,
    /// Anthropic `web_fetch` and `code_execution`), sent beside Bistre's tools.
    pub provider_tools: bool,
    /// Advanced > the provider's tools billed per call (Anthropic and `OpenAI` web search,
    /// `OpenAI` code interpreter); their fee is counted after the reply.
    pub paid_provider_tools: bool,
    /// Interactive provider service tier (`Auto` leaves the provider default).
    pub service_tier: bistre_protocol::ServiceTier,
    /// Opt-in server-side `background: true` long decode with stream resume (only active when
    /// server storage is enabled, never under `Private requests`).
    pub background_long_decode: bool,
    /// Explicit per-provider opt-in allowing non-loopback `http://` endpoints (default `false`).
    pub allow_insecure_http: bool,
    pub model_overrides: HashMap<String, ModelOverride>,
}

impl Default for ProviderAdvancedPrefs {
    fn default() -> Self {
        Self {
            custom_dialect: None,
            endpoint_path: None,
            auth_mode: AuthMode::Native,
            default_thinking_effort: ReasoningEffort::Adaptive,
            use_stateful_chaining: false,
            use_legacy_fallback: true,
            anthropic_cache_1h: false,
            enable_server_compaction: true,
            provider_tools: false,
            paid_provider_tools: false,
            service_tier: bistre_protocol::ServiceTier::Auto,
            background_long_decode: false,
            allow_insecure_http: false,
            model_overrides: HashMap::new(),
        }
    }
}

impl ProviderAdvancedPrefs {
    /// `provider` as it is called: a Custom provider speaks its chosen API format.
    pub(crate) fn speaking(
        &self,
        provider: &bistre_protocol::ProviderProfile,
    ) -> bistre_protocol::ProviderProfile {
        let mut wired = provider.clone();
        if provider.dialect == bistre_protocol::ProviderDialect::CustomOpenAi
            && let Some(dialect) = self.custom_dialect
        {
            wired.dialect = dialect;
        }
        wired
    }

    /// Registry rates for `model` overlaid with any per-model override saved for this provider.
    #[must_use]
    pub(crate) fn resolve_rates(
        &self,
        model: &str,
        base: Option<ModelRates>,
    ) -> Option<ModelRates> {
        match self.model_overrides.get(model) {
            Some(ov) => ov.apply_to_rates(base),
            None => base,
        }
    }

    /// Effective conversation limit for `model`: per-model override wins over the registry.
    #[must_use]
    pub(crate) fn context_tokens(&self, model: &str, base: Option<ModelRates>) -> Option<u32> {
        self.model_overrides
            .get(model)
            .and_then(|ov| ov.context_tokens)
            .or_else(|| base.and_then(|r| r.context_tokens))
    }

    /// Effective reply-token override for `model`, when set in Per-Model Settings.
    #[must_use]
    pub(crate) fn max_output_tokens(&self, model: &str) -> Option<u32> {
        self.model_overrides
            .get(model)
            .and_then(|ov| ov.max_output_tokens)
    }

    /// Effective output modalities for `model`: per-model `outputKind` override wins over the
    /// catalog even when prices are unset (preserving fail-closed text pricing).
    #[must_use]
    pub(crate) fn output_modalities(
        &self,
        model: &str,
        base: Option<ModelRates>,
    ) -> Option<ModalitySet> {
        self.model_overrides
            .get(model)
            .and_then(|ov| ov.output_modalities)
            .or_else(|| base.and_then(|r| r.output_modalities))
    }
}

/// Whether a chat request asks the provider to keep it on its server (`store`, Gemini
/// interactions): the one decision the request, chaining, and the saved reply share.
/// Private requests (Safety & Budget, on by default) never store; otherwise the provider's
/// Allow server-side storage switch (its Advanced settings) decides.
pub(crate) fn stores_on_server(private_requests: bool, server_storage: bool) -> bool {
    !private_requests && server_storage
}

/// Parsed `provider.overrides:<id>` custom headers and body fields.
#[derive(Debug, Default, Clone)]
pub(crate) struct ProviderRequestOverrides {
    pub headers: Vec<crate::custom_headers::CustomHeader>,
    pub body_fields: Option<Map<String, Value>>,
}
