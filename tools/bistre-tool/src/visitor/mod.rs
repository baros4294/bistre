//! `syn::visit::Visit` AST walker enforcing all Rust safety, hygiene, and anti-bypass rules.

mod expr_checks;

use std::collections::BTreeSet;

use quote::ToTokens;
use syn::visit::{self, Visit};
use syn::{
    Attribute, ExprCall, ExprMacro, ExprMethodCall, ItemEnum, ItemFn, ItemMod, ItemStatic,
    ItemStruct, Stmt,
};

use crate::Finding;
use crate::async_blocking::{
    check_async_blocking_fn, check_async_blocking_use, check_async_rpc_macro,
    check_canned_template_ident, check_debug_assert_ffi, check_ffi_catch_unwind,
    check_protocol_silent_parse,
};
use crate::attr_checks::{
    check_attribute, check_enum_item, check_struct_item, collect_lazylock_only_helpers,
};
use crate::checks::has_cfg_test;
use crate::fs_read_checks::check_unbounded_fs_read_use;
use crate::json_dom_checks::{check_prod_serde_json_json_macro, check_prod_serde_json_value_use};

const HINT_FILE_NAME: u8 = 1 << 0;
const HINT_STORE: u8 = 1 << 1;
const HINT_LAZY: u8 = 1 << 2;

pub(crate) fn lint_file(
    rel: &str,
    src: &str,
    ast: &syn::File,
    is_test_file: bool,
    findings: &mut Vec<Finding>,
) {
    let lazy_only_helpers = collect_lazylock_only_helpers(ast);
    let mut file_hints = 0_u8;
    if src.contains("file_name") {
        file_hints |= HINT_FILE_NAME;
    }
    if src.contains("store") {
        file_hints |= HINT_STORE;
    }
    if src.contains("LazyLock") || src.contains("OnceLock") {
        file_hints |= HINT_LAZY;
    }
    let mut visitor = AstLinter {
        rel,
        scope: if is_test_file {
            ScopeKind::Test
        } else {
            ScopeKind::Prod
        },
        in_lazy_lock: false,
        in_shell_allowlist: false,
        file_hints,
        current_fn_name: None,
        current_impl_ty: None,
        lazy_only_helpers,
        findings,
    };
    visitor.visit_file(ast);
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ScopeKind {
    Prod,
    Test,
}

struct AstLinter<'a> {
    rel: &'a str,
    scope: ScopeKind,
    in_lazy_lock: bool,
    in_shell_allowlist: bool,
    file_hints: u8,
    current_fn_name: Option<String>,
    current_impl_ty: Option<String>,
    lazy_only_helpers: BTreeSet<String>,
    findings: &'a mut Vec<Finding>,
}

impl AstLinter<'_> {
    fn is_prod(&self) -> bool {
        self.scope == ScopeKind::Prod
    }

    fn push(
        &mut self,
        line: usize,
        rule: &str,
        message: impl Into<String>,
        fix_hint: impl Into<String>,
    ) {
        self.findings
            .push(Finding::error(self.rel, line, rule, message, fix_hint));
    }

    fn check_macro_common(&mut self, mac: &syn::Macro) {
        check_debug_assert_ffi(self.rel, mac, self.findings);
        if self.is_prod() {
            check_prod_serde_json_json_macro(self.rel, mac, self.findings);
            check_async_rpc_macro(self.rel, mac, self.findings);
        }
    }
}

impl<'ast> Visit<'ast> for AstLinter<'_> {
    fn visit_attribute(&mut self, node: &'ast Attribute) {
        check_attribute(self.rel, node, self.findings);
        if !node.path().is_ident("doc") {
            visit::visit_attribute(self, node);
        }
    }

    fn visit_item_use(&mut self, node: &'ast syn::ItemUse) {
        if self.is_prod() && !has_cfg_test(&node.attrs) {
            check_async_blocking_use(self.rel, &node.tree, self.findings);
            check_unbounded_fs_read_use(self.rel, &node.tree, self.findings);
            check_prod_serde_json_value_use(self.rel, &node.tree, self.findings);
        }
        visit::visit_item_use(self, node);
    }

    fn visit_item_mod(&mut self, node: &'ast ItemMod) {
        for attr in &node.attrs {
            check_attribute(self.rel, attr, self.findings);
        }

        let prev_scope = self.scope;
        if has_cfg_test(&node.attrs) {
            self.scope = ScopeKind::Test;
        }
        if let Some((_, items)) = &node.content {
            for item in items {
                self.visit_item(item);
            }
        }
        self.scope = prev_scope;
    }

    fn visit_item_struct(&mut self, node: &'ast ItemStruct) {
        let prev_scope = self.scope;
        if has_cfg_test(&node.attrs) {
            self.scope = ScopeKind::Test;
        }
        if self.is_prod() {
            check_struct_item(self.rel, node, self.findings);
        }
        visit::visit_item_struct(self, node);
        self.scope = prev_scope;
    }

    fn visit_item_enum(&mut self, node: &'ast ItemEnum) {
        let prev_scope = self.scope;
        if has_cfg_test(&node.attrs) {
            self.scope = ScopeKind::Test;
        }
        if self.is_prod() {
            check_enum_item(self.rel, node, self.findings);
        }
        visit::visit_item_enum(self, node);
        self.scope = prev_scope;
    }

    fn visit_item_const(&mut self, node: &'ast syn::ItemConst) {
        let prev_scope = self.scope;
        if has_cfg_test(&node.attrs) {
            self.scope = ScopeKind::Test;
        }
        if self.is_prod() {
            check_canned_template_ident(self.rel, &node.ident, self.findings);
        }
        visit::visit_item_const(self, node);
        self.scope = prev_scope;
    }

    fn visit_item_static(&mut self, node: &'ast ItemStatic) {
        let prev_scope = self.scope;
        let prev_lazy = self.in_lazy_lock;
        if has_cfg_test(&node.attrs) {
            self.scope = ScopeKind::Test;
        }
        if self.is_prod() {
            check_canned_template_ident(self.rel, &node.ident, self.findings);
        }
        if (self.file_hints & HINT_LAZY) != 0 {
            let ty_str = node.ty.to_token_stream().to_string();
            if ty_str.contains("LazyLock") || ty_str.contains("OnceLock") {
                self.in_lazy_lock = true;
            }
        }
        visit::visit_item_static(self, node);
        self.in_lazy_lock = prev_lazy;
        self.scope = prev_scope;
    }

    fn visit_item_fn(&mut self, node: &'ast ItemFn) {
        let prev_scope = self.scope;
        let prev_lazy = self.in_lazy_lock;
        let prev_shell = self.in_shell_allowlist;
        let prev_fn = self.current_fn_name.clone();

        if has_cfg_test(&node.attrs) {
            self.scope = ScopeKind::Test;
        }
        let fn_name = node.sig.ident.to_string();
        self.current_fn_name = Some(fn_name.clone());
        if self.lazy_only_helpers.contains(&fn_name) {
            self.in_lazy_lock = true;
        }
        let lower_fn = fn_name.to_ascii_lowercase();
        if lower_fn.contains("shell")
            && (lower_fn.contains("allow")
                || lower_fn.contains("approve")
                || lower_fn.contains("grant"))
        {
            self.in_shell_allowlist = true;
        }

        if self.is_prod() {
            let line = node.sig.ident.span().start().line;
            check_async_blocking_fn(self.rel, &fn_name, line, self.findings);
            check_protocol_silent_parse(self.rel, None, &node.sig, self.findings);
            check_ffi_catch_unwind(self.rel, node, self.findings);
        }

        visit::visit_item_fn(self, node);

        self.current_fn_name = prev_fn;
        self.in_shell_allowlist = prev_shell;
        self.in_lazy_lock = prev_lazy;
        self.scope = prev_scope;
    }

    fn visit_arm(&mut self, node: &'ast syn::Arm) {
        self.check_arm(node);
    }

    fn visit_stmt(&mut self, node: &'ast Stmt) {
        self.check_stmt(node);
        visit::visit_stmt(self, node);
    }

    fn visit_expr_assign(&mut self, node: &'ast syn::ExprAssign) {
        self.check_expr_assign(node);
        visit::visit_expr_assign(self, node);
    }

    fn visit_expr_path(&mut self, node: &'ast syn::ExprPath) {
        self.check_expr_path(node);
        visit::visit_expr_path(self, node);
    }

    fn visit_expr_call(&mut self, node: &'ast ExprCall) {
        self.check_expr_call(node);
    }

    fn visit_expr_method_call(&mut self, node: &'ast ExprMethodCall) {
        self.check_expr_method_call(node);
    }

    fn visit_expr_if(&mut self, node: &'ast syn::ExprIf) {
        self.check_expr_if(node);
        visit::visit_expr_if(self, node);
    }

    fn visit_expr_macro(&mut self, node: &'ast ExprMacro) {
        self.check_expr_macro(node);
        visit::visit_expr_macro(self, node);
    }

    fn visit_stmt_macro(&mut self, node: &'ast syn::StmtMacro) {
        self.check_macro_common(&node.mac);
        visit::visit_stmt_macro(self, node);
    }

    fn visit_item_impl(&mut self, node: &'ast syn::ItemImpl) {
        let prev = self.current_impl_ty.take();
        if let syn::Type::Path(tp) = &*node.self_ty
            && let Some(seg) = tp.path.segments.last()
        {
            self.current_impl_ty = Some(seg.ident.to_string());
        }
        visit::visit_item_impl(self, node);
        self.current_impl_ty = prev;
    }

    fn visit_impl_item_fn(&mut self, node: &'ast syn::ImplItemFn) {
        let prev = self.scope;
        if has_cfg_test(&node.attrs) {
            self.scope = ScopeKind::Test;
        }
        if self.is_prod() {
            check_protocol_silent_parse(
                self.rel,
                self.current_impl_ty.as_deref(),
                &node.sig,
                self.findings,
            );
        }
        visit::visit_impl_item_fn(self, node);
        self.scope = prev;
    }

    fn visit_impl_item_macro(&mut self, node: &'ast syn::ImplItemMacro) {
        let prev = self.scope;
        if has_cfg_test(&node.attrs) {
            self.scope = ScopeKind::Test;
        }
        self.check_macro_common(&node.mac);
        visit::visit_impl_item_macro(self, node);
        self.scope = prev;
    }

    fn visit_lit_str(&mut self, node: &'ast syn::LitStr) {
        self.check_lit_str(node);
    }
}
