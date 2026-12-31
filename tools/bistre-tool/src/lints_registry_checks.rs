//! Verifies every `bistre_lints` rule registered in `tools/bistre_lints/lib/`
//! is enabled (`true`) under `plugins.bistre_lints.diagnostics` in root
//! `analysis_options.yaml`, with no missing, disabled, or unknown rules.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

use crate::Finding;
use crate::scan_util::{StaticRegex, clean_yaml_scalar, resolve_re, strip_slash_line_comments};
use crate::workspace::WorkspaceIndex;

const RULE_NAME: &str = "bistre-lints-registry-sync";
const ANALYSIS_OPTIONS_REL: &str = "analysis_options.yaml";
const LINTS_LIB_REL: &str = "tools/bistre_lints/lib";
const LINTS_MAIN_REL: &str = "tools/bistre_lints/lib/main.dart";

pub(crate) static REGISTER_RE: StaticRegex = LazyLock::new(|| {
    Regex::new(r"registry\.registerLintRule\(\s*(?:const\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*\(")
});

pub(crate) static CLASS_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r"\bclass\s+([A-Za-z_][A-Za-z0-9_]*)\b"));

pub(crate) static LINT_CODE_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r#"LintCode\(\s*(?:name\s*:\s*)?['"]([A-Za-z0-9_]+)['"]"#));

/// Cross-checks `registry.registerLintRule(...)` rules and their `LintCode`
/// names in `tools/bistre_lints/lib/` against `plugins.bistre_lints.diagnostics`
/// in root `analysis_options.yaml`.
pub fn check_bistre_lints_registry_sync(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    let lints_dart_files: Vec<&str> = idx
        .files
        .iter()
        .filter_map(|(rel, text)| {
            (rel.starts_with("tools/bistre_lints/lib/")
                && Path::new(rel)
                    .extension()
                    .is_some_and(|ext| ext.eq_ignore_ascii_case("dart")))
            .then_some(text.as_str())
        })
        .collect();
    if lints_dart_files.is_empty() {
        return;
    }
    let Some(analysis_text) = idx.get(ANALYSIS_OPTIONS_REL) else {
        findings.push(Finding::error(
            ANALYSIS_OPTIONS_REL,
            1,
            RULE_NAME,
            "Root `analysis_options.yaml` is missing while `tools/bistre_lints/lib/` exists.",
            "Restore root `analysis_options.yaml` with `plugins.bistre_lints.diagnostics` (see `docs/CI_RELEASE.md`).",
        ));
        return;
    };

    let mut registered_classes = BTreeSet::new();
    let mut class_to_code = BTreeMap::new();
    for text in lints_dart_files {
        scan_lints_dart_source(text, &mut registered_classes, &mut class_to_code, findings);
    }
    check_bistre_lints_registry_parsed(
        analysis_text,
        &registered_classes,
        &class_to_code,
        findings,
    );
}

fn check_bistre_lints_registry_parsed(
    analysis_text: &str,
    registered_classes: &BTreeSet<String>,
    class_to_code: &BTreeMap<String, String>,
    findings: &mut Vec<Finding>,
) {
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

    let registered_codes = resolve_registered_codes(registered_classes, class_to_code, findings);
    let Some(diagnostics) = parse_bistre_lints_diagnostics(analysis_text) else {
        findings.push(Finding::error(
            ANALYSIS_OPTIONS_REL,
            1,
            RULE_NAME,
            "Root `analysis_options.yaml` is missing `plugins.bistre_lints.diagnostics`.",
            "Add `plugins.bistre_lints.diagnostics` with every registered `bistre_*` rule set to `true` (see `docs/CI_RELEASE.md`).",
        ));
        return;
    };

    compare_registry_and_diagnostics(&registered_codes, &diagnostics, findings);
}

fn scan_lints_dart_source(
    text: &str,
    registered_classes: &mut BTreeSet<String>,
    class_to_code: &mut BTreeMap<String, String>,
    findings: &mut Vec<Finding>,
) {
    let stripped = strip_slash_line_comments(text);
    if let Some(re) = resolve_re(&REGISTER_RE, "REGISTER_RE", findings) {
        for cap in re.captures_iter(&stripped) {
            if let Some(m) = cap.get(1) {
                registered_classes.insert(m.as_str().to_owned());
            }
        }
    }
    collect_class_lint_codes(&stripped, class_to_code, findings);
}

fn collect_class_lint_codes(
    src: &str,
    class_to_code: &mut BTreeMap<String, String>,
    findings: &mut Vec<Finding>,
) {
    let (Some(class_re), Some(code_re)) = (
        resolve_re(&CLASS_RE, "CLASS_RE", findings),
        resolve_re(&LINT_CODE_RE, "LINT_CODE_RE", findings),
    ) else {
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
                        "Add `{code}: true` under `plugins.bistre_lints.diagnostics` in `{ANALYSIS_OPTIONS_REL}` (see `docs/CI_RELEASE.md`)."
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
                        "Set `{code}: true` under `plugins.bistre_lints.diagnostics` in `{ANALYSIS_OPTIONS_REL}` (see `docs/CI_RELEASE.md`)."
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
                    "Remove stale rule `{name}` from `{ANALYSIS_OPTIONS_REL}` or register it in `{LINTS_MAIN_REL}` (see `docs/CI_RELEASE.md`)."
                ),
            ));
        }
    }
}
