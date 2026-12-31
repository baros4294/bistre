//! Expression, statement, macro, and literal check helpers for [`AstLinter`].

use quote::ToTokens;
use syn::spanned::Spanned;
use syn::visit;
use syn::{Expr, ExprCall, ExprMacro, ExprMethodCall, Stmt};

use super::{AstLinter, HINT_STORE};
use crate::checks::{
    has_literal_store_true, is_bare_wildcard_pat, is_direct_critical_call, path_to_string,
};
use crate::json_dom_checks::{
    check_hot_path_json_dom_call, check_hot_path_json_dom_local, check_prod_serde_json_value_path,
};
use crate::rust_boundary_checks::check_prod_lit_str;

const SHELL_ALLOWLIST_PREFIX: &str = "crates/bistre-core/src/agent/shell_prefix_allowlist/";

impl AstLinter<'_> {
    pub(super) fn check_stmt(&mut self, node: &Stmt) {
        if let Stmt::Local(local) = node {
            if local.init.is_some() && is_bare_wildcard_pat(&local.pat) {
                self.push_always(
                    local.span().start().line,
                    "error-silencing",
                    "Error silencing: `let _ = ...` discards a value without handling or logging it.",
                    "Propagate the Result with `?`, handle it explicitly, or bind a descriptive name if intentional (see `AGENTS.md` invariant 5).",
                );
            }
            if self.is_prod() {
                check_hot_path_json_dom_local(
                    self.rel,
                    local,
                    self.prod_only_findings,
                    self.prod_only_hits,
                );
            }
        }
    }

    pub(super) fn check_expr_assign(&mut self, node: &syn::ExprAssign) {
        if let Expr::Infer(_) = &*node.left {
            self.push_always(
                node.span().start().line,
                "error-silencing",
                "Error silencing: `_ = ...` discards a value without handling or logging it.",
                "Propagate the Result with `?` or log a typed DiagnosticKey (see `AGENTS.md` invariant 5).",
            );
        }
    }

    pub(super) fn check_expr_path(&mut self, node: &syn::ExprPath) {
        if self.is_prod() {
            check_prod_serde_json_value_path(self.rel, node, self.prod_only_findings);
        }
    }

    pub(super) fn check_expr_call(&mut self, node: &ExprCall) {
        if let Expr::Path(ep) = &*node.func {
            let callee = path_to_string(&ep.path);
            if self.is_prod() {
                check_hot_path_json_dom_call(
                    self.rel,
                    ep,
                    &callee,
                    self.prod_only_findings,
                    self.prod_only_hits,
                );
            }
        }
        visit::visit_expr_call(self, node);
    }

    pub(super) fn check_expr_method_call(&mut self, node: &ExprMethodCall) {
        let method = node.method.to_string();

        if self.is_prod() && self.rel.starts_with(SHELL_ALLOWLIST_PREFIX) && method == "file_name" {
            self.push_prod(
                node.method.span().start().line,
                "rust-shell-allowlist-filename",
                "Shell allowlist spoofing risk: `.file_name()` strips directory paths when matching shell executables.",
                "Reject commands containing path separators or resolve canonical executable paths against trusted system dirs (see `docs/PROVIDERS_AGENT.md`).",
            );
        }

        if self.is_prod() && matches!(method.as_str(), "unwrap" | "expect") {
            self.push_prod(
                node.method.span().start().line,
                "rust-prod-unwrap-expect",
                format!(
                    "Production panic risk: `.{method}()` in production Rust code can panic at runtime."
                ),
                "Propagate errors with `?`, match explicitly, or parse into a validated type at the boundary (see `SOUL.md`, `AGENTS.md` invariant 3, and `docs/ARCHITECTURE.md`).",
            );
        }

        if self.is_prod()
            && matches!(method.as_str(), "unwrap_or" | "unwrap_or_else")
            && is_direct_critical_call(&node.receiver)
        {
            self.push_prod(
                node.method.span().start().line,
                "error-silencing",
                format!(
                    "Error silencing: `.{method}()` drops a storage, vault, or policy error in production code."
                ),
                "Propagate the error with `?` or log a typed DiagnosticKey (see `AGENTS.md` invariant 5).",
            );
        }

        visit::visit_expr_method_call(self, node);
    }

    pub(super) fn check_expr_if(&mut self, node: &syn::ExprIf) {
        if self.is_prod()
            && let Expr::Let(expr_let) = &*node.cond
            && expr_let.pat.to_token_stream().to_string().starts_with("Ok")
            && node.else_branch.is_none()
            && is_direct_critical_call(&expr_let.expr)
        {
            self.push_prod(
                expr_let.span().start().line,
                "error-silencing",
                "Error silencing: `if let Ok(...)` without an `else` branch drops a storage, vault, or policy error.",
                "Propagate with `?` or handle and log the `Err` branch explicitly (see `AGENTS.md` invariant 5).",
            );
        }
    }

    pub(super) fn check_expr_macro(&mut self, node: &ExprMacro) {
        self.check_macro_common(&node.mac);
        if self.is_prod() && (self.file_hints & HINT_STORE) != 0 {
            let tokens = node.mac.tokens.to_string();
            if has_literal_store_true(&tokens) {
                self.push_prod(
                    node.mac.span().start().line,
                    "rust-literal-store-true",
                    "Prompt retention hazard: literal `\"store\": true` in production macro payload enables provider-side prompt retention.",
                    "Default `store` to `false` or gate it explicitly behind an opt-in privacy setting (see `docs/PROVIDERS_AGENT.md`).",
                );
            }
        }
    }

    pub(super) fn check_lit_str(&mut self, node: &syn::LitStr) {
        if self.is_prod() {
            check_prod_lit_str(self.rel, node, self.prod_only_findings, self.prod_only_hits);
        }
    }
}
