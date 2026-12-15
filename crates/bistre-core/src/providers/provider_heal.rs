//! HTTP 400/422 wire-healing and fallback helpers for `providers::dispatch`.

use std::collections::HashMap;
use std::hash::BuildHasher;

use bistre_protocol::{DiagnosticKey, ProviderDialect};
use reqwest::header::{HeaderMap, HeaderValue};

use crate::error_policy::{
    FailureKind, Http400Heal, apply_next_heal_for_dialect, fallback_input_files_with_extracted,
    says_reasoning_unsupported, should_fallback_gemini_to_generate_content,
};
use crate::providers::WireRequest;

pub(crate) fn strip_anthropic_context_management_beta(headers: &mut HeaderMap) {
    let Some(raw) = headers.get("anthropic-beta").and_then(|v| v.to_str().ok()) else {
        return;
    };
    let kept: Vec<&str> = raw
        .split(',')
        .map(str::trim)
        .filter(|tok| !tok.is_empty() && !tok.starts_with("context-management"))
        .collect();
    if kept.is_empty() {
        headers.remove("anthropic-beta");
    } else if let Ok(val) = HeaderValue::from_str(&kept.join(",")) {
        headers.insert("anthropic-beta", val);
    }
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

fn apply_heal_header_and_body_side_effects<S: BuildHasher>(
    heal: Http400Heal,
    wire: &mut WireRequest,
    extracted_files: &HashMap<String, String, S>,
) {
    if heal == Http400Heal::FallbackInputFileToExtractedText
        && !extracted_files.is_empty()
        && let Some(body) = wire.body.as_mut()
    {
        let replaced = fallback_input_files_with_extracted(body, extracted_files);
        tracing::debug!(replaced, "applied extracted text fallback for input_file");
    }
    if heal == Http400Heal::StripContextManagement {
        strip_anthropic_context_management_beta(&mut wire.headers);
    }
    if heal == Http400Heal::DowngradeAnthropicApiVersion {
        wire.headers.insert(
            "anthropic-version",
            HeaderValue::from_static(bistre_protocol::dialect::ANTHROPIC_API_VERSION_LEGACY),
        );
    }
    if heal == Http400Heal::StripGeminiApiRevision {
        wire.headers.remove("Api-Revision");
    }
}

pub(crate) fn try_apply_wire_heal<S: BuildHasher>(
    wire: &mut WireRequest,
    heal_cursor: &mut usize,
    body_text: &str,
    extracted_files: &HashMap<String, String, S>,
    applied_heals: &mut Vec<String>,
    notices: &mut Vec<(DiagnosticKey, String)>,
) -> bool {
    let Some(body) = wire.body.as_mut() else {
        return false;
    };
    let Some(heal) = apply_next_heal_for_dialect(wire.dialect, body, heal_cursor, body_text) else {
        return false;
    };
    apply_heal_header_and_body_side_effects(heal, wire, extracted_files);
    let code = if heal == Http400Heal::DropReasoning && !says_reasoning_unsupported(body_text) {
        "heal_drop_reasoning_once".to_owned()
    } else {
        heal.code().to_owned()
    };
    applied_heals.push(code.clone());
    if heal.is_user_visible() {
        notices.push((DiagnosticKey::ProviderRequestHealed, code.clone()));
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
    applied_heals: &mut Vec<String>,
) -> bool {
    let lower_err = body_text.to_ascii_lowercase();
    if wire.dialect == ProviderDialect::Anthropic
        && lower_err.contains("anthropic-version")
        && wire
            .headers
            .get("anthropic-version")
            .and_then(|v| v.to_str().ok())
            == Some(bistre_protocol::dialect::ANTHROPIC_API_VERSION)
    {
        wire.headers.insert(
            "anthropic-version",
            HeaderValue::from_static(bistre_protocol::dialect::ANTHROPIC_API_VERSION_LEGACY),
        );
        applied_heals.push(Http400Heal::DowngradeAnthropicApiVersion.code().to_owned());
        return true;
    }
    if wire.dialect == ProviderDialect::GoogleGemini
        && lower_err.contains("api-revision")
        && wire.headers.remove("Api-Revision").is_some()
    {
        applied_heals.push(Http400Heal::StripGeminiApiRevision.code().to_owned());
        return true;
    }
    false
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
