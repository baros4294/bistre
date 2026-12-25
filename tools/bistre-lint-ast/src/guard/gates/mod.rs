//! Modular native guard checks grouped under `guard/gates/` to stay cleanly under file & dir caps.

pub(crate) mod cargo_lint_gates;
pub(crate) mod clean_sheet_gates;
pub(crate) mod code_gates;
pub(crate) mod dart_scanner;
pub(crate) mod doc_indexes;
pub(crate) mod doc_links;
pub(crate) mod i18n_catalog;
pub(crate) mod i18n_icu;
pub(crate) mod i18n_sync;
pub(crate) mod manifest_gates;
pub(crate) mod naming_gates;
#[cfg(test)]
mod naming_gates_tests;
pub(crate) mod rust_perf_gates;
pub(crate) mod spec_parity;
pub(crate) mod sprawl_gates;
pub(crate) mod test_bounds;
pub(crate) mod test_hygiene;
pub(crate) mod test_pyramid;
pub(crate) mod test_retry_gates;
pub(crate) mod version_gates;
#[cfg(test)]
mod version_gates_tests;
pub(crate) mod workflow_gates;
