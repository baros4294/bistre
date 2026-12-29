//! Expression, statement, macro, literal, and match-arm check helpers for [`AstLinter`].

use quote::ToTokens;
use syn::spanned::Spanned;
use syn::visit;
use syn::{Expr, ExprCall, ExprMacro, ExprMethodCall, Stmt};

use super::{AstLinter, HINT_FILE_NAME, HINT_STORE};
use crate::async_blocking::{check_async_blocking_call, check_prod_lit_str};
use crate::checks::{
    has_literal_store_true, is_bare_wildcard_pat, is_direct_critical_call, path_to_string,
};
use crate::fs_read_checks::check_unbounded_fs_read_call;
use crate::json_dom_checks::{
    check_hot_path_json_dom_call, check_hot_path_json_dom_local, check_prod_serde_json_value_path,
};

impl AstLinter<'_> {
    pub(super) fn check_arm(&mut self, node: &syn::Arm) {
        if (self.file_hints & HINT_FILE_NAME) == 0 {
            visit::visit_arm(self, node);
            return;
        }
        let prev_shell = self.in_shell_allowlist;
        let pat_str = node.pat.to_token_stream().to_string();
        let body_str = node.body.to_token_stream().to_string();
        if pat_str.contains("\"shell\"")
            || body_str.contains("SAFE_SUBCOMMAND_EXES")
            || body_str.contains("NEVER_CHAT_GRANT_EXES")
        {
            self.in_shell_allowlist = true;
        }
        visit::visit_arm(self, node);
        self.in_shell_allowlist = prev_shell;
    }

    pub(super) fn check_stmt(&mut self, node: &Stmt) {
        if let Stmt::Local(local) = node {
            if local.init.is_some() && is_bare_wildcard_pat(&local.pat) {
                self.push(
                    local.span().start().line,
                    "error-silencing",
                    "Discards a value with `let _ = ...`; handle, propagate, or log it.",
                    "Propagate the Result with `?`, handle it explicitly, or bind a descriptive name if intentional (see `AGENTS.md` invariant 5 and `CONTRIBUTING.md`).",
                );
            }
            if self.is_prod() {
                check_hot_path_json_dom_local(self.rel, local, self.findings);
            }
        }
    }

    pub(super) fn check_expr_assign(&mut self, node: &syn::ExprAssign) {
        if let Expr::Infer(_) = &*node.left {
            self.push(
                node.span().start().line,
                "error-silencing",
                "Discards a value with `_ = ...`; handle, propagate, or log it.",
                "Propagate the Result with `?` or log a typed DiagnosticKey (see `AGENTS.md` invariant 5 and `CONTRIBUTING.md`).",
            );
        }
    }

    pub(super) fn check_expr_path(&mut self, node: &syn::ExprPath) {
        if self.is_prod() {
            check_prod_serde_json_value_path(self.rel, node, self.findings);
        }
    }

    pub(super) fn check_expr_call(&mut self, node: &ExprCall) {
        if let Expr::Path(ep) = &*node.func {
            let callee = path_to_string(&ep.path);
            if callee.ends_with("LazyLock::new") || callee.ends_with("OnceLock::get_or_init") {
                let prev = self.in_lazy_lock;
                self.in_lazy_lock = true;
                visit::visit_expr_call(self, node);
                self.in_lazy_lock = prev;
                return;
            }
            if self.is_prod() {
                let line = ep.span().start().line;
                check_async_blocking_call(self.rel, &callee, line, self.findings);
                check_unbounded_fs_read_call(self.rel, &callee, line, self.findings);
                check_hot_path_json_dom_call(self.rel, ep, &callee, self.findings);
            }
            if self.is_prod()
                && (callee == "literal_choice" || callee.ends_with("::literal_choice"))
                && !(self.rel == "crates/bistre-protocol/src/settings_ui/project.rs"
                    && self.current_fn_name.as_deref() == Some("general_language_section"))
            {
                let msg = format!(
                    "`{callee}(...)` hardcodes a non-localized settings choice outside `SettingId::Locale` language autonyms."
                );
                let hint = "Use `choice(value, label_key, icon)` with a localized catalog key instead of `literal_choice`.";
                self.push(
                    ep.span().start().line,
                    "rust-literal-choice-outside-language",
                    msg,
                    hint,
                );
            }
            if self.is_prod()
                && !self.in_lazy_lock
                && matches!(
                    callee.as_str(),
                    "Regex::new"
                        | "regex::Regex::new"
                        | "RegexBuilder::new"
                        | "regex::RegexBuilder::new"
                )
            {
                let msg =
                    format!("`{callee}(...)` compiles a regex at runtime outside `LazyLock`.");
                let hint =
                    "Hoist the compiled regex into a `static RE: LazyLock<...>` initializer.";
                self.push(
                    ep.span().start().line,
                    "rust-regex-outside-lazylock",
                    msg,
                    hint,
                );
            }
        }
        visit::visit_expr_call(self, node);
    }

    pub(super) fn check_expr_method_call(&mut self, node: &ExprMethodCall) {
        if node.method == "get_or_init" {
            let prev = self.in_lazy_lock;
            self.in_lazy_lock = true;
            visit::visit_expr_method_call(self, node);
            self.in_lazy_lock = prev;
            return;
        }

        let method = node.method.to_string();

        if self.is_prod() && self.in_shell_allowlist && method == "file_name" {
            self.push(
                node.method.span().start().line,
                "rust-shell-allowlist-filename",
                "`.file_name()` in shell command allowlist strips directory path, allowing spoofed binaries.",
                "Reject commands containing path separators or resolve canonical executable paths against trusted system dirs.",
            );
        }

        if self.is_prod() && matches!(method.as_str(), "unwrap" | "expect") {
            self.push(
                node.method.span().start().line,
                "rust-prod-unwrap-expect",
                format!("Production Rust code invokes `.{method}()` which can panic at runtime."),
                "Propagate errors with `?`, match explicitly, or parse into a validated type at the boundary (see `SOUL.md`, `AGENTS.md` invariant 3, and `docs/ARCHITECTURE.md`).",
            );
        }

        if self.is_prod()
            && matches!(method.as_str(), "ok" | "unwrap_or" | "unwrap_or_else")
            && is_direct_critical_call(&node.receiver)
        {
            self.push(
                node.method.span().start().line,
                "error-silencing",
                format!("Drops a storage/vault/policy error via `.{method}()` in production code."),
                "Propagate the error with `?` or log a typed DiagnosticKey (see `AGENTS.md` invariant 5 and `CONTRIBUTING.md`).",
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
            self.push(
                expr_let.span().start().line,
                "error-silencing",
                "Silently drops a storage/vault/policy error via `if let Ok(...)` without an `else` branch.",
                "Propagate with `?` or handle/log the `Err` branch explicitly (see `AGENTS.md` invariant 5 and `CONTRIBUTING.md`).",
            );
        }
    }

    pub(super) fn check_expr_macro(&mut self, node: &ExprMacro) {
        self.check_macro_common(&node.mac);
        if self.is_prod() && (self.file_hints & HINT_STORE) != 0 {
            let tokens = node.mac.tokens.to_string();
            if has_literal_store_true(&tokens) {
                self.push(
                    node.mac.span().start().line,
                    "rust-literal-store-true",
                    "Literal store=true in production payload enables provider-side prompt retention.",
                    "Default `store` to `false` or gate it explicitly behind an opt-in privacy setting.",
                );
            }
        }
    }

    pub(super) fn check_lit_str(&mut self, node: &syn::LitStr) {
        if self.is_prod() {
            check_prod_lit_str(self.rel, node, self.findings);
        }
    }
}
