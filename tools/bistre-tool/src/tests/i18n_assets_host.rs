//! i18n catalog, Flutter asset/icon, settings parity, and host channel guard tests.

use std::collections::BTreeMap;

#[test]
fn i18n_helpers_parse_phs_dart() {
    assert_eq!(
        crate::i18n::key_to_dart_ident("app.size.bytes"),
        "appSizeBytes"
    );
    assert!(crate::i18n::has_balanced_icu_braces(
        "{count, plural, one {# item} other {# items}}"
    ));
    assert!(!crate::i18n::has_balanced_icu_braces("Broken {brace"));
    let ph = crate::i18n::extract_icu_placeholders(
        "{count, plural, one {{name} item} other {{name} items}}",
    );
    assert!(ph.contains("count") && ph.contains("name") && ph.len() == 2);
}

#[test]
fn i18n_unused_key_chk_direct() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_i18n_unused_test")?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/lib/demo.dart"),
        "final a = L10nKey.appTitle;\nfinal b = 'chat.literal_key';\n",
    )?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/lib/l10n/l10n_keys.g.dart"),
        "enum L10nKey { deadOnlyInGenerated('dead.only_in_generated') }\n",
    )?;
    crate::io_util::write_string(
        &root.join("crates/bistre-protocol/src/lib.rs"),
        concat!(
            "#[cfg(test)]\nmod tests;\n",
            "const PROD_KEY: &str = \"diag.ok\";\n",
            "#[cfg(test)]\nmod inline_tests {\n",
            "    const TEST_ONLY: &str = \"dead.only_in_rust_test\";\n",
            "}\n",
        ),
    )?;

    let en_keys: std::collections::BTreeSet<&str> = [
        "app.title",
        "chat.literal_key",
        "diag.ok",
        "dyn.prefix.item",
        "dead.only_in_generated",
        "dead.only_in_rust_test",
        "dead.unreferenced",
    ]
    .into_iter()
    .collect();

    let idx = crate::WorkspaceIndex::from_dir(&root);
    let mut findings = Vec::new();
    crate::i18n::check_unused_keys_with_prefixes(
        &idx,
        &en_keys,
        &[("dyn.prefix.", "apps/bistre_app/lib/demo.dart")],
        &mut findings,
    );
    let _cleanup = std::fs::remove_dir_all(&root);

    let rules: Vec<&str> = findings.iter().map(|f| f.rule.as_str()).collect();
    assert_eq!(
        rules,
        vec!["i18n-unused-key", "i18n-unused-key", "i18n-unused-key"]
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("`dead.only_in_generated`"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("`dead.only_in_rust_test`"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("`dead.unreferenced`"))
    );
    assert!(!findings.iter().any(|f| f.message.contains("`app.title`")));
    assert!(
        !findings
            .iter()
            .any(|f| f.message.contains("`chat.literal_key`"))
    );
    assert!(!findings.iter().any(|f| f.message.contains("`diag.ok`")));
    assert!(
        !findings
            .iter()
            .any(|f| f.message.contains("`dyn.prefix.item`"))
    );
    Ok(())
}

#[test]
fn i18n_callsite_phs_hit_mismatches() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_i18n_callsite_test")?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/lib/sample.dart"),
        concat!(
            "void demo(dynamic l10n, dynamic tr, int shown, int? attempt) {\n",
            "  // Valid calls\n",
            "  l10n.t(L10nKey.appTitle);\n",
            "  l10n.t(L10nKey.chatContextPercent, {'percent': shown});\n",
            "  l10n.t(\n",
            "    L10nKey.composerPromptsBodyHint,\n",
            "    const {\n",
            "      'topic': 'code',\n",
            "      'style': 'brief',\n",
            "    },\n",
            "  );\n",
            "  tr(\n",
            "    attempt == null ? L10nKey.chatBackoffNotice : L10nKey.chatBackoffNoticeAttempt,\n",
            "    {'duration': '2s', 'attempt': ?attempt},\n",
            "  );\n",
            "  helper('x', L10nKey.toastImageTooLarge, const {'maxMb': 10});\n",
            "  showToast(\n",
            "    L10nKey.toastProviderConnectionOk,\n",
            "    args: <String, Object?>{'durationMs': 42, 'count': 3},\n",
            "  );\n",
            "  // Mismatches\n",
            "  l10n.t(L10nKey.chatContextPercent, {'pct': shown});\n",
            "  l10n.t(L10nKey.chatContextPercent);\n",
            "  l10n.t(L10nKey.composerPromptsBodyHint, {'topic': 'code'});\n",
            "  l10n.t(L10nKey.chatContextPercent, {'percent': shown, 'extra': 1});\n",
            "  l10n.t(L10nKey.appTitle, const {'unused': 1});\n",
            "  l10n.t(L10nKey.appTitle, const {});\n",
            "  helper('y', L10nKey.toastImageTooLarge, {'wrongKey': 10});\n",
            "}\n",
        ),
    )?;

    let en_placeholders = sample_callsite_placeholders();
    let idx = crate::WorkspaceIndex::from_dir(&root);
    let mut findings = Vec::new();
    crate::i18n::check_callsite_placeholders(&idx, &en_placeholders, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        findings
            .iter()
            .all(|f| f.rule == "i18n-callsite-placeholders")
    );
    for (line, needle) in [
        (22, "omits [\"percent\"]"),
        (22, "extra placeholder(s) [\"pct\"]"),
        (23, "omits required placeholder(s)"),
        (24, "omits [\"style\"]"),
        (25, "extra placeholder(s) [\"extra\"]"),
        (26, "zero-placeholder key"),
        (27, "zero-placeholder key"),
        (28, "omits [\"maxMb\"]"),
        (28, "extra placeholder(s) [\"wrongKey\"]"),
    ] {
        assert!(
            findings
                .iter()
                .any(|f| f.line == line && f.message.contains(needle)),
            "missing expected finding at line {line} ({needle}): {findings:?}"
        );
    }
    assert!(findings.iter().all(|f| f.line >= 22));
    Ok(())
}

fn sample_callsite_placeholders() -> BTreeMap<&'static str, std::collections::BTreeSet<String>> {
    let ph = |items: &[&str]| -> std::collections::BTreeSet<String> {
        items.iter().map(|s| (*s).to_owned()).collect()
    };
    BTreeMap::from([
        ("app.title", ph(&[])),
        ("chat.context.percent", ph(&["percent"])),
        ("composer.prompts.body_hint", ph(&["topic", "style"])),
        ("chat.backoff.notice", ph(&["duration"])),
        ("chat.backoff.notice_attempt", ph(&["duration", "attempt"])),
        ("toast.image_too_large", ph(&["maxMb"])),
        ("toast.provider.connection_ok", ph(&["duration", "count"])),
    ])
}

#[test]
fn i18n_codegen_emit_sparse_dynamic() -> Result<(), String> {
    use crate::i18n::catalog::{CatalogEntry, CatalogFile};
    use crate::i18n::codegen::{
        LOCALE_BIN_FLAG_RTL, LOCALE_BIN_MAGIC, LOCALE_BIN_VERSION, encode_locale_bin_gz,
        render_l10n_catalogs_dart, render_l10n_keys_dart, write_latin1_bytes_literal,
    };

    let entry = |msg: &str| CatalogEntry {
        message: msg.to_owned(),
        placeholders: BTreeMap::new(),
    };
    let en = CatalogFile {
        locale: "en".to_owned(),
        direction: "ltr".to_owned(),
        entries: BTreeMap::from([
            ("beta.label".to_owned(), entry("Beta")),
            ("alpha.title".to_owned(), entry("Alpha")),
        ]),
    };
    let ar = CatalogFile {
        locale: "ar".to_owned(),
        direction: "rtl".to_owned(),
        entries: BTreeMap::from([("alpha.title".to_owned(), entry("ألفا"))]),
    };
    let dynamic_keys = std::collections::BTreeSet::from(["alpha.title".to_owned()]);
    let keys_dart = render_l10n_keys_dart(&en, &dynamic_keys);
    assert!(keys_dart.contains("static const L10nKey alphaTitle = L10nKey(0);"));
    assert!(keys_dart.contains("'alpha.title\\x000';"));
    assert!(!keys_dart.contains("'beta.label"));

    let catalogs = BTreeMap::from([("ar".to_owned(), ar), ("en".to_owned(), en)]);
    let en_cat = catalogs.get("en").ok_or("missing en")?;
    let ar_cat = catalogs.get("ar").ok_or("missing ar")?;
    let catalogs_dart = render_l10n_catalogs_dart(&catalogs, en_cat)?;
    let gz_en = encode_locale_bin_gz(en_cat, en_cat)?;
    let mut expected_literal = String::new();
    write_latin1_bytes_literal(&mut expected_literal, &gz_en);
    assert!(catalogs_dart.contains(&expected_literal));
    assert!(!catalogs_dart.contains("ألفا"));

    let gz_ar = encode_locale_bin_gz(ar_cat, en_cat)?;
    assert_eq!(gz_ar, encode_locale_bin_gz(ar_cat, en_cat)?);
    let mut raw = Vec::new();
    std::io::Read::read_to_end(
        &mut flate2::read::GzDecoder::new(gz_ar.as_slice()),
        &mut raw,
    )
    .map_err(|err| format!("gzip decode failed: {err}"))?;
    assert_eq!(raw.get(..4), Some(LOCALE_BIN_MAGIC.as_slice()));
    assert_eq!(raw.get(4), Some(&LOCALE_BIN_VERSION));
    assert_eq!(raw.get(5), Some(&LOCALE_BIN_FLAG_RTL));
    assert_eq!(raw.get(6..10), Some(2_u32.to_le_bytes().as_slice()));

    let root = crate::io_util::create_scratch_dir("bistre_i18n_no_enum_name")?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/lib/sample.dart"),
        "String a(L10nKey key) => key.name;\nString b() => L10nKey.appTitle.name;\nString ok(L10nKey key) => '#${key.index}';\n",
    )?;
    let idx = crate::WorkspaceIndex::from_dir(&root);
    let mut findings = Vec::new();
    crate::i18n::check_callsite_placeholders(&idx, &BTreeMap::new(), &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);
    assert_eq!(
        findings
            .iter()
            .filter(|f| f.rule == "i18n-no-enum-name")
            .count(),
        2
    );
    Ok(())
}

#[test]
fn flutter_assets_guard_ok_ok() -> Result<(), String> {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/bistre-flutter-assets-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ));
    let app = root.join("apps/bistre_app");

    crate::io_util::write_string(
        &app.join("pubspec.yaml"),
        concat!(
            "name: bistre_app\n",
            "flutter:\n",
            "  assets:\n",
            "    - assets/icons/bistre_icon.vec\n",
            "    - assets/icons/ui/\n",
            "    - assets/icons/labs/\n",
            "  fonts:\n",
            "    - family: Inter\n",
        ),
    )?;
    crate::io_util::write_string(
        &app.join("lib/design/primitives/bistre_icons.dart"),
        concat!(
            "enum BistreUiIcon {\n",
            "  send('send'),\n",
            "  close('close');\n",
            "}\n",
            "class LabIconCatalog {\n",
            "  static final List<LabIconEntry> all = List<LabIconEntry>.unmodifiable(\n",
            "    '*openai:OpenAI,claude:Claude'\n",
            "        .split(','),\n",
            "  );\n",
            "}\n",
        ),
    )?;
    crate::io_util::write_string(
        &app.join("lib/features/sidebar/folio_sidebar.dart"),
        "const p = 'assets/icons/bistre_icon.vec';\nconst i = [BistreUiIcon.send, BistreUiIcon.close];\n",
    )?;
    crate::io_util::write_string(&app.join("assets/icons/bistre_icon.vec"), "vec")?;
    crate::io_util::write_string(&app.join("assets/icons/bistre-icon.svg"), "<svg/>")?;
    crate::io_util::write_string(&app.join("assets/icons/ui/send.vec"), "vec")?;
    crate::io_util::write_string(&app.join("assets/icons/ui/close.vec"), "vec")?;
    crate::io_util::write_string(&app.join("assets/icons/labs/openai.vec"), "vec")?;
    crate::io_util::write_string(&app.join("assets/icons/labs/claude.vec"), "vec")?;

    let mut clean_findings = Vec::new();
    crate::asset_checks::check_flutter_assets(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut clean_findings,
    );
    assert!(
        clean_findings.is_empty(),
        "expected zero findings for clean layout, got: {clean_findings:?}"
    );

    // Introduce orphaned .vec files, an unknown subdirectory, and missing pubspec entries.
    crate::io_util::write_string(&app.join("assets/icons/stray.vec"), "vec")?;
    crate::io_util::write_string(&app.join("assets/icons/ui/unused_ui.vec"), "vec")?;
    crate::io_util::write_string(&app.join("assets/icons/labs/unused_lab.vec"), "vec")?;
    crate::io_util::write_string(&app.join("assets/icons/assistants/owl.vec"), "vec")?;
    crate::io_util::write_string(
        &app.join("pubspec.yaml"),
        concat!(
            "name: bistre_app\n",
            "flutter:\n",
            "  assets:\n",
            "    - assets/icons/bistre_icon.vec\n",
            "    - assets/icons/ui/\n",
            "    - assets/icons/labs/\n",
            "    - assets/icons/missing_dir/\n",
            "    - assets/fonts/missing_font.ttf\n",
        ),
    )?;

    let mut dirty_findings = Vec::new();
    crate::asset_checks::check_flutter_assets(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut dirty_findings,
    );
    let _cleanup = std::fs::remove_dir_all(&root);
    assert_eq!(
        dirty_findings.len(),
        6,
        "expected 6 findings, got: {dirty_findings:?}"
    );
    for (rule, needle) in [
        ("flutter-asset-missing", "assets/icons/missing_dir/"),
        ("flutter-asset-missing", "assets/fonts/missing_font.ttf"),
        ("flutter-icon-asset", "assets/icons/stray.vec"),
        ("flutter-icon-asset", "assets/icons/ui/unused_ui.vec"),
        ("flutter-icon-asset", "assets/icons/labs/unused_lab.vec"),
        ("flutter-icon-asset", "assets/icons/assistants"),
    ] {
        assert!(
            dirty_findings
                .iter()
                .any(|f| f.rule == rule && (f.message.contains(needle) || f.file.contains(needle))),
            "missing expected finding ({rule}, {needle}): {dirty_findings:?}"
        );
    }
    Ok(())
}

#[test]
fn flutter_icon_unused_guard_chk() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_unused_icon_test")?;
    let app = root.join("apps/bistre_app");
    let rust_ui = root.join("crates/bistre-protocol/src/settings_ui");
    for rel in [
        "lib/design/primitives",
        "lib/features/shell",
        "test",
        "assets/icons/ui",
        "assets/icons/labs",
    ] {
        std::fs::create_dir_all(app.join(rel)).map_err(|e| e.to_string())?;
    }
    std::fs::create_dir_all(&rust_ui).map_err(|e| e.to_string())?;

    crate::io_util::write_string(
        &app.join("lib/design/primitives/bistre_icons.dart"),
        concat!(
            "enum BistreUiIcon {\n",
            "  pin('pin'),\n",
            "  pinFilled('pin_filled'),\n",
            "  sun('sun'),\n",
            "  helperUsed('helper_used'),\n",
            "  testOnly('test_only'),\n",
            "  commentOnly('comment_only');\n",
            "  bool get mirrorsInRtl => this == pin;\n",
            "}\n",
            "const w = BistreUiIcon.helperUsed;\n",
            "class LabIconCatalog {\n",
            "  static final List<LabIconEntry> all = List<LabIconEntry>.unmodifiable(\n",
            "    '*openai:OpenAI'.split(','),\n",
            "  );\n",
            "}\n",
        ),
    )?;
    for stem in [
        "pin",
        "pin_filled",
        "sun",
        "helper_used",
        "test_only",
        "comment_only",
    ] {
        crate::io_util::write_string(&app.join(format!("assets/icons/ui/{stem}.vec")), "vec")?;
    }
    crate::io_util::write_string(&app.join("assets/icons/labs/openai.vec"), "vec")?;
    crate::io_util::write_string(
        &app.join("lib/features/shell/screen.dart"),
        "const a = BistreUiIcon.pinFilled;\n// BistreUiIcon.commentOnly\n",
    )?;
    crate::io_util::write_string(
        &app.join("test/icons_test.dart"),
        "const t = BistreUiIcon.testOnly;\n",
    )?;
    crate::io_util::write_string(&rust_ui.join("project.rs"), "let _ = Some(\"sun\");\n")?;
    crate::io_util::write_string(
        &rust_ui.join("schema_tests.rs"),
        "let _ = Some(\"test_only\");\n",
    )?;

    let mut findings = Vec::new();
    crate::asset_checks::check_flutter_assets(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut findings,
    );
    let _cleanup = std::fs::remove_dir_all(&root);

    let unused: Vec<&str> = findings
        .iter()
        .filter(|f| f.rule == "flutter-icon-unused")
        .map(|f| f.message.as_str())
        .collect();
    assert_eq!(
        unused.len(),
        3,
        "expected 3 unused icons, got: {findings:?}"
    );
    assert!(unused.iter().any(|m| m.contains("`BistreUiIcon.pin`")));
    assert!(unused.iter().any(|m| m.contains("`BistreUiIcon.testOnly`")));
    assert!(
        unused
            .iter()
            .any(|m| m.contains("`BistreUiIcon.commentOnly`"))
    );
    Ok(())
}

#[test]
fn dead_cfg_field_guard_flags() -> Result<(), String> {
    assert_eq!(crate::settings_checks::snake_to_camel("theme"), "theme");
    assert_eq!(
        crate::settings_checks::snake_to_camel("wallet_daily_ceiling_micros"),
        "walletDailyCeilingMicros"
    );

    let root = crate::io_util::create_scratch_dir("bistre_dead_settings_guard_test")?;
    crate::io_util::write_string(
        &root.join("crates/bistre-protocol/src/settings.rs"),
        concat!(
            "pub struct AppSettings {\n",
            "    pub rust_only_field: String,\n",
            "    pub dart_only_field: bool,\n",
            "    pub dead_legacy_field: String,\n",
            "}\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("crates/bistre-core/src/lib.rs"),
        concat!(
            "pub fn use_setting(s: &AppSettings) -> &str {\n",
            "    // dead_legacy_field in comment must not count\n",
            "    &s.rust_only_field\n",
            "}\n",
            "#[cfg(test)]\n",
            "mod tests {\n",
            "    fn test_only(s: &AppSettings) { let _ = &s.dead_legacy_field; }\n",
            "}\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("crates/bistre-protocol/src/schema_tests.rs"),
        "fn t(s: &AppSettings) { let _ = &s.dead_legacy_field; }\n",
    )?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/lib/bridge/engine_settings_record.dart"),
        "class EngineSettings { final String deadLegacyField; final bool dartOnlyField; }\n",
    )?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/lib/ui/prefs.dart"),
        "// deadLegacyField in comment must not count\nfinal x = settings.dartOnlyField;\n",
    )?;

    let mut findings = Vec::new();
    crate::settings_checks::check_dead_app_settings_fields(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut findings,
    );
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 1, "expected 1 finding, got: {findings:?}");
    let hit = findings
        .first()
        .ok_or_else(|| "missing expected finding".to_owned())?;
    assert_eq!(hit.file, "crates/bistre-protocol/src/settings.rs");
    assert_eq!(hit.line, 4);
    assert_eq!(hit.rule, "dead-settings-field");
    assert!(hit.message.contains("`dead_legacy_field`"));
    assert!(hit.message.contains("`deadLegacyField`"));
    assert!(
        hit.fix_hint.contains("AGENTS.md"),
        "expected dead-settings-field hint to reference AGENTS.md: {hit:?}"
    );
    Ok(())
}

#[test]
fn dead_cfg_field_guard_ign_cfg() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_dead_settings_defaults_test")?;
    crate::io_util::write_string(
        &root.join("crates/bistre-protocol/src/settings.rs"),
        concat!(
            "mod defaults;\n",
            "pub struct AppSettings {\n",
            "    pub live_field: String,\n",
            "    pub dead_default_only_field: bool,\n",
            "}\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("crates/bistre-protocol/src/settings/defaults.rs"),
        concat!(
            "use super::AppSettings;\n",
            "impl Default for AppSettings {\n",
            "    fn default() -> Self {\n",
            "        Self {\n",
            "            live_field: String::new(),\n",
            "            dead_default_only_field: false,\n",
            "        }\n",
            "    }\n",
            "}\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("crates/bistre-core/src/lib.rs"),
        "pub fn use_live(s: &AppSettings) -> &str { &s.live_field }\n",
    )?;

    let mut findings = Vec::new();
    crate::settings_checks::check_dead_app_settings_fields(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut findings,
    );
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 1, "expected 1 finding, got: {findings:?}");
    let hit = findings
        .first()
        .ok_or_else(|| "missing expected finding".to_owned())?;
    assert_eq!(hit.file, "crates/bistre-protocol/src/settings.rs");
    assert_eq!(hit.line, 4);
    assert_eq!(hit.rule, "dead-settings-field");
    assert!(hit.message.contains("`dead_default_only_field`"));
    assert!(hit.message.contains("`deadDefaultOnlyField`"));
    Ok(())
}

#[test]
fn cfg_ui_parity_res_live_anchors() -> Result<(), String> {
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let repo_idx = crate::WorkspaceIndex::load_or_walk(&repo_root)?;
    let mut repo_findings = Vec::new();
    crate::settings_checks::check_settings_ui_parity(&repo_idx, &mut repo_findings);
    assert!(
        repo_findings.is_empty(),
        "expected every real AppSettings ui_key to resolve to a live anchor: {repo_findings:?}"
    );

    let root = crate::io_util::create_scratch_dir("bistre_settings_ui_parity_test")?;
    crate::io_util::write_string(
        &root.join("crates/bistre-protocol/src/settings_ui/project.rs"),
        concat!(
            "fn rows() {\n",
            "    let _m = RowMeta { anchor: \"appearance.theme\" };\n",
            "    let _t = toggle(SettingId::ShowTokenMetrics, \"appearance.show_tokens\", true);\n",
            "}\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/lib/features/settings/shared/settings_search_entries.dart"),
        "const anchors = ['appearance.prose_font'];\n",
    )?;
    crate::io_util::write_string(
        &root.join("crates/bistre-protocol/src/settings.rs"),
        concat!(
            "pub struct AppSettings {\n",
            "    #[setting(ui_key = \"appearance.theme\")]\n",
            "    pub theme: String,\n",
            "    #[setting(ui_key = \"appearance.show_tokens\")]\n",
            "    pub show_tokens: bool,\n",
            "    #[setting(ui_key = \"appearance.prose_font\")]\n",
            "    pub prose_font: String,\n",
            "    #[setting(internal = \"Window geometry persisted automatically\")]\n",
            "    pub window_bounds_json: String,\n",
            "    #[setting(ui_key = \"appearance.nonexistent_anchor\")]\n",
            "    pub bogus_anchor_field: bool,\n",
            "    pub unannotated_field: bool,\n",
            "    #[setting(ui_key = \"\")]\n",
            "    pub empty_ui_key: String,\n",
            "    #[setting(ui_key = \"a.b\", internal = \"conflict\")]\n",
            "    pub both_classified: bool,\n",
            "}\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::settings_checks::check_settings_ui_parity(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut findings,
    );
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 4, "expected 4 findings, got: {findings:?}");
    assert!(findings.iter().all(|f| f.rule == "settings-ui-parity"));
    assert!(findings.iter().all(|f| f.fix_hint.contains("AGENTS.md")));
    for bad in [
        "bogus_anchor_field",
        "unannotated_field",
        "empty_ui_key",
        "both_classified",
    ] {
        assert!(
            findings.iter().any(|f| f.message.contains(bad)),
            "expected finding for `{bad}`, got: {findings:?}"
        );
    }
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("appearance.nonexistent_anchor")),
        "expected unresolved anchor diagnostic, got: {findings:?}"
    );
    for ok in ["theme", "show_tokens", "prose_font", "window_bounds_json"] {
        assert!(
            !findings.iter().any(|f| f.message.contains(ok)),
            "valid field `{ok}` must not fail: {findings:?}"
        );
    }
    Ok(())
}

#[test]
fn icon_refs_scans_early_cfg_test() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_icon_refs_cfg_test")?;
    let app = root.join("apps/bistre_app");
    let rust_ui = root.join("crates/bistre-protocol/src/settings_ui");
    for rel in [
        "lib/design/primitives",
        "assets/icons/ui",
        "assets/icons/labs",
    ] {
        std::fs::create_dir_all(app.join(rel)).map_err(|e| e.to_string())?;
    }
    std::fs::create_dir_all(&rust_ui).map_err(|e| e.to_string())?;

    crate::io_util::write_string(
        &app.join("lib/design/primitives/bistre_icons.dart"),
        concat!(
            "enum BistreUiIcon {\n",
            "  sun('sun'),\n",
            "  testOnly('test_only');\n",
            "}\n",
        ),
    )?;
    for stem in ["sun", "test_only"] {
        crate::io_util::write_string(&app.join(format!("assets/icons/ui/{stem}.vec")), "vec")?;
    }
    crate::io_util::write_string(
        &rust_ui.join("project.rs"),
        concat!(
            "#[cfg(test)]\nmod tests;\n",
            "pub const ICON: &str = \"sun\";\n",
            "#[cfg(test)]\nmod inline_tests {\n",
            "    const TEST_ICON: &str = \"test_only\";\n",
            "}\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::asset_checks::check_flutter_assets(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut findings,
    );
    let _cleanup = std::fs::remove_dir_all(&root);

    let unused: Vec<&str> = findings
        .iter()
        .filter(|f| f.rule == "flutter-icon-unused")
        .map(|f| f.message.as_str())
        .collect();
    assert_eq!(unused.len(), 1, "expected 1 unused icon, got: {findings:?}");
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "flutter-icon-unused" && f.message.contains("BistreUiIcon.testOnly")),
        "expected unused testOnly finding: {findings:?}"
    );
    Ok(())
}

#[test]
fn brand_icon_sync_guard_ok() -> Result<(), String> {
    use sha2::{Digest, Sha256};

    let root = crate::io_util::create_scratch_dir("bistre_brand_icon_sync_test")?;
    let tracked = [
        "apps/bistre_app/assets/icons/bistre-icon.svg",
        "apps/bistre_app/assets/icons/bistre_icon.vec",
        "apps/bistre_app/android/app/src/main/res/mipmap-anydpi-v26/ic_launcher_foreground.xml",
        "apps/bistre_app/linux/assets/bistre.png",
        "apps/bistre_app/windows/runner/resources/app_icon.ico",
    ];
    let mut files_map = BTreeMap::new();
    for rel in tracked {
        crate::io_util::write_string(&root.join(rel), rel)?;
        files_map.insert(rel.to_owned(), hex::encode(Sha256::digest(rel.as_bytes())));
    }
    let manifest = serde_json::json!({ "format": 1, "files": files_map });
    crate::io_util::write_string(
        &root.join(".guard/brand_icon_hashes.json"),
        &serde_json::to_string(&manifest).map_err(|e| e.to_string())?,
    )?;

    let mut clean = Vec::new();
    crate::asset_checks::check_brand_icon_sync(&root, &mut clean);
    assert!(clean.is_empty(), "expected zero drift findings: {clean:?}");

    crate::io_util::write_string(
        &root.join("apps/bistre_app/assets/icons/bistre-icon.svg"),
        "<svg>mutated</svg>",
    )?;
    let mut drifted = Vec::new();
    crate::asset_checks::check_brand_icon_sync(&root, &mut drifted);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(drifted.len(), 1, "expected 1 drift finding: {drifted:?}");
    let hit = drifted
        .first()
        .ok_or_else(|| "missing expected drift finding".to_owned())?;
    assert_eq!(hit.rule, "brand-icon-sync");
    assert_eq!(hit.file, "apps/bistre_app/assets/icons/bistre-icon.svg");
    Ok(())
}

#[test]
fn working_set_purge_guard_flags() {
    let bad_rust = concat!(
        "fn trim() { unsafe { SetProcessWorkingSetSize(h, usize::MAX, usize::MAX); } }\n",
        "fn trim_ex() { unsafe { SetProcessWorkingSetSizeEx(h, 0, 0, 0); } }\n",
        "#[cfg(test)]\n",
        "mod tests {\n",
        "    fn ok_in_test() { let _ = EmptyWorkingSet(0); }\n",
        "}\n",
    );
    let mut rust_findings = Vec::new();
    crate::host_guards::scan_working_set_purge(
        "crates/bistre-ffi/src/lib.rs",
        bad_rust,
        &mut rust_findings,
    );
    assert_eq!(rust_findings.len(), 2, "unexpected: {rust_findings:?}");
    assert!(
        rust_findings
            .iter()
            .all(|f| f.rule == "no-working-set-purge")
    );

    let mut win_findings = Vec::new();
    crate::host_guards::scan_working_set_purge(
        "apps/bistre_app/windows/runner/flutter_window.cpp",
        "// EmptyWorkingSet is banned\nEmptyWorkingSet(GetCurrentProcess());\n",
        &mut win_findings,
    );
    assert_eq!(win_findings.len(), 1, "unexpected: {win_findings:?}");
    assert_eq!(win_findings.first().map(|f| f.line), Some(2));

    let mut linux_findings = Vec::new();
    crate::host_guards::scan_working_set_purge(
        "apps/bistre_app/linux/runner/my_application.cc",
        "fl_engine_notify_low_memory_warning(engine);\n",
        &mut linux_findings,
    );
    assert_eq!(linux_findings.len(), 1, "unexpected: {linux_findings:?}");

    let mut clean_findings = Vec::new();
    crate::host_guards::scan_working_set_purge(
        "crates/bistre-ffi/src/lib_tests.rs",
        "fn test_fn() { SetProcessWorkingSetSize(0, 0, 0); }\n",
        &mut clean_findings,
    );
    crate::host_guards::scan_working_set_purge(
        "apps/bistre_app/windows/runner/host_window_test.cpp",
        "EmptyWorkingSet(GetCurrentProcess());\n",
        &mut clean_findings,
    );
    let mut dispatch_findings = Vec::new();
    crate::host_guards::scan_working_set_purge(
        "apps/bistre_app/windows/runner/host_dispatch.cpp",
        "SetProcessWorkingSetSize(GetCurrentProcess(), static_cast<SIZE_T>(-1), static_cast<SIZE_T>(-1));\n",
        &mut dispatch_findings,
    );
    assert_eq!(
        dispatch_findings.len(),
        1,
        "unexpected: {dispatch_findings:?}"
    );
    crate::host_guards::scan_working_set_purge(
        "apps/bistre_app/linux/runner/my_application.cc",
        "malloc_trim(0);\n",
        &mut clean_findings,
    );
    assert!(
        clean_findings.is_empty(),
        "expected clean pass: {clean_findings:?}"
    );
}

#[test]
fn win_comctl_ordinal_guard_works() {
    let mut bad = Vec::new();
    crate::host_guards::scan_win_comctl_ordinals(
        "apps/bistre_app/windows/runner/win32_window.cpp",
        "// LoadIconMetric in comment is ignored\nLoadIconMetric(inst, id, LIM_LARGE, &icon);\n",
        &mut bad,
    );
    assert_eq!(bad.len(), 1, "unexpected: {bad:?}");
    assert_eq!(
        bad.first().map(|f| f.rule.as_str()),
        Some("win-no-comctl-v6-ordinals")
    );
    assert_eq!(bad.first().map(|f| f.line), Some(2));

    let mut clean = Vec::new();
    crate::host_guards::scan_win_comctl_ordinals(
        "apps/bistre_app/windows/runner/win32_window.cpp",
        "LoadImageW(inst, MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON, 32, 32, LR_DEFAULTCOLOR);\n",
        &mut clean,
    );
    crate::host_guards::scan_win_comctl_ordinals(
        "apps/bistre_app/windows/runner/host_tray_test.cpp",
        "LoadIconMetric(inst, id, LIM_SMALL, &icon);\n",
        &mut clean,
    );
    assert!(clean.is_empty(), "expected clean pass: {clean:?}");
}

fn setup_host_chan_parity_fixture(dir: &std::path::Path) -> Result<std::path::PathBuf, String> {
    let dart_dir = dir.join("apps/bistre_app/lib/platform");
    let win_dir = dir.join("apps/bistre_app/windows/runner");
    let linux_dir = dir.join("apps/bistre_app/linux/runner");
    let kt_dir = dir.join("apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app");
    for d in [&dart_dir, &win_dir, &linux_dir, &kt_dir] {
        std::fs::create_dir_all(d).map_err(|e| e.to_string())?;
    }
    crate::io_util::write_string(
        &dart_dir.join("host_bridge.dart"),
        concat!(
            "const ch = MethodChannel('bistre/desktop_host');\n",
            "Future<void> f() async {\n",
            "  await invokeBool('trimHostMemory');\n",
            "  await invokeBool('setTrayEnabled');\n",
            "  await invokeBool('installUpdate');\n",
            "  await invokeBool('missingEverywhere');\n",
            "}\n",
        ),
    )?;
    crate::io_util::write_string(
        &dart_dir.join("vault_key_host.dart"),
        concat!(
            "Future<void> v() async {\n",
            "  const channel = MethodChannel('dev.bistre.app/vault_key');\n",
            "  await channel.invokeMethod<bool>('obtainDataKey');\n",
            "  await channel.invokeMethod<bool>('missingVaultOp');\n",
            "}\n",
        ),
    )?;
    crate::io_util::write_string(
        &win_dir.join("flutter_window.cpp"),
        "if (method == \"trimHostMemory\") {}\nif (method == \"setTrayEnabled\") {}\n",
    )?;
    crate::io_util::write_string(
        &linux_dir.join("my_application.cc"),
        "if (g_strcmp0(method, \"trimHostMemory\") == 0) {}\n",
    )?;
    crate::io_util::write_string(
        &kt_dir.join("MainActivity.kt"),
        concat!(
            "private const val HOST_CHANNEL = \"bistre/desktop_host\"\n",
            "private const val VAULT_CHANNEL = \"dev.bistre.app/vault_key\"\n",
            "fun reg(m: BinaryMessenger) {\n",
            "  regCh(MethodChannel(m, HOST_CHANNEL)) { call, result ->\n",
            "    when (call.method) {\n",
            "      \"trimHostMemory\" -> result.success(true)\n",
            "      \"installUpdate\" -> result.success(true)\n",
            "      else -> result.notImplemented()\n",
            "    }\n",
            "  }\n",
            "  regCh(MethodChannel(m, VAULT_CHANNEL)) { call, result ->\n",
            "    when (call.method) {\n",
            "      \"obtainDataKey\" -> result.success(null)\n",
            "      else -> result.notImplemented()\n",
            "    }\n",
            "  }\n",
            "}\n",
        ),
    )?;
    Ok(dart_dir)
}

#[test]
fn host_chan_method_parity_find() -> Result<(), String> {
    use crate::host_guards::{HostPlatform, check_host_chan_method_parity};

    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/bistre-channel-parity-test-{}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    let dart_dir = setup_host_chan_parity_fixture(&dir)?;
    let allowlist: &[(&str, &[HostPlatform])] = &[
        ("setTrayEnabled", &[HostPlatform::Windows]),
        ("installUpdate", &[HostPlatform::Android]),
    ];

    let mut findings = Vec::new();
    check_host_chan_method_parity(
        &crate::WorkspaceIndex::from_dir(&dir),
        allowlist,
        &mut findings,
    );
    assert_eq!(findings.len(), 4, "expected 4 missing: {findings:?}");
    assert!(
        findings
            .iter()
            .all(|f| f.rule == "host-channel-method-parity")
    );
    for (method, platform) in [
        ("missingEverywhere", "Windows"),
        ("missingEverywhere", "Linux"),
        ("missingEverywhere", "Android"),
        ("missingVaultOp", "Android"),
    ] {
        assert!(
            findings
                .iter()
                .any(|f| f.message.contains(method) && f.message.contains(platform))
        );
    }

    crate::io_util::write_string(
        &dart_dir.join("host_bridge.dart"),
        "Future<void> f() async { await invokeBool('trimHostMemory'); await invokeBool('setTrayEnabled'); await invokeBool('installUpdate'); }\n",
    )?;
    crate::io_util::write_string(
        &dart_dir.join("vault_key_host.dart"),
        "Future<void> v() async { const c = MethodChannel('dev.bistre.app/vault_key'); await c.invokeMethod<bool>('obtainDataKey'); }\n",
    )?;
    let mut clean = Vec::new();
    check_host_chan_method_parity(
        &crate::WorkspaceIndex::from_dir(&dir),
        allowlist,
        &mut clean,
    );
    assert!(clean.is_empty(), "expected clean parity: {clean:?}");

    let _ = std::fs::remove_dir_all(&dir);
    Ok(())
}

#[test]
fn host_chan_method_parity_find_2() -> Result<(), String> {
    use crate::host_guards::{HostPlatform, check_host_chan_method_parity};

    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/bistre-channel-parity-reverse-test-{}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    let dart_dir = setup_host_chan_parity_fixture(&dir)?;
    crate::io_util::write_string(
        &dart_dir.join("host_bridge.dart"),
        "Future<void> f() async { await invokeBool('trimHostMemory'); await invokeBool('setTrayEnabled'); await invokeBool('installUpdate'); }\n",
    )?;
    crate::io_util::write_string(
        &dart_dir.join("vault_key_host.dart"),
        "Future<void> v() async { const c = MethodChannel('dev.bistre.app/vault_key'); await c.invokeMethod<bool>('obtainDataKey'); }\n",
    )?;
    // Linux runner now also implements `installUpdate`, which the allowlist excludes from Linux.
    crate::io_util::write_string(
        &dir.join("apps/bistre_app/linux/runner/my_application.cc"),
        "if (g_strcmp0(method, \"trimHostMemory\") == 0) {}\nif (g_strcmp0(method, \"installUpdate\") == 0) {}\n",
    )?;

    let allowlist: &[(&str, &[HostPlatform])] = &[
        ("setTrayEnabled", &[HostPlatform::Windows]),
        ("installUpdate", &[HostPlatform::Android]),
        ("staleUnusedMethod", &[HostPlatform::Linux]),
    ];

    let mut findings = Vec::new();
    check_host_chan_method_parity(
        &crate::WorkspaceIndex::from_dir(&dir),
        allowlist,
        &mut findings,
    );
    assert_eq!(
        findings.len(),
        2,
        "expected unused + stale exclusion findings: {findings:?}"
    );
    assert!(
        findings
            .iter()
            .all(|f| f.rule == "host-channel-method-parity")
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("staleUnusedMethod") && f.message.contains("Unused")),
        "expected unused allowlist finding: {findings:?}"
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("installUpdate") && f.message.contains("Linux")),
        "expected stale Linux exclusion finding: {findings:?}"
    );

    let _ = std::fs::remove_dir_all(&dir);
    Ok(())
}

#[test]
fn host_chan_method_parity_scans() -> Result<(), String> {
    use crate::host_guards::{HostPlatform, check_host_chan_method_parity};

    let dir = crate::io_util::create_scratch_dir("bistre_channel_parity_full_lib_test")?;
    let dart_dir = setup_host_chan_parity_fixture(&dir)?;
    crate::io_util::write_string(
        &dart_dir.join("host_bridge.dart"),
        "Future<void> f() async { await invokeBool('trimHostMemory'); await invokeBool('setTrayEnabled'); await invokeBool('installUpdate'); }\n",
    )?;
    // Use null-coalescing MethodChannel binding as in vault_key_host.dart.
    crate::io_util::write_string(
        &dart_dir.join("vault_key_host.dart"),
        "Future<void> v(MethodChannel? ov) async { final channel = ov ?? const MethodChannel('dev.bistre.app/vault_key'); await channel.invokeMethod<bool>('obtainDataKey'); }\n",
    )?;
    // Invoke a MethodChannel from outside apps/bistre_app/lib/platform/.
    crate::io_util::write_string(
        &dir.join("apps/bistre_app/lib/app/bistre_app_bootstrap.dart"),
        "Future<void> boot() async { await const MethodChannel('bistre/desktop_host').invokeMethod<String>('getAppDataDir'); }\n",
    )?;
    // Add dead native handlers on Windows, Linux, and Android.
    crate::io_util::write_string(
        &dir.join("apps/bistre_app/windows/runner/flutter_window.cpp"),
        "if (method == \"trimHostMemory\") {}\nif (method == \"setTrayEnabled\") {}\nif (method == \"deadWinOp\") {}\n",
    )?;
    crate::io_util::write_string(
        &dir.join("apps/bistre_app/linux/runner/my_application.cc"),
        "if (g_strcmp0(method, \"trimHostMemory\") == 0) {}\nif (g_strcmp0(method, \"deadLinuxOp\") == 0) {}\n",
    )?;
    crate::io_util::write_string(
        &dir.join(
            "apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app/MainActivity.kt",
        ),
        concat!(
            "private const val HOST_CHANNEL = \"bistre/desktop_host\"\n",
            "private const val VAULT_CHANNEL = \"dev.bistre.app/vault_key\"\n",
            "fun reg(m: BinaryMessenger) {\n",
            "  regCh(MethodChannel(m, HOST_CHANNEL)) { call, result ->\n",
            "    when (call.method) {\n",
            "      \"trimHostMemory\" -> result.success(true)\n",
            "      \"installUpdate\" -> result.success(true)\n",
            "      \"getAppDataDir\" -> result.success(\"/data\")\n",
            "      \"deadAndroidOp\" -> result.success(true)\n",
            "      else -> result.notImplemented()\n",
            "    }\n",
            "  }\n",
            "  regCh(MethodChannel(m, VAULT_CHANNEL)) { call, result ->\n",
            "    when (call.method) {\n",
            "      \"obtainDataKey\" -> result.success(null)\n",
            "      else -> result.notImplemented()\n",
            "    }\n",
            "  }\n",
            "}\n",
        ),
    )?;

    let allowlist: &[(&str, &[HostPlatform])] = &[
        ("setTrayEnabled", &[HostPlatform::Windows]),
        ("installUpdate", &[HostPlatform::Android]),
    ];

    let mut findings = Vec::new();
    check_host_chan_method_parity(
        &crate::WorkspaceIndex::from_dir(&dir),
        allowlist,
        &mut findings,
    );
    let _cleanup = std::fs::remove_dir_all(&dir);

    assert!(
        findings
            .iter()
            .all(|f| f.rule == "host-channel-method-parity")
    );
    // getAppDataDir from lib/app/ must be checked on Windows + Linux when not allowlisted.
    for platform in ["Windows", "Linux"] {
        assert!(
            findings.iter().any(|f| f.message.contains("getAppDataDir")
                && f.message.contains(platform)
                && f.file == "apps/bistre_app/lib/app/bistre_app_bootstrap.dart"),
            "expected missing {platform} handler for getAppDataDir: {findings:?}"
        );
    }
    // Dead native handlers on all three hosts must be flagged.
    for dead in ["deadWinOp", "deadLinuxOp", "deadAndroidOp"] {
        assert!(
            findings
                .iter()
                .any(|f| f.message.contains(dead) && f.message.contains("Dead native")),
            "expected dead native handler finding for `{dead}`: {findings:?}"
        );
    }
    // obtainDataKey via `ov ?? const MethodChannel(...)` must NOT be flagged dead.
    assert!(
        !findings.iter().any(|f| f.message.contains("obtainDataKey")),
        "obtainDataKey should resolve through null-coalescing channel binding: {findings:?}"
    );
    Ok(())
}

#[test]
fn cfg_ui_parity_flags_orph_anchors() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_settings_ui_orphan_test")?;
    crate::io_util::write_string(
        &root.join("crates/bistre-protocol/src/settings.rs"),
        concat!(
            "pub struct AppSettings {\n",
            "    #[setting(ui_key = \"appearance.theme\")]\n",
            "    pub theme: String,\n",
            "}\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("crates/bistre-protocol/src/settings_ui/project.rs"),
        concat!(
            "fn rows() {\n",
            "    let _a = RowMeta { anchor: \"appearance.theme\" };\n",
            "    let _b = RowMeta { anchor: \"appearance.allowlisted_action\" };\n",
            "    let _c = RowMeta { anchor: \"appearance.orphaned_rust\" };\n",
            "}\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/lib/features/settings/shared/settings_search_entries.dart"),
        concat!(
            "import 'settings_search.dart';\n",
            "const anchors = [\n",
            "  'appearance.allowlisted_action',\n",
            "  'appearance.orphaned_dart',\n",
            "];\n",
        ),
    )?;

    let idx = crate::WorkspaceIndex::from_dir(&root);
    let mut findings = Vec::new();
    crate::settings_checks::check_settings_ui_parity_allow(
        &idx,
        &["appearance.allowlisted_action"],
        &mut findings,
    );
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(
        findings.len(),
        2,
        "expected 2 orphaned anchors: {findings:?}"
    );
    assert!(findings.iter().all(|f| f.rule == "settings-ui-parity"));
    assert!(findings.iter().all(|f| f.fix_hint.contains("AGENTS.md")));
    for orphan in ["appearance.orphaned_rust", "appearance.orphaned_dart"] {
        assert!(
            findings
                .iter()
                .any(|f| f.message.contains(orphan) && f.message.contains("Orphaned")),
            "expected orphaned anchor finding for `{orphan}`: {findings:?}"
        );
    }
    assert!(
        !findings
            .iter()
            .any(|f| f.message.contains("appearance.allowlisted_action")
                || f.message.contains("settings_search.dart")),
        "allowlisted anchor and .dart import must not fail: {findings:?}"
    );
    Ok(())
}

#[test]
fn strip_slash_line_comments_keeps() {
    let src = concat!(
        "const a = 'https://example.com/a'; // trailing comment\n",
        "const b = \"https://example.com/b\"; // another\n",
        "const c = r'https://raw.example.com//path';\n",
        "const d = 'escaped \\' // not a comment'; // real comment\n",
        "// full line comment\n",
    );
    let stripped = crate::scan_util::strip_slash_line_comments(src);
    assert_eq!(stripped.lines().count(), src.lines().count());
    assert!(stripped.contains("'https://example.com/a'; "));
    assert!(stripped.contains("\"https://example.com/b\"; "));
    assert!(stripped.contains("r'https://raw.example.com//path';"));
    assert!(stripped.contains("'escaped \\' // not a comment'; "));
    assert!(!stripped.contains("trailing comment"));
    assert!(!stripped.contains("another"));
    assert!(!stripped.contains("real comment"));
    assert!(!stripped.contains("full line comment"));
}

#[test]
fn dart_idx_get_facts_including() {
    let src = concat!(
        "// BistreUiIcon.commentedOut L10nKey.commentedKey\n",
        "const ch = MethodChannel('bistre/desktop_host');\n",
        "final msg = '${l10n.t(L10nKey.studioTelemetryStatus)}: ${label(L10nKey.desktopAlertActionNeeded, \"ok\")}';\n",
        "final icon = BistreUiIcon.sparkle;\n",
        "const anchor = 'appearance.theme';\n",
    );
    let idx = crate::dart_index::index_dart_file(src);
    assert!(idx.has_method_channel_ref);
    assert!(idx.l10n_key_idents.contains("studioTelemetryStatus"));
    assert!(idx.l10n_key_idents.contains("desktopAlertActionNeeded"));
    assert!(!idx.l10n_key_idents.contains("commentedKey"));
    assert!(idx.ui_icon_idents.contains("sparkle"));
    assert!(!idx.ui_icon_idents.contains("commentedOut"));
    assert!(idx.dotted_string_literals.contains("appearance.theme"));
    assert!(idx.code_idents.contains("msg"));
    assert_eq!(idx.t_call_spans.len(), 1);
    assert_eq!(idx.l10n_key_offsets.len(), 2);
}

#[test]
fn cfg_chk_visit_collector_skip_cfg() -> Result<(), String> {
    let src = concat!(
        "fn prod_fn(s: &AppSettings) {\n",
        "    let _ = s.live_field;\n",
        "    let _ = format!(\"{}\", s.macro_field);\n",
        "}\n",
        "#[cfg(test)]\n",
        "mod tests {\n",
        "    fn test_only(s: &AppSettings) { let _ = s.test_only_field; }\n",
        "}\n",
    );
    let ast = syn::parse_file(src).map_err(|e| e.to_string())?;
    let idents = crate::settings_checks::extract_crate_idents("crates/bistre-core/src/a.rs", &ast)
        .ok_or_else(|| "expected crate idents".to_owned())?;
    assert!(idents.contains("live_field"));
    assert!(idents.contains("macro_field"));
    assert!(!idents.contains("test_only_field"));
    Ok(())
}

#[test]
fn unified_mod_resolution_runs_inl() -> Result<(), String> {
    let lib_src = concat!(
        "mod outer {\n",
        "    pub mod inner;\n",
        "    #[cfg(test)]\n",
        "    mod inner_tests;\n",
        "}\n",
    );
    let ast = syn::parse_file(lib_src).map_err(|e| e.to_string())?;
    let mut parsed = BTreeMap::new();
    parsed.insert("crates/bistre-core/src/lib.rs".to_owned(), ast);
    let test_mods = crate::workspace::compute_test_modules(&parsed);
    assert!(test_mods.contains("crates/bistre-core/src/outer/inner_tests.rs"));
    assert!(!test_mods.contains("crates/bistre-core/src/outer/inner.rs"));
    Ok(())
}
