//! Documentation link, `just` recipe, repository path, and minimal-markdown checks for `bistre-tool`.

mod links;
mod minimal_markdown;
mod parity;
mod refs;

pub use links::check_doc_links;
pub(crate) use links::collect_doc_files;
pub(crate) use minimal_markdown::scan_minimal_markdown;
pub use parity::check_doc_mandate_parity;
pub use refs::{check_doc_refs, parse_justfile_recipes};
pub(crate) use refs::{extract_inline_code_spans, scan_retired_dart_refs};
