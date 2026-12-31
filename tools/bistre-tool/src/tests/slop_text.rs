//! Text hygiene, deprecated-shim, preset-allowlist, static-regex, and allowlist-integrity tests.

#[test]
fn text_checks_catches_em_dash_secret_leaks() {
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
fn text_checks_scans_bridge_dart_files_for_em_dash_secrets() {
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
fn no_em_dash_flags_escaped_u2014_l10n_dart_rust_literal_skills() {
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
fn decorative_emoji_flagged_in_l10n_catalogs_and_clean_text_allowed() -> Result<(), String> {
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
fn deprecated_shims_flagged_in_prod_rust_and_dart_only() {
    let rust_src = concat!(
        "#[deprecated(note = \"use v2\")]\n",
        "pub fn old_fn() {}\n",
        "// Kept for backwards compatibility notes in prose are no longer regex-policed.\n",
        "#[cfg(test)]\n",
        "mod tests {\n",
        "    #[deprecated]\n",
        "    fn ok_in_test() {}\n",
        "}\n",
    );
    let rust_findings = super::lint_one("crates/bistre-protocol/src/old.rs", rust_src);
    let rust_compat: Vec<usize> = rust_findings
        .iter()
        .filter(|f| f.rule == "no-dead-compat-shim")
        .map(|f| f.line)
        .collect();
    assert_eq!(rust_compat, vec![1], "got: {rust_findings:?}");

    let dart_src = concat!(
        "@Deprecated('use newWidget')\n",
        "class OldWidget {}\n",
        "@deprecated\n",
        "void oldHelper() {}\n",
        "// Backwards-compatible migration note in comment.\n",
    );
    let mut dart_findings = Vec::new();
    crate::text_checks::scan_text_file(
        "apps/bistre_app/lib/features/old.dart",
        dart_src,
        &mut dart_findings,
    );
    let dart_compat: Vec<usize> = dart_findings
        .iter()
        .filter(|f| f.rule == "no-dead-compat-shim")
        .map(|f| f.line)
        .collect();
    assert_eq!(dart_compat, vec![1, 3], "got: {dart_findings:?}");

    let mut dart_test_findings = Vec::new();
    crate::text_checks::scan_text_file(
        "apps/bistre_app/test/old_test.dart",
        dart_src,
        &mut dart_test_findings,
    );
    assert!(
        dart_test_findings.is_empty(),
        "test dart files must not trigger no-dead-compat-shim: {dart_test_findings:?}"
    );
}

#[test]
fn rust_ast_provider_presets_guard_allows_only_four_builtins_and_dialect() {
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
fn all_static_regexes_compile_cleanly() {
    assert!(crate::doc_checks::hygiene::TEMPORAL_LABEL_RE.is_ok());
    assert!(crate::doc_checks::hygiene::RUST_TOOLCHAIN_CHANNEL_RE.is_ok());
    assert!(crate::doc_checks::hygiene::CI_RUST_VERSION_RE.is_ok());
    assert!(crate::doc_checks::hygiene::CI_FLUTTER_VERSION_RE.is_ok());
    assert!(crate::doc_checks::hygiene::CI_ANDROID_NDK_VERSION_RE.is_ok());
    assert!(crate::doc_checks::hygiene::README_RUST_VERSION_RE.is_ok());
    assert!(crate::doc_checks::hygiene::README_FLUTTER_VERSION_RE.is_ok());
    assert!(crate::doc_checks::hygiene::README_NDK_VERSION_RE.is_ok());
    assert!(crate::workflow_checks::FLUTTER_TEST_FLAG_RE.is_ok());
    assert!(crate::workflow_checks::TAG_TOKEN_RE.is_ok());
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
fn stale_guard_allowlist_passes_on_real_repo() -> Result<(), String> {
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let idx = crate::WorkspaceIndex::load_or_walk(&repo_root)?;
    let mut findings = Vec::new();
    crate::check_stale_guard_allowlists(&idx, &mut findings);
    assert!(
        findings.is_empty(),
        "every static allowlist entry in bistre-tool must exist on disk: {findings:?}"
    );
    Ok(())
}

#[test]
fn stale_guard_allowlist_reports_missing_paths_with_fix_hint() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("stale_guard_allowlist_test")?;
    crate::io_util::write_string(&root.join("crates/demo/src/live.rs"), "// live\n")?;

    let mut findings = Vec::new();
    crate::check_allowlist_paths(
        &root,
        "tools/bistre-tool/src/text_checks/mod.rs",
        "SELF_FILES",
        [
            "crates/demo/src/live.rs",
            "tools/bistre-tool/src/tests.rs",
            "tools/bistre-tool/src/tests.rs",
        ],
        &mut findings,
    );
    assert_eq!(
        findings.len(),
        1,
        "expected 1 deduplicated finding: {findings:?}"
    );
    let Some(first) = findings.first() else {
        let _cleanup = std::fs::remove_dir_all(&root);
        return Err("missing expected stale-guard-allowlist finding".to_owned());
    };
    assert_eq!(first.rule, "stale-guard-allowlist");
    assert_eq!(first.file, "tools/bistre-tool/src/text_checks/mod.rs");
    assert!(
        first.message.contains("SELF_FILES")
            && first.message.contains("tools/bistre-tool/src/tests.rs"),
        "unexpected message: {}",
        first.message
    );
    assert!(
        first.fix_hint.contains("SELF_FILES")
            && first
                .fix_hint
                .contains("tools/bistre-tool/src/text_checks/mod.rs"),
        "expected actionable fix_hint naming list and owner file: {}",
        first.fix_hint
    );

    let mut all_missing = Vec::new();
    crate::check_stale_guard_allowlists(&crate::WorkspaceIndex::from_dir(&root), &mut all_missing);
    let _cleanup = std::fs::remove_dir_all(&root);

    for list_name in [
        "AUDITED_UNSAFE_FILES",
        "AUDITED_PROTOCOL_PARSE_TYPES",
        "PRESETS_BASELINE_ALLOWLIST",
        "SELF_FILES",
        "AUDITED_ESCAPED_EM_DASH_FILES",
        "ALLOWED_JSON_DOM_FILES",
        "AUDITED_WORKING_SET_TRIM_FILE",
        "DEFAULT_DESKTOP_HOST_FILES",
    ] {
        assert!(
            all_missing
                .iter()
                .any(|f| f.rule == "stale-guard-allowlist" && f.message.contains(list_name)),
            "expected stale-guard-allowlist finding for {list_name}: {all_missing:?}"
        );
    }
    Ok(())
}

#[test]
fn stale_guard_allowlist_reports_missing_dart_lint_paths() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("stale_guard_dart_lint_test")?;
    crate::io_util::write_string(&root.join("apps/bistre_app/lib/live.dart"), "// live\n")?;
    crate::io_util::write_string(
        &root.join("tools/bistre_lints/lib/src/example.dart"),
        "// 'apps/bistre_app/lib/comment_only_missing.dart'\n\
         /* 'apps/bistre_app/lib/block_comment_missing.dart' */\n\
         const allowlist = <String>{\n\
           'apps/bistre_app/lib/live.dart',\n\
           'apps/bistre_app/lib/missing_widget.dart',\n\
           \"apps/bistre_app/lib/missing_widget.dart\",\n\
         };\n",
    )?;

    let idx = crate::WorkspaceIndex::from_dir(&root);
    let mut findings = Vec::new();
    crate::check_dart_lint_allowlists(&idx, &mut findings);

    let mut combined_findings = Vec::new();
    crate::check_stale_guard_allowlists(&idx, &mut combined_findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(
        findings.len(),
        1,
        "expected 1 deduplicated Dart lint allowlist finding: {findings:?}"
    );
    let Some(first) = findings.first() else {
        return Err("missing expected stale-guard-allowlist finding".to_owned());
    };
    assert_eq!(first.rule, "stale-guard-allowlist");
    assert_eq!(first.file, "tools/bistre_lints/lib/src/example.dart");
    assert_eq!(first.line, 5);
    assert!(
        first
            .message
            .contains("apps/bistre_app/lib/missing_widget.dart"),
        "unexpected message: {}",
        first.message
    );
    assert!(
        first
            .fix_hint
            .contains("apps/bistre_app/lib/missing_widget.dart")
            && first
                .fix_hint
                .contains("tools/bistre_lints/lib/src/example.dart"),
        "expected actionable fix_hint naming missing path and owner file: {}",
        first.fix_hint
    );
    assert!(
        combined_findings.iter().any(|f| {
            f.rule == "stale-guard-allowlist"
                && f.file == "tools/bistre_lints/lib/src/example.dart"
                && f.message
                    .contains("apps/bistre_app/lib/missing_widget.dart")
        }),
        "expected check_stale_guard_allowlists to include Dart lint finding: {combined_findings:?}"
    );
    Ok(())
}

#[test]
fn stale_guard_allowlist_reports_unused_existing_files() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("stale_guard_unused_hit_test")?;
    crate::io_util::write_string(&root.join("crates/demo/src/live.rs"), "// live\n")?;
    crate::io_util::write_string(&root.join("crates/demo/src/unused.rs"), "// unused\n")?;

    let mut live_hits = std::collections::BTreeSet::new();
    live_hits.insert("crates/demo/src/live.rs".to_owned());

    let mut findings = Vec::new();
    crate::check_allowlist_entries_with_hits(
        &root,
        "tools/bistre-tool/src/lib.rs",
        "AUDITED_UNSAFE_FILES",
        ["crates/demo/src/live.rs", "crates/demo/src/unused.rs"],
        &live_hits,
        &mut findings,
    );
    assert_eq!(findings.len(), 1, "expected 1 unused finding: {findings:?}");
    let hit = findings
        .first()
        .ok_or_else(|| "missing expected unused allowlist finding".to_owned())?;
    assert_eq!(hit.rule, "stale-guard-allowlist");
    assert!(
        hit.message.contains("crates/demo/src/unused.rs")
            && hit.message.contains("did not suppress"),
        "unexpected unused allowlist message: {}",
        hit.message
    );

    // End-to-end check: an allowlisted file exists on disk without any `unsafe` block.
    crate::io_util::write_string(
        &root.join("crates/bistre-ffi/src/lib.rs"),
        "pub fn safe_only() -> i32 { 1 }\n",
    )?;
    let mut full_findings = Vec::new();
    crate::check_stale_guard_allowlists(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut full_findings,
    );
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        full_findings.iter().any(|f| {
            f.rule == "stale-guard-allowlist"
                && f.message.contains("AUDITED_UNSAFE_FILES")
                && f.message.contains("crates/bistre-ffi/src/lib.rs")
                && f.message.contains("did not suppress")
        }),
        "expected full check_stale_guard_allowlists to flag existing file with no rule hits: {full_findings:?}"
    );
    Ok(())
}

#[test]
fn android_ffi_tree_rejects_forbidden_deps_and_accepts_clean_tree() {
    let clean = concat!(
        "bistre-ffi v3.2.5 [in-process-engine]\n",
        "├── bistre-core v3.2.5 []\n",
        "│   └── bistre-crypto v3.2.5 []\n",
        "│       └── cap-std v4.0.3 [default]\n",
        "└── tokio v1.45.0 [rt,sync,time]\n",
    );
    assert!(
        crate::text_checks::check_android_ffi_tree(clean).is_ok(),
        "clean Android tree with cap-std must pass"
    );

    for (snippet, expected) in [
        ("└── minisign-verify v0.2.4 []\n", "minisign-verify"),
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
