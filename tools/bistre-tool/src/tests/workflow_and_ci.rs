//! Toolchain sync, Flutter test shards, workflow sync, and crate SLOC budget tests.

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
    crate::text_checks::check_rust_toolchain_sync(&dir, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&dir);

    assert!(findings.is_empty(), "unexpected findings: {findings:?}");
    Ok(())
}

#[test]
fn rust_toolchain_sync_catches_drift_and_missing_files() -> Result<(), String> {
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
    crate::text_checks::check_rust_toolchain_sync(&dir, &mut drift_findings);
    assert_eq!(drift_findings.len(), 1, "got: {drift_findings:?}");
    let first = drift_findings.first().ok_or("missing drift finding")?;
    assert_eq!(first.rule, "rust-toolchain-sync");
    assert_eq!(first.file, "crates/bistre-ffi/rust-toolchain.toml");
    assert!(first.message.contains("drifted"));

    let _rm = std::fs::remove_file(dir.join("crates/bistre-ffi/rust-toolchain.toml"));
    let mut missing_ffi_findings = Vec::new();
    crate::text_checks::check_rust_toolchain_sync(&dir, &mut missing_ffi_findings);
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
    crate::text_checks::check_rust_toolchain_sync(&dir, &mut missing_root_findings);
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
fn flutter_test_shards_accepts_registered_and_excluded_files_and_catches_unregistered()
-> Result<(), String> {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/bistre-flutter-shards-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ));
    let test_root = root.join("apps/bistre_app/test");

    crate::io_util::write_string(
        &test_root.join("shards/shard_1_test.dart"),
        concat!(
            "import '../chat/registered_test.dart' as s01;\n",
            "import '../nested/bar_foo_test.dart' as s02;\n",
            "const shard1Suites = [\n",
            "  ShardSuite('chat/registered_test.dart', s01.main),\n",
            "  ShardSuite('nested/bar_foo_test.dart', s02.main),\n",
            "];\n",
        ),
    )?;
    crate::io_util::write_string(
        &test_root.join("chat/registered_test.dart"),
        "void main() {}\n",
    )?;
    crate::io_util::write_string(
        &test_root.join("nested/bar_foo_test.dart"),
        "void main() {}\n",
    )?;
    // Excluded suites should never trigger findings.
    crate::io_util::write_string(&test_root.join("gallery_test.dart"), "void main() {}\n")?;
    crate::io_util::write_string(
        &test_root.join("ffi_roundtrip_test.dart"),
        "void main() {}\n",
    )?;
    // Unregistered suites (including one whose name is a suffix of a registered suite) must fail.
    crate::io_util::write_string(
        &test_root.join("chat/unregistered_test.dart"),
        "void main() {}\n",
    )?;
    crate::io_util::write_string(&test_root.join("foo_test.dart"), "void main() {}\n")?;

    let mut findings = Vec::new();
    crate::check_flutter_test_shards(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 2, "expected 2 findings, got: {findings:?}");
    assert!(
        findings.iter().any(|f| {
            f.file == "apps/bistre_app/test/chat/unregistered_test.dart"
                && f.rule == "flutter-test-shard-registration"
                && f.fix_hint.contains("apps/bistre_app/test/shards/")
        }),
        "expected unregistered chat test finding, got: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == "apps/bistre_app/test/foo_test.dart"
                && f.rule == "flutter-test-shard-registration"
        }),
        "expected foo_test.dart not to match bar_foo_test.dart, got: {findings:?}"
    );
    Ok(())
}

#[test]
fn flutter_test_shards_normalizes_windows_separators() {
    let shards = vec![
        "import '../chat/registered_test.dart' as s01;\nShardSuite('chat/registered_test.dart', s01.main);\n"
            .to_owned(),
    ];
    assert!(crate::is_registered_in_shards(
        r"chat\registered_test.dart",
        &shards
    ));
    assert!(!crate::is_registered_in_shards(
        r"chat\missing_test.dart",
        &shards
    ));
}

#[test]
fn flutter_test_shards_rejects_duplicate_import_aliases() -> Result<(), String> {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "target/tmp_shard_duplicate_alias_{}",
        std::process::id()
    ));
    let _cleanup_prev = std::fs::remove_dir_all(&root);
    let test_root = root.join("apps/bistre_app/test");

    crate::io_util::write_string(
        &test_root.join("shards/shard_1_test.dart"),
        concat!(
            "import '../a_test.dart' as s01;\n",
            "import 'shard_harness.dart';\n",
        ),
    )?;
    crate::io_util::write_string(
        &test_root.join("shards/shard_2_test.dart"),
        concat!(
            "// import '../commented_test.dart' as s47;\n",
            "import '../b_test.dart' as s01;\n",
            "import '../audio_voice_ui_alignment_test.dart' as s47;\n",
            "import \"../settings_studio_alignment_test.dart\" as s47;\n",
            "import '../multiline_test.dart'\n",
            "    deferred as s01;\n",
        ),
    )?;
    for rel in [
        "a_test.dart",
        "b_test.dart",
        "audio_voice_ui_alignment_test.dart",
        "settings_studio_alignment_test.dart",
        "multiline_test.dart",
    ] {
        crate::io_util::write_string(&test_root.join(rel), "void main() {}\n")?;
    }

    let mut findings = Vec::new();
    crate::check_flutter_test_shards(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 2, "expected 2 findings, got: {findings:?}");
    assert!(
        findings.iter().any(|f| {
            f.file == "apps/bistre_app/test/shards/shard_2_test.dart"
                && f.line == 4
                && f.rule == "flutter-test-shard-duplicate-alias"
                && f.message.contains("`s47`")
                && f.message.contains("line 3")
        }),
        "expected duplicate s47 finding on line 4, got: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == "apps/bistre_app/test/shards/shard_2_test.dart"
                && f.line == 5
                && f.rule == "flutter-test-shard-duplicate-alias"
                && f.message.contains("`s01`")
                && f.message.contains("line 2")
        }),
        "expected duplicate s01 finding on line 5, got: {findings:?}"
    );
    Ok(())
}

#[test]
fn analysis_options_guard_catches_stale_concrete_excludes_and_allows_globs_and_existing()
-> Result<(), String> {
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
    crate::text_checks::check_analysis_options_excludes(&root, &mut findings);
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
fn workflow_doc_sync_flags_non_pr_jobs_in_pull_request_sections() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_workflow_doc_sync_test")?;
    std::fs::create_dir_all(root.join(".github/workflows")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;

    crate::io_util::write_string(
        &root.join(".github/workflows/ci.yml"),
        concat!(
            "name: CI\n",
            "on:\n",
            "  push:\n",
            "    branches: [\"main\"]\n",
            "  pull_request:\n",
            "    branches: [\"main\"]\n",
            "  schedule:\n",
            "    - cron: \"0 4 * * *\"\n",
            "jobs:\n",
            "  guard-and-lint:\n",
            "    name: Guard & Static Analysis\n",
            "  workflow-security:\n",
            "    name: Workflow & CI Script Checks\n",
            "    if: needs.plan.outputs.security == 'true' || github.ref == 'refs/heads/main'\n",
            "  packaging-validate:\n",
            "    name: Packaging Validation\n",
            "    if: needs.plan.outputs.packaging == 'true' && github.event_name != 'pull_request'\n",
            "  flutter-desktop:\n",
            "    name: Desktop Release & Perf\n",
            "    if: needs.plan.outputs.desktop == 'true' && (github.event_name == 'schedule' || github.event_name == 'merge_group')\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join(".github/workflows/codeql.yml"),
        concat!(
            "name: CodeQL\n",
            "on:\n",
            "  push:\n",
            "    branches: [\"main\"]\n",
            "  schedule:\n",
            "    - cron: \"0 3 * * 1\"\n",
            "jobs:\n",
            "  analyze:\n",
            "    name: CodeQL\n",
        ),
    )?;

    // Negative case: main-only and nightly-only jobs listed under Pull requests.
    crate::io_util::write_string(
        &root.join("docs/CI_AND_RELEASE.md"),
        concat!(
            "# CI\n\n",
            "## CI Tiers\n\n",
            "1. **Pull requests (fast Linux gates)**: `guard-and-lint`, `workflow-security`, `packaging-validate`, `flutter-desktop`, CodeQL, and Mutation Testing.\n",
            "2. **Push to `main`**: `ci.yml` adds `packaging-validate` and `codeql.yml` runs CodeQL.\n",
            "3. **Nightly schedule**: adds `flutter-desktop` and Mutation Testing.\n",
        ),
    )?;

    let mut bad_findings = Vec::new();
    crate::workflow_checks::check_workflow_doc_sync(&root, &mut bad_findings);

    let rules: Vec<&str> = bad_findings.iter().map(|f| f.rule.as_str()).collect();
    assert!(
        rules.iter().all(|&r| r == "workflow-doc-sync"),
        "unexpected rules: {bad_findings:?}"
    );
    assert!(
        bad_findings.iter().all(|f| f.line == 5),
        "only the Pull requests line should fail, got: {bad_findings:?}"
    );
    for expected in [
        "packaging-validate",
        "flutter-desktop",
        "codeql",
        "mutation testing",
    ] {
        assert!(
            bad_findings
                .iter()
                .any(|f| f.message.to_ascii_lowercase().contains(expected)),
            "expected workflow-doc-sync finding for `{expected}`, got: {bad_findings:?}"
        );
    }

    // Positive case: PR tier lists only PR jobs; main/nightly tiers list non-PR jobs.
    crate::io_util::write_string(
        &root.join("docs/CI_AND_RELEASE.md"),
        concat!(
            "# CI\n\n",
            "## CI Tiers\n\n",
            "1. **Pull requests (fast Linux gates)**: `guard-and-lint` and `workflow-security`.\n",
            "2. **Push to `main`**: `ci.yml` adds `packaging-validate` and `codeql.yml` runs CodeQL.\n",
            "3. **Nightly schedule**: adds `flutter-desktop` and Mutation Testing.\n",
        ),
    )?;

    let mut ok_findings = Vec::new();
    crate::workflow_checks::check_workflow_doc_sync(&root, &mut ok_findings);
    let _cleanup = std::fs::remove_dir_all(&root);
    assert!(
        ok_findings.is_empty(),
        "expected clean docs/CI_AND_RELEASE.md to pass workflow-doc-sync, got: {ok_findings:?}"
    );
    assert!(!crate::workflow_checks::expr_allows_pull_request(
        "${{ github.event_name == 'push' }}"
    ));
    assert!(!crate::workflow_checks::expr_allows_pull_request(
        "'refs/heads/main' == github.ref"
    ));
    assert!(!crate::workflow_checks::expr_allows_pull_request(
        "!(github.event_name == 'pull_request')"
    ));
    assert!(!crate::workflow_checks::expr_allows_pull_request(
        "github.event_name == 'schedule'"
    ));
    assert!(crate::workflow_checks::expr_allows_pull_request(
        "${{ github.event_name == 'pull_request' || github.event_name == 'push' }}"
    ));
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
        &root.join("docs/CI_AND_RELEASE.md"),
        "# CI\n\n## CI Tiers\n\n1. Automation: `my-ci.yml` only.\n",
    )?;
    let mut bad_findings = Vec::new();
    crate::workflow_checks::check_workflow_doc_sync(&root, &mut bad_findings);
    assert_eq!(bad_findings.len(), 2, "got: {bad_findings:?}");
    assert!(bad_findings.iter().all(|f| f.rule == "workflow-doc-sync"));
    assert!(bad_findings.iter().any(|f| f.message.contains("ci.yml")));
    assert!(
        bad_findings
            .iter()
            .any(|f| f.message.contains("publish-demo-assets.yml"))
    );

    // Positive case: both workflows documented in docs/CI_AND_RELEASE.md.
    crate::io_util::write_string(
        &root.join("docs/CI_AND_RELEASE.md"),
        "# CI\n\n## CI Tiers\n\n1. Automation: `.github/workflows/ci.yml` and `publish-demo-assets.yml`.\n",
    )?;
    let mut ok_findings = Vec::new();
    crate::workflow_checks::check_workflow_doc_sync(&root, &mut ok_findings);
    let _cleanup = std::fs::remove_dir_all(&root);
    assert!(
        ok_findings.is_empty(),
        "expected documented workflows to pass, got: {ok_findings:?}"
    );
    Ok(())
}

fn count_prod_sloc(src: &str) -> usize {
    let mut in_block_comment = false;
    let mut count = 0;
    for line in src.lines() {
        let trimmed = line.trim();
        if in_block_comment {
            if let Some(idx) = trimmed.find("*/") {
                in_block_comment = false;
                let rest = trimmed.get(idx + 2..).unwrap_or("").trim();
                if !rest.is_empty() && !rest.starts_with("//") {
                    count += 1;
                }
            }
            continue;
        }
        if trimmed.is_empty() || trimmed.starts_with("//") {
            continue;
        }
        if trimmed.starts_with("/*") {
            if !trimmed.contains("*/") {
                in_block_comment = true;
            }
            continue;
        }
        count += 1;
    }
    count
}

#[test]
fn bistre_tool_prod_files_stay_within_sloc_budget() -> Result<(), String> {
    const MAX_PROD_SLOC: usize = 450;
    const MIN_PROD_SLOC: usize = 30;

    let src_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut checked = std::collections::BTreeSet::new();
    for path in crate::io_util::collect_files(&src_root) {
        if path
            .extension()
            .is_none_or(|ext| !ext.eq_ignore_ascii_case("rs"))
        {
            continue;
        }
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        let rel = path
            .strip_prefix(&src_root)
            .map_err(|err| format!("failed to strip prefix {}: {err}", path.display()))?
            .to_string_lossy()
            .replace('\\', "/");
        if name == "tests.rs" || name.ends_with("_tests.rs") || rel.starts_with("tests/") {
            continue;
        }
        let src = std::fs::read_to_string(&path)
            .map_err(|err| format!("failed to read {}: {err}", path.display()))?;
        let sloc = count_prod_sloc(&src);
        assert!(
            sloc <= MAX_PROD_SLOC,
            "tools/bistre-tool/src/{rel} has {sloc} prod SLOC (budget <= {MAX_PROD_SLOC})"
        );
        if name != "mod.rs" {
            assert!(
                sloc >= MIN_PROD_SLOC,
                "tools/bistre-tool/src/{rel} has {sloc} prod SLOC (no <{MIN_PROD_SLOC}-SLOC splinters)"
            );
        }
        checked.insert(rel);
    }

    assert!(
        checked.len() >= 25,
        "expected at least 25 production files under tools/bistre-tool/src/, found {}",
        checked.len()
    );
    for required in [
        "doc_checks/mod.rs",
        "doc_checks/links.rs",
        "doc_checks/refs.rs",
        "doc_checks/minimal_markdown.rs",
        "doc_checks/parity.rs",
    ] {
        assert!(
            checked.contains(required),
            "expected {required} to be checked by SLOC guard"
        );
    }
    Ok(())
}

#[test]
fn readme_toolchain_parity_flags_mismatched_rust_flutter_and_ndk() -> Result<(), String> {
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
    crate::version_surfaces::check_readme_toolchain_parity(&root, &mut clean);
    assert!(clean.is_empty(), "expected clean parity, got: {clean:?}");

    crate::io_util::write_string(
        &root.join("README.md"),
        "Prerequisites: Rust `1.99.0`, Flutter `3.49.0`, Android NDK `29.0.0`.\n",
    )?;
    let mut drifted = Vec::new();
    crate::version_surfaces::check_readme_toolchain_parity(&root, &mut drifted);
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
fn showcase_asset_freshness_verifies_publish_workflow_and_doc_references() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_showcase_freshness_test")?;
    std::fs::create_dir_all(root.join(".github/workflows")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;

    let good_wf = concat!(
        "name: Publish Demo Assets\n",
        "on:\n",
        "  push:\n",
        "    branches: [\"main\"]\n",
        "    paths:\n",
        "      - \"apps/bistre_app/lib/**\"\n",
        "jobs:\n",
        "  publish:\n",
        "    steps:\n",
        "      - run: flutter test test/demo_capture.dart\n",
        "      - run: python3 tools/assemble_demo_mp4.py --all\n",
        "      - run: echo bistre-demo-desktop.png bistre-demo-mobile.png bistre-demo-60fps.mp4 bistre-demo-mobile-60fps.mp4 refs/heads/assets\n",
    );
    crate::io_util::write_string(
        &root.join(".github/workflows/publish-demo-assets.yml"),
        good_wf,
    )?;
    crate::io_util::write_string(
        &root.join("docs/UI_DESIGN.md"),
        "Refreshed on main by `.github/workflows/publish-demo-assets.yml`.\n",
    )?;
    crate::io_util::write_string(
        &root.join("docs/CI_AND_RELEASE.md"),
        "Automation: `publish-demo-assets.yml` refreshes showcase assets.\n",
    )?;
    crate::io_util::write_string(
        &root.join("CONTRIBUTING.md"),
        "Showcase assets refresh via `.github/workflows/publish-demo-assets.yml`.\n",
    )?;

    let mut clean = Vec::new();
    crate::workflow_checks::check_showcase_asset_freshness(&root, &mut clean);
    assert!(
        clean.is_empty(),
        "expected wired showcase workflow and docs to pass, got: {clean:?}"
    );

    crate::io_util::write_string(
        &root.join(".github/workflows/publish-demo-assets.yml"),
        "name: Publish Demo Assets\non:\n  workflow_dispatch:\n",
    )?;
    crate::io_util::write_string(&root.join("docs/UI_DESIGN.md"), "# UI Design\nNo ref.\n")?;
    let mut bad = Vec::new();
    crate::workflow_checks::check_showcase_asset_freshness(&root, &mut bad);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        bad.iter().any(|f| {
            f.rule == "showcase-asset-freshness"
                && f.file == ".github/workflows/publish-demo-assets.yml"
                && f.message.contains("`push` trigger")
        }),
        "expected missing push trigger finding: {bad:?}"
    );
    assert!(
        bad.iter().any(|f| {
            f.rule == "showcase-asset-freshness"
                && f.file == "docs/UI_DESIGN.md"
                && f.message.contains("publish-demo-assets.yml")
        }),
        "expected missing doc reference finding: {bad:?}"
    );
    Ok(())
}

#[test]
fn bistre_lints_registry_sync_passes_on_current_repo_and_catches_drift() -> Result<(), String> {
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut repo_findings = Vec::new();
    crate::lints_registry_checks::check_bistre_lints_registry_sync(&repo_root, &mut repo_findings);
    assert!(
        repo_findings.is_empty(),
        "expected current repo bistre_lints registry to match analysis_options.yaml: {repo_findings:?}"
    );

    let root = crate::io_util::create_scratch_dir("bistre_lints_registry_sync")?;
    crate::io_util::write_string(
        &root.join("tools/bistre_lints/lib/main.dart"),
        concat!(
            "void register(PluginRegistry registry) {\n",
            "  registry.registerLintRule(AlphaRule());\n",
            "  registry.registerLintRule(BetaRule());\n",
            "  registry.registerLintRule(GammaRule());\n",
            "}\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("tools/bistre_lints/lib/src/rules.dart"),
        concat!(
            "class AlphaRule extends AnalysisRule {\n",
            "  static const LintCode code = LintCode('bistre_alpha', 'msg');\n",
            "}\n",
            "class BetaRule extends AnalysisRule {\n",
            "  static const LintCode code = LintCode(name: 'bistre_beta', 'msg');\n",
            "}\n",
            "class GammaRule extends AnalysisRule {\n",
            "  static const LintCode code = LintCode('bistre_gamma', 'msg');\n",
            "}\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("analysis_options.yaml"),
        concat!(
            "plugins:\n",
            "  bistre_lints:\n",
            "    path: tools/bistre_lints\n",
            "    diagnostics:\n",
            "      bistre_alpha: true\n",
            "      bistre_beta: false\n",
            "      bistre_stale_unknown: true\n",
        ),
    )?;

    let mut bad = Vec::new();
    crate::lints_registry_checks::check_bistre_lints_registry_sync(&root, &mut bad);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(bad.len(), 3, "expected missing + false + stale: {bad:?}");
    assert!(bad.iter().all(|f| f.rule == "bistre-lints-registry-sync"));
    assert!(
        bad.iter()
            .any(|f| f.message.contains("bistre_gamma") && f.message.contains("missing"))
    );
    assert!(
        bad.iter()
            .any(|f| f.message.contains("bistre_beta") && f.message.contains("false"))
    );
    assert!(
        bad.iter()
            .any(|f| f.message.contains("bistre_stale_unknown") && f.message.contains("unknown"))
    );
    Ok(())
}

#[test]
fn no_scheduled_auto_release_passes_on_current_repo_and_rejects_schedule_block()
-> Result<(), String> {
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut repo_findings = Vec::new();
    crate::workflow_checks::check_no_scheduled_auto_release(&repo_root, &mut repo_findings);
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
        &root.join(".github/workflows/release-tag.yml"),
        "name: Release Tag\non: [workflow_dispatch, schedule]\n",
    )?;

    let mut bad = Vec::new();
    crate::workflow_checks::check_no_scheduled_auto_release(&root, &mut bad);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        bad.iter().all(|f| f.rule == "no-scheduled-auto-release"
            && f.fix_hint.contains("docs/CI_AND_RELEASE.md")),
        "expected actionable docs/CI_AND_RELEASE.md error: {bad:?}"
    );
    assert!(
        !bad.iter()
            .any(|f| f.file == ".github/workflows/release.yml"),
        "comment-only schedule mention must not trigger: {bad:?}"
    );
    assert!(
        bad.iter()
            .any(|f| f.file == ".github/workflows/release-train.yml")
    );
    assert!(
        bad.iter()
            .any(|f| f.file == ".github/workflows/release-tag.yml")
    );
    Ok(())
}

#[test]
fn desktop_self_test_gate_sync_passes_on_current_repo_and_catches_missing_gates()
-> Result<(), String> {
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut repo_findings = Vec::new();
    crate::workflow_checks::check_desktop_self_test_gate_sync(&repo_root, &mut repo_findings);
    assert!(
        repo_findings.is_empty(),
        "expected current repo desktop --self-test gates to pass: {repo_findings:?}"
    );

    let root = crate::io_util::create_scratch_dir("bistre_desktop_self_test_sync")?;
    crate::io_util::write_string(
        &root.join(".github/workflows/ci.yml"),
        concat!(
            "name: CI\n",
            "jobs:\n",
            "  flutter-desktop:\n",
            "    steps:\n",
            "      - run: |\n",
            "          # xvfb-run -a ./bistre_app --self-test\n",
            "          echo skipped\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join(".github/workflows/release.yml"),
        concat!(
            "name: Release\n",
            "jobs:\n",
            "  packaging-smoke-linux:\n",
            "    steps:\n",
            "      - run: echo no smoke\n",
            "  packaging-smoke-windows:\n",
            "    steps:\n",
            "      - run: Start-Process $exe -ArgumentList '--self-test'\n",
        ),
    )?;

    let mut bad = Vec::new();
    crate::workflow_checks::check_desktop_self_test_gate_sync(&root, &mut bad);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(
        bad.len(),
        3,
        "expected missing Linux CI, Windows CI, and Linux release self-test gates: {bad:?}"
    );
    assert!(bad.iter().all(|f| f.rule == "desktop-self-test-gate-sync"
        && f.fix_hint.contains("docs/CI_AND_RELEASE.md")));
    assert!(
        bad.iter()
            .any(|f| f.file == ".github/workflows/ci.yml" && f.message.contains("Linux"))
    );
    assert!(
        bad.iter()
            .any(|f| f.file == ".github/workflows/ci.yml" && f.message.contains("Windows"))
    );
    assert!(bad.iter().any(|f| f.file == ".github/workflows/release.yml"
        && f.message.contains("packaging-smoke-linux")));
    Ok(())
}
