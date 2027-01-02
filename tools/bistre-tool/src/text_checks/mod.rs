//! Fast text safety checks (zero em-dash, hardcoded credentials),
//! repository config sync checks, and FFI/crate dependency-graph isolation.

mod config_checks;
mod ffi_isolation;
mod filename_checks;
pub(crate) mod fn_name_checks;

use std::path::Path;

use crate::Finding;
use crate::scan_util::{is_binary_ext, is_prod_dart_file, is_prod_rust_crate_file};

pub use config_checks::{check_internal_version_locks, check_version_sync};
#[cfg(test)]
pub(crate) use ffi_isolation::check_android_ffi_tree;
pub use ffi_isolation::check_ffi_isolation;
pub use filename_checks::check_filename;

const SELF_FILES: &[&str] = &["tools/bistre-tool/src/text_checks/mod.rs"];

fn is_scannable_text(rel: &str) -> bool {
    if SELF_FILES.contains(&rel) {
        return false;
    }
    if rel.starts_with("tools/bistre-tool/src/tests/")
        || Path::new(rel)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("lock"))
        || rel.contains("/fixtures/")
        || rel.ends_with("verification-metadata.xml")
    {
        return false;
    }
    !is_binary_ext(rel)
}

const AUDITED_ESCAPED_EM_DASH_FILES: &[&str] =
    &["apps/bistre_app/lib/features/chat/timeline/activity_timeline_helpers.dart"];

fn has_forbidden_escaped_em_dash(
    rel: &str,
    line: &str,
    is_l10n_json: bool,
    is_dart_prod: bool,
    is_rust_prod: bool,
) -> bool {
    if !line.contains("2014") {
        return false;
    }
    let lower = line.to_ascii_lowercase();
    let dart_or_json_escape = ["\\u", "2014"].concat();
    let rust_escape = ["\\u{", "2014}"].concat();
    let matched = (is_l10n_json || is_dart_prod) && lower.contains(&dart_or_json_escape)
        || (is_dart_prod || is_rust_prod) && lower.contains(&rust_escape);
    matched && !AUDITED_ESCAPED_EM_DASH_FILES.contains(&rel)
}

/// Scans a single file's UTF-8 content for em dashes (`U+2014`), working-set purges,
/// and hardcoded secrets.
pub fn scan_text_file(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if !is_scannable_text(rel) {
        return;
    }
    crate::host_guards::scan_working_set_purge(rel, text, findings);
    crate::host_guards::scan_win_comctl_ordinals(rel, text, findings);
    crate::test_signal_checks::check_dart_test_hardcoded_models(rel, text, findings);
    fn_name_checks::check_script_fn_names(rel, text, findings);

    let ext = Path::new(rel).extension();
    let is_l10n_json =
        rel.starts_with("l10n/catalog/") && ext.is_some_and(|e| e.eq_ignore_ascii_case("json"));
    let is_dart_prod = is_prod_dart_file(rel);
    let is_rust_prod = is_prod_rust_crate_file(rel);
    let check_escaped_em_dash =
        (is_l10n_json || is_dart_prod || is_rust_prod) && text.contains("2014");
    let has_em_dash = text.contains('\u{2014}');
    let pk_begin = "-----BEGIN ";
    let pk_end = "PRIVATE KEY-----";
    let has_pk = text.contains(pk_end);

    let cred_prefixes: [(String, usize); 5] = [
        (["sk-", "proj-"].concat(), 20),
        (["sk-", "ant-"].concat(), 20),
        (["AI", "zaSy"].concat(), 33),
        (["gh", "p_"].concat(), 36),
        (["github", "_pat_"].concat(), 22),
    ];
    let has_cred = cred_prefixes
        .iter()
        .any(|(prefix, _)| text.contains(prefix.as_str()));

    if !has_em_dash && !check_escaped_em_dash && !has_pk && !has_cred {
        return;
    }

    for (idx, line) in text.lines().enumerate() {
        let line_no = idx + 1;
        if (has_em_dash && line.contains('\u{2014}'))
            || (check_escaped_em_dash
                && has_forbidden_escaped_em_dash(
                    rel,
                    line,
                    is_l10n_json,
                    is_dart_prod,
                    is_rust_prod,
                ))
        {
            findings.push(Finding::error(
                rel,
                line_no,
                "no-em-dash",
                "Forbidden em dash: U+2014 (or escaped `\\u2014`) found in tracked text.",
                "Replace U+2014 with plain ASCII punctuation such as a hyphen, colon, or parentheses (see `SOUL.md`).",
            ));
        }
        if has_pk && line.contains(pk_begin) && line.contains(pk_end) {
            findings.push(Finding::error(
                rel,
                line_no,
                "secret-leak",
                "Committed private key: PEM private key header detected in tracked repository file.",
                "Remove private keys from tracked files and load them from the OS vault (see `docs/ARCHITECTURE.md`).",
            ));
        }
        if has_cred {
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
                            format!(
                                "Hardcoded credential leak: token matching `{prefix}...` found in tracked source."
                            ),
                            "Remove secrets from tracked files and load them from the OS vault or environment (see `docs/ARCHITECTURE.md`).",
                        ));
                    }
                }
            }
        }
    }
}
