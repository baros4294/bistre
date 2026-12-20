//! Per-file Flutter & Rust test-hygiene checks (temporal labels, sleeps, gateway allowlist,
//! single-test SLOC/assertion bounds, Flutter assertion density, and test model literals).

use std::collections::BTreeMap;
use std::sync::LazyLock;

use regex::Regex;

use crate::Finding;
use crate::guard::fs_util::{has_ext_ci, lazy_re, line_number_at};
use crate::guard::gates::dart_scanner::find_dart_record_matcher_lines;
use crate::guard::gates::test_bounds::{
    check_dart_single_test_bounds, check_flutter_assertion_density, check_rust_single_test_bounds,
};
use crate::guard::gates::test_pyramid::is_flutter_shard_entrypoint;
use crate::guard::source_scanner::is_ident_byte;
use crate::workspace_scan::EXACT_GENERATED_FILES;

const SUPPORT_EXPECT_ALLOWLIST: &[&str] = &[
    "apps/bistre_app/test/support/gallery_harness.dart",
    "apps/bistre_app/test/support/gallery_scenes.dart",
];
const GATEWAY_TEST_ALLOWLIST: &[&str] = &[
    "apps/bistre_app/test/support/recording_stub_gateway.dart",
    "apps/bistre_app/test/support/gallery_gateway.dart",
];
const L10N_DOTDOT_ALLOWLIST: &[&str] = &[
    "apps/bistre_app/test/support/gallery_harness.dart",
    "apps/bistre_app/test/support/shell_harness.dart",
];

static RE_TEMPORAL_FILE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    let p = [
        r"(?i)(?:^|[/_-])(?:",
        "wa",
        r"ve\d+|v\d{3}|pol",
        "ish|regres",
        "sion|aud",
        "it|par",
        "ity|q",
        r"ol)(?:[._-]|$)",
    ]
    .concat();
    match Regex::new(&p) {
        Ok(r) => Some(r),
        Err(_) => None,
    }
});
static RE_TEMPORAL_HINT: LazyLock<Option<Regex>> = LazyLock::new(|| {
    let p = [r"\b(?:", "Wa", r"ve\s+\d+|v\d{3})\b"].concat();
    match Regex::new(&p) {
        Ok(r) => Some(r),
        Err(_) => None,
    }
});
static RE_TEMPORAL_COMMENT: LazyLock<Option<Regex>> = LazyLock::new(|| {
    let p = [r"(?://|/\*|\*)[^\n]*(?:\b", "Wa", r"ve\s+\d+\b|\bv\d{3}\b)"].concat();
    match Regex::new(&p) {
        Ok(r) => Some(r),
        Err(_) => None,
    }
});
static RE_MODEL_HINT: LazyLock<Option<Regex>> = LazyLock::new(|| {
    let p = [
        r"(?:",
        "g",
        "pt|cl",
        "aude|gem",
        "ini|mis",
        "tral|deep",
        "seek|gr",
        "ok|o[134])-|ll",
        "ama|qw",
        "en",
    ]
    .concat();
    match Regex::new(&p) {
        Ok(r) => Some(r),
        Err(_) => None,
    }
});
static RE_TEST_MODEL_LIT: LazyLock<Option<Regex>> = LazyLock::new(|| {
    let p = [
        r#"["'`]"#,
        "(?:",
        "g",
        "pt-[0-9]|o[134]-(?:mini|pro)|cl",
        "aude-(?:[0-9]|opus|sonnet|haiku)|gem",
        "ini-[0-9]|ll",
        "ama-?[0-9]|mis",
        "tral-(?:large|small|medium)|deep",
        "seek-(?:chat|r1|v[0-9])|gr",
        "ok-[0-9]|qw",
        "en[0-9])",
    ]
    .concat();
    match Regex::new(&p) {
        Ok(r) => Some(r),
        Err(_) => None,
    }
});

lazy_re!(
    RE_PUMP_SLEEP,
    r"pump\s*\(\s*(?:const\s+)?Duration\s*\(\s*seconds\s*:\s*([2-9]|[1-9]\d+)\s*\)"
);
lazy_re!(RE_FUTURE_DELAYED, r"\bFuture(?:<[^>]+>)?\.delayed\s*\(");
lazy_re!(
    RE_GATEWAY_IMPL,
    r"\b(?:implements|extends)\s+BistreEngineGateway\b"
);
lazy_re!(RE_SUPPORT_EXPECT, r"\b(?:expect|expectLater|verify)\s*\(");

/// Scans one Flutter test/lib or Rust file for per-file test-hygiene rules.
pub(crate) fn scan_test_hygiene_file(
    rel: &str,
    content: &str,
    raw_hits: &mut BTreeMap<String, Vec<Finding>>,
) {
    if EXACT_GENERATED_FILES.contains(&rel)
        || rel.starts_with("tools/bistre_guard/test/")
        || rel.starts_with("tools/bistre_lints/test/")
    {
        return;
    }
    let is_flutter_test = rel.starts_with("apps/bistre_app/test/") && has_ext_ci(rel, "dart");
    let is_flutter_support =
        rel.starts_with("apps/bistre_app/test/support/") && has_ext_ci(rel, "dart");
    let is_rust = rel.starts_with("crates/") && has_ext_ci(rel, "rs");
    let is_dart_lib = rel.starts_with("apps/bistre_app/lib/") && has_ext_ci(rel, "dart");
    if !(is_flutter_test || is_rust || is_dart_lib) {
        return;
    }

    check_temporal_labels(rel, content, is_flutter_test, is_rust, raw_hits);
    if is_flutter_test {
        scan_flutter_test_lines(rel, content, is_flutter_support, raw_hits);
        scan_flutter_sleeps_and_gateway(rel, content, raw_hits);
        if rel.ends_with("_test.dart") && !is_flutter_shard_entrypoint(rel) {
            check_dart_single_test_bounds(rel, content, raw_hits);
            check_flutter_assertion_density(rel, content, raw_hits);
        }
    }
    if is_rust {
        scan_rust_test_file(rel, content, raw_hits);
    }
}

fn check_temporal_labels(
    rel: &str,
    content: &str,
    is_flutter_test: bool,
    is_rust: bool,
    raw_hits: &mut BTreeMap<String, Vec<Finding>>,
) {
    if (is_flutter_test && rel.ends_with("_test.dart"))
        || (is_rust
            && (rel.contains("/tests/")
                || rel.ends_with("_tests.rs")
                || rel.ends_with("/tests.rs")))
    {
        let base = rel.rsplit('/').next().unwrap_or(rel);
        if RE_TEMPORAL_FILE
            .as_ref()
            .is_some_and(|re| re.is_match(base))
        {
            push_raw(
                raw_hits,
                rel,
                "temporal-label",
                1,
                format!("uses a temporal test filename (`{base}`); name by domain behavior."),
                "Rename test file after the domain behavior it verifies.",
            );
        }
    }
    if RE_TEMPORAL_HINT
        .as_ref()
        .is_some_and(|re| re.is_match(content))
        && RE_TEMPORAL_COMMENT
            .as_ref()
            .is_some_and(|re| re.is_match(content))
    {
        for (i, line) in content.split('\n').enumerate() {
            if RE_TEMPORAL_COMMENT
                .as_ref()
                .is_some_and(|re| re.is_match(line))
            {
                push_raw(
                    raw_hits,
                    rel,
                    "temporal-label",
                    i + 1,
                    "contains temporal milestone comment.".to_owned(),
                    "Replace milestone labels with domain behavior descriptions.",
                );
            }
        }
    }
}

fn scan_flutter_test_lines(
    rel: &str,
    content: &str,
    is_flutter_support: bool,
    raw_hits: &mut BTreeMap<String, Vec<Finding>>,
) {
    let check_support = is_flutter_support && !SUPPORT_EXPECT_ALLOWLIST.contains(&rel);
    let check_dotdot = content.contains("../../");
    let check_model = has_model_literal(content);
    if !check_support && !check_dotdot && !check_model {
        return;
    }
    for (i, line) in content.split('\n').enumerate() {
        if line.trim_start().starts_with("//") {
            continue;
        }
        if check_support
            && RE_SUPPORT_EXPECT
                .as_ref()
                .is_some_and(|re| re.is_match(line))
        {
            push_raw(
                raw_hits,
                rel,
                "test-support-assertion",
                i + 1,
                "calls expect/verify inside `apps/bistre_app/test/support/`.".to_owned(),
                "Keep assertions in `*_test.dart` files rather than `test/support/`.",
            );
        }
        if check_dotdot && line.contains("../../") {
            let allowed =
                L10N_DOTDOT_ALLOWLIST.contains(&rel) && line.contains("../../l10n/catalog");
            if !allowed {
                push_raw(
                    raw_hits,
                    rel,
                    "test-hygiene",
                    i + 1,
                    "reads outside `apps/bistre_app/` via `../../` in a test.".to_owned(),
                    "Keep Flutter tests self-contained without `../../` filesystem escapes.",
                );
            }
        }
        if check_model
            && RE_TEST_MODEL_LIT
                .as_ref()
                .is_some_and(|re| re.is_match(line))
        {
            push_raw(
                raw_hits,
                rel,
                "hardcoded-model",
                i + 1,
                "hardcodes a commercial model ID in test code; use synthetic `test-*` fixtures."
                    .to_owned(),
                "Use timeless synthetic fixture IDs (`test-chat-model`, `test-reasoning-model`).",
            );
        }
    }
}

fn scan_flutter_sleeps_and_gateway(
    rel: &str,
    content: &str,
    raw_hits: &mut BTreeMap<String, Vec<Finding>>,
) {
    if content.contains("Duration")
        && let Some(re) = RE_PUMP_SLEEP.as_ref()
    {
        for m in re.find_iter(content) {
            push_raw(
                raw_hits,
                rel,
                "test-sleep",
                line_number_at(content, m.start()),
                format!("uses magic sleep `{}` (seconds >= 2).", m.as_str()),
                "Drive timers or FakeAsync explicitly instead of multi-second pump sleeps.",
            );
        }
    }
    if content.contains(".delayed")
        && let Some(re) = RE_FUTURE_DELAYED.as_ref()
    {
        for m in re.find_iter(content) {
            let after = content.get(m.end()..).unwrap_or("").trim_start();
            let is_zero = after
                .strip_prefix("Duration.zero")
                .is_some_and(|t| !t.as_bytes().first().is_some_and(|&b| is_ident_byte(b)));
            if !is_zero {
                push_raw(
                    raw_hits,
                    rel,
                    "test-sleep",
                    line_number_at(content, m.start()),
                    "uses raw `Future.delayed` in a Flutter test.".to_owned(),
                    "Use deterministic completers or `Duration.zero` instead of wall-clock sleeps.",
                );
            }
        }
    }
    if !GATEWAY_TEST_ALLOWLIST.contains(&rel)
        && content.contains("BistreEngineGateway")
        && let Some(re) = RE_GATEWAY_IMPL.as_ref()
    {
        for m in re.find_iter(content) {
            push_raw(
                raw_hits,
                rel,
                "test-gateway",
                line_number_at(content, m.start()),
                format!(
                    "directly `{}` outside RecordingStubGateway/GalleryGateway.",
                    m.as_str()
                ),
                "Reuse RecordingStubGateway instead of custom BistreEngineGateway subclasses.",
            );
        }
    }
    if content.contains("expect(") {
        for hit_line in find_dart_record_matcher_lines(content) {
            push_raw(
                raw_hits,
                rel,
                "record-matcher",
                hit_line,
                "embeds a Matcher inside a Dart Record in `expect(...)`.".to_owned(),
                "Assert each field with its own `expect(...)` instead of putting Matchers inside Records.",
            );
        }
    }
}

fn scan_rust_test_file(rel: &str, content: &str, raw_hits: &mut BTreeMap<String, Vec<Finding>>) {
    if has_model_literal(content) {
        for (i, line) in content.split('\n').enumerate() {
            if !line.trim_start().starts_with("//")
                && RE_TEST_MODEL_LIT
                    .as_ref()
                    .is_some_and(|re| re.is_match(line))
            {
                push_raw(raw_hits, rel, "hardcoded-model", i + 1, "hardcodes a commercial model ID in Rust test/source; use synthetic `test-*` fixtures.".to_owned(), "Use synthetic fixture IDs (`test-chat-model`, `test-reasoning-model`).");
            }
        }
    }
    check_rust_single_test_bounds(rel, content, raw_hits);
}

fn has_model_literal(content: &str) -> bool {
    RE_MODEL_HINT
        .as_ref()
        .is_some_and(|re| re.is_match(content))
        && RE_TEST_MODEL_LIT
            .as_ref()
            .is_some_and(|re| re.is_match(content))
}

pub(crate) fn push_raw(
    raw_hits: &mut BTreeMap<String, Vec<Finding>>,
    rel: &str,
    rule: &str,
    line: usize,
    message: String,
    fix_hint: &str,
) {
    raw_hits
        .entry(format!("{rel}::{rule}"))
        .or_default()
        .push(Finding::error(rel, line, rule, message, fix_hint));
}
