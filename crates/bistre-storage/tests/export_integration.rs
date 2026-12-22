use bistre_protocol::{NodeRecord, NodeRole, ThreadMode, ThreadPatch};
use bistre_storage::{ExportBranchScope, StorageHandle, ThreadExportOptions};
use tempfile::{TempDir, tempdir};

type TestResult = Result<(), Box<dyn std::error::Error>>;

struct Fixture {
    _dir: TempDir,
    db_path: std::path::PathBuf,
    storage: std::sync::Arc<StorageHandle>,
    tid: String,
}

impl Fixture {
    fn open(name: &str, title: &str) -> Result<Self, Box<dyn std::error::Error>> {
        let dir = tempdir()?;
        let db_path = dir.path().join(name);
        let storage = StorageHandle::open(&db_path)?;
        let tid = storage
            .create_thread(None, title, ThreadMode::Act, None, None)?
            .id;
        Ok(Self {
            _dir: dir,
            db_path,
            storage,
            tid,
        })
    }

    fn add(
        &self,
        parent: Option<&str>,
        role: NodeRole,
        text: &str,
        meta: Option<&str>,
    ) -> Result<NodeRecord, Box<dyn std::error::Error>> {
        Ok(self.storage.append_node(
            self.tid.clone(),
            parent.map(str::to_owned),
            role,
            text.to_owned(),
            meta.map(str::to_owned),
        )?)
    }
}

#[test]
fn multi_branch_markdown_and_html_export_only_active_branch_in_order() -> TestResult {
    let f = Fixture::open("branch.sqlite", "Branching notes")?;
    let root = f.add(None, NodeRole::User, "Root question", None)?;
    let branch_a = f.add(
        Some(&root.id),
        NodeRole::Assistant,
        "Sibling branch A answer",
        Some(r#"{"model_id":"test-chat-model"}"#),
    )?;
    let branch_b = f.add(
        Some(&root.id),
        NodeRole::Assistant,
        "Active branch B answer",
        Some(r#"{"model_id":"test-reasoning-model"}"#),
    )?;
    let leaf_b = f.add(Some(&branch_b.id), NodeRole::User, "Follow-up on B", None)?;
    assert_eq!(
        f.storage
            .get_thread(&f.tid)?
            .and_then(|s| s.active_head_node_id)
            .as_deref(),
        Some(leaf_b.id.as_str())
    );

    let md = f.storage.export_thread(&f.tid, "markdown")?;
    assert!(md.contains("Root question") && md.contains("Active branch B answer"));
    assert!(md.contains("Follow-up on B") && !md.contains("Sibling branch A answer"));
    assert!(md.find("Root question") < md.find("Active branch B answer"));
    assert!(md.find("Active branch B answer") < md.find("Follow-up on B"));

    let html = f.storage.export_thread(&f.tid, "html")?;
    assert!(html.contains("<!DOCTYPE html>") && html.contains("@media print"));
    assert!(html.contains("<div class=\"doc-meta\">"));
    assert!(html.contains("Active branch B answer") && !html.contains("Sibling branch A answer"));

    let json = f.storage.export_thread(&f.tid, "json")?;
    assert!(json.contains(&branch_a.id) && json.contains(&branch_b.id));
    Ok(())
}

#[test]
fn export_includes_timestamps_models_scrubs_volatile_meta_and_omits_empty_stubs() -> TestResult {
    let f = Fixture::open("meta.sqlite", "Metadata check")?;
    f.storage.update_thread(
        f.tid.clone(),
        ThreadPatch {
            model_id_override: Some(Some("test-local-model".to_owned())),
            ..ThreadPatch::default()
        },
    )?;
    let u1 = f.add(None, NodeRole::User, "Ping", None)?;
    // Pin a known leap-day non-midnight UTC timestamp (2024-02-29T13:45:27Z = 1_709_214_327_000 ms).
    let conn = rusqlite::Connection::open(&f.db_path)?;
    conn.execute(
        "UPDATE nodes SET created_at_ms = 1709214327000 WHERE id = ?1",
        [&u1.id],
    )?;
    let meta = r#"{"model_id":"test-chat-model","signature":"secret_sig","encrypted_content":"secret_blob"}"#;
    let a1 = f.add(
        Some(&u1.id),
        NodeRole::Assistant,
        "Pong from provider",
        Some(meta),
    )?;
    let a2 = f.add(
        Some(&a1.id),
        NodeRole::Assistant,
        "Fallback override reply",
        None,
    )?;
    // Zero timestamp must be omitted rather than rendered as 1970-01-01T00:00:00Z.
    conn.execute("UPDATE nodes SET created_at_ms = 0 WHERE id = ?1", [&a2.id])?;
    let _stub = f.add(Some(&a2.id), NodeRole::Assistant, " \n ", None)?;

    let md = f.storage.export_thread(&f.tid, "markdown")?;
    assert!(md.contains("## You · 2024-02-29T13:45:27Z\n"));
    assert!(md.contains("## Assistant · test-local-model\n"));
    assert_eq!(md.matches("test-local-model").count(), 1);
    assert!(md.contains("test-chat-model") && !md.contains("1970-01-01T00:00:00Z"));
    assert!(!md.contains("secret_sig") && !md.contains("secret_blob"));
    assert_eq!(md.matches("## Assistant").count(), 2);

    let html = f.storage.export_thread(&f.tid, "html")?;
    assert!(html.contains("2024-02-29T13:45:27Z") && !html.contains("1970-01-01T00:00:00Z"));
    assert!(html.contains("test-chat-model") && html.contains("test-local-model"));
    assert!(!html.contains("secret_sig"));
    assert_eq!(
        html.matches("<article class=\"message role-assistant\">")
            .count(),
        2
    );
    Ok(())
}

#[test]
fn html_export_escapes_scripts_event_attributes_and_raw_html() -> TestResult {
    let f = Fixture::open(
        "xss.sqlite",
        r#"Chat </title><script>alert("title")</script>"#,
    )?;
    let evil_meta =
        serde_json::json!({ "model_id": r#"test-chat-model" onmouseover="alert(1)"# }).to_string();
    f.add(
        None,
        NodeRole::Assistant,
        r#"Hello <script>alert('xss')</script> & <img src=x onerror="alert(2)">"#,
        Some(&evil_meta),
    )?;

    let html = f.storage.export_thread(&f.tid, "html")?;
    assert!(!html.contains("<script>") && !html.contains("<img src=x"));
    assert!(!html.contains(r#"onmouseover="alert(1)""#));
    assert!(html.contains("&lt;script&gt;alert(&#39;xss&#39;)&lt;/script&gt;"));
    assert!(html.contains("&lt;/script&gt; &amp; &lt;img"));
    assert!(html.contains("&lt;img src=x onerror=&quot;alert(2)&quot;&gt;"));
    Ok(())
}

#[test]
fn export_falls_back_cleanly_when_active_head_is_absent() -> TestResult {
    let f = Fixture::open("no_head.sqlite", "No head")?;
    f.add(None, NodeRole::User, "Still exported", None)?;
    let conn = rusqlite::Connection::open(&f.db_path)?;
    conn.execute(
        "UPDATE threads SET active_head_node_id = NULL WHERE id = ?1",
        [&f.tid],
    )?;
    assert!(
        f.storage
            .export_thread(&f.tid, "markdown")?
            .contains("Still exported")
    );
    assert!(
        f.storage
            .export_thread(&f.tid, "html")?
            .contains("Still exported")
    );
    conn.execute(
        "UPDATE threads SET active_head_node_id = 'dangling-node-id' WHERE id = ?1",
        [&f.tid],
    )?;
    assert!(
        f.storage
            .export_thread(&f.tid, "markdown")?
            .contains("Still exported")
    );
    assert!(
        f.storage
            .export_thread(&f.tid, "html")?
            .contains("Still exported")
    );
    Ok(())
}

#[test]
fn export_formats_utc_calendar_boundary_dates() -> TestResult {
    let f = Fixture::open("calendar_dates.sqlite", "Calendar boundaries")?;
    let conn = rusqlite::Connection::open(&f.db_path)?;
    let cases = [
        (920_246_400_000_i64, "1999-03-01T00:00:00Z"),
        (951_782_400_000_i64, "2000-02-29T00:00:00Z"),
        (1_714_521_600_000_i64, "2024-05-01T00:00:00Z"),
        (1_736_899_200_000_i64, "2025-01-15T00:00:00Z"),
    ];
    let mut parent: Option<String> = None;
    for (ms, expected) in cases {
        let node = f.add(parent.as_deref(), NodeRole::User, expected, None)?;
        conn.execute(
            "UPDATE nodes SET created_at_ms = ?1 WHERE id = ?2",
            rusqlite::params![ms, node.id],
        )?;
        parent = Some(node.id);
    }

    let md = f.storage.export_thread(&f.tid, "markdown")?;
    for (_, expected) in cases {
        assert!(md.contains(&format!("## You · {expected}\n")));
    }
    Ok(())
}

#[test]
fn export_options_filter_markdown_and_html_branch_thinking_and_tools() -> TestResult {
    let f = Fixture::open("opts_md.sqlite", "Filtered export")?;
    let u1 = f.add(None, NodeRole::User, "Debug the build", None)?;
    let _alt = f.add(
        Some(&u1.id),
        NodeRole::Assistant,
        "Alternate branch answer",
        None,
    )?;
    let meta = r#"{"model_id":"test-reasoning-model","thinking_text":"Check cargo lock","signature":"secret_sig","tool_calls":[{"call_id":"c1","name":"read_file","thought_signature":"ts_secret"}]}"#;
    let a1 = f.add(
        Some(&u1.id),
        NodeRole::Assistant,
        "Running read_file",
        Some(meta),
    )?;
    let t1 = f.add(Some(&a1.id), NodeRole::Tool, "Cargo.toml contents", None)?;
    let _a2 = f.add(Some(&t1.id), NodeRole::Assistant, "Fixed the issue", None)?;

    let all_md = f.storage.export_thread_with_options(
        &f.tid,
        "markdown",
        ThreadExportOptions {
            branch_scope: Some(ExportBranchScope::AllBranches),
            include_thinking: true,
            include_tools: true,
        },
    )?;
    assert!(all_md.contains("Alternate branch answer") && all_md.contains("Check cargo lock"));
    assert!(all_md.contains("Cargo.toml contents") && !all_md.contains("secret_sig"));

    let clean_opts = ThreadExportOptions {
        branch_scope: Some(ExportBranchScope::ActiveBranch),
        include_thinking: false,
        include_tools: false,
    };
    let clean_md = f
        .storage
        .export_thread_with_options(&f.tid, "markdown", clean_opts)?;
    assert!(
        !clean_md.contains("Alternate branch answer") && !clean_md.contains("Check cargo lock")
    );
    assert!(!clean_md.contains("Cargo.toml contents") && clean_md.contains("Fixed the issue"));

    let clean_html = f
        .storage
        .export_thread_with_options(&f.tid, "html", clean_opts)?;
    assert!(
        !clean_html.contains("Alternate branch answer") && !clean_html.contains("Check cargo lock")
    );
    assert!(!clean_html.contains("Cargo.toml contents") && clean_html.contains("Fixed the issue"));

    let full_html = f.storage.export_thread_with_options(
        &f.tid,
        "html",
        ThreadExportOptions {
            branch_scope: Some(ExportBranchScope::ActiveBranch),
            include_thinking: true,
            include_tools: true,
        },
    )?;
    assert!(
        full_html.contains("<details class=\"thinking\">")
            && full_html.contains("Check cargo lock")
    );
    assert!(full_html.contains("Cargo.toml contents"));
    Ok(())
}

#[test]
fn export_options_filter_json_branch_thinking_and_tools() -> TestResult {
    let f = Fixture::open("opts_json.sqlite", "Filtered JSON export")?;
    let u1 = f.add(None, NodeRole::User, "Debug the build", None)?;
    let alt = f.add(
        Some(&u1.id),
        NodeRole::Assistant,
        "Alternate branch answer",
        None,
    )?;
    let meta = r#"{"model_id":"test-reasoning-model","thinking_text":"Check cargo lock","signature":"secret_sig","tool_calls":[{"call_id":"c1","name":"read_file","thought_signature":"ts_secret"}]}"#;
    let a1 = f.add(
        Some(&u1.id),
        NodeRole::Assistant,
        "Running read_file",
        Some(meta),
    )?;
    let t1 = f.add(Some(&a1.id), NodeRole::Tool, "Cargo.toml contents", None)?;
    let _a2 = f.add(Some(&t1.id), NodeRole::Assistant, "Fixed the issue", None)?;

    let clean_json = f.storage.export_thread_with_options(
        &f.tid,
        "json",
        ThreadExportOptions {
            branch_scope: Some(ExportBranchScope::ActiveBranch),
            include_thinking: false,
            include_tools: false,
        },
    )?;
    assert!(!clean_json.contains(&alt.id) && !clean_json.contains(&t1.id));
    assert!(!clean_json.contains("Check cargo lock") && !clean_json.contains("tool_calls"));
    assert!(!clean_json.contains("secret_sig") && clean_json.contains("Fixed the issue"));

    let no_thinking_json = f.storage.export_thread_with_options(
        &f.tid,
        "json",
        ThreadExportOptions {
            branch_scope: Some(ExportBranchScope::ActiveBranch),
            include_thinking: false,
            include_tools: true,
        },
    )?;
    assert!(!no_thinking_json.contains("Check cargo lock"));
    assert!(no_thinking_json.contains(&t1.id) && no_thinking_json.contains("tool_calls"));
    assert!(!no_thinking_json.contains("secret_sig") && !no_thinking_json.contains("ts_secret"));

    let no_tools_json = f.storage.export_thread_with_options(
        &f.tid,
        "json",
        ThreadExportOptions {
            branch_scope: Some(ExportBranchScope::ActiveBranch),
            include_thinking: true,
            include_tools: false,
        },
    )?;
    assert!(no_tools_json.contains("Check cargo lock"));
    assert!(!no_tools_json.contains(&t1.id) && !no_tools_json.contains("tool_calls"));
    assert!(!no_tools_json.contains("secret_sig"));
    Ok(())
}
