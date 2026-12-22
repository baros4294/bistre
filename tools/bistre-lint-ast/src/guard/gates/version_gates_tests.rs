//! Unit tests for toolchain and single-source `SemVer` version synchronization gates,
//! including Linux `AppStream` metainfo release version checks.

use std::fs;
use std::path::{Path, PathBuf};

use crate::guard::fs_util::atomic_write_bytes;
use crate::guard::gates::version_gates::check_toolchain_and_version_sync;

fn make_tmp_dir(tag: &str) -> Result<PathBuf, String> {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../target/bistre_guard_ver_tmp")
        .join(format!("{tag}_{}", std::process::id()));
    if fs::remove_dir_all(&dir).is_err() {
        // Directory may not exist yet.
    }
    fs::create_dir_all(&dir).map_err(|e| format!("create_dir_all failed: {e}"))?;
    Ok(dir)
}

fn rm_dir(dir: &Path) {
    if fs::remove_dir_all(dir).is_err() {
        // Best-effort cleanup for test scratch dir.
    }
}

#[test]
fn version_sync_detects_mismatched_toolchains_and_versions_and_accepts_prerelease()
-> Result<(), String> {
    let tmp = make_tmp_dir("ver_sync")?;
    atomic_write_bytes(
        &tmp.join("rust-toolchain.toml"),
        b"[toolchain]\nchannel = \"1.100.0\"\n",
    )?;
    atomic_write_bytes(
        &tmp.join("crates/bistre-ffi/rust-toolchain.toml"),
        b"[toolchain]\nchannel = \"1.99.0\"\n",
    )?;
    atomic_write_bytes(
        &tmp.join("Cargo.toml"),
        b"[workspace.package]\nversion = \"2.7.0-rc.1\"\n",
    )?;
    atomic_write_bytes(
        &tmp.join("apps/bistre_app/pubspec.yaml"),
        b"name: bistre_app\nversion: 2.6.0+1\n",
    )?;
    let mut findings = Vec::new();
    check_toolchain_and_version_sync(&tmp, &mut findings);
    assert!(
        findings
            .iter()
            .any(|f| f.file == "crates/bistre-ffi/rust-toolchain.toml")
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "version-sync" && f.file.contains("pubspec.yaml"))
    );

    // Sync pubspec and rust-toolchain to matching prerelease version.
    atomic_write_bytes(
        &tmp.join("crates/bistre-ffi/rust-toolchain.toml"),
        b"[toolchain]\nchannel = \"1.100.0\"\n",
    )?;
    atomic_write_bytes(
        &tmp.join("apps/bistre_app/pubspec.yaml"),
        b"name: bistre_app\nversion: 2.7.0-rc.1+1\n",
    )?;
    let mut synced = Vec::new();
    check_toolchain_and_version_sync(&tmp, &mut synced);
    assert!(
        !synced
            .iter()
            .any(|f| f.file == "crates/bistre-ffi/rust-toolchain.toml")
    );
    assert!(
        !synced
            .iter()
            .any(|f| f.file == "apps/bistre_app/pubspec.yaml")
    );

    rm_dir(&tmp);
    Ok(())
}

#[test]
fn version_sync_checks_linux_metainfo_release_version() -> Result<(), String> {
    const METAINFO: &str = "packaging/linux/dev.bistre.bistre_app.metainfo.xml";
    let tmp = make_tmp_dir("ver_sync_metainfo")?;
    atomic_write_bytes(
        &tmp.join("Cargo.toml"),
        b"[workspace.package]\nversion = \"2.7.0\"\n",
    )?;
    atomic_write_bytes(
        &tmp.join("apps/bistre_app/pubspec.yaml"),
        b"name: bistre_app\nversion: 2.7.0+1\n",
    )?;

    // Matching version (including date before version attribute order).
    atomic_write_bytes(
        &tmp.join(METAINFO),
        b"<component><releases>\n  <release date=\"2026-12-21\" version=\"2.7.0\" />\n  <release version=\"2.6.0\" date=\"2026-12-20\" />\n</releases></component>\n",
    )?;
    let mut ok_hits = Vec::new();
    check_toolchain_and_version_sync(&tmp, &mut ok_hits);
    assert!(!ok_hits.iter().any(|f| f.file == METAINFO));

    // Mismatched top <release> version.
    atomic_write_bytes(
        &tmp.join(METAINFO),
        b"<component><releases>\n  <release version=\"2.6.0\" date=\"2026-12-20\" />\n</releases></component>\n",
    )?;
    let mut mismatch_hits = Vec::new();
    check_toolchain_and_version_sync(&tmp, &mut mismatch_hits);
    assert!(
        mismatch_hits
            .iter()
            .any(|f| f.rule == "version-sync" && f.file == METAINFO && f.message.contains("2.6.0"))
    );

    // Prerelease SemVer matches.
    atomic_write_bytes(
        &tmp.join("Cargo.toml"),
        b"[workspace.package]\nversion = \"2.7.0-rc.1\"\n",
    )?;
    atomic_write_bytes(
        &tmp.join("apps/bistre_app/pubspec.yaml"),
        b"name: bistre_app\nversion: 2.7.0-rc.1+2\n",
    )?;
    atomic_write_bytes(
        &tmp.join(METAINFO),
        b"<component><releases>\n  <release version=\"2.7.0-rc.1\" date=\"2026-12-21\" />\n</releases></component>\n",
    )?;
    let mut pre_hits = Vec::new();
    check_toolchain_and_version_sync(&tmp, &mut pre_hits);
    assert!(!pre_hits.iter().any(|f| f.file == METAINFO));

    // Missing <release> entry inside <releases>.
    atomic_write_bytes(
        &tmp.join(METAINFO),
        b"<component><releases>\n</releases></component>\n",
    )?;
    let mut missing_hits = Vec::new();
    check_toolchain_and_version_sync(&tmp, &mut missing_hits);
    assert!(
        missing_hits
            .iter()
            .any(|f| f.rule == "version-sync" && f.file == METAINFO)
    );

    rm_dir(&tmp);
    Ok(())
}
