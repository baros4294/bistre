//! AST boundary safety checks for protocol silent parsing, FFI panic/debug-assert safety,
//! and production string literals.

use syn::visit::{self, Visit};

use crate::Finding;
use crate::allowlist_checks::AllowlistHits;

/// Narrow baseline allowlist for the single custom loopback default base URL in `dialect.rs`.
pub(crate) const PRESETS_BASELINE_ALLOWLIST: &[&str] = &["crates/bistre-protocol/src/dialect.rs"];

const FORBIDDEN_EXTRA_PRESET_HOSTS: &[&str] = &[
    "api.deepseek.com",
    "api.groq.com",
    "api.x.ai",
    "api.mistral.ai",
    "api.perplexity.ai",
    "api.together.xyz",
    "api.fireworks.ai",
    "api.cohere.com",
    "127.0.0.1:11434",
    "127.0.0.1:1234",
    "127.0.0.1:8000",
];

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
    hits: &mut AllowlistHits,
) {
    use quote::ToTokens;
    if !rel.starts_with("crates/bistre-protocol/src/") || sig.ident != "parse" {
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
        if let Some(ty_name) = impl_ty
            && AUDITED_PROTOCOL_PARSE_TYPES.contains(&(rel, ty_name))
        {
            hits.record_protocol_parse(rel, ty_name);
            return;
        }
        findings.push(Finding::error(
            rel,
            sig.ident.span().start().line,
            "rust-protocol-silent-parse",
            format!(
                "Silent protocol fallback: `parse(&str) -> {ret_str}` in `bistre-protocol` hides corrupt or unknown inputs."
            ),
            "Replace with fail-closed `try_parse(&str) -> Option<Self>` and `TryFrom<&str, Error = BistreError>` (see `docs/ARCHITECTURE.md`).",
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
                "Release-stripped FFI call: `{mac_name}!` invokes `libc::` or `windows_sys::` inside a debug-only assertion."
            ),
            "Execute the FFI call unconditionally, bind its return value, and handle errors explicitly (see `docs/ARCHITECTURE.md`).",
        ));
    }
}

struct CatchUnwindCallFinder {
    found: bool,
}

impl<'ast> Visit<'ast> for CatchUnwindCallFinder {
    fn visit_expr_call(&mut self, node: &'ast syn::ExprCall) {
        if self.found {
            return;
        }
        if let syn::Expr::Path(ep) = &*node.func
            && ep
                .path
                .segments
                .last()
                .is_some_and(|seg| seg.ident == "catch_unwind")
        {
            self.found = true;
            return;
        }
        visit::visit_expr_call(self, node);
    }

    fn visit_item_fn(&mut self, _node: &'ast syn::ItemFn) {
        // Ignore uncalled nested `fn` definitions inside an FFI boundary body.
    }
}

pub(crate) fn check_ffi_catch_unwind(rel: &str, node: &syn::ItemFn, findings: &mut Vec<Finding>) {
    if let Some(abi) = &node.sig.abi
        && abi
            .name
            .as_ref()
            .is_none_or(|abi_name| matches!(abi_name.value().as_str(), "C" | "system"))
    {
        let mut finder = CatchUnwindCallFinder { found: false };
        finder.visit_block(&node.block);
        if !finder.found {
            findings.push(Finding::error(
                rel,
                node.sig.ident.span().start().line,
                "ffi-safety",
                format!(
                    "Unguarded FFI boundary: `extern` function `{}` lacks `std::panic::catch_unwind(...)`.",
                    node.sig.ident
                ),
                "Wrap the FFI body in `std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| ...))` (see `docs/ARCHITECTURE.md`).",
            ));
        }
    }
}

pub(crate) fn check_prod_lit_str(
    rel: &str,
    node: &syn::LitStr,
    findings: &mut Vec<Finding>,
    hits: &mut AllowlistHits,
) {
    let val = node.value();
    let line = node.span().start().line;
    if crate::checks::is_without_rowid_large_table(&val) {
        findings.push(Finding::error(
            rel,
            line,
            "rust-sqlite-without-rowid",
            "SQLite B-tree bloat: `WITHOUT ROWID` table contains variable-length TEXT or BLOB columns.",
            "Remove `WITHOUT ROWID` from tables storing variable-length TEXT or BLOB payloads (see `docs/ARCHITECTURE.md`).",
        ));
    }
    if crate::checks::has_literal_store_true(&val) {
        findings.push(Finding::error(
            rel,
            line,
            "rust-literal-store-true",
            "Prompt retention hazard: literal `\"store\": true` in production payload enables provider-side prompt retention.",
            "Default `store` to `false` or gate it behind an explicit user privacy setting (see `docs/PROVIDERS_AGENT.md`).",
        ));
    }
    if rel.starts_with("crates/") && rel.contains("/src/") {
        let lower = val.to_ascii_lowercase();
        for host in FORBIDDEN_EXTRA_PRESET_HOSTS {
            if lower.contains(host) {
                if PRESETS_BASELINE_ALLOWLIST.contains(&rel) {
                    hits.record_presets_baseline(rel);
                } else {
                    findings.push(Finding::error(
                        rel,
                        line,
                        "no-extra-provider-presets",
                        format!(
                            "Extra hardcoded provider preset: `{host}` falls outside the 4 built-in providers."
                        ),
                        "Keep only the 4 built-in providers (OpenRouter, OpenAI, Anthropic, Google) and let users enter custom URLs manually (see `SOUL.md` and `docs/PROVIDERS_AGENT.md`).",
                    ));
                }
            }
        }
        if crate::checks::is_hardcoded_model_literal(&val) {
            findings.push(Finding::error(
                rel,
                line,
                "hardcoded-model",
                "Hardcoded commercial model ID: production Rust source embeds a model identifier literal.",
                "Resolve model identifiers from the provider catalog/registry instead of string literals (see `AGENTS.md` invariant 4 and `docs/PROVIDERS_AGENT.md`).",
            ));
        }
    }
}
