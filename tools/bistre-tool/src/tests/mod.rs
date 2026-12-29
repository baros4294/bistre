//! Unit tests for `bistre-tool` guards, parsers, and release helpers.

mod doc_links_and_refs;
mod doc_parity_and_writing;
mod elf_and_release;
mod i18n_assets_and_host;
mod perf_and_size;
mod rust_lints;
mod slop_and_text;
mod workflow_and_ci;

use std::collections::BTreeMap;

use crate::{Finding, lint_source_map};

pub(super) fn lint_one(path: &str, src: &str) -> Vec<Finding> {
    let mut map = BTreeMap::new();
    map.insert(path.to_owned(), src.to_owned());
    lint_source_map(&map)
}
