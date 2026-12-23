//! Declarative pure-Rust fact extractors for Rust (`syn`/regex), Dart, XML, JSON,
//! YAML, Python, and TOML source files.

use std::collections::BTreeSet;

use syn::{Attribute, Expr, ExprLit, ExprUnary, Item, Lit, Meta, Stmt, UnOp, Visibility};

use crate::guard::fs_util::lazy_re;

lazy_re!(
    RE_CONST_SECS,
    r"(?:pub(?:\(crate\))?\s+)?const\s+([A-Z0-9_]+)\s*:\s*Duration\s*=\s*Duration::from_secs\(\s*([0-9_]+)\s*\)"
);
lazy_re!(
    RE_CONST_INT,
    r"(?:pub(?:\(crate\))?\s+)?const\s+([A-Z0-9_]+)\s*:\s*(?:u32|u64|usize)\s*=\s*([0-9_]+)\s*;"
);
lazy_re!(RE_QUOTED_IDENT, r#""([a-z0-9_]+)""#);
lazy_re!(
    RE_BISTRE_SERVICE_BLOCK,
    r#"(?s)<service\b[^>]*android:name="\.BistreAgentService"[^>]*>"#
);
lazy_re!(
    RE_FGS_TYPE_ATTR,
    r#"android:foregroundServiceType="([^"]+)""#
);
lazy_re!(
    RE_DART_IMAGE_CACHE_SHIFT,
    r"maximumSizeBytes\s*=\s*(\d+)\s*<<\s*20"
);
lazy_re!(
    RE_DART_IMAGE_CACHE_MUL,
    r"maximumSizeBytes\s*=\s*(\d+)\s*\*\s*1024\s*\*\s*1024"
);
lazy_re!(
    RE_DART_CONST_MIB,
    r"const\s+int\s+([A-Za-z0-9_]+)\s*=\s*(\d+)\s*(?:\*\s*1024\s*\*\s*1024|<<\s*20)\s*;"
);
lazy_re!(
    RE_POSITIONAL_TARGETS,
    r"(?s)positionalTextTargets\s*=\s*<String>\s*\{([^}]*)\}"
);
lazy_re!(
    RE_NAMED_STRING_ARGS,
    r"(?s)namedStringArgs\s*=\s*<String,\s*Set<String>>\s*\{(.*?)\n\s*\};"
);
lazy_re!(RE_SINGLE_QUOTED, r"'([A-Za-z0-9_]+)'");
lazy_re!(RE_NAMED_MAP_KEY, r"'([A-Za-z0-9_]+)'\s*:\s*<String>");
lazy_re!(RE_SHARD_SUITE, r"\bShardSuite\(");
lazy_re!(
    RE_GITHUB_SCRIPT_BLOCK,
    r"(?s)GITHUB_SCRIPT_JOBS\s*:\s*Dict\[str,\s*Set\[str\]\]\s*=\s*\{(.*?)\n\}"
);
lazy_re!(
    RE_RELEASE_DAEMON_OPT_LEVEL,
    r#"(?ms)^\[profile\.release-daemon\]\s*$.*?^opt-level\s*=\s*"([^"]+)""#
);
lazy_re!(
    RE_PRAGMA_ASSIGN,
    r"(?i)\bPRAGMA\s+([a-z_][a-z0-9_]*)\s*=\s*([A-Za-z0-9_\-]+)"
);
lazy_re!(RE_BACKTICK_SPAN, r"`([^`]+)`");

pub(super) fn parse_rust_source(src: &str) -> Option<syn::File> {
    match syn::parse_file(src) {
        Ok(parsed) => Some(parsed),
        Err(_) => None,
    }
}

pub(super) fn extract_core_modules(file: &syn::File) -> (Vec<String>, Vec<String>) {
    let mut all_mods = Vec::new();
    let mut pub_mods = Vec::new();
    for item in &file.items {
        let Item::Mod(item_mod) = item else {
            continue;
        };
        if has_attr_flag(&item_mod.attrs, "cfg", "test") {
            continue;
        }
        let name = item_mod.ident.to_string();
        if matches!(item_mod.vis, Visibility::Public(_)) {
            pub_mods.push(name.clone());
        }
        all_mods.push(name);
    }
    (all_mods, pub_mods)
}

pub(super) fn extract_ffi_sync_helpers(file: &syn::File) -> Vec<String> {
    file.items
        .iter()
        .filter_map(|item| match item {
            Item::Fn(f) if has_attr_flag(&f.attrs, "frb", "sync") => Some(f.sig.ident.to_string()),
            _ => None,
        })
        .collect()
}

fn has_attr_flag(attrs: &[Attribute], outer: &str, inner: &str) -> bool {
    attrs.iter().any(|attr| {
        if !attr.path().is_ident(outer) || !matches!(attr.meta, Meta::List(_)) {
            return false;
        }
        let mut found = false;
        let parsed = attr.parse_nested_meta(|meta| {
            if meta.path.is_ident(inner) {
                found = true;
            }
            Ok(())
        });
        parsed.is_ok() && found
    })
}

pub(super) fn extract_const_str(file: &syn::File, const_name: &str) -> Option<String> {
    file.items.iter().find_map(|item| match item {
        Item::Const(c) if c.ident == const_name => match c.expr.as_ref() {
            Expr::Lit(ExprLit {
                lit: Lit::Str(s), ..
            }) => Some(s.value()),
            _ => None,
        },
        _ => None,
    })
}

pub(super) fn extract_writer_pragmas(file: &syn::File) -> Vec<(String, String)> {
    let mut out = Vec::new();
    for item in &file.items {
        if let Item::Fn(f) = item
            && f.sig.ident == "configure_sqlite_connection"
        {
            collect_writer_pragmas_from_stmts(&f.block.stmts, &mut out);
        }
    }
    out
}

fn collect_writer_pragmas_from_stmts(stmts: &[Stmt], out: &mut Vec<(String, String)>) {
    for stmt in stmts {
        let Stmt::Expr(expr, _) = stmt else {
            continue;
        };
        if let Some(pair) = extract_set_pragma_call(expr) {
            out.push(pair);
        } else if let Expr::Match(expr_match) = expr {
            for arm in &expr_match.arms {
                if pat_mentions_ident(&arm.pat, "ReadWrite") {
                    collect_writer_pragmas_from_expr(&arm.body, out);
                }
            }
        }
    }
}

fn collect_writer_pragmas_from_expr(expr: &Expr, out: &mut Vec<(String, String)>) {
    match expr {
        Expr::Block(block) => collect_writer_pragmas_from_stmts(&block.block.stmts, out),
        _ => {
            if let Some(pair) = extract_set_pragma_call(expr) {
                out.push(pair);
            }
        }
    }
}

fn extract_set_pragma_call(expr: &Expr) -> Option<(String, String)> {
    let inner = match expr {
        Expr::Try(t) => t.expr.as_ref(),
        other => other,
    };
    let Expr::Call(call) = inner else {
        return None;
    };
    let Expr::Path(func_path) = call.func.as_ref() else {
        return None;
    };
    if !func_path.path.is_ident("set_pragma") {
        return None;
    }
    let name = expr_to_pragma_token(call.args.iter().nth(1)?)?;
    let val = expr_to_pragma_token(call.args.iter().nth(2)?)?;
    Some((name, val))
}

fn expr_to_pragma_token(expr: &Expr) -> Option<String> {
    match expr {
        Expr::Lit(ExprLit {
            lit: Lit::Str(s), ..
        }) => Some(s.value()),
        Expr::Lit(ExprLit {
            lit: Lit::Int(i), ..
        }) => Some(i.base10_digits().to_owned()),
        Expr::Unary(ExprUnary {
            op: UnOp::Neg(_),
            expr: inner,
            ..
        }) => Some(format!("-{}", expr_to_pragma_token(inner)?)),
        _ => None,
    }
}

fn pat_mentions_ident(pat: &syn::Pat, target: &str) -> bool {
    match pat {
        syn::Pat::Path(p) => p
            .path
            .segments
            .last()
            .is_some_and(|seg| seg.ident == target),
        syn::Pat::Ident(i) => i.ident == target,
        syn::Pat::Or(or) => or.cases.iter().any(|p| pat_mentions_ident(p, target)),
        _ => false,
    }
}

pub(super) fn extract_doc_pragmas(spec01: &str) -> BTreeSet<(String, String)> {
    let mut set = BTreeSet::new();
    let (Some(span_re), Some(pragma_re)) = (RE_BACKTICK_SPAN.as_ref(), RE_PRAGMA_ASSIGN.as_ref())
    else {
        return set;
    };
    for span_caps in span_re.captures_iter(spec01) {
        let span = span_caps.get(1).map_or("", |m| m.as_str());
        for caps in pragma_re.captures_iter(span) {
            let name = caps.get(1).map_or("", |m| m.as_str()).to_ascii_lowercase();
            let val = caps.get(2).map_or("", |m| m.as_str()).to_ascii_uppercase();
            if !name.is_empty() && !val.is_empty() {
                set.insert((name, val));
            }
        }
    }
    set
}

pub(super) fn parse_v9_index_clauses(sql: &str) -> Vec<String> {
    sql.split(';')
        .filter_map(|raw_stmt| {
            let norm = normalize_ws(raw_stmt);
            let rest = norm
                .strip_prefix("CREATE INDEX IF NOT EXISTS ")
                .or_else(|| norm.strip_prefix("CREATE INDEX "))?;
            (!rest.is_empty()).then(|| rest.to_owned())
        })
        .collect()
}

pub(super) fn extract_backtick_spans_normalized(text: &str) -> Vec<String> {
    RE_BACKTICK_SPAN.as_ref().map_or_default(|re| {
        re.captures_iter(text)
            .filter_map(|c| c.get(1).map(|m| normalize_ws(m.as_str())))
            .collect()
    })
}

pub(super) fn normalize_ws(input: &str) -> String {
    input.split_whitespace().collect::<Vec<_>>().join(" ")
}

pub(super) fn parse_u64_digits(raw: &str) -> Option<u64> {
    match raw.replace(['_', ','], "").parse::<u64>() {
        Ok(v) => Some(v),
        Err(_) => None,
    }
}

pub(super) fn parse_usize_opt(raw: &str) -> Option<usize> {
    match raw.replace(['_', ','], "").parse::<usize>() {
        Ok(v) => Some(v),
        Err(_) => None,
    }
}

pub(super) fn parse_const_secs(src: &str, name: &str) -> Option<u64> {
    RE_CONST_SECS
        .as_ref()?
        .captures_iter(src)
        .find_map(|c| (c.get(1)?.as_str() == name).then(|| parse_u64_digits(c.get(2)?.as_str()))?)
}

pub(super) fn parse_const_int(src: &str, name: &str) -> Option<u64> {
    RE_CONST_INT
        .as_ref()?
        .captures_iter(src)
        .find_map(|c| (c.get(1)?.as_str() == name).then(|| parse_u64_digits(c.get(2)?.as_str()))?)
}

pub(super) fn parse_bistre_service_fgs_type(manifest: &str) -> Option<String> {
    let block = RE_BISTRE_SERVICE_BLOCK.as_ref()?.find(manifest)?.as_str();
    let fgs = RE_FGS_TYPE_ATTR.as_ref()?.captures(block)?.get(1)?.as_str();
    Some(fgs.to_owned())
}

pub(super) fn extract_quoted_idents(snippet: &str) -> BTreeSet<String> {
    let Some(re) = RE_QUOTED_IDENT.as_ref() else {
        return BTreeSet::new();
    };
    re.captures_iter(snippet)
        .filter_map(|c| c.get(1).map(|m| m.as_str().to_owned()))
        .collect()
}

pub(super) fn extract_dart_image_cache_mib(src: &str) -> Option<u64> {
    RE_DART_IMAGE_CACHE_SHIFT
        .as_ref()
        .and_then(|re| re.captures(src))
        .or_else(|| {
            RE_DART_IMAGE_CACHE_MUL
                .as_ref()
                .and_then(|re| re.captures(src))
        })
        .and_then(|c| c.get(1))
        .and_then(|m| parse_u64_digits(m.as_str()))
}

pub(super) fn extract_dart_const_mib(src: &str, name: &str) -> Option<u64> {
    RE_DART_CONST_MIB
        .as_ref()?
        .captures_iter(src)
        .find_map(|c| (c.get(1)?.as_str() == name).then(|| parse_u64_digits(c.get(2)?.as_str()))?)
}

pub(super) fn extract_hardcoded_ui_string_targets(src: &str) -> Vec<String> {
    let mut targets = BTreeSet::new();
    if let Some(pos_body) = RE_POSITIONAL_TARGETS
        .as_ref()
        .and_then(|re| re.captures(src))
        .and_then(|c| c.get(1))
        .map(|m| m.as_str())
        && let Some(re_q) = RE_SINGLE_QUOTED.as_ref()
    {
        for caps in re_q.captures_iter(pos_body) {
            if let Some(m) = caps.get(1) {
                targets.insert(m.as_str().to_owned());
            }
        }
    }
    if let Some(named_body) = RE_NAMED_STRING_ARGS
        .as_ref()
        .and_then(|re| re.captures(src))
        .and_then(|c| c.get(1))
        .map(|m| m.as_str())
        && let Some(re_k) = RE_NAMED_MAP_KEY.as_ref()
    {
        for caps in re_k.captures_iter(named_body) {
            if let Some(m) = caps.get(1) {
                targets.insert(m.as_str().to_owned());
            }
        }
    }
    targets.into_iter().collect()
}

pub(super) fn extract_l10n_catalog_entry_count(json_text: &str) -> Option<usize> {
    let val: serde_json::Value = match serde_json::from_str(json_text) {
        Ok(v) => v,
        Err(_) => return None,
    };
    val.get("entries")
        .and_then(serde_json::Value::as_object)
        .map(serde_json::Map::len)
}

pub(super) fn extract_mutants_pr_paths(yaml_text: &str) -> Vec<String> {
    let mut paths = Vec::new();
    let mut in_pr = false;
    let mut in_paths = false;
    let mut paths_indent = 0usize;
    for line in yaml_text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let indent = line.len().saturating_sub(line.trim_start().len());
        if trimmed == "pull_request:" {
            in_pr = true;
            in_paths = false;
            continue;
        }
        if in_pr && indent <= 2 && !trimmed.starts_with('-') {
            in_pr = false;
            in_paths = false;
        }
        if in_pr && trimmed == "paths:" {
            in_paths = true;
            paths_indent = indent;
            continue;
        }
        if in_paths {
            if indent <= paths_indent {
                in_paths = false;
                continue;
            }
            if let Some(rest) = trimmed.strip_prefix('-') {
                let cleaned = rest.trim().trim_matches('"').trim_matches('\'');
                if !cleaned.is_empty() {
                    paths.push(cleaned.to_owned());
                }
            }
        }
    }
    paths
}

pub(super) fn yaml_has_job(yaml_text: &str, job_name: &str) -> bool {
    let target = format!("  {job_name}:");
    yaml_text.lines().any(|line| line.trim_end() == target)
}

pub(super) fn count_flutter_shard_suites(shard_text: &str) -> usize {
    RE_SHARD_SUITE
        .as_ref()
        .map_or(0, |re| re.find_iter(shard_text).count())
}

pub(super) fn ci_planner_has_targeted_script_routing(py_text: &str) -> bool {
    let Some(block) = RE_GITHUB_SCRIPT_BLOCK
        .as_ref()
        .and_then(|re| re.captures(py_text))
        .and_then(|c| c.get(1))
        .map(|m| m.as_str())
    else {
        return false;
    };
    block.contains("\".github/scripts/") && py_text.contains("GITHUB_SCRIPT_JOBS.get(")
}

pub(super) fn extract_release_daemon_opt_level(cargo_toml: &str) -> Option<String> {
    RE_RELEASE_DAEMON_OPT_LEVEL
        .as_ref()?
        .captures(cargo_toml)?
        .get(1)
        .map(|m| m.as_str().to_owned())
}

pub(super) fn find_line_containing(text: &str, needle: &str) -> Option<usize> {
    text.lines()
        .enumerate()
        .find_map(|(idx, line)| line.contains(needle).then_some(idx + 1))
}
