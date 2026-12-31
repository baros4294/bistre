//! Toolchain sync, workflow sync, and crate SLOC budget tests.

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
fn analysis_options_guard_catches_stale_concrete_excludes_allows() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_analysis_options_exclude_test")?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/lib/l10n/l10n_keys.g.dart"),
        "// generated\n",
    )?;
    std::fs::create_dir_all(root.join("apps/bistre_app/generated_dir"))
        .map_err(|e| e.to_string())?;
    crate::io_util::write_string(
        &root.join("analysis_options.yaml"),
        concat!(
            "analyzer:\n",
            "  exclude:\n",
            "    - apps/bistre_app/lib/l10n/l10n_keys.g.dart\n",
            "    - apps/bistre_app/lib/bridge/frb_generated.dart\n",
            "    - \"**/build/**\"\n",
            "    - 'apps/bistre_app/lib/gen_?.dart'\n",
            "    - apps/bistre_app/lib/[a-z].dart\n",
            "linter:\n",
            "  rules:\n",
            "    - prefer_single_quotes\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/analysis_options.yaml"),
        concat!(
            "analyzer:\n",
            "  exclude:\n",
            "    - build/**\n",
            "    - lib/l10n/l10n_keys.g.dart\n",
            "    - generated_dir\n",
            "    - lib/bridge/missing_generated.dart # stale comment\n",
            "include: ../../analysis_options.yaml\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::text_checks::check_analysis_options_excludes(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut findings,
    );
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 2, "expected 2 findings, got: {findings:?}");
    assert!(
        findings.iter().any(|f| {
            f.file == "analysis_options.yaml"
                && f.line == 4
                && f.rule == "analysis-options-stale-exclude"
                && f.message
                    .contains("apps/bistre_app/lib/bridge/frb_generated.dart")
        }),
        "expected stale root exclude finding, got: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == "apps/bistre_app/analysis_options.yaml"
                && f.line == 6
                && f.rule == "analysis-options-stale-exclude"
                && f.message.contains("lib/bridge/missing_generated.dart")
        }),
        "expected stale app exclude finding, got: {findings:?}"
    );
    Ok(())
}

#[test]
fn workflow_doc_sync_flags_undocumented_workflows() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_workflow_doc_sync_missing_test")?;
    std::fs::create_dir_all(root.join(".github/workflows")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;

    crate::io_util::write_string(
        &root.join(".github/workflows/ci.yml"),
        "name: CI\non:\n  pull_request:\njobs:\n  lint:\n    name: Lint\n",
    )?;
    crate::io_util::write_string(
        &root.join(".github/workflows/publish-demo-assets.yml"),
        "name: Publish Demo Assets\non:\n  workflow_dispatch:\njobs:\n  publish:\n    name: Publish Demo Assets\n",
    )?;

    // Negative case: publish-demo-assets.yml missing and my-ci.yml must not satisfy ci.yml.
    crate::io_util::write_string(
        &root.join("docs/CI_RELEASE.md"),
        "# CI\n\n## CI Tiers\n\n1. Automation: `my-ci.yml` only.\n",
    )?;
    let mut bad_findings = Vec::new();
    crate::workflow_checks::check_workflow_doc_sync(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut bad_findings,
    );
    assert_eq!(bad_findings.len(), 2, "got: {bad_findings:?}");
    assert!(bad_findings.iter().all(|f| f.rule == "workflow-doc-sync"));
    assert!(bad_findings.iter().any(|f| f.message.contains("ci.yml")));
    assert!(
        bad_findings
            .iter()
            .any(|f| f.message.contains("publish-demo-assets.yml"))
    );

    // Positive case: both workflows documented in docs/CI_RELEASE.md.
    crate::io_util::write_string(
        &root.join("docs/CI_RELEASE.md"),
        "# CI\n\n## CI Tiers\n\n1. Automation: `.github/workflows/ci.yml` and `publish-demo-assets.yml`.\n",
    )?;
    let mut ok_findings = Vec::new();
    crate::workflow_checks::check_workflow_doc_sync(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut ok_findings,
    );
    let _cleanup = std::fs::remove_dir_all(&root);
    assert!(
        ok_findings.is_empty(),
        "expected documented workflows to pass, got: {ok_findings:?}"
    );
    Ok(())
}

#[test]
fn workflow_config_parity_checks_just_rust_version_and_tags() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_wf_config_parity_test")?;
    std::fs::create_dir_all(root.join(".github/workflows")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join("apps/bistre_app")).map_err(|e| e.to_string())?;

    crate::io_util::write_string(
        &root.join("rust-toolchain.toml"),
        "[toolchain]\nchannel = \"1.100.1\"\n",
    )?;
    crate::io_util::write_string(
        &root.join("justfile"),
        "check:\n    echo ok\ntest:\n    flutter test --exclude-tags bogus_tag -P bogus_preset\n",
    )?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/dart_test.yaml"),
        "tags:\n  ffi:\npresets:\n  gallery:\n",
    )?;
    crate::io_util::write_string(
        &root.join(".github/workflows/ci.yml"),
        concat!(
            "name: CI\n",
            "env:\n",
            "  RUST_VERSION: \"1.99.0\"\n",
            "jobs:\n",
            "  lint:\n",
            "    steps:\n",
            "      - run: just nonexistent-recipe\n",
        ),
    )?;

    let idx = crate::WorkspaceIndex::from_dir(&root);
    let mut findings = Vec::new();
    crate::workflow_checks::check_workflow_just_recipes(&idx, &mut findings);
    crate::workflow_checks::check_workflow_rust_versions(&idx, &mut findings);
    crate::workflow_checks::check_flutter_test_tags_presets(&idx, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(findings.iter().any(|f| f.rule == "workflow-just-recipe"));
    assert!(findings.iter().any(|f| f.rule == "workflow-rust-version"));
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "flutter-test-tag-preset" && f.message.contains("bogus_tag"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "flutter-test-tag-preset" && f.message.contains("bogus_preset"))
    );
    Ok(())
}

#[test]
fn readme_toolchain_parity_flags_mismatched_rust_flutter_ndk() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_readme_toolchain_parity")?;
    std::fs::create_dir_all(root.join(".github/workflows")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(
        &root.join("rust-toolchain.toml"),
        "[toolchain]\nchannel = \"1.100.0\"\n",
    )?;
    crate::io_util::write_string(
        &root.join(".github/workflows/ci.yml"),
        concat!(
            "env:\n",
            "  RUST_VERSION: \"1.100.0\"\n",
            "  FLUTTER_VERSION: \"3.50.1\"\n",
            "  ANDROID_NDK_VERSION: \"30.0.16248370\"\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("README.md"),
        "Prerequisites: Rust `1.100.0`, Flutter `3.50.1`, Android NDK `30.0.16248370`.\n",
    )?;

    let mut clean = Vec::new();
    crate::doc_checks::verify_readme_toolchain_parity(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut clean,
    );
    assert!(clean.is_empty(), "expected clean parity, got: {clean:?}");

    crate::io_util::write_string(
        &root.join("README.md"),
        "Prerequisites: Rust `1.99.0`, Flutter `3.49.0`, Android NDK `29.0.0`.\n",
    )?;
    let mut drifted = Vec::new();
    crate::doc_checks::verify_readme_toolchain_parity(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut drifted,
    );
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(
        drifted.len(),
        3,
        "expected 3 readme-toolchain-sync findings, got: {drifted:?}"
    );
    assert!(drifted.iter().all(|f| f.rule == "readme-toolchain-sync"));
    assert!(drifted.iter().any(|f| f.message.contains("Rust")));
    assert!(drifted.iter().any(|f| f.message.contains("Flutter")));
    assert!(drifted.iter().any(|f| f.message.contains("Android NDK")));
    Ok(())
}

#[test]
fn bistre_lints_plugin_disabled_passes_current_repo_catches_enabled() -> Result<(), String> {
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let repo_idx = crate::WorkspaceIndex::load_or_walk(&repo_root)?;
    let mut repo_findings = Vec::new();
    crate::text_checks::check_bistre_lints_plugin_disabled(&repo_idx, &mut repo_findings);
    assert!(
        repo_findings.is_empty(),
        "expected current repo analysis_options.yaml to keep plugins.bistre_lints disabled: {repo_findings:?}"
    );

    let root = crate::io_util::create_scratch_dir("bistre_lints_plugin_disabled")?;
    crate::io_util::write_string(
        &root.join("analysis_options.yaml"),
        concat!(
            "plugins:\n",
            "  bistre_lints:\n",
            "    path: tools/bistre_lints\n",
        ),
    )?;

    let mut bad = Vec::new();
    crate::text_checks::check_bistre_lints_plugin_disabled(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut bad,
    );
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(bad.len(), 1, "expected 1 plugin-enabled finding: {bad:?}");
    assert!(bad.iter().all(|f| {
        f.rule == "bistre-lints-plugin"
            && f.file == "analysis_options.yaml"
            && f.message.contains("plugins.bistre_lints")
            && f.fix_hint.contains("docs/CI_RELEASE.md")
    }));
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
