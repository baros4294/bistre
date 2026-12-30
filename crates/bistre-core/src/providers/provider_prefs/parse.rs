//! Pure boundary parsers for persisted provider advanced flags, request overrides,
//! and per-thread spend caps. Zero storage I/O.

use bistre_protocol::ThinDeserialize;
use std::collections::HashMap;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, MoneyMicros, ProviderDialect, ReasoningEffort,
    ServiceTier,
};
use serde::Serialize;

use super::model_override::{ModelOverride, deserialize_model_overrides};
use super::{CUSTOM_DIALECTS, ProviderAdvancedPrefs, ProviderRequestOverrides};
use crate::{
    context::parsed_history::{lenient_opt, lenient_or_default},
    providers::AuthMode,
};

/// `raw` as a request path, or `None` when empty or not a plain path: it must start with
/// `/` and hold no scheme, host, query, fragment, `..`, control chars, or spaces (at most 256 bytes).
#[must_use]
pub(super) fn parse_endpoint_path(raw: &str) -> Option<String> {
    let plain = raw.starts_with('/')
        && raw.len() <= 256
        && !raw.contains("//")
        && !raw.contains("..")
        && !raw
            .chars()
            .any(|c| c.is_whitespace() || c.is_control() || matches!(c, '?' | '#' | '@' | '\\'));
    plain.then(|| raw.to_owned())
}

/// Resolves a persisted `customDialect` label to its closed [`ProviderDialect`].
#[must_use]
pub(super) fn parse_custom_dialect(raw: &str) -> Option<ProviderDialect> {
    let trimmed = raw.trim();
    CUSTOM_DIALECTS
        .iter()
        .find(|(id, _)| *id == trimmed)
        .map(|(_, d)| *d)
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(rename_all = "camelCase")]
struct WireProviderAdvanced {
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    custom_dialect: Option<String>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    endpoint_path_override: Option<String>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    auth_header_mode: Option<String>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    default_thinking_effort: Option<String>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    use_stateful_chaining: Option<bool>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    use_legacy_fallback: Option<bool>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    anthropic_cache_1h: Option<bool>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    enable_server_compaction: Option<bool>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    provider_tools: Option<bool>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    paid_provider_tools: Option<bool>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    service_tier: Option<String>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    background_long_decode: Option<bool>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    allow_insecure_http: Option<bool>,
    #[thin_serde(
        default,
        rename = "allow_insecure_http",
        deserialize_with = "lenient_opt"
    )]
    allow_insecure_http_snake: Option<bool>,
    #[thin_serde(default, deserialize_with = "deserialize_model_overrides")]
    model_overrides: HashMap<String, ModelOverride>,
}

impl From<WireProviderAdvanced> for ProviderAdvancedPrefs {
    fn from(wire: WireProviderAdvanced) -> Self {
        fn trim(s: Option<&str>) -> &str {
            s.unwrap_or("").trim()
        }
        Self {
            custom_dialect: parse_custom_dialect(trim(wire.custom_dialect.as_deref())),
            endpoint_path: parse_endpoint_path(trim(wire.endpoint_path_override.as_deref())),
            auth_mode: AuthMode::parse(trim(wire.auth_header_mode.as_deref())),
            default_thinking_effort: ReasoningEffort::parse(trim(
                wire.default_thinking_effort.as_deref(),
            )),
            use_stateful_chaining: wire.use_stateful_chaining.unwrap_or(false),
            use_legacy_fallback: wire.use_legacy_fallback.unwrap_or(true),
            anthropic_cache_1h: wire.anthropic_cache_1h.unwrap_or(false),
            enable_server_compaction: wire.enable_server_compaction.unwrap_or(true),
            provider_tools: wire.provider_tools.unwrap_or(false),
            paid_provider_tools: wire.paid_provider_tools.unwrap_or(false),
            service_tier: ServiceTier::parse(trim(wire.service_tier.as_deref())),
            background_long_decode: wire.background_long_decode.unwrap_or(false),
            allow_insecure_http: wire
                .allow_insecure_http
                .or(wire.allow_insecure_http_snake)
                .unwrap_or(false),
            model_overrides: wire.model_overrides,
        }
    }
}

#[derive(Default, ThinDeserialize, Serialize)]
pub(super) struct WireProviderOverrides {
    #[serde(default, deserialize_with = "lenient_or_default")]
    pub(super) headers_json: String,
    #[serde(default, deserialize_with = "lenient_or_default")]
    pub(super) body_json: String,
    #[serde(default, deserialize_with = "lenient_opt")]
    pub(super) origin: Option<String>,
}

#[derive(Serialize)]
pub(super) struct WireProviderOverridesRef<'a> {
    pub(super) headers_json: &'a str,
    pub(super) body_json: &'a str,
    pub(super) origin: Option<String>,
}

pub(super) fn overrides_unreadable() -> BistreError {
    BistreError::with_detail(
        DiagnosticKey::ProviderHeadersInvalid,
        "overrides_unreadable",
    )
}

/// Parses raw `provider.adv:<id>` JSON into [`ProviderAdvancedPrefs`], falling back to safe defaults.
#[must_use]
pub(super) fn parse_provider_advanced_json(raw: &str) -> ProviderAdvancedPrefs {
    let Ok(wire) = serde_json::from_str::<WireProviderAdvanced>(raw) else {
        return ProviderAdvancedPrefs::default();
    };
    wire.into()
}

/// Parses and validates raw `provider.overrides:<id>` JSON fail-closed.
pub(super) fn parse_provider_overrides_json(raw: &str) -> BistreResult<ProviderRequestOverrides> {
    let wire: WireProviderOverrides =
        serde_json::from_str(raw).map_err(|_| overrides_unreadable())?;
    Ok(ProviderRequestOverrides {
        headers: crate::custom_headers::parse_custom_headers(&wire.headers_json)?,
        body_fields: crate::custom_headers::parse_custom_body(&wire.body_json)?,
    })
}

/// Parses a raw per-thread spend cap (`thread_spend_limit:<tid>`) fail-closed.
///
/// Empty or absent means no cap; `0` is a zero cap; any negative or non-integer string errors.
pub(super) fn parse_thread_spend_limit(raw: Option<&str>) -> BistreResult<Option<MoneyMicros>> {
    let Some(raw) = raw else {
        return Ok(None);
    };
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
