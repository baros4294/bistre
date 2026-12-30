//! AST boundary safety checks for protocol silent parsing, FFI panic/debug-assert safety,
//! and production string literals.

use crate::Finding;

/// Narrow pre-migration baseline allowlist for legacy provider presets.
pub(crate) const PRESETS_BASELINE_ALLOWLIST: &[&str] = &[
    "crates/bistre-protocol/src/presets.rs",
    "crates/bistre-protocol/src/dialect.rs",
];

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

const FORBIDDEN_TEMPLATE_IDENTIFIERS: &[&str] = &[
    "STARTER_PROMPTS",
    "PROMPT_TEMPLATES",
    "CANNED_PROMPTS",
    "SYSTEM_PROMPT_TEMPLATES",
];

/// Rejects hardcoded canned prompt template catalog identifiers in production Rust crates.
pub(crate) fn check_canned_template_ident(
    rel: &str,
    ident: &syn::Ident,
    findings: &mut Vec<Finding>,
) {
    if !rel.starts_with("crates/") || !rel.contains("/src/") {
        return;
    }
    let name = ident.to_string();
    if FORBIDDEN_TEMPLATE_IDENTIFIERS.contains(&name.as_str()) {
        findings.push(Finding::error(
            rel,
            ident.span().start().line,
            "no-canned-prompt-templates",
            format!(
                "Forbidden canned prompt template catalog identifier `{name}` in production source."
            ),
            "Remove hardcoded starter or canned prompt templates; keep user-authored prompts and templates user-managed (KISS).",
        ));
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
        if !PRESETS_BASELINE_ALLOWLIST.contains(&rel) {
            let lower = val.to_ascii_lowercase();
            for host in FORBIDDEN_EXTRA_PRESET_HOSTS {
                if lower.contains(host) {
                    findings.push(Finding::error(
                        rel,
                        line,
                        "no-extra-provider-presets",
                        format!(
                            "Forbidden hardcoded extra provider preset host `{host}` outside the 4 built-in providers."
                        ),
                        "Keep only the 4 built-in providers (OpenRouter, OpenAI, Anthropic, Google) and let users configure any other OpenAI-compatible URL manually.",
                    ));
                }
            }
        }
        if crate::checks::is_hardcoded_model_literal(&val) {
            findings.push(Finding::error(
                rel,
                line,
                "hardcoded-model",
                "Hardcodes a model ID in production Rust code; read models from the provider registry.",
                "Resolve model identifiers from the provider catalog/registry instead of string literals (see `AGENTS.md` invariant 4 and `docs/PROVIDERS_AGENT.md`).",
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
