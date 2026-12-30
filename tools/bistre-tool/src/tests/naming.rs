//! Unit tests for repository naming, test-name hygiene, and history-noise guards.

use crate::naming_checks::{check_repo_file_names, scan_history_noise_and_test_names};

#[test]
fn file_name_hygiene_flags_joins_ampersands_wave_labels() {
    let files = vec![
        "docs/CI_RELEASE.md".to_owned(),
        "docs/CI_AND_RELEASE.md".to_owned(),
        "crates/bistre-core/src/a&b.rs".to_owned(),
        concat!("crates/bistre-core/src/wa", "ve_7_cleanup.rs").to_owned(),
        concat!("docs/PR", "_123_notes.md").to_owned(),
    ];
    let mut findings = Vec::new();
    check_repo_file_names(&files, &mut findings);
    assert!(
        findings.iter().all(|f| f.rule == "file-name-hygiene"),
        "unexpected rules: {findings:?}"
    );
    assert_eq!(
        findings.len(),
        4,
        "expected 4 file-name findings: {findings:?}"
    );
}

#[test]
fn history_noise_guard_flags_wave_labels_pr_refs() {
    let src = concat!(
        "// Clean comment\n",
        "// Wa",
        "ve 69 refactor\n",
        "// See P",
        "R #1234 for context\n",
        "// Upstream flutter/flutter",
        "#97334\n",
    );
    let mut findings = Vec::new();
    scan_history_noise_and_test_names("crates/bistre-core/src/sample.rs", src, &mut findings);
    assert!(
        findings.iter().any(|f| f.rule == "no-wave-label"),
        "expected no-wave-label finding: {findings:?}"
    );
    let pr_count = findings
        .iter()
        .filter(|f| f.rule == "no-pr-reference")
        .count();
    assert_eq!(
        pr_count, 2,
        "expected 2 no-pr-reference findings: {findings:?}"
    );
}

#[test]
fn test_name_hygiene_checks_rust_dart_python() {
    let rust_src = concat!(
        "#[test]\nfn good_test_name() {}\n",
        "#[test]\nfn bad_foo_and_bar() {}\n",
        "#[test]\nfn this_rust_test_name_is_far_too_long_for_the_sixty_four_char_limit_budget() {}\n",
    );
    let mut rs_findings = Vec::new();
    scan_history_noise_and_test_names("crates/bistre-core/src/t.rs", rust_src, &mut rs_findings);
    assert_eq!(
        rs_findings
            .iter()
            .filter(|f| f.rule == "test-name-hygiene")
            .count(),
        2,
        "expected 2 Rust test-name findings: {rs_findings:?}"
    );

    let py_src = "def test_clean_case():\n    pass\ndef test_a_and_b():\n    pass\n";
    let mut py_findings = Vec::new();
    scan_history_noise_and_test_names(".github/scripts/test_sample.py", py_src, &mut py_findings);
    assert_eq!(
        py_findings
            .iter()
            .filter(|f| f.rule == "test-name-hygiene")
            .count(),
        1,
        "expected 1 Python test-name finding: {py_findings:?}"
    );

    let dart_src = concat!(
        "void main() {\n",
        "  test('clean single behavior', () {});\n",
        "  test('bundles one & two', () {});\n",
        "  testWidgets('checks one and two', (tester) async {});\n",
        "}\n",
    );
    let mut dart_findings = Vec::new();
    scan_history_noise_and_test_names(
        "apps/bistre_app/test/sample_test.dart",
        dart_src,
        &mut dart_findings,
    );
    assert_eq!(
        dart_findings
            .iter()
            .filter(|f| f.rule == "test-name-hygiene")
            .count(),
        2,
        "expected 2 Dart test-name findings: {dart_findings:?}"
    );
}
