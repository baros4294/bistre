//! Spec 09 i18n parity rules plus `CONTRIBUTING.md`, `justfile`, and `Cargo.toml` build-doc rules.

use crate::Finding;
use crate::guard::fs_util::{lazy_re, line_number_at};

use super::extractors::{
    count_flutter_shard_suites, extract_hardcoded_ui_string_targets,
    extract_l10n_catalog_entry_count, extract_mutants_pr_paths, extract_release_daemon_opt_level,
    find_line_containing, parse_usize_opt, yaml_has_job,
};
use super::rules_runtime_and_fgs::SPEC_11_PATH;
use super::{DocCache, push_err, push_parse_error};

const SPEC_09_PATH: &str = "docs/specs/09-i18n-and-ai-translation.md";
const CONTRIBUTING_PATH: &str = "CONTRIBUTING.md";
const JUSTFILE_PATH: &str = "justfile";
const CARGO_TOML_PATH: &str = "Cargo.toml";

const HARDCODED_LINT_SRC: &str = "tools/bistre_lints/lib/src/forbid_hardcoded_ui_strings.dart";
const MUTANTS_WORKFLOW_SRC: &str = ".github/workflows/mutants.yml";
const MUTANTS_TARGETS_SRC: &str = ".github/mutants-targets.txt";

const L10N_CATALOGS: &[&str] = &[
    "l10n/catalog/en.bistre-l10n.json",
    "l10n/catalog/vi.bistre-l10n.json",
    "l10n/catalog/ar.bistre-l10n.json",
];

const FLUTTER_SHARDS: &[&str] = &[
    "apps/bistre_app/test/shards/shard_1_test.dart",
    "apps/bistre_app/test/shards/shard_2_test.dart",
    "apps/bistre_app/test/shards/shard_3_test.dart",
    "apps/bistre_app/test/shards/shard_4_test.dart",
];

lazy_re!(RE_SPEC09_KEY_COUNT, r"`([0-9,]+)`\s+keys\s+each");
lazy_re!(
    RE_JUST_FLUTTER_SUITES,
    r"(?m)^#\s*Run all\s+(\d+)\s+non-gallery Flutter test suites"
);
lazy_re!(
    RE_SPEC11_TARGET_BUDGET,
    r"`target/`\s*\(all Cargo profiles\)\s*\|\s*≤\s*(\d+\.\d+)\s*GiB"
);
lazy_re!(
    RE_CARGO_TARGET_BUDGET,
    r"within the\s+(\d+\.\d+)\s*GiB\s+budget"
);
lazy_re!(
    RE_CARGO_DAEMON_OPT_COMMENT,
    r#"\[profile\.release-daemon\][^\n]*opt-level\s*=\s*"([^"]+)""#
);

pub(super) fn run_build_and_i18n_rules(docs: &mut DocCache<'_>, findings: &mut Vec<Finding>) {
    check_spec09_i18n(docs, findings);
    check_contributing_mutants(docs, findings);
    check_justfile_flutter_shards(docs, findings);
    check_cargo_toml_comments(docs, findings);
}

fn check_spec09_i18n(docs: &mut DocCache<'_>, findings: &mut Vec<Finding>) {
    let Some(spec09) = docs.get_owned(SPEC_09_PATH) else {
        return;
    };
    if let Some(lint_src) = docs.get_owned(HARDCODED_LINT_SRC) {
        let targets = extract_hardcoded_ui_string_targets(&lint_src);
        if targets.is_empty() {
            push_parse_error(
                HARDCODED_LINT_SRC,
                "positionalTextTargets/namedStringArgs",
                findings,
            );
        } else {
            let line =
                find_line_containing(&spec09, "bistre_forbid_hardcoded_ui_strings").unwrap_or(1);
            for widget in &targets {
                if !spec09.contains(&format!("`{widget}`")) {
                    push_err(
                        SPEC_09_PATH,
                        line,
                        format!(
                            "Spec 09 omits widget target `{widget}` enforced by `{HARDCODED_LINT_SRC}` ({} total targets).",
                            targets.len()
                        ),
                        format!(
                            "Add `{widget}` to Spec 09 §1 so all {} lint targets are documented.",
                            targets.len()
                        ),
                        findings,
                    );
                }
            }
        }
    }
    let mut counts = Vec::new();
    for &cat_path in L10N_CATALOGS {
        let Some(cat_text) = docs.get_owned(cat_path) else {
            continue;
        };
        match extract_l10n_catalog_entry_count(&cat_text) {
            Some(n) => counts.push((cat_path, n)),
            None => push_parse_error(cat_path, "entries", findings),
        }
    }
    if let Some(&(_, expected_keys)) = counts.first() {
        let caps = RE_SPEC09_KEY_COUNT
            .as_ref()
            .and_then(|re| re.captures(&spec09));
        match caps.and_then(|c| c.get(1)) {
            Some(m) => {
                if parse_usize_opt(m.as_str()) != Some(expected_keys) {
                    push_err(
                        SPEC_09_PATH,
                        line_number_at(&spec09, m.start()),
                        format!(
                            "Spec 09 documents `{}` l10n keys per catalog, but live catalogs contain {expected_keys} keys.",
                            m.as_str()
                        ),
                        format!("Update Spec 09 catalog key count to `{expected_keys}`."),
                        findings,
                    );
                }
            }
            None => push_err(
                SPEC_09_PATH,
                1,
                format!("Spec 09 is missing documented catalog key count ({expected_keys} keys)."),
                format!("Document `{expected_keys}` keys each in Spec 09 §3."),
                findings,
            ),
        }
    }
}

fn check_contributing_mutants(docs: &mut DocCache<'_>, findings: &mut Vec<Finding>) {
    let (Some(wf_text), Some(contrib)) = (
        docs.get_owned(MUTANTS_WORKFLOW_SRC),
        docs.get_owned(CONTRIBUTING_PATH),
    ) else {
        return;
    };
    let pr_paths = extract_mutants_pr_paths(&wf_text);
    if pr_paths.is_empty() {
        push_parse_error(MUTANTS_WORKFLOW_SRC, "on.pull_request.paths", findings);
        return;
    }
    let line = find_line_containing(&contrib, "### Local Mutation Testing").unwrap_or(1);
    if pr_paths.iter().any(|p| p == MUTANTS_TARGETS_SRC) {
        if !contrib.contains(MUTANTS_TARGETS_SRC) {
            push_err(
                CONTRIBUTING_PATH,
                line,
                format!(
                    "CONTRIBUTING.md omits `{MUTANTS_TARGETS_SRC}` manifest configured in `{MUTANTS_WORKFLOW_SRC}`."
                ),
                format!(
                    "Reference `{MUTANTS_TARGETS_SRC}` in the Local Mutation Testing section of CONTRIBUTING.md."
                ),
                findings,
            );
        }
        if let Some(manifest) = docs.get_owned(MUTANTS_TARGETS_SRC) {
            for raw_line in manifest.lines() {
                let target = raw_line.trim();
                if target.is_empty() || target.starts_with('#') {
                    continue;
                }
                if !pr_paths.iter().any(|p| p == target) {
                    push_err(
                        MUTANTS_WORKFLOW_SRC,
                        1,
                        format!(
                            "`{MUTANTS_WORKFLOW_SRC}` on.pull_request.paths omits manifest target `{target}` from `{MUTANTS_TARGETS_SRC}`."
                        ),
                        format!(
                            "Add `{target}` to `{MUTANTS_WORKFLOW_SRC}` on.pull_request.paths."
                        ),
                        findings,
                    );
                }
            }
        }
    } else {
        for raw_path in &pr_paths {
            let normalized = raw_path.trim_end_matches("/**");
            if !contrib.contains(normalized) {
                push_err(
                    CONTRIBUTING_PATH,
                    line,
                    format!(
                        "CONTRIBUTING.md omits PR mutation path `{normalized}` configured in `{MUTANTS_WORKFLOW_SRC}`."
                    ),
                    format!(
                        "Add `{normalized}` to the Local Mutation Testing section in CONTRIBUTING.md."
                    ),
                    findings,
                );
            }
        }
    }
    if yaml_has_job(&wf_text, "cargo-mutants-windows") && !contrib.contains("cargo-mutants-windows")
    {
        push_err(
            CONTRIBUTING_PATH,
            line,
            format!(
                "CONTRIBUTING.md omits `cargo-mutants-windows` job defined in `{MUTANTS_WORKFLOW_SRC}`."
            ),
            "Document the `cargo-mutants-windows` job in CONTRIBUTING.md Local Mutation Testing.",
            findings,
        );
    }
}

fn check_justfile_flutter_shards(docs: &mut DocCache<'_>, findings: &mut Vec<Finding>) {
    let Some(just_text) = docs.get_owned(JUSTFILE_PATH) else {
        return;
    };
    let mut total_suites = 0usize;
    let mut shards_found = 0usize;
    for &shard_path in FLUTTER_SHARDS {
        if let Some(src) = docs.get_owned(shard_path) {
            shards_found += 1;
            total_suites += count_flutter_shard_suites(&src);
        }
    }
    if shards_found == 0 {
        return;
    }
    let Some(m) = RE_JUST_FLUTTER_SUITES
        .as_ref()
        .and_then(|re| re.captures(&just_text))
        .and_then(|c| c.get(1))
    else {
        return;
    };
    if parse_usize_opt(m.as_str()) != Some(total_suites) {
        push_err(
            JUSTFILE_PATH,
            line_number_at(&just_text, m.start()),
            format!(
                "justfile documents {} non-gallery Flutter test suites, but shard_1..4_test.dart register {total_suites} suites.",
                m.as_str()
            ),
            format!("Update the `test-flutter` comment in justfile to cite {total_suites} suites."),
            findings,
        );
    }
}

fn check_cargo_toml_comments(docs: &mut DocCache<'_>, findings: &mut Vec<Finding>) {
    let Some(cargo_toml) = docs.get_owned(CARGO_TOML_PATH) else {
        return;
    };
    if let Some(spec11) = docs.get_owned(SPEC_11_PATH)
        && let Some(expected_gib) = RE_SPEC11_TARGET_BUDGET
            .as_ref()
            .and_then(|re| re.captures(&spec11))
            .and_then(|c| c.get(1))
            .map(|m| m.as_str())
        && let Some(actual_m) = RE_CARGO_TARGET_BUDGET
            .as_ref()
            .and_then(|re| re.captures(&cargo_toml))
            .and_then(|c| c.get(1))
        && actual_m.as_str() != expected_gib
    {
        push_err(
            CARGO_TOML_PATH,
            line_number_at(&cargo_toml, actual_m.start()),
            format!(
                "Cargo.toml comments cite `{}` GiB target/ budget, disagreeing with Spec 11 `{expected_gib}` GiB.",
                actual_m.as_str()
            ),
            format!("Update Cargo.toml target/ budget comment to `{expected_gib} GiB`."),
            findings,
        );
    }
    if let Some(live_opt) = extract_release_daemon_opt_level(&cargo_toml)
        && let Some(comment_m) = RE_CARGO_DAEMON_OPT_COMMENT
            .as_ref()
            .and_then(|re| re.captures(&cargo_toml))
            .and_then(|c| c.get(1))
        && comment_m.as_str() != live_opt
    {
        push_err(
            CARGO_TOML_PATH,
            line_number_at(&cargo_toml, comment_m.start()),
            format!(
                "Cargo.toml comment cites `[profile.release-daemon]` `opt-level = \"{}\"` but live profile sets `opt-level = \"{live_opt}\"`.",
                comment_m.as_str()
            ),
            format!("Update Cargo.toml comment to `opt-level = \"{live_opt}\"`."),
            findings,
        );
    }
}
