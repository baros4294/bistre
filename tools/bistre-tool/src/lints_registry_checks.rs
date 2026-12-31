//! Verifies every `bistre_lints` rule registered in
//! `tools/bistre_lints/lib/bistre_lints.dart` matches 1:1 with the rules
//! documented in `docs/CI_RELEASE.md`, and forbids re-enabling the slow
//! `analysis_server_plugin` (`plugins.bistre_lints`) in root `analysis_options.yaml`.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

use crate::Finding;
use crate::scan_util::{StaticRegex, resolve_re, strip_slash_line_comments};
use crate::workspace::WorkspaceIndex;

const RULE_NAME: &str = "bistre-lints-registry-sync";
const ANALYSIS_OPTIONS_REL: &str = "analysis_options.yaml";
const CI_DOC_REL: &str = "docs/CI_RELEASE.md";
const LINTS_LIB_REL: &str = "tools/bistre_lints/lib";
const LINTS_REGISTRY_REL: &str = "tools/bistre_lints/lib/bistre_lints.dart";

pub(crate) static REGISTER_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r"\b([A-Za-z_][A-Za-z0-9_]*)\.code\b"));

pub(crate) static CLASS_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r"\bclass\s+([A-Za-z_][A-Za-z0-9_]*)\b"));

pub(crate) static LINT_CODE_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r#"BistreLintCode\(\s*['"]([A-Za-z0-9_]+)['"]"#));

pub(crate) static DOC_LINT_CODE_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r"`(bistre_(?:forbid|require)_[a-z0-9_]+)`"));

/// Cross-checks `allBistreLintRules` in `tools/bistre_lints/lib/bistre_lints.dart`
/// against `docs/CI_RELEASE.md`, and rejects `plugins.bistre_lints` in root
/// `analysis_options.yaml`.
pub fn check_bistre_lints_registry_sync(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    let lints_dart_files: Vec<(&str, &str)> = idx
        .files
        .iter()
        .filter_map(|(rel, text)| {
            (rel.starts_with("tools/bistre_lints/lib/")
                && Path::new(rel)
                    .extension()
                    .is_some_and(|ext| ext.eq_ignore_ascii_case("dart")))
            .then_some((rel.as_str(), text.as_str()))
        })
        .collect();
    if lints_dart_files.is_empty() {
        return;
    }

    if let Some(analysis_text) = idx.get(ANALYSIS_OPTIONS_REL)
        && let Some(line_no) = find_bistre_lints_plugin_line(analysis_text)
    {
        findings.push(Finding::error(
            ANALYSIS_OPTIONS_REL,
            line_no,
            RULE_NAME,
            "Root `analysis_options.yaml` enables `plugins.bistre_lints` (`analysis_server_plugin`), which adds ~60-80s overhead to `dart analyze`.",
            "Remove `plugins.bistre_lints` from `analysis_options.yaml` and run the standalone AOT CLI (`tools/bistre_lints/bin/bistre_lints.dart`) via `just lint-dart` (see `docs/CI_RELEASE.md`).",
        ));
    }

    let Some(registry_text) = idx.get(LINTS_REGISTRY_REL) else {
        findings.push(Finding::error(
            LINTS_REGISTRY_REL,
            1,
            RULE_NAME,
            "Standalone `bistre_lints` rule registry `tools/bistre_lints/lib/bistre_lints.dart` is missing.",
            "Export `allBistreLintRules` from `tools/bistre_lints/lib/bistre_lints.dart` and document every rule in `docs/CI_RELEASE.md`.",
        ));
        return;
    };

    let Some(doc_text) = idx.get(CI_DOC_REL) else {
        findings.push(Finding::error(
            CI_DOC_REL,
            1,
            RULE_NAME,
            "`docs/CI_RELEASE.md` is missing while `tools/bistre_lints/lib/` exists.",
            "Restore `docs/CI_RELEASE.md` listing every active `bistre_*` rule.",
        ));
        return;
    };

    let registered_classes = extract_registered_rule_classes(registry_text, findings);
    if registered_classes.is_empty() {
        findings.push(Finding::error(
            LINTS_REGISTRY_REL,
            1,
            RULE_NAME,
            "No `<RuleClass>.code` registrations were found in `allBistreLintRules`.",
            "Register every `bistre_lints` rule in `allBistreLintRules` inside `tools/bistre_lints/lib/bistre_lints.dart`.",
        ));
        return;
    }

    let mut class_to_code = BTreeMap::new();
    for (_, text) in lints_dart_files {
        let stripped = strip_slash_line_comments(text);
        collect_class_lint_codes(&stripped, &mut class_to_code, findings);
    }

    let registered_codes = resolve_registered_codes(&registered_classes, &class_to_code, findings);
    let documented_codes = extract_documented_lint_codes(doc_text, findings);
    compare_registry_and_docs(&registered_codes, &documented_codes, findings);
}

fn extract_registered_rule_classes(
    registry_text: &str,
    findings: &mut Vec<Finding>,
) -> BTreeSet<String> {
    let stripped = strip_slash_line_comments(registry_text);
    let Some(start) = stripped.find("allBistreLintRules") else {
        return BTreeSet::new();
    };
    let Some(tail) = stripped.get(start..) else {
        return BTreeSet::new();
    };
    let Some(open) = tail.find('[') else {
        return BTreeSet::new();
    };
    let Some(after_open) = tail.get(open + 1..) else {
        return BTreeSet::new();
    };
    let Some(close) = after_open.find(']') else {
        return BTreeSet::new();
    };
    let Some(list_body) = after_open.get(..close) else {
        return BTreeSet::new();
    };
    let Some(re) = resolve_re(&REGISTER_RE, "REGISTER_RE", findings) else {
        return BTreeSet::new();
    };
    re.captures_iter(list_body)
        .filter_map(|cap| cap.get(1).map(|m| m.as_str().to_owned()))
        .collect()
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
                LINTS_REGISTRY_REL,
                1,
                RULE_NAME,
                format!(
                    "Registered lint rule class `{class_name}` has no resolvable `BistreLintCode` definition in `{LINTS_LIB_REL}/`."
                ),
                format!(
                    "Define a `BistreLintCode` constant inside `{class_name}` under `{LINTS_LIB_REL}/` and document it in `{CI_DOC_REL}`."
                ),
            ));
        }
    }
    registered_codes
}

fn extract_documented_lint_codes(
    doc_text: &str,
    findings: &mut Vec<Finding>,
) -> BTreeMap<String, usize> {
    let Some(re) = resolve_re(&DOC_LINT_CODE_RE, "DOC_LINT_CODE_RE", findings) else {
        return BTreeMap::new();
    };
    let mut documented = BTreeMap::new();
    for (idx, line) in doc_text.lines().enumerate() {
        for cap in re.captures_iter(line) {
            if let Some(m) = cap.get(1) {
                documented.entry(m.as_str().to_owned()).or_insert(idx + 1);
            }
        }
    }
    documented
}

fn find_bistre_lints_plugin_line(yaml: &str) -> Option<usize> {
    let mut in_plugins = false;
    for (idx, raw) in yaml.lines().enumerate() {
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let indent = raw.len() - raw.trim_start().len();
        if indent == 0 {
            in_plugins = trimmed == "plugins:" || trimmed.starts_with("plugins: #");
            continue;
        }
        if in_plugins && (trimmed == "bistre_lints:" || trimmed.starts_with("bistre_lints: #")) {
            return Some(idx + 1);
        }
    }
    None
}

fn compare_registry_and_docs(
    registered_codes: &BTreeSet<String>,
    documented_codes: &BTreeMap<String, usize>,
    findings: &mut Vec<Finding>,
) {
    for code in registered_codes {
        if !documented_codes.contains_key(code) {
            findings.push(Finding::error(
                CI_DOC_REL,
                1,
                RULE_NAME,
                format!(
                    "Registered lint rule `{code}` in `{LINTS_REGISTRY_REL}` is missing from `{CI_DOC_REL}`."
                ),
                format!(
                    "Document `` `{code}` `` in `{CI_DOC_REL}` alongside the active `bistre_lints` rules."
                ),
            ));
        }
    }

    for (code, line_no) in documented_codes {
        if !registered_codes.contains(code) {
            findings.push(Finding::error(
                CI_DOC_REL,
                *line_no,
                RULE_NAME,
                format!(
                    "`{CI_DOC_REL}` documents unknown or unregistered lint rule `{code}`."
                ),
                format!(
                    "Remove stale rule `{code}` from `{CI_DOC_REL}` or register it in `{LINTS_REGISTRY_REL}`."
                ),
            ));
        }
    }
}
