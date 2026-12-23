//! Unified data-driven spec-to-code parity gate covering Specs 00–11, ADRs,
//! `CONTRIBUTING.md`, `justfile`, and `Cargo.toml`.
//!
//! Reads each target document at most once through [`DocCache`], extracts live
//! facts directly from Rust, Dart, XML, JSON, YAML, Python, and TOML sources,
//! and validates them against declarative parity rules.

mod extractors;
mod rules_build_and_i18n;
mod rules_core_ast;
mod rules_core_runtime;
mod rules_runtime_and_fgs;

use std::collections::BTreeMap;
use std::path::Path;

use crate::Finding;
use crate::guard::fs_util::read_string_opt;

/// Per-run document text cache so each target doc or source is read at most once.
pub(super) struct DocCache<'a> {
    repo_root: &'a Path,
    cache: BTreeMap<String, Option<String>>,
}

impl<'a> DocCache<'a> {
    pub(super) fn new(repo_root: &'a Path) -> Self {
        Self {
            repo_root,
            cache: BTreeMap::new(),
        }
    }

    pub(super) fn get(&mut self, rel: &str) -> Option<&str> {
        if !self.cache.contains_key(rel) {
            let text = read_string_opt(&self.repo_root.join(rel));
            self.cache.insert(rel.to_owned(), text);
        }
        self.cache.get(rel).and_then(Option::as_deref)
    }

    pub(super) fn get_owned(&mut self, rel: &str) -> Option<String> {
        self.get(rel).map(ToOwned::to_owned)
    }
}

pub(super) fn push_err(
    file: &str,
    line: usize,
    msg: String,
    fix: impl Into<String>,
    findings: &mut Vec<Finding>,
) {
    findings.push(Finding::error(file, line, "spec-parity", msg, fix));
}

pub(super) fn push_parse_error(src_path: &str, symbol: &str, findings: &mut Vec<Finding>) {
    push_err(
        src_path,
        1,
        format!("Could not parse tracked symbol `{symbol}` from {src_path}."),
        "Keep the tracked constant/attribute parseable or update guard/gates/spec_parity/.",
        findings,
    );
}

/// Runs the unified native spec-parity gate across Specs 00–11, ADRs,
/// `CONTRIBUTING.md`, `justfile`, and `Cargo.toml`.
pub(crate) fn check_spec_parity(repo_root: &Path, files: &[String], findings: &mut Vec<Finding>) {
    let mut docs = DocCache::new(repo_root);
    rules_core_ast::run_core_ast_rules(&mut docs, findings);
    rules_core_runtime::run_core_runtime_rules(&mut docs, findings);
    rules_runtime_and_fgs::run_runtime_and_fgs_rules(&mut docs, files, findings);
    rules_build_and_i18n::run_build_and_i18n_rules(&mut docs, findings);
}
