//! Documentation link, `just` recipe, repository path, and minimal-markdown checks for `bistre-tool`.

mod cli_flags;
pub(crate) mod hygiene;
mod links;
mod minimal_markdown;
mod parity;
mod perf_budget;
mod refs;

pub use cli_flags::parse_justfile_recipes;
pub(crate) use hygiene::{
    is_scoped_doc, scan_bistre_tool_subcommands, scan_duplicate_mp4_ffmpeg_spec,
    scan_technical_writing, scan_temporal_labels, verify_readme_toolchain_parity,
};
pub use links::check_doc_links;
pub(crate) use links::{collect_doc_files, collect_workflow_files};
pub(crate) use minimal_markdown::scan_minimal_markdown;
pub use parity::check_doc_mandate_parity;
pub use perf_budget::check_perf_budget_doc_sync;
pub use refs::check_doc_refs;
pub(crate) use refs::{extract_inline_code_spans, scan_retired_dart_refs};
