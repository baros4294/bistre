//! Protocol version date validation and dialect-specific streaming HTTP headers.

use bistre_protocol::{BistreResult, ProviderDialect};

use super::has_cap;
use crate::capability_cache::CachedCapability;
use crate::providers::StreamRequestOptions;
use bistre_platform::http_types::{ACCEPT, CONTENT_TYPE, HeaderMap, HeaderValue};

/// Verified Anthropic Messages API production version (`YYYY-MM-DD`).
pub(crate) const VERIFIED_ANTHROPIC_API_VERSION: &str = "2023-06-01";
/// Upper bound for verified provider protocol date headers (`YYYY-MM-DD`).
const MAX_VERIFIED_PROTOCOL_DATE: &str = "2026-03-01";

const fn is_leap_year(year: u16) -> bool {
    (year.is_multiple_of(4) && !year.is_multiple_of(100)) || year.is_multiple_of(400)
}

const fn days_in_month(year: u16, month: u8) -> u8 {
    match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 if is_leap_year(year) => 29,
        2 => 28,
        _ => 0,
    }
}

/// Validates a `YYYY-MM-DD` protocol date header, rejecting malformed, non-existent calendar,
/// or unverified future dates.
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
    let max_day = days_in_month(year, month);
    (2020..=2099).contains(&year)
        && max_day > 0
        && (1..=max_day).contains(&day)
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
pub(crate) fn validate_protocol_version_headers(headers: &HeaderMap) -> BistreResult<()> {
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

/// Builds deterministic streaming request headers for each supported provider dialect.
pub(crate) fn stream_headers(
    dialect: ProviderDialect,
    url: &str,
    options: &StreamRequestOptions<'_>,
) -> HeaderMap {
    let mut headers = HeaderMap::new();
    headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    headers.insert(ACCEPT, HeaderValue::from_static("text/event-stream"));
    match dialect {
        ProviderDialect::Anthropic => {
            headers.insert(
                "anthropic-version",
                HeaderValue::from_static(resolved_anthropic_api_version()),
            );
            if !options.anthropic_beta_headers.is_empty()
                && let Ok(val) = HeaderValue::from_str(&options.anthropic_beta_headers.join(","))
            {
                headers.insert("anthropic-beta", val);
            }
        }
        ProviderDialect::GoogleGemini => {
            if url.contains("/interactions")
                && !has_cap(options, CachedCapability::NoGeminiApiRevision)
                && let Some(rev) = resolved_gemini_api_revision()
            {
                headers.insert("Api-Revision", HeaderValue::from_static(rev));
            }
        }
        ProviderDialect::CustomOpenAi => {
            if !options.private_requests
                && bistre_protocol::dialect::is_openrouter_base(url)
                && let Some(ctx) = options.replay_ctx
                && let Ok(val) = HeaderValue::from_str(&ctx.openai_prompt_cache_key())
            {
                headers.insert("x-session-id", val);
            }
        }
        ProviderDialect::OpenAi | ProviderDialect::Unknown => {}
    }
    // Already validated at the boundary (`custom_headers::parse_custom_headers`): never a
    // reserved, credential, or malformed header.
    for h in &options.extra_headers {
        headers.insert(h.name().clone(), h.value().clone());
    }
    headers
}
