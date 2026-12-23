//! Strict deterministic file name and Rust/Dart code & test identifier naming guards.

use std::collections::{BTreeMap, BTreeSet};

use syn::visit::{self, Visit};
use syn::{ImplItemFn, ItemEnum, ItemFn, ItemStruct, ItemTrait, ItemType, TraitItemFn};

use crate::Finding;
use crate::guard::fs_util::{has_ext_ci, lazy_re};
use crate::guard::gates::dart_scanner::extract_dart_decls;
use crate::guard::policy_lock::{
    MAX_FILE_NAME_LEN, MAX_FILE_NAME_SEGMENTS, MAX_IDENT_LEN, MAX_IDENT_SEGMENTS,
    POLICY_LOCK_REL_PATH, PolicyLockData,
};

pub(crate) const TOOL_REQUIRED_NAMES: &[&str] = &[
    "AGENTS.md",
    "SOUL.md",
    "CHANGELOG.md",
    "DESIGN.md",
    "STACK.md",
    "README.md",
    "LICENSE",
    "CONTRIBUTING.md",
    "SECURITY.md",
    "CODE_OF_CONDUCT.md",
    "THIRD_PARTY_NOTICES.md",
    "SKILL.md",
    "PULL_REQUEST_TEMPLATE.md",
    "ISSUE_TEMPLATE",
    "Cargo.toml",
    "Cargo.lock",
    "CMakeLists.txt",
    "AndroidManifest.xml",
];

const TEST_STEM_SUFFIXES: &[&str] = &["_test_cases", "_tests", "_test", "_suite", "_cases"];

lazy_re!(RE_VALID_NAME, r"^\.?[a-z0-9][a-z0-9._-]*$");

/// Checks repository file names for case-collisions, lowercase ASCII, forbidden `"and"`,
/// and maximum length/segment limits, honoring `legacy_file_name_allowlist`.
pub(crate) fn check_file_names_with_lock(
    files: &[String],
    lock: Option<&PolicyLockData>,
    findings: &mut Vec<Finding>,
) {
    let mut seen_lower: BTreeMap<String, &str> = BTreeMap::new();
    let mut tracked: BTreeSet<&str> = BTreeSet::new();
    let allowlist = lock.map(|l| &l.legacy_file_name_allowlist);

    for rel in files {
        tracked.insert(rel.as_str());
        let lower = rel.to_ascii_lowercase();
        if let Some(prev) = seen_lower.insert(lower, rel.as_str()) {
            findings.push(Finding::error(
                rel,
                1,
                "naming",
                format!("NTFS case-collision: `{rel}` collides case-insensitively with `{prev}`."),
                "Rename one of the colliding paths so every tracked path is unique case-insensitively.",
            ));
        }
        check_lowercase_segments(rel, findings);
        if allowlist.is_some_and(|a| a.contains(rel.as_str())) {
            continue;
        }
        check_strict_file_name(rel, findings);
    }

    if let Some(allow) = allowlist {
        for allowed in allow {
            if !tracked.contains(allowed.as_str()) {
                findings.push(Finding::error(
                    POLICY_LOCK_REL_PATH,
                    1,
                    "naming-allowlist-stale",
                    format!(
                        "legacy_file_name_allowlist entry `{allowed}` references removed or untracked file."
                    ),
                    "Prune stale legacy_file_name_allowlist entries via `just policy-rehash --yes`.",
                ));
            } else if !has_strict_file_name_violation(allowed) {
                findings.push(Finding::error(
                    POLICY_LOCK_REL_PATH,
                    1,
                    "naming-allowlist-stale",
                    format!(
                        "legacy_file_name_allowlist entry `{allowed}` no longer violates strict naming."
                    ),
                    "Prune resolved legacy_file_name_allowlist entries via `just policy-rehash --yes`.",
                ));
            }
        }
    }
}

/// Checks staged file names for lowercase, forbidden `"and"`, and length/segment limits
/// without running the full-workspace stale-allowlist audit.
pub(crate) fn check_staged_file_names(
    staged: &[String],
    lock: Option<&PolicyLockData>,
    findings: &mut Vec<Finding>,
) {
    let allowlist = lock.map(|l| &l.legacy_file_name_allowlist);
    for rel in staged {
        check_lowercase_segments(rel, findings);
        if allowlist.is_some_and(|a| a.contains(rel.as_str())) {
            continue;
        }
        check_strict_file_name(rel, findings);
    }
}

/// Returns `true` if `rel` violates the strict file name guard (forbidden `"and"` or over length/segments).
pub(crate) fn has_strict_file_name_violation(rel: &str) -> bool {
    let mut probe = Vec::new();
    check_strict_file_name(rel, &mut probe);
    !probe.is_empty()
}

fn check_lowercase_segments(rel: &str, findings: &mut Vec<Finding>) {
    let Some(re) = RE_VALID_NAME.as_ref() else {
        return;
    };
    let segs: Vec<&str> = rel.split('/').collect();
    for (i, &name) in segs.iter().enumerate() {
        let is_file = i + 1 == segs.len();
        if re.is_match(name) || TOOL_REQUIRED_NAMES.contains(&name) {
            continue;
        }
        if is_file && has_ext_ci(name, "kt") && rel.contains("/kotlin/") {
            continue;
        }
        findings.push(Finding::error(
            rel,
            1,
            "naming",
            format!("\"{name}\" must be lowercase with \"-\", \"_\" or \".\" only."),
            "Rename files and directories to lowercase ASCII with '-', '_', or '.'.",
        ));
        break;
    }
}

fn check_strict_file_name(rel: &str, findings: &mut Vec<Finding>) {
    for seg in rel.split('/') {
        if has_forbidden_and_token(seg) {
            findings.push(Finding::error(
                rel,
                1,
                "naming",
                format!("path segment \"{seg}\" contains forbidden \"and\" conjunction."),
                "Rename to a concise single-responsibility name without \"and\".",
            ));
            break;
        }
    }
    let base = rel.rsplit('/').next().unwrap_or(rel);
    if TOOL_REQUIRED_NAMES.contains(&base) {
        return;
    }
    if base.len() > MAX_FILE_NAME_LEN {
        findings.push(Finding::error(
            rel,
            1,
            "naming",
            format!(
                "file name \"{base}\" is {} chars (> {MAX_FILE_NAME_LEN} max).",
                base.len()
            ),
            "Shorten the file name to <= 38 characters.",
        ));
    }
    let seg_count = file_stem_segment_count(base);
    if seg_count > MAX_FILE_NAME_SEGMENTS {
        findings.push(Finding::error(
            rel,
            1,
            "naming",
            format!(
                "file name \"{base}\" has {seg_count} word segments (> {MAX_FILE_NAME_SEGMENTS} max)."
            ),
            "Use a concise file name with at most 4 word segments (excluding test suffix).",
        ));
    }
}

fn file_stem_segment_count(base: &str) -> usize {
    let mut stem = match base.rfind('.') {
        Some(idx) if idx > 0 => base.get(..idx).unwrap_or(base),
        _ => base,
    };
    for suffix in TEST_STEM_SUFFIXES {
        if let Some(stripped) = stem.strip_suffix(suffix) {
            stem = stripped;
            break;
        }
    }
    stem.split(['_', '-']).filter(|s| !s.is_empty()).count()
}

/// Returns `true` if `name` contains `_and_`, `-and-`, or a CamelCase `And` word boundary.
pub(crate) fn has_forbidden_and_token(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    if lower.contains("_and_") || lower.contains("-and-") {
        return true;
    }
    has_camel_and_word(name)
}

fn has_camel_and_word(name: &str) -> bool {
    let bytes = name.as_bytes();
    if bytes.len() < 4 {
        return false;
    }
    for i in 0..=bytes.len().saturating_sub(3) {
        if bytes.get(i..i + 3) != Some(b"And") {
            continue;
        }
        let prev_ok = i == 0
            || bytes
                .get(i - 1)
                .is_some_and(|&b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_');
        let next_ok = bytes
            .get(i + 3)
            .is_some_and(|&b| b.is_ascii_uppercase() || b == b'_');
        if prev_ok && next_ok {
            return true;
        }
    }
    false
}

fn snake_segment_count(ident: &str) -> usize {
    ident
        .trim_start_matches('_')
        .split('_')
        .filter(|s| !s.is_empty())
        .count()
}

#[derive(Clone, Copy)]
struct IdentRules {
    kind: &'static str,
    check_camel_and: bool,
    check_snake_segments: bool,
}

fn check_ident_rules(
    rel: &str,
    line: usize,
    name: &str,
    rules: IdentRules,
    findings: &mut Vec<Finding>,
) {
    let lower = name.to_ascii_lowercase();
    let has_and = lower.contains("_and_") || (rules.check_camel_and && has_camel_and_word(name));
    if has_and {
        findings.push(Finding::error(
            rel,
            line,
            "ident-naming",
            format!(
                "{} `{name}` contains forbidden \"and\" conjunction.",
                rules.kind
            ),
            "Split or rename to a concise, single-purpose identifier without \"and\".",
        ));
        return;
    }
    if name.len() > MAX_IDENT_LEN {
        findings.push(Finding::error(
            rel,
            line,
            "ident-naming",
            format!(
                "{} `{name}` is {} chars (> {MAX_IDENT_LEN} max).",
                rules.kind,
                name.len()
            ),
            "Shorten the identifier to <= 50 characters.",
        ));
        return;
    }
    if rules.check_snake_segments {
        let segs = snake_segment_count(name);
        if segs > MAX_IDENT_SEGMENTS {
            findings.push(Finding::error(
                rel,
                line,
                "ident-naming",
                format!(
                    "{} `{name}` has {segs} snake_case segments (> {MAX_IDENT_SEGMENTS} max).",
                    rules.kind
                ),
                "Use a concise identifier with at most 6 snake_case segments.",
            ));
        }
    }
}

/// Scans a parsed Rust `syn::File` AST for function, method, type, and test naming violations.
pub(crate) fn scan_rust_ident_naming(rel: &str, ast: &syn::File) -> Vec<Finding> {
    let mut visitor = RustIdentVisitor {
        rel,
        findings: Vec::new(),
    };
    visitor.visit_file(ast);
    visitor.findings
}

struct RustIdentVisitor<'a> {
    rel: &'a str,
    findings: Vec<Finding>,
}

impl RustIdentVisitor<'_> {
    fn check_fn(&mut self, ident: &syn::Ident) {
        let rules = IdentRules {
            kind: "fn",
            check_camel_and: false,
            check_snake_segments: true,
        };
        check_ident_rules(
            self.rel,
            ident.span().start().line,
            &ident.to_string(),
            rules,
            &mut self.findings,
        );
    }

    fn check_type(&mut self, kind: &'static str, ident: &syn::Ident) {
        let rules = IdentRules {
            kind,
            check_camel_and: true,
            check_snake_segments: false,
        };
        check_ident_rules(
            self.rel,
            ident.span().start().line,
            &ident.to_string(),
            rules,
            &mut self.findings,
        );
    }
}

impl<'ast> Visit<'ast> for RustIdentVisitor<'_> {
    fn visit_item_fn(&mut self, node: &'ast ItemFn) {
        self.check_fn(&node.sig.ident);
        visit::visit_item_fn(self, node);
    }

    fn visit_impl_item_fn(&mut self, node: &'ast ImplItemFn) {
        self.check_fn(&node.sig.ident);
        visit::visit_impl_item_fn(self, node);
    }

    fn visit_trait_item_fn(&mut self, node: &'ast TraitItemFn) {
        self.check_fn(&node.sig.ident);
        visit::visit_trait_item_fn(self, node);
    }

    fn visit_item_struct(&mut self, node: &'ast ItemStruct) {
        self.check_type("struct", &node.ident);
        visit::visit_item_struct(self, node);
    }

    fn visit_item_enum(&mut self, node: &'ast ItemEnum) {
        self.check_type("enum", &node.ident);
        visit::visit_item_enum(self, node);
    }

    fn visit_item_trait(&mut self, node: &'ast ItemTrait) {
        self.check_type("trait", &node.ident);
        visit::visit_item_trait(self, node);
    }

    fn visit_item_type(&mut self, node: &'ast ItemType) {
        self.check_type("type", &node.ident);
        visit::visit_item_type(self, node);
    }
}

/// Scans a Dart source file (skipping comments and string literals) for type and function
/// declaration naming violations.
pub(crate) fn scan_dart_ident_naming(rel: &str, text: &str) -> Vec<Finding> {
    let mut findings = Vec::new();
    for (line, kind, word) in extract_dart_decls(text) {
        let rules = IdentRules {
            kind,
            check_camel_and: true,
            check_snake_segments: word.trim_start_matches('_').contains('_'),
        };
        check_ident_rules(rel, line, word, rules, &mut findings);
    }
    findings
}

/// Applies the per-file `legacy_ident_naming_allowlist` monotonic ratchet to collected identifier
/// naming findings.
pub(crate) fn apply_ident_naming_allowlist(
    files: &[String],
    raw_hits: &BTreeMap<String, Vec<Finding>>,
    lock: Option<&PolicyLockData>,
    findings: &mut Vec<Finding>,
    infos: &mut Vec<String>,
) {
    for (rel, list) in raw_hits {
        let cap = lock
            .and_then(|l| l.legacy_ident_naming_allowlist.get(rel).copied())
            .unwrap_or(0);
        if list.len() > cap {
            findings.extend(list.iter().skip(cap).cloned());
        }
    }
    let Some(lock) = lock else {
        return;
    };
    let tracked: BTreeSet<&str> = files.iter().map(String::as_str).collect();
    for (rel, &cap) in &lock.legacy_ident_naming_allowlist {
        if !tracked.contains(rel.as_str()) {
            findings.push(Finding::error(
                POLICY_LOCK_REL_PATH,
                1,
                "naming-allowlist-stale",
                format!(
                    "legacy_ident_naming_allowlist entry `{rel}` references removed or untracked file."
                ),
                "Prune stale legacy_ident_naming_allowlist entries via `just policy-rehash --yes`.",
            ));
            continue;
        }
        let actual = raw_hits.get(rel).map_or(0, Vec::len);
        if actual < cap {
            infos.push(format!(
                "INFO: [naming-allowlist-stale] {POLICY_LOCK_REL_PATH}:1 legacy_ident_naming_allowlist `{rel}` improved ({actual} < cap {cap}); tighten via `just policy-rehash --yes`."
            ));
        }
    }
}
