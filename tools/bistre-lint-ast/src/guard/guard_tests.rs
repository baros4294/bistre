//! Unit tests for the native Rust `bistre-guard` engine, CLI UI tokens, SLOC, policy lock,
//! workflow security, i18n, test hygiene, and incremental cache invalidation.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use serde_json::Value;

use crate::Finding;
use crate::guard::cache::{CachedFileEntry, GuardCache};
use crate::guard::fs_util::{atomic_write_bytes, read_string_opt, sha256_hex};
use crate::guard::gates::cargo_lint_gates::check_workspace_cargo_lints;
use crate::guard::gates::dart_scanner::find_dart_record_matcher_lines;
use crate::guard::gates::doc_links::{check_file_names, heading_slug, markdown_anchors};
use crate::guard::gates::i18n_catalog::check_i18n_in_guard;
use crate::guard::gates::test_hygiene::scan_test_hygiene_file;
use crate::guard::gates::workflow_gates::check_workflow_security;
use crate::guard::policy_lock::{
    POLICY_LOCK_REL_PATH, check_policy_lock, compiled_numeric_ratchets, is_policy_covered_file,
    load_policy_lock,
};
use crate::guard::sloc::{
    count_assertions_in_test_source, count_executable_sloc, is_barrel_or_entrypoint_file,
};
use crate::guard::source_scanner::{extract_rust_test_blocks, strip_rust_cfg_test_blocks};
use crate::guard::terminal_cards::{format_github_annotation, render_diagnostic_card};
use crate::guard::terminal_tokens::{
    ALL_PALETTE, CheckStatus, ColorMode, DEFAULT_MAX_VIOLATIONS, DEFAULT_WIDTH, GLYPHS_ASCII,
    GLYPHS_UNICODE, GlyphMode, MAX_CARD_WIDTH, MIN_CARD_WIDTH, PALETTE_ACCENT,
    SLOW_CHECK_THRESHOLD_MS, SNIPPET_CONTEXT_LINES, TerminalCapabilities, TerminalStyle,
    strip_ansi, visible_len,
};
use crate::guard::terminal_ui::{
    CheckRow, format_duration, render_banner, render_check_row, render_summary_markdown,
    render_verdict,
};

fn repo_root_from_manifest() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..")
}

fn make_test_dir(tag: &str) -> Result<PathBuf, String> {
    let dir = repo_root_from_manifest()
        .join("target")
        .join("bistre_guard_unit_tmp")
        .join(format!("{tag}_{}", std::process::id()));
    if fs::remove_dir_all(&dir).is_err() {
        // Directory may not exist yet.
    }
    fs::create_dir_all(&dir).map_err(|e| format!("create_dir_all failed: {e}"))?;
    Ok(dir)
}

fn cleanup_dir(dir: &Path) {
    if fs::remove_dir_all(dir).is_err() {
        // Best-effort cleanup.
    }
}

#[test]
fn cli_ui_tokens_match_tokens_json_one_to_one() -> Result<(), String> {
    let raw = read_string_opt(&repo_root_from_manifest().join("tools/cli_ui/tokens.json"))
        .ok_or_else(|| "missing tools/cli_ui/tokens.json".to_owned())?;
    let json: Value =
        serde_json::from_str(&raw).map_err(|e| format!("invalid tokens.json: {e}"))?;
    let palette = json
        .get("palette")
        .and_then(Value::as_object)
        .ok_or_else(|| "missing palette".to_owned())?;
    for tok in ALL_PALETTE {
        let entry = palette
            .get(tok.name)
            .and_then(Value::as_object)
            .ok_or_else(|| format!("missing token {}", tok.name))?;
        assert_eq!(entry.get("hex").and_then(Value::as_str), Some(tok.hex));
        let rgb = entry.get("rgb").and_then(Value::as_array);
        assert_eq!(
            rgb.map(|a| a.iter().filter_map(Value::as_u64).collect::<Vec<_>>()),
            Some(vec![u64::from(tok.r), u64::from(tok.g), u64::from(tok.b)])
        );
        assert_eq!(
            entry.get("ansi16").and_then(Value::as_u64),
            Some(u64::from(tok.ansi16))
        );
    }
    let uni = json.pointer("/glyphs/unicode").and_then(Value::as_object);
    let asc = json.pointer("/glyphs/ascii").and_then(Value::as_object);
    assert_eq!(
        uni.and_then(|m| m.get("pass")).and_then(Value::as_str),
        Some(GLYPHS_UNICODE.pass)
    );
    assert_eq!(
        asc.and_then(|m| m.get("pass")).and_then(Value::as_str),
        Some(GLYPHS_ASCII.pass)
    );
    assert_eq!(
        json.pointer("/layout/defaultWidth").and_then(Value::as_u64),
        Some(DEFAULT_WIDTH as u64)
    );
    assert_eq!(
        json.pointer("/layout/minCardWidth").and_then(Value::as_u64),
        Some(MIN_CARD_WIDTH as u64)
    );
    assert_eq!(
        json.pointer("/layout/maxCardWidth").and_then(Value::as_u64),
        Some(MAX_CARD_WIDTH as u64)
    );
    assert_eq!(
        json.pointer("/layout/snippetContextLines")
            .and_then(Value::as_u64),
        Some(SNIPPET_CONTEXT_LINES as u64)
    );
    assert_eq!(
        json.pointer("/layout/defaultMaxViolations")
            .and_then(Value::as_u64),
        Some(DEFAULT_MAX_VIOLATIONS as u64)
    );
    assert_eq!(
        json.pointer("/layout/slowCheckThresholdMs")
            .and_then(Value::as_u64),
        Some(u64::try_from(SLOW_CHECK_THRESHOLD_MS).unwrap_or(0))
    );
    Ok(())
}

#[test]
fn terminal_capabilities_respect_no_color_tty_and_truecolor() {
    let mut no_color_env = BTreeMap::new();
    no_color_env.insert("NO_COLOR".to_owned(), "1".to_owned());
    no_color_env.insert("COLORTERM".to_owned(), "truecolor".to_owned());
    let nc = TerminalCapabilities::detect_from(&no_color_env, true, Some(80), None, false);
    assert_eq!(nc.color_mode, ColorMode::None);
    assert_eq!(nc.glyph_mode, GlyphMode::Ascii);
    assert!(!nc.hyperlinks);

    let mut tc_env = BTreeMap::new();
    tc_env.insert("COLORTERM".to_owned(), "truecolor".to_owned());
    let tc = TerminalCapabilities::detect_from(&tc_env, true, Some(120), Some(true), false);
    assert_eq!(tc.color_mode, ColorMode::Truecolor);
    assert_eq!(tc.glyph_mode, GlyphMode::Unicode);
    assert!(tc.hyperlinks);
    assert!(tc.verbose);
    assert_eq!(tc.width, MAX_CARD_WIDTH);

    let style = TerminalStyle::new(tc);
    let painted = style.paint("hello", PALETTE_ACCENT, true);
    assert!(painted.contains("\x1b[1;38;2;212;148;90m"));
    assert_eq!(strip_ansi(&painted), "hello");
    assert_eq!(visible_len(&painted), 5);
    assert_eq!(format_duration(142), "142ms");
    assert_eq!(format_duration(1250), "1.25s");
    assert_eq!(format_duration(74_000), "1m 14s");
}

#[test]
fn diagnostic_card_and_github_annotation_render_carets_and_summary() -> Result<(), String> {
    let tmp = make_test_dir("card_render")?;
    atomic_write_bytes(
        &tmp.join("sample.rs"),
        b"fn ok() {}\nlet _ = broken();\nfn done() {}\n",
    )?;
    let finding = Finding::error(
        "sample.rs",
        2,
        "error-silencing",
        "discards a value with `let _ =`",
        "Propagate with `?`.",
    );
    let caps = TerminalCapabilities::detect_from(&BTreeMap::new(), false, Some(78), None, false);
    let style = TerminalStyle::new(caps);
    let card = render_diagnostic_card(&finding, &style, Some(&tmp), "just guard");
    assert!(card.contains("[error-silencing] sample.rs:2"));
    assert!(card.contains("let _ = broken();"));
    assert!(card.contains("^^^^^^^^^^^^^^^^^"));
    assert!(card.contains("fix: Propagate with `?`."));
    assert!(card.contains("run: just guard"));

    let gh = format_github_annotation(&finding);
    assert!(gh.starts_with("::error file=sample.rs,line=2,title=error-silencing::"));
    let banner = render_banner(&style, "repository guards", "", "native");
    assert!(banner.contains("bistre > repository guards"));
    let row = render_check_row(
        &style,
        &CheckRow {
            status: CheckStatus::Pass,
            label: "policy-lock".to_owned(),
            detail: "verified".to_owned(),
            elapsed_ms: Some(12),
        },
        12,
    );
    assert!(row.contains("[ok]"));
    assert!(row.contains("12ms"));
    let verdict = render_verdict(&style, true, "all passed", "", 42, "");
    assert!(verdict.contains("all passed"));
    let md = render_summary_markdown("Guards", false, &[], &[finding], "just guard");
    assert!(md.contains("## Guards - FAIL"));
    assert!(md.contains("**[error-silencing]**"));
    cleanup_dir(&tmp);
    Ok(())
}

#[test]
fn sloc_counter_and_cfg_test_stripping_match_rules() {
    let rust_src = "\
// comment
use std::collections::{
    BTreeMap,
};
pub mod alpha;

/* block
   comment */
pub fn run() -> usize {
    1 + 1
}

#[cfg(test)]
mod tests {
    #[test]
    fn sample() {
        assert_eq!(1 + 1, 2);
    }
}
";
    assert_eq!(count_executable_sloc(rust_src, true, true), 10);
    let prod = strip_rust_cfg_test_blocks(rust_src);
    assert!(!prod.contains("fn sample"));
    assert_eq!(count_executable_sloc(&prod, true, true), 3);
    assert_eq!(extract_rust_test_blocks(rust_src).len(), 1);
    assert_eq!(count_assertions_in_test_source(rust_src, true), 1);
    assert!(is_barrel_or_entrypoint_file(
        "crates/demo/src/lib.rs",
        "pub mod a;\npub use a::X;\n"
    ));
    assert!(!is_barrel_or_entrypoint_file(
        "crates/demo/src/helper.rs",
        "pub fn x() -> u8 { 1 }\n"
    ));
}

#[test]
fn policy_lock_detects_tamper_and_ratchet_mismatch() -> Result<(), String> {
    let tmp = make_test_dir("policy_lock")?;
    let just_bytes = b"default:\n\techo hi\n";
    atomic_write_bytes(&tmp.join("justfile"), just_bytes)?;
    let mut ratchets = serde_json::Map::new();
    for (k, v) in compiled_numeric_ratchets() {
        ratchets.insert(k.to_owned(), Value::from(v));
    }
    let mut files_map = serde_json::Map::new();
    files_map.insert("justfile".to_owned(), Value::from(sha256_hex(just_bytes)));
    let mut root_obj = serde_json::Map::new();
    root_obj.insert("ratchets".to_owned(), Value::Object(ratchets));
    root_obj.insert("files".to_owned(), Value::Object(files_map));
    let encoded =
        serde_json::to_vec(&Value::Object(root_obj)).map_err(|e| format!("encode failed: {e}"))?;
    atomic_write_bytes(&tmp.join(POLICY_LOCK_REL_PATH), &encoded)?;

    let (lock, _) = load_policy_lock(&tmp);
    let ws = vec!["justfile".to_owned()];
    let mut ok_findings = Vec::new();
    check_policy_lock(&tmp, &ws, lock.as_ref(), &BTreeMap::new(), &mut ok_findings);
    assert_eq!(ok_findings.len(), 0, "{ok_findings:?}");

    atomic_write_bytes(&tmp.join("justfile"), b"default:\n\techo tampered\n")?;
    let mut bad_findings = Vec::new();
    check_policy_lock(
        &tmp,
        &ws,
        lock.as_ref(),
        &BTreeMap::new(),
        &mut bad_findings,
    );
    assert_eq!(bad_findings.len(), 1);
    assert!(bad_findings.iter().any(|f| f.rule == "policy-lock"));
    cleanup_dir(&tmp);
    Ok(())
}

#[test]
fn workflow_security_catches_unpinned_action_and_run_interpolation() -> Result<(), String> {
    let tmp = make_test_dir("wf_sec")?;
    let bad_wf = "\
name: CI
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - run: echo ${{ github.ref }}
";
    atomic_write_bytes(&tmp.join(".github/workflows/ci.yml"), bad_wf.as_bytes())?;
    let mut findings = Vec::new();
    check_workflow_security(&tmp, &mut findings);
    assert!(findings.iter().any(|f| f.message.contains("permissions:")));
    assert!(findings.iter().any(|f| f.message.contains("concurrency:")));
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("unpinned action"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("timeout-minutes"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("interpolates GitHub expression"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("dependabot.yml"))
    );
    cleanup_dir(&tmp);
    Ok(())
}

#[test]
fn test_hygiene_detects_record_matchers_sleeps_and_models() {
    let dart_src = "\
void main() {
  testWidgets('bad', (tester) async {
    await tester.pump(const Duration(seconds: 3));
    await Future.delayed(const Duration(milliseconds: 50));
    expect((1, 2), (1, greaterThan(1)));
  });
}
";
    assert_eq!(find_dart_record_matcher_lines(dart_src), vec![5]);
    let mut raw = BTreeMap::new();
    scan_test_hygiene_file("apps/bistre_app/test/sample_test.dart", dart_src, &mut raw);
    assert!(raw.contains_key("apps/bistre_app/test/sample_test.dart::record-matcher"));
    assert_eq!(
        raw.get("apps/bistre_app/test/sample_test.dart::test-sleep")
            .map_or(0, Vec::len),
        2
    );
    let mut zero_raw = BTreeMap::new();
    scan_test_hygiene_file(
        "apps/bistre_app/test/ok_test.dart",
        "void main() { test('ok', () async { await Future.delayed(Duration.zero); expect(1, 2); }); }\n",
        &mut zero_raw,
    );
    assert!(!zero_raw.contains_key("apps/bistre_app/test/ok_test.dart::test-sleep"));
}

#[test]
fn doc_anchors_naming_and_cache_roundtrip() -> Result<(), String> {
    assert_eq!(
        heading_slug("1. Layer Boundaries (`crates/`)"),
        "1-layer-boundaries-crates"
    );
    let anchors = markdown_anchors("# Title\n## Item\n## Item\n```\n## Ignored\n```\n");
    assert!(anchors.contains("title"));
    assert!(anchors.contains("item"));
    assert!(anchors.contains("item-1"));
    assert!(!anchors.contains("ignored"));

    let mut name_findings = Vec::new();
    check_file_names(
        &["README.md".to_owned(), "docs/BadName.md".to_owned()],
        &mut name_findings,
    );
    assert_eq!(name_findings.len(), 1);

    let tmp = make_test_dir("cache_rt")?;
    fs::create_dir_all(tmp.join("target")).map_err(|e| format!("mkdir failed: {e}"))?;
    let mut cache = GuardCache::empty("abc123".to_owned());
    cache.entries.insert(
        "foo.rs".to_owned(),
        CachedFileEntry {
            size: 42,
            mtime_nanos: 999,
            sha256: None,
            sloc: Some(10),
            prod_sloc: Some(10),
            is_barrel: false,
            is_part_of: false,
            font_bytes: 0,
            folio_lines: 0,
            single_file_findings: Vec::new(),
            rust_prod_silencing: Vec::new(),
            raw_hygiene_hits: BTreeMap::new(),
            ast_mod_decls: Vec::new(),
            ast_is_test: Some(false),
            ast_findings: Vec::new(),
            ident_naming_hits: Vec::new(),
        },
    );
    cache.save(&tmp);
    let loaded = GuardCache::load(&tmp, "abc123");
    assert!(loaded.lookup("foo.rs", 42, 999).is_some());
    assert!(loaded.lookup("foo.rs", 43, 999).is_none());
    let invalidated = GuardCache::load(&tmp, "different_hash");
    assert!(invalidated.lookup("foo.rs", 42, 999).is_none());
    cleanup_dir(&tmp);
    Ok(())
}

#[test]
fn i18n_gate_validates_live_workspace_catalogs_cleanly() {
    let mut findings = Vec::new();
    check_i18n_in_guard(&repo_root_from_manifest(), &mut findings);
    assert!(
        findings.is_empty(),
        "expected clean live i18n check, got: {findings:?}"
    );
}

#[test]
fn policy_lock_covers_static_policy_anchors_and_excludes_volatile_tooling() -> Result<(), String> {
    let tmp = make_test_dir("policy_prefixes")?;
    let covered = [
        (".githooks/pre-commit", b"#!/bin/sh\necho hook\n".as_slice()),
        (
            ".github/codeql/codeql-config.yml",
            b"name: codeql\n".as_slice(),
        ),
        ("clippy.toml", b"msrv = \"1.100.0\"\n".as_slice()),
    ];
    let mut files_map = serde_json::Map::new();
    let mut ws = Vec::new();
    for &(rel, bytes) in &covered {
        assert!(is_policy_covered_file(rel));
        atomic_write_bytes(&tmp.join(rel), bytes)?;
        files_map.insert(rel.to_owned(), Value::from(sha256_hex(bytes)));
        ws.push(rel.to_owned());
    }
    for volatile in [
        ".github/scripts/verify-android-apk.sh",
        "packaging/linux/build-packages.sh",
        "tools/bistre-lint-ast/src/guard/sloc.rs",
        "tools/bistre_guard/scripts/ci_planner.py",
        "tools/bistre_lints/lib/src/forbid_complex_functions.dart",
        "tools/bistre_i18n/lib/bistre_i18n.dart",
    ] {
        assert!(
            !is_policy_covered_file(volatile),
            "volatile tooling/script/packaging path `{volatile}` should not require lockfile pinning"
        );
    }
    let mut ratchets = serde_json::Map::new();
    for (k, v) in compiled_numeric_ratchets() {
        ratchets.insert(k.to_owned(), Value::from(v));
    }
    let mut root_obj = serde_json::Map::new();
    root_obj.insert("ratchets".to_owned(), Value::Object(ratchets));
    root_obj.insert("files".to_owned(), Value::Object(files_map));
    let encoded =
        serde_json::to_vec(&Value::Object(root_obj)).map_err(|e| format!("encode failed: {e}"))?;
    atomic_write_bytes(&tmp.join(POLICY_LOCK_REL_PATH), &encoded)?;

    let (lock, _) = load_policy_lock(&tmp);
    let mut ok_findings = Vec::new();
    check_policy_lock(&tmp, &ws, lock.as_ref(), &BTreeMap::new(), &mut ok_findings);
    assert!(ok_findings.is_empty(), "{ok_findings:?}");

    atomic_write_bytes(&tmp.join(".githooks/pre-commit"), b"#!/bin/sh\necho bad\n")?;
    atomic_write_bytes(&tmp.join(".github/codeql/extra.yml"), b"name: unhashed\n")?;
    ws.push(".github/codeql/extra.yml".to_owned());
    let mut bad_findings = Vec::new();
    check_policy_lock(
        &tmp,
        &ws,
        lock.as_ref(),
        &BTreeMap::new(),
        &mut bad_findings,
    );
    assert!(
        bad_findings
            .iter()
            .any(|f| f.file == ".githooks/pre-commit" && f.rule == "policy-lock")
    );
    assert!(
        bad_findings
            .iter()
            .any(|f| f.file == ".github/codeql/extra.yml" && f.rule == "policy-lock")
    );
    cleanup_dir(&tmp);
    Ok(())
}

#[test]
fn workspace_cargo_lints_guard_rejects_weakening_and_allows_dep_bumps() -> Result<(), String> {
    let live_cargo = read_string_opt(&repo_root_from_manifest().join("Cargo.toml"))
        .ok_or_else(|| "missing root Cargo.toml".to_owned())?;
    let tmp = make_test_dir("cargo_lints")?;

    let dep_bumped = live_cargo.replace("hex = \"0.4\"", "hex = \"0.5\"");
    atomic_write_bytes(&tmp.join("Cargo.toml"), dep_bumped.as_bytes())?;
    let mut ok_findings = Vec::new();
    check_workspace_cargo_lints(&tmp, &mut ok_findings);
    assert!(ok_findings.is_empty(), "{ok_findings:?}");

    let weakened = live_cargo
        .replace("unsafe_code = \"deny\"", "unsafe_code = \"warn\"")
        .replace(
            "all = { level = \"deny\", priority = -1 }",
            "all = { level = \"warn\", priority = -1 }",
        )
        .replace("unwrap_used = \"deny\"", "unwrap_used = \"allow\"")
        .replace("unused_dependencies = \"deny\"\n", "");
    atomic_write_bytes(&tmp.join("Cargo.toml"), weakened.as_bytes())?;
    let mut bad_findings = Vec::new();
    check_workspace_cargo_lints(&tmp, &mut bad_findings);
    let msgs: Vec<&str> = bad_findings.iter().map(|f| f.message.as_str()).collect();
    assert!(msgs.iter().any(|m| m.contains("unsafe_code")));
    assert!(msgs.iter().any(|m| m.contains("`all`")));
    assert!(msgs.iter().any(|m| m.contains("unwrap_used")));
    assert!(msgs.iter().any(|m| m.contains("unused_dependencies")));
    assert!(bad_findings.iter().all(|f| f.rule == "rust-lints"));
    cleanup_dir(&tmp);
    Ok(())
}

#[test]
fn file_names_detect_ntfs_case_collisions() {
    let files = vec![
        "docs/notes/readme.md".to_owned(),
        "docs/notes/README.md".to_owned(),
    ];
    let mut findings = Vec::new();
    check_file_names(&files, &mut findings);
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "naming" && f.message.contains("NTFS case-collision")),
        "{findings:?}"
    );
}

#[test]
fn just_recipe_parity_accepts_valid_and_rejects_missing_recipes() -> Result<(), String> {
    let tmp = make_test_dir("just_parity")?;
    atomic_write_bytes(
        &tmp.join("justfile"),
        b"check-all:\n\techo ok\ntest-rust:\n\techo rust\n",
    )?;
    atomic_write_bytes(&tmp.join("AGENTS.md"), b"Run `just check-all`.\n")?;
    atomic_write_bytes(
        &tmp.join(".github/workflows/ci.yml"),
        b"run: just test-rust\n",
    )?;
    atomic_write_bytes(
        &tmp.join(".github/scripts/ci_summary.py"),
        b"repro = \"just check-all\"\n",
    )?;
    let mut ok_findings = Vec::new();
    crate::guard::gates::doc_indexes::check_just_recipe_parity(&tmp, &[], &mut ok_findings);
    assert!(ok_findings.is_empty(), "{ok_findings:?}");

    atomic_write_bytes(
        &tmp.join(".github/scripts/ci_summary.py"),
        b"repro = \"just dead-recipe\"\n",
    )?;
    let mut bad_findings = Vec::new();
    crate::guard::gates::doc_indexes::check_just_recipe_parity(&tmp, &[], &mut bad_findings);
    assert_eq!(bad_findings.len(), 1, "{bad_findings:?}");
    let first = bad_findings
        .first()
        .ok_or_else(|| "expected one just-parity finding".to_owned())?;
    assert_eq!(first.rule, "just-parity");
    assert!(first.message.contains("dead-recipe"));
    cleanup_dir(&tmp);
    Ok(())
}

#[test]
fn policy_lock_hashes_live_from_disk_ignoring_stale_cached_digest() -> Result<(), String> {
    let tmp = make_test_dir("live_sha256")?;
    atomic_write_bytes(&tmp.join("justfile"), b"tampered:\n\techo bad\n")?;
    let expected_hash = sha256_hex(b"clean:\n\techo ok\n");
    let mut lock = crate::guard::policy_lock::PolicyLockData::default();
    lock.files
        .insert("justfile".to_owned(), expected_hash.clone());
    for (k, v) in compiled_numeric_ratchets() {
        lock.ratchets.insert(k.to_owned(), v);
    }
    let mut stale_metrics = BTreeMap::new();
    stale_metrics.insert(
        "justfile".to_owned(),
        crate::guard::ratchets::FileRatchetMetrics {
            sloc: Some(2),
            prod_sloc: None,
            is_barrel: false,
            sha256: Some(expected_hash),
        },
    );
    let mut findings = Vec::new();
    check_policy_lock(
        &tmp,
        &["justfile".to_owned()],
        Some(&lock),
        &stale_metrics,
        &mut findings,
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "policy-lock" && f.message.contains("SHA-256 mismatch")),
        "{findings:?}"
    );
    cleanup_dir(&tmp);
    Ok(())
}

#[test]
fn i18n_glossary_rejects_expanded_jargon_and_ignores_icu_placeholders() {
    use crate::guard::gates::i18n_catalog::EntryRef;
    use crate::guard::gates::i18n_icu::validate_plain_words;

    let en_ctx = EntryRef {
        rel: "l10n/catalog/en.bistre-l10n.json",
        locale: "en",
        key: "sample.key",
    };
    for (sample, term) in [
        ("Protocol & auth", "protocol"),
        ("Choose wire dialect", "wire dialect"),
        ("Signed reasoning", "reasoning"),
        ("Offline SQLite storage", "sqlite"),
        ("Schema v{schema}", "schema"),
        ("Background daemon", "daemon"),
        ("Stdio transport", "stdio"),
        ("Streamable HTTP", "streamable http"),
        ("Needs RUN_COMMAND", "run_command"),
        ("Glob", "glob"),
        ("Grep", "grep"),
        ("Reply prefill omitted", "prefill"),
    ] {
        let mut hits = Vec::new();
        validate_plain_words(&en_ctx, sample, &mut hits);
        assert!(
            hits.iter().any(|f| f.message.contains(term)),
            "expected glossary violation for '{term}' in '{sample}', got {hits:?}"
        );
    }
    let mut placeholder_ok = Vec::new();
    validate_plain_words(&en_ctx, "Storage format v{schema}", &mut placeholder_ok);
    assert!(placeholder_ok.is_empty(), "{placeholder_ok:?}");
}

#[test]
fn i18n_glossary_rejects_new_terms_and_non_english_leaks() {
    use crate::guard::gates::i18n_catalog::EntryRef;
    use crate::guard::gates::i18n_icu::validate_plain_words;

    let en_ctx = EntryRef {
        rel: "l10n/catalog/en.bistre-l10n.json",
        locale: "en",
        key: "sample.key",
    };
    for (sample, term) in [
        ("Subagent transcript", "subagent"),
        ("Subagents", "subagents"),
        ("Fork this chat", "fork"),
        ("Mount folder", "mount"),
        ("Exponential backoff", "backoff"),
        ("Cache read tokens", "cache read"),
        ("Cache write tokens", "cache write"),
        ("Utility requests", "utility requests"),
        ("Compact now", "compact"),
    ] {
        let mut hits = Vec::new();
        validate_plain_words(&en_ctx, sample, &mut hits);
        assert!(
            hits.iter().any(|f| f.message.contains(term)),
            "expected glossary violation for '{term}' in '{sample}', got {hits:?}"
        );
    }

    for (locale, sample, term) in [
        ("ar", "حالة Subagent", "subagent"),
        ("vi", "Trạng thái endpoint", "endpoint"),
    ] {
        let ctx = EntryRef {
            rel: "l10n/catalog/non_en.bistre-l10n.json",
            locale,
            key: "sample.leak",
        };
        let mut hits = Vec::new();
        validate_plain_words(&ctx, sample, &mut hits);
        assert!(
            hits.iter().any(|f| f.message.contains(term)),
            "expected non-English glossary violation for '{term}' in [{locale}] '{sample}', got {hits:?}"
        );
    }
}

#[test]
fn i18n_arabic_plural_validation_enforces_six_cldr_categories() {
    use crate::guard::gates::i18n_catalog::EntryRef;
    use crate::guard::gates::i18n_icu::validate_arabic_plurals;

    let ar_ctx = EntryRef {
        rel: "l10n/catalog/ar.bistre-l10n.json",
        locale: "ar",
        key: "sample.plural",
    };
    let mut missing_hits = Vec::new();
    validate_arabic_plurals(
        &ar_ctx,
        "{n, plural, one{طلب واحد} other{{n} طلبات}}",
        &mut missing_hits,
    );
    assert_eq!(missing_hits.len(), 1, "{missing_hits:?}");
    assert!(
        missing_hits
            .first()
            .is_some_and(|hit| hit.message.contains("zero, two, few, many")),
        "{missing_hits:?}"
    );

    let mut full_ok = Vec::new();
    validate_arabic_plurals(
        &ar_ctx,
        "{n, plural, zero{لا طلبات} one{طلب واحد} two{طلبان} few{{n} طلبات} many{{n} طلبًا} other{{n} طلب}}",
        &mut full_ok,
    );
    assert!(full_ok.is_empty(), "{full_ok:?}");

    let mut exact_ok = Vec::new();
    validate_arabic_plurals(
        &ar_ctx,
        "{n, plural, =0{0 دور} =1{دور واحد} =2{دوران} few{{n} أدوار} many{{n} دورًا} other{{n} دور}}",
        &mut exact_ok,
    );
    assert!(exact_ok.is_empty(), "{exact_ok:?}");
}

#[test]
fn i18n_rejects_ampersand_in_messages() {
    use crate::guard::gates::i18n_catalog::EntryRef;
    use crate::guard::gates::i18n_icu::validate_plain_words;

    for (locale, sample) in [
        ("en", "Approve & run"),
        ("vi", "Duyệt & chạy"),
        ("ar", "موافقة & تنفيذ"),
    ] {
        let ctx = EntryRef {
            rel: "l10n/catalog/sample.bistre-l10n.json",
            locale,
            key: "plan.approval.approve",
        };
        let mut hits = Vec::new();
        validate_plain_words(&ctx, sample, &mut hits);
        assert_eq!(
            hits.len(),
            1,
            "expected ampersand hit for [{locale}] '{sample}': {hits:?}"
        );
        assert!(
            hits.first()
                .is_some_and(|hit| hit.rule == "i18n" && hit.message.contains("SOUL.md")),
            "expected i18n SOUL.md finding for [{locale}] '{sample}', got {hits:?}"
        );
    }

    for (locale, sample) in [("en", "Approve"), ("vi", "Duyệt"), ("ar", "موافقة")] {
        let ctx = EntryRef {
            rel: "l10n/catalog/sample.bistre-l10n.json",
            locale,
            key: "plan.approval.approve",
        };
        let mut ok_hits = Vec::new();
        validate_plain_words(&ctx, sample, &mut ok_hits);
        assert!(
            ok_hits.is_empty(),
            "unexpected hits for [{locale}] '{sample}': {ok_hits:?}"
        );
    }
}
