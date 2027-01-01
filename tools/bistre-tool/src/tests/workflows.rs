//! Toolchain sync and release trigger safety tests.

#[test]
fn rust_toolchain_sync_passes_when_files_match() -> Result<(), String> {
    let dir = crate::io_util::create_scratch_dir("bistre_toolchain_sync_ok")?;
    let root_toml = "[toolchain]\nchannel = \"1.100.0\"\ncomponents = [\"rustfmt\", \"clippy\", \"rust-src\"]\n";
    let ffi_toml_crlf = root_toml.replace('\n', "\r\n");
    crate::io_util::write_string(&dir.join("rust-toolchain.toml"), root_toml)?;
    crate::io_util::write_string(
        &dir.join("crates/bistre-ffi/rust-toolchain.toml"),
        &ffi_toml_crlf,
    )?;

    let mut findings = Vec::new();
    crate::text_checks::check_rust_toolchain_sync(
        &crate::WorkspaceIndex::from_dir(&dir),
        &mut findings,
    );
    let _cleanup = std::fs::remove_dir_all(&dir);

    assert!(findings.is_empty(), "unexpected findings: {findings:?}");
    Ok(())
}

#[test]
fn rust_toolchain_sync_catches_drift_missing_files() -> Result<(), String> {
    let dir = crate::io_util::create_scratch_dir("bistre_toolchain_sync_drift")?;
    let root_toml = "[toolchain]\nchannel = \"1.100.0\"\ncomponents = [\"rustfmt\", \"clippy\", \"rust-src\"]\n";
    let drifted_toml =
        "[toolchain]\nchannel = \"1.100.0\"\ncomponents = [\"rustfmt\", \"clippy\"]\n";
    crate::io_util::write_string(&dir.join("rust-toolchain.toml"), root_toml)?;
    crate::io_util::write_string(
        &dir.join("crates/bistre-ffi/rust-toolchain.toml"),
        drifted_toml,
    )?;

    let mut drift_findings = Vec::new();
    crate::text_checks::check_rust_toolchain_sync(
        &crate::WorkspaceIndex::from_dir(&dir),
        &mut drift_findings,
    );
    assert_eq!(drift_findings.len(), 1, "got: {drift_findings:?}");
    let first = drift_findings.first().ok_or("missing drift finding")?;
    assert_eq!(first.rule, "rust-toolchain-sync");
    assert_eq!(first.file, "crates/bistre-ffi/rust-toolchain.toml");
    assert!(first.message.contains("drifted"));

    let _rm = std::fs::remove_file(dir.join("crates/bistre-ffi/rust-toolchain.toml"));
    let mut missing_ffi_findings = Vec::new();
    crate::text_checks::check_rust_toolchain_sync(
        &crate::WorkspaceIndex::from_dir(&dir),
        &mut missing_ffi_findings,
    );
    assert_eq!(
        missing_ffi_findings.len(),
        1,
        "got: {missing_ffi_findings:?}"
    );
    let missing_ffi = missing_ffi_findings.first().ok_or("missing ffi finding")?;
    assert_eq!(missing_ffi.rule, "rust-toolchain-sync");
    assert_eq!(missing_ffi.file, "crates/bistre-ffi/rust-toolchain.toml");

    let _rm_root = std::fs::remove_file(dir.join("rust-toolchain.toml"));
    let mut missing_root_findings = Vec::new();
    crate::text_checks::check_rust_toolchain_sync(
        &crate::WorkspaceIndex::from_dir(&dir),
        &mut missing_root_findings,
    );
    let _cleanup = std::fs::remove_dir_all(&dir);
    assert_eq!(
        missing_root_findings.len(),
        1,
        "got: {missing_root_findings:?}"
    );
    let missing_root = missing_root_findings
        .first()
        .ok_or("missing root finding")?;
    assert_eq!(missing_root.rule, "rust-toolchain-sync");
    assert_eq!(missing_root.file, "rust-toolchain.toml");
    Ok(())
}

#[test]
fn workflow_rust_version_flags_drift_from_toolchain_toml() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_wf_rust_ver_test")?;
    std::fs::create_dir_all(root.join(".github/workflows")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(
        &root.join("rust-toolchain.toml"),
        "[toolchain]\nchannel = \"1.100.1\"\n",
    )?;
    crate::io_util::write_string(
        &root.join(".github/workflows/ci.yml"),
        "name: CI\nenv:\n  RUST_VERSION: \"1.99.0\"\n",
    )?;

    let idx = crate::WorkspaceIndex::from_dir(&root);
    let mut findings = Vec::new();
    crate::workflow_checks::check_workflow_rust_versions(&idx, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(findings.iter().any(|f| f.rule == "workflow-rust-version"));
    Ok(())
}

#[test]
fn no_scheduled_auto_release_passes_current_repo_rejects() -> Result<(), String> {
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let repo_idx = crate::WorkspaceIndex::load_or_walk(&repo_root)?;
    let mut repo_findings = Vec::new();
    crate::workflow_checks::check_no_scheduled_auto_release(&repo_idx, &mut repo_findings);
    assert!(
        repo_findings.is_empty(),
        "expected current repo release workflows to pass: {repo_findings:?}"
    );

    let root = crate::io_util::create_scratch_dir("bistre_no_scheduled_release")?;
    crate::io_util::write_string(
        &root.join(".github/workflows/release.yml"),
        "name: Release\n# no cron schedule\non:\n  workflow_dispatch:\n",
    )?;
    crate::io_util::write_string(
        &root.join(".github/workflows/release-train.yml"),
        concat!(
            "name: Release Train\n",
            "on:\n",
            "  workflow_dispatch:\n",
            "  schedule:\n",
            "    - cron: '0 2 * * *'\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join(".github/workflows/release-custom.yml"),
        "name: Release Custom\non: [workflow_dispatch, schedule]\n",
    )?;
    crate::io_util::write_string(
        &root.join(".github/workflows/nightly.yml"),
        "name: Nightly\non:\n  schedule:\n    - cron: '0 3 * * *'\n",
    )?;

    let mut bad = Vec::new();
    crate::workflow_checks::check_no_scheduled_auto_release(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut bad,
    );
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        bad.iter()
            .all(|f| f.rule == "no-scheduled-auto-release"
                && f.fix_hint.contains("docs/CI_RELEASE.md")),
        "expected actionable docs/CI_RELEASE.md error: {bad:?}"
    );
    assert!(
        !bad.iter().any(|f| f.file == ".github/workflows/release.yml"
            || f.file == ".github/workflows/nightly.yml"),
        "comment-only schedule or non-release workflow must not trigger: {bad:?}"
    );
    assert!(
        bad.iter()
            .any(|f| f.file == ".github/workflows/release-train.yml")
    );
    assert!(
        bad.iter()
            .any(|f| f.file == ".github/workflows/release-custom.yml")
    );
    Ok(())
}
