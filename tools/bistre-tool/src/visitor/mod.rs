//! `syn::visit::Visit` AST walker enforcing Rust safety, hygiene, and anti-bypass rules.

mod expr_checks;

use syn::visit::{self, Visit};
use syn::{
    Attribute, ExprCall, ExprMacro, ExprMethodCall, ItemEnum, ItemFn, ItemMod, ItemStatic,
    ItemStruct, Stmt,
};

use crate::Finding;
use crate::allowlist_checks::AllowlistHits;
use crate::async_rpc_checks::check_async_rpc_macro;
use crate::attr_checks::{check_attribute, check_enum_item, check_struct_item};
use crate::checks::has_cfg_test;
use crate::json_dom_checks::{check_prod_serde_json_json_macro, check_prod_serde_json_value_use};
use crate::rust_boundary_checks::{
    check_debug_assert_ffi, check_ffi_catch_unwind, check_protocol_silent_parse,
};

const HINT_STORE: u8 = 1 << 0;

#[derive(Default)]
pub(crate) struct SplitFindings {
    pub(crate) always: Vec<Finding>,
    pub(crate) prod_only: Vec<Finding>,
    pub(crate) always_hits: AllowlistHits,
    pub(crate) prod_only_hits: AllowlistHits,
}

pub(crate) fn lint_file(
    rel: &str,
    src: &str,
    ast: &syn::File,
    is_test_file: bool,
    findings: &mut Vec<Finding>,
    hits: &mut AllowlistHits,
) {
    if is_test_file {
        let mut prod_ignored = Vec::new();
        let mut prod_hits_ignored = AllowlistHits::default();
        run_visitor(
            rel,
            src,
            ast,
            ScopeKind::Test,
            findings,
            &mut prod_ignored,
            hits,
            &mut prod_hits_ignored,
        );
    } else {
        let split = lint_file_split(rel, src, ast);
        findings.extend(split.always);
        findings.extend(split.prod_only);
        hits.merge(split.always_hits);
        hits.merge(split.prod_only_hits);
    }
}

pub(crate) fn lint_file_split(rel: &str, src: &str, ast: &syn::File) -> SplitFindings {
    let mut split = SplitFindings::default();
    run_visitor(
        rel,
        src,
        ast,
        ScopeKind::Prod,
        &mut split.always,
        &mut split.prod_only,
        &mut split.always_hits,
        &mut split.prod_only_hits,
    );
    split
}

fn run_visitor(
    rel: &str,
    src: &str,
    ast: &syn::File,
    scope: ScopeKind,
    always_findings: &mut Vec<Finding>,
    prod_only_findings: &mut Vec<Finding>,
    always_hits: &mut AllowlistHits,
    prod_only_hits: &mut AllowlistHits,
) {
    let mut file_hints = 0_u8;
    if src.contains("store") {
        file_hints |= HINT_STORE;
    }
    let mut visitor = AstLinter {
        rel,
        scope,
        file_hints,
        current_impl_ty: None,
        always_findings,
        prod_only_findings,
        always_hits,
        prod_only_hits,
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
    file_hints: u8,
    current_impl_ty: Option<String>,
    always_findings: &'a mut Vec<Finding>,
    prod_only_findings: &'a mut Vec<Finding>,
    always_hits: &'a mut AllowlistHits,
    prod_only_hits: &'a mut AllowlistHits,
}

impl AstLinter<'_> {
    fn is_prod(&self) -> bool {
        self.scope == ScopeKind::Prod
    }

    fn push_always(
        &mut self,
        line: usize,
        rule: &str,
        message: impl Into<String>,
        fix_hint: impl Into<String>,
    ) {
        self.always_findings
            .push(Finding::error(self.rel, line, rule, message, fix_hint));
    }

    fn push_prod(
        &mut self,
        line: usize,
        rule: &str,
        message: impl Into<String>,
        fix_hint: impl Into<String>,
    ) {
        self.prod_only_findings
            .push(Finding::error(self.rel, line, rule, message, fix_hint));
    }

    fn check_macro_common(&mut self, mac: &syn::Macro) {
        check_debug_assert_ffi(self.rel, mac, self.always_findings);
        if self.is_prod() {
            check_prod_serde_json_json_macro(self.rel, mac, self.prod_only_findings);
            check_async_rpc_macro(self.rel, mac, self.prod_only_findings);
        }
    }
}

impl<'ast> Visit<'ast> for AstLinter<'_> {
    fn visit_attribute(&mut self, node: &'ast Attribute) {
        let prod = self.is_prod().then_some(&mut *self.prod_only_findings);
        check_attribute(self.rel, node, prod, self.always_findings, self.always_hits);
        if !node.path().is_ident("doc") {
            visit::visit_attribute(self, node);
        }
    }

    fn visit_item_use(&mut self, node: &'ast syn::ItemUse) {
        let prev_scope = self.scope;
        if has_cfg_test(&node.attrs) {
            self.scope = ScopeKind::Test;
        }
        if self.is_prod() {
            check_prod_serde_json_value_use(self.rel, &node.tree, self.prod_only_findings);
        }
        visit::visit_item_use(self, node);
        self.scope = prev_scope;
    }

    fn visit_item_mod(&mut self, node: &'ast ItemMod) {
        let prev_scope = self.scope;
        if has_cfg_test(&node.attrs) {
            self.scope = ScopeKind::Test;
        }
        for attr in &node.attrs {
            let prod = self.is_prod().then_some(&mut *self.prod_only_findings);
            check_attribute(self.rel, attr, prod, self.always_findings, self.always_hits);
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
            check_struct_item(self.rel, node, self.prod_only_findings);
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
            check_enum_item(self.rel, node, self.prod_only_findings);
        }
        visit::visit_item_enum(self, node);
        self.scope = prev_scope;
    }

    fn visit_item_const(&mut self, node: &'ast syn::ItemConst) {
        let prev_scope = self.scope;
        if has_cfg_test(&node.attrs) {
            self.scope = ScopeKind::Test;
        }
        visit::visit_item_const(self, node);
        self.scope = prev_scope;
    }

    fn visit_item_static(&mut self, node: &'ast ItemStatic) {
        let prev_scope = self.scope;
        if has_cfg_test(&node.attrs) {
            self.scope = ScopeKind::Test;
        }
        visit::visit_item_static(self, node);
        self.scope = prev_scope;
    }

    fn visit_item_type(&mut self, node: &'ast syn::ItemType) {
        let prev_scope = self.scope;
        if has_cfg_test(&node.attrs) {
            self.scope = ScopeKind::Test;
        }
        visit::visit_item_type(self, node);
        self.scope = prev_scope;
    }

    fn visit_item_trait(&mut self, node: &'ast syn::ItemTrait) {
        let prev_scope = self.scope;
        if has_cfg_test(&node.attrs) {
            self.scope = ScopeKind::Test;
        }
        visit::visit_item_trait(self, node);
        self.scope = prev_scope;
    }

    fn visit_item_fn(&mut self, node: &'ast ItemFn) {
        let prev_scope = self.scope;
        if has_cfg_test(&node.attrs) {
            self.scope = ScopeKind::Test;
        }
        if self.is_prod() {
            check_protocol_silent_parse(
                self.rel,
                None,
                &node.sig,
                self.prod_only_findings,
                self.prod_only_hits,
            );
            check_ffi_catch_unwind(self.rel, node, self.prod_only_findings);
        }
        visit::visit_item_fn(self, node);
        self.scope = prev_scope;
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
        let prev_scope = self.scope;
        if has_cfg_test(&node.attrs) {
            self.scope = ScopeKind::Test;
        }
        let prev = self.current_impl_ty.take();
        if let syn::Type::Path(tp) = &*node.self_ty
            && let Some(seg) = tp.path.segments.last()
        {
            self.current_impl_ty = Some(seg.ident.to_string());
        }
        visit::visit_item_impl(self, node);
        self.current_impl_ty = prev;
        self.scope = prev_scope;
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
                self.prod_only_findings,
                self.prod_only_hits,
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
