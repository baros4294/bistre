//! Declarative HTTP failure classification, fallback gates, and error normalization.

use bistre_protocol::{BistreError, DiagnosticKey, ProviderDialect};

/// Bytes of an error body scanned for hints and markers.
pub(crate) const MAX_ERROR_BODY_SCAN_BYTES: usize = 64 * 1024;

/// Typed failure kinds driving retry decisions and jump-to-fix UI.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum FailureKind {
    Auth,
    RateLimited,
    QuotaExhausted,
    ContextOverflow,
    BadRequest,
    NotFound,
    Transient,
}

impl FailureKind {
    pub(crate) const fn diagnostic(self) -> DiagnosticKey {
        match self {
            Self::Auth => DiagnosticKey::ProviderAuthFailed,
            Self::RateLimited => DiagnosticKey::ProviderRateLimited,
            Self::QuotaExhausted => DiagnosticKey::ProviderQuotaExhausted,
            Self::ContextOverflow => DiagnosticKey::ProviderContextOverflow,
            Self::BadRequest | Self::NotFound | Self::Transient => {
                DiagnosticKey::ProviderRequestFailed
            }
        }
    }
}

const QUOTA_MARKERS: &[&str] = &[
    "insufficient_quota",
    "billing_hard_limit_reached",
    "billing_not_active",
    "exceeded your current quota",
    "perday",
    "credit balance is too low",
    "enforced_spend_limit_reached",
];

const OVERFLOW_MARKERS: &[&str] = &[
    "context_length_exceeded",
    "maximum context length",
    "context window",
    "prompt is too long",
    "input is too long",
    "too many tokens",
    "request_too_large",
];

const TRANSIENT_MARKERS: &[&str] = &[
    "overloaded",
    "temporarily",
    "try again later",
    "try again in",
    "please try again later",
    "server is busy",
    "capacity",
];

/// Markers proving an HTTP 400 is a deterministic client/schema rejection even when the provider
/// appends generic advice like "Change the request as described, then try again."
const CLIENT_ERROR_MARKERS: &[&str] = &[
    "unknown parameter",
    "invalid argument",
    "change the request",
    "change the model",
    "choose another model",
    "not available for this model",
    "step_list",
    "turn_list",
];

const EFFORT_VALUE_MARKERS: &[&str] = &[
    "invalid value",
    "invalid_value",
    "must be one of",
    "valid values",
    "allowed values",
    "not a valid",
    "invalid reasoning_effort",
    "invalid effort",
    "invalid thinking_level",
    "budget_tokens",
    "thinking_budget",
];

const UNSUPPORTED_MARKERS: &[&str] = &[
    "not supported",
    "unsupported",
    "unrecognized",
    "unknown parameter",
    "not available",
    "does not support",
];

const REASONING_SUBJECT_MARKERS: &[&str] = &[
    "reasoning",
    "thinking",
    "reasoning_effort",
    "thinking_config",
];

const REASONING_SYNTAX_ONLY_MARKERS: &[&str] = &["signature", "disabled", "display", "adaptive"];

const GEMINI_FALLBACK_BLOCKERS: &[&str] = &[
    "step_list",
    "turn_list",
    "steps-based",
    "api key",
    "api_key",
];

const GEMINI_FALLBACK_MARKERS: &[&str] = &[
    "interactions",
    "not found",
    "unknown name",
    "cannot find",
    "unimplemented",
];

pub(super) fn has_any(haystack: &str, needles: &[&str]) -> bool {
    needles.iter().any(|n| haystack.contains(n))
}

pub(super) fn scan(body: &str) -> String {
    let end = body.floor_char_boundary(MAX_ERROR_BODY_SCAN_BYTES);
    body.get(..end).unwrap_or(body).to_ascii_lowercase()
}

/// Classifies an HTTP failure from status + (bounded) body text.
pub(crate) fn classify_http_failure(status: u16, body: &str) -> FailureKind {
    let lower = scan(body);
    if status == 402 || has_any(&lower, QUOTA_MARKERS) {
        return FailureKind::QuotaExhausted;
    }
    if status == 413 || has_any(&lower, OVERFLOW_MARKERS) {
        return FailureKind::ContextOverflow;
    }
    match status {
        401 | 403 => FailureKind::Auth,
        429 => FailureKind::RateLimited,
        404 => FailureKind::NotFound,
        408 | 409 | 425 => FailureKind::Transient,
        400 if has_any(&lower, TRANSIENT_MARKERS) && !has_any(&lower, CLIENT_ERROR_MARKERS) => {
            FailureKind::Transient
        }
        400 | 405..=412 | 414..=428 => FailureKind::BadRequest,
        _ => FailureKind::Transient,
    }
}

/// Builds the typed error, encoding the status, transient marker, and any retry hint in the detail
/// code (`http_429;retry_after_ms=30000` or `http_400;transient`) so the run loop schedules backoff.
pub(crate) fn failure_error(
    kind: FailureKind,
    status: u16,
    retry_after_ms: Option<u64>,
    reason: Option<&str>,
) -> BistreError {
    let mut detail = format!("http_{status}");
    if kind == FailureKind::Transient && status == 400 {
        detail.push_str(";transient");
    }
    if let Some(ms) = retry_after_ms {
        detail.push_str(";retry_after_ms=");
        detail.push_str(&ms.to_string());
    }
    // The provider's own words (bounded, separators removed, secrets redacted), shown with the error.
    if let Some(reason) = reason.filter(|r| !r.is_empty()) {
        let clean = crate::finish::sanitize_reason(&crate::diag_log::redact_secrets(reason));
        if !clean.is_empty() {
            detail.push_str(";reason=");
            detail.push_str(&clean);
        }
    }
    BistreError::with_detail(kind.diagnostic(), detail)
}

/// Whether a 400 rejects a specific user-chosen effort or budget value (e.g. `"max"` or a
/// custom level) rather than the reasoning feature itself. These errors must surface to the user.
pub(super) fn is_effort_value_rejection(lower: &str) -> bool {
    has_any(lower, EFFORT_VALUE_MARKERS)
        || (lower.contains("thinking_level") && !has_any(lower, &["unknown", "unrecognized"]))
}

/// Whether a 400 says the model does not take reasoning at all (as opposed to a stale
/// signature, `thinking.display`, `adaptive`, `disabled` syntax, or explicit effort rejection).
#[must_use]
pub(crate) fn says_reasoning_unsupported(error_body: &str) -> bool {
    let lower = scan(error_body);
    let syntax_only =
        has_any(&lower, REASONING_SYNTAX_ONLY_MARKERS) || is_effort_value_rejection(&lower);
    has_any(&lower, REASONING_SUBJECT_MARKERS)
        && has_any(&lower, UNSUPPORTED_MARKERS)
        && !syntax_only
}

pub(crate) fn should_fallback_wire(dialect: ProviderDialect, status: u16, body_text: &str) -> bool {
    match dialect {
        ProviderDialect::GoogleGemini => {
            should_fallback_gemini_to_generate_content(status, body_text)
        }
        ProviderDialect::OpenAi => matches!(status, 404 | 405 | 501),
        _ => false,
    }
}

/// Decides whether a failed Google Gemini Interactions request may fall back to
/// `streamGenerateContent` (only on `404`/`405`/`501`, or a `400`/`422` reporting Interactions
/// or the endpoint is unsupported).
#[must_use]
pub(crate) fn should_fallback_gemini_to_generate_content(status: u16, error_body: &str) -> bool {
    if matches!(status, 404 | 405 | 501) {
        return true;
    }
    if !matches!(status, 400 | 422)
        || classify_http_failure(status, error_body) != FailureKind::BadRequest
    {
        return false;
    }
    let lower = scan(error_body);
    if has_any(&lower, GEMINI_FALLBACK_BLOCKERS) || is_effort_value_rejection(&lower) {
        return false;
    }
    has_any(&lower, UNSUPPORTED_MARKERS) || has_any(&lower, GEMINI_FALLBACK_MARKERS)
}
