//! Toolchain parity and release trigger safety tests.

#[test]
fn workflow_toolchain_parity_passes() -> Result<(), String> {
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let repo_idx = crate::WorkspaceIndex::load_or_walk(&repo_root)?;
    let mut repo_findings = Vec::new();
    crate::workflow_checks::check_workflow_toolchain_parity(&repo_idx, &mut repo_findings);
    assert!(
        repo_findings.is_empty(),
        "expected current repo toolchain pins to match: {repo_findings:?}"
    );

    let root = crate::io_util::create_scratch_dir("bistre_wf_toolchain_parity")?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/android/app/build.gradle.kts"),
        "android {\n    compileSdk = 36\n    ndkVersion = \"30.0.16248370\"\n}\n",
    )?;
    crate::io_util::write_string(
        &root.join(".github/workflows/ci.yml"),
        concat!(
            "env:\n",
            "  FLUTTER_VERSION: \"3.50.1\"\n",
            "  ANDROID_NDK_VERSION: \"30.0.16248370\"\n",
            "  ANDROID_COMPILE_SDK: \"36\"\n",
            "  ANDROID_BUILD_TOOLS: \"36.0.0\"\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join(".github/workflows/release.yml"),
        concat!(
            "env:\n",
            "  FLUTTER_VERSION: \"3.49.0\"\n",
            "  ANDROID_NDK_VERSION: \"29.0.0\"\n",
            "  ANDROID_COMPILE_SDK: \"35\"\n",
            "  ANDROID_BUILD_TOOLS: \"35.0.0\"\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::workflow_checks::check_workflow_toolchain_parity(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut findings,
    );
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 4, "expected 4 drift findings: {findings:?}");
    for key in [
        "FLUTTER_VERSION",
        "ANDROID_NDK_VERSION",
        "ANDROID_COMPILE_SDK",
        "ANDROID_BUILD_TOOLS",
    ] {
        assert!(
            findings
                .iter()
                .any(|f| f.rule == "workflow-toolchain-parity" && f.message.contains(key)),
            "expected workflow-toolchain-parity finding for {key}: {findings:?}"
        );
    }
    Ok(())
}

#[test]
fn workflow_rust_ver_flags_drift() -> Result<(), String> {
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
fn no_sched_auto_release_passes_cur() -> Result<(), String> {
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

#[test]
fn action_pin_consistency_flags() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_wf_action_pins")?;
    crate::io_util::write_string(
        &root.join(".github/workflows/ci.yml"),
        "jobs:\n  build:\n    steps:\n      - uses: subosito/flutter-action@65e5822761c45b7f5db6a348c78e39e77e3ff2dc # v2.24.0\n",
    )?;
    crate::io_util::write_string(
        &root.join(".github/actions/setup-flutter/action.yml"),
        "runs:\n  using: composite\n  steps:\n    - uses: subosito/flutter-action@1a449444c387b1966244ae4d4f8c696479add0b2 # v2.23.0\n",
    )?;

    let mut findings = Vec::new();
    crate::workflow_checks::check_action_pin_consistency(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut findings,
    );
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 1, "expected 1 drift finding: {findings:?}");
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "workflow-action-pin-parity"
                && f.file == ".github/actions/setup-flutter/action.yml")
    );
    Ok(())
}
