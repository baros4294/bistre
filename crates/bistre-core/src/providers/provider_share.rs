//! Portable provider configuration `ai-provider:v1:` share-code encoding and decoding
//! with redacted `Debug` and zeroizing credential storage.

use std::fmt;

use bistre_protocol::{BistreResult, ThinDeserialize};
use serde::Serialize;
use zeroize::Zeroizing;

use crate::{
    provider_prefs::{CUSTOM_DIALECTS, ProviderAdvancedPrefs},
    providers::AuthMode,
};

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

/// Portable provider configuration payload for `ai-provider:v1:` import and export.
///
/// When exported with `include_api_key = Some(...)`, the resulting `ai-provider:v1:...` string
/// carries raw provider credentials encoded in base64url (unencrypted). Callers must warn users
/// before copying or sharing credential-bearing codes.
#[derive(Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ProviderSharePayload {
    pub(crate) name: String,
    pub(crate) dialect: String,
    pub(crate) base_url: String,
    #[serde(default)]
    pub(crate) default_model: String,
    #[serde(default)]
    pub(crate) custom_dialect: String,
    #[serde(default)]
    pub(crate) endpoint_path: String,
    #[serde(default)]
    pub(crate) auth_mode: String,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        with = "opt_zeroizing_serde"
    )]
    pub(crate) api_key: Option<Zeroizing<String>>,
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
/// Pass `include_api_key = None` (default) to exclude credentials.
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
    let json_bytes =
        serde_json::to_vec(&payload).map_err(|_| crate::tool_spill::err_invalid("share_encode"))?;
    let b64 = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(json_bytes);
    Ok(format!("{PROVIDER_SHARE_PREFIX}{b64}"))
}

/// Decodes and validates an `ai-provider:v1:` share code (fail closed on bad prefix, oversized
/// payload, non-HTTPS non-loopback base URL, or empty name).
pub(crate) fn import_provider_share_code(raw: &str) -> BistreResult<ProviderSharePayload> {
    use base64::Engine as _;
    let clean = raw.trim();
    if clean.len() > MAX_PROVIDER_SHARE_BYTES {
        return Err(crate::tool_spill::err_invalid("share_code_too_large"));
    }
    let body = clean
        .strip_prefix(PROVIDER_SHARE_PREFIX)
        .ok_or_else(|| crate::tool_spill::err_invalid("invalid_share_prefix"))?;
    let bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(body)
        .map_err(|_| crate::tool_spill::err_invalid("invalid_share_b64"))?;
    let json_text = std::str::from_utf8(&bytes)
        .map_err(|_| crate::tool_spill::err_invalid("invalid_share_json"))?;
    let payload: ProviderSharePayload = serde_json::from_str(json_text)
        .map_err(|_| crate::tool_spill::err_invalid("invalid_share_json"))?;
    crate::privacy_policy::require_secure_provider_url(payload.base_url.trim(), false)?;
    if payload.name.trim().is_empty() {
        return Err(crate::tool_spill::err_invalid("invalid_share_name"));
    }
    Ok(payload)
}

/// Serializes the `provider.adv:<id>` JSON blob for an imported share-code payload.
pub(crate) fn adv_json_for_payload(payload: &ProviderSharePayload) -> String {
    let auth_header_mode = match payload.auth_mode.as_str() {
        "bearer" | "bearer_only" => "bearer_only",
        "query" | "query_param" => "query_param",
        _ => "native",
    };
    let mut map = serde_json::Map::with_capacity(3);
    map.insert(
        "customDialect".to_owned(),
        serde_json::Value::String(payload.custom_dialect.clone()),
    );
    map.insert(
        "endpointPathOverride".to_owned(),
        serde_json::Value::String(payload.endpoint_path.clone()),
    );
    map.insert(
        "authHeaderMode".to_owned(),
        serde_json::Value::String(auth_header_mode.to_owned()),
    );
    serde_json::Value::Object(map).to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use bistre_protocol::{ProviderDialect, ProviderProfile};

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    fn sample_profile() -> ProviderProfile {
        ProviderProfile {
            id: "prov-1".to_owned(),
            name: "Custom Relay".to_owned(),
            dialect: ProviderDialect::CustomOpenAi,
            base_url: "https://api.example.com/v1".to_owned(),
            default_model: "test-chat-model".to_owned(),
            key_hint: String::new(),
            has_api_key: false,
            is_enabled: true,
            use_server_state_cache: false,
            icon_slug: String::new(),
            custom_icon_path: String::new(),
            is_builtin: false,
            created_at_ms: 0,
            updated_at_ms: 0,
        }
    }

    #[test]
    fn share_code_roundtrip_and_redacted_debug() -> TestResult {
        let profile = sample_profile();
        let adv = ProviderAdvancedPrefs {
            custom_dialect: Some(ProviderDialect::OpenAi),
            endpoint_path: Some("/responses".to_owned()),
            auth_mode: AuthMode::Bearer,
            ..ProviderAdvancedPrefs::default()
        };
        let without_key = export_provider_share_code(&profile, &adv, None)?;
        assert!(without_key.starts_with(PROVIDER_SHARE_PREFIX));
        let decoded = import_provider_share_code(&without_key)?;
        assert_eq!(decoded.name, "Custom Relay");
        assert_eq!(decoded.custom_dialect, "openai_responses");
        assert_eq!(decoded.auth_mode, "bearer");
        assert!(decoded.api_key.is_none());

        let with_key = export_provider_share_code(&profile, &adv, Some("sk-secret-123"))?;
        let decoded_key = import_provider_share_code(&with_key)?;
        assert_eq!(
            decoded_key.api_key.as_deref().map(String::as_str),
            Some("sk-secret-123")
        );
        let debug_text = format!("{decoded_key:?}");
        assert!(!debug_text.contains("sk-secret-123"));
        assert!(debug_text.contains("[REDACTED]"));
        Ok(())
    }

    #[test]
    fn share_code_rejects_invalid_inputs() {
        assert!(import_provider_share_code("not-a-code").is_err());
        assert!(import_provider_share_code("ai-provider:v1:!!!").is_err());
        let huge = format!(
            "{PROVIDER_SHARE_PREFIX}{}",
            "a".repeat(MAX_PROVIDER_SHARE_BYTES)
        );
        assert!(import_provider_share_code(&huge).is_err());
    }
}
