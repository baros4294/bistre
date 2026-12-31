//! Unit tests for `ota_manifest` CLI (`build`, `render-notes`, `verify-pre-sign`, `verify-post-sign`).

use std::path::Path;
use std::process::ExitCode;

use super::*;
use crate::ota::ota_manifest::{OtaManifestV2, OtaTarget};
use crate::ota::release_notes::{
    ArtifactCategory, RenderNotesInput, classify_artifact, extract_changelog_section, fmt_size,
    parse_checksum_files, render_release_notes,
};
use crate::ota::release_verify::{
    SBOM_CHECKSUMS_FILENAME, expected_asset_url, expected_sbom_filenames, verify_post_sign,
    verify_pre_sign,
};

type TestResult = Result<(), Box<dyn std::error::Error>>;

const NOW_MS: i64 = 1_700_000_000_000;
const FUTURE_MS: i64 = 1_800_000_000_000;

fn stage_dist(dir: &Path, tag: &str) -> TestResult {
    for target in OtaTarget::ALL {
        bistre_protocol::atomic_write_bytes(
            &dir.join(target.asset_file_name(tag)),
            format!("payload-{}", target.name()).as_bytes(),
        )?;
    }
    Ok(())
}

fn stage_valid_release(
    dist_dir: &Path,
    tag: &str,
    repo: &str,
    expires_at_unix_ms: i64,
) -> Result<serde_json::Value, Box<dyn std::error::Error>> {
    let mut targets = serde_json::Map::new();
    for target in OtaTarget::ALL {
        let fname = target.asset_file_name(tag);
        let payload = format!("fixture-binary-{}-{tag}", target.name());
        bistre_protocol::atomic_write_bytes(&dist_dir.join(&fname), payload.as_bytes())?;
        let digest = bistre_crypto::sha256_hex(payload.as_bytes());
        targets.insert(
            target.name().to_owned(),
            serde_json::json!({
                "url": expected_asset_url(repo, tag, target),
                "sha256": digest,
                "size_bytes": payload.len(),
            }),
        );
    }
    let mut sbom_lines = Vec::new();
    for sbom_name in expected_sbom_filenames(tag) {
        let sbom_payload = r#"{"bomFormat":"CycloneDX","specVersion":"1.5","components":[]}"#;
        bistre_protocol::atomic_write_bytes(&dist_dir.join(&sbom_name), sbom_payload.as_bytes())?;
        let digest = bistre_crypto::sha256_hex(sbom_payload.as_bytes());
        sbom_lines.push(format!("{digest}  {sbom_name}"));
    }
    let sums = format!("{}\n", sbom_lines.join("\n"));
    bistre_protocol::atomic_write_bytes(&dist_dir.join(SBOM_CHECKSUMS_FILENAME), sums.as_bytes())?;
    Ok(serde_json::json!({
        "format": 2,
        "semver": tag.strip_prefix('v').unwrap_or(tag),
        "track": "track_b",
        "release_notes": format!("Bistre {tag} release notes."),
        "expires_at_unix_ms": expires_at_unix_ms,
        "targets": targets,
    }))
}

fn argv(items: &[&str]) -> Vec<String> {
    items.iter().map(|s| (*s).to_owned()).collect()
}

#[test]
fn cli_build_writes_valid_manifest_with_notes() -> TestResult {
    let dir = tempfile::tempdir()?;
    let tag = format!("v{}", crate::CORE_VERSION);
    stage_dist(dir.path(), &tag)?;
    let notes_path = dir.path().join("notes.md");
    bistre_protocol::atomic_write_bytes(&notes_path, b"Release notes body.\n")?;

    let dist_str = dir.path().to_str().ok_or("utf-8 dist path")?;
    let notes_str = notes_path.to_str().ok_or("utf-8 notes path")?;
    let rc = run_ota_manifest_cli(&argv(&[
        "build",
        dist_str,
        &tag,
        "baros4294/bistre",
        notes_str,
    ]));
    assert_eq!(rc, ExitCode::SUCCESS);

    let bytes =
        bistre_protocol::read_bounded_bytes(&dir.path().join("manifest.json"), 16 * 1024 * 1024)?;
    let parsed = OtaManifestV2::parse(&bytes)?;
    assert_eq!(parsed.semver, crate::CORE_VERSION);
    assert_eq!(parsed.release_notes, "Release notes body.\n");
    assert_eq!(parsed.targets.len(), OtaTarget::ALL.len());
    Ok(())
}

#[test]
fn cli_build_fails_on_missing_notes_or_tag_mismatch() -> TestResult {
    let dir = tempfile::tempdir()?;
    let tag = format!("v{}", crate::CORE_VERSION);
    stage_dist(dir.path(), &tag)?;
    let dist_str = dir.path().to_str().ok_or("utf-8 dist path")?;
    let missing_notes = dir.path().join("does-not-exist.md");
    let missing_str = missing_notes.to_str().ok_or("utf-8 missing path")?;

    assert_eq!(
        run_ota_manifest_cli(&argv(&[
            "build",
            dist_str,
            &tag,
            "baros4294/bistre",
            missing_str,
        ])),
        ExitCode::FAILURE
    );
    assert_eq!(
        run_ota_manifest_cli(&argv(&["build", dist_str, "v0.0.1", "baros4294/bistre"])),
        ExitCode::FAILURE
    );
    Ok(())
}

#[test]
fn cli_rejects_invalid_or_removed_arguments() {
    assert_eq!(run_ota_manifest_cli(&argv(&[])), ExitCode::FAILURE);
    assert_eq!(
        run_ota_manifest_cli(&argv(&["verify", "dist", "RWQx"])),
        ExitCode::FAILURE
    );
    assert_eq!(
        run_ota_manifest_cli(&argv(&["build", "dist", "v1.0.0"])),
        ExitCode::FAILURE
    );
}

#[test]
fn render_notes_classifies_artifacts_formats_sizes() -> TestResult {
    let win = classify_artifact("bistre-v2.8.0-windows-x64-setup.exe").ok_or("win meta")?;
    assert_eq!(win.order, 10);
    assert_eq!(win.platform, "Windows");
    assert_eq!(win.category, ArtifactCategory::Primary);
    assert_eq!(
        classify_artifact("bistre-v2.8.0-android-arm64.apk")
            .ok_or("apk meta")?
            .category,
        ArtifactCategory::Primary
    );
    assert_eq!(
        classify_artifact("manifest.json")
            .ok_or("manifest meta")?
            .category,
        ArtifactCategory::SupplyChain
    );
    let sums = classify_artifact("sha256sums-linux-x64.txt").ok_or("sums meta")?;
    assert_eq!(sums.arch, "linux-x64");
    assert_eq!(sums.category, ArtifactCategory::SupplyChain);
    assert!(classify_artifact("random-notes.txt").is_none());

    assert_eq!(fmt_size(None), "Signed at publish");
    assert_eq!(fmt_size(Some(512)), "512 B");
    assert_eq!(fmt_size(Some(2048)), "2.0 KiB");
    assert_eq!(fmt_size(Some(2 * 1024 * 1024)), "2.00 MiB");
    Ok(())
}

#[test]
fn render_notes_parses_checksums_extracts_changelog() -> TestResult {
    let dir = tempfile::tempdir()?;
    let sums = format!(
        "{}  *dist/bistre-v2.8.0-linux-x64.AppImage\n{}  bistre-v2.8.0-linux-x64.deb\nmalformed line\n",
        "A".repeat(64),
        "b".repeat(64)
    );
    bistre_protocol::atomic_write_bytes(
        &dir.path().join("sha256sums-linux-x64.txt"),
        sums.as_bytes(),
    )?;
    let parsed = parse_checksum_files(dir.path());
    assert_eq!(
        parsed
            .get("bistre-v2.8.0-linux-x64.AppImage")
            .map(String::as_str),
        Some("a".repeat(64).as_str())
    );
    assert_eq!(
        parsed
            .get("bistre-v2.8.0-linux-x64.deb")
            .map(String::as_str),
        Some("b".repeat(64).as_str())
    );
    assert_eq!(parsed.len(), 2);

    let changelog = dir.path().join("CHANGELOG.md");
    bistre_protocol::atomic_write_bytes(
        &changelog,
        b"# Changelog\n\n## v2.8.0\n- Curated item.\n\n## v2.7.0\n- Old item.\n",
    )?;
    assert_eq!(
        extract_changelog_section(&changelog, "v2.8.0"),
        "- Curated item."
    );
    assert_eq!(extract_changelog_section(&changelog, "v9.9.9"), "");
    Ok(())
}

#[test]
fn render_notes_curated_precedence_prerelease_cli_output() -> TestResult {
    let dir = tempfile::tempdir()?;
    let dist = dir.path().join("dist");
    std::fs::create_dir_all(&dist)?;
    let appimage_bytes = b"appimage-binary-content";
    let apk_bytes = b"apk-binary-content";
    let appimage_sha = bistre_crypto::sha256_hex(appimage_bytes);
    let apk_sha = bistre_crypto::sha256_hex(apk_bytes);
    bistre_protocol::atomic_write_bytes(
        &dist.join("bistre-v2.8.0-linux-x64.AppImage"),
        appimage_bytes,
    )?;
    bistre_protocol::atomic_write_bytes(&dist.join("bistre-v2.8.0-android-arm64.apk"), apk_bytes)?;
    bistre_protocol::atomic_write_bytes(
        &dist.join("sha256sums-linux-x64.txt"),
        format!("{appimage_sha}  bistre-v2.8.0-linux-x64.AppImage\n").as_bytes(),
    )?;

    let raw_notes = "## What's Changed\n* Raw PR entry\n\n**Full Changelog**: https://github.com/baros4294/bistre/compare/v2.7.0...v2.8.0\n";
    let rendered = render_release_notes(&RenderNotesInput {
        dist_dir: &dist,
        tag: "v2.8.0",
        repo: "baros4294/bistre",
        raw_notes,
        pubkey: OFFICIAL_RELEASE_PUBKEY_B64,
        curated_section: "- Highlighted curated change.",
    });
    assert!(rendered.contains("# Bistre v2.8.0"));
    assert!(rendered.contains("**Stable** release"));
    assert!(rendered.contains(&format!(
        "minisign -V -P {OFFICIAL_RELEASE_PUBKEY_B64} -m manifest.json -x manifest.json.minisig"
    )));
    assert!(rendered.contains("- Highlighted curated change."));
    assert!(!rendered.contains("* Raw PR entry"));
    assert!(rendered.contains("**Full Changelog**:"));
    assert!(rendered.contains(&format!("{appimage_sha}  bistre-v2.8.0-linux-x64.AppImage")));
    assert!(rendered.contains(&format!("{apk_sha}  bistre-v2.8.0-android-arm64.apk")));

    let fallback = render_release_notes(&RenderNotesInput {
        dist_dir: &dist,
        tag: "v2.8.0-rc.1",
        repo: "baros4294/bistre",
        raw_notes,
        pubkey: OFFICIAL_RELEASE_PUBKEY_B64,
        curated_section: "",
    });
    assert!(fallback.contains("**Prerelease** release"));
    assert!(fallback.contains("* Raw PR entry"));

    let out_file = dir.path().join("out/release-notes.md");
    let rc = run_ota_manifest_cli(&argv(&[
        "render-notes",
        "--dist-dir",
        dist.to_str().ok_or("utf-8 dist")?,
        "--tag",
        "v2.8.0",
        "--repo",
        "baros4294/bistre",
        "--output",
        out_file.to_str().ok_or("utf-8 out")?,
    ]));
    assert_eq!(rc, ExitCode::SUCCESS);
    assert!(
        bistre_protocol::read_bounded_to_string(&out_file, 16 * 1024 * 1024)?
            .contains("# Bistre v2.8.0")
    );
    Ok(())
}

#[test]
fn verify_pre_sign_accepts_valid_rejects_tampered_manifests() -> TestResult {
    let dir = tempfile::tempdir()?;
    let dist = dir.path().join("dist");
    std::fs::create_dir_all(&dist)?;
    let mpath = dir.path().join("manifest.json");
    let valid = stage_valid_release(&dist, "v2.8.0", "baros4294/bistre", FUTURE_MS)?;
    bistre_protocol::atomic_write_bytes(&mpath, serde_json::to_vec(&valid)?.as_slice())?;

    let ok = verify_pre_sign(&mpath, &dist, "v2.8.0", "baros4294/bistre", NOW_MS)?;
    assert!(ok.contains("Pre-sign verified"));

    let bad_tag = verify_pre_sign(&mpath, &dist, "dry-run", "baros4294/bistre", NOW_MS)
        .err()
        .ok_or("expected dry-run failure")?;
    assert!(bad_tag.contains("valid release tag"));

    let mut extra_key = valid.clone();
    extra_key
        .as_object_mut()
        .ok_or("manifest object")?
        .insert("unexpected_key".to_owned(), serde_json::json!(true));
    bistre_protocol::atomic_write_bytes(&mpath, serde_json::to_vec(&extra_key)?.as_slice())?;
    let err = verify_pre_sign(&mpath, &dist, "v2.8.0", "baros4294/bistre", NOW_MS)
        .err()
        .ok_or("expected unknown key failure")?;
    assert!(err.contains("unknown top-level"));

    let mut bad_sha = valid.clone();
    bad_sha
        .get_mut("targets")
        .and_then(|v| v.get_mut("linux-x64"))
        .and_then(serde_json::Value::as_object_mut)
        .ok_or("linux-x64 object")?
        .insert("sha256".to_owned(), serde_json::json!("0".repeat(64)));
    bistre_protocol::atomic_write_bytes(&mpath, serde_json::to_vec(&bad_sha)?.as_slice())?;
    let err = verify_pre_sign(&mpath, &dist, "v2.8.0", "baros4294/bistre", NOW_MS)
        .err()
        .ok_or("expected sha256 mismatch")?;
    assert!(err.contains("sha256 mismatch"));

    let mut bad_size = valid;
    let linux_x64 = bad_size
        .get_mut("targets")
        .and_then(|v| v.get_mut("linux-x64"))
        .and_then(serde_json::Value::as_object_mut)
        .ok_or("linux-x64 object")?;
    let orig_size = linux_x64
        .get("size_bytes")
        .and_then(serde_json::Value::as_u64)
        .ok_or("size_bytes")?;
    linux_x64.insert("size_bytes".to_owned(), serde_json::json!(orig_size + 1));
    bistre_protocol::atomic_write_bytes(&mpath, serde_json::to_vec(&bad_size)?.as_slice())?;
    let err = verify_pre_sign(&mpath, &dist, "v2.8.0", "baros4294/bistre", NOW_MS)
        .err()
        .ok_or("expected size mismatch")?;
    assert!(err.contains("size mismatch"));
    Ok(())
}

#[test]
fn verify_pre_sign_rejects_missing_or_tampered_sboms() -> TestResult {
    for remove_name in expected_sbom_filenames("v2.8.0")
        .into_iter()
        .chain(std::iter::once(SBOM_CHECKSUMS_FILENAME.to_owned()))
    {
        let dir = tempfile::tempdir()?;
        let dist = dir.path().join("dist");
        std::fs::create_dir_all(&dist)?;
        let mpath = dir.path().join("manifest.json");
        let valid = stage_valid_release(&dist, "v2.8.0", "baros4294/bistre", FUTURE_MS)?;
        bistre_protocol::atomic_write_bytes(&mpath, serde_json::to_vec(&valid)?.as_slice())?;
        std::fs::remove_file(dist.join(&remove_name))?;
        let err = verify_pre_sign(&mpath, &dist, "v2.8.0", "baros4294/bistre", NOW_MS)
            .err()
            .ok_or("expected missing SBOM error")?;
        assert!(err.contains("missing from dist/"));
    }

    let dir = tempfile::tempdir()?;
    let dist = dir.path().join("dist");
    std::fs::create_dir_all(&dist)?;
    let mpath = dir.path().join("manifest.json");
    let valid = stage_valid_release(&dist, "v2.8.0", "baros4294/bistre", FUTURE_MS)?;
    bistre_protocol::atomic_write_bytes(&mpath, serde_json::to_vec(&valid)?.as_slice())?;
    bistre_protocol::atomic_write_bytes(
        &dist.join("bistre-v2.8.0-daemon.cdx.json"),
        br#"{"tampered":true}"#,
    )?;
    let err = verify_pre_sign(&mpath, &dist, "v2.8.0", "baros4294/bistre", NOW_MS)
        .err()
        .ok_or("expected tampered SBOM error")?;
    assert!(err.contains("SBOM sha256 mismatch"));
    Ok(())
}

#[test]
fn verify_post_sign_verifies_ed25519_rejects_tampered_payload() -> TestResult {
    let dir = tempfile::tempdir()?;
    let mpath = dir.path().join("manifest.json");
    let sig_path = dir.path().join("manifest.json.minisig");

    bistre_protocol::atomic_write_bytes(
        &mpath,
        crate::ota::updater::tests::FIXTURE_MANIFEST.as_bytes(),
    )?;
    bistre_protocol::atomic_write_bytes(
        &sig_path,
        crate::ota::updater::tests::FIXTURE_SIG.as_bytes(),
    )?;

    let ok = verify_post_sign(
        &mpath,
        &sig_path,
        crate::ota::updater::tests::FIXTURE_PK,
        None,
    )?;
    assert!(ok.contains("Post-sign verified"));

    let wrong_key_err = verify_post_sign(&mpath, &sig_path, OFFICIAL_RELEASE_PUBKEY_B64, None)
        .err()
        .ok_or("expected wrong key failure")?;
    assert!(wrong_key_err.contains("Ed25519 minisign verification failed"));

    bistre_protocol::atomic_write_bytes(&mpath, b"{}")?;
    let tampered_err = verify_post_sign(
        &mpath,
        &sig_path,
        crate::ota::updater::tests::FIXTURE_PK,
        None,
    )
    .err()
    .ok_or("expected tampered manifest failure")?;
    assert!(tampered_err.contains("Ed25519 minisign verification failed"));

    let cli_rc = run_ota_manifest_cli(&argv(&[
        "verify-post-sign",
        "--manifest",
        mpath.to_str().ok_or("utf-8 manifest")?,
        "--signature",
        sig_path.to_str().ok_or("utf-8 sig")?,
    ]));
    assert_eq!(cli_rc, ExitCode::FAILURE);
    Ok(())
}

#[cfg(unix)]
#[test]
fn verify_post_sign_cross_checks_minisign_binary() -> TestResult {
    use std::os::unix::fs::PermissionsExt as _;

    let dir = tempfile::tempdir()?;
    let mpath = dir.path().join("manifest.json");
    let sig_path = dir.path().join("manifest.json.minisig");
    let stub_ok = dir.path().join("minisign-ok");
    let stub_fail = dir.path().join("minisign-fail");

    bistre_protocol::atomic_write_bytes(
        &mpath,
        crate::ota::updater::tests::FIXTURE_MANIFEST.as_bytes(),
    )?;
    bistre_protocol::atomic_write_bytes(
        &sig_path,
        crate::ota::updater::tests::FIXTURE_SIG.as_bytes(),
    )?;
    bistre_protocol::atomic_write_bytes(&stub_ok, b"#!/bin/sh\nexit 0\n")?;
    bistre_protocol::atomic_write_bytes(&stub_fail, b"#!/bin/sh\necho bad sig >&2\nexit 2\n")?;
    std::fs::set_permissions(&stub_ok, std::fs::Permissions::from_mode(0o755))?;
    std::fs::set_permissions(&stub_fail, std::fs::Permissions::from_mode(0o755))?;

    let ok = verify_post_sign(
        &mpath,
        &sig_path,
        crate::ota::updater::tests::FIXTURE_PK,
        Some(&stub_ok),
    )?;
    assert!(ok.contains("Post-sign verified"));

    let fail_err = verify_post_sign(
        &mpath,
        &sig_path,
        crate::ota::updater::tests::FIXTURE_PK,
        Some(&stub_fail),
    )
    .err()
    .ok_or("expected stub_fail error")?;
    assert!(fail_err.contains("exit 2"));
    assert!(fail_err.contains("bad sig"));
    Ok(())
}
