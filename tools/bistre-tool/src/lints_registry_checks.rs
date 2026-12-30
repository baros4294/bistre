//! Verifies every `bistre_lints` rule registered in `tools/bistre_lints/lib/`
//! is enabled (`true`) under `plugins.bistre_lints.diagnostics` in root
//! `analysis_options.yaml`, with no missing, disabled, or unknown rules.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

use crate::Finding;
use crate::asset_checks::clean_yaml_scalar;
use crate::doc_checks::{collect_doc_files, extract_inline_code_spans, is_scoped_doc};
use crate::io_util::{collect_files, path_is_dir, path_is_file, read_string_opt};

const RULE_NAME: &str = "bistre-lints-registry-sync";
const ANALYSIS_OPTIONS_REL: &str = "analysis_options.yaml";
const LINTS_LIB_REL: &str = "tools/bistre_lints/lib";
const LINTS_MAIN_REL: &str = "tools/bistre_lints/lib/main.dart";

static REGISTER_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    match Regex::new(r"registry\.registerLintRule\(\s*(?:const\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*\(") {
        Ok(re) => Some(re),
        Err(_) => None,
    }
});

static CLASS_RE: LazyLock<Option<Regex>> =
    LazyLock::new(
        || match Regex::new(r"\bclass\s+([A-Za-z_][A-Za-z0-9_]*)\b") {
            Ok(re) => Some(re),
            Err(_) => None,
        },
    );

static LINT_CODE_RE: LazyLock<Option<Regex>> =
    LazyLock::new(
        || match Regex::new(r#"LintCode\(\s*(?:name\s*:\s*)?['"]([A-Za-z0-9_]+)['"]"#) {
            Ok(re) => Some(re),
            Err(_) => None,
        },
    );

static DOC_LINT_RULE_RE: LazyLock<Option<Regex>> =
    LazyLock::new(
        || match Regex::new(r"\b(bistre_(?:forbid|require)_[A-Za-z0-9_]+)\b") {
            Ok(re) => Some(re),
            Err(_) => None,
        },
    );

/// Cross-checks `registry.registerLintRule(...)` rules and their `LintCode`
/// names in `tools/bistre_lints/lib/` against `plugins.bistre_lints.diagnostics`
/// in root `analysis_options.yaml`.
pub fn check_bistre_lints_registry_sync(repo_root: &Path, findings: &mut Vec<Finding>) {
    let lints_dir = repo_root.join(LINTS_LIB_REL);
    let analysis_path = repo_root.join(ANALYSIS_OPTIONS_REL);
    let has_lints_dir = path_is_dir(&lints_dir);
    let has_analysis = path_is_file(&analysis_path);
    if !has_lints_dir && !has_analysis {
        return;
    }
    if !has_lints_dir {
        return;
    }
    let Some(analysis_text) = read_string_opt(&analysis_path) else {
        findings.push(Finding::error(
            ANALYSIS_OPTIONS_REL,
            1,
            RULE_NAME,
            "Root `analysis_options.yaml` is missing while `tools/bistre_lints/lib/` exists.",
            "Restore root `analysis_options.yaml` with `plugins.bistre_lints.diagnostics` (see `docs/CI_AND_RELEASE.md`).",
        ));
        return;
    };

    let (registered_classes, class_to_code) = scan_bistre_lints_lib(&lints_dir);
    if registered_classes.is_empty() {
        findings.push(Finding::error(
            LINTS_MAIN_REL,
            1,
            RULE_NAME,
            "No `registry.registerLintRule(...)` registrations were found in `tools/bistre_lints/lib/`.",
            "Register every `bistre_lints` rule in `tools/bistre_lints/lib/main.dart` and enable it in `analysis_options.yaml`.",
        ));
        return;
    }

    let registered_codes = resolve_registered_codes(&registered_classes, &class_to_code, findings);
    let Some(diagnostics) = parse_bistre_lints_diagnostics(&analysis_text) else {
        findings.push(Finding::error(
            ANALYSIS_OPTIONS_REL,
            1,
            RULE_NAME,
            "Root `analysis_options.yaml` is missing `plugins.bistre_lints.diagnostics`.",
            "Add `plugins.bistre_lints.diagnostics` with every registered `bistre_*` rule set to `true` (see `docs/CI_AND_RELEASE.md`).",
        ));
        return;
    };

    compare_registry_and_diagnostics(&registered_codes, &diagnostics, findings);
    check_doc_lint_rule_citations(repo_root, &registered_codes, findings);
}

fn scan_bistre_lints_lib(lints_dir: &Path) -> (BTreeSet<String>, BTreeMap<String, String>) {
    let mut dart_files: Vec<_> = collect_files(lints_dir)
        .into_iter()
        .filter(|p| {
            p.extension()
                .is_some_and(|ext| ext.eq_ignore_ascii_case("dart"))
        })
        .collect();
    dart_files.sort();

    let mut registered_classes = BTreeSet::new();
    let mut class_to_code = BTreeMap::new();

    for path in dart_files {
        let Some(text) = read_string_opt(&path) else {
            continue;
        };
        let stripped = strip_dart_line_comments(&text);
        if let Some(re) = REGISTER_RE.as_ref() {
            for cap in re.captures_iter(&stripped) {
                if let Some(m) = cap.get(1) {
                    registered_classes.insert(m.as_str().to_owned());
                }
            }
        }
        collect_class_lint_codes(&stripped, &mut class_to_code);
    }

    (registered_classes, class_to_code)
}

fn strip_dart_line_comments(src: &str) -> String {
    let mut out = String::with_capacity(src.len());
    for line in src.lines() {
        let trimmed = line.trim_start();
        if !trimmed.starts_with("//") {
            out.push_str(line);
        }
        out.push('\n');
    }
    out
}

fn collect_class_lint_codes(src: &str, class_to_code: &mut BTreeMap<String, String>) {
    let (Some(class_re), Some(code_re)) = (CLASS_RE.as_ref(), LINT_CODE_RE.as_ref()) else {
        return;
    };
    let class_starts: Vec<(usize, String)> = class_re
        .captures_iter(src)
        .filter_map(|cap| {
            let full = cap.get(0)?;
            let name = cap.get(1)?;
            Some((full.start(), name.as_str().to_owned()))
        })
        .collect();

    for (idx, (start, class_name)) in class_starts.iter().enumerate() {
        let end = class_starts
            .get(idx + 1)
            .map_or(src.len(), |(next_start, _)| *next_start);
        let Some(slice) = src.get(*start..end) else {
            continue;
        };
        if let Some(cap) = code_re.captures(slice)
            && let Some(code_name) = cap.get(1)
        {
            class_to_code.insert(class_name.clone(), code_name.as_str().to_owned());
        }
    }
}

fn resolve_registered_codes(
    registered_classes: &BTreeSet<String>,
    class_to_code: &BTreeMap<String, String>,
    findings: &mut Vec<Finding>,
) -> BTreeSet<String> {
    let mut registered_codes = BTreeSet::new();
    for class_name in registered_classes {
        if let Some(code_name) = class_to_code.get(class_name) {
            registered_codes.insert(code_name.clone());
        } else {
            findings.push(Finding::error(
                LINTS_MAIN_REL,
                1,
                RULE_NAME,
                format!(
                    "Registered lint rule class `{class_name}` has no resolvable `LintCode` definition in `{LINTS_LIB_REL}/`."
                ),
                format!(
                    "Define a `LintCode` constant inside `{class_name}` under `{LINTS_LIB_REL}/` and enable it in `{ANALYSIS_OPTIONS_REL}`."
                ),
            ));
        }
    }
    registered_codes
}

fn parse_bistre_lints_diagnostics(yaml: &str) -> Option<BTreeMap<String, (usize, String)>> {
    let mut in_plugins = false;
    let mut bistre_indent: Option<usize> = None;
    let mut diag_indent: Option<usize> = None;
    let mut entries = BTreeMap::new();
    let mut found_section = false;

    for (idx, raw) in yaml.lines().enumerate() {
        let line_no = idx + 1;
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let indent = raw.len() - raw.trim_start().len();

        if indent == 0 {
            in_plugins = trimmed == "plugins:" || trimmed.starts_with("plugins: #");
            bistre_indent = None;
            diag_indent = None;
            continue;
        }
        if !in_plugins {
            continue;
        }
        if let Some(bi) = bistre_indent
            && indent <= bi
        {
            bistre_indent = None;
            diag_indent = None;
        }
        if bistre_indent.is_none() {
            if trimmed == "bistre_lints:" || trimmed.starts_with("bistre_lints: #") {
                bistre_indent = Some(indent);
            }
            continue;
        }
        if let Some(di) = diag_indent
            && indent <= di
        {
            diag_indent = None;
        }
        if diag_indent.is_none() {
            if trimmed == "diagnostics:" || trimmed.starts_with("diagnostics: #") {
                diag_indent = Some(indent);
                found_section = true;
            }
            continue;
        }
        if let Some((key_raw, val_raw)) = trimmed.split_once(':') {
            let key = clean_yaml_scalar(key_raw);
            let val = clean_yaml_scalar(val_raw);
            if !key.is_empty() {
                entries.insert(key, (line_no, val));
            }
        }
    }

    found_section.then_some(entries)
}

fn compare_registry_and_diagnostics(
    registered_codes: &BTreeSet<String>,
    diagnostics: &BTreeMap<String, (usize, String)>,
    findings: &mut Vec<Finding>,
) {
    for code in registered_codes {
        match diagnostics.get(code) {
            None => {
                findings.push(Finding::error(
                    ANALYSIS_OPTIONS_REL,
                    1,
                    RULE_NAME,
                    format!(
                        "Registered lint rule `{code}` is missing from `plugins.bistre_lints.diagnostics` in `{ANALYSIS_OPTIONS_REL}`."
                    ),
                    format!(
                        "Add `{code}: true` under `plugins.bistre_lints.diagnostics` in `{ANALYSIS_OPTIONS_REL}` (see `docs/CI_AND_RELEASE.md`)."
                    ),
                ));
            }
            Some((line_no, val)) if val != "true" => {
                findings.push(Finding::error(
                    ANALYSIS_OPTIONS_REL,
                    *line_no,
                    RULE_NAME,
                    format!(
                        "Registered lint rule `{code}` is set to `{val}` instead of `true` in `{ANALYSIS_OPTIONS_REL}`."
                    ),
                    format!(
                        "Set `{code}: true` under `plugins.bistre_lints.diagnostics` in `{ANALYSIS_OPTIONS_REL}` (see `docs/CI_AND_RELEASE.md`)."
                    ),
                ));
            }
            Some(_) => {}
        }
    }

    for (name, (line_no, _)) in diagnostics {
        if !registered_codes.contains(name) {
            findings.push(Finding::error(
                ANALYSIS_OPTIONS_REL,
                *line_no,
                RULE_NAME,
                format!(
                    "`{ANALYSIS_OPTIONS_REL}` references unknown or unregistered lint rule `{name}` under `plugins.bistre_lints.diagnostics`."
                ),
                format!(
                    "Remove stale rule `{name}` from `{ANALYSIS_OPTIONS_REL}` or register it in `{LINTS_MAIN_REL}` (see `docs/CI_AND_RELEASE.md`)."
                ),
            ));
        }
    }
}

fn collect_scoped_doc_paths(repo_root: &Path) -> Vec<String> {
    let mut paths: BTreeSet<String> = collect_doc_files(repo_root)
        .into_iter()
        .filter(|rel| is_scoped_doc(rel))
        .collect();
    if path_is_file(&repo_root.join(".github/PULL_REQUEST_TEMPLATE.md")) {
        paths.insert(".github/PULL_REQUEST_TEMPLATE.md".to_owned());
    }
    let pr_tpl_dir = repo_root.join(".github/PULL_REQUEST_TEMPLATE");
    if path_is_dir(&pr_tpl_dir) {
        for path in collect_files(&pr_tpl_dir) {
            let Ok(stripped) = path.strip_prefix(repo_root) else {
                continue;
            };
            let rel = crate::normalize_posix_rel(&stripped.to_string_lossy());
            if is_scoped_doc(&rel) {
                paths.insert(rel);
            }
        }
    }
    paths.into_iter().collect()
}

fn check_doc_lint_rule_citations(
    repo_root: &Path,
    registered_codes: &BTreeSet<String>,
    findings: &mut Vec<Finding>,
) {
    let Some(rule_re) = DOC_LINT_RULE_RE.as_ref() else {
        return;
    };
    for rel in collect_scoped_doc_paths(repo_root) {
        let Some(text) = read_string_opt(&repo_root.join(&rel)) else {
            continue;
        };
        let mut in_fence = false;
        for (idx, line) in text.lines().enumerate() {
            let trimmed = line.trim_start();
            if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
                in_fence = !in_fence;
                continue;
            }
            if in_fence {
                continue;
            }
            for span in extract_inline_code_spans(line) {
                for cap in rule_re.captures_iter(span) {
                    let Some(m) = cap.get(1) else {
                        continue;
                    };
                    let rule_name = m.as_str();
                    if !registered_codes.contains(rule_name) {
                        findings.push(Finding::error(
                            &rel,
                            idx + 1,
                            RULE_NAME,
                            format!(
                                "Documentation `{rel}` references unknown or unregistered lint rule `{rule_name}`."
                            ),
                            format!(
                                "Remove stale rule `{rule_name}` from `{rel}` or register it in `{LINTS_MAIN_REL}` (see `docs/CI_AND_RELEASE.md`)."
                            ),
                        ));
                    }
                }
            }
        }
    }
}
