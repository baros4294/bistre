//! Request bodies and headers for each API format, decomposed by dialect.

mod anthropic;
mod gemini;
mod openai;

use std::collections::HashMap;
use std::path::Path;

use bistre_protocol::{GenerationParams, NodeRecord, ProviderDialect};
use http::header::{ACCEPT, CONTENT_TYPE, HeaderMap, HeaderValue};
use serde::Serialize;
use serde_json::Value;

use crate::privacy_policy::WireBody;
use crate::providers::{StreamRequestOptions, WireRequest};

pub(crate) use anthropic::anthropic_messages_body;
pub(crate) use gemini::{gemini_generate_content_body, gemini_interactions_body};
pub(crate) use openai::{openai_compat_chat_body, openai_responses_body};

#[cfg(test)]
use anthropic::MAX_PROVIDER_FETCHES;
#[cfg(test)]
pub(crate) use anthropic::{ANTHROPIC_CODE_EXECUTION, ANTHROPIC_WEB_FETCH};

/// Verified Anthropic Messages API production version (`YYYY-MM-DD`).
pub(crate) const VERIFIED_ANTHROPIC_API_VERSION: &str = "2023-06-01";
/// Upper bound for verified provider protocol date headers (`YYYY-MM-DD`).
const MAX_VERIFIED_PROTOCOL_DATE: &str = "2026-03-01";

/// Fixed-point milli-unit number (`700` -> `0.7`) that serializes directly to a JSON number
/// without intermediate string formatting or `serde_json::Value` parsing.
#[derive(Debug, Clone, Copy)]
pub(super) struct MilliNumber(pub(super) u32);

impl Serialize for MilliNumber {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_f64(f64::from(self.0) / 1000.0)
    }
}

pub(crate) fn milli_to_json_number(milli: u32) -> Value {
    let whole = milli / 1000;
    let frac = milli % 1000;
    let text = format!("{whole}.{frac:03}");
    serde_json::from_str::<Value>(&text).unwrap_or_else(|_| Value::from(whole))
}

pub(super) fn needs_dom_finalization(options: &StreamRequestOptions<'_>) -> bool {
    options.extra_body_fields.is_some() || !options.cached_caps.is_empty()
}

pub(super) fn encode_typed_body<T: Serialize>(body: &T, needs_dom: bool) -> WireBody {
    if needs_dom {
        match serde_json::to_value(body) {
            Ok(val) => WireBody::JsonValue(val),
            Err(_) => WireBody::JsonValue(Value::Null),
        }
    } else {
        match serde_json::to_vec(body) {
            Ok(bytes) => WireBody::JsonBytes(bytes),
            Err(_) => WireBody::JsonValue(Value::Null),
        }
    }
}

/// Validates a `YYYY-MM-DD` protocol date header, rejecting malformed or unverified future dates.
#[must_use]
pub(crate) fn is_verified_protocol_date(raw: &str) -> bool {
    let s = raw.trim();
    let bytes = s.as_bytes();
    if bytes.len() != 10 || bytes.get(4) != Some(&b'-') || bytes.get(7) != Some(&b'-') {
        return false;
    }
    let Some((y_s, rest)) = s.split_once('-') else {
        return false;
    };
    let Some((m_s, d_s)) = rest.split_once('-') else {
        return false;
    };
    let (Ok(year), Ok(month), Ok(day)) = (y_s.parse::<u16>(), m_s.parse::<u8>(), d_s.parse::<u8>())
    else {
        return false;
    };
    (2020..=2099).contains(&year)
        && (1..=12).contains(&month)
        && (1..=31).contains(&day)
        && s <= MAX_VERIFIED_PROTOCOL_DATE
}

/// Resolves the validated Anthropic `anthropic-version` header value.
#[must_use]
pub(crate) fn resolved_anthropic_api_version() -> &'static str {
    let configured = bistre_protocol::dialect::ANTHROPIC_API_VERSION;
    if is_verified_protocol_date(configured) {
        configured
    } else {
        VERIFIED_ANTHROPIC_API_VERSION
    }
}

/// Resolves the validated Gemini Interactions `Api-Revision` header value, or `None` if unverified.
#[must_use]
pub(crate) fn resolved_gemini_api_revision() -> Option<&'static str> {
    let configured = bistre_protocol::dialect::GEMINI_API_REVISION;
    is_verified_protocol_date(configured).then_some(configured)
}

/// Validates any `anthropic-version` or `Api-Revision` headers on an outbound request, rejecting
/// malformed or unverified future dates cleanly.
pub(crate) fn validate_protocol_version_headers(
    headers: &HeaderMap,
) -> bistre_protocol::BistreResult<()> {
    for name in ["anthropic-version", "api-revision"] {
        if let Some(val) = headers.get(name) {
            let text = val
                .to_str()
                .map_err(|_| crate::tool_spill::err_invalid("protocol_version_encoding"))?;
            if !is_verified_protocol_date(text) {
                return Err(crate::tool_spill::err_invalid(
                    "protocol_version_unverified",
                ));
            }
        }
    }
    Ok(())
}

pub(crate) fn stream_headers(
    dialect: ProviderDialect,
    url: &str,
    options: &StreamRequestOptions<'_>,
) -> HeaderMap {
    let mut headers = HeaderMap::new();
    headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    headers.insert(ACCEPT, HeaderValue::from_static("text/event-stream"));
    if dialect == ProviderDialect::Anthropic {
        headers.insert(
            "anthropic-version",
            HeaderValue::from_static(resolved_anthropic_api_version()),
        );
        if !options.anthropic_beta_headers.is_empty()
            && let Ok(val) = HeaderValue::from_str(&options.anthropic_beta_headers.join(","))
        {
            headers.insert("anthropic-beta", val);
        }
    } else if dialect == ProviderDialect::GoogleGemini
        && url.contains("/interactions")
        && !options
            .cached_caps
            .contains(&crate::capability_cache::CachedCapability::NoGeminiApiRevision)
        && let Some(rev) = resolved_gemini_api_revision()
    {
        headers.insert("Api-Revision", HeaderValue::from_static(rev));
    } else if dialect == ProviderDialect::CustomOpenAi
        && !options.private_requests
        && bistre_protocol::dialect::is_openrouter_base(url)
        && let Some(ctx) = options.replay_ctx
        && let Ok(val) = HeaderValue::from_str(&ctx.openai_prompt_cache_key())
    {
        headers.insert("x-session-id", val);
    }
    // Already validated at the boundary (`custom_headers::parse_custom_headers`): never a
    // reserved, credential, or malformed header.
    for h in &options.extra_headers {
        headers.insert(h.name().clone(), h.value().clone());
    }
    headers
}

/// Wraps a serialized body as a credential-free streaming POST. Bodies serialize with `tools`
/// first (when active) for deterministic prompt-cache prefix stability (Spec 02).
pub(crate) fn wire(
    dialect: ProviderDialect,
    url: String,
    mut body: WireBody,
    options: &StreamRequestOptions<'_>,
) -> WireRequest {
    if needs_dom_finalization(options)
        && let Some(val) = body.as_value_mut()
    {
        crate::privacy_policy::finalize_wire_body(val, dialect, &url, options);
    }
    let headers = stream_headers(dialect, &url, options);
    WireRequest {
        dialect,
        method: http::Method::POST,
        url,
        headers,
        body: Some(body),
        auth: options.auth_mode,
        allow_insecure_http: options.allow_insecure_http,
    }
}

/// Returns `true` when the primary streaming request has a legacy downgrade endpoint available.
#[must_use]
pub(crate) fn has_legacy_fallback(
    dialect: ProviderDialect,
    base: &str,
    options: &StreamRequestOptions<'_>,
) -> bool {
    if options.disable_legacy_fallback {
        return false;
    }
    let root = dialect.api_root(base);
    match dialect {
        ProviderDialect::OpenAi => !openai::is_official_openai_base(root),
        ProviderDialect::GoogleGemini => options.gemini_cached_content.is_none(),
        _ => false,
    }
}

/// Borrowed parameters for lazily constructing a dialect downgrade [`WireRequest`].
pub(crate) struct StreamFallbackInput<'a, 'o, S> {
    pub dialect: ProviderDialect,
    pub base: &'a str,
    pub model: &'a str,
    pub system_prompt: &'a str,
    pub history: &'a [NodeRecord],
    pub gen_params: &'a GenerationParams,
    pub data_dir: Option<&'a Path>,
    pub gemini_uris: &'a HashMap<String, String, S>,
    pub options: &'a StreamRequestOptions<'o>,
}

/// Builds the primary dialect-specific streaming request only (never eagerly serializes fallback).
#[expect(
    clippy::too_many_arguments,
    clippy::needless_pass_by_value,
    reason = "Explicit immutable parameters keep wire serialization pure and preserve the public signature."
)]
pub(crate) fn build_stream_request_full<S: std::hash::BuildHasher>(
    dialect: ProviderDialect,
    base: &str,
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: GenerationParams,
    store: bool,
    data_dir: Option<&Path>,
    gemini_uris: &HashMap<String, String, S>,
    options: &StreamRequestOptions<'_>,
) -> WireRequest {
    let base = dialect.api_root(base);
    let path = options
        .endpoint_path
        .unwrap_or_else(|| dialect.default_endpoint_path());
    let endpoint = format!("{base}{path}");
    match dialect {
        ProviderDialect::OpenAi => {
            let body = openai_responses_body(
                model,
                system_prompt,
                history,
                &gen_params,
                store,
                data_dir,
                gemini_uris,
                options,
            );
            wire(dialect, endpoint, body, options)
        }
        ProviderDialect::GoogleGemini => {
            if options.gemini_cached_content.is_some() {
                let body = gemini_generate_content_body(
                    system_prompt,
                    history,
                    &gen_params,
                    data_dir,
                    gemini_uris,
                    options,
                );
                return wire(
                    dialect,
                    gemini::gemini_generate_content_url(base, model),
                    body,
                    options,
                );
            }
            let body = gemini_interactions_body(
                model,
                system_prompt,
                history,
                &gen_params,
                store,
                data_dir,
                gemini_uris,
                options,
            );
            wire(dialect, endpoint, body, options)
        }
        ProviderDialect::Anthropic => {
            let body = anthropic_messages_body(
                model,
                system_prompt,
                history,
                &gen_params,
                data_dir,
                gemini_uris,
                options,
            );
            wire(dialect, endpoint, body, options)
        }
        ProviderDialect::CustomOpenAi => {
            let is_or = bistre_protocol::dialect::is_openrouter_base(base);
            let body = openai_compat_chat_body(
                model,
                system_prompt,
                history,
                &gen_params,
                data_dir,
                options,
                is_or,
            );
            wire(dialect, endpoint, body, options)
        }
        ProviderDialect::Unknown => wire(
            dialect,
            String::new(),
            WireBody::JsonValue(Value::Null),
            options,
        ),
    }
}

/// Lazily constructs the legacy downgrade [`WireRequest`] for a failed primary request, returning
/// `None` when no fallback applies for `(dialect, base, options)`.
pub(crate) fn build_stream_fallback_request_full<S: std::hash::BuildHasher>(
    input: &StreamFallbackInput<'_, '_, S>,
) -> Option<WireRequest> {
    if !has_legacy_fallback(input.dialect, input.base, input.options) {
        return None;
    }
    let base = input.dialect.api_root(input.base);
    match input.dialect {
        ProviderDialect::OpenAi => {
            let is_or = bistre_protocol::dialect::is_openrouter_base(base);
            let body = openai_compat_chat_body(
                input.model,
                input.system_prompt,
                input.history,
                input.gen_params,
                input.data_dir,
                input.options,
                is_or,
            );
            Some(wire(
                ProviderDialect::CustomOpenAi,
                format!("{base}/chat/completions"),
                body,
                input.options,
            ))
        }
        ProviderDialect::GoogleGemini => {
            let body = gemini_generate_content_body(
                input.system_prompt,
                input.history,
                input.gen_params,
                input.data_dir,
                input.gemini_uris,
                input.options,
            );
            Some(wire(
                input.dialect,
                gemini::gemini_generate_content_url(base, input.model),
                body,
                input.options,
            ))
        }
        _ => None,
    }
}

/// Dialect-specific primary streaming request (credential-free, test helper).
#[cfg(test)]
pub(crate) fn build_stream_request(
    dialect: ProviderDialect,
    base: &str,
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: GenerationParams,
    store: bool,
) -> WireRequest {
    let opts = StreamRequestOptions {
        store,
        private_requests: !store,
        ..StreamRequestOptions::default()
    };
    build_stream_request_full(
        dialect,
        base,
        model,
        system_prompt,
        history,
        gen_params,
        store,
        None,
        &HashMap::new(),
        &opts,
    )
}

/// Dialect-specific fallback streaming request (credential-free, test helper).
#[cfg(test)]
pub(crate) fn build_stream_fallback_request(
    dialect: ProviderDialect,
    base: &str,
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: &GenerationParams,
    store: bool,
) -> Option<WireRequest> {
    let opts = StreamRequestOptions {
        store,
        private_requests: !store,
        ..StreamRequestOptions::default()
    };
    let empty = HashMap::new();
    build_stream_fallback_request_full(&StreamFallbackInput {
        dialect,
        base,
        model,
        system_prompt,
        history,
        gen_params,
        data_dir: None,
        gemini_uris: &empty,
        options: &opts,
    })
}

pub(super) fn service_tier_wire(
    tier: bistre_protocol::ServiceTier,
    standard: &'static str,
) -> Option<&'static str> {
    match tier {
        bistre_protocol::ServiceTier::Auto => None,
        bistre_protocol::ServiceTier::Standard => Some(standard),
        bistre_protocol::ServiceTier::Flex => Some("flex"),
        bistre_protocol::ServiceTier::Priority | bistre_protocol::ServiceTier::Fast => {
            Some("priority")
        }
    }
}

pub(super) fn trimmed_reply_prefill(reply_prefill: Option<&str>) -> Option<&str> {
    reply_prefill
        .map(str::trim_end)
        .filter(|p| !p.trim().is_empty())
}

/// How many history nodes a chained request leaves out (the server holds them).
pub(crate) const fn chain_skip(store: bool, options: &StreamRequestOptions<'_>) -> usize {
    if store && options.previous_server_id.is_some() {
        options.chain_first_new_index
    } else {
        0
    }
}

/// Test-only helper exposing provider-owned free tools for dialect parity assertions.
#[cfg(test)]
pub(super) fn provider_tools(dialect: ProviderDialect) -> Vec<Value> {
    match dialect {
        ProviderDialect::GoogleGemini => vec![
            serde_json::json!({ "type": "url_context" }),
            serde_json::json!({ "type": "code_execution" }),
        ],
        ProviderDialect::Anthropic => vec![
            serde_json::json!({
                "type": ANTHROPIC_WEB_FETCH,
                "name": "web_fetch",
                "max_uses": MAX_PROVIDER_FETCHES,
                "max_content_tokens": 20_000_u32,
            }),
            serde_json::json!({ "type": ANTHROPIC_CODE_EXECUTION, "name": "code_execution" }),
        ],
        _ => Vec::new(),
    }
}

#[cfg(test)]
#[path = "../request_body_tests.rs"]
mod tests;
