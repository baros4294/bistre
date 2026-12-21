//! Branch-aware Markdown and self-contained print-ready HTML5 thread export.

use bistre_protocol::{BistreResult, NodeRecord, NodeRole, ThreadSummary};

use crate::{StorageHandle, durability};

const HTML_STYLES: &str = ":root{color-scheme:light}*{box-sizing:border-box}\
body{margin:0;padding:2rem 1.25rem;background:#faf7f2;color:#261c15;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,'Noto Sans',sans-serif;font-size:15px;line-height:1.65}\
main.transcript{max-width:820px;margin:0 auto}\
header.doc-header{border-bottom:1px solid #dfd4c6;padding-bottom:1rem;margin-bottom:1.5rem}\
header.doc-header h1{margin:0 0 .35rem;font-size:1.6rem;line-height:1.25;color:#1f1610}\
.doc-meta{font-size:.85rem;color:#6b5a4d;display:flex;flex-wrap:wrap;gap:.75rem}\
article.message{background:#fffdf9;border:1px solid #e6dccf;border-radius:10px;padding:1rem 1.2rem;margin-bottom:1rem}\
article.message.role-user{background:#f5eee4;border-color:#dfd1bf}\
article.message.role-system,article.message.role-summary{background:#f6f3ee;border-style:dashed}\
header.msg-header{display:flex;flex-wrap:wrap;align-items:baseline;gap:.5rem .75rem;margin-bottom:.6rem;font-size:.82rem;color:#6b5a4d}\
.role{font-weight:700;color:#8b5014}article.message.role-user .role{color:#3d2c1e}\
.model,time{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;font-size:.78rem}\
.model{background:#efe6da;color:#4b3828;padding:.1rem .45rem;border-radius:4px}\
time{margin-left:auto}.msg-body{white-space:pre-wrap;word-break:break-word;overflow-wrap:anywhere}\
@media print{@page{margin:16mm}body{background:#fff;color:#000;padding:0;font-size:11pt;line-height:1.5}\
main.transcript{max-width:none}article.message,article.message.role-user,article.message.role-system,article.message.role-summary{background:#fff;border-color:#ccc;box-shadow:none;break-inside:avoid-page}\
header.msg-header{break-after:avoid;color:#333}.role{color:#000}.model{background:#f2f2f2;color:#222;border:1px solid #d0d0d0}}";

struct ExportTurn {
    label: &'static str,
    slug: &'static str,
    model: Option<String>,
    ts: Option<String>,
    body: String,
}

fn collect_turns(storage: &StorageHandle, thread: &ThreadSummary) -> BistreResult<Vec<ExportTurn>> {
    let nodes = match thread.active_head_node_id.as_deref() {
        Some(head) => match storage.list_branch(&thread.id, head)? {
            b if !b.is_empty() => b,
            _ => storage.list_nodes(&thread.id)?,
        },
        None => storage.list_nodes(&thread.id)?,
    };
    Ok(nodes
        .into_iter()
        .filter(|n| !(n.role == NodeRole::Assistant && n.content.trim().is_empty()))
        .map(|n| {
            let (label, slug) = match n.role {
                NodeRole::User => ("You", "user"),
                NodeRole::Assistant => ("Assistant", "assistant"),
                NodeRole::System => ("System", "system"),
                NodeRole::Tool => ("Tool", "tool"),
                NodeRole::CompactionSummary => ("Summary", "summary"),
            };
            ExportTurn {
                label,
                slug,
                model: extract_model_id(&n, thread),
                ts: format_utc_iso(n.created_at_ms),
                body: n.content.trim().to_owned(),
            }
        })
        .collect())
}

pub(crate) fn export_thread_markdown(
    storage: &StorageHandle,
    thread: &ThreadSummary,
) -> BistreResult<String> {
    let mut md = format!("# {}\n\n", thread.title);
    for t in collect_turns(storage, thread)? {
        md.extend(["## ", t.label]);
        if let Some(m) = t.model {
            md.extend([" · ", &m]);
        }
        if let Some(ts) = t.ts {
            md.extend([" · ", &ts]);
        }
        md.extend(["\n\n", &t.body, "\n\n---\n\n"]);
    }
    Ok(md)
}

pub(crate) fn export_thread_html(
    storage: &StorageHandle,
    thread: &ThreadSummary,
) -> BistreResult<String> {
    let title = escape_html(&thread.title);
    let mut html = format!(
        "<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n\
         <meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n\
         <title>{title}</title>\n<style>{HTML_STYLES}</style>\n</head>\n<body>\n\
         <main class=\"transcript\">\n<header class=\"doc-header\">\n<h1>{title}</h1>\n"
    );
    let doc_model = trim_non_empty(thread.model_id_override.as_deref());
    let doc_ts = format_utc_iso(thread.updated_at_ms);
    if doc_model.is_some() || doc_ts.is_some() {
        html.push_str("<div class=\"doc-meta\">");
        append_meta_html(&mut html, doc_model, doc_ts.as_deref());
        html.push_str("</div>\n");
    }
    html.push_str("</header>\n");
    for t in collect_turns(storage, thread)? {
        html.extend([
            "<article class=\"message role-",
            t.slug,
            "\">\n<header class=\"msg-header\">\n<span class=\"role\">",
            t.label,
            "</span>",
        ]);
        append_meta_html(&mut html, t.model.as_deref(), t.ts.as_deref());
        html.extend([
            "\n</header>\n<div class=\"msg-body\">",
            &escape_html(&t.body),
            "</div>\n</article>\n",
        ]);
    }
    html.push_str("</main>\n</body>\n</html>\n");
    Ok(html)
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

fn extract_model_id(node: &NodeRecord, thread: &ThreadSummary) -> Option<String> {
    if let Some(clean) = durability::sanitize_portable_meta(node.provider_meta_json.as_deref())
        && let Ok(serde_json::Value::Object(map)) = serde_json::from_str(&clean)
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
