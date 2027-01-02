//! Text hygiene, preset-allowlist, static-regex, and Android FFI isolation tests.

#[test]
fn text_chk_hit_em_dash_secret() {
    let em = '\u{2014}';
    let fake_key = format!(
        "const KEY = \"{}{}\";",
        ["sk-", "proj-"].concat(),
        "a".repeat(24)
    );
    let src = format!("// Note {em} avoid em dash\n{fake_key}\n");
    let mut findings = Vec::new();
    crate::text_checks::scan_text_file("crates/bistre-core/src/sample.rs", &src, &mut findings);
    assert!(
        findings.iter().any(|f| f.rule == "no-em-dash"),
        "expected no-em-dash finding: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| f.rule == "secret-leak"),
        "expected secret-leak finding: {findings:?}"
    );
}

#[test]
fn text_chk_scans_bridge_dart_files() {
    let em = '\u{2014}';
    let fake_key = format!(
        "const token = '{}{}';",
        ["sk-", "proj-"].concat(),
        "b".repeat(24)
    );
    let src = format!("// Bridge comment {em} forbidden\n{fake_key}\n");
    let mut findings = Vec::new();
    crate::text_checks::scan_text_file("apps/bistre_app/lib/bridge/api.dart", &src, &mut findings);
    assert!(
        findings
            .iter()
            .any(|f| f.file == "apps/bistre_app/lib/bridge/api.dart" && f.rule == "no-em-dash"),
        "expected no-em-dash finding in bridge/api.dart, got: {findings:?}"
    );
    assert!(
        findings
            .iter()
            .any(|f| f.file == "apps/bistre_app/lib/bridge/api.dart" && f.rule == "secret-leak"),
        "expected secret-leak finding in bridge/api.dart, got: {findings:?}"
    );
}

#[test]
fn no_em_dash_flags_escaped_u2014() {
    let escaped_json = ["{ \"msg\": \"Hello ", "\\u", "2014 world\" }\n"].concat();
    let mut findings = Vec::new();
    crate::text_checks::scan_text_file(
        "l10n/catalog/en.bistre-l10n.json",
        &escaped_json,
        &mut findings,
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "no-em-dash" && f.line == 1),
        "expected escaped U+2014 in l10n catalog to fail no-em-dash: {findings:?}"
    );

    let escaped_dart = ["const s = 'Hello ", "\\u", "2014 world';\n"].concat();
    findings.clear();
    crate::text_checks::scan_text_file(
        "apps/bistre_app/lib/features/chat/sample.dart",
        &escaped_dart,
        &mut findings,
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "no-em-dash" && f.line == 1),
        "expected escaped U+2014 in Dart UI file to fail no-em-dash: {findings:?}"
    );

    findings.clear();
    crate::text_checks::scan_text_file(
        "apps/bistre_app/lib/features/chat/timeline/activity_timeline_helpers.dart",
        &escaped_dart,
        &mut findings,
    );
    assert!(
        findings.is_empty(),
        "expected audited regex sanitizer file to allow escaped U+2014: {findings:?}"
    );

    let escaped_rust = ["const S: &str = \"Hello ", "\\u{", "2014} world\";\n"].concat();
    findings.clear();
    crate::text_checks::scan_text_file(
        "crates/bistre-protocol/src/sample.rs",
        &escaped_rust,
        &mut findings,
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "no-em-dash" && f.line == 1),
        "expected escaped U+2014 in Rust prod file to fail no-em-dash: {findings:?}"
    );

    let skill_em = format!("# Skill\nBad {} dash.\n", '\u{2014}');
    findings.clear();
    crate::text_checks::scan_text_file(".agents/skills/plan/SKILL.md", &skill_em, &mut findings);
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "no-em-dash" && f.line == 2),
        "expected literal U+2014 in skill to fail no-em-dash: {findings:?}"
    );

    let mut self_findings = Vec::new();
    crate::text_checks::scan_text_file(
        "tools/bistre-tool/src/text_checks/mod.rs",
        &skill_em,
        &mut self_findings,
    );
    crate::text_checks::scan_text_file(
        "tools/bistre-tool/src/tests/slop_text.rs",
        &skill_em,
        &mut self_findings,
    );
    assert!(
        self_findings.is_empty(),
        "self files must not self-trigger: {self_findings:?}"
    );
}

#[test]
fn decorative_emoji_flagged_l10n() -> Result<(), String> {
    assert!(crate::i18n::catalog::contains_decorative_emoji(
        "Launch \u{1F680}"
    ));
    assert!(!crate::i18n::catalog::contains_decorative_emoji(
        "API keys stay encrypted in your OS keystore."
    ));

    let root = crate::io_util::create_scratch_dir("bistre_l10n_emoji_test")?;
    crate::io_util::write_string(
        &root.join("l10n/catalog/en.bistre-l10n.json"),
        "{\n  \"locale\": \"en\",\n  \"direction\": \"ltr\",\n  \"entries\": {\n    \"welcome.title\": { \"message\": \"Launch \u{1F680}\" },\n    \"vault.hint\": { \"message\": \"API keys stay encrypted in your OS keystore.\" }\n  }\n}\n",
    )?;
    let idx = crate::WorkspaceIndex::from_dir(&root);
    let findings = crate::i18n::check_i18n_with_index(&idx);
    let _cleanup = std::fs::remove_dir_all(&root);

    let emoji_hits: Vec<&crate::Finding> = findings
        .iter()
        .filter(|f| f.rule == "no-decorative-emoji")
        .collect();
    assert_eq!(emoji_hits.len(), 1, "expected 1 emoji hit: {findings:?}");
    assert!(
        emoji_hits.iter().any(
            |f| f.message.contains("welcome.title") && f.fix_hint.contains("docs/UI_DESIGN.md")
        )
    );
    Ok(())
}

#[test]
fn rust_ast_prov_presets_guard_alw() {
    let bad_rust = concat!(
        "const EXTRA: &str = \"https://api.deepseek.com/v1\";\n",
        "#[cfg(test)]\n",
        "mod tests {\n",
        "    const TEST_URL: &str = \"http://127.0.0.1:11434/v1\";\n",
        "}\n",
    );
    let rust_findings = super::lint_one("crates/bistre-core/src/example.rs", bad_rust);
    assert_eq!(
        rust_findings.len(),
        1,
        "unexpected rust findings: {rust_findings:?}"
    );
    assert!(
        rust_findings
            .iter()
            .any(|f| f.rule == "no-extra-provider-presets")
    );

    let good_rust = concat!(
        "const BUILTIN: &[&str] = &[\n",
        "    \"https://openrouter.ai/api/v1\",\n",
        "    \"https://api.openai.com/v1\",\n",
        "    \"https://api.anthropic.com/v1\",\n",
        "    \"https://generativelanguage.googleapis.com/v1beta\",\n",
        "];\n",
    );
    let clean = super::lint_one("crates/bistre-core/src/clean.rs", good_rust);
    assert!(
        clean.is_empty(),
        "4 built-in providers must pass: {clean:?}"
    );

    let dialect_ok = super::lint_one(
        "crates/bistre-protocol/src/dialect.rs",
        "const LEGACY: &str = \"https://api.deepseek.com/v1\";\n",
    );
    assert!(
        dialect_ok.is_empty(),
        "dialect.rs baseline allowlist must pass: {dialect_ok:?}"
    );

    let retired_presets = super::lint_one(
        "crates/bistre-protocol/src/presets.rs",
        "const LEGACY: &str = \"https://api.deepseek.com/v1\";\n",
    );
    assert!(
        retired_presets
            .iter()
            .any(|f| f.rule == "no-extra-provider-presets"),
        "retired presets.rs path must no longer be allowlisted: {retired_presets:?}"
    );
}

#[test]
fn all_static_regexes_compile() {
    assert!(crate::workflow_checks::SEMVER_RE.is_ok());
    assert!(crate::orphan_checks::c_abi::DART_COMMENT_OR_STR_RE.is_ok());
    assert!(crate::orphan_checks::c_abi::NATIVE_RUNNER_SYM_RE.is_ok());
    assert!(crate::version_surfaces::INNO_VERSION_RE.is_ok());
    assert!(crate::version_surfaces::METAINFO_RELEASE_VER_RE.is_ok());
    assert!(crate::version_surfaces::write::CARGO_LOCK_PKG_RE.is_ok());
    assert!(crate::perf::report::PROBE_KV_RE.is_ok());
    assert!(crate::perf::vm_service::VM_SERVICE_URI_RE.is_ok());
}

#[test]
fn droid_ffi_tree_rej_denied_deps() {
    let clean = concat!(
        "bistre-ffi v3.2.5 [in-process-engine]\n",
        "├── bistre-core v3.2.5 []\n",
        "│   ├── bistre-crypto v3.2.5 [minisign]\n",
        "│   │   ├── cap-std v4.0.3 [default]\n",
        "│   │   └── minisign-verify v0.3.0 []\n",
        "│   └── bistre-ota v3.2.5 []\n",
        "└── tokio v1.45.0 [rt,sync,time]\n",
    );
    assert!(
        crate::text_checks::check_android_ffi_tree(clean).is_ok(),
        "clean Android tree with signed OTA must pass"
    );

    for (snippet, expected) in [
        ("└── bistre-ipc-client v3.2.5 []\n", "bistre-ipc-client"),
        ("└── socket2 v0.5.9 []\n", "socket2"),
        ("└── tokio v1.45.0 [process,rt]\n", "tokio/process"),
        ("└── tokio v1.45.0 [net,rt]\n", "tokio/net"),
        ("└── tokio v1.45.0 [io-util,rt]\n", "tokio/io-util"),
    ] {
        let tree = format!("{clean}{snippet}");
        let err = crate::text_checks::check_android_ffi_tree(&tree)
            .err()
            .unwrap_or_default();
        assert!(
            err.contains(expected),
            "expected Android ffi-isolation error mentioning `{expected}`, got: {err}"
        );
    }
}

#[test]
fn filename_guard_rej_ampersand() {
    for bad in [
        "crates/bistre-core/src/foo&bar.rs",
        "apps/bistre_app/test/idle_reclaim_and_sidebar_perf_test.dart",
        "apps/bistre_app/android/app/src/test/kotlin/SafHardeningAndServiceTest.kt",
        "apps/bistre_app/test/goldens/linux/sheet-asides-and-overlays.png",
        "crates/bistre-core/src/misc.rs",
        "crates/bistre-core/src/schema_v2.rs",
        "crates/bistre-core/src/extremely_long_verbose_redundant_module_name_that_exceeds_limit.rs",
    ] {
        let mut findings = Vec::new();
        crate::text_checks::check_filename(bad, &mut findings);
        assert!(
            !findings.is_empty(),
            "expected filename guard finding for `{bad}`"
        );
    }

    for good in [
        "apps/bistre_app/android/app/src/main/AndroidManifest.xml",
        "apps/bistre_app/lib/features/chat/composer/composer_slash_commands.dart",
        "crates/bistre-daemon/src/daemon_handshake.rs",
        "crates/bistre-protocol/src/stage_handoff.rs",
        "crates/bistre-core/tests/integration/sandbox_confinement_redteam.rs",
        "apps/bistre_app/assets/icons/ui/new_chat.vec",
        "apps/bistre_app/test/goldens/linux/responsive-phone-landscape-kbd.png",
    ] {
        let mut findings = Vec::new();
        crate::text_checks::check_filename(good, &mut findings);
        assert!(
            findings.is_empty(),
            "expected `{good}` to pass filename guard, got: {findings:?}"
        );
    }
}

#[test]
fn int_ver_lock_rej_crept_ver() {
    let mut files = std::collections::BTreeMap::new();
    files.insert(
        "crates/bistre-storage/src/lib.rs".to_owned(),
        "pub const CURRENT_SCHEMA_VERSION: u32 = 2;\n".to_owned(),
    );
    let idx = crate::WorkspaceIndex::from_files_only(
        std::path::Path::new("."),
        files.keys().cloned().collect(),
        files,
    );
    let mut findings = Vec::new();
    crate::text_checks::check_internal_version_locks(&idx, &mut findings);
    assert!(
        findings.iter().any(|f| {
            f.rule == "internal-version-lock"
                && f.file == "crates/bistre-storage/src/lib.rs"
                && f.message.contains("CURRENT_SCHEMA_VERSION")
        }),
        "expected internal-version-lock failure on crept schema version: {findings:?}"
    );
}

#[test]
fn ws_pruner_keeps_newest() -> Result<(), Box<dyn std::error::Error>> {
    struct TempDirGuard(std::path::PathBuf);
    impl Drop for TempDirGuard {
        fn drop(&mut self) {
            if let Err(err) = std::fs::remove_dir_all(&self.0) {
                let _kind = err.kind();
            }
        }
    }
    let guard = TempDirGuard(crate::io_util::create_scratch_dir("bistre_prune_test")?);
    let root = guard.0.as_path();

    // Two incremental dirs for same crate + three Cargo build hash dirs + stale release-ci + demo_frames.
    let inc_old = root.join("target/debug/incremental/bistre_core-aaaa1111bbbb2222");
    let inc_new = root.join("target/debug/incremental/bistre_core-cccc3333dddd4444");
    let bld_1 = root.join("target/debug/build/bistre-core/0000000000000001");
    let bld_2 = root.join("target/debug/build/bistre-core/0000000000000002");
    let bld_3 = root.join("target/debug/build/bistre-core/0000000000000003");
    let rel_ci = root.join("target/release-ci");
    let demo_frames = root.join("apps/bistre_app/build/demo_frames_mobile");
    let older_time = std::time::SystemTime::now()
        .checked_sub(std::time::Duration::from_secs(120))
        .unwrap_or(std::time::SystemTime::UNIX_EPOCH);
    let old_times = std::fs::FileTimes::new().set_modified(older_time);
    for p in [&inc_old, &bld_1, &rel_ci, &demo_frames] {
        std::fs::create_dir_all(p)?;
        let f = std::fs::File::create(p.join("artifact.bin"))?;
        std::io::Write::write_all(&mut &f, &vec![1_u8; 4096])?;
        f.set_times(old_times)?;
    }
    for p in [&inc_new, &bld_2, &bld_3] {
        std::fs::create_dir_all(p)?;
        let f = std::fs::File::create(p.join("artifact.bin"))?;
        std::io::Write::write_all(&mut &f, &vec![2_u8; 2048])?;
    }

    let dry = crate::prune::run_prune(
        root,
        crate::prune::PruneOptions {
            dry_run: true,
            include_temp: false,
        },
    );
    assert_eq!(dry.removed_dirs, 4);
    assert_eq!(dry.reclaimed_bytes, 4 * 4096);
    assert_eq!(
        dry.target_remaining_bytes,
        3 * 2048,
        "dry-run target remaining bytes must exclude non-target reclaimed dirs"
    );
    assert!(
        crate::io_util::path_is_dir(&inc_old),
        "dry-run must not delete directories"
    );

    let live = crate::prune::run_prune(
        root,
        crate::prune::PruneOptions {
            dry_run: false,
            include_temp: false,
        },
    );
    assert_eq!(live.removed_dirs, 4);
    assert!(!crate::io_util::path_is_dir(&inc_old));
    assert!(
        crate::io_util::path_is_dir(&inc_new),
        "newest incremental dir must stay warm"
    );
    assert!(!crate::io_util::path_is_dir(&bld_1));
    assert!(
        crate::io_util::path_is_dir(&bld_2) && crate::io_util::path_is_dir(&bld_3),
        "newest 2 build hashes must stay warm"
    );
    assert!(!crate::io_util::path_is_dir(&rel_ci));
    assert!(!crate::io_util::path_is_dir(&demo_frames));
    Ok(())
}

#[test]
fn fn_name_concise_caps_languages() {
    let mut findings = Vec::new();
    crate::text_checks::fn_name_checks::check_fn_ident(
        "crates/a/src/lib.rs",
        10,
        "this_function_name_is_far_longer_than_forty_chars",
        &mut findings,
    );
    crate::text_checks::fn_name_checks::check_fn_ident(
        "crates/bistre-ffi/src/lib.rs",
        12,
        "Java_dev_bistre_bistre_1app_SafWorkspaceMirror_nativeIsForbiddenSecretPath",
        &mut findings,
    );
    crate::text_checks::fn_name_checks::check_script_fn_names(
        "tools/demo.py",
        "def this_python_function_name_exceeds_forty_chars():\n    pass\n",
        &mut findings,
    );
    crate::text_checks::fn_name_checks::check_script_fn_names(
        "apps/bistre_app/android/DemoTest.kt",
        "override fun detachFromNativeAndReleaseResources() {}\n\
         fun thisKotlinFunctionNameDefinitelyExceedsFortyChars() {}\n",
        &mut findings,
    );
    crate::text_checks::fn_name_checks::check_script_fn_names(
        "apps/bistre_app/windows/runner/demo.cpp",
        "void ThisCppFunctionNameDefinitelyExceedsFortyChars() {\n}\n\
         HRESULT WINAPI MultiLineCppFnNameOverThirtyTwoCh(\n\
             int a,\n\
             int b) {\n}\n",
        &mut findings,
    );
    crate::text_checks::fn_name_checks::check_fn_ident(
        "crates/a/src/lib.rs",
        14,
        "load_and_save",
        &mut findings,
    );
    crate::text_checks::fn_name_checks::check_fn_ident(
        "crates/a/src/lib.rs",
        15,
        "andThen",
        &mut findings,
    );
    crate::text_checks::fn_name_checks::check_fn_ident(
        "crates/a/src/lib.rs",
        16,
        "android_command_handoff_handler",
        &mut findings,
    );
    assert_eq!(findings.len(), 7, "expected 7 violations: {findings:?}");
    assert_eq!(
        findings
            .iter()
            .filter(|f| f.rule == "fn-name-concise")
            .count(),
        5
    );
    assert_eq!(
        findings
            .iter()
            .filter(|f| f.rule == "fn-name-no-bundling")
            .count(),
        2
    );

    let mut dir_findings = Vec::new();
    crate::text_checks::check_filename("crates/foo_and_bar/src/lib.rs", &mut dir_findings);
    assert_eq!(
        dir_findings
            .iter()
            .filter(|f| f.rule == "filename-no-bundling")
            .count(),
        1
    );

    let mut model_findings = Vec::new();
    crate::test_signal_checks::check_dart_test_hardcoded_models(
        "apps/bistre_app/test/sample_test.dart",
        "final pair = ('https://example.com', 'gpt-4o'); // ok\n",
        &mut model_findings,
    );
    assert_eq!(
        model_findings
            .iter()
            .filter(|f| f.rule == "hardcoded-model")
            .count(),
        1,
        "URL `//` inside a string must not hide later commercial model literals"
    );
}

#[test]
fn corrupt_size_baseline_fails() -> Result<(), Box<dyn std::error::Error>> {
    let dir = crate::io_util::create_scratch_dir("bistre_bad_baseline")?;
    let guard_dir = dir.join(".guard");
    std::fs::create_dir_all(&guard_dir)?;
    crate::io_util::write_string(&guard_dir.join("size_baseline.json"), "{not-valid-json")?;
    let res =
        crate::size_check::load_desktop_budgets(&dir, crate::size_check::TargetPlatform::Linux);
    let _cleanup = std::fs::remove_dir_all(&dir);
    assert!(
        res.is_err(),
        "malformed .guard/size_baseline.json must fail closed"
    );
    Ok(())
}
