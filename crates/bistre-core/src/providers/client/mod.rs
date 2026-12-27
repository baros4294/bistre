//! Pure-Rust HTTP & SSE provider wire adapters for Bistre (Spec 02 & Spec 03).
//!
//! Strictly implements the Big 3 + Custom `OpenAI`-Compatible dialects:
//! - `OpenAI` Responses API (`/v1/responses`, `store: false` stateless default)
//! - Google Gemini Interactions API (`/v1beta/interactions`, transparent `streamGenerateContent` downgrade)
//! - Anthropic Messages API (`/v1/messages`, stateless default)
//! - Custom `OpenAI`-Compatible (`/chat/completions` + `/models`)
//!
//! Every request goes through ONE dispatch path ([`dispatch`]): round-robin key rotation with
//! instant `401`/`403`/`429` failover, the ordered HTTP 400 heal ladder, the Gemini downgrade,
//! and typed failure classification with server retry hints (`error_policy`).

mod dispatch;
mod lifecycle;
mod stream;
mod transport;
mod wire_prep;

#[cfg(test)]
mod guard_tests;

#[cfg(test)]
#[path = "../providers_tests.rs"]
mod tests;

use std::sync::OnceLock;

use bistre_protocol::{BistreResult, MoneyMicros, ProviderProfile, UsageMetrics};

use crate::http_clients::HttpClient;
use crate::registry::ModelRates;

pub(crate) use crate::privacy_policy::{AuthMode, StreamRequestOptions, WireRequest};
pub(crate) use crate::request_body::build_stream_request_full;
#[cfg(test)]
pub(crate) use crate::request_body::{
    StreamFallbackInput, build_stream_fallback_request, build_stream_fallback_request_full,
    build_stream_request,
};
pub(crate) use crate::tps_metrics::insert_stream_usage_meta;
#[cfg(test)]
pub(crate) use crate::wire_parse::parse_models_payload;
#[cfg(test)]
pub(crate) use crate::wire_parse::{
    extract_sse_delta, extract_sse_thinking_delta, is_terminal_event, merge_sse_usage,
};
pub(crate) use crate::wire_stream::StreamOutcome;

#[cfg(test)]
use dispatch::dispatch;
pub(crate) use dispatch::{build_attempt_request, fetch_models_with_auth};
pub use lifecycle::AtomicStopSignal;
pub(crate) use lifecycle::{
    RunStopReason, note_app_resumed, trigger_cancel, trigger_suspend_pause, until_cancelled,
};
pub(crate) use stream::{StreamCompletionRequest, stream_completion};

/// Exact integer micro-USD cost from live registry rates (zero floats, zero hardcoded rates).
/// Loopback inference is free; an unpriced model is `None` (unknown, never guessed).
pub(crate) fn estimate_cost_micros(
    provider: &ProviderProfile,
    rates: Option<ModelRates>,
    usage: &UsageMetrics,
) -> Option<MoneyMicros> {
    if crate::net::is_loopback_url(&provider.base_url) || usage.is_zero() {
        return Some(MoneyMicros::ZERO);
    }
    rates.and_then(|r| r.cost_for_dialect(provider.dialect, usage))
}

static CRYPTO_PROVIDER_INIT: OnceLock<()> = OnceLock::new();

/// Ensures the `rustls` `ring` crypto provider is installed once before constructing [`HttpClient`].
pub(crate) fn ensure_tls_provider() {
    CRYPTO_PROVIDER_INIT.get_or_init(|| {
        // `Err` only means another provider was installed first, which is equally valid.
        if rustls::crypto::ring::default_provider()
            .install_default()
            .is_err()
        {
            tracing::debug!("rustls crypto provider already installed");
        }
    });
}

/// Builds or returns the shared wake-aware provider [`HttpClient`] (`D5-4`).
pub(crate) fn build_http_client() -> BistreResult<HttpClient> {
    crate::http_clients::shared_provider_client()
}

/// Evicts stale pre-sleep TCP/HTTP2 keepalive pools on OS wake or network change (`D5-4`).
pub(crate) fn evict_provider_http_pools() -> u64 {
    crate::http_clients::evict_idle_http_pools()
}
