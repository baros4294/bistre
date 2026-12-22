//! Pure thread export formatting and filtering shared across storage and RPC boundaries.

use std::collections::HashMap;

use crate::{NodeRecord, NodeRole, ThreadSummary};

const HTML_STYLES: &str = ":root{color-scheme:light}*{box-sizing:border-box}body{margin:0;padding:2rem 1.25rem;background:#faf7f2;color:#261c15;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,'Noto Sans',sans-serif;font-size:15px;line-height:1.65}main.transcript{max-width:820px;margin:0 auto}header.doc-header{border-bottom:1px solid #dfd4c6;padding-bottom:1rem;margin-bottom:1.5rem}header.doc-header h1{margin:0 0 .35rem;font-size:1.6rem;line-height:1.25;color:#1f1610}.doc-meta{font-size:.85rem;color:#6b5a4d;display:flex;flex-wrap:wrap;gap:.75rem}article.message{background:#fffdf9;border:1px solid #e6dccf;border-radius:10px;padding:1rem 1.2rem;margin-bottom:1rem}article.message.role-user{background:#f5eee4;border-color:#dfd1bf}article.message.role-system,article.message.role-summary{background:#f6f3ee;border-style:dashed}header.msg-header{display:flex;flex-wrap:wrap;align-items:baseline;gap:.5rem .75rem;margin-bottom:.6rem;font-size:.82rem;color:#6b5a4d}.role{font-weight:700;color:#8b5014}article.message.role-user .role{color:#3d2c1e}.model,time{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;font-size:.78rem}.model{background:#efe6da;color:#4b3828;padding:.1rem .45rem;border-radius:4px}time{margin-left:auto}details.thinking{margin:0 0 .75rem;padding:.5rem .75rem;background:#f6f3ee;border:1px solid #e6dccf;border-radius:8px;font-size:.88rem;color:#524439}details.thinking summary{cursor:pointer;font-weight:600}.thinking-body,.msg-body{white-space:pre-wrap;word-break:break-word;overflow-wrap:anywhere}.thinking-body{margin-top:.45rem}@media print{@page{margin:16mm}body{background:#fff;color:#000;padding:0;font-size:11pt;line-height:1.5}main.transcript{max-width:none}article.message,article.message.role-user,article.message.role-system,article.message.role-summary,details.thinking{background:#fff;border-color:#ccc;box-shadow:none;break-inside:avoid-page}header.msg-header{break-after:avoid;color:#333}.role{color:#000}.model{background:#f2f2f2;color:#222;border:1px solid #d0d0d0}}";

/// Branch selection scope for thread export.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExportBranchScope {
    /// Export only the currently active branch from root to `active_head_node_id`.
    ActiveBranch,
    /// Export every node across all branches in the thread.
    AllBranches,
}

/// Optional filters controlling branch scope, thinking blocks, and tool output during export.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ThreadExportOptions {
    /// Explicit branch scope (`None` preserves legacy format defaults: active branch for
    /// Markdown/HTML and full DAG for JSON).
    pub branch_scope: Option<ExportBranchScope>,
    /// Whether assistant thinking text is included in the exported output.
    pub include_thinking: bool,
    /// Whether tool output nodes and tool-call metadata are included in the exported output.
    pub include_tools: bool,
}

impl Default for ThreadExportOptions {
    fn default() -> Self {
        Self {
            branch_scope: None,
            include_thinking: true,
            include_tools: true,
        }
    }
}

impl ThreadExportOptions {
    /// Builds export options from optional RPC arguments, defaulting omitted flags to `true`.
    #[must_use]
    pub fn from_rpc(
        branch_scope: Option<&str>,
        include_thinking: Option<bool>,
        include_tools: Option<bool>,
    ) -> Self {
        let scope = branch_scope.and_then(|raw| match raw.trim().to_ascii_lowercase().as_str() {
            "all_branches" | "all" => Some(ExportBranchScope::AllBranches),
            "active_branch" | "active" => Some(ExportBranchScope::ActiveBranch),
            _ => None,
        });
        Self {
            branch_scope: scope,
            include_thinking: include_thinking.unwrap_or(true),
            include_tools: include_tools.unwrap_or(true),
        }
    }

    /// Returns whether all branches should be exported given a format default.
    #[must_use]
    pub const fn use_all_branches(self, default_all_branches: bool) -> bool {
        match self.branch_scope {
            Some(ExportBranchScope::AllBranches) => true,
            Some(ExportBranchScope::ActiveBranch) => false,
            None => default_all_branches,
        }
    }
}

struct Turn(
    [&'static str; 2],
    Option<String>,
    Option<String>,
    Option<String>,
    String,
);

/// Removes `NodeRole::Tool` nodes when `!options.include_tools` while re-parenting
/// surviving children over removed tool nodes so the exported DAG remains valid.
#[must_use]
pub fn filter_export_nodes(
    nodes: Vec<NodeRecord>,
    options: ThreadExportOptions,
) -> Vec<NodeRecord> {
    if options.include_tools {
        return nodes;
    }
    let tool_parents: HashMap<String, Option<String>> = nodes
        .iter()
        .filter(|n| n.role == NodeRole::Tool)
        .map(|n| (n.id.clone(), n.parent_id.clone()))
        .collect();
    nodes
        .into_iter()
        .filter(|n| n.role != NodeRole::Tool)
        .map(|mut n| {
            let mut parent = n.parent_id.clone();
            let mut hops = 0_u8;
            while let Some(pid) = parent.as_deref() {
                let Some(next) = tool_parents.get(pid) else {
                    break;
                };
                parent.clone_from(next);
                hops = hops.saturating_add(1);
                if hops >= 64 {
                    break;
                }
            }
            n.parent_id = parent;
            n
        })
        .collect()
}

/// Applies thinking/tool metadata filters to sanitized `provider_meta_json` for JSON exports.
#[must_use]
pub fn filter_portable_meta_json(
    sanitized_json: Option<String>,
    options: ThreadExportOptions,
) -> Option<String> {
    let clean = sanitized_json?;
    if options.include_thinking && options.include_tools {
        return Some(clean);
    }
    let Ok(mut val) = serde_json::from_str::<serde_json::Value>(&clean) else {
        return None;
    };
    if let Some(obj) = val.as_object_mut() {
        strip_filtered_meta(obj, options, 0);
        if obj.is_empty() {
            return None;
        }
    }
    match serde_json::to_string(&val) {
        Ok(s) => Some(s),
        Err(_) => None,
    }
}

fn strip_filtered_meta(
    obj: &mut serde_json::Map<String, serde_json::Value>,
    options: ThreadExportOptions,
    depth: u8,
) {
    if !options.include_thinking {
        obj.remove("thinking_text");
    }
    if !options.include_tools {
        obj.remove("tool_calls");
    }
    if depth < 4
        && let Some(serde_json::Value::Array(segments)) = obj.get_mut("continuation_segments")
    {
        segments.retain_mut(|seg| {
            let Some(seg_obj) = seg.as_object_mut() else {
                return false;
            };
            strip_filtered_meta(seg_obj, options, depth.saturating_add(1));
            !seg_obj.is_empty()
        });
        if segments.is_empty() {
            obj.remove("continuation_segments");
        }
    }
}

/// Formats filtered thread nodes into portable Markdown.
#[must_use]
pub fn format_thread_markdown(
    thread: &ThreadSummary,
    nodes: Vec<NodeRecord>,
    options: ThreadExportOptions,
    sanitize_meta: fn(Option<&str>) -> Option<String>,
) -> String {
    let mut md = format!("# {}\n\n", thread.title);
    for Turn([label, _], model, ts, thinking, body) in
        collect_turns(thread, nodes, options, sanitize_meta)
    {
        md.extend(["## ", label]);
        for part in [model.as_deref(), ts.as_deref()].into_iter().flatten() {
            md.extend([" · ", part]);
        }
        md.push_str("\n\n");
        if let Some(thought) = thinking {
            md.extend([
                "<details>\n<summary>Thinking</summary>\n\n",
                &thought,
                "\n\n</details>\n\n",
            ]);
        }
        if !body.is_empty() {
            md.extend([&body, "\n\n"]);
        }
        md.push_str("---\n\n");
    }
    md
}

/// Formats filtered thread nodes into self-contained print-ready HTML5.
#[must_use]
pub fn format_thread_html(
    thread: &ThreadSummary,
    nodes: Vec<NodeRecord>,
    options: ThreadExportOptions,
    sanitize_meta: fn(Option<&str>) -> Option<String>,
) -> String {
    let title = escape_html(&thread.title);
    let mut html = format!(
        "<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<title>{title}</title>\n<style>{HTML_STYLES}</style>\n</head>\n<body>\n<main class=\"transcript\">\n<header class=\"doc-header\">\n<h1>{title}</h1>\n"
    );
    let (doc_model, doc_ts) = (
        trim_non_empty(thread.model_id_override.as_deref()),
        format_utc_iso(thread.updated_at_ms),
    );
    if doc_model.is_some() || doc_ts.is_some() {
        html.push_str("<div class=\"doc-meta\">");
        append_meta_html(&mut html, doc_model, doc_ts.as_deref());
        html.push_str("</div>\n");
    }
    html.push_str("</header>\n");
    for Turn([label, slug], model, ts, thinking, body) in
        collect_turns(thread, nodes, options, sanitize_meta)
    {
        html.extend([
            "<article class=\"message role-",
            slug,
            "\">\n<header class=\"msg-header\">\n<span class=\"role\">",
            label,
            "</span>",
        ]);
        append_meta_html(&mut html, model.as_deref(), ts.as_deref());
        html.push_str("\n</header>\n");
        if let Some(thought) = thinking {
            html.extend([
                "<details class=\"thinking\"><summary>Thinking</summary><div class=\"thinking-body\">",
                &escape_html(&thought),
                "</div></details>\n",
            ]);
        }
        html.extend([
            "<div class=\"msg-body\">",
            &escape_html(&body),
            "</div>\n</article>\n",
        ]);
    }
    html.push_str("</main>\n</body>\n</html>\n");
    html
}

fn collect_turns(
    thread: &ThreadSummary,
    nodes: Vec<NodeRecord>,
    options: ThreadExportOptions,
    sanitize_meta: fn(Option<&str>) -> Option<String>,
) -> Vec<Turn> {
    filter_export_nodes(nodes, options)
        .into_iter()
        .filter_map(|n| {
            let clean_meta = sanitize_meta(n.provider_meta_json.as_deref());
            let thinking = if options.include_thinking {
                extract_thinking_text(clean_meta.as_deref())
            } else {
                None
            };
            let body = n.content.trim().to_owned();
            if n.role == NodeRole::Assistant && body.is_empty() && thinking.is_none() {
                return None;
            }
            let role = match n.role {
                NodeRole::User => ["You", "user"],
                NodeRole::Assistant => ["Assistant", "assistant"],
                NodeRole::System => ["System", "system"],
                NodeRole::Tool => ["Tool", "tool"],
                NodeRole::CompactionSummary => ["Summary", "summary"],
            };
            Some(Turn(
                role,
                extract_model_id(&n, thread, clean_meta.as_deref()),
                format_utc_iso(n.created_at_ms),
                thinking,
                body,
            ))
        })
        .collect()
}

fn extract_thinking_text(clean_meta: Option<&str>) -> Option<String> {
    let Ok(serde_json::Value::Object(map)) = serde_json::from_str(clean_meta?) else {
        return None;
    };
    let mut parts: Vec<&str> = Vec::new();
    if let Some(text) = trim_non_empty(map.get("thinking_text").and_then(serde_json::Value::as_str))
    {
        parts.push(text);
    }
    if let Some(serde_json::Value::Array(segments)) = map.get("continuation_segments") {
        for seg in segments.iter().filter_map(serde_json::Value::as_object) {
            if let Some(text) =
                trim_non_empty(seg.get("thinking_text").and_then(serde_json::Value::as_str))
            {
                parts.push(text);
            }
        }
    }
    (!parts.is_empty()).then(|| parts.join("\n\n"))
}

fn append_meta_html(out: &mut String, model: Option<&str>, ts: Option<&str>) {
    if let Some(m) = model {
        out.extend(["<span class=\"model\">", &escape_html(m), "</span>"]);
    }
    if let Some(t) = ts {
        out.extend(["<time datetime=\"", t, "\">", t, "</time>"]);
    }
}

fn trim_non_empty(raw: Option<&str>) -> Option<&str> {
    raw.map(str::trim).filter(|s| !s.is_empty())
}

fn extract_model_id(
    node: &NodeRecord,
    thread: &ThreadSummary,
    clean_meta: Option<&str>,
) -> Option<String> {
    if let Some(clean) = clean_meta
        && let Ok(serde_json::Value::Object(map)) = serde_json::from_str(clean)
        && let Some(val) = ["model_id", "model"]
            .into_iter()
            .find_map(|k| trim_non_empty(map.get(k).and_then(serde_json::Value::as_str)))
    {
        return Some(val.to_owned());
    }
    (node.role == NodeRole::Assistant)
        .then(|| trim_non_empty(thread.model_id_override.as_deref()).map(str::to_owned))
        .flatten()
}

fn format_utc_iso(ms: i64) -> Option<String> {
    (ms > 0).then(|| {
        let secs = ms.div_euclid(1_000);
        let (days, sod) = (secs.div_euclid(86_400), secs.rem_euclid(86_400));
        let (hour, minute, second) = (sod / 3_600, (sod % 3_600) / 60, sod % 60);
        let z = days + 719_468;
        let era = z.div_euclid(146_097);
        let doe = z - era * 146_097;
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        let mp = (5 * doy + 2) / 153;
        let day = doy - (153 * mp + 2) / 5 + 1;
        let month = if mp < 10 { mp + 3 } else { mp - 9 };
        let year = yoe + era * 400 + i64::from(month <= 2);
        format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}Z")
    })
}

fn escape_html(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for ch in input.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            _ => out.push(ch),
        }
    }
    out
}
