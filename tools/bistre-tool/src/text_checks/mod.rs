//! Fast text safety checks (zero em-dash, banned approximation phrasing, hardcoded credentials),
//! repository config sync checks, and FFI isolation.

mod config_checks;
mod ffi_isolation;

use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

use crate::Finding;

pub use crate::doc_checks::{check_doc_links, check_doc_refs};
pub use config_checks::{
    check_analysis_options_excludes, check_rust_toolchain_sync, check_version_sync,
};
pub use ffi_isolation::check_ffi_isolation;

static BANNED_PHRASING_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    let pat = concat!(
        "(?i)\\b",
        "good",
        "[\\s\\-\u{2010}\u{2011}\u{2012}\u{2013}\u{2014}\u{2015}]+",
        "enough",
        "\\b"
    );
    match Regex::new(pat) {
        Ok(re) => Some(re),
        Err(_) => None,
    }
});

const BINARY_EXTS: &[&str] = &[
    ".png", ".jpg", ".jpeg", ".webp", ".gif", ".ico", ".icns", ".ttf", ".otf", ".woff", ".woff2",
    ".zip", ".apk", ".so", ".dll", ".exe", ".bin", ".pdf", ".wav", ".mp3", ".mp4", ".ogg", ".flac",
];

pub(crate) const SELF_FILES: &[&str] = &[
    "tools/bistre-tool/src/hardcode_checks.rs",
    "tools/bistre-tool/src/slop_checks/code_comments.rs",
    "tools/bistre-tool/src/slop_checks/mod.rs",
    "tools/bistre-tool/src/text_checks/mod.rs",
];

fn is_scannable_text(rel: &str) -> bool {
    if SELF_FILES.contains(&rel)
        || rel.starts_with("tools/bistre-tool/src/tests/")
        || Path::new(rel)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("lock"))
        || rel.contains("/fixtures/")
        || rel.ends_with("verification-metadata.xml")
    {
        return false;
    }
    !BINARY_EXTS
        .iter()
        .any(|ext| rel.to_ascii_lowercase().ends_with(ext))
}

pub(crate) const AUDITED_ESCAPED_EM_DASH_FILES: &[&str] =
    &["apps/bistre_app/lib/features/chat/timeline/activity_timeline_helpers.dart"];

fn has_forbidden_escaped_em_dash(rel: &str, line: &str) -> bool {
    if AUDITED_ESCAPED_EM_DASH_FILES.contains(&rel) {
        return false;
    }
    let ext = Path::new(rel).extension();
    let is_l10n_json =
        rel.starts_with("l10n/catalog/") && ext.is_some_and(|e| e.eq_ignore_ascii_case("json"));
    let is_dart_prod = rel.starts_with("apps/bistre_app/lib/")
        && ext.is_some_and(|e| e.eq_ignore_ascii_case("dart"));
    let is_rust_prod = rel.starts_with("crates/")
        && ext.is_some_and(|e| e.eq_ignore_ascii_case("rs"))
        && !rel.contains("/tests/")
        && !rel.ends_with("_tests.rs");
    if !(is_l10n_json || is_dart_prod || is_rust_prod) {
        return false;
    }
    let lower = line.to_ascii_lowercase();
    let dart_or_json_escape = ["\\u", "2014"].concat();
    let rust_escape = ["\\u{", "2014}"].concat();
    (is_l10n_json || is_dart_prod) && lower.contains(&dart_or_json_escape)
        || (is_dart_prod || is_rust_prod) && lower.contains(&rust_escape)
}

/// Scans a single file's UTF-8 content for em dashes (`U+2014`), banned vague
/// approximation phrasing, and hardcoded secrets.
pub fn scan_text_file(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if !is_scannable_text(rel) {
        return;
    }
    scan_banned_phrasing(rel, text, findings);
    scan_forbidden_pretty_json(rel, text, findings);
    crate::host_guards::scan_working_set_purge(rel, text, findings);
    crate::hardcode_checks::scan_hardcode_and_motion_guards(rel, text, findings);
    crate::slop_checks::scan_slop_file(rel, text, findings);
    crate::doc_checks::scan_minimal_markdown(rel, text, findings);
    crate::doc_checks::scan_technical_writing(rel, text, findings);
    crate::doc_checks::scan_temporal_labels(rel, text, findings);
    crate::doc_checks::scan_duplicate_mp4_ffmpeg_spec(rel, text, findings);
    crate::doc_checks::scan_retired_dart_refs(rel, text, findings);
    let cred_prefixes: [(String, usize); 5] = [
        (["sk-", "proj-"].concat(), 20),
        (["sk-", "ant-"].concat(), 20),
        (["AI", "zaSy"].concat(), 33),
        (["gh", "p_"].concat(), 36),
        (["github", "_pat_"].concat(), 22),
    ];
    let pk_begin = "-----BEGIN ";
    let pk_end = "PRIVATE KEY-----";

    for (idx, line) in text.lines().enumerate() {
        let line_no = idx + 1;
        if line.contains('\u{2014}') || has_forbidden_escaped_em_dash(rel, line) {
            findings.push(Finding::error(
                rel,
                line_no,
                "no-em-dash",
                "Forbidden em dash (U+2014) found; use a hyphen, colon, or parentheses instead.",
                "Replace U+2014 with plain ASCII punctuation (see `SOUL.md` punctuation rule and `CONTRIBUTING.md`).",
            ));
        }
        if line.contains(pk_begin) && line.contains(pk_end) {
            findings.push(Finding::error(
                rel,
                line_no,
                "secret-leak",
                "Possible PEM private key header committed to repository.",
                "Remove private keys from tracked files (see `docs/ARCHITECTURE.md` Secret vault).",
            ));
        }
        for (prefix, min_tail) in &cred_prefixes {
            if let Some(pos) = line.find(prefix.as_str()) {
                let tail_start = pos + prefix.len();
                let tail_len = line.get(tail_start..).map_or(0, |s| {
                    s.bytes()
                        .take_while(|b| b.is_ascii_alphanumeric() || *b == b'_' || *b == b'-')
                        .count()
                });
                if tail_len >= *min_tail {
                    findings.push(Finding::error(
                        rel,
                        line_no,
                        "secret-leak",
                        format!("Possible hardcoded credential matching `{prefix}...`."),
                        "Remove secrets and load them from the OS vault or environment (see `docs/ARCHITECTURE.md` Secret vault).",
                    ));
                }
            }
        }
    }
}

fn scan_forbidden_pretty_json(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let is_prod_crate_rs = rel.starts_with("crates/")
        && rel.contains("/src/")
        && Path::new(rel)
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("rs"))
        && !rel.contains("/tests/")
        && !rel.ends_with("_tests.rs");
    if !is_prod_crate_rs {
        return;
    }
    let to_str_pretty = ["to_string_", "pretty"].concat();
    let to_vec_pretty = ["to_vec_", "pretty"].concat();
    for (idx, line) in crate::checks::strip_inline_cfg_test(text)
        .lines()
        .enumerate()
    {
        let trimmed = line.trim_start();
        if trimmed.starts_with("//") {
            continue;
        }
        if line.contains(&to_str_pretty) || line.contains(&to_vec_pretty) {
            findings.push(Finding::error(
                rel,
                idx + 1,
                "no-pretty-json",
                "Forbidden `serde_json::to_*_pretty` call in production crate source.",
                "Use compact `serde_json::to_string`/`to_vec` for internal paths or `bistre_protocol::indent_compact_json` for human-readable exports.",
            ));
        }
    }
}

fn scan_banned_phrasing(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if !crate::doc_checks::is_scoped_doc(rel) {
        return;
    }
    let Some(re) = BANNED_PHRASING_RE.as_ref() else {
        return;
    };
    for m in re.find_iter(text) {
        let line_no = text.get(..m.start()).map_or(1, |prefix| {
            prefix.bytes().filter(|&b| b == b'\n').count() + 1
        });
        findings.push(Finding::error(
            rel,
            line_no,
            "no-buzzword-phrasing",
            "Forbidden vague approximation phrasing found.",
            "Replace with concrete engineering language naming exact ground-truth metrics or sources (see `SOUL.md`).",
        ));
    }
}
