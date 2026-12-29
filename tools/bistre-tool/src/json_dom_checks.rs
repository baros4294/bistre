//! AST guards for `serde_json::Value` usage in runtime crates:
//! 1. Hot-path `serde_json::from_str::<Value>` / `from_slice::<Value>` DOM parsing in guarded
//!    context, provider wire-decode, MCP transport, attachment, and protocol modules.
//! 2. Production `serde_json::to_value`, `serde_json::from_value`, and `serde_json::json!`
//!    (plus bare `json!` and `use serde_json::{to_value, from_value, json}`) across `crates/`.

use syn::spanned::Spanned;

use crate::Finding;
use crate::checks::path_to_string;

const RULE: &str = "no-hot-path-json-dom";
const FIX_HINT: &str = "Deserialize into a minimal typed `#[derive(Deserialize)]` struct, `&RawValue`, or streaming `serde::de::Visitor` instead of building a `serde_json::Value` DOM.";
const PROD_VALUE_API_RULE: &str = "no-prod-serde-json-value-api";
const VALUE_CONV_FIX_HINT: &str = "Use `bistre_protocol::to_json_value`, `bistre_protocol::from_json_value`, or direct typed serde (`serde_json::to_string` / `serde_json::from_str`) instead.";
const JSON_MACRO_FIX_HINT: &str = "Construct `serde_json::Map` / `serde_json::Value` directly or serialize a typed struct instead of invoking `json!`.";

pub(crate) const GUARDED_HOT_PATH_PREFIXES: &[&str] = &[
    "crates/bistre-core/src/context/",
    "crates/bistre-core/src/providers/wire_decode_gemini/",
    "crates/bistre-core/src/providers/wire_decode_openai/",
    "crates/bistre-core/src/providers/wire_decode_anthropic/",
];

pub(crate) const GUARDED_HOT_PATH_FILES: &[&str] = &[
    "crates/bistre-core/src/providers/capability_cache.rs",
    "crates/bistre-core/src/mcp/mcp_listen.rs",
    "crates/bistre-core/src/mcp/mcp_listen_wire.rs",
    "crates/bistre-core/src/mcp/http_transport.rs",
    "crates/bistre-core/src/mcp/stdio_io.rs",
    "crates/bistre-core/src/mcp/stdio_framing.rs",
    "crates/bistre-core/src/media/attachment_storage.rs",
    "crates/bistre-core/src/media/attachment_cache.rs",
    "crates/bistre-core/src/media/attachment_multipart.rs",
    "crates/bistre-core/src/media/stt_billing/resolution.rs",
    "crates/bistre-core/src/steering.rs",
    "crates/bistre-core/src/tools/web_search.rs",
    "crates/bistre-core/src/tools/shell_progress.rs",
    "crates/bistre-core/src/engine/durability.rs",
    "crates/bistre-core/src/ota/ota_manifest.rs",
    "crates/bistre-core/src/agent/agent_context/mod.rs",
    "crates/bistre-core/src/agent/goal/checks.rs",
    "crates/bistre-core/src/agent/tool_batch/parent.rs",
    "crates/bistre-core/src/agent/tool_batch/parent_commit.rs",
    "crates/bistre-core/src/catalog/registry_parse.rs",
    "crates/bistre-core/src/catalog/registry_parse_lenient.rs",
    "crates/bistre-core/src/mcp/mcp_tasks.rs",
    "crates/bistre-core/src/mcp/sanitize.rs",
    "crates/bistre-core/src/mcp/sanitize_output.rs",
    "crates/bistre-core/src/daemon/host_rpc.rs",
    "crates/bistre-core/src/daemon/local_ipc_decode.rs",
    "crates/bistre-core/src/daemon/daemon_handshake.rs",
    "crates/bistre-core/src/tools/tool_call_ids.rs",
    "crates/bistre-protocol/src/stage_handoff.rs",
    "crates/bistre-protocol/src/hybrid_search.rs",
    "crates/bistre-protocol/src/run_machine/stream_stitch.rs",
    "crates/bistre-protocol/src/export_format/mod.rs",
    "crates/bistre-protocol/src/export.rs",
    "crates/bistre-protocol/src/settings_ui/mutation_extra.rs",
    "crates/bistre-protocol/src/events/stream_cursor.rs",
];

fn is_guarded_file(rel: &str) -> bool {
    GUARDED_HOT_PATH_PREFIXES
        .iter()
        .any(|prefix| rel.starts_with(prefix))
        || GUARDED_HOT_PATH_FILES.iter().any(|&entry| {
            rel == entry
                || entry.strip_suffix(".rs").is_some_and(|stem| {
                    rel.strip_prefix(stem)
                        .is_some_and(|rest| rest.starts_with('/'))
                })
        })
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

/// Rejects hot-path `serde_json::from_str::<Value>` / `from_slice::<Value>` calls in guarded
/// modules and unqualified `to_value(...)` / `from_value(...)` calls across `crates/`.
pub(crate) fn check_hot_path_json_dom_call(
    rel: &str,
    ep: &syn::ExprPath,
    callee: &str,
    findings: &mut Vec<Finding>,
) {
    check_prod_serde_json_value_call(rel, ep, callee, findings);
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

/// Rejects importing `serde_json::{to_value, from_value, json}` (including aliases) in production
/// code under `crates/`.
pub(crate) fn check_prod_serde_json_value_use(
    rel: &str,
    tree: &syn::UseTree,
    prefix: &str,
    findings: &mut Vec<Finding>,
) {
    if !rel.starts_with("crates/") {
        return;
    }
    match tree {
        syn::UseTree::Path(p) => {
            let next = if prefix.is_empty() {
                p.ident.to_string()
            } else {
                format!("{prefix}::{}", p.ident)
            };
            check_prod_serde_json_value_use(rel, &p.tree, &next, findings);
        }
        syn::UseTree::Group(g) => {
            for item in &g.items {
                check_prod_serde_json_value_use(rel, item, prefix, findings);
            }
        }
        syn::UseTree::Name(n) => check_prod_serde_json_value_use_leaf(
            rel,
            prefix,
            &n.ident.to_string(),
            n.ident.span().start().line,
            findings,
        ),
        syn::UseTree::Rename(r) => check_prod_serde_json_value_use_leaf(
            rel,
            prefix,
            &r.ident.to_string(),
            r.ident.span().start().line,
            findings,
        ),
        syn::UseTree::Glob(_) => {}
    }
}

fn check_prod_serde_json_value_use_leaf(
    rel: &str,
    prefix: &str,
    ident: &str,
    line: usize,
    findings: &mut Vec<Finding>,
) {
    if matches!(prefix, "serde_json" | "serde_json::value")
        && matches!(ident, "to_value" | "from_value")
    {
        findings.push(Finding::error(
            rel,
            line,
            PROD_VALUE_API_RULE,
            format!("Imports `{prefix}::{ident}` in production code."),
            VALUE_CONV_FIX_HINT,
        ));
    } else if prefix == "serde_json" && ident == "json" {
        findings.push(Finding::error(
            rel,
            line,
            PROD_VALUE_API_RULE,
            "Imports `serde_json::json` macro in production code.",
            JSON_MACRO_FIX_HINT,
        ));
    }
}

/// Rejects qualified `serde_json::to_value` and `serde_json::from_value` expression paths
/// (both direct calls and function-value references) in production code under `crates/`.
pub(crate) fn check_prod_serde_json_value_path(
    rel: &str,
    ep: &syn::ExprPath,
    findings: &mut Vec<Finding>,
) {
    if !rel.starts_with("crates/") {
        return;
    }
    let path = path_to_string(&ep.path);
    if matches!(
        path.as_str(),
        "serde_json::to_value"
            | "serde_json::from_value"
            | "serde_json::value::to_value"
            | "serde_json::value::from_value"
    ) {
        findings.push(Finding::error(
            rel,
            ep.span().start().line,
            PROD_VALUE_API_RULE,
            format!(
                "Production code references `{path}`, which monomorphizes `serde_json::Value` serializer/deserializer paths."
            ),
            VALUE_CONV_FIX_HINT,
        ));
    }
}

/// Rejects unqualified `to_value(...)` / `from_value(...)` free-function calls in production code
/// under `crates/` without matching associated functions such as `WireSchema::from_value` or
/// `WireBody::to_value`.
fn check_prod_serde_json_value_call(
    rel: &str,
    ep: &syn::ExprPath,
    callee: &str,
    findings: &mut Vec<Finding>,
) {
    if !rel.starts_with("crates/") {
        return;
    }
    if matches!(callee, "to_value" | "from_value") {
        findings.push(Finding::error(
            rel,
            ep.span().start().line,
            PROD_VALUE_API_RULE,
            format!(
                "Production code calls `{callee}(...)`, which monomorphizes `serde_json::Value` serializer/deserializer paths."
            ),
            VALUE_CONV_FIX_HINT,
        ));
    }
}

/// Rejects `serde_json::json!` and bare `json!` macro invocations in production expressions and
/// statements under `crates/`.
pub(crate) fn check_prod_serde_json_json_macro(
    rel: &str,
    mac: &syn::Macro,
    findings: &mut Vec<Finding>,
) {
    if !rel.starts_with("crates/") {
        return;
    }
    let name = path_to_string(&mac.path);
    if matches!(name.as_str(), "serde_json::json" | "json") {
        findings.push(Finding::error(
            rel,
            mac.span().start().line,
            PROD_VALUE_API_RULE,
            format!(
                "Production code invokes `{name}!`, which monomorphizes `serde_json::value::Serializer`."
            ),
            JSON_MACRO_FIX_HINT,
        ));
    }
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use crate::{Finding, lint_source_map};

    use super::PROD_VALUE_API_RULE;

    fn lint_prod(src: &str) -> Vec<Finding> {
        let mut map = BTreeMap::new();
        map.insert(
            "crates/bistre-core/src/sample.rs".to_owned(),
            src.to_owned(),
        );
        lint_source_map(&map)
            .into_iter()
            .filter(|f| f.rule == PROD_VALUE_API_RULE)
            .collect()
    }

    #[test]
    fn rejects_prod_serde_json_to_value_and_from_value_calls_and_paths() {
        let src = r"
pub fn f(v: serde_json::Value, items: Vec<u32>) -> Result<(), serde_json::Error> {
    let a = serde_json::to_value(&items)?;
    let b: Vec<u32> = serde_json::from_value(v)?;
    let c = serde_json::from_value::<Vec<u32>>(a)?;
    let _mapped: Vec<_> = items.iter().map(serde_json::to_value).collect();
    let _bare = to_value(&c);
    let _bare_from = from_value(serde_json::Value::Null);
    Ok(())
}
";
        let findings = lint_prod(src);
        assert_eq!(findings.len(), 6, "unexpected findings: {findings:?}");
        assert!(
            findings
                .iter()
                .all(|f| f.fix_hint.contains("bistre_protocol::to_json_value")),
            "expected protocol helper fix hint: {findings:?}"
        );
    }

    #[test]
    fn rejects_prod_serde_json_value_imports_including_aliases() {
        let src = r"
use serde_json::{Value, from_value, json, to_value as to_val};
use serde_json::value::from_value as from_val;

pub fn keep(_v: Value) {}
";
        let findings = lint_prod(src);
        assert_eq!(findings.len(), 4, "unexpected findings: {findings:?}");
        assert!(findings.iter().any(|f| f.message.contains("to_value")));
        assert!(findings.iter().any(|f| f.message.contains("from_value")));
        assert!(findings.iter().any(|f| f.message.contains("json")));
    }

    #[test]
    fn rejects_prod_json_macros_in_expressions_and_statements() {
        let src = r#"
pub fn build() -> serde_json::Value {
    serde_json::json!({ "side": "stmt" });
    json!([1, 2]);
    let expr = serde_json::json!({ "ok": true });
    let bare = json!({ "nested": expr });
    bare
}
"#;
        let findings = lint_prod(src);
        assert_eq!(findings.len(), 4, "unexpected findings: {findings:?}");
        assert!(
            findings
                .iter()
                .all(|f| f.fix_hint.contains("serde_json::Map")),
            "expected Map/Value fix hint: {findings:?}"
        );
    }

    #[test]
    fn allows_test_modules_protocol_helpers_and_associated_value_methods() {
        let src = r#"
#[cfg(test)]
use serde_json::{from_value, json, to_value};

pub fn allowed(v: &serde_json::Value, body: &WireBody) -> Result<serde_json::Value, serde_json::Error> {
    let schema = WireSchema::from_value(v);
    let body_val = WireBody::to_value(body);
    let via_method = body.to_value();
    let encoded = bistre_protocol::to_json_value(&schema)?;
    let _decoded: serde_json::Value = bistre_protocol::from_json_value(&encoded)?;
    let to_value = body_val;
    let _ = (via_method, to_value);
    Ok(encoded)
}

#[cfg(test)]
mod tests {
    use serde_json::{from_value, json, to_value};

    fn test_helper() {
        let v = serde_json::json!({ "k": 1 });
        let b = json!([v]);
        let _a = serde_json::to_value(&b);
        let _c: Result<serde_json::Value, _> = serde_json::from_value(b);
        let _d = to_value(&1);
        let _e: Result<i32, _> = from_value(json!(1));
    }
}
"#;
        let findings = lint_prod(src);
        assert!(
            findings.is_empty(),
            "expected zero findings for allowed patterns, got: {findings:?}"
        );
    }

    #[test]
    fn skips_transitive_cfg_test_external_child_modules() {
        let mut map = BTreeMap::new();
        map.insert(
            "crates/bistre-core/src/lib.rs".to_owned(),
            "#[cfg(test)]\nmod parent_tests;\n".to_owned(),
        );
        map.insert(
            "crates/bistre-core/src/parent_tests.rs".to_owned(),
            "#[path = \"child_tests.rs\"]\nmod child_tests;\n".to_owned(),
        );
        map.insert(
            "crates/bistre-core/src/child_tests.rs".to_owned(),
            "use serde_json::json;\nfn t() { let _ = json!({\"ok\": true}); }\n".to_owned(),
        );
        let findings: Vec<Finding> = lint_source_map(&map)
            .into_iter()
            .filter(|f| f.rule == PROD_VALUE_API_RULE)
            .collect();
        assert!(
            findings.is_empty(),
            "expected transitive #[cfg(test)] child module to be exempt, got: {findings:?}"
        );
    }
}
