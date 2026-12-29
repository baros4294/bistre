//! Unit tests for `ota/updater.rs`, `ota/semver_util.rs`, and signed manifest expiry (`D5-8`).

use bistre_crypto::Sha256Stream;

use super::*;

pub(crate) type TestResult = Result<(), Box<dyn std::error::Error>>;

// Test-only minisign fixtures: "ED" (prehashed) signatures made with a throwaway key that
// exists only for these tests (never a release key). They offer 99.0.0, newer than any
// release, so a version bump never makes the offered update the installed one.
pub(crate) const FIXTURE_PK: &str = "RWRCGXoOUYgzzWh3DDTJbylIc1cT1uW62bore9haZ2yjNKPtNzmQLMkX";
/// The checks below read the Windows asset, whatever host runs them.
const WINDOWS: Option<crate::ota_manifest::OtaTarget> =
    Some(crate::ota_manifest::OtaTarget::WindowsX64);

pub(crate) const FIXTURE_MANIFEST: &str = r#"{"format":2,"semver":"99.0.0","track":"track_b","release_notes":"Faster startup","expires_at_unix_ms":4102444800000,"targets":{"android-arm64":{"url":"https://example.invalid/bistre-v99.0.0-android-arm64.apk","sha256":"0000000000000000000000000000000000000000000000000000000000000000","size_bytes":1024},"linux-x64":{"url":"https://example.invalid/bistre-v99.0.0-linux-x64.AppImage","sha256":"0000000000000000000000000000000000000000000000000000000000000000","size_bytes":1024},"linux-x64-deb":{"url":"https://example.invalid/bistre-v99.0.0-linux-x64.deb","sha256":"0000000000000000000000000000000000000000000000000000000000000000","size_bytes":1024},"linux-x64-rpm":{"url":"https://example.invalid/bistre-v99.0.0-linux-x64.rpm","sha256":"0000000000000000000000000000000000000000000000000000000000000000","size_bytes":1024},"windows-x64":{"url":"https://example.invalid/bistre-v99.0.0-windows-x64-setup.exe","sha256":"0000000000000000000000000000000000000000000000000000000000000000","size_bytes":1024}}}"#;
pub(crate) const FIXTURE_SIG: &str = "untrusted comment: bistre test fixture\n\
RURCGXoOUYgzzWVaiNSfnQYJ7n9bdO7Qz/r6ZF342RSApfZ1xYxfUX1H3enmv6bW7ww2TNbf+CTmKwo13GA/gxKOw2w/i+9jTg8=\n\
trusted comment: timestamp:0\tfile:manifest.json\tprehashed\n\
niIcQopEhyurblO2pm8nPAFe7uDwJ0HpK+rhehNivZwrSHJAPb84aM2qodCkHfwYaQnpa+6N4SSDWx7xIY7qDg==\n";

/// The old (v1) shape, correctly signed.
pub(crate) const FIXTURE_MANIFEST_V1: &str = r#"{"semver":"99.0.0","track":"track_b","assets":[]}"#;
pub(crate) const FIXTURE_SIG_V1: &str = "untrusted comment: bistre test fixture\n\
RURCGXoOUYgzzZz/RqiOmeOvC4xWq4Ijsl+sSY+u69jXzxR7UcC4ALqffri+QSZXCZG0e2lE8j8GiaEmvtfRI9sFMJVjQcUOhQg=\n\
trusted comment: timestamp:0\tfile:manifest.json\tprehashed\n\
sd6Q1K9vb3UoS1cPAbLR1n3XPHk4wlVvKOVIi7ML7iZWOWoF8RMCWYFKOi1ii09cP5KjjsnmwJ/BIzQm2jqADg==\n";

/// A v2 manifest with valid expiry and no targets.
pub(crate) const FIXTURE_MANIFEST_NO_TARGETS: &str = r#"{"format":2,"semver":"99.0.0","track":"track_b","release_notes":"","expires_at_unix_ms":4102444800000,"targets":{}}"#;
pub(crate) const FIXTURE_SIG_NO_TARGETS: &str = "untrusted comment: bistre test fixture\n\
RURCGXoOUYgzzcMv2mmnGzE0Y+tp123HnE7p+Ec7onNeRFzl5yRPWrI3NBHR6noqDT4icYHwgiohwVlYJdHbTP9DQIk2zdvu2A8=\n\
trusted comment: timestamp:0\tfile:manifest.json\tprehashed\n\
+FD5QJiWuqTqkhjXmcD9rHZyNVUoVbgJCbGYGO4z7PUbP1gt40egSlviGg70MWhjaTPuHLU3LA47WHZn3h7lDA==\n";

/// A validly signed manifest whose `expires_at_unix_ms` is in the past.
const FIXTURE_MANIFEST_EXPIRED: &str = r#"{"format":2,"semver":"99.0.0","track":"track_b","release_notes":"Expired manifest","expires_at_unix_ms":1000000000000,"targets":{"windows-x64":{"url":"https://example.invalid/bistre-v99.0.0-windows-x64-setup.exe","sha256":"0000000000000000000000000000000000000000000000000000000000000000","size_bytes":1024}}}"#;
const FIXTURE_SIG_EXPIRED: &str = "untrusted comment: bistre test fixture\n\
RURCGXoOUYgzzSYLvpw23Lw5W8siZsOggSVz99uYPyNaIO/hrdBop7VnEHbgSTNO87TqeDmh4++pGhm6fV+0aQHKQEAxxvE1tQo=\n\
trusted comment: timestamp:0\tfile:manifest.json\tprehashed\n\
AOTacrYDUUWF57798cnL0o/hCgs7ZnajHvJ9D9BsksTaBCuW7pzsPdKRXtkE7HZFgQRc7K0AwkMZVgMg+Ha4DQ==\n";

/// A validly signed manifest missing `expires_at_unix_ms`.
const FIXTURE_MANIFEST_NO_EXPIRY: &str = r#"{"format":2,"semver":"99.0.0","track":"track_b","release_notes":"No expiry field","targets":{"windows-x64":{"url":"https://example.invalid/bistre-v99.0.0-windows-x64-setup.exe","sha256":"0000000000000000000000000000000000000000000000000000000000000000","size_bytes":1024}}}"#;
const FIXTURE_SIG_NO_EXPIRY: &str = "untrusted comment: bistre test fixture\n\
RURCGXoOUYgzzZVq/+64ApeCGNoRPHhtvPg/cDlbkRnXsMPnTgBTsSSiZB+aG5WL3NcAHogfvumGMgR7txnvcY4cmA3/30TwTQ4=\n\
trusted comment: timestamp:0\tfile:manifest.json\tprehashed\n\
tzama4TpfPnd0/QKL0CaekiY0MsQkneXR8ha40V7WT7qsjBS4PP2Lw1L8fmpOyXMu602DjuVj6K8CMY7qzddDg==\n";

fn sample_verified(
    version: &str,
    track: &str,
    ownership: &str,
    url: String,
    sha: String,
    size: u64,
) -> VerifiedManifest {
    VerifiedManifest {
        latest_version: version.to_owned(),
        track: track.to_owned(),
        ownership_mode: ownership.to_owned(),
        download_url: url,
        sha256_hex: sha,
        download_size_bytes: size,
        manifest_json: FIXTURE_MANIFEST.to_owned(),
        manifest_sig: FIXTURE_SIG.to_owned(),
    }
}

#[test]
fn semver_anti_rollback_and_strict_parser_reject_garbage() {
    assert!(is_semver_newer("0.2.0", "0.1.0"));
    assert!(is_semver_newer("v1.0.1", "1.0.0"));
    assert!(!is_semver_newer("0.1.0", "0.1.0"));
    assert!(!is_semver_newer("0.0.9", "0.1.0"));
    for malformed in [
        "",
        "1.2",
        "1.2.3.4",
        "1.2.3garbage",
        "01.2.3",
        "1.02.3",
        "1.2.3-",
        "1.2.3+",
        "1.2.3-rc..1",
        "1.2.3-01",
        "1.2.3-rc_1",
        "vv1.0.0",
    ] {
        assert!(parse_semver_strict(malformed).is_none(), "{malformed}");
        assert!(!is_semver_newer(malformed, "0.1.0"), "{malformed}");
        assert!(!is_same_semver(malformed, malformed), "{malformed}");
    }
}

#[test]
fn semver_prerelease_precedence_follows_semver_2() {
    assert!(is_semver_newer("1.0.0", "1.0.0-rc.1"));
    assert!(is_semver_newer("1.0.0-rc.10", "1.0.0-rc.2"));
    assert!(is_semver_newer("1.0.0-rc.1", "1.0.0-beta.11"));
    assert!(is_semver_newer("1.0.0-alpha.1", "1.0.0-alpha"));
    assert!(is_semver_newer("1.0.0-alpha.beta", "1.0.0-alpha.1"));
    assert!(!is_semver_newer("1.0.0-rc.1", "1.0.0"));
    assert!(!is_semver_newer("1.0.0+build.9", "1.0.0+build.1"));
}

#[test]
fn digest_url_and_minisig_query_string_policy() -> TestResult {
    let hex = "a".repeat(64);
    assert_eq!(
        normalize_sha256(&format!("sha256:{}", hex.to_uppercase())),
        Some(hex.clone())
    );
    assert_eq!(normalize_sha256(&hex), Some(hex));
    assert_eq!(normalize_sha256(""), None);
    assert_eq!(normalize_sha256("sha256:abc"), None);
    assert!(require_secure_url("https://example.com/m.json", "x").is_ok());
    assert!(require_secure_url("http://127.0.0.1:8080/m.json", "x").is_ok());
    assert!(require_secure_url("http://localhost:8080/m.json", "x").is_ok());
    assert!(require_secure_url("http://[::1]:9/m.json", "x").is_ok());
    for bad in [
        "http://example.com/m.json",
        "file:///m.json",
        "http://localhost.evil.com/m.json",
        "http://127.0.0.1.evil.com/m.json",
        "https://127.0.0.1/m.json",
        "https://10.0.0.1/m.json",
        "https://169.254.169.254/m.json",
    ] {
        assert!(require_secure_url(bad, "x").is_err(), "{bad}");
    }
    assert_eq!(
        minisig_url_for("https://cdn.example/app/manifest.json?token=abc&sig=1")?,
        "https://cdn.example/app/manifest.json.minisig?token=abc&sig=1"
    );
    assert_eq!(
        minisig_url_for("https://example.com/manifest.json")?,
        "https://example.com/manifest.json.minisig"
    );
    Ok(())
}

#[tokio::test]
async fn staging_refuses_not_newer_and_enforces_guards_across_all_tracks() -> TestResult {
    let dir = tempfile::tempdir()?;
    let http = crate::http_clients::ota_client()?;
    for version in ["0.1.2", "0.1.1", "0.1.2-rc.1", "9.9.9garbage"] {
        let check = sample_verified(
            version,
            "track_a",
            "self_managed",
            "https://example.invalid/payload.bin".to_owned(),
            "a".repeat(64),
            1,
        );
        let staged = stage_update_artifact(&http, dir.path(), &check, "0.1.2", 0).await;
        assert_eq!(
            staged.err().and_then(|e| e.detail_code),
            Some("ota_not_newer".to_owned()),
            "{version}"
        );
    }
    // Flatpak and active_runs guards must apply across ALL tracks (including track_a).
    for track in ["track_a", "track_b"] {
        let flatpak = sample_verified(
            "2.0.0",
            track,
            "flatpak",
            "https://example.invalid/payload.bin".to_owned(),
            "a".repeat(64),
            1,
        );
        assert_eq!(
            stage_update_artifact(&http, dir.path(), &flatpak, "1.0.0", 0)
                .await
                .err()
                .map(|e| e.key),
            Some(DiagnosticKey::OtaManagedExternally),
            "{track}"
        );
        let busy = sample_verified(
            "2.0.0",
            track,
            "self_managed",
            "https://example.invalid/payload.bin".to_owned(),
            "a".repeat(64),
            1,
        );
        assert_eq!(
            stage_update_artifact(&http, dir.path(), &busy, "1.0.0", 1)
                .await
                .err()
                .map(|e| e.key),
            Some(DiagnosticKey::OtaActiveRunsDeferred),
            "{track}"
        );
    }
    Ok(())
}

#[tokio::test]
async fn staging_requires_digest_and_rejects_mismatch() -> TestResult {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let dir = tempfile::tempdir()?;
    let http = crate::providers::build_http_client()?;
    let mut check = sample_verified(
        "0.2.0",
        "track_a",
        "self_managed",
        "https://example.invalid/payload.bin".to_owned(),
        String::new(),
        0,
    );
    let missing = stage_update_artifact(&http, dir.path(), &check, "0.1.0", 0).await;
    assert_eq!(
        missing.err().and_then(|e| e.detail_code),
        Some("ota_sha256_missing".to_owned())
    );

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let Ok(addr) = listener.local_addr() else {
        return Ok(());
    };
    let server = crate::task_spawn::spawn_erased(async move {
        if let Ok((mut sock, _)) = listener.accept().await {
            let mut buf = [0_u8; 2048];
            assert!(sock.read(&mut buf).await.is_ok());
            let body = b"tampered payload";
            let head = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            assert!(sock.write_all(head.as_bytes()).await.is_ok());
            assert!(sock.write_all(body).await.is_ok());
        }
    });
    check.download_url = format!("http://{addr}/payload.bin");
    check.sha256_hex = format!("sha256:{}", "0".repeat(64));
    let mismatch = stage_update_artifact(&http, dir.path(), &check, "0.1.0", 0).await;
    assert!(server.await.is_ok());
    assert_eq!(
        mismatch.err().and_then(|e| e.detail_code),
        Some("ota_sha256_mismatch".to_owned())
    );
    let slot = dir.path().join("ota_staging/0.2.0");
    assert!(std::fs::symlink_metadata(slot.join("payload.bin")).is_err());
    assert!(std::fs::symlink_metadata(slot.join("payload.bin.partial")).is_err());
    Ok(())
}

/// Serves `manifest` at any path and `sig` (or 404 when `None`) at `*.minisig`, for up to
/// `max_requests` connections.
pub(crate) async fn serve_feed(
    manifest: &'static str,
    sig: Option<&'static str>,
    max_requests: usize,
) -> Result<(std::net::SocketAddr, tokio::task::JoinHandle<()>), std::io::Error> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let handle = crate::task_spawn::spawn_erased(async move {
        for _ in 0..max_requests {
            let Ok((mut sock, _)) = listener.accept().await else {
                return;
            };
            let mut buf = [0_u8; 2048];
            let Ok(n) = sock.read(&mut buf).await else {
                return;
            };
            let req = String::from_utf8_lossy(buf.get(..n).unwrap_or(&buf));
            let body = if req.contains(".minisig") {
                sig
            } else {
                Some(manifest)
            };
            let resp = match body {
                Some(b) => format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{b}",
                    b.len()
                ),
                None => "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    .to_owned(),
            };
            if sock.write_all(resp.as_bytes()).await.is_err() {
                return;
            }
        }
    });
    Ok((addr, handle))
}

#[tokio::test]
async fn missing_release_key_disables_ota_before_any_request() -> TestResult {
    assert_eq!(
        resolve_release_key_with(None, "").err().map(|e| e.key),
        Some(DiagnosticKey::OtaSigningKeyMissing)
    );
    let http = crate::providers::build_http_client()?;
    let res = check_for_updates(
        &http,
        "http://127.0.0.1:9/manifest.json",
        "0.1.0",
        0,
        Some(""),
        WINDOWS,
    )
    .await;
    assert_eq!(
        res.err().map(|e| e.key),
        Some(DiagnosticKey::OtaSigningKeyMissing)
    );
    Ok(())
}

#[test]
fn official_release_pubkey_verifies_minisign_012_signature_and_rejects_tampering() -> TestResult {
    const SAMPLE_MANIFEST: &[u8] = br#"{"semver":"1.0.0","track":"track_b","assets":[]}"#;
    const SAMPLE_SIG: &str = "untrusted comment: signature from minisign secret key\n\
RUSzNjkoCQGmhLJKWuxwCQ5EJuNVJQndPRi11XbQ61SbTH3mjth6e0ML+bNWiLjjargHeRPWWpsjccwlZgXdIUx7R6vs+3px5Qo=\n\
trusted comment: bistre v1.0.0\n\
fgsYLnenA1gdfE3Qca40F0ZfGmgfjF6sYP6BkmoLf+vN0UwGF+ThF99aEy3Gk5XDViORhA2BwS4QcSXGHsHBBQ==\n";

    let resolved = resolve_release_key(None)?;
    assert_eq!(resolved, OFFICIAL_RELEASE_PUBKEY_B64);
    verify_minisign_bytes(resolved, SAMPLE_MANIFEST, SAMPLE_SIG)?;

    let tampered = br#"{"semver":"1.0.1","track":"track_b","assets":[]}"#;
    assert_eq!(
        verify_minisign_bytes(resolved, tampered, SAMPLE_SIG)
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::CryptoSignatureInvalid)
    );
    Ok(())
}

#[tokio::test]
async fn signed_manifest_yields_verified_manifest_and_query_string_sig_works() -> TestResult {
    let http = crate::providers::build_http_client()?;
    let (addr, server) = serve_feed(FIXTURE_MANIFEST, Some(FIXTURE_SIG), 2).await?;
    let (summary, verified) = check_for_updates(
        &http,
        &format!("http://{addr}/manifest.json?token=xyz"),
        "0.1.0",
        0,
        Some(FIXTURE_PK),
        WINDOWS,
    )
    .await?;
    server.await?;
    assert!(summary.signature_verified);
    assert!(summary.update_available);
    assert_eq!(verified.latest_version(), "99.0.0");
    assert_eq!(
        verified.download_url,
        "https://example.invalid/bistre-v99.0.0-windows-x64-setup.exe"
    );
    assert_eq!(verified.manifest_json, FIXTURE_MANIFEST);

    let (addr, server) = serve_feed(FIXTURE_MANIFEST, Some(FIXTURE_SIG), 2).await?;
    let res = check_for_updates(
        &http,
        &format!("http://{addr}/manifest.json"),
        "0.1.0",
        0,
        Some(FIXTURE_PK),
        None,
    )
    .await;
    server.await?;
    assert_eq!(
        res.err().map(|e| e.key),
        Some(DiagnosticKey::OtaNoAssetForPlatform)
    );
    Ok(())
}

#[tokio::test]
async fn expired_or_missing_expiry_manifests_are_rejected() -> TestResult {
    let http = crate::providers::build_http_client()?;
    for (manifest, sig, expected_detail) in [
        (
            FIXTURE_MANIFEST_EXPIRED,
            FIXTURE_SIG_EXPIRED,
            "ota_manifest_expired",
        ),
        (
            FIXTURE_MANIFEST_NO_EXPIRY,
            FIXTURE_SIG_NO_EXPIRY,
            "ota_manifest_expiry_missing",
        ),
    ] {
        let (addr, server) = serve_feed(manifest, Some(sig), 2).await?;
        let err = check_for_updates(
            &http,
            &format!("http://{addr}/manifest.json"),
            "0.1.0",
            0,
            Some(FIXTURE_PK),
            WINDOWS,
        )
        .await
        .err()
        .ok_or("expired or missing-expiry manifest must fail closed")?;
        server.await?;
        assert_eq!(err.key, DiagnosticKey::OtaIntegrityFailed);
        assert_eq!(err.detail_code.as_deref(), Some(expected_detail));
    }
    Ok(())
}

#[tokio::test]
async fn old_or_incomplete_manifests_fail_with_their_own_reason() -> TestResult {
    let http = crate::providers::build_http_client()?;
    for (manifest, sig, key) in [
        (
            FIXTURE_MANIFEST_V1,
            FIXTURE_SIG_V1,
            DiagnosticKey::OtaManifestUnsupported,
        ),
        (
            FIXTURE_MANIFEST_NO_TARGETS,
            FIXTURE_SIG_NO_TARGETS,
            DiagnosticKey::OtaNoAssetForPlatform,
        ),
    ] {
        let (addr, server) = serve_feed(manifest, Some(sig), 2).await?;
        let res = check_for_updates(
            &http,
            &format!("http://{addr}/manifest.json"),
            "0.1.0",
            0,
            Some(FIXTURE_PK),
            WINDOWS,
        )
        .await;
        server.await?;
        assert_eq!(res.err().map(|e| e.key), Some(key));
    }
    Ok(())
}

#[tokio::test]
async fn tampered_or_unsigned_manifest_is_rejected() -> TestResult {
    let http = crate::providers::build_http_client()?;
    let tampered: &'static str =
        r#"{"format":2,"semver":"9.9.9","track":"track_b","release_notes":"","targets":{}}"#;
    let (addr, server) = serve_feed(tampered, Some(FIXTURE_SIG), 2).await?;
    let res = check_for_updates(
        &http,
        &format!("http://{addr}/m.json"),
        "0.1.0",
        0,
        Some(FIXTURE_PK),
        WINDOWS,
    )
    .await;
    server.await?;
    assert_eq!(
        res.err().map(|e| e.key),
        Some(DiagnosticKey::CryptoSignatureInvalid)
    );

    let (addr, server) = serve_feed(FIXTURE_MANIFEST, None, 2).await?;
    let res = check_for_updates(
        &http,
        &format!("http://{addr}/m.json"),
        "0.1.0",
        0,
        Some(FIXTURE_PK),
        WINDOWS,
    )
    .await;
    server.await?;
    assert_eq!(
        res.err().map(|e| e.key),
        Some(DiagnosticKey::CryptoSignatureInvalid)
    );
    Ok(())
}

#[test]
fn stable_channel_skips_prerelease_updates_while_beta_accepts_them() {
    assert!(!is_update_available_for_channel(
        "0.2.0-beta.1",
        "0.1.2",
        "stable"
    ));
    assert!(is_update_available_for_channel(
        "0.2.0-beta.1",
        "0.1.2",
        "beta"
    ));
    assert!(is_update_available_for_channel("0.2.0", "0.1.2", "stable"));
    assert!(!is_update_available_for_channel("0.1.2", "0.1.2", "beta"));
}

#[tokio::test]
async fn reinstall_allows_same_version_and_writes_signed_receipt() -> TestResult {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let dir = tempfile::tempdir()?;
    let http = crate::providers::build_http_client()?;
    let payload = b"bistre-reinstall-payload";
    let mut h = Sha256Stream::new();
    h.update(payload);
    let digest = h.finalize_hex();

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let server = crate::task_spawn::spawn_erased(async move {
        if let Ok((mut s, _)) = listener.accept().await {
            let mut buf = [0_u8; 512];
            if s.read(&mut buf).await.is_err() {
                return;
            }
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                payload.len()
            );
            if s.write_all(resp.as_bytes()).await.is_ok() {
                assert!(s.write_all(payload).await.is_ok());
            }
        }
    });

    let downgrade = sample_verified(
        "0.1.1",
        "track_b",
        "self_managed",
        format!("http://{addr}/payload.bin"),
        digest.clone(),
        payload.len() as u64,
    );
    let err = stage_update_artifact_with_mode(&http, dir.path(), &downgrade, "0.1.2", 0, true)
        .await
        .err()
        .ok_or("downgrade must fail even when reinstalling")?;
    assert_eq!(err.detail_code.as_deref(), Some("ota_not_newer"));

    let same = VerifiedManifest {
        latest_version: "0.1.2".to_owned(),
        ..downgrade
    };
    let staged =
        stage_update_artifact_with_mode(&http, dir.path(), &same, "0.1.2", 0, true).await?;
    server.await?;
    assert!(std::fs::metadata(&staged).is_ok_and(|m| m.is_file()));
    let receipt_path = dir.path().join("ota_staging").join("staged.json");
    let receipt: StagedUpdateReceipt =
        serde_json::from_str(&std::fs::read_to_string(&receipt_path)?)?;
    assert_eq!(receipt.version, "0.1.2");
    assert_eq!(receipt.sha256, digest);
    assert!(receipt.reinstall);
    assert_eq!(receipt.manifest_json, FIXTURE_MANIFEST);
    assert_eq!(receipt.manifest_sig, FIXTURE_SIG);
    Ok(())
}

#[test]
fn normalizes_owner_repo_and_github_release_urls() {
    assert_eq!(
        normalize_ota_feed_url(""),
        bistre_protocol::DEFAULT_OTA_MANIFEST_URL
    );
    assert_eq!(
        normalize_ota_feed_url("baros4294/bistre"),
        "https://github.com/baros4294/bistre/releases/latest/download/manifest.json"
    );
    assert_eq!(
        normalize_ota_feed_url("https://github.com/baros4294/bistre/releases/latest"),
        "https://github.com/baros4294/bistre/releases/latest/download/manifest.json"
    );
    assert_eq!(
        normalize_ota_feed_url("https://example.com/custom/manifest.json"),
        "https://example.com/custom/manifest.json"
    );
}

#[tokio::test]
async fn staging_emits_monotonic_progress_and_failed_on_mismatch() -> TestResult {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let dir = tempfile::tempdir()?;
    let http = crate::providers::build_http_client()?;
    let payload = vec![0xAB_u8; 4096];
    let mut hasher = Sha256Stream::new();
    hasher.update(&payload);
    let digest = hasher.finalize_hex();

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let payload_for_server = payload.clone();
    let server = crate::task_spawn::spawn_erased(async move {
        for _ in 0..2 {
            if let Ok((mut sock, _)) = listener.accept().await {
                let mut buf = [0_u8; 2048];
                let head = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    payload_for_server.len()
                );
                if sock.read(&mut buf).await.is_ok()
                    && sock.write_all(head.as_bytes()).await.is_ok()
                    && sock.write_all(&payload_for_server).await.is_err()
                {
                    tracing::debug!("mock payload write ended");
                }
            }
        }
    });

    let good = sample_verified(
        "1.3.0",
        "track_b",
        "self_managed",
        format!("http://{addr}/payload.bin"),
        digest,
        payload.len() as u64,
    );
    let mut events = Vec::new();
    let staged =
        stage_update_artifact_with_progress(&http, dir.path(), &good, "1.2.0", 0, false, |p| {
            events.push(p);
        })
        .await?;
    assert!(std::fs::metadata(&staged).is_ok_and(|m| m.is_file()));
    assert_eq!(events.first().map(|e| e.phase), Some("downloading"));
    assert!(events.iter().any(|e| e.phase == "verifying"));
    assert_eq!(events.last().map(|e| e.phase), Some("ready"));
    assert_eq!(
        events.last().map(|e| e.downloaded_bytes),
        Some(payload.len() as u64)
    );
    for w in events.windows(2) {
        if let [prev, next] = w {
            assert!(next.downloaded_bytes >= prev.downloaded_bytes);
        }
    }

    let bad = VerifiedManifest {
        sha256_hex: "0".repeat(64),
        ..good
    };
    let mut bad_events = Vec::new();
    let err =
        stage_update_artifact_with_progress(&http, dir.path(), &bad, "1.2.0", 0, false, |p| {
            bad_events.push(p);
        })
        .await
        .err()
        .ok_or("hash mismatch must fail")?;
    assert_eq!(err.detail_code.as_deref(), Some("ota_sha256_mismatch"));
    assert_eq!(bad_events.last().map(|e| e.phase), Some("failed"));
    server.await?;
    Ok(())
}

#[tokio::test]
async fn staging_aborts_when_stream_exceeds_declared_size_and_cleans_partial() -> TestResult {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let dir = tempfile::tempdir()?;
    let http = crate::providers::build_http_client()?;
    let oversized = vec![0xCD_u8; 8192];
    let declared_size = 2048_u64;

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let server = crate::task_spawn::spawn_erased(async move {
        if let Ok((mut sock, _)) = listener.accept().await {
            let mut buf = [0_u8; 2048];
            let head = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                oversized.len()
            );
            if sock.read(&mut buf).await.is_ok()
                && sock.write_all(head.as_bytes()).await.is_ok()
                && sock.write_all(&oversized).await.is_err()
            {
                tracing::debug!("oversized payload stream aborted early");
            }
        }
    });

    let check = sample_verified(
        "1.4.0",
        "track_b",
        "self_managed",
        format!("http://{addr}/oversized.bin"),
        "a".repeat(64),
        declared_size,
    );
    let mut events = Vec::new();
    let err =
        stage_update_artifact_with_progress(&http, dir.path(), &check, "1.2.0", 0, false, |p| {
            events.push(p);
        })
        .await
        .err()
        .ok_or("oversized stream must fail closed")?;
    assert_eq!(err.key, DiagnosticKey::OtaIntegrityFailed);
    assert_eq!(err.detail_code.as_deref(), Some("ota_size_mismatch"));
    assert_eq!(events.last().map(|e| e.phase), Some("failed"));
    assert!(
        events
            .last()
            .is_some_and(|e| e.downloaded_bytes > declared_size)
    );
    let partial = dir.path().join("ota_staging/1.4.0/payload.bin.partial");
    assert!(std::fs::symlink_metadata(&partial).is_err());
    server.await?;
    Ok(())
}

#[tokio::test]
async fn staging_rejects_empty_payload_and_cleans_partial() -> TestResult {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let dir = tempfile::tempdir()?;
    let http = crate::providers::build_http_client()?;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let server = crate::task_spawn::spawn_erased(async move {
        if let Ok((mut sock, _)) = listener.accept().await {
            let mut buf = [0_u8; 2048];
            let head = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
            if sock.read(&mut buf).await.is_ok() && sock.write_all(head.as_bytes()).await.is_err() {
                tracing::debug!("empty payload response ended");
            }
        }
    });

    let mut empty_hasher = Sha256Stream::new();
    empty_hasher.update(&[]);
    let check = sample_verified(
        "1.5.0",
        "track_b",
        "self_managed",
        format!("http://{addr}/empty.bin"),
        empty_hasher.finalize_hex(),
        0,
    );
    let err = stage_update_artifact(&http, dir.path(), &check, "1.2.0", 0)
        .await
        .err()
        .ok_or("empty payload must fail closed")?;
    assert_eq!(err.key, DiagnosticKey::OtaIntegrityFailed);
    assert_eq!(err.detail_code.as_deref(), Some("ota_size_mismatch"));
    let partial = dir.path().join("ota_staging/1.5.0/payload.bin.partial");
    assert!(std::fs::symlink_metadata(&partial).is_err());
    server.await?;
    Ok(())
}
