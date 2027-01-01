//! Text hygiene, preset-allowlist, static-regex, and Android FFI isolation tests.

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
fn android_ffi_tree_rejects_forbidden_deps_and_accepts_clean_tree() {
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
