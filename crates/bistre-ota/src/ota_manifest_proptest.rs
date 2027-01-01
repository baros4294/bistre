//! Property tests for OTA v2 manifest parsing, digest validation, and freshness bounds.

use bistre_protocol::DiagnosticKey;
use proptest::prelude::*;
use serde_json::json;

use super::{MANIFEST_FORMAT, OtaManifestV2, OtaTarget, Sha256Hex};

proptest! {
    /// Arbitrary untrusted bytes never panic `OtaManifestV2::parse` and always fail closed with
    /// an OTA diagnostic key.
    #[test]
    fn ota_manifest_parse_never_panics_on_arbitrary_bytes(
        bytes in prop::collection::vec(any::<u8>(), 0..512),
    ) {
        if let Err(err) = OtaManifestV2::parse(&bytes) {
            prop_assert!(matches!(
                err.key,
                DiagnosticKey::OtaCheckFailed | DiagnosticKey::OtaManifestUnsupported
            ));
        }
    }

    /// `Sha256Hex::try_from` accepts iff length is 64 ASCII hex chars and normalizes to lowercase.
    #[test]
    fn sha256_hex_validates_exact_length_and_lowercases(raw in ".{0,80}") {
        let valid = raw.len() == 64 && raw.bytes().all(|b| b.is_ascii_hexdigit());
        match Sha256Hex::try_from(raw.clone()) {
            Ok(hex) => {
                prop_assert!(valid);
                prop_assert_eq!(hex.as_str(), raw.to_ascii_lowercase());
            }
            Err(_) => prop_assert!(!valid),
        }
    }

    /// Valid v2 manifests round-trip through JSON, skip unknown targets, and enforce freshness.
    #[test]
    fn valid_v2_manifest_roundtrips_and_enforces_expiry(
        major in 0_u32..50,
        minor in 0_u32..50,
        patch in 0_u32..50,
        size in 1_u64..1_000_000_000,
        expires_ms in 10_000_i64..2_000_000_000_000,
        now_ms in 1_i64..2_000_000_000_000,
        extra_target in "[a-z]{3,10}-[a-z0-9]{2,6}",
    ) {
        prop_assume!(OtaTarget::from_name(&extra_target).is_none());
        let semver = format!("{major}.{minor}.{patch}");
        let digest = "a".repeat(64);
        let asset = json!({
            "url": "https://example.invalid/bistre.bin",
            "sha256": digest,
            "size_bytes": size,
        });
        let raw = json!({
            "format": MANIFEST_FORMAT,
            "semver": semver,
            "track": "track_b",
            "expires_at_unix_ms": expires_ms,
            "targets": {
                "linux-x64": asset,
                extra_target: asset,
            }
        });
        let bytes = serde_json::to_vec(&raw).map_err(|e| TestCaseError::fail(e.to_string()))?;
        let parsed = OtaManifestV2::parse(&bytes)
            .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
        prop_assert_eq!(parsed.targets.len(), 1);
        prop_assert!(parsed.asset_for(Some(OtaTarget::LinuxX64)).is_ok());

        let freshness = parsed.validate_freshness(now_ms, true);
        prop_assert_eq!(freshness.is_ok(), now_ms < expires_ms);
    }
}
