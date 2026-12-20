//! Test retries, unconditional skips, vacuous self-equality, silent Rust skips, tautologies,
//! and `shortcut:` comment contract gates.

use crate::Finding;
use crate::guard::fs_util::{has_ext_ci, lazy_re, line_number_at};

lazy_re!(RE_DART_RETRY, r"\bretry:\s*\d");
lazy_re!(RE_DART_SKIP, r#"\bskip\s*:\s*(?:true|['"])"#);
lazy_re!(
    RE_DART_SELF_EXPECT,
    r"\bexpect\s*\(\s*([A-Za-z_][A-Za-z0-9_]*|\d+)\s*,\s*([A-Za-z_][A-Za-z0-9_]*|\d+)\s*[,)]"
);
lazy_re!(
    RE_RUST_SELF_ASSERT,
    r"\bassert_eq!\s*\(\s*([A-Za-z_][A-Za-z0-9_]*|\d+)\s*,\s*([A-Za-z_][A-Za-z0-9_]*|\d+)\s*[,)]"
);
lazy_re!(RE_NEXTEST_RETRY, r"(?m)^\s*retries\s*=");
lazy_re!(RE_RUST_IGNORE, r"#\[\s*ignore\b");
lazy_re!(
    RE_SILENT_SKIP_OK,
    r"let (\w+) = [^;]*?\.ok\(\);\s*let Some\((?:mut )?\w+\) = (\w+) else \{\s*return\b"
);
lazy_re!(
    RE_SILENT_SKIP_LET_OK,
    r"let Ok\((?:mut )?(\w+)\) = \w+ else \{\s*return\b"
);
lazy_re!(
    RE_DART_TAUTOLOGY,
    r"\bexpect\s*\(\s*(?:true\s*,\s*(?:isTrue|true)|false\s*,\s*(?:isFalse|false))\s*[,)]"
);
lazy_re!(
    RE_RUST_TAUTOLOGY,
    r"\bassert!\s*\(\s*true\s*[,)]|\bassert_eq!\s*\(\s*(?:true\s*,\s*true|false\s*,\s*false)\s*[,)]"
);
lazy_re!(RE_SHORTCUT, r"(?://|#)\s*shortcut:(.*)$");

/// Checks test retries, skips, vacuous self-equality, silent Rust skips, tautologies, and `shortcut:`.
pub(crate) fn check_test_retries_tautologies_and_shortcuts_file(
    rel: &str,
    text: &str,
    findings: &mut Vec<Finding>,
) {
    let is_guard_test = rel.starts_with("tools/bistre_guard/test/")
        || rel == "tools/bistre-lint-ast/src/guard/guard_tests.rs";
    if !is_guard_test && rel.ends_with("_test.dart") {
        check_dart_retries_and_tautologies(rel, text, findings);
    }
    if !is_guard_test && rel.starts_with("crates/") && has_ext_ci(rel, "rs") {
        check_rust_retries_and_tautologies(rel, text, findings);
    }
    if rel.ends_with("nextest.toml")
        && RE_NEXTEST_RETRY
            .as_ref()
            .is_some_and(|re| re.is_match(text))
    {
        findings.push(Finding::error(
            rel,
            1,
            "test-retry",
            "configures nextest retries; find and fix the root cause instead.",
            "Remove `retries =` from nextest.toml and fix the flaky test root cause.",
        ));
    }
    if !is_guard_test
        && has_ext_ci(rel, "rs")
        && text.contains("else {")
        && (text.contains(".ok()") || text.contains("let Ok("))
    {
        check_silent_rust_skips(rel, text, findings);
    }
    if !is_guard_test
        && (has_ext_ci(rel, "rs") || has_ext_ci(rel, "dart"))
        && text.contains("shortcut:")
    {
        check_shortcut_lines(rel, text, findings);
    }
}

fn check_dart_retries_and_tautologies(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if RE_DART_RETRY.as_ref().is_some_and(|re| re.is_match(text)) {
        findings.push(Finding::error(
            rel,
            1,
            "test-retry",
            "retries a test; find and fix the root cause instead.",
            "Remove `retry:` and fix the deterministic root cause.",
        ));
    }
    if RE_DART_SKIP.as_ref().is_some_and(|re| re.is_match(text)) {
        findings.push(Finding::error(
            rel,
            1,
            "test-skip",
            "unconditionally skips a test; fix or remove it instead.",
            "Remove unconditional `skip:` from tests.",
        ));
    }
    if let Some(re) = RE_DART_SELF_EXPECT.as_ref() {
        for caps in re.captures_iter(text) {
            if let (Some(full), Some(a), Some(b)) = (caps.get(0), caps.get(1), caps.get(2))
                && a.as_str() == b.as_str()
            {
                findings.push(Finding::error(
                    rel,
                    line_number_at(text, full.start()),
                    "vacuous-test",
                    format!("compares `{}` to itself.", a.as_str()),
                    "Assert against an expected value rather than comparing a variable to itself.",
                ));
            }
        }
    }
    if text.contains("expect(")
        && (text.contains("true") || text.contains("false"))
        && let Some(re) = RE_DART_TAUTOLOGY.as_ref()
    {
        for m in re.find_iter(text) {
            findings.push(Finding::error(
                rel,
                line_number_at(text, m.start()),
                "weak-test",
                format!(
                    "contains a tautological assertion `{}`; assert observable behavior.",
                    m.as_str()
                ),
                "Replace tautological assertions with observable behavior checks.",
            ));
        }
    }
}

fn check_rust_retries_and_tautologies(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if text.contains("ignore") && RE_RUST_IGNORE.as_ref().is_some_and(|re| re.is_match(text)) {
        findings.push(Finding::error(
            rel,
            1,
            "test-skip",
            "uses #[ignore]; tests must run unconditionally.",
            "Remove `#[ignore]` and make the test run reliably.",
        ));
    }
    if text.contains("assert_eq!")
        && let Some(re) = RE_RUST_SELF_ASSERT.as_ref()
    {
        for caps in re.captures_iter(text) {
            if let (Some(full), Some(a), Some(b)) = (caps.get(0), caps.get(1), caps.get(2))
                && a.as_str() == b.as_str()
            {
                findings.push(Finding::error(
                    rel,
                    line_number_at(text, full.start()),
                    "vacuous-test",
                    format!("compares `{}` to itself.", a.as_str()),
                    "Assert against a distinct expected value.",
                ));
            }
        }
    }
    if text.contains("assert")
        && (text.contains("true") || text.contains("false"))
        && let Some(re) = RE_RUST_TAUTOLOGY.as_ref()
    {
        for m in re.find_iter(text) {
            findings.push(Finding::error(
                rel,
                line_number_at(text, m.start()),
                "weak-test",
                format!(
                    "contains a tautological assertion `{}`; assert observable behavior.",
                    m.as_str()
                ),
                "Replace tautological assertions with observable behavior checks.",
            ));
        }
    }
}

fn check_silent_rust_skips(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if let Some(re) = RE_SILENT_SKIP_OK.as_ref() {
        for caps in re.captures_iter(text) {
            if let (Some(full), Some(a), Some(b)) = (caps.get(0), caps.get(1), caps.get(2))
                && a.as_str() == b.as_str()
            {
                findings.push(Finding::error(
                    rel,
                    line_number_at(text, full.start()),
                    "silent-skip",
                    format!(
                        "`{}` drops its error and returns early; use `?` or handle the error.",
                        a.as_str()
                    ),
                    "Propagate the error with `?` or assert explicitly instead of returning early.",
                ));
            }
        }
    }
    if let Some(re) = RE_SILENT_SKIP_LET_OK.as_ref() {
        for caps in re.captures_iter(text) {
            if let (Some(full), Some(a)) = (caps.get(0), caps.get(1)) {
                findings.push(Finding::error(
                    rel,
                    line_number_at(text, full.start()),
                    "silent-skip",
                    format!(
                        "`{}` drops its error and returns early; use `?` or handle the error.",
                        a.as_str()
                    ),
                    "Propagate the error with `?` or handle the error explicitly.",
                ));
            }
        }
    }
}

fn check_shortcut_lines(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let Some(re) = RE_SHORTCUT.as_ref() else {
        return;
    };
    for (i, line) in text.split('\n').enumerate() {
        let Some(caps) = re.captures(line) else {
            continue;
        };
        let body = caps.get(1).map_or("", |m| m.as_str()).trim();
        let valid = body
            .split_once(',')
            .is_some_and(|(l, r)| !l.trim().is_empty() && !r.trim().is_empty());
        if !valid {
            findings.push(Finding::error(
                rel,
                i + 1,
                "shortcut",
                "must use `shortcut: <limit>, <when to upgrade>`.",
                "Format the comment as `shortcut: <limit>, <when to upgrade>`.",
            ));
        }
    }
}
