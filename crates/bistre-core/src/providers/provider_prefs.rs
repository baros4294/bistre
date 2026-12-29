//! Runtime loaders for persisted provider advanced flags (`provider.adv:<id>`),
//! custom header/body overrides (`provider.overrides:<id>`), default model slots
//! (`settings.default_models`), per-thread spend caps (`thread_spend_limit:<tid>`),
//! and per-thread assistant reply prefill (`thread_reply_prefill:<tid>`).

use std::collections::HashMap;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, MoneyMicros, ReasoningEffort};
use bistre_storage::StorageHandle;
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::value::RawValue;
use serde_json::{Map, Value};

use crate::{
    context::parsed_history::{lenient_opt, lenient_or_default},
    providers::AuthMode,
    registry::{Modality, ModalitySet, ModelRates, parse_decimal_scaled},
};

/// Per-model limits, output modality, and USD/1M price overrides saved under `provider.adv:<id>`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct ModelOverride {
    pub context_tokens: Option<u32>,
    pub max_output_tokens: Option<u32>,
    pub input_per_mtok: Option<i64>,
    pub output_per_mtok: Option<i64>,
    pub cached_input_per_mtok: Option<i64>,
    pub cache_write_per_mtok: Option<i64>,
    pub cache_write_1h_per_mtok: Option<i64>,
    pub reasoning_per_mtok: Option<i64>,
    /// Optional explicit output modality override (`"text"`, `"image"`, `"video"`, `"audio"`,
    /// `"text_image"`, `"text_audio"`, `"text_video"`, `"embeddings"`) for uncataloged or
    /// misclassified custom models.
    pub output_modalities: Option<ModalitySet>,
}

fn parse_output_kind(raw: &str) -> Option<ModalitySet> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "text" => Some(ModalitySet::of(&[Modality::Text])),
        "image" => Some(ModalitySet::of(&[Modality::Image])),
        "video" => Some(ModalitySet::of(&[Modality::Video])),
        "audio" => Some(ModalitySet::of(&[Modality::Audio])),
        "text_image" => Some(ModalitySet::of(&[Modality::Text, Modality::Image])),
        "text_audio" => Some(ModalitySet::of(&[Modality::Text, Modality::Audio])),
        "text_video" => Some(ModalitySet::of(&[Modality::Text, Modality::Video])),
        "embeddings" => Some(ModalitySet::of(&[Modality::Embedding])),
        _ => None,
    }
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct WireModelOverride {
    #[serde(default, deserialize_with = "lenient_opt")]
    context_limit: Option<u32>,
    #[serde(default, deserialize_with = "lenient_opt")]
    max_output_tokens: Option<u32>,
    #[serde(default, deserialize_with = "lenient_opt")]
    input_per_million: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt")]
    output_per_million: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt")]
    cache_read_per_million: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt")]
    cache_write_per_million: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt")]
    cache_write_long_per_million: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt")]
    reasoning_per_million: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt")]
    output_kind: Option<String>,
}

impl From<WireModelOverride> for ModelOverride {
    fn from(wire: WireModelOverride) -> Self {
        let price = |raw: Option<String>| raw.and_then(|s| parse_decimal_scaled(&s, 6));
        Self {
            context_tokens: wire.context_limit.filter(|&n| n > 0),
            max_output_tokens: wire.max_output_tokens.filter(|&n| n > 0),
            input_per_mtok: price(wire.input_per_million),
            output_per_mtok: price(wire.output_per_million),
            cached_input_per_mtok: price(wire.cache_read_per_million),
            cache_write_per_mtok: price(wire.cache_write_per_million),
            cache_write_1h_per_mtok: price(wire.cache_write_long_per_million),
            reasoning_per_mtok: price(wire.reasoning_per_million),
            output_modalities: wire.output_kind.as_deref().and_then(parse_output_kind),
        }
    }
}

impl ModelOverride {
    /// Applies this override over registry `base` rates. When `base` is absent, text rates are
    /// synthesized only if the user gave both input and output prices (fail closed: setting
    /// only context or reply limits never turns an unpriced model into `$0`). Pure-media
    /// overrides (`image`/`video`/`audio`) synthesize modality-only rates whose media price
    /// fields stay `None` so Wallet Shield still fails closed under a cap.
    #[must_use]
    pub(crate) fn apply_to_rates(&self, base: Option<ModelRates>) -> Option<ModelRates> {
        let mut rates = match base {
            Some(r) => r,
            None => {
                if let (Some(i), Some(o)) = (self.input_per_mtok, self.output_per_mtok) {
                    ModelRates {
                        input_per_mtok: i,
                        output_per_mtok: o,
                        ..ModelRates::default()
                    }
                } else {
                    let media_only = self
                        .output_modalities
                        .filter(|m| !m.contains(Modality::Text))?;
                    ModelRates {
                        output_modalities: Some(media_only),
                        ..ModelRates::default()
                    }
                }
            }
        };
        rates.input_per_mtok = self.input_per_mtok.unwrap_or(rates.input_per_mtok);
        rates.output_per_mtok = self.output_per_mtok.unwrap_or(rates.output_per_mtok);
        rates.cached_input_per_mtok = self.cached_input_per_mtok.or(rates.cached_input_per_mtok);
        rates.cache_write_per_mtok = self.cache_write_per_mtok.or(rates.cache_write_per_mtok);
        rates.cache_write_1h_per_mtok = self
            .cache_write_1h_per_mtok
            .or(rates.cache_write_1h_per_mtok);
        rates.reasoning_per_mtok = self.reasoning_per_mtok.or(rates.reasoning_per_mtok);
        rates.context_tokens = self.context_tokens.or(rates.context_tokens);
        rates.max_output_tokens = self.max_output_tokens.or(rates.max_output_tokens);
        rates.output_modalities = self.output_modalities.or(rates.output_modalities);
        Some(rates)
    }
}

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

/// `raw` as a request path, or `None` when empty or not a plain path: it must start with
/// `/` and hold no scheme, host, query, fragment, `..`, or spaces (at most 256 bytes).
fn endpoint_path(raw: &str) -> Option<String> {
    let plain = raw.starts_with('/')
        && raw.len() <= 256
        && !raw.contains("//")
        && !raw.contains("..")
        && !raw
            .chars()
            .any(|c| c.is_whitespace() || matches!(c, '?' | '#' | '@' | '\\'));
    plain.then(|| raw.to_owned())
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

/// Parsed `provider.overrides:<id>` custom headers & body fields.
#[derive(Debug, Default, Clone)]
pub(crate) struct ProviderRequestOverrides {
    pub headers: Vec<crate::custom_headers::CustomHeader>,
    pub body_fields: Option<Map<String, Value>>,
}

/// Parsed `settings.default_models` slot routing configuration.
pub(crate) use bistre_protocol::DefaultModelsPrefs;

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

fn deserialize_model_overrides<'de, D: Deserializer<'de>>(
    deserializer: D,
) -> Result<HashMap<String, ModelOverride>, D::Error> {
    let raw: &'de RawValue = Deserialize::deserialize(deserializer)?;
    let Ok(entries) = serde_json::from_str::<HashMap<String, &RawValue>>(raw.get()) else {
        return Ok(HashMap::new());
    };
    Ok(entries
        .into_iter()
        .filter_map(|(k, v)| {
            let clean = k.trim();
            let raw_entry = v.get().trim_start();
            if clean.is_empty() || !raw_entry.starts_with('{') {
                return None;
            }
            let Ok(wire) = serde_json::from_str::<WireModelOverride>(raw_entry) else {
                return None;
            };
            Some((clean.to_owned(), ModelOverride::from(wire)))
        })
        .collect())
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct WireProviderAdvanced {
    #[serde(default, deserialize_with = "lenient_opt")]
    custom_dialect: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt")]
    endpoint_path_override: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt")]
    auth_header_mode: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt")]
    default_thinking_effort: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt")]
    use_stateful_chaining: Option<bool>,
    #[serde(default, deserialize_with = "lenient_opt")]
    use_legacy_fallback: Option<bool>,
    #[serde(default, deserialize_with = "lenient_opt")]
    anthropic_cache_1h: Option<bool>,
    #[serde(default, deserialize_with = "lenient_opt")]
    enable_server_compaction: Option<bool>,
    #[serde(default, deserialize_with = "lenient_opt")]
    provider_tools: Option<bool>,
    #[serde(default, deserialize_with = "lenient_opt")]
    paid_provider_tools: Option<bool>,
    #[serde(default, deserialize_with = "lenient_opt")]
    service_tier: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt")]
    background_long_decode: Option<bool>,
    #[serde(default, deserialize_with = "lenient_opt")]
    allow_insecure_http: Option<bool>,
    #[serde(
        default,
        rename = "allow_insecure_http",
        deserialize_with = "lenient_opt"
    )]
    allow_insecure_http_snake: Option<bool>,
    #[serde(default, deserialize_with = "deserialize_model_overrides")]
    model_overrides: HashMap<String, ModelOverride>,
}

impl From<WireProviderAdvanced> for ProviderAdvancedPrefs {
    fn from(wire: WireProviderAdvanced) -> Self {
        fn trim(s: Option<&str>) -> &str {
            s.unwrap_or("").trim()
        }
        Self {
            custom_dialect: CUSTOM_DIALECTS
                .iter()
                .find(|(id, _)| *id == trim(wire.custom_dialect.as_deref()))
                .map(|(_, d)| *d),
            endpoint_path: endpoint_path(trim(wire.endpoint_path_override.as_deref())),
            auth_mode: match trim(wire.auth_header_mode.as_deref()) {
                "bearer_only" => AuthMode::Bearer,
                "query_param" => AuthMode::Query,
                _ => AuthMode::Native,
            },
            default_thinking_effort: ReasoningEffort::parse(trim(
                wire.default_thinking_effort.as_deref(),
            )),
            use_stateful_chaining: wire.use_stateful_chaining.unwrap_or(false),
            use_legacy_fallback: wire.use_legacy_fallback.unwrap_or(true),
            anthropic_cache_1h: wire.anthropic_cache_1h.unwrap_or(false),
            enable_server_compaction: wire.enable_server_compaction.unwrap_or(true),
            provider_tools: wire.provider_tools.unwrap_or(false),
            paid_provider_tools: wire.paid_provider_tools.unwrap_or(false),
            service_tier: bistre_protocol::ServiceTier::parse(trim(wire.service_tier.as_deref())),
            background_long_decode: wire.background_long_decode.unwrap_or(false),
            allow_insecure_http: wire
                .allow_insecure_http
                .or(wire.allow_insecure_http_snake)
                .unwrap_or(false),
            model_overrides: wire.model_overrides,
        }
    }
}

#[derive(Default, Deserialize, Serialize)]
struct WireProviderOverrides {
    #[serde(default, deserialize_with = "lenient_or_default")]
    headers_json: String,
    #[serde(default, deserialize_with = "lenient_or_default")]
    body_json: String,
    #[serde(default, deserialize_with = "lenient_opt")]
    origin: Option<String>,
}

#[derive(Serialize)]
struct WireProviderOverridesRef<'a> {
    headers_json: &'a str,
    body_json: &'a str,
    origin: Option<String>,
}

fn overrides_unreadable() -> BistreError {
    BistreError::with_detail(
        DiagnosticKey::ProviderHeadersInvalid,
        "overrides_unreadable",
    )
}

/// Loads `provider.adv:<provider_id>` from SQLite `kv_meta`, falling back to safe defaults.
pub(crate) fn load_provider_advanced(
    storage: &StorageHandle,
    provider_id: &str,
) -> ProviderAdvancedPrefs {
    let key = format!("provider.adv:{provider_id}");
    let Ok(Some(raw)) = storage.get_kv_meta(&key) else {
        return ProviderAdvancedPrefs::default();
    };
    let Ok(wire) = serde_json::from_str::<WireProviderAdvanced>(&raw) else {
        return ProviderAdvancedPrefs::default();
    };
    wire.into()
}

/// Loads the validated custom headers and extra JSON body fields of `provider.overrides:<id>`.
///
/// Fails closed: an unreadable entry or any invalid header or body is an error that
/// stops the request, never a silently dropped header.
pub(crate) fn load_provider_overrides(
    storage: &StorageHandle,
    provider_id: &str,
) -> BistreResult<ProviderRequestOverrides> {
    let key = format!("provider.overrides:{provider_id}");
    let Some(raw) = storage.get_kv_meta(&key)?.filter(|s| !s.trim().is_empty()) else {
        return Ok(ProviderRequestOverrides::default());
    };
    let wire: WireProviderOverrides =
        serde_json::from_str(&raw).map_err(|_| overrides_unreadable())?;
    Ok(ProviderRequestOverrides {
        headers: crate::custom_headers::parse_custom_headers(&wire.headers_json)?,
        body_fields: crate::custom_headers::parse_custom_body(&wire.body_json)?,
    })
}

/// Validates and stores custom headers and body fields for `provider_id`, bound to the
/// provider's current origin. An invalid header or body is refused before anything is saved.
pub(crate) fn save_provider_overrides(
    storage: &StorageHandle,
    provider_id: &str,
    base_url: &str,
    headers_json: &str,
    body_json: &str,
) -> BistreResult<()> {
    crate::custom_headers::parse_custom_headers(headers_json)?;
    crate::custom_headers::parse_custom_body(body_json)?;
    let stored = WireProviderOverridesRef {
        headers_json: headers_json.trim(),
        body_json: body_json.trim(),
        origin: crate::custom_headers::origin_of(base_url),
    };
    let encoded = serde_json::to_string(&stored).map_err(|_| overrides_unreadable())?;
    storage.set_kv_meta(format!("provider.overrides:{provider_id}"), encoded)
}

/// Clears saved custom headers (body fields stay) when a provider's origin changes, so
/// headers meant for one server are never sent to another.
pub(crate) fn drop_headers_if_origin_changed(
    storage: &StorageHandle,
    provider_id: &str,
    new_base_url: &str,
) -> BistreResult<bool> {
    let key = format!("provider.overrides:{provider_id}");
    let Some(raw) = storage.get_kv_meta(&key)? else {
        return Ok(false);
    };
    let Ok(mut stored) = serde_json::from_str::<WireProviderOverrides>(&raw) else {
        return Ok(false);
    };
    let has_headers = !stored.headers_json.trim().is_empty();
    let new_origin = crate::custom_headers::origin_of(new_base_url);
    if !has_headers
        || stored
            .origin
            .as_deref()
            .is_some_and(|o| new_origin.as_deref() == Some(o))
    {
        return Ok(false);
    }
    stored.headers_json.clear();
    stored.origin = new_origin;
    let encoded = serde_json::to_string(&stored).map_err(|_| overrides_unreadable())?;
    storage.set_kv_meta(key, encoded)?;
    Ok(true)
}
/// Loads `settings.default_models` from SQLite `kv_meta`.
pub(crate) fn load_default_models(storage: &StorageHandle) -> DefaultModelsPrefs {
    let Ok(raw) = storage.get_kv_meta("settings.default_models") else {
        return DefaultModelsPrefs::default();
    };
    DefaultModelsPrefs::from_json(raw.as_deref())
}

/// Loads the optional per-chat spend cap (`kv_meta["thread_spend_limit:<thread_id>"]`).
///
/// Fails closed: a storage error or a value that is not a whole, non-negative number of
/// micro-USD is an error that denies the paid request, never "no cap". An empty value means no
/// cap; `0` is a cap of zero.
pub(crate) fn load_thread_spend_limit(
    storage: &StorageHandle,
    thread_id: &str,
) -> BistreResult<Option<MoneyMicros>> {
    let key = format!("thread_spend_limit:{thread_id}");
    let raw = storage
        .get_kv_meta(&key)
        .map_err(|err| crate::tool_spill::err_wallet(err.key.as_key()))?;
    let Some(raw) = raw else { return Ok(None) };
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }
    match trimmed.parse::<i64>() {
        Ok(micros) if micros >= 0 => Ok(Some(MoneyMicros(micros))),
        _ => Err(crate::tool_spill::err_wallet(
            "thread_spend_limit_malformed",
        )),
    }
}
/// Loads optional per-thread assistant reply prefill (`kv_meta["thread_reply_prefill:<thread_id>"]`).
pub(crate) fn load_thread_reply_prefill(
    storage: &StorageHandle,
    thread_id: &str,
) -> Option<String> {
    let key = format!("thread_reply_prefill:{thread_id}");
    match storage.get_kv_meta(&key) {
        Ok(v) => v.filter(|s| !s.trim().is_empty()),
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "thread reply prefill lookup failed");
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    /// A Custom provider speaks the API format chosen in Advanced; a built-in provider keeps
    /// its own. Only a plain path is taken as the endpoint path.
    #[test]
    fn a_custom_provider_speaks_its_chosen_format() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempdir()?;
        let storage = StorageHandle::open(dir.path().join("prefs.sqlite"))?;
        storage.set_kv_meta(
            "provider.adv:custom".to_owned(),
            r#"{"customDialect":"anthropic_messages","endpointPathOverride":"/gw/v1/messages","authHeaderMode":"bearer_only"}"#.to_owned(),
        )?;
        let adv = load_provider_advanced(&storage, "custom");
        let mut custom = crate::test_support::provider(
            bistre_protocol::ProviderDialect::CustomOpenAi,
            "https://gw.example/v1",
        );
        custom.id = "custom".to_owned();
        assert_eq!(
            adv.speaking(&custom).dialect,
            bistre_protocol::ProviderDialect::Anthropic
        );
        let builtin = crate::test_support::provider(
            bistre_protocol::ProviderDialect::OpenAi,
            "https://api.example/v1",
        );
        assert_eq!(adv.speaking(&builtin).dialect, builtin.dialect);
        assert_eq!(adv.endpoint_path.as_deref(), Some("/gw/v1/messages"));
        assert_eq!(adv.auth_mode, AuthMode::Bearer);
        for bad in [
            "https://evil.example/x",
            "/a?b=1",
            "/../x",
            "x/y",
            "/a b",
            "//host/x",
        ] {
            assert_eq!(endpoint_path(bad), None, "{bad}");
        }
        Ok(())
    }

    /// One decision: Private requests never store, whatever the provider allows.
    #[test]
    fn private_requests_never_store_and_the_provider_switch_does() {
        assert!(!stores_on_server(true, true));
        assert!(!stores_on_server(false, false));
        assert!(stores_on_server(false, true));
    }

    #[test]
    fn loads_provider_advanced_overrides_and_thread_spend_limit()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempdir()?;
        let storage = StorageHandle::open(dir.path().join("prefs.sqlite"))?;

        storage.set_kv_meta(
            "provider.adv:openai".to_owned(),
            r#"{"useStatefulChaining":true,"anthropicCache1h":true}"#.to_owned(),
        )?;
        let adv = load_provider_advanced(&storage, "openai");
        assert!(adv.use_stateful_chaining);
        assert!(adv.anthropic_cache_1h);

        storage.set_kv_meta(
            "provider.overrides:openai".to_owned(),
            r#"{"headers_json":"{\"X-Custom\":\"yes\"}","body_json":"{\"seed\":42}"}"#.to_owned(),
        )?;
        let ov = load_provider_overrides(&storage, "openai")?;
        assert_eq!(
            ov.headers
                .iter()
                .map(|h| h.name().as_str())
                .collect::<Vec<_>>(),
            ["x-custom"]
        );
        assert_eq!(
            ov.body_fields
                .as_ref()
                .and_then(|m| m.get("seed"))
                .and_then(Value::as_i64),
            Some(42)
        );

        storage.set_kv_meta("thread_spend_limit:t1".to_owned(), "500000".to_owned())?;
        assert_eq!(
            load_thread_spend_limit(&storage, "t1")?,
            Some(MoneyMicros(500_000))
        );
        // A malformed or negative cap denies instead of silently meaning "no cap".
        for bad in ["5 dollars", "-1", "1.5"] {
            storage.set_kv_meta("thread_spend_limit:t1".to_owned(), bad.to_owned())?;
            assert_eq!(
                load_thread_spend_limit(&storage, "t1")
                    .err()
                    .and_then(|e| e.detail_code),
                Some("thread_spend_limit_malformed".to_owned()),
                "{bad}"
            );
        }
        storage.set_kv_meta("thread_spend_limit:t1".to_owned(), String::new())?;
        assert_eq!(load_thread_spend_limit(&storage, "t1")?, None);

        storage.set_kv_meta(
            "settings.default_models".to_owned(),
            r#"{"sttProviderId":"openai","sttModelId":"test-stt-model"}"#.to_owned(),
        )?;
        let dm = load_default_models(&storage);
        assert_eq!(dm.stt_provider_id, "openai");
        assert_eq!(dm.stt_model_id, "test-stt-model");
        Ok(())
    }

    /// Per-model overrides replace registry limits and prices (including reasoning and cache
    /// tiers) using exact integer micro-USD math, and keep an unpriced model fail-closed when
    /// only limits were overridden.
    #[test]
    fn model_overrides_feed_limits_and_wallet_rates_fail_closed()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempdir()?;
        let storage = StorageHandle::open(dir.path().join("prefs.sqlite"))?;
        storage.set_kv_meta(
            "provider.adv:p1".to_owned(),
            serde_json::json!({
                "defaultThinkingEffort": "xhigh",
                "modelOverrides": {
                    "limits-only": {
                        "contextLimit": 32_000,
                        "maxOutputTokens": 2048
                    },
                    "custom-priced": {
                        "contextLimit": 64_000,
                        "maxOutputTokens": 4096,
                        "inputPerMillion": "2.50",
                        "outputPerMillion": "10.00",
                        "cacheReadPerMillion": "0.50",
                        "cacheWritePerMillion": "3.00",
                        "cacheWriteLongPerMillion": "5.00",
                        "reasoningPerMillion": "20.00"
                    }
                }
            })
            .to_string(),
        )?;
        let adv = load_provider_advanced(&storage, "p1");
        assert_eq!(adv.default_thinking_effort, ReasoningEffort::ExtraHigh);
        assert_eq!(adv.context_tokens("limits-only", None), Some(32_000));
        assert_eq!(adv.max_output_tokens("limits-only"), Some(2048));
        // Fail closed: limits-only override on an unknown model never turns it into $0.
        assert_eq!(adv.resolve_rates("limits-only", None), None);

        let rates = adv
            .resolve_rates("custom-priced", None)
            .ok_or("missing rates")?;
        assert_eq!(rates.input_per_mtok, 2_500_000);
        assert_eq!(rates.output_per_mtok, 10_000_000);
        assert_eq!(rates.cached_input_per_mtok, Some(500_000));
        assert_eq!(rates.cache_write_per_mtok, Some(3_000_000));
        assert_eq!(rates.cache_write_1h_per_mtok, Some(5_000_000));
        assert_eq!(rates.reasoning_per_mtok, Some(20_000_000));
        // Gemini: 1M input ($2.50) + 1M output ($10) + 500k reasoning ($10) = $22.50.
        let usage = bistre_protocol::UsageMetrics {
            input_tokens: 1_000_000,
            output_tokens: 1_000_000,
            reasoning_tokens: 500_000,
            ..bistre_protocol::UsageMetrics::default()
        };
        let cost = rates
            .cost_for_dialect(bistre_protocol::ProviderDialect::GoogleGemini, &usage)
            .map(MoneyMicros::as_micros);
        assert_eq!(cost, Some(22_500_000));
        Ok(())
    }

    #[test]
    fn provider_advanced_handles_aliases_and_malformed_fields()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempdir()?;
        let storage = StorageHandle::open(dir.path().join("prefs.sqlite"))?;

        storage.set_kv_meta(
            "provider.adv:snake".to_owned(),
            r#"{"allow_insecure_http":true}"#.to_owned(),
        )?;
        assert!(load_provider_advanced(&storage, "snake").allow_insecure_http);

        storage.set_kv_meta(
            "provider.adv:both".to_owned(),
            r#"{"allowInsecureHttp":false,"allow_insecure_http":true}"#.to_owned(),
        )?;
        assert!(!load_provider_advanced(&storage, "both").allow_insecure_http);

        storage.set_kv_meta(
            "provider.adv:malformed".to_owned(),
            r#"{
                "useStatefulChaining": "yes",
                "useLegacyFallback": 123,
                "enableServerCompaction": null,
                "customDialect": 42,
                "modelOverrides": {
                    "   ": {"contextLimit": 1000},
                    "not-object": "bad",
                    "null-entry": null,
                    "arr-entry": [1, 2],
                    " good-model ": {
                        "contextLimit": 0,
                        "maxOutputTokens": 4096,
                        "inputPerMillion": 123,
                        "outputKind": "image"
                    }
                }
            }"#
            .to_owned(),
        )?;
        let adv = load_provider_advanced(&storage, "malformed");
        assert!(!adv.use_stateful_chaining);
        assert!(adv.use_legacy_fallback);
        assert!(adv.enable_server_compaction);
        assert_eq!(adv.custom_dialect, None);
        assert_eq!(adv.model_overrides.len(), 1);
        let good = adv
            .model_overrides
            .get("good-model")
            .ok_or("missing good-model")?;
        assert_eq!(good.context_tokens, None);
        assert_eq!(good.max_output_tokens, Some(4096));
        assert_eq!(good.input_per_mtok, None);
        assert_eq!(
            good.output_modalities,
            Some(ModalitySet::of(&[Modality::Image]))
        );

        storage.set_kv_meta("provider.adv:nonobj".to_owned(), "[1, 2, 3]".to_owned())?;
        assert!(load_provider_advanced(&storage, "nonobj").use_legacy_fallback);
        Ok(())
    }

    #[test]
    fn provider_overrides_round_trip_origin_drop_and_fail_closed()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempdir()?;
        let storage = StorageHandle::open(dir.path().join("prefs.sqlite"))?;

        save_provider_overrides(
            &storage,
            "p1",
            "https://api.one.example/v1",
            r#" {"X-Tenant":"alpha"} "#,
            r#" {"seed":7} "#,
        )?;
        let loaded = load_provider_overrides(&storage, "p1")?;
        assert_eq!(loaded.headers.len(), 1);
        assert_eq!(
            loaded
                .body_fields
                .as_ref()
                .and_then(|m| m.get("seed"))
                .and_then(Value::as_i64),
            Some(7)
        );

        assert!(!drop_headers_if_origin_changed(
            &storage,
            "p1",
            "https://api.one.example/v2"
        )?);
        assert!(drop_headers_if_origin_changed(
            &storage,
            "p1",
            "https://api.two.example/v1"
        )?);
        let after_drop = load_provider_overrides(&storage, "p1")?;
        assert_eq!(after_drop.headers.len(), 0);
        assert_eq!(
            after_drop
                .body_fields
                .as_ref()
                .and_then(|m| m.get("seed"))
                .and_then(Value::as_i64),
            Some(7)
        );
        assert!(!drop_headers_if_origin_changed(
            &storage,
            "p1",
            "https://api.three.example/v1"
        )?);

        storage.set_kv_meta("provider.overrides:bad".to_owned(), "{not json".to_owned())?;
        assert_eq!(
            load_provider_overrides(&storage, "bad")
                .err()
                .and_then(|e| e.detail_code),
            Some("overrides_unreadable".to_owned())
        );
        assert!(!drop_headers_if_origin_changed(
            &storage,
            "bad",
            "https://api.two.example/v1"
        )?);
        Ok(())
    }
}
