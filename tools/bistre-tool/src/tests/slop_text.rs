//! Text hygiene, anti-slop, Bistre palette, and hardcode/motion guard tests.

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
fn rejects_pretty_json_in_production_crates_allows_tests() {
    let mut findings = Vec::new();
    let bad_prod = "fn encode(v: &u32) -> String {\n    serde_json::to_string_pretty(v).unwrap_or_default()\n}\n";
    crate::text_checks::scan_text_file("crates/bistre-core/src/sample.rs", bad_prod, &mut findings);
    assert!(
        findings.iter().any(|f| f.rule == "no-pretty-json"),
        "expected no-pretty-json finding in production crate source"
    );

    let mut test_findings = Vec::new();
    let in_cfg_test = "fn ok() {}\n#[cfg(test)]\nmod tests {\n    fn t() { let _ = serde_json::to_vec_pretty(&1); }\n}\n";
    crate::text_checks::scan_text_file(
        "crates/bistre-core/src/sample.rs",
        in_cfg_test,
        &mut test_findings,
    );
    assert!(
        test_findings.iter().all(|f| f.rule != "no-pretty-json"),
        "expected #[cfg(test)] block to be allowed"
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
fn text_checks_bans_vague_approximation_phrasing_em_dashes_in_docs() {
    let spaced = ["good", " ", "enough"].concat();
    let hyphenated = ["Good", "-", "Enough"].concat();
    let upper_hyphen = ["GOOD", "-", "ENOUGH"].concat();
    let unicode_hyphen = ["good", "\u{2011}", "enough"].concat();
    let wrapped = ["good", "\n", "enough"].concat();
    let em = '\u{2014}';

    let doc = format!(
        "Clean prose: dark enough, goodness enough, good and exact enough.\n\
         Reject {spaced} heuristics.\n\
         Avoid {hyphenated} defaults and {upper_hyphen} fallbacks.\n\
         No {unicode_hyphen} shortcuts.\n\
         Avoid {wrapped} across lines.\n\
         Never use em dashes {em} in docs.\n"
    );

    for path in [
        "README.md",
        "CONTRIBUTING.md",
        "SOUL.md",
        "AGENTS.md",
        "docs/ARCHITECTURE.md",
        ".agents/skills/plan/SKILL.md",
        ".github/PULL_REQUEST_TEMPLATE.md",
        ".github/PULL_REQUEST_TEMPLATE/feature.md",
    ] {
        let mut findings = Vec::new();
        crate::text_checks::scan_text_file(path, &doc, &mut findings);
        let phrase_lines: Vec<usize> = findings
            .iter()
            .filter(|f| f.rule == "no-buzzword-phrasing")
            .map(|f| f.line)
            .collect();
        assert_eq!(
            phrase_lines,
            vec![2, 3, 3, 4, 5],
            "unexpected no-buzzword-phrasing lines in {path}: {findings:?}"
        );
        assert!(
            findings
                .iter()
                .all(|f| f.rule != "no-buzzword-phrasing" || f.fix_hint.contains("SOUL.md")),
            "expected no-buzzword-phrasing fix hint to point to SOUL.md: {findings:?}"
        );
        assert!(
            findings
                .iter()
                .any(|f| f.rule == "no-em-dash" && f.line == 7 && f.fix_hint.contains("SOUL.md")),
            "expected no-em-dash on line 7 with SOUL.md pointer in {path}: {findings:?}"
        );
    }

    for out_of_scope in [
        "crates/bistre-core/src/lib.rs",
        "apps/bistre_app/lib/main.dart",
    ] {
        let mut findings = Vec::new();
        crate::text_checks::scan_text_file(out_of_scope, &doc, &mut findings);
        assert!(
            !findings.iter().any(|f| f.rule == "no-buzzword-phrasing"),
            "out-of-scope file {out_of_scope} must not trigger no-buzzword-phrasing: {findings:?}"
        );
        assert!(
            findings.iter().any(|f| f.rule == "no-em-dash"),
            "out-of-scope file {out_of_scope} should still check em dashes: {findings:?}"
        );
    }

    let mut self_findings = Vec::new();
    crate::text_checks::scan_text_file(
        "tools/bistre-tool/src/text_checks/mod.rs",
        &doc,
        &mut self_findings,
    );
    crate::text_checks::scan_text_file(
        "tools/bistre-tool/src/tests/slop_text.rs",
        &doc,
        &mut self_findings,
    );
    assert!(
        self_findings.is_empty(),
        "self files must not self-trigger: {self_findings:?}"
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
}

#[test]
fn slop_checks_catches_decorative_emoji_marketing_filler_while() {
    use crate::slop_checks::{scan_l10n_message, scan_slop_file};

    let mut emoji_bad = Vec::new();
    scan_l10n_message(
        "l10n/catalog/en.bistre-l10n.json",
        "welcome.title",
        "Launch \u{1F680}",
        &mut emoji_bad,
    );
    assert!(emoji_bad.iter().any(|f| f.rule == "no-decorative-emoji"));

    let mut filler_bad = Vec::new();
    scan_l10n_message(
        "l10n/catalog/en.bistre-l10n.json",
        "settings.hint",
        "Click here to open settings. This lets you change themes.",
        &mut filler_bad,
    );
    assert!(
        filler_bad
            .iter()
            .any(|f| f.rule == "no-instructional-filler")
    );

    let mut mkt_bad = Vec::new();
    scan_slop_file(
        "docs/EXAMPLE.md",
        "Supercharge your workflow with seamless AI-powered next-gen tools.\n",
        &mut mkt_bad,
    );
    assert!(mkt_bad.iter().any(|f| f.rule == "no-ai-marketing-slop"));

    let mut clean = Vec::new();
    scan_slop_file(
        "apps/bistre_app/lib/features/vault.dart",
        "final tone = FolioTone.elevated;\nfinal status = 'Unlock vault';\n",
        &mut clean,
    );
    scan_l10n_message(
        "l10n/catalog/en.bistre-l10n.json",
        "vault.hint",
        "API keys stay encrypted in your OS keystore.",
        &mut clean,
    );
    assert!(clean.is_empty(), "unexpected findings: {clean:?}");
}

#[test]
fn slop_checks_catches_narration_comments_dead_compat_shims() {
    use crate::slop_checks::scan_slop_file;

    let mut narr_bad = Vec::new();
    scan_slop_file(
        "crates/bistre-core/src/example.rs",
        "// Step 1: Parse the input.\n// Here we open the socket.\n// Helper function to format ids.\n",
        &mut narr_bad,
    );
    assert_eq!(
        narr_bad
            .iter()
            .filter(|f| f.rule == "no-llm-narration-comment")
            .count(),
        3
    );

    let mut compat_bad = Vec::new();
    scan_slop_file(
        "crates/bistre-protocol/src/old.rs",
        concat!(
            "#[deprecated(note = \"use v2\")]\n",
            "pub fn old_fn() {}\n",
            "// Kept for compatibility with v1.\n",
            "// Single-shot unary path (backward-compatible with older clients).\n",
            "/// Preserves backwards-compatibility with v0 payloads.\n",
        ),
        &mut compat_bad,
    );
    assert_eq!(
        compat_bad
            .iter()
            .filter(|f| f.rule == "no-dead-compat-shim")
            .count(),
        4
    );

    let mut good = Vec::new();
    scan_slop_file(
        "crates/bistre-core/src/cfg.rs",
        "// Hold WriterLock only around wipe so Secret Service stalls cannot block daemon.lock.\n/// Opens an isolated in-memory store with WAL enabled for tests.\npub fn new() -> Config { Config }\n",
        &mut good,
    );
    assert!(good.is_empty(), "unexpected findings: {good:?}");
}

#[test]
fn slop_checks_scans_after_early_cfg_test_skips_inline_test_mod() {
    let src = concat!(
        "#[cfg(test)]\n",                                // 1
        "mod tests;\n",                                  // 2
        "#[cfg(all(test, unix))]\n",                     // 3
        "use std::fs;\n",                                // 4
        "// Here we narrate the obvious\n",              // 5
        "#[deprecated]\n",                               // 6
        "pub fn get_name() -> &'static str { \"x\" }\n", // 7
        "#[cfg(test)]\n",                                // 8
        "#[expect(unused)]\n",                           // 9
        "mod inline_tests {\n",                          // 10
        "    // Here we test things\n",                  // 11
        "    #[deprecated]\n",                           // 12
        "    fn get_value() {}\n",                       // 13
        "}\n",                                           // 14
    );
    let mut findings = Vec::new();
    crate::slop_checks::scan_slop_file("crates/bistre-core/src/sample.rs", src, &mut findings);

    let narration: Vec<usize> = findings
        .iter()
        .filter(|f| f.rule == "no-llm-narration-comment")
        .map(|f| f.line)
        .collect();
    let compat: Vec<usize> = findings
        .iter()
        .filter(|f| f.rule == "no-dead-compat-shim")
        .map(|f| f.line)
        .collect();
    assert_eq!(narration, vec![5], "got: {findings:?}");
    assert_eq!(compat, vec![6], "got: {findings:?}");
}

#[test]
fn text_checks_pretty_json_scans_after_early_cfg_test_skips() {
    let src = concat!(
        "#[cfg(test)]\n",                                            // 1
        "mod tests;\n",                                              // 2
        "#[cfg(all(test, unix))]\n",                                 // 3
        "fn helper() {}\n",                                          // 4
        "pub fn encode(v: &u32) -> String {\n",                      // 5
        "    serde_json::to_string_pretty(v).unwrap_or_default()\n", // 6
        "}\n",                                                       // 7
        "#[cfg(all(test, unix))]\n",                                 // 8
        "mod inline_tests {\n",                                      // 9
        "    fn t() { let _ = serde_json::to_vec_pretty(&1); }\n",   // 10
        "}\n",                                                       // 11
    );
    let mut findings = Vec::new();
    crate::text_checks::scan_text_file("crates/bistre-core/src/sample.rs", src, &mut findings);
    let pretty_lines: Vec<usize> = findings
        .iter()
        .filter(|f| f.rule == "no-pretty-json")
        .map(|f| f.line)
        .collect();
    assert_eq!(pretty_lines, vec![6], "got: {findings:?}");
}

#[test]
fn bistre_palette_critical_red_allows_canonical_palettes_rejects() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_palette_critical_red_test")?;
    std::fs::create_dir_all(root.join("docs/tokens")).map_err(|e| e.to_string())?;

    let clean_json = r##"{
      "schema_version": 1,
      "presets": {
        "day": {
          "bg_canvas": "#FAF8F5",
          "accent_wax": "#8E291A",
          "accent_brass": "#75480E",
          "status_err": "#DC2626"
        }
      }
    }"##;
    crate::io_util::write_string(&root.join("docs/tokens/sepia_palettes.json"), clean_json)?;

    let mut clean = Vec::new();
    crate::color_checks::check_bistre_palette_colors(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut clean,
    );
    assert!(
        clean.is_empty(),
        "canonical archival wax and exempt status_err must pass: {clean:?}"
    );

    let bad_json = r##"{
      "schema_version": 1,
      "presets": {
        "day": {
          "accent_wax": "#EF4444",
          "status_err": "#DC2626"
        }
      }
    }"##;
    crate::io_util::write_string(&root.join("docs/tokens/sepia_palettes.json"), bad_json)?;

    let mut bad = Vec::new();
    crate::color_checks::check_bistre_palette_colors(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut bad,
    );
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(bad.len(), 1, "expected 1 aggressive-red finding: {bad:?}");
    assert!(bad.iter().all(|f| f.rule == "bistre-palette-critical-red"));
    assert!(bad.iter().any(|f| f.message.contains("day.accent_wax")));
    Ok(())
}

#[test]
fn slop_checks_catches_soul_buzzwords_prod_rust_dart_comments_ui() {
    use crate::slop_checks::scan_slop_file;

    let rust_src = concat!(
        "//! Breakthrough engine module.\n",
        "/// Bespoke parser with craftsmanship.\n",
        "// Me-too fallback with editorial polish.\n",
        "/* Soulful world-class framing */\n",
        "pub fn run() { /* cutting-edge next-gen game-changer */ }\n",
        "pub fn mood() {} // elevate delight seamless\n",
    );
    let mut rust_findings = Vec::new();
    scan_slop_file(
        "crates/bistre-protocol/src/sample.rs",
        rust_src,
        &mut rust_findings,
    );
    let rust_lines: Vec<usize> = rust_findings
        .iter()
        .filter(|f| f.rule == "no-buzzword-comment")
        .map(|f| f.line)
        .collect();
    assert_eq!(
        rust_lines,
        vec![1, 2, 3, 4, 5, 6],
        "findings: {rust_findings:?}"
    );
    assert!(
        rust_findings
            .iter()
            .filter(|f| f.rule == "no-buzzword-comment")
            .all(|f| f.fix_hint.contains("SOUL.md")),
        "expected SOUL.md pointer: {rust_findings:?}"
    );

    let dart_src = concat!(
        "/// Editorial header bar.\n",
        "// Bespoke icon tint.\n",
        "const labelA = 'World-class editor';\n",
        "const labelB = \"Seamless polish for users\";\n",
        "/* Cutting-edge layout */\n",
    );
    let mut dart_findings = Vec::new();
    scan_slop_file(
        "apps/bistre_app/lib/sample.dart",
        dart_src,
        &mut dart_findings,
    );
    let dart_lines: Vec<usize> = dart_findings
        .iter()
        .filter(|f| f.rule == "no-buzzword-comment")
        .map(|f| f.line)
        .collect();
    assert_eq!(
        dart_lines,
        vec![1, 2, 3, 4, 5],
        "findings: {dart_findings:?}"
    );
}

#[test]
fn slop_checks_allows_binary_terms_tests_technical_identifiers() {
    use crate::slop_checks::scan_slop_file;

    let rust_ok = concat!(
        "/// Validates MAGIC header, magic bytes, and even parity bit.\n",
        "pub const MAGIC: [u8; 4] = *b\"BSTR\";\n",
        "pub const URL: &str = \"https://example.com/editorial/bespoke\";\n",
        "pub const QUOTE: char = '\"';\n",
        "#[cfg(test)]\n",
        "mod tests {\n",
        "    // Editorial bespoke breakthrough test comment.\n",
        "}\n",
    );
    let mut rust_clean = Vec::new();
    scan_slop_file(
        "crates/bistre-protocol/src/frame.rs",
        rust_ok,
        &mut rust_clean,
    );
    scan_slop_file(
        "crates/bistre-protocol/tests/frame_test.rs",
        "// Editorial bespoke test file.\n",
        &mut rust_clean,
    );
    assert!(
        !rust_clean.iter().any(|f| f.rule == "no-buzzword-comment"),
        "legitimate binary comments, URLs, and tests must not trigger: {rust_clean:?}"
    );

    let dart_ok = concat!(
        "/// Renders a 1 px hairline border with elevated surface tone.\n",
        "final tone = FolioTone.elevated;\n",
        "final density = FolioEmptyStateDensity.editorial;\n",
        "const label = 'API keys stay encrypted in your OS keystore.';\n",
    );
    let mut dart_clean = Vec::new();
    scan_slop_file("apps/bistre_app/lib/sample.dart", dart_ok, &mut dart_clean);
    assert!(
        !dart_clean.iter().any(|f| f.rule == "no-buzzword-comment"),
        "technical Dart identifiers and clean comments must not trigger: {dart_clean:?}"
    );
}

#[test]
fn rust_ast_hardcode_guards_flag_extra_presets_canned_templates() {
    let bad_rust = concat!(
        "const EXTRA: &str = \"https://api.deepseek.com/v1\";\n",
        "const STARTER_PROMPTS: &[&str] = &[\"Write code\"];\n",
        "const USER_FIELD: &str = \"title_prompt_template\";\n",
        "#[cfg(test)]\n",
        "mod tests {\n",
        "    const TEST_URL: &str = \"http://127.0.0.1:11434/v1\";\n",
        "    const CANNED_PROMPTS: &[&str] = &[\"ok in test\"];\n",
        "}\n",
    );
    let rust_findings = super::lint_one("crates/bistre-core/src/example.rs", bad_rust);
    assert_eq!(
        rust_findings.len(),
        2,
        "unexpected rust findings: {rust_findings:?}"
    );
    assert!(
        rust_findings
            .iter()
            .any(|f| f.rule == "no-extra-provider-presets")
    );
    assert!(
        rust_findings
            .iter()
            .any(|f| f.rule == "no-canned-prompt-templates")
    );

    let good_rust = concat!(
        "const BUILTIN: &[&str] = &[\n",
        "    \"https://openrouter.ai/api/v1\",\n",
        "    \"https://api.openai.com/v1\",\n",
        "    \"https://api.anthropic.com/v1\",\n",
        "    \"https://generativelanguage.googleapis.com/v1beta\",\n",
        "];\n",
        "pub struct Settings { pub title_prompt_template: String }\n",
    );
    let clean = super::lint_one("crates/bistre-core/src/clean.rs", good_rust);
    assert!(
        clean.is_empty(),
        "4 built-in providers and title_prompt_template must pass: {clean:?}"
    );

    let allowlisted = super::lint_one(
        "crates/bistre-protocol/src/presets.rs",
        "const LEGACY: &str = \"https://api.deepseek.com/v1\";\n",
    );
    assert!(
        allowlisted.is_empty(),
        "preset baseline allowlisted files must pass: {allowlisted:?}"
    );
}

#[test]
fn all_static_regexes_compile_cleanly() {
    assert!(crate::text_checks::BANNED_PHRASING_RE.is_ok());
    assert!(crate::slop_checks::AI_MARKETING_RE.is_ok());
    assert!(crate::slop_checks::INSTRUCTIONAL_FILLER_RE.is_ok());
    assert!(crate::slop_checks::LLM_NARRATION_RE.is_ok());
    assert!(crate::slop_checks::DEAD_COMPAT_COMMENT_RE.is_ok());
    assert!(crate::slop_checks::CODE_BUZZWORD_RE.is_ok());
    assert!(crate::naming_checks::WAVE_LABEL_RE.is_ok());
    assert!(crate::naming_checks::WAVE_IDENT_RE.is_ok());
    assert!(crate::naming_checks::PR_REF_RE.is_ok());
    assert!(crate::naming_checks::FILE_PR_REF_RE.is_ok());
    assert!(crate::naming_checks::DART_AND_RE.is_ok());
    assert!(crate::naming_checks::PY_TEST_RE.is_ok());
    assert!(crate::naming_checks::DART_TEST_CALL_RE.is_ok());
    assert!(crate::doc_checks::hygiene::TEMPORAL_LABEL_RE.is_ok());
    assert!(crate::doc_checks::hygiene::TECHNICAL_WRITING_BANNED_RE.is_ok());
    assert!(crate::doc_checks::hygiene::RUST_TOOLCHAIN_CHANNEL_RE.is_ok());
    assert!(crate::lints_registry_checks::REGISTER_RE.is_ok());
    assert!(crate::lints_registry_checks::CLASS_RE.is_ok());
    assert!(crate::lints_registry_checks::LINT_CODE_RE.is_ok());
    assert!(crate::perf::report::PROBE_KV_RE.is_ok());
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
        "AUDITED_BLOCK_IN_PLACE_FILES",
        "AUDITED_PROTOCOL_PARSE_TYPES",
        "SELF_FILES",
        "AUDITED_ESCAPED_EM_DASH_FILES",
        "PRESETS_BASELINE_ALLOWLIST",
        "GUARDED_HOT_PATH_PREFIXES",
        "GUARDED_HOT_PATH_FILES",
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
fn stale_guard_allowlist_reports_missing_dirs_with_fix_hint() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("stale_guard_allowlist_dirs_test")?;
    std::fs::create_dir_all(root.join("crates/demo/src/live_dir")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("crates/demo/src/not_a_dir.rs"), "// file\n")?;

    let mut findings = Vec::new();
    crate::check_allowlist_dirs(
        &root,
        "tools/bistre-tool/src/json_dom_checks.rs",
        "GUARDED_HOT_PATH_PREFIXES",
        [
            "crates/demo/src/live_dir/",
            "crates/demo/src/missing_dir/",
            "crates/demo/src/missing_dir/",
            "crates/demo/src/not_a_dir.rs",
        ],
        &mut findings,
    );
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(
        findings.len(),
        2,
        "expected 2 deduplicated findings (missing dir + file masquerading as dir): {findings:?}"
    );
    for expected_path in [
        "crates/demo/src/missing_dir/",
        "crates/demo/src/not_a_dir.rs",
    ] {
        assert!(
            findings.iter().any(|f| {
                f.rule == "stale-guard-allowlist"
                    && f.file == "tools/bistre-tool/src/json_dom_checks.rs"
                    && f.message.contains("GUARDED_HOT_PATH_PREFIXES")
                    && f.message.contains(expected_path)
                    && f.fix_hint.contains("GUARDED_HOT_PATH_PREFIXES")
                    && f.fix_hint
                        .contains("tools/bistre-tool/src/json_dom_checks.rs")
            }),
            "expected stale-guard-allowlist finding for `{expected_path}`: {findings:?}"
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
