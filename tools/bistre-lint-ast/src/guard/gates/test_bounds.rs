//! Single-test SLOC/assertion granularity bounds and Flutter test assertion-density checks.

use std::collections::BTreeMap;

use crate::Finding;
use crate::guard::fs_util::{lazy_re, line_number_at};
use crate::guard::gates::dart_scanner::match_dart_balanced_paren;
use crate::guard::gates::test_hygiene::push_raw;
use crate::guard::policy_lock::{
    MAX_SINGLE_TEST_ASSERTIONS, MAX_SINGLE_TEST_SLOC, MIN_FLUTTER_TEST_ASSERTIONS_PER_100_SLOC,
    MIN_SINGLE_TEST_ASSERTIONS,
};
use crate::guard::sloc::{
    collect_dart_assertion_helper_names, collect_rust_assertion_helper_names,
    count_assertion_helper_calls, count_assertions_in_test_source, count_executable_sloc,
};
use crate::guard::source_scanner::extract_rust_test_blocks;

const MIN_SLOC_FOR_DENSITY: usize = 60;

const DENSITY_EXEMPT_TESTS: &[&str] = &[
    "apps/bistre_app/test/gallery_test.dart",
    "apps/bistre_app/test/perf/streaming_frame_probe_test.dart",
];

lazy_re!(RE_DART_TEST_CALL, r"(?:^|[^\w.])(?:test|testWidgets)\s*\(");

pub(crate) fn check_rust_single_test_bounds(
    rel: &str,
    content: &str,
    raw_hits: &mut BTreeMap<String, Vec<Finding>>,
) {
    if !content.contains("test]") && !content.contains("::test") {
        return;
    }
    let helpers = collect_rust_assertion_helper_names(content);
    for block in extract_rust_test_blocks(content) {
        let sloc = count_executable_sloc(&block.body, true, false);
        let asserts = count_assertions_in_test_source(&block.body, true)
            + count_assertion_helper_calls(&block.body, &helpers, true);
        if !block.should_panic && asserts < MIN_SINGLE_TEST_ASSERTIONS {
            push_raw(
                raw_hits,
                rel,
                "test-bounds",
                block.start_line,
                format!(
                    "`#[test] fn {}` has {asserts} assertions (< {MIN_SINGLE_TEST_ASSERTIONS} floor).",
                    block.name
                ),
                "Add meaningful behavioral assertions (>= 1 non-commented assertion per test).",
            );
        }
        if sloc > MAX_SINGLE_TEST_SLOC {
            push_raw(
                raw_hits,
                rel,
                "test-bounds",
                block.start_line,
                format!(
                    "`#[test] fn {}` is {sloc} executable SLOC (> {MAX_SINGLE_TEST_SLOC} cap).",
                    block.name
                ),
                "Split large test functions into focused single-behavior tests (<= 100 executable SLOC).",
            );
        }
        if asserts > MAX_SINGLE_TEST_ASSERTIONS {
            push_raw(
                raw_hits,
                rel,
                "test-bounds",
                block.start_line,
                format!(
                    "`#[test] fn {}` has {asserts} assertions (> {MAX_SINGLE_TEST_ASSERTIONS} cap).",
                    block.name
                ),
                "Split multi-scenario test blocks into focused tests (<= 20 assertions).",
            );
        }
    }
}

pub(crate) fn check_dart_single_test_bounds(
    rel: &str,
    content: &str,
    raw_hits: &mut BTreeMap<String, Vec<Finding>>,
) {
    let helpers = collect_dart_assertion_helper_names(content);
    let Some(re) = RE_DART_TEST_CALL.as_ref() else {
        return;
    };
    let bytes = content.as_bytes();
    for m in re.find_iter(content) {
        let Some(rel_open) = content.get(m.start()..).and_then(|s| s.find('(')) else {
            continue;
        };
        let open_paren = m.start() + rel_open;
        let close_end = match_dart_balanced_paren(bytes, open_paren);
        let call_text = content.get(m.start()..close_end).unwrap_or("");
        let start_line = line_number_at(content, m.start());
        let sloc = count_executable_sloc(call_text, false, false);
        let asserts = count_assertions_in_test_source(call_text, false)
            + count_assertion_helper_calls(call_text, &helpers, false);
        if asserts < MIN_SINGLE_TEST_ASSERTIONS {
            push_raw(
                raw_hits,
                rel,
                "test-bounds",
                start_line,
                format!(
                    "Dart test block has {asserts} assertions (< {MIN_SINGLE_TEST_ASSERTIONS} floor)."
                ),
                "Add meaningful behavioral assertions (>= 1 non-commented assertion per test).",
            );
        }
        if sloc > MAX_SINGLE_TEST_SLOC {
            push_raw(
                raw_hits,
                rel,
                "test-bounds",
                start_line,
                format!(
                    "Dart test block is {sloc} executable SLOC (> {MAX_SINGLE_TEST_SLOC} cap)."
                ),
                "Split oversized test blocks into focused <= 100-SLOC test cases.",
            );
        }
        if asserts > MAX_SINGLE_TEST_ASSERTIONS {
            push_raw(
                raw_hits,
                rel,
                "test-bounds",
                start_line,
                format!(
                    "Dart test block has {asserts} assertions (> {MAX_SINGLE_TEST_ASSERTIONS} cap)."
                ),
                "Split mega-tests into focused <= 20-assertion test cases.",
            );
        }
    }
}

pub(crate) fn check_flutter_assertion_density(
    rel: &str,
    content: &str,
    raw_hits: &mut BTreeMap<String, Vec<Finding>>,
) {
    if DENSITY_EXEMPT_TESTS.contains(&rel) {
        return;
    }
    let sloc = count_executable_sloc(content, false, false);
    if sloc < MIN_SLOC_FOR_DENSITY
        || !RE_DART_TEST_CALL
            .as_ref()
            .is_some_and(|re| re.is_match(content))
    {
        return;
    }
    let helpers = collect_dart_assertion_helper_names(content);
    let asserts = count_assertions_in_test_source(content, false)
        + count_assertion_helper_calls(content, &helpers, false);
    if asserts * 100 < sloc * MIN_FLUTTER_TEST_ASSERTIONS_PER_100_SLOC {
        let tenths = (asserts * 1000) / sloc;
        push_raw(
            raw_hits,
            rel,
            "test-density",
            1,
            format!(
                "has {asserts} assertion(s) across {sloc} SLOC ({}.{}/100 SLOC < {MIN_FLUTTER_TEST_ASSERTIONS_PER_100_SLOC}/100 SLOC floor).",
                tenths / 10,
                tenths % 10
            ),
            "Tighten test setup or increase behavioral assertions to >= 3 per 100 SLOC.",
        );
    }
}
