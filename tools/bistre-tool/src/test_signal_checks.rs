//! AST and repository-level test-signal guards keeping Rust and Dart tests high-signal.
//!
//! Enforces:
//! - `test-zero-assertions`: Rust `#[test]` / `#[tokio::test]` without `#[should_panic]`
//!   must verify observable behavior (assertions, helper verifiers, or error-returning checks).
//! - `test-no-duplicate-source-scan`: Bans copy-pasted `count_prod_sloc` / `collect_rs_files`
//!   helpers inside crate tests (`bistre-tool` owns repo-wide static checks).
//! - `test-mock-allowlist`: Allows `Mock*`/`Fake*`/`Stub*`/`Noop*` trait impls in `crates/`
//!   strictly for audited OS, hardware, and transport-boundary traits.
//! - `dart-stub-sloc-ratchet`: Caps total SLOC of Flutter test support stubs so mock layers
//!   can only shrink over time.
//! - `hardcoded-model` (Dart tests): Extends commercial model ID scanning to `apps/bistre_app/test/`.

use syn::spanned::Spanned;
use syn::visit::{self, Visit};
use syn::{Attribute, ExprCall, ExprMacro, ExprMethodCall, ItemFn, ItemImpl};

use crate::checks::is_hardcoded_model_literal;
use crate::{Finding, WorkspaceIndex};

/// Maximum permitted non-blank non-comment SLOC across `apps/bistre_app/test/support/*stub*.dart`
/// and `apps/bistre_app/test/support/gallery_gateway.dart` (ratcheted down from Wave 5 baseline).
pub(crate) const MAX_DART_TEST_STUB_SLOC: usize = 3650;

/// Audited OS, hardware, and transport-boundary traits permitted to have
/// `Mock*` / `Fake*` / `Stub*` / `Noop*` implementations in `crates/`.
const ALLOWED_MOCK_TRAITS: &[&str] = &[
    "AudioBackend",
    "CaptureStream",
    "LiveFrameTransport",
    "LoadedWorkerHandle",
    "OtaHttpTransport",
    "OtaProcessHost",
    "PowerGuardBackend",
    "SignalRecv",
    "SttRuntime",
    "TrayBackend",
    "Win32PowerOps",
];

fn attr_is_test_entry(attr: &Attribute) -> bool {
    let segs: Vec<String> = attr
        .path()
        .segments
        .iter()
        .map(|s| s.ident.to_string())
        .collect();
    match segs.as_slice() {
        [a] => a == "test",
        [a, b] => b == "test" && matches!(a.as_str(), "tokio" | "core" | "std" | "test_case"),
        [a, b, c] => c == "test" && matches!((a.as_str(), b.as_str()), ("core" | "std", "prelude")),
        _ => false,
    }
}

fn has_should_panic(attrs: &[Attribute]) -> bool {
    attrs.iter().any(|a| a.path().is_ident("should_panic"))
}

struct AssertionScan {
    found: bool,
}

fn is_assert_like_ident(name: &str) -> bool {
    name.starts_with("assert")
        || name.starts_with("prop_assert")
        || name.starts_with("expect")
        || name.starts_with("verify")
        || name.starts_with("check_")
        || name.starts_with("ensure_")
        || name.starts_with("require_")
        || name.starts_with("test_")
        || name.starts_with("run_")
        || name.starts_with("drive_")
        || matches!(name, "panic" | "unreachable" | "proptest")
}

impl<'ast> Visit<'ast> for AssertionScan {
    fn visit_expr_macro(&mut self, node: &'ast ExprMacro) {
        if self.found {
            return;
        }
        if let Some(seg) = node.mac.path.segments.last() {
            let name = seg.ident.to_string();
            if name.starts_with("assert")
                || name.starts_with("debug_assert")
                || name.starts_with("prop_assert")
                || matches!(name.as_str(), "panic" | "unreachable" | "proptest")
            {
                self.found = true;
                return;
            }
        }
        visit::visit_expr_macro(self, node);
    }

    fn visit_stmt_macro(&mut self, node: &'ast syn::StmtMacro) {
        if self.found {
            return;
        }
        if let Some(seg) = node.mac.path.segments.last() {
            let name = seg.ident.to_string();
            if name.starts_with("assert")
                || name.starts_with("debug_assert")
                || name.starts_with("prop_assert")
                || matches!(name.as_str(), "panic" | "unreachable" | "proptest")
            {
                self.found = true;
                return;
            }
        }
        visit::visit_stmt_macro(self, node);
    }

    fn visit_expr_call(&mut self, node: &'ast ExprCall) {
        if self.found {
            return;
        }
        if let syn::Expr::Path(ep) = &*node.func
            && let Some(seg) = ep.path.segments.last()
            && is_assert_like_ident(&seg.ident.to_string())
        {
            self.found = true;
            return;
        }
        visit::visit_expr_call(self, node);
    }

    fn visit_expr_method_call(&mut self, node: &'ast ExprMethodCall) {
        if self.found {
            return;
        }
        if is_assert_like_ident(&node.method.to_string()) {
            self.found = true;
            return;
        }
        visit::visit_expr_method_call(self, node);
    }

    fn visit_expr_try(&mut self, _node: &'ast syn::ExprTry) {
        self.found = true;
    }
}

/// Checks a Rust function in `crates/` for duplicate source-scan helpers and zero-assertion tests.
pub(crate) fn check_rust_test_fn(rel: &str, node: &ItemFn, findings: &mut Vec<Finding>) {
    let fn_name = node.sig.ident.to_string();
    let line = node.sig.ident.span().start().line;
    if matches!(fn_name.as_str(), "count_prod_sloc" | "collect_rs_files") {
        findings.push(Finding::error(
            rel,
            line,
            "test-no-duplicate-source-scan",
            format!("Duplicate source-scan helper `{fn_name}` in crate code."),
            "Centralize workspace source scans and SLOC guards in `tools/bistre-tool` instead of crate unit tests (see `AGENTS.md`).",
        ));
    }

    if node.attrs.iter().any(attr_is_test_entry) && !has_should_panic(&node.attrs) {
        let mut scan = AssertionScan { found: false };
        scan.visit_block(&node.block);
        if !scan.found {
            findings.push(Finding::error(
                rel,
                line,
                "test-zero-assertions",
                format!(
                    "Zero-assertion Rust test `{fn_name}`: body has no assert/prop_assert/check call or `?` verification."
                ),
                "Assert concrete observable behavior or remove dead smoke tests (see `AGENTS.md`).",
            ));
        }
    }
}

/// Enforces the audited OS/hardware/transport mock allowlist on `impl Trait for Mock*|Fake*|Stub*|Noop*`.
pub(crate) fn check_rust_test_impl(rel: &str, node: &ItemImpl, findings: &mut Vec<Finding>) {
    let Some((trait_path, _)) = &node.trait_ else {
        return;
    };
    let syn::Type::Path(self_ty) = &*node.self_ty else {
        return;
    };
    let Some(ty_ident) = self_ty.path.segments.last().map(|s| s.ident.to_string()) else {
        return;
    };
    let is_mock_type = ty_ident.starts_with("Mock")
        || ty_ident.starts_with("Fake")
        || ty_ident.starts_with("Stub")
        || ty_ident.starts_with("Noop");
    if !is_mock_type {
        return;
    }
    let Some(trait_ident) = trait_path.segments.last().map(|s| s.ident.to_string()) else {
        return;
    };
    if !ALLOWED_MOCK_TRAITS.contains(&trait_ident.as_str()) {
        findings.push(Finding::error(
            rel,
            trait_path.span().start().line,
            "test-mock-allowlist",
            format!(
                "Unallowlisted test mock `impl {trait_ident} for {ty_ident}`: mock traits are restricted to audited OS/hardware/transport boundaries."
            ),
            "Exercise real local storage/protocol/loopback HTTP components instead of mocking domain traits (see `AGENTS.md`).",
        ));
    }
}

/// Scans Dart test files under `apps/bistre_app/test/` (excluding fixtures) for banned
/// commercial model IDs inside string literals.
pub(crate) fn check_dart_test_hardcoded_models(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if !rel.starts_with("apps/bistre_app/test/")
        || !std::path::Path::new(rel)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("dart"))
        || rel.contains("/fixtures/")
    {
        return;
    }
    for (idx, raw_line) in text.lines().enumerate() {
        let mut chars = raw_line.char_indices().peekable();
        while let Some((start, ch)) = chars.next() {
            if ch == '/' && chars.peek().is_some_and(|(_, next)| *next == '/') {
                break;
            }
            if ch != '\'' && ch != '"' {
                continue;
            }
            let quote = ch;
            let mut end = None;
            let mut escaped = false;
            for (pos, next_ch) in chars.by_ref() {
                if escaped {
                    escaped = false;
                    continue;
                }
                if next_ch == '\\' {
                    escaped = true;
                    continue;
                }
                if next_ch == quote {
                    end = Some(pos);
                    break;
                }
            }
            if let Some(end_pos) = end
                && let Some(lit) = raw_line.get(start + 1..end_pos)
                && is_hardcoded_model_literal(lit)
            {
                findings.push(Finding::error(
                    rel,
                    idx + 1,
                    "hardcoded-model",
                    format!(
                        "Hardcoded commercial model ID `{lit}` in Dart test file."
                    ),
                    "Use neutral fixture names such as `test-chat-model` or `kTestChatModel` (see `AGENTS.md`).",
                ));
            }
        }
    }
}

/// Caps total non-blank non-comment SLOC across Flutter test support stubs so stubs only shrink.
pub(crate) fn check_dart_stub_sloc_ratchet(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    if idx.get("apps/bistre_app/pubspec.yaml").is_none() {
        return;
    }
    let mut total_sloc = 0_usize;
    for (rel, src) in &idx.files {
        let is_stub = rel.starts_with("apps/bistre_app/test/support/")
            && std::path::Path::new(rel)
                .extension()
                .is_some_and(|ext| ext.eq_ignore_ascii_case("dart"))
            && (rel.contains("stub") || rel.ends_with("/gallery_gateway.dart"));
        if !is_stub {
            continue;
        }
        total_sloc += src
            .lines()
            .filter(|l| {
                let t = l.trim();
                !t.is_empty() && !t.starts_with("//")
            })
            .count();
    }
    if total_sloc > MAX_DART_TEST_STUB_SLOC {
        findings.push(Finding::error(
            "apps/bistre_app/test/support/recording_stub_gateway.dart",
            1,
            "dart-stub-sloc-ratchet",
            format!(
                "Flutter test stub SLOC ({total_sloc}) exceeds ratchet cap ({MAX_DART_TEST_STUB_SLOC})."
            ),
            "Keep Flutter test support stubs minimal and test Rust behavior over live FFI instead of expanding stubs (see `AGENTS.md`).",
        ));
    }
}
