//! AST guard forbidding hot-path `serde_json::from_str::<Value>` and
//! `serde_json::from_slice::<Value>` DOM parsing in guarded context, provider wire-decode,
//! MCP transport, attachment, and protocol modules.

use syn::spanned::Spanned;

use crate::Finding;
use crate::checks::path_to_string;

const RULE: &str = "no-hot-path-json-dom";
const FIX_HINT: &str = "Deserialize into a minimal typed `#[derive(Deserialize)]` struct, `&RawValue`, or streaming `serde::de::Visitor` instead of building a `serde_json::Value` DOM.";

fn is_guarded_file(rel: &str) -> bool {
    rel.starts_with("crates/bistre-core/src/context/")
        || rel.starts_with("crates/bistre-core/src/providers/wire_decode_gemini/")
        || rel.starts_with("crates/bistre-core/src/providers/wire_decode_openai/")
        || rel == "crates/bistre-core/src/providers/wire_decode_anthropic.rs"
        || rel == "crates/bistre-core/src/providers/capability_cache.rs"
        || rel == "crates/bistre-core/src/mcp/mcp_listen.rs"
        || rel == "crates/bistre-core/src/mcp/http_transport.rs"
        || rel == "crates/bistre-core/src/mcp/stdio_io.rs"
        || rel == "crates/bistre-core/src/media/attachment_storage.rs"
        || rel == "crates/bistre-core/src/media/attachment_cache.rs"
        || rel == "crates/bistre-core/src/media/attachment_multipart.rs"
        || rel == "crates/bistre-core/src/media/stt_billing/resolution.rs"
        || rel == "crates/bistre-core/src/steering.rs"
        || rel == "crates/bistre-core/src/tools/web_search.rs"
        || rel == "crates/bistre-core/src/tools/shell_progress.rs"
        || rel == "crates/bistre-core/src/engine/durability.rs"
        || rel == "crates/bistre-core/src/ota/ota_manifest.rs"
        || rel == "crates/bistre-core/src/agent/agent_context/mod.rs"
        || rel == "crates/bistre-core/src/agent/goal/checks.rs"
        || rel == "crates/bistre-core/src/agent/tool_batch/parent.rs"
        || rel == "crates/bistre-core/src/agent/tool_batch/parent_commit.rs"
        || rel == "crates/bistre-core/src/catalog/registry_parse.rs"
        || rel == "crates/bistre-core/src/mcp/mcp_tasks.rs"
        || rel == "crates/bistre-core/src/mcp/sanitize.rs"
        || rel == "crates/bistre-core/src/daemon/host_rpc.rs"
        || rel == "crates/bistre-core/src/tools/tool_call_ids.rs"
        || rel == "crates/bistre-protocol/src/stage_handoff.rs"
        || rel == "crates/bistre-protocol/src/hybrid_search.rs"
        || rel == "crates/bistre-protocol/src/run_machine/stream_stitch.rs"
        || rel == "crates/bistre-protocol/src/export_format/mod.rs"
        || rel == "crates/bistre-protocol/src/export.rs"
        || rel == "crates/bistre-protocol/src/settings_ui/mutation_extra.rs"
        || rel == "crates/bistre-protocol/src/events/stream_cursor.rs"
}

fn is_serde_json_parse_callee(callee: &str) -> bool {
    matches!(
        callee,
        "serde_json::from_str" | "serde_json::from_slice" | "from_str" | "from_slice"
    )
}

fn type_mentions_json_value(ty: &syn::Type) -> bool {
    match ty {
        syn::Type::Path(tp) => {
            let name = path_to_string(&tp.path);
            if matches!(name.as_str(), "Value" | "serde_json::Value") {
                return true;
            }
            tp.path.segments.iter().any(|seg| {
                if let syn::PathArguments::AngleBracketed(args) = &seg.arguments {
                    args.args.iter().any(|arg| {
                        matches!(arg, syn::GenericArgument::Type(inner) if type_mentions_json_value(inner))
                    })
                } else {
                    false
                }
            })
        }
        syn::Type::Reference(tr) => type_mentions_json_value(&tr.elem),
        syn::Type::Paren(tp) => type_mentions_json_value(&tp.elem),
        syn::Type::Group(tg) => type_mentions_json_value(&tg.elem),
        syn::Type::Tuple(tt) => tt.elems.iter().any(type_mentions_json_value),
        _ => false,
    }
}

fn path_has_value_turbofish(path: &syn::Path) -> bool {
    path.segments.last().is_some_and(|seg| {
        if let syn::PathArguments::AngleBracketed(args) = &seg.arguments {
            args.args.iter().any(
                |arg| matches!(arg, syn::GenericArgument::Type(ty) if type_mentions_json_value(ty)),
            )
        } else {
            false
        }
    })
}

/// Rejects `serde_json::from_str::<Value>` and `serde_json::from_slice::<Value>` calls
/// in guarded production modules.
pub(crate) fn check_hot_path_json_dom_call(
    rel: &str,
    ep: &syn::ExprPath,
    callee: &str,
    findings: &mut Vec<Finding>,
) {
    if !is_guarded_file(rel) || !is_serde_json_parse_callee(callee) {
        return;
    }
    if path_has_value_turbofish(&ep.path) {
        findings.push(Finding::error(
            rel,
            ep.span().start().line,
            RULE,
            format!(
                "Hot-path JSON DOM parse `{callee}::<Value>(...)` allocates a full `serde_json::Value` tree."
            ),
            FIX_HINT,
        ));
    }
}

/// Rejects typed local bindings such as `let val: Value = serde_json::from_str(raw)?;`
/// when the call omits turbofish in guarded production modules.
pub(crate) fn check_hot_path_json_dom_local(
    rel: &str,
    local: &syn::Local,
    findings: &mut Vec<Finding>,
) {
    if !is_guarded_file(rel) {
        return;
    }
    let syn::Pat::Type(pat_type) = &local.pat else {
        return;
    };
    if !type_mentions_json_value(&pat_type.ty) {
        return;
    }
    let Some(init) = &local.init else {
        return;
    };
    if let Some(callee) = find_unannotated_serde_json_parse(&init.expr) {
        findings.push(Finding::error(
            rel,
            local.span().start().line,
            RULE,
            format!(
                "Hot-path JSON DOM parse via typed binding `{callee}(...)` into `serde_json::Value`."
            ),
            FIX_HINT,
        ));
    }
}

fn find_unannotated_serde_json_parse(expr: &syn::Expr) -> Option<String> {
    match expr {
        syn::Expr::Call(call) => {
            if let syn::Expr::Path(ep) = &*call.func {
                let callee = path_to_string(&ep.path);
                if is_serde_json_parse_callee(&callee) && !path_has_value_turbofish(&ep.path) {
                    return Some(callee);
                }
            }
            None
        }
        syn::Expr::Try(t) => find_unannotated_serde_json_parse(&t.expr),
        syn::Expr::Paren(p) => find_unannotated_serde_json_parse(&p.expr),
        syn::Expr::MethodCall(mc) => find_unannotated_serde_json_parse(&mc.receiver),
        _ => None,
    }
}
