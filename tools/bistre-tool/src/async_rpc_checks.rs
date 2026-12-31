//! AST guards for `async_methods!` and `rewind_impl!` RPC macros to prevent direct
//! blocking storage or vault calls on Tokio async workers.

use crate::Finding;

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

const ALLOWED_INLINE_STORAGE_METHODS: &[&str] = &[
    "try_replay_live_events_from_ring",
    "latest_event_cursor",
    "clone",
];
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
                        "Blocking async RPC I/O: `{}` invokes blocking vault call `{last}(...)` directly on a Tokio worker.",
                        self.rpc_name
                    ),
                    "Wrap blocking storage/vault work in `crate::off_worker::off_worker` or `crate::off_worker::blocking` (see `docs/ARCHITECTURE.md`).",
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
                        "Blocking async RPC I/O: `{}` calls `{}.storage.{method}(...)` directly on a Tokio worker.",
                        self.rpc_name, self.this_ident
                    ),
                    "Offload storage calls with `crate::off_worker::off_worker(&self.storage, move |s| ...)` (see `docs/ARCHITECTURE.md`).",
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
                        "Blocking async RPC I/O: `{}` invokes blocking vault method `.{method}(...)` directly on a Tokio worker.",
                        self.rpc_name
                    ),
                    "Offload blocking vault calls with `crate::off_worker::blocking(move || ...)` (see `docs/ARCHITECTURE.md`).",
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
