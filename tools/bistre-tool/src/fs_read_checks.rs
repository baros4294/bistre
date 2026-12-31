//! AST guard forbidding unbounded `std::fs::read` / `std::fs::read_to_string` (and `tokio::fs`
//! equivalents) in production code under `crates/`.

use crate::Finding;
use crate::checks::walk_use_tree;

const FIX_HINT: &str = "Use `bistre_protocol::read_bounded_bytes` / `read_bounded_to_string` or stream chunks via `File::open` + `Read::take` (see `docs/ARCHITECTURE.md`).";

/// Rejects unbounded `std::fs::read` / `std::fs::read_to_string` (and `tokio::fs` equivalents)
/// in production code under `crates/`.
pub(crate) fn check_unbounded_fs_read_call(
    rel: &str,
    callee: &str,
    line: usize,
    findings: &mut Vec<Finding>,
) {
    if !rel.starts_with("crates/") {
        return;
    }
    if matches!(
        callee,
        "std::fs::read"
            | "std::fs::read_to_string"
            | "fs::read"
            | "fs::read_to_string"
            | "tokio::fs::read"
            | "tokio::fs::read_to_string"
    ) {
        findings.push(Finding::error(
            rel,
            line,
            "no-unbounded-fs-read",
            format!(
                "Unbounded file read: `{callee}(...)` loads whole files into memory and risks OOM on hostile inputs."
            ),
            FIX_HINT,
        ));
    }
}

/// Rejects importing `std::fs::{read, read_to_string}` (or `tokio::fs` equivalents) in production
/// code under `crates/` so alias imports cannot bypass `no-unbounded-fs-read`.
pub(crate) fn check_unbounded_fs_read_use(
    rel: &str,
    tree: &syn::UseTree,
    findings: &mut Vec<Finding>,
) {
    if !rel.starts_with("crates/") {
        return;
    }
    walk_use_tree(tree, "", &mut |prefix, ident, line| {
        if matches!(ident, "read" | "read_to_string")
            && matches!(prefix, "std::fs" | "fs" | "tokio::fs")
        {
            findings.push(Finding::error(
                rel,
                line,
                "no-unbounded-fs-read",
                format!(
                    "Unbounded file read import: `{prefix}::{ident}` is forbidden in production Rust crates."
                ),
                FIX_HINT,
            ));
        }
    });
}
