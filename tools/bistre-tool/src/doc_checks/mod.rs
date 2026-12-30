//! Documentation link, `just` recipe, repository path, writing, and minimal-markdown checks.

pub(crate) mod hygiene;
mod links;
mod minimal_markdown;
mod refs;

pub(crate) use hygiene::{
    extract_rust_toolchain_channel, is_scoped_doc, scan_bistre_tool_subcommands,
    scan_duplicate_mp4_ffmpeg_spec, scan_technical_writing, scan_temporal_labels,
    verify_readme_toolchain_parity,
};
pub use links::check_doc_links;
pub(crate) use links::{check_doc_links_with_index, collect_doc_files};
pub(crate) use minimal_markdown::scan_minimal_markdown;
pub use refs::{check_doc_refs, parse_justfile_recipes};
pub(crate) use refs::{check_doc_refs_with_index, scan_just_invocations};
