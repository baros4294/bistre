use super::*;

const Z: &str = "0000000000000000000000000000000000000000000000000000000000000000";

#[test]
fn a_v2_manifest_round_trips_and_picks_each_platform() -> BistreResult<()> {
    let raw = format!(
        r#"{{"format":2,"semver":"0.2.0","track":"track_b","release_notes":"","targets":{{"windows-x64":{{"url":"https://x.invalid/w.exe","sha256":"{Z}","size_bytes":5}}}}}}"#
    );
    let m = OtaManifestV2::parse(raw.as_bytes())?;
    assert_eq!(
        m.asset_for(Some(OtaTarget::WindowsX64))?.url,
        "https://x.invalid/w.exe"
    );
    assert_eq!(
        m.asset_for(Some(OtaTarget::LinuxX64)).err().map(|e| e.key),
        Some(DiagnosticKey::OtaNoAssetForPlatform)
    );
    assert_eq!(
        m.asset_for(None).err().map(|e| e.key),
        Some(DiagnosticKey::OtaNoAssetForPlatform)
    );
    let again =
        serde_json::to_vec(&m).map_err(|_| BistreError::new(DiagnosticKey::InternalError))?;
    assert_eq!(OtaManifestV2::parse(&again)?, m);
    Ok(())
}

#[test]
fn the_v1_shape_and_malformed_fields_are_refused() {
    let v1 = br#"{"semver":"0.2.0","track":"track_b","assets":[]}"#;
    assert_eq!(
        OtaManifestV2::parse(v1)
            .err()
            .map(|e| (e.key, e.detail_code)),
        Some((
            DiagnosticKey::OtaManifestUnsupported,
            Some("format_missing".to_owned())
        ))
    );
    let bad_digest = br#"{"format":2,"semver":"1.0.0","track":"track_b","targets":{"linux-x64":{"url":"https://x/a","sha256":"abc","size_bytes":1}}}"#;
    assert_eq!(
        OtaManifestV2::parse(bad_digest).err().map(|e| e.key),
        Some(DiagnosticKey::OtaCheckFailed)
    );
    let zero_size = format!(
        r#"{{"format":2,"semver":"1.0.0","track":"track_b","targets":{{"linux-x64":{{"url":"https://x/a","sha256":"{Z}","size_bytes":0}}}}}}"#
    );
    assert!(OtaManifestV2::parse(zero_size.as_bytes()).is_err());

    assert_eq!(
        OtaManifestV2::parse(b"{not-json")
            .err()
            .map(|e| (e.key, e.detail_code)),
        Some((
            DiagnosticKey::OtaCheckFailed,
            Some("manifest_json".to_owned())
        ))
    );
    assert_eq!(
        OtaManifestV2::parse(b"[]")
            .err()
            .map(|e| (e.key, e.detail_code)),
        Some((
            DiagnosticKey::OtaManifestUnsupported,
            Some("format_missing".to_owned())
        ))
    );
    let dup_expiry = format!(
        r#"{{"format":2,"semver":"1.0.0","track":"track_b","expires_at":null,"expires_at_unix_ms":1700000000000,"targets":{{"linux-x64":{{"url":"https://x/a","sha256":"{Z}","size_bytes":1}}}}}}"#
    );
    assert_eq!(
        OtaManifestV2::parse(dup_expiry.as_bytes())
            .err()
            .map(|e| (e.key, e.detail_code)),
        Some((
            DiagnosticKey::OtaCheckFailed,
            Some("manifest_fields".to_owned())
        ))
    );
}

#[test]
fn manifest_and_assets_accept_unknown_optional_fields_while_guarding_format_and_expiry()
-> Result<(), Box<dyn std::error::Error>> {
    let raw = format!(
        r#"{{"format":2,"semver":"1.4.0","track":"track_b","expires_at":"2030-06-15T12:00:00Z","future_flag":true,"targets":{{"linux-x64":{{"url":"https://x.invalid/a","sha256":"{Z}","size_bytes":42,"attestation_url":"https://x.invalid/a.sig"}}}}}}"#
    );
    let m = OtaManifestV2::parse(raw.as_bytes())?;
    assert_eq!(m.semver, "1.4.0");
    assert_eq!(m.asset_for(Some(OtaTarget::LinuxX64))?.size_bytes.get(), 42);
    let exp = m.expires_at_unix_ms.ok_or("expected expiry")?;
    assert!(m.validate_freshness(exp - 1_000, true).is_ok());
    assert_eq!(
        m.validate_freshness(exp + 1_000, true)
            .err()
            .map(|e| (e.key, e.detail_code)),
        Some((
            DiagnosticKey::OtaIntegrityFailed,
            Some("ota_manifest_expired".to_owned())
        ))
    );
    let future_format = format!(
        r#"{{"format":3,"semver":"1.4.0","track":"track_b","future_flag":true,"targets":{{"linux-x64":{{"url":"https://x.invalid/a","sha256":"{Z}","size_bytes":42}}}}}}"#
    );
    assert_eq!(
        OtaManifestV2::parse(future_format.as_bytes())
            .err()
            .map(|e| (e.key, e.detail_code)),
        Some((
            DiagnosticKey::OtaManifestUnsupported,
            Some("format_3".to_owned())
        ))
    );
    Ok(())
}

#[test]
fn the_release_builder_lists_every_target_and_the_verifier_checks_each_file()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    for target in OtaTarget::ALL {
        bistre_protocol::atomic_write_bytes(
            &dir.path().join(target.asset_file_name("v0.3.0")),
            b"payload",
        )?;
    }
    bistre_protocol::atomic_write_bytes(&dir.path().join("bistre-v0.3.0-engine.cdx.json"), b"{}")?;
    assert!(
        build_release_manifest(dir.path(), "v0.3.0", "0.2.0", "owner/repo", "").is_err(),
        "a tag other than the built version is refused"
    );
    let m = build_release_manifest(dir.path(), "v0.3.0", "0.3.0", "owner/repo", "notes")?;
    assert_eq!(m.semver, "0.3.0");
    assert_eq!(
        m.targets.len(),
        OtaTarget::ALL.len(),
        "the SBOM is never an asset"
    );
    for target in OtaTarget::ALL {
        assert_eq!(
            serde_json::to_value(target)?,
            target.name(),
            "one name per target"
        );
    }
    assert_eq!(
        m.asset_for(Some(OtaTarget::LinuxX64))?.url,
        "https://github.com/owner/repo/releases/download/v0.3.0/bistre-v0.3.0-linux-x64.AppImage"
    );

    std::fs::remove_file(
        dir.path()
            .join(OtaTarget::AndroidArm64.asset_file_name("v0.3.0")),
    )?;
    assert!(
        build_release_manifest(dir.path(), "v0.3.0", "0.3.0", "owner/repo", "").is_err(),
        "a release missing a platform is refused"
    );
    Ok(())
}

#[test]
fn each_target_names_the_file_it_installs() {
    assert_eq!(
        OtaTarget::WindowsX64.asset_file_name("v1.0.0"),
        "bistre-v1.0.0-windows-x64-setup.exe"
    );
    assert_eq!(
        OtaTarget::LinuxX64.asset_file_name("v1.0.0"),
        "bistre-v1.0.0-linux-x64.AppImage"
    );
    assert_eq!(
        OtaTarget::AndroidArm64.asset_file_name("v1.0.0"),
        "bistre-v1.0.0-android-arm64.apk"
    );
}

#[test]
fn a_target_this_build_does_not_know_is_skipped() -> Result<(), Box<dyn std::error::Error>> {
    let asset = serde_json::json!({"url": "https://example.com/a", "sha256": "a".repeat(64), "size_bytes": 1});
    let raw = serde_json::json!({
        "format": MANIFEST_FORMAT, "semver": "9.0.0", "track": "track_b",
        "targets": {"linux-x64-deb": asset, "plan9-x64": asset}
    });
    let m = OtaManifestV2::parse(&serde_json::to_vec(&raw)?)?;
    assert_eq!(
        m.targets.keys().copied().collect::<Vec<_>>(),
        vec![OtaTarget::LinuxX64Deb]
    );
    Ok(())
}

#[test]
fn manifest_parses_rfc3339_expiry_and_enforces_freshness_and_strict_semver()
-> Result<(), Box<dyn std::error::Error>> {
    let raw = format!(
        r#"{{"format":2,"semver":"1.2.3","track":"track_b","expires_at":"2030-06-15T12:00:00Z","targets":{{"linux-x64":{{"url":"https://x.invalid/a","sha256":"{Z}","size_bytes":1}}}}}}"#
    );
    let m = OtaManifestV2::parse(raw.as_bytes())?;
    let exp = m.expires_at_unix_ms.ok_or("expected parsed expiry")?;
    assert!(m.validate_freshness(exp - 1_000, true).is_ok());
    assert_eq!(
        m.validate_freshness(exp, true)
            .err()
            .and_then(|e| e.detail_code),
        Some("ota_manifest_expired".to_owned())
    );
    let bad_ver = format!(
        r#"{{"format":2,"semver":"1.2.3garbage","track":"track_b","targets":{{"linux-x64":{{"url":"https://x.invalid/a","sha256":"{Z}","size_bytes":1}}}}}}"#
    );
    assert!(OtaManifestV2::parse(bad_ver.as_bytes()).is_err());
    Ok(())
}

#[test]
fn windows_install_in_requires_regular_uninstaller() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    assert_eq!(
        OtaTarget::windows_install_in(dir.path(), "self_managed"),
        None
    );
    assert_eq!(
        OtaTarget::windows_install_in(&dir.path().join("nonexistent"), "self_managed"),
        None
    );

    let uninstaller = dir.path().join("unins000.exe");
    std::fs::create_dir(&uninstaller)?;
    assert_eq!(
        OtaTarget::windows_install_in(dir.path(), "self_managed"),
        None,
        "a directory named unins000.exe must not enable Windows OTA"
    );
    std::fs::remove_dir(&uninstaller)?;

    #[cfg(unix)]
    {
        let decoy = dir.path().join("decoy.exe");
        bistre_protocol::atomic_write_bytes(&decoy, b"decoy")?;
        std::os::unix::fs::symlink(&decoy, &uninstaller)?;
        assert_eq!(
            OtaTarget::windows_install_in(dir.path(), "self_managed"),
            None,
            "a symlink named unins000.exe must not enable Windows OTA"
        );
        std::fs::remove_file(&uninstaller)?;
    }

    bistre_protocol::atomic_write_bytes(&uninstaller, b"MZ")?;
    assert_eq!(
        OtaTarget::windows_install_in(dir.path(), "self_managed"),
        Some(OtaTarget::WindowsX64)
    );
    assert_eq!(
        OtaTarget::windows_install_in(dir.path(), "system_package_manager"),
        None,
        "non-self-managed ownership must not enable Windows OTA"
    );
    Ok(())
}

#[test]
fn expiry_value_visitor_handles_ints_borrowed_and_escaped_strings_and_rejects_invalid_types()
-> Result<(), Box<dyn std::error::Error>> {
    let manifest_with = |expiry_field: &str| {
        format!(
            r#"{{"format":2,"semver":"1.2.3","track":"track_b",{expiry_field},"targets":{{"linux-x64":{{"url":"https://x.invalid/a","sha256":"{Z}","size_bytes":1}}}}}}"#
        )
    };

    let int_m =
        OtaManifestV2::parse(manifest_with(r#""expires_at_unix_ms":1700000000000"#).as_bytes())?;
    assert_eq!(int_m.expires_at_unix_ms, Some(1_700_000_000_000));

    let escaped_m = OtaManifestV2::parse(
        manifest_with(r#""expires_at":"2030-06-15T12:00:00\u005a""#).as_bytes(),
    )?;
    assert_eq!(
        escaped_m.expires_at_unix_ms,
        crate::ota::semver_util::parse_rfc3339_utc_ms("2030-06-15T12:00:00Z")
    );

    let null_m = OtaManifestV2::parse(manifest_with(r#""expires_at":null"#).as_bytes())?;
    assert_eq!(null_m.expires_at_unix_ms, None);

    for bad_field in [
        r#""expires_at_unix_ms":18446744073709551615"#,
        r#""expires_at_unix_ms":1.5"#,
        r#""expires_at":true"#,
        r#""expires_at":[1]"#,
        r#""expires_at":{}"#,
    ] {
        assert_eq!(
            OtaManifestV2::parse(manifest_with(bad_field).as_bytes())
                .err()
                .map(|e| (e.key, e.detail_code)),
            Some((
                DiagnosticKey::OtaCheckFailed,
                Some("manifest_fields".to_owned())
            )),
            "expected {bad_field} to fail manifest_fields"
        );
    }
    Ok(())
}

#[test]
fn truncated_empty_and_bad_schema_fields_report_explicit_errors() {
    for truncated in [
        b"" as &[u8],
        b"{",
        br#"{"format":2,"semver":"1.0.0""#,
        &[0xff, 0xfe],
    ] {
        assert_eq!(
            OtaManifestV2::parse(truncated)
                .err()
                .map(|e| (e.key, e.detail_code)),
            Some((
                DiagnosticKey::OtaCheckFailed,
                Some("manifest_json".to_owned())
            ))
        );
    }
    let bad_track = format!(
        r#"{{"format":2,"semver":"1.0.0","track":" ","targets":{{"linux-x64":{{"url":"https://x.invalid/a","sha256":"{Z}","size_bytes":1}}}}}}"#
    );
    assert_eq!(
        OtaManifestV2::parse(bad_track.as_bytes())
            .err()
            .and_then(|e| e.detail_code),
        Some("manifest_track".to_owned())
    );
    for bad_sig in [r#""""#, "123", r#""bad\nsig""#] {
        let raw = format!(
            r#"{{"format":2,"semver":"1.0.0","track":"track_b","signature":{bad_sig},"targets":{{"linux-x64":{{"url":"https://x.invalid/a","sha256":"{Z}","size_bytes":1}}}}}}"#
        );
        assert_eq!(
            OtaManifestV2::parse(raw.as_bytes())
                .err()
                .and_then(|e| e.detail_code),
            Some("manifest_signature".to_owned())
        );
    }
}

#[test]
fn malformed_sha256_checksums_are_rejected_with_explicit_detail() {
    let long_hex = "a".repeat(65);
    let prefixed = format!("sha256:{Z}");
    let spaced = format!(" {Z}");
    let non_hex = "g".repeat(64);
    for bad_sha in ["", "deadbeef", &long_hex, &prefixed, &spaced, &non_hex] {
        let raw = format!(
            r#"{{"format":2,"semver":"1.0.0","track":"track_b","targets":{{"linux-x64":{{"url":"https://x.invalid/a","sha256":"{bad_sha}","size_bytes":1}}}}}}"#
        );
        assert_eq!(
            OtaManifestV2::parse(raw.as_bytes())
                .err()
                .map(|e| (e.key, e.detail_code)),
            Some((
                DiagnosticKey::OtaCheckFailed,
                Some("manifest_sha256".to_owned())
            ))
        );
    }
}

#[test]
fn untrusted_download_urls_and_path_traversal_are_refused() -> Result<(), Box<dyn std::error::Error>>
{
    let bad_urls = [
        "",
        "http://github.com/baros4294/bistre/releases/download/v1.0.0/a.exe",
        "file:///etc/passwd",
        "ftp://github.com/a.exe",
        "javascript:alert(1)",
        "https://user:pass@github.com/a.exe",
        "https://localhost/a.exe",
        "https://127.0.0.1/a.exe",
        "https://10.0.0.1/a.exe",
        "https://169.254.169.254/latest/meta-data",
        "https://github.com/baros4294/../evil/a.exe",
        "https://github.com/baros4294/%2e%2e/evil/a.exe",
        "https://github.com/baros4294/bistre/./a.exe",
        r"https://github.com/baros4294\evil/a.exe",
    ];
    for url in bad_urls {
        assert!(validate_asset_url(url).is_err(), "expected {url} to fail");
        let raw = serde_json::json!({
            "format": MANIFEST_FORMAT,
            "semver": "1.0.0",
            "track": "track_b",
            "targets": {
                "linux-x64": { "url": url, "sha256": Z, "size_bytes": 1 }
            }
        });
        let bytes = serde_json::to_vec(&raw)?;
        assert_eq!(
            OtaManifestV2::parse(&bytes)
                .err()
                .and_then(|e| e.detail_code),
            Some("manifest_asset_url".to_owned()),
            "expected manifest parse to reject {url}"
        );
    }
    Ok(())
}

#[test]
fn asset_url_host_allowlist_enforces_exact_and_subdomain_matching() {
    let allow = ["github.com", "githubusercontent.com"];
    assert!(
        validate_asset_url_with_hosts(
            "https://github.com/baros4294/bistre/releases/download/v1.0.0/app.AppImage",
            &allow,
        )
        .is_ok()
    );
    assert!(
        validate_asset_url_with_hosts(
            "https://objects.githubusercontent.com/releases/app.AppImage",
            &allow,
        )
        .is_ok()
    );
    assert!(validate_asset_url_with_hosts("https://evilgithub.com/app.AppImage", &allow).is_err());
    assert!(
        validate_asset_url_with_hosts("https://github.com.evil.example/app.AppImage", &allow)
            .is_err()
    );
    assert!(validate_asset_url_with_hosts("https://github.com/app.AppImage", &[]).is_err());
}

#[test]
fn downgrade_version_mismatch_and_signature_verification_fail_closed()
-> Result<(), Box<dyn std::error::Error>> {
    let fixture = OtaManifestV2::parse_verified(
        crate::ota::updater::tests::FIXTURE_MANIFEST.as_bytes(),
        crate::ota::updater::tests::FIXTURE_SIG,
        crate::ota::updater::tests::FIXTURE_PK,
        1_700_000_000_000,
    )?;
    assert_eq!(fixture.semver, "99.0.0");
    assert!(fixture.validate_upgrade_from("98.9.9", false).is_ok());
    assert!(fixture.validate_upgrade_from("99.0.0", true).is_ok());
    assert_eq!(
        fixture
            .validate_upgrade_from("99.0.0", false)
            .err()
            .and_then(|e| e.detail_code),
        Some("ota_version_downgrade".to_owned())
    );
    assert_eq!(
        fixture
            .validate_upgrade_from("100.0.0", true)
            .err()
            .and_then(|e| e.detail_code),
        Some("ota_version_downgrade".to_owned())
    );
    assert_eq!(
        fixture
            .validate_upgrade_from("not-a-semver", false)
            .err()
            .and_then(|e| e.detail_code),
        Some("ota_current_version_invalid".to_owned())
    );
    assert_eq!(
        OtaManifestV2::parse_verified(
            crate::ota::updater::tests::FIXTURE_MANIFEST.as_bytes(),
            "",
            crate::ota::updater::tests::FIXTURE_PK,
            1_700_000_000_000,
        )
        .err()
        .map(|e| e.key),
        Some(DiagnosticKey::CryptoSignatureInvalid)
    );
    assert_eq!(
        OtaManifestV2::parse_verified(
            b"{\"format\":2}",
            crate::ota::updater::tests::FIXTURE_SIG,
            crate::ota::updater::tests::FIXTURE_PK,
            1_700_000_000_000,
        )
        .err()
        .map(|e| e.key),
        Some(DiagnosticKey::CryptoSignatureInvalid)
    );
    Ok(())
}

#[test]
fn release_builder_rejects_malformed_and_traversal_repo_slugs()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    for bad_repo in [
        "",
        "noslash",
        "owner/repo/extra",
        "../evil",
        "owner/..",
        "owner/bad repo",
    ] {
        assert_eq!(
            build_release_manifest(dir.path(), "v0.3.0", "0.3.0", bad_repo, "")
                .err()
                .and_then(|e| e.detail_code),
            Some("invalid_repo_slug".to_owned()),
            "expected repo {bad_repo:?} to be rejected"
        );
    }
    Ok(())
}
