//! AST guards forbidding reintroduction of `off_worker::in_place` and restricting
//! `tokio::task::block_in_place` to audited synchronous OS-callback bridges.

mod boundary_checks;
mod rpc_macro;

use crate::Finding;

pub(crate) use boundary_checks::{
    AUDITED_PROTOCOL_PARSE_TYPES, check_debug_assert_ffi, check_ffi_catch_unwind,
    check_prod_lit_str, check_protocol_silent_parse,
};
pub(crate) use rpc_macro::check_async_rpc_macro;

/// Audited Rust files permitted to call `tokio::task::block_in_place` (sync OS-callback bridges).
pub const AUDITED_BLOCK_IN_PLACE_FILES: &[&str] = &[
    "crates/bistre-core/src/engine/agent/power.rs",
    "crates/bistre-daemon/src/power_linux.rs",
];

/// Rejects redefining `off_worker::in_place` in `crates/bistre-core/src/daemon/off_worker.rs`.
pub(crate) fn check_async_blocking_fn(
    rel: &str,
    fn_name: &str,
    line: usize,
    findings: &mut Vec<Finding>,
) {
    if rel == "crates/bistre-core/src/daemon/off_worker.rs" && fn_name == "in_place" {
        findings.push(Finding::error(
            rel,
            line,
            "rust-async-blocking",
            "Redefining `off_worker::in_place` is forbidden; offload blocking work to the blocking pool.",
            "Use `off_worker` or `blocking` instead of reintroducing `in_place`.",
        ));
    }
}

/// Checks a production call expression for removed `off_worker::in_place` or unguarded
/// `tokio::task::block_in_place` invocations.
pub(crate) fn check_async_blocking_call(
    rel: &str,
    callee: &str,
    line: usize,
    findings: &mut Vec<Finding>,
) {
    if callee == "in_place" || callee.ends_with("::in_place") {
        findings.push(Finding::error(
            rel,
            line,
            "rust-async-blocking",
            format!("`{callee}(...)` reintroduces removed `off_worker::in_place` shim."),
            "Offload blocking disk/SQLite work onto `crate::off_worker::off_worker` or `crate::off_worker::blocking`.",
        ));
    } else if (callee == "block_in_place" || callee.ends_with("::block_in_place"))
        && !AUDITED_BLOCK_IN_PLACE_FILES.contains(&rel)
    {
        findings.push(Finding::error(
            rel,
            line,
            "rust-async-blocking",
            format!("`{callee}(...)` blocks Tokio async workers outside audited OS-callback bridges."),
            "Use `crate::off_worker::off_worker` or `crate::off_worker::blocking` instead of `block_in_place`.",
        ));
    }
}

/// Checks a production `use` tree for removed `off_worker::in_place` or unguarded
/// `block_in_place` imports (closing alias bypasses).
pub(crate) fn check_async_blocking_use(
    rel: &str,
    tree: &syn::UseTree,
    prefix: &str,
    findings: &mut Vec<Finding>,
) {
    match tree {
        syn::UseTree::Path(p) => {
            let next = if prefix.is_empty() {
                p.ident.to_string()
            } else {
                format!("{prefix}::{}", p.ident)
            };
            check_async_blocking_use(rel, &p.tree, &next, findings);
        }
        syn::UseTree::Group(g) => {
            for item in &g.items {
                check_async_blocking_use(rel, item, prefix, findings);
            }
        }
        syn::UseTree::Name(n) => check_async_blocking_use_leaf(
            rel,
            prefix,
            &n.ident.to_string(),
            n.ident.span().start().line,
            findings,
        ),
        syn::UseTree::Rename(r) => check_async_blocking_use_leaf(
            rel,
            prefix,
            &r.ident.to_string(),
            r.ident.span().start().line,
            findings,
        ),
        syn::UseTree::Glob(_) => {}
    }
}

fn check_async_blocking_use_leaf(
    rel: &str,
    prefix: &str,
    ident: &str,
    line: usize,
    findings: &mut Vec<Finding>,
) {
    if ident == "in_place" && (prefix == "off_worker" || prefix.ends_with("::off_worker")) {
        findings.push(Finding::error(
            rel,
            line,
            "rust-async-blocking",
            "Imports removed `off_worker::in_place` shim in production code.",
            "Use `crate::off_worker::off_worker` or `crate::off_worker::blocking` instead.",
        ));
    } else if ident == "block_in_place" && !AUDITED_BLOCK_IN_PLACE_FILES.contains(&rel) {
        findings.push(Finding::error(
            rel,
            line,
            "rust-async-blocking",
            "Imports `block_in_place` outside audited OS-callback bridges.",
            "Use `crate::off_worker::off_worker` or `crate::off_worker::blocking` instead of `block_in_place`.",
        ));
    }
}
