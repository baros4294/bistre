//! Provider failure classification, retry hints, and the ordered HTTP 400 heal ladder (Spec 02).
//!
//! - Retry hints, in priority order: `retry-after-ms`, `retry-after` (seconds or RFC 7231
//!   IMF-fixdate), then Gemini `google.rpc.RetryInfo.retryDelay` scanned from the first 64 KiB
//!   of the body. Hints are clamped to `1..=300 s`.
//! - Billing stops, per-day quota failures, and spend caps are never retried.
//! - Transient-worded HTTP 400s (overloaded, try again) are retryable.
//! - An unsupported request field is healed by one ordered, data-driven step at a time
//!   (`MAX_HTTP_400_HEALS` resends), each surfaced as `DiagnosticKey::ProviderRequestHealed`.

mod classify;
mod heals;
mod mutate;

use std::collections::HashMap;
use std::hash::BuildHasher;

use bistre_protocol::{DiagnosticKey, ProviderDialect};
use serde_json::Value;

use crate::http_types::{HeaderMap, HeaderValue};

#[cfg(test)]
pub(crate) use crate::provider_backoff::parse_imf_fixdate;
pub(crate) use crate::provider_backoff::parse_retry_hint;
use crate::providers::WireRequest;

#[cfg(test)]
pub(crate) use classify::should_fallback_gemini_to_generate_content;
pub(crate) use classify::{
    FailureKind, MAX_ERROR_BODY_SCAN_BYTES, classify_http_failure, failure_error,
    says_reasoning_unsupported, should_fallback_wire,
};
pub(crate) use heals::SAFE_COMPAT_LADDER;
pub use heals::{HealEvent, Http400Heal};
pub(crate) use mutate::fallback_input_files_with_extracted;

/// Maximum resends after HTTP 400 heals for one request.
pub(crate) const MAX_HTTP_400_HEALS: usize = 6;

pub fn apply_next_heal_with_extracted<S: BuildHasher>(
    dialect: ProviderDialect,
    body: &mut Value,
    cursor: &mut usize,
    error_body: &str,
    extracted_files: &HashMap<String, String, S>,
) -> Option<Http400Heal> {
    apply_next_heal_classified(dialect, body, cursor, error_body, extracted_files).map(|(h, _)| h)
}

fn apply_next_heal_classified<S: BuildHasher>(
    dialect: ProviderDialect,
    body: &mut Value,
    cursor: &mut usize,
    error_body: &str,
    extracted_files: &HashMap<String, String, S>,
) -> Option<(Http400Heal, bool)> {
    let lower = classify::scan(error_body);
    for heal in heals::matching_targeted_heals(dialect, &lower) {
        let applied = if heal == Http400Heal::FallbackInputFileToExtractedText {
            fallback_input_files_with_extracted(body, extracted_files)
        } else {
            heal.apply(body)
        };
        if applied {
            return Some((heal, false));
        }
    }
    while let Some(&heal) = SAFE_COMPAT_LADDER.get(*cursor) {
        *cursor += 1;
        if heal == Http400Heal::ToggleMaxTokensField
            && matches!(
                dialect,
                ProviderDialect::Anthropic | ProviderDialect::GoogleGemini
            )
        {
            continue;
        }
        if heal.apply(body) {
            return Some((heal, true));
        }
    }
    None
}

pub(crate) fn strip_anthropic_beta_prefixes(headers: &mut HeaderMap, prefixes: &[&str]) -> bool {
    let Some(val) = headers.get("anthropic-beta") else {
        return false;
    };
    let Ok(raw) = val.to_str() else {
        return headers.remove("anthropic-beta").is_some();
    };
    let all: Vec<&str> = raw
        .split(',')
        .map(str::trim)
        .filter(|t| !t.is_empty())
        .collect();
    // An empty `prefixes` slice intentionally strips all beta tokens (header-wide fallback).
    let kept: Vec<&str> = all
        .iter()
        .copied()
        .filter(|tok| !prefixes.is_empty() && !prefixes.iter().any(|p| tok.starts_with(p)))
        .collect();
    if kept.len() == all.len() {
        return false;
    }
    if kept.is_empty() {
        headers.remove("anthropic-beta");
    } else if let Ok(val) = HeaderValue::from_str(&kept.join(",")) {
        headers.insert("anthropic-beta", val);
    }
    true
}

pub(crate) fn log_http_status_error(
    wire: &WireRequest,
    status: u16,
    kind: FailureKind,
    body_text: &str,
) {
    let reason_preview: String = body_text.chars().take(280).collect();
    crate::diag_log::record(
        "warn",
        "http",
        &format!(
            "status={status} kind={kind:?} dialect={} url={} body={reason_preview}",
            wire.dialect.as_str(),
            crate::diag_log::sanitize_url(&wire.url)
        ),
    );
}

fn heal_event_for_step(heal: Http400Heal, body: &Value, body_text: &str) -> HealEvent {
    match heal {
        Http400Heal::ConvertGeminiTurnsToSteps => HealEvent::ConvertGeminiTurnsToSteps,
        Http400Heal::ConvertGeminiStepsToTurns => HealEvent::ConvertGeminiStepsToTurns,
        Http400Heal::StripOpaqueThoughtSignatures => HealEvent::StripOpaqueThoughtSignatures,
        Http400Heal::StripContextManagement => HealEvent::StripContextManagement,
        Http400Heal::StripReplyPrefill => HealEvent::StripReplyPrefill,
        Http400Heal::DowngradeAnthropicTopLevelCacheToBlock => {
            HealEvent::DowngradeAnthropicTopLevelCacheToBlock
        }
        Http400Heal::StripPromptCacheControl => HealEvent::StripPromptCacheControl,
        Http400Heal::StripGeminiApiRevision => HealEvent::StripGeminiApiRevision,
        Http400Heal::StripInclude => HealEvent::StripInclude,
        Http400Heal::FallbackInputFileToExtractedText => {
            HealEvent::FallbackInputFileToExtractedText
        }
        Http400Heal::StripAnthropicThinkingDisplay => HealEvent::StripAnthropicThinkingDisplay,
        Http400Heal::StripAnthropicAdaptiveThinking => HealEvent::StripAnthropicAdaptiveThinking,
        Http400Heal::GeminiThinkingLevelToBudget => HealEvent::GeminiThinkingLevelToBudget,
        Http400Heal::StripStreamOptions => HealEvent::StripStreamOptions,
        Http400Heal::ToggleMaxTokensField => {
            if body.get("max_completion_tokens").is_some() {
                HealEvent::UseMaxCompletionTokens
            } else {
                HealEvent::UseMaxTokens
            }
        }
        Http400Heal::StripBuiltinTools => HealEvent::StripBuiltinTools,
        Http400Heal::StripSamplingParams => HealEvent::StripSamplingParams,
        Http400Heal::StripServiceTier => HealEvent::StripServiceTier,
        Http400Heal::DropReasoning => {
            if says_reasoning_unsupported(body_text) {
                HealEvent::DropReasoning
            } else {
                HealEvent::DropReasoningOnce
            }
        }
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit heal state avoids mutating capability cache on failed speculative steps."
)]
pub(crate) fn try_apply_wire_heal_step<S: BuildHasher>(
    wire: &mut WireRequest,
    heal_cursor: &mut usize,
    body_text: &str,
    extracted_files: &HashMap<String, String, S>,
    applied_heals: &mut Vec<HealEvent>,
    pending_speculative: &mut Vec<HealEvent>,
    notices: &mut Vec<(DiagnosticKey, String)>,
) -> bool {
    let Some(body) = wire
        .body
        .as_mut()
        .and_then(crate::privacy_policy::WireBody::as_value_mut)
    else {
        return false;
    };
    let Some((heal, is_speculative)) =
        apply_next_heal_classified(wire.dialect, body, heal_cursor, body_text, extracted_files)
    else {
        return false;
    };
    let spec = heal.spec();
    if !spec.beta_prefixes.is_empty() {
        strip_anthropic_beta_prefixes(&mut wire.headers, spec.beta_prefixes);
    }
    let event = heal_event_for_step(heal, body, body_text);
    let code = event.code();
    if is_speculative {
        pending_speculative.push(event);
    } else {
        applied_heals.push(event);
    }
    if heal.is_user_visible() {
        notices.push((DiagnosticKey::ProviderRequestHealed, code.to_owned()));
    }
    crate::diag_log::record(
        "info",
        "heal",
        &format!("applied={code} dialect={}", wire.dialect.as_str()),
    );
    true
}

pub(crate) fn try_heal_header_error(
    wire: &mut WireRequest,
    body_text: &str,
    applied_heals: &mut Vec<HealEvent>,
) -> bool {
    let lower_err = body_text.to_ascii_lowercase();
    if wire.dialect == ProviderDialect::Anthropic && wire.headers.contains_key("anthropic-beta") {
        let stripped_ctx =
            classify::has_any(&lower_err, &["context_management", "context-management"])
                && strip_anthropic_beta_prefixes(&mut wire.headers, &["context-management"]);
        let stripped_files = classify::has_any(&lower_err, &["files-api", "files_api"])
            && strip_anthropic_beta_prefixes(&mut wire.headers, &["files-api"]);
        if stripped_ctx {
            if let Some(obj) = wire
                .body
                .as_mut()
                .and_then(crate::privacy_policy::WireBody::as_value_mut)
                .and_then(Value::as_object_mut)
            {
                obj.remove("context_management");
            }
            applied_heals.push(HealEvent::StripContextManagement);
        }
        if stripped_files {
            applied_heals.push(HealEvent::StripFilesApiBeta);
        }
        if stripped_ctx || stripped_files {
            return true;
        }
        if lower_err.contains("beta") && strip_anthropic_beta_prefixes(&mut wire.headers, &[]) {
            applied_heals.push(HealEvent::StripAllAnthropicBeta);
            return true;
        }
    }
    if wire.dialect == ProviderDialect::GoogleGemini
        && lower_err.contains("api-revision")
        && wire.headers.remove("Api-Revision").is_some()
    {
        applied_heals.push(HealEvent::StripGeminiApiRevision);
        return true;
    }
    false
}

#[cfg(test)]
#[path = "../error_policy_tests.rs"]
mod tests;
#[cfg(test)]
pub(crate) use tests::{apply_next_heal_for_dialect, try_apply_wire_heal};
