//! Strict OTA manifest v2 parsing, URL scheme/host/path hardening, and schema validation.

use bistre_protocol::ThinDeserialize;
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::num::NonZeroU64;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use serde::Deserialize;
use serde_json::value::RawValue;

use super::{MANIFEST_FORMAT, OtaAsset, OtaManifestV2, OtaTarget, Sha256Hex};

fn check_failed(detail: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::OtaCheckFailed, detail)
}

fn deserialize_some_raw<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<&'de RawValue>, D::Error> {
    <&'de RawValue>::deserialize(deserializer).map(Some)
}

#[derive(ThinDeserialize)]
struct FormatProbe<'a> {
    #[thin_serde(default, borrow, deserialize_with = "deserialize_some_raw")]
    format: Option<&'a RawValue>,
}

enum ExpiryValue<'a> {
    Int(i64),
    Str(Cow<'a, str>),
}

impl<'de: 'a, 'a> Deserialize<'de> for ExpiryValue<'a> {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ExpiryValueVisitor;

        impl<'de> serde::de::Visitor<'de> for ExpiryValueVisitor {
            type Value = ExpiryValue<'de>;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a Unix millisecond integer or RFC 3339 timestamp string")
            }

            fn visit_i64<E: serde::de::Error>(self, v: i64) -> Result<Self::Value, E> {
                Ok(ExpiryValue::Int(v))
            }

            fn visit_u64<E: serde::de::Error>(self, v: u64) -> Result<Self::Value, E> {
                i64::try_from(v)
                    .map(ExpiryValue::Int)
                    .map_err(|_| E::invalid_value(serde::de::Unexpected::Unsigned(v), &self))
            }

            fn visit_borrowed_str<E: serde::de::Error>(
                self,
                v: &'de str,
            ) -> Result<Self::Value, E> {
                Ok(ExpiryValue::Str(Cow::Borrowed(v)))
            }

            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(ExpiryValue::Str(Cow::Owned(v.to_owned())))
            }

            fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(ExpiryValue::Str(Cow::Owned(v)))
            }
        }

        deserializer.deserialize_any(ExpiryValueVisitor)
    }
}

#[derive(ThinDeserialize)]
struct RawOtaAsset {
    url: String,
    sha256: String,
    size_bytes: NonZeroU64,
}

#[derive(ThinDeserialize)]
struct RawManifestV2<'a> {
    semver: String,
    track: String,
    #[thin_serde(default)]
    release_notes: String,
    #[thin_serde(default, borrow, deserialize_with = "deserialize_some_raw")]
    expires_at_unix_ms: Option<&'a RawValue>,
    #[thin_serde(default, borrow, deserialize_with = "deserialize_some_raw")]
    expires_at: Option<&'a RawValue>,
    #[thin_serde(default, borrow, deserialize_with = "deserialize_some_raw")]
    signature: Option<&'a RawValue>,
    targets: BTreeMap<String, RawOtaAsset>,
}

fn parse_optional_expiry_ms(
    unix_ms: Option<&RawValue>,
    rfc3339: Option<&RawValue>,
) -> BistreResult<Option<i64>> {
    let raw = match (unix_ms, rfc3339) {
        (Some(_), Some(_)) => return Err(check_failed("manifest_fields")),
        (Some(v), None) | (None, Some(v)) => v,
        (None, None) => return Ok(None),
    };
    let s = raw.get().trim();
    if s == "null" {
        return Ok(None);
    }
    match serde_json::from_str::<ExpiryValue<'_>>(s) {
        Ok(ExpiryValue::Int(n)) => Ok(Some(n)),
        Ok(ExpiryValue::Str(ts)) => crate::semver_util::parse_rfc3339_utc_ms(&ts)
            .map(Some)
            .ok_or_else(|| check_failed("manifest_fields")),
        Err(_) => Err(check_failed("manifest_fields")),
    }
}

fn validate_optional_signature_field(raw: Option<&RawValue>) -> BistreResult<()> {
    let Some(val) = raw else {
        return Ok(());
    };
    let s = val.get().trim();
    if s == "null" {
        return Ok(());
    }
    let sig = serde_json::from_str::<String>(s).map_err(|_| check_failed("manifest_signature"))?;
    if sig.trim().is_empty() || sig.chars().any(char::is_control) {
        return Err(check_failed("manifest_signature"));
    }
    Ok(())
}

fn has_path_traversal(raw_url: &str, parsed_path: &str) -> bool {
    let lower = raw_url.to_ascii_lowercase();
    if raw_url.contains('\\')
        || lower.contains("%2e")
        || lower.contains("%2f")
        || lower.contains("%5c")
        || lower.contains("%00")
    {
        return true;
    }
    let after_scheme = raw_url.split_once("://").map_or("", |(_, rest)| rest);
    let raw_path = after_scheme
        .split_once('/')
        .map_or("", |(_, rest)| rest)
        .split(['?', '#'])
        .next()
        .unwrap_or("");
    for path in [raw_path, parsed_path] {
        if path.split('/').any(|seg| seg == "." || seg == "..") {
            return true;
        }
    }
    false
}

/// Validates an OTA asset download URL: HTTPS only, public host, no credentials,
/// no control characters, and no path traversal segments or encoded slashes.
pub(crate) fn validate_asset_url(raw_url: &str) -> BistreResult<bistre_protocol::url_parse::Url> {
    if raw_url.is_empty() || raw_url.trim() != raw_url || raw_url.chars().any(char::is_control) {
        return Err(check_failed("manifest_asset_url"));
    }
    let parsed = bistre_protocol::url_parse::Url::parse(raw_url)
        .map_err(|_| check_failed("manifest_asset_url"))?;
    if parsed.scheme() != "https" {
        return Err(check_failed("manifest_asset_url"));
    }
    bistre_runtime::net_host::validate_public_url_host(&parsed)
        .map_err(|_| check_failed("manifest_asset_url"))?;
    if has_path_traversal(raw_url, parsed.path()) {
        return Err(check_failed("manifest_asset_url"));
    }
    Ok(parsed)
}

/// Validates an OTA asset download URL and enforces that its host matches one of `allowed_hosts`
/// (exact host or subdomain match). Fails closed if `allowed_hosts` is empty.
#[cfg(test)]
pub(crate) fn validate_asset_url_with_hosts(
    raw_url: &str,
    allowed_hosts: &[&str],
) -> BistreResult<()> {
    let parsed = validate_asset_url(raw_url)?;
    let host = parsed
        .host_str()
        .map(|h| h.trim_end_matches('.').to_ascii_lowercase())
        .filter(|h| !h.is_empty())
        .ok_or_else(|| check_failed("manifest_asset_host"))?;
    let permitted = allowed_hosts.iter().any(|allowed| {
        let norm = allowed.trim().trim_end_matches('.').to_ascii_lowercase();
        !norm.is_empty() && (host == norm || host.ends_with(&format!(".{norm}")))
    });
    if !permitted {
        return Err(check_failed("manifest_asset_host"));
    }
    Ok(())
}

fn validate_track(track: &str) -> BistreResult<()> {
    if track.is_empty()
        || track.trim() != track
        || !track
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.'))
    {
        return Err(check_failed("manifest_track"));
    }
    Ok(())
}

fn probe_format(trimmed: &str) -> Option<u64> {
    if !trimmed.starts_with('{') {
        return None;
    }
    let Ok(probe) = serde_json::from_str::<FormatProbe<'_>>(trimmed) else {
        return None;
    };
    let raw_fmt = probe.format?;
    match serde_json::from_str::<u64>(raw_fmt.get().trim()) {
        Ok(n) => Some(n),
        Err(_) => None,
    }
}

pub(super) fn parse_manifest_bytes(bytes: &[u8]) -> BistreResult<OtaManifestV2> {
    let text = std::str::from_utf8(bytes).map_err(|_| check_failed("manifest_json"))?;
    let root =
        serde_json::from_str::<&RawValue>(text).map_err(|_| check_failed("manifest_json"))?;
    let trimmed = root.get().trim();
    let format = probe_format(trimmed);
    if format != Some(u64::from(MANIFEST_FORMAT)) {
        return Err(BistreError::with_detail(
            DiagnosticKey::OtaManifestUnsupported,
            format.map_or_else(|| "format_missing".to_owned(), |f| format!("format_{f}")),
        ));
    }
    let raw = serde_json::from_str::<RawManifestV2<'_>>(trimmed)
        .map_err(|_| check_failed("manifest_fields"))?;
    let expires_at_unix_ms = parse_optional_expiry_ms(raw.expires_at_unix_ms, raw.expires_at)?;
    validate_optional_signature_field(raw.signature)?;
    validate_track(&raw.track)?;
    if crate::semver_util::parse_semver_strict(&raw.semver).is_none() {
        return Err(check_failed("manifest_semver"));
    }
    let mut targets = BTreeMap::new();
    for (name, asset) in raw.targets {
        let sha256 =
            Sha256Hex::try_from(asset.sha256).map_err(|_| check_failed("manifest_sha256"))?;
        validate_asset_url(&asset.url)?;
        if let Some(target) = OtaTarget::from_name(&name) {
            targets.insert(
                target,
                OtaAsset {
                    url: asset.url,
                    sha256,
                    size_bytes: asset.size_bytes,
                },
            );
        }
    }
    Ok(OtaManifestV2 {
        format: MANIFEST_FORMAT,
        semver: raw.semver,
        track: raw.track,
        release_notes: raw.release_notes,
        expires_at_unix_ms,
        targets,
    })
}
