//! Portable provider configuration `ai-provider:v1:` share-code encoding/decoding with redacted
//! `Debug` and zeroizing credential storage (`A-029`, `A-144`, `A-146`).

use std::fmt;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use serde::{Deserialize, Serialize};
use zeroize::Zeroizing;

use crate::provider_prefs::{CUSTOM_DIALECTS, ProviderAdvancedPrefs};
use crate::providers::AuthMode;

/// Prefix for portable provider share codes (`ai-provider:v1:<base64url JSON>`).
pub(crate) const PROVIDER_SHARE_PREFIX: &str = "ai-provider:v1:";
const MAX_PROVIDER_SHARE_BYTES: usize = 16 * 1024;

mod opt_zeroizing_serde {
    use serde::{Deserialize as _, Deserializer, Serializer};
    use zeroize::Zeroizing;

    #[expect(
        clippy::ref_option,
        reason = "Serde `with` serializer hook requires `&Option<T>` signature."
    )]
    pub(super) fn serialize<S: Serializer>(
        val: &Option<Zeroizing<String>>,
        serializer: S,
    ) -> Result<S::Ok, S::Error> {
        match val {
            Some(s) => serializer.serialize_some(s.as_str()),
            None => serializer.serialize_none(),
        }
    }

    pub(super) fn deserialize<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Option<Zeroizing<String>>, D::Error> {
        Option::<String>::deserialize(deserializer).map(|opt| opt.map(Zeroizing::new))
    }
}

/// Portable provider configuration payload for `ai-provider:v1:` import/export (`A-144`, `A-146`).
///
/// SECURITY NOTE (`A-146`): When exported with `include_api_key = Some(...)`, the resulting
/// `ai-provider:v1:...` string carries raw provider credentials encoded in base64url (NOT
/// encrypted). Callers and UI flows MUST warn users before copying or sharing credential-bearing
/// share codes, and diagnostic/exchange logs automatically scrub `ai-provider:v1:...` tokens.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProviderSharePayload {
    pub name: String,
    pub dialect: String,
    pub base_url: String,
    #[serde(default)]
    pub default_model: String,
    #[serde(default)]
    pub custom_dialect: String,
    #[serde(default)]
    pub endpoint_path: String,
    #[serde(default)]
    pub auth_mode: String,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        with = "opt_zeroizing_serde"
    )]
    pub api_key: Option<Zeroizing<String>>,
}

impl fmt::Debug for ProviderSharePayload {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ProviderSharePayload")
            .field("name", &self.name)
            .field("dialect", &self.dialect)
            .field("base_url", &self.base_url)
            .field("default_model", &self.default_model)
            .field("custom_dialect", &self.custom_dialect)
            .field("endpoint_path", &self.endpoint_path)
            .field("auth_mode", &self.auth_mode)
            .field("api_key", &self.api_key.as_ref().map(|_| "[REDACTED]"))
            .finish()
    }
}

/// Encodes a provider profile and its advanced settings as an `ai-provider:v1:` share code.
/// Pass `include_api_key = None` (default) to exclude credentials. When `Some`, the share code
/// contains raw API credentials and must be treated as a secret (`A-146`).
pub(crate) fn export_provider_share_code(
    profile: &bistre_protocol::ProviderProfile,
    adv: &ProviderAdvancedPrefs,
    include_api_key: Option<&str>,
) -> BistreResult<String> {
    use base64::Engine as _;
    let payload = ProviderSharePayload {
        name: profile.name.clone(),
        dialect: profile.dialect.as_str().to_owned(),
        base_url: profile.base_url.clone(),
        default_model: profile.default_model.clone(),
        custom_dialect: CUSTOM_DIALECTS
            .iter()
            .find(|(_, d)| Some(*d) == adv.custom_dialect)
            .map_or_else(String::new, |(id, _)| (*id).to_owned()),
        endpoint_path: adv.endpoint_path.clone().unwrap_or_default(),
        auth_mode: match adv.auth_mode {
            AuthMode::Native => "native",
            AuthMode::Bearer => "bearer",
            AuthMode::Query => "query",
        }
        .to_owned(),
        api_key: include_api_key
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| Zeroizing::new(s.to_owned())),
    };
    let json_bytes = serde_json::to_vec(&payload)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "share_encode"))?;
    let b64 = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(json_bytes);
    Ok(format!("{PROVIDER_SHARE_PREFIX}{b64}"))
}

/// Decodes and validates an `ai-provider:v1:` share code (fail closed on bad prefix, oversized
/// payload, non-HTTPS non-loopback base URL [`A-029`], or empty name).
pub(crate) fn import_provider_share_code(raw: &str) -> BistreResult<ProviderSharePayload> {
    use base64::Engine as _;
    let clean = raw.trim();
    if clean.len() > MAX_PROVIDER_SHARE_BYTES {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "share_code_too_large",
        ));
    }
    let body = clean.strip_prefix(PROVIDER_SHARE_PREFIX).ok_or_else(|| {
        BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_share_prefix")
    })?;
    let bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(body)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_share_b64"))?;
    let payload: ProviderSharePayload = serde_json::from_slice(&bytes)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_share_json"))?;
    crate::privacy_policy::require_secure_provider_url(payload.base_url.trim(), false)?;
    if payload.name.trim().is_empty() {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "invalid_share_name",
        ));
    }
    Ok(payload)
}

/// Serializes the `provider.adv:<id>` JSON blob for an imported share-code payload.
pub(crate) fn adv_json_for_payload(payload: &ProviderSharePayload) -> String {
    serde_json::json!({
        "customDialect": payload.custom_dialect,
        "endpointPathOverride": payload.endpoint_path,
        "authHeaderMode": match payload.auth_mode.as_str() {
            "bearer" | "bearer_only" => "bearer_only",
            "query" | "query_param" => "query_param",
            _ => "native",
        },
    })
    .to_string()
}
