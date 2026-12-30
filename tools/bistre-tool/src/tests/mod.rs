//! Unit tests for `bistre-tool` guards, parsers, and release helpers.

mod doc_links_refs;
mod doc_parity_writing;
mod elf_release;
mod i18n_assets_host;
mod naming;
mod perf_size;
mod rust_lints;
mod slop_text;
mod workflows;

use std::collections::BTreeMap;

use crate::{Finding, lint_source_map};

pub(super) fn lint_one(path: &str, src: &str) -> Vec<Finding> {
    let mut map = BTreeMap::new();
    map.insert(path.to_owned(), src.to_owned());
    lint_source_map(&map)
}
