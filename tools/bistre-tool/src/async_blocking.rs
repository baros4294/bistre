//! AST guards forbidding reintroduction of `off_worker::in_place` and restricting
//! `tokio::task::block_in_place` to audited synchronous OS-callback bridges.

use crate::Finding;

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

struct AsyncRpcMacroArm {
    this_ident: String,
    method_name: String,
    body: syn::Expr,
}

fn parse_async_rpc_macro_arms(
    tokens: proc_macro2::TokenStream,
) -> syn::Result<Vec<AsyncRpcMacroArm>> {
    use syn::ext::IdentExt;
    use syn::parse::Parser;
    let parser = |input: syn::parse::ParseStream<'_>| {
        let mut arms = Vec::new();
        while !input.is_empty() {
            let this_ident = syn::Ident::parse_any(input)?;
            let _dot: syn::Token![.] = input.parse()?;
            let name = syn::Ident::parse_any(input)?;
            let args;
            syn::parenthesized!(args in input);
            let _arg_tokens: proc_macro2::TokenStream = args.parse()?;
            let _arrow: syn::Token![->] = input.parse()?;
            let _ret: syn::Type = input.parse()?;
            let _fat_arrow: syn::Token![=>] = input.parse()?;
            let body: syn::Expr = input.parse()?;
            let _semi: syn::Token![;] = input.parse()?;
            arms.push(AsyncRpcMacroArm {
                this_ident: this_ident.to_string(),
                method_name: name.to_string(),
                body,
            });
        }
        Ok(arms)
    };
    parser.parse2(tokens)
}

const ALLOWED_INLINE_STORAGE_METHODS: &[&str] = &["try_replay_live_events_from_ring", "clone"];
const OFFLOAD_CALLEES: &[&str] = &[
    "off_worker",
    "blocking",
    "off_worker_erased",
    "blocking_erased",
    "spawn_blocking_erased",
];
const BLOCKING_VAULT_METHODS: &[&str] = &[
    "unlock",
    "reset_with_archive",
    "set_secret",
    "get_secret",
    "delete_secret",
    "rotate_key",
    "delete_vault_key_blocking",
];

fn expr_is_self_member(expr: &syn::Expr, this_ident: &str, member: &str) -> bool {
    match expr {
        syn::Expr::Field(field) => {
            matches!(&field.member, syn::Member::Named(id) if id == member)
                && matches!(&*field.base, syn::Expr::Path(p) if p.path.is_ident(this_ident))
        }
        syn::Expr::MethodCall(call) => {
            call.method == member
                && call.args.is_empty()
                && matches!(&*call.receiver, syn::Expr::Path(p) if p.path.is_ident(this_ident))
        }
        syn::Expr::Reference(r) => expr_is_self_member(&r.expr, this_ident, member),
        syn::Expr::Paren(p) => expr_is_self_member(&p.expr, this_ident, member),
        _ => false,
    }
}

struct AsyncRpcBodyVisitor<'a> {
    rel: &'a str,
    this_ident: &'a str,
    rpc_name: &'a str,
    in_offload: bool,
    findings: &'a mut Vec<Finding>,
}

impl<'ast> syn::visit::Visit<'ast> for AsyncRpcBodyVisitor<'_> {
    fn visit_expr_call(&mut self, node: &'ast syn::ExprCall) {
        use syn::spanned::Spanned;
        if let syn::Expr::Path(ep) = &*node.func {
            let last = ep
                .path
                .segments
                .last()
                .map_or_default(|s| s.ident.to_string());
            if OFFLOAD_CALLEES.contains(&last.as_str()) {
                let prev = self.in_offload;
                self.in_offload = true;
                syn::visit::visit_expr_call(self, node);
                self.in_offload = prev;
                return;
            }
            if !self.in_offload && BLOCKING_VAULT_METHODS.contains(&last.as_str()) {
                self.findings.push(Finding::error(
                    self.rel,
                    ep.span().start().line,
                    "rust-async-rpc-direct-io",
                    format!(
                        "Async RPC `{}` invokes blocking vault call `{last}(...)` directly on Tokio worker.",
                        self.rpc_name
                    ),
                    "Wrap blocking storage/vault work in `crate::off_worker::off_worker` or `crate::off_worker::blocking`.",
                ));
            }
        }
        syn::visit::visit_expr_call(self, node);
    }

    fn visit_expr_method_call(&mut self, node: &'ast syn::ExprMethodCall) {
        let method = node.method.to_string();
        if OFFLOAD_CALLEES.contains(&method.as_str()) {
            let prev = self.in_offload;
            self.in_offload = true;
            syn::visit::visit_expr_method_call(self, node);
            self.in_offload = prev;
            return;
        }
        if !self.in_offload {
            let line = node.method.span().start().line;
            if expr_is_self_member(&node.receiver, self.this_ident, "storage")
                && !ALLOWED_INLINE_STORAGE_METHODS.contains(&method.as_str())
            {
                self.findings.push(Finding::error(
                    self.rel,
                    line,
                    "rust-async-rpc-direct-io",
                    format!(
                        "Async RPC `{}` calls `{}.storage.{method}(...)` directly on Tokio worker.",
                        self.rpc_name, self.this_ident
                    ),
                    "Offload storage calls with `crate::off_worker::off_worker(&self.storage, move |s| ...)`.",
                ));
            } else if (expr_is_self_member(&node.receiver, self.this_ident, "vault")
                && method != "clone")
                || BLOCKING_VAULT_METHODS.contains(&method.as_str())
            {
                self.findings.push(Finding::error(
                    self.rel,
                    line,
                    "rust-async-rpc-direct-io",
                    format!(
                        "Async RPC `{}` invokes blocking vault method `.{method}(...)` directly on Tokio worker.",
                        self.rpc_name
                    ),
                    "Offload blocking vault calls with `crate::off_worker::blocking(move || ...)`.",
                ));
            }
        }
        syn::visit::visit_expr_method_call(self, node);
    }
}

/// Checks `async_methods!` and `rewind_impl!` macro invocations in production code for direct
/// `self.storage` or blocking vault calls outside `off_worker` / `blocking`.
pub(crate) fn check_async_rpc_macro(rel: &str, mac: &syn::Macro, findings: &mut Vec<Finding>) {
    use syn::visit::Visit;
    let Some(last) = mac.path.segments.last() else {
        return;
    };
    let name = last.ident.to_string();
    if !matches!(name.as_str(), "async_methods" | "rewind_impl") {
        return;
    }
    let Ok(arms) = parse_async_rpc_macro_arms(mac.tokens.clone()) else {
        return;
    };
    for arm in arms {
        let mut checker = AsyncRpcBodyVisitor {
            rel,
            this_ident: &arm.this_ident,
            rpc_name: &arm.method_name,
            in_offload: false,
            findings,
        };
        checker.visit_expr(&arm.body);
    }
}

/// Pre-existing `bistre-protocol` types whose infallible `parse(&str) -> Self` predates the
/// fail-closed enum boundary migration (mostly `Unknown` / `Custom` forward-compat parsers).
pub(crate) const AUDITED_PROTOCOL_PARSE_TYPES: &[(&str, &str)] = &[
    (
        "crates/bistre-protocol/src/context_resolve.rs",
        "ContextMentionKind",
    ),
    ("crates/bistre-protocol/src/dag/mod.rs", "NodeKind"),
    ("crates/bistre-protocol/src/dialect.rs", "ProviderDialect"),
    (
        "crates/bistre-protocol/src/events/approval.rs",
        "ToolApprovalDecision",
    ),
    (
        "crates/bistre-protocol/src/events/approval.rs",
        "GoalStatus",
    ),
    (
        "crates/bistre-protocol/src/generation.rs",
        "ReasoningEffort",
    ),
    (
        "crates/bistre-protocol/src/records.rs",
        "StorageFileCategory",
    ),
    ("crates/bistre-protocol/src/settings.rs", "TrustPreset"),
    ("crates/bistre-protocol/src/settings.rs", "UnattendedPolicy"),
    ("crates/bistre-protocol/src/settings.rs", "ServiceTier"),
    (
        "crates/bistre-protocol/src/subagent.rs",
        "SubagentInspectMode",
    ),
    ("crates/bistre-protocol/src/todo.rs", "TodoStatus"),
];

/// Rejects silent fallback `fn parse(&str) -> Self` helpers in `crates/bistre-protocol/src/`.
pub(crate) fn check_protocol_silent_parse(
    rel: &str,
    impl_ty: Option<&str>,
    sig: &syn::Signature,
    findings: &mut Vec<Finding>,
) {
    use quote::ToTokens;
    if !rel.starts_with("crates/bistre-protocol/src/") || sig.ident != "parse" {
        return;
    }
    if let Some(ty_name) = impl_ty
        && AUDITED_PROTOCOL_PARSE_TYPES.contains(&(rel, ty_name))
    {
        return;
    }
    let has_str_arg = sig.inputs.iter().any(|arg| {
        matches!(arg, syn::FnArg::Typed(pat_ty) if pat_ty.ty.to_token_stream().to_string().contains("str"))
    });
    if !has_str_arg {
        return;
    }
    let syn::ReturnType::Type(_, ret_ty) = &sig.output else {
        return;
    };
    let ret_str = ret_ty.to_token_stream().to_string().replace(' ', "");
    let is_fallible = ret_str.starts_with("Option<")
        || ret_str.starts_with("Result<")
        || ret_str.starts_with("BistreResult<")
        || ret_str.contains("::Option<")
        || ret_str.contains("::Result<");
    if !is_fallible {
        findings.push(Finding::error(
            rel,
            sig.ident.span().start().line,
            "rust-protocol-silent-parse",
            format!(
                "Silent fallback `parse(&str) -> {ret_str}` in `bistre-protocol` hides corrupt/unknown values."
            ),
            "Replace with fail-closed `try_parse(&str) -> Option<Self>` and `TryFrom<&str, Error = BistreError>`.",
        ));
    }
}

pub(crate) fn check_debug_assert_ffi(rel: &str, mac: &syn::Macro, findings: &mut Vec<Finding>) {
    use syn::spanned::Spanned;
    if crate::checks::is_debug_assert_macro(&mac.path)
        && crate::checks::tokens_contain_ffi_path(mac.tokens.clone())
    {
        let mac_name = crate::checks::path_to_string(&mac.path);
        findings.push(Finding::error(
            rel,
            mac.span().start().line,
            "rust-debug-assert-ffi",
            format!(
                "`{mac_name}!` invokes an FFI call (`libc::`/`windows_sys::`) that is stripped in release builds."
            ),
            "Execute the FFI call unconditionally, bind its return value, and propagate or handle errors explicitly.",
        ));
    }
}

pub(crate) fn check_ffi_catch_unwind(rel: &str, node: &syn::ItemFn, findings: &mut Vec<Finding>) {
    use quote::ToTokens;
    if let Some(abi) = &node.sig.abi
        && let Some(abi_name) = &abi.name
        && matches!(abi_name.value().as_str(), "C" | "system")
    {
        let body_tokens = node.block.to_token_stream().to_string();
        if !body_tokens.contains("catch_unwind") {
            findings.push(Finding::error(
                rel,
                node.sig.ident.span().start().line,
                "ffi-safety",
                format!(
                    "FFI function `{}` must guard its body with `std::panic::catch_unwind(...)`.",
                    node.sig.ident
                ),
                "Wrap the FFI body in `std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| ...))`.",
            ));
        }
    }
}

pub(crate) fn check_prod_lit_str(rel: &str, node: &syn::LitStr, findings: &mut Vec<Finding>) {
    let val = node.value();
    let line = node.span().start().line;
    if rel != "crates/bistre-storage/src/wal_maintenance.rs"
        && crate::checks::is_without_rowid_large_table(&val)
    {
        findings.push(Finding::error(
            rel,
            line,
            "rust-sqlite-without-rowid",
            "SQLite `WITHOUT ROWID` table contains TEXT/BLOB columns (causes B-tree write amplification).",
            "Remove `WITHOUT ROWID` from tables holding variable-length TEXT or BLOB payloads.",
        ));
    }
    if crate::checks::has_literal_store_true(&val) {
        findings.push(Finding::error(
            rel,
            line,
            "rust-literal-store-true",
            "Literal store=true in production string enables provider-side prompt retention.",
            "Default `store` to `false` or gate it behind an explicit user setting.",
        ));
    }
    if rel.starts_with("crates/") && rel.contains("/src/") {
        if crate::checks::is_hardcoded_model_literal(&val) {
            findings.push(Finding::error(
                rel,
                line,
                "hardcoded-model",
                "Hardcodes a model ID in production Rust code; read models from the provider registry.",
                "Resolve model identifiers from the provider catalog/registry instead of string literals (see `AGENTS.md` invariant 4 and `docs/PROVIDERS_AND_AGENT.md`).",
            ));
        }
        if let Some(brand) = crate::checks::find_banned_brand(&val) {
            findings.push(Finding::error(
                rel,
                line,
                "device-brand",
                format!("Names OEM device brand (`{brand}`) in production Rust code."),
                "Use generic platform capability checks instead of OEM brand names.",
            ));
        }
    }
}
