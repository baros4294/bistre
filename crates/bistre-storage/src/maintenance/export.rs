//! Branch-aware Markdown and self-contained print-ready HTML5 thread export.

pub(crate) use bistre_protocol::HtmlExportLocale;
use bistre_protocol::{BistreResult, NodeRecord, NodeRole, ThreadSummary, escape_html};

use crate::{StorageHandle, durability};

const HTML_STYLES: &str = ":root{color-scheme:light}*{box-sizing:border-box}body{margin:0;padding:2rem 1.25rem;background:#faf7f2;color:#261c15;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,'Noto Sans',sans-serif;font-size:15px;line-height:1.65}main.transcript{max-width:820px;margin:0 auto}header.doc-header{border-bottom:1px solid #dfd4c6;padding-bottom:1rem;margin-bottom:1.5rem}header.doc-header h1{margin:0 0 .35rem;font-size:1.6rem;line-height:1.25;color:#1f1610}.doc-meta{font-size:.85rem;color:#6b5a4d;display:flex;flex-wrap:wrap;gap:.75rem}article.message{background:#fffdf9;border:1px solid #e6dccf;border-radius:10px;padding:1rem 1.2rem;margin-bottom:1rem}article.message.role-user{background:#f5eee4;border-color:#dfd1bf}article.message.role-system,article.message.role-summary{background:#f6f3ee;border-style:dashed}header.msg-header{display:flex;flex-wrap:wrap;align-items:baseline;gap:.5rem .75rem;margin-bottom:.6rem;font-size:.82rem;color:#6b5a4d}.role{margin:0;font-size:inherit;font-weight:700;color:#8b5014}article.message.role-user .role{color:#3d2c1e}.model,time{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;font-size:.78rem}.model{background:#efe6da;color:#4b3828;padding:.1rem .45rem;border-radius:4px}time{margin-inline-start:auto}.msg-body{white-space:pre-wrap;word-break:break-word;overflow-wrap:anywhere}@media print{@page{margin:16mm}body{background:#fff;color:#000;padding:0;font-size:11pt;line-height:1.5}main.transcript{max-width:none}article.message,article.message.role-user,article.message.role-system,article.message.role-summary{background:#fff;border-color:#ccc;box-shadow:none;break-inside:avoid-page}header.msg-header{break-after:avoid;color:#333}.role{color:#000}.model{background:#f2f2f2;color:#222;border:1px solid #d0d0d0}}";

struct Turn(NodeRole, Option<String>, Option<String>, String);

fn collect_turns(db: &StorageHandle, thread: &ThreadSummary) -> BistreResult<Vec<Turn>> {
    let nodes = match thread.active_head_node_id.as_deref() {
        Some(head) => match db.list_branch(&thread.id, head)? {
            b if !b.is_empty() => b,
            _ => db.list_nodes(&thread.id)?,
        },
        None => db.list_nodes(&thread.id)?,
    };
    Ok(nodes
        .into_iter()
        .filter(|n| !(n.role == NodeRole::Assistant && n.content.trim().is_empty()))
        .map(|n| {
            Turn(
                n.role,
                extract_model_id(&n, thread),
                format_utc_iso(n.created_at_ms),
                n.content.trim().to_owned(),
            )
        })
        .collect())
}

pub(crate) fn export_thread_markdown(
    db: &StorageHandle,
    t: &ThreadSummary,
) -> BistreResult<String> {
    let en = HtmlExportLocale::from_locale("en");
    let mut md = format!("# {}\n\n", t.title);
    for Turn(role, model, ts, body) in collect_turns(db, t)? {
        md.extend(["## ", en.role_label(role)]);
        for part in [model.as_deref(), ts.as_deref()].into_iter().flatten() {
            md.extend([" · ", part]);
        }
        md.extend(["\n\n", &body, "\n\n---\n\n"]);
    }
    Ok(md)
}

pub(crate) fn export_thread_html(
    db: &StorageHandle,
    t: &ThreadSummary,
    locale: &HtmlExportLocale,
) -> BistreResult<String> {
    let title = escape_html(trim_non_empty(Some(&t.title)).unwrap_or(&locale.untitled_title));
    let (lang, dir) = (escape_html(&locale.lang), escape_html(locale.dir));
    let mut html = format!(
        "<!DOCTYPE html>\n<html lang=\"{lang}\" dir=\"{dir}\">\n<head>\n<meta charset=\"utf-8\">\n<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<title>{title}</title>\n<style>{HTML_STYLES}</style>\n</head>\n<body>\n<main class=\"transcript\">\n<header class=\"doc-header\">\n<h1>{title}</h1>\n"
    );
    let (doc_model, doc_ts) = (
        trim_non_empty(t.model_id_override.as_deref()),
        format_utc_iso(t.updated_at_ms),
    );
    if doc_model.is_some() || doc_ts.is_some() {
        html.push_str("<div class=\"doc-meta\">");
        append_meta_html(&mut html, doc_model, doc_ts.as_deref());
        html.push_str("</div>\n");
    }
    html.push_str("</header>\n");
    for Turn(role, model, ts, body) in collect_turns(db, t)? {
        let label = escape_html(locale.role_label(role));
        html.extend([
            "<article class=\"message role-",
            HtmlExportLocale::role_slug(role),
            "\">\n<header class=\"msg-header\">\n<h2 class=\"role\">",
            &label,
            "</h2>",
        ]);
        append_meta_html(&mut html, model.as_deref(), ts.as_deref());
        html.extend([
            "\n</header>\n<div class=\"msg-body\">",
            &escape_html(&body),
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

#[cfg(test)]
mod tests {
    use std::borrow::Cow;

    use bistre_protocol::{AppSettings, NodeRole, ThreadMode};
    use tempfile::tempdir;

    use super::*;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    fn open_thread(
        title: &str,
    ) -> Result<
        (tempfile::TempDir, std::sync::Arc<StorageHandle>, String),
        Box<dyn std::error::Error>,
    > {
        let dir = tempdir()?;
        let db = StorageHandle::open(dir.path().join("export_unit.sqlite"))?;
        let tid = db
            .create_thread(None, title, ThreadMode::Act, None, None)?
            .id;
        Ok((dir, db, tid))
    }

    #[test]
    fn html_export_emits_h2_turn_headings_and_default_en_ltr_metadata() -> TestResult {
        let (_dir, db, tid) = open_thread("Architecture notes")?;
        let u = db.append_node(tid.clone(), None, NodeRole::User, "Question".into(), None)?;
        let a = db.append_node(
            tid.clone(),
            Some(u.id),
            NodeRole::Assistant,
            "Answer".into(),
            None,
        )?;
        let s = db.append_node(
            tid.clone(),
            Some(a.id),
            NodeRole::System,
            "Rules".into(),
            None,
        )?;
        let t = db.append_node(
            tid.clone(),
            Some(s.id),
            NodeRole::Tool,
            "Output".into(),
            None,
        )?;
        db.append_node(
            tid.clone(),
            Some(t.id),
            NodeRole::CompactionSummary,
            "Recap".into(),
            None,
        )?;

        let html = db.export_thread(&tid, "html")?;
        assert!(html.contains("<html lang=\"en\" dir=\"ltr\">"));
        assert!(html.contains("<title>Architecture notes</title>"));
        assert!(html.contains("<h1>Architecture notes</h1>"));
        assert!(html.contains(".role{margin:0;font-size:inherit;"));
        assert!(html.contains("time{margin-inline-start:auto}"));
        assert!(!html.contains("<span class=\"role\">"));
        assert!(html.contains("<article class=\"message role-user\">\n<header class=\"msg-header\">\n<h2 class=\"role\">You</h2>"));
        assert!(html.contains("<article class=\"message role-assistant\">\n<header class=\"msg-header\">\n<h2 class=\"role\">Assistant</h2>"));
        assert!(html.contains("<article class=\"message role-system\">\n<header class=\"msg-header\">\n<h2 class=\"role\">System</h2>"));
        assert!(html.contains("<article class=\"message role-tool\">\n<header class=\"msg-header\">\n<h2 class=\"role\">Tool</h2>"));
        assert!(html.contains("<article class=\"message role-summary\">\n<header class=\"msg-header\">\n<h2 class=\"role\">Summary</h2>"));
        Ok(())
    }

    #[test]
    fn html_export_applies_persisted_ar_rtl_and_vi_ltr_locales() -> TestResult {
        let (_dir, db, tid) = open_thread("Session")?;
        let u = db.append_node(tid.clone(), None, NodeRole::User, "Hello".into(), None)?;
        db.append_node(
            tid.clone(),
            Some(u.id),
            NodeRole::Assistant,
            "Hi".into(),
            None,
        )?;

        db.save_settings(AppSettings {
            locale: "ar-SA".to_owned(),
            ..AppSettings::default()
        })?;
        let ar_html = db.export_thread(&tid, "html")?;
        assert!(ar_html.contains("<html lang=\"ar\" dir=\"rtl\">"));
        assert!(ar_html.contains("<h2 class=\"role\">أنت</h2>"));
        assert!(ar_html.contains("<h2 class=\"role\">المساعد</h2>"));

        db.save_settings(AppSettings {
            locale: "vi_VN".to_owned(),
            ..AppSettings::default()
        })?;
        let vi_html = db.export_thread(&tid, "html")?;
        assert!(vi_html.contains("<html lang=\"vi\" dir=\"ltr\">"));
        assert!(vi_html.contains("<h2 class=\"role\">Bạn</h2>"));
        assert!(vi_html.contains("<h2 class=\"role\">Trợ lý</h2>"));
        Ok(())
    }

    #[test]
    fn html_export_falls_back_to_localized_title_when_blank_or_whitespace() -> TestResult {
        let (dir, db, tid) = open_thread("Placeholder")?;
        let conn = rusqlite::Connection::open(dir.path().join("export_unit.sqlite"))?;
        conn.execute(
            "UPDATE threads SET title = '   \t\n  ' WHERE id = ?1",
            [&tid],
        )?;

        let en_html = db.export_thread(&tid, "html")?;
        assert!(en_html.contains("<title>Untitled conversation</title>"));
        assert!(en_html.contains("<h1>Untitled conversation</h1>"));

        db.save_settings(AppSettings {
            locale: "ar".to_owned(),
            ..AppSettings::default()
        })?;
        let ar_html = db.export_thread(&tid, "html")?;
        assert!(ar_html.contains("<title>محادثة بلا عنوان</title>"));
        assert!(ar_html.contains("<h1>محادثة بلا عنوان</h1>"));

        db.save_settings(AppSettings {
            locale: "vi".to_owned(),
            ..AppSettings::default()
        })?;
        let vi_html = db.export_thread(&tid, "html")?;
        assert!(vi_html.contains("<title>Cuộc trò chuyện chưa đặt tên</title>"));
        assert!(vi_html.contains("<h1>Cuộc trò chuyện chưa đặt tên</h1>"));
        Ok(())
    }

    #[test]
    fn locale_resolution_normalizes_rtl_and_unknown_codes() {
        for rtl in ["ar", "he-IL", "fa_IR", "ur", "ps", "sd", "yi"] {
            let loc = HtmlExportLocale::from_locale(rtl);
            assert_eq!(loc.dir, "rtl");
        }
        let he = HtmlExportLocale::from_locale("he-IL");
        assert_eq!(he.lang, "he");
        assert_eq!(he.role_label(NodeRole::User), "You");

        let empty = HtmlExportLocale::from_locale("   ");
        assert_eq!((empty.lang.as_str(), empty.dir), ("en", "ltr"));

        let invalid = HtmlExportLocale::from_locale("en\" onclick=\"alert(1)");
        assert_eq!((invalid.lang.as_str(), invalid.dir), ("en", "ltr"));
    }

    #[test]
    fn html_export_escapes_custom_locale_tags_fallback_titles_and_role_labels() -> TestResult {
        let (_dir, db, tid) = open_thread("Placeholder")?;
        db.append_node(tid.clone(), None, NodeRole::User, "Hi".into(), None)?;
        let mut thread = db.get_thread(&tid)?.ok_or("missing thread")?;
        thread.title = "   ".to_owned();
        let custom = HtmlExportLocale {
            lang: r#"en" onmouseover="alert(1)"#.to_owned(),
            dir: "ltr",
            untitled_title: Cow::Borrowed("<script>alert('title')</script>"),
            roles: [
                Cow::Borrowed("<b>You</b>"),
                Cow::Borrowed("Assistant"),
                Cow::Borrowed("System"),
                Cow::Borrowed("Tool"),
                Cow::Borrowed("Summary"),
            ],
        };
        let html = export_thread_html(&db, &thread, &custom)?;
        assert!(html.contains(r#"<html lang="en&quot; onmouseover=&quot;alert(1)" dir="ltr">"#));
        assert!(
            html.contains("<title>&lt;script&gt;alert(&#39;title&#39;)&lt;/script&gt;</title>")
        );
        assert!(html.contains("<h1>&lt;script&gt;alert(&#39;title&#39;)&lt;/script&gt;</h1>"));
        assert!(html.contains("<h2 class=\"role\">&lt;b&gt;You&lt;/b&gt;</h2>"));
        assert!(!html.contains("<script>"));
        Ok(())
    }
}
