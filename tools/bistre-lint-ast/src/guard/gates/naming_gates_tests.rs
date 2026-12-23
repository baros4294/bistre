//! Unit tests for strict file name and Rust/Dart code & test identifier naming guards.

use std::collections::{BTreeMap, BTreeSet};

use crate::Finding;
use crate::guard::gates::naming_gates::{
    apply_ident_naming_allowlist, check_file_names_with_lock, has_forbidden_and_token,
    scan_dart_ident_naming, scan_rust_ident_naming,
};
use crate::guard::policy_lock::{
    MAX_FILE_NAME_LEN, MAX_FILE_NAME_SEGMENTS, MAX_IDENT_LEN, MAX_IDENT_SEGMENTS, PolicyLockData,
    compiled_numeric_ratchets,
};
use crate::workspace_text_rules::check_prose_text;

#[test]
fn file_name_forbids_and_tokens() {
    let files = vec![
        "crates/bistre-core/src/good_name.rs".to_owned(),
        "apps/bistre_app/test/shell/pasted_attachment_and_privacy_test.dart".to_owned(),
        "docs/specs/01-history-and-storage.md".to_owned(),
        "apps/bistre_app/android/app/src/test/kotlin/AudioAndMediaTest.kt".to_owned(),
        "crates/bistre-core/src/foo_bar_baz_qux_quux.rs".to_owned(),
    ];
    let mut findings = Vec::new();
    check_file_names_with_lock(&files, None, &mut findings);

    assert!(findings.iter().any(|f| {
        f.file.contains("pasted_attachment_and_privacy_test.dart") && f.message.contains("\"and\"")
    }));
    assert!(findings.iter().any(|f| {
        f.file.contains("pasted_attachment_and_privacy_test.dart") && f.message.contains("chars")
    }));
    assert!(
        findings
            .iter()
            .any(|f| f.file.contains("01-history-and-storage.md") && f.message.contains("\"and\""))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.file.contains("AudioAndMediaTest.kt") && f.message.contains("\"and\""))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.file.contains("foo_bar_baz_qux_quux.rs") && f.message.contains("segments"))
    );
    assert!(!findings.iter().any(|f| f.file.contains("good_name.rs")));
}

#[test]
fn file_name_allowlist_prunes_stale() {
    let mut lock = PolicyLockData::default();
    lock.legacy_file_name_allowlist
        .insert("docs/specs/01-history-and-storage.md".to_owned());
    lock.legacy_file_name_allowlist
        .insert("docs/specs/removed-and-gone.md".to_owned());
    lock.legacy_file_name_allowlist
        .insert("crates/bistre-core/src/clean_name.rs".to_owned());

    let files = vec![
        "docs/specs/01-history-and-storage.md".to_owned(),
        "crates/bistre-core/src/clean_name.rs".to_owned(),
    ];
    let mut findings = Vec::new();
    check_file_names_with_lock(&files, Some(&lock), &mut findings);

    assert!(
        !findings
            .iter()
            .any(|f| f.file == "docs/specs/01-history-and-storage.md")
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "naming-allowlist-stale" && f.message.contains("removed-and-gone"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "naming-allowlist-stale" && f.message.contains("clean_name.rs"))
    );
}

#[test]
fn rust_ident_catches_and_long() -> Result<(), String> {
    let src = r"
// Natural prose with and in comments is always allowed.
struct CleanState;
struct BadAndState;

fn good_helper_name() {}

fn workspace_scan_catches_em_dash_and_allows_ascii_punctuation() {}

fn alpha_beta_gamma_delta_epsilon_zeta_eta() {}

fn very_long_identifier_name_that_exceeds_fifty_characters_limit() {}

impl CleanState {
    fn save_and_reload(&self) {}
}
";
    let ast = syn::parse_file(src).map_err(|e| e.to_string())?;
    let hits = scan_rust_ident_naming("crates/bistre-core/src/sample.rs", &ast);

    assert_eq!(hits.len(), 5);
    assert!(hits.iter().any(|f| f.message.contains("BadAndState")));
    assert!(hits.iter().any(|f| {
        f.message
            .contains("workspace_scan_catches_em_dash_and_allows_ascii_punctuation")
    }));
    assert!(hits.iter().any(|f| {
        f.message
            .contains("alpha_beta_gamma_delta_epsilon_zeta_eta")
    }));
    assert!(hits.iter().any(|f| {
        f.message
            .contains("very_long_identifier_name_that_exceeds_fifty_characters_limit")
    }));
    assert!(hits.iter().any(|f| f.message.contains("save_and_reload")));
    Ok(())
}

#[test]
fn dart_ident_catches_and_ignores_prose() {
    let src = r"
// Comments with natural and phrasing stay allowed.
class CleanPanel {
  void buildPanel() {}
  void loadAndRender() {}
  void veryLongDartMethodNameThatExceedsTheFiftyCharacterLimit() {}
}

class BadAndWidget {}

void test_case_one() {
  test('renders header and footer cleanly', () {
    final msg = 'copy and paste works';
    expect(msg.isNotEmpty, isTrue);
  });
}

void helper_with_and_conjunction() {}
";
    let hits = scan_dart_ident_naming("apps/bistre_app/test/sample_test.dart", src);

    assert_eq!(hits.len(), 4);
    assert!(hits.iter().any(|f| f.message.contains("loadAndRender")));
    assert!(hits.iter().any(|f| {
        f.message
            .contains("veryLongDartMethodNameThatExceedsTheFiftyCharacterLimit")
    }));
    assert!(hits.iter().any(|f| f.message.contains("BadAndWidget")));
    assert!(
        hits.iter()
            .any(|f| f.message.contains("helper_with_and_conjunction"))
    );
}

#[test]
fn ident_allowlist_blocks_new_hits() {
    let rel = "crates/bistre-core/src/legacy.rs".to_owned();
    let files = vec![rel.clone()];
    let mut lock = PolicyLockData::default();
    lock.legacy_ident_naming_allowlist.insert(rel.clone(), 1);

    let mut raw: BTreeMap<String, Vec<Finding>> = BTreeMap::new();
    raw.insert(
        rel.clone(),
        vec![
            Finding::error(&rel, 10, "ident-naming", "hit 1", "fix"),
            Finding::error(&rel, 20, "ident-naming", "hit 2", "fix"),
        ],
    );

    let mut findings = Vec::new();
    let mut infos = Vec::new();
    apply_ident_naming_allowlist(&files, &raw, Some(&lock), &mut findings, &mut infos);
    assert_eq!(findings.len(), 1);
    assert_eq!(findings.first().map(|f| f.line), Some(20));

    let mut clean_findings = Vec::new();
    let mut clean_infos = Vec::new();
    apply_ident_naming_allowlist(
        &files,
        &BTreeMap::new(),
        Some(&lock),
        &mut clean_findings,
        &mut clean_infos,
    );
    assert_eq!(clean_findings.len(), 0);
    assert_eq!(clean_infos.len(), 1);
}

#[test]
fn prose_allows_natural_and() {
    let mut findings = Vec::new();
    check_prose_text(
        "docs/STACK.md",
        "Keep file names short and clear. Comments and docs allow natural and.",
        &mut findings,
    );
    assert_eq!(findings.len(), 0);
}

#[test]
fn camel_and_boundary_precision() {
    assert!(has_forbidden_and_token("AudioAndMediaTest.kt"));
    assert!(has_forbidden_and_token("loadAndSave"));
    assert!(has_forbidden_and_token("foo_and_bar.rs"));
    assert!(has_forbidden_and_token("foo-and-bar.md"));
    assert!(!has_forbidden_and_token("AndroidManifest.xml"));
    assert!(!has_forbidden_and_token("CommandRunner.dart"));
    assert!(!has_forbidden_and_token("sandbox_policy.rs"));
    assert!(!has_forbidden_and_token("standard_theme.dart"));
}

#[test]
fn compiled_ratchets_include_naming() {
    let keys: BTreeSet<&str> = compiled_numeric_ratchets()
        .into_iter()
        .map(|(k, _)| k)
        .collect();
    assert!(keys.contains("max_file_name_len"));
    assert!(keys.contains("max_file_name_segments"));
    assert!(keys.contains("max_ident_len"));
    assert!(keys.contains("max_ident_segments"));
    assert_eq!(MAX_FILE_NAME_LEN, 38);
    assert_eq!(MAX_FILE_NAME_SEGMENTS, 4);
    assert_eq!(MAX_IDENT_LEN, 50);
    assert_eq!(MAX_IDENT_SEGMENTS, 6);
}
