//! Storage-backed thread export bridging SQLite branch queries to `bistre_protocol::export`.

pub(crate) use bistre_protocol::HtmlExportLocale;
use bistre_protocol::export::{
    filter_export_nodes, filter_portable_meta_json, format_thread_html, format_thread_markdown,
};
use bistre_protocol::{BistreResult, NodeRecord, ThreadSummary};
pub use bistre_protocol::{ExportBranchScope, ThreadExportOptions};

use crate::{StorageHandle, durability};

fn fetch_scope_nodes(
    db: &StorageHandle,
    thread: &ThreadSummary,
    options: ThreadExportOptions,
    default_all_branches: bool,
) -> BistreResult<Vec<NodeRecord>> {
    if options.use_all_branches(default_all_branches) {
        return db.list_nodes(&thread.id);
    }
    match thread.active_head_node_id.as_deref() {
        Some(head) => match db.list_branch(&thread.id, head)? {
            branch if !branch.is_empty() => Ok(branch),
            _ => db.list_nodes(&thread.id),
        },
        None => db.list_nodes(&thread.id),
    }
}

pub(crate) fn export_thread_markdown(
    db: &StorageHandle,
    thread: &ThreadSummary,
    options: ThreadExportOptions,
) -> BistreResult<String> {
    let nodes = fetch_scope_nodes(db, thread, options, false)?;
    Ok(format_thread_markdown(
        thread,
        nodes,
        options,
        durability::sanitize_portable_meta,
    ))
}

pub(crate) fn export_thread_html(
    db: &StorageHandle,
    thread: &ThreadSummary,
    options: ThreadExportOptions,
    locale: &HtmlExportLocale,
) -> BistreResult<String> {
    let nodes = fetch_scope_nodes(db, thread, options, false)?;
    Ok(format_thread_html(
        thread,
        nodes,
        options,
        locale,
        durability::sanitize_portable_meta,
    ))
}

pub(crate) fn export_thread_json(
    db: &StorageHandle,
    thread: ThreadSummary,
    options: ThreadExportOptions,
    exported_at_ms: i64,
) -> BistreResult<String> {
    let nodes = filter_export_nodes(fetch_scope_nodes(db, &thread, options, true)?, options)
        .into_iter()
        .map(|mut node| {
            if !options.include_thinking || !options.include_tools {
                let clean = durability::sanitize_portable_meta(node.provider_meta_json.as_deref());
                node.provider_meta_json = filter_portable_meta_json(clean, options);
            }
            node
        })
        .collect();
    durability::format_exported_thread_json(thread, nodes, exported_at_ms)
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
        let html = export_thread_html(&db, &thread, ThreadExportOptions::default(), &custom)?;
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
