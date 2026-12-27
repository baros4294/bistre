//! AST guard forbidding unbounded `std::fs::read` / `std::fs::read_to_string` (and `tokio::fs`
//! equivalents) in production code under `crates/`.

use crate::Finding;

const FIX_HINT: &str = "Use `bistre_protocol::read_bounded_bytes` / `read_bounded_to_string` or stream chunks via `File::open` + `Read::take`.";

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
                "Unbounded file read `{callee}(...)` can trigger OOM on oversized or hostile files."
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
    prefix: &str,
    findings: &mut Vec<Finding>,
) {
    if !rel.starts_with("crates/") {
        return;
    }
    match tree {
        syn::UseTree::Path(p) => {
            let next = if prefix.is_empty() {
                p.ident.to_string()
            } else {
                format!("{prefix}::{}", p.ident)
            };
            check_unbounded_fs_read_use(rel, &p.tree, &next, findings);
        }
        syn::UseTree::Group(g) => {
            for item in &g.items {
                check_unbounded_fs_read_use(rel, item, prefix, findings);
            }
        }
        syn::UseTree::Name(n) => check_unbounded_fs_read_use_leaf(
            rel,
            prefix,
            &n.ident.to_string(),
            n.ident.span().start().line,
            findings,
        ),
        syn::UseTree::Rename(r) => check_unbounded_fs_read_use_leaf(
            rel,
            prefix,
            &r.ident.to_string(),
            r.ident.span().start().line,
            findings,
        ),
        syn::UseTree::Glob(_) => {}
    }
}

fn check_unbounded_fs_read_use_leaf(
    rel: &str,
    prefix: &str,
    ident: &str,
    line: usize,
    findings: &mut Vec<Finding>,
) {
    if matches!(ident, "read" | "read_to_string")
        && matches!(prefix, "std::fs" | "fs" | "tokio::fs")
    {
        findings.push(Finding::error(
            rel,
            line,
            "no-unbounded-fs-read",
            format!("Imports unbounded file reader `{prefix}::{ident}` in production code."),
            FIX_HINT,
        ));
    }
}
