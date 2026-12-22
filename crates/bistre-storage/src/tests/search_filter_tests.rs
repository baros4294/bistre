use std::sync::{Arc, atomic::Ordering};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, NodeRecord, NodeRole, ProjectRecord, SearchHit,
    SearchNodesFilter, ThreadMode, ThreadSummary,
};
use rusqlite::params;
use tempfile::tempdir;

use crate::StorageHandle;

fn io_err() -> BistreError {
    BistreError::new(DiagnosticKey::StorageIoError)
}

fn open_temp_store(name: &str) -> BistreResult<(tempfile::TempDir, Arc<StorageHandle>)> {
    let dir = tempdir().map_err(|_| io_err())?;
    let store = StorageHandle::open_test_ephemeral(dir.path().join(name))?;
    Ok((dir, store))
}

fn seed_project_thread(
    store: &StorageHandle,
    proj_id: &str,
    proj_name: &str,
    title: &str,
) -> BistreResult<ThreadSummary> {
    store.save_project(ProjectRecord {
        id: proj_id.to_owned(),
        name: proj_name.to_owned(),
        folder_path: String::new(),
        instructions: String::new(),
        created_at_ms: 1_000,
    })?;
    store.create_thread(Some(proj_id.into()), title, ThreadMode::Act, None, None)
}

fn add_node(
    store: &StorageHandle,
    tid: &str,
    role: NodeRole,
    text: &str,
) -> BistreResult<NodeRecord> {
    store.append_node(tid.to_owned(), None, role, text.to_owned(), None)
}

fn first_hit(hits: &[SearchHit]) -> BistreResult<&SearchHit> {
    hits.first().ok_or_else(io_err)
}

#[test]
fn filtered_search_hydrates_title_and_workspace_and_filters_by_project_and_role() -> BistreResult<()>
{
    let (_dir, store) = open_temp_store("filtered_proj_role.db")?;
    let t_a = seed_project_thread(&store, "proj-a", "Alpha", "Design Notes")?;
    let t_b = seed_project_thread(&store, "proj-b", "Beta", "Release Plan")?;
    for (tid, role, text) in [
        (&t_a.id, NodeRole::User, "zephyr architecture draft"),
        (&t_a.id, NodeRole::Assistant, "zephyr architecture summary"),
        (&t_b.id, NodeRole::Assistant, "zephyr release checklist"),
    ] {
        add_node(&store, tid, role, text)?;
    }

    let proj_a_hits = store.search_nodes_filtered(
        "zephyr",
        None,
        10,
        &SearchNodesFilter {
            workspace_id: Some("proj-a".into()),
            ..Default::default()
        },
    )?;
    assert_eq!(proj_a_hits.len(), 2);
    assert!(
        proj_a_hits
            .iter()
            .all(|h| h.workspace_id == "proj-a" && h.thread_title == "Design Notes")
    );

    let proj_a_assistant = store.search_nodes_filtered(
        "zephyr",
        None,
        10,
        &SearchNodesFilter {
            workspace_id: Some("proj-a".into()),
            role: Some(NodeRole::Assistant),
            ..Default::default()
        },
    )?;
    assert_eq!(proj_a_assistant.len(), 1);
    let first_ast = first_hit(&proj_a_assistant)?;
    assert_eq!(first_ast.role, NodeRole::Assistant);
    assert_eq!(first_ast.thread_id, t_a.id);

    let proj_b_user = store.search_nodes_filtered(
        "zephyr",
        None,
        10,
        &SearchNodesFilter {
            workspace_id: Some("proj-b".into()),
            role: Some(NodeRole::User),
            ..Default::default()
        },
    )?;
    assert_eq!(proj_b_user.len(), 0);
    let legacy_hits = store.search_nodes("zephyr", Some(&t_b.id), 10)?;
    assert_eq!(first_hit(&legacy_hits)?.thread_title, "Release Plan");
    Ok(())
}

#[test]
fn filtered_search_applies_date_and_project_predicates_before_limit() -> BistreResult<()> {
    let dir = tempdir().map_err(|_| io_err())?;
    let db_path = dir.path().join("filtered_pre_limit.db");
    let store = StorageHandle::open_test_ephemeral(&db_path)?;
    let t_old = seed_project_thread(&store, "proj-old", "Archive", "Archive Thread")?;
    let t_new = seed_project_thread(&store, "proj-new", "Active", "Busy Thread")?;

    let old_node = add_node(
        &store,
        &t_old.id,
        NodeRole::Assistant,
        "quasar benchmark baseline",
    )?;
    for idx in 0..12 {
        add_node(
            &store,
            &t_new.id,
            NodeRole::Assistant,
            &format!("quasar benchmark iteration {idx} quasar"),
        )?;
    }
    let write_conn = rusqlite::Connection::open(&db_path).map_err(|_| io_err())?;
    write_conn
        .execute(
            "UPDATE nodes SET created_at_ms = ?1 WHERE id = ?2",
            params![1_000_000_i64, old_node.id],
        )
        .map_err(|_| io_err())?;

    let proj_only = store.search_nodes_filtered(
        "quasar",
        None,
        3,
        &SearchNodesFilter {
            workspace_id: Some("proj-old".into()),
            ..Default::default()
        },
    )?;
    assert_eq!(proj_only.len(), 1);
    let first_proj = first_hit(&proj_only)?;
    assert_eq!(first_proj.node_id, old_node.id);
    assert_eq!(first_proj.thread_title, "Archive Thread");

    let date_only = store.search_nodes_filtered(
        "quasar",
        None,
        3,
        &SearchNodesFilter {
            created_after_ms: Some(900_000),
            created_before_ms: Some(1_100_000),
            ..Default::default()
        },
    )?;
    assert_eq!(date_only.len(), 1);
    assert_eq!(first_hit(&date_only)?.node_id, old_node.id);
    Ok(())
}

#[test]
fn filtered_search_works_across_trigram_cjk_hybrid_and_short_scan_paths() -> BistreResult<()> {
    let (_dir, store) = open_temp_store("filtered_cjk_scan.db")?;
    let t_jp = seed_project_thread(&store, "proj-jp", "Tokyo", "設計メモ")?;
    let t_other = seed_project_thread(&store, "proj-other", "Other", "雑記")?;
    add_node(&store, &t_jp.id, NodeRole::User, "API設計ドキュメントとgo")?;
    add_node(
        &store,
        &t_other.id,
        NodeRole::Assistant,
        "API設計ドキュメントとgo",
    )?;

    let filter = SearchNodesFilter {
        workspace_id: Some("proj-jp".into()),
        role: Some(NodeRole::User),
        ..Default::default()
    };
    let tri_hits = store.search_nodes_filtered("ドキュメント", None, 10, &filter)?;
    assert_eq!(tri_hits.len(), 1);
    assert_eq!(first_hit(&tri_hits)?.thread_title, "設計メモ");

    let hybrid_hits = store.search_nodes_filtered("API設計", None, 10, &filter)?;
    assert_eq!(hybrid_hits.len(), 1);
    assert_eq!(first_hit(&hybrid_hits)?.workspace_id, "proj-jp");

    let short_hits = store.search_nodes_filtered("go", None, 10, &filter)?;
    assert_eq!(short_hits.len(), 1);
    let first_short = first_hit(&short_hits)?;
    assert_eq!(first_short.thread_id, t_jp.id);
    assert_ne!(first_short.thread_id, t_other.id);
    Ok(())
}

#[test]
fn search_nodes_handles_mixed_latin_and_cjk_queries() -> BistreResult<()> {
    let (_dir, store) = open_temp_store("search_cjk.db")?;
    let t = store.create_thread(None, "CJK", ThreadMode::Act, None, None)?;
    for content in [
        "日本語のrust解説とノート",
        "新しいAPI設計ガイド",
        "Greeting: hello世界!",
        "AI設計のまとめ",
    ] {
        add_node(&store, &t.id, NodeRole::User, content)?;
    }
    assert_eq!(store.search_nodes("rust 日本語", Some(&t.id), 10)?.len(), 1);
    assert_eq!(store.search_nodes("API設計", Some(&t.id), 10)?.len(), 1);
    assert_eq!(store.search_nodes("hello世界", Some(&t.id), 10)?.len(), 1);
    assert_eq!(store.search_nodes("AI設計", Some(&t.id), 10)?.len(), 1);
    assert_eq!(store.search_nodes("rust 設計", Some(&t.id), 10)?.len(), 0);
    Ok(())
}

#[test]
fn scoped_search_keeps_strict_and_hits_without_broadening_to_or() -> BistreResult<()> {
    let (_dir, store) = open_temp_store("scoped_and_no_or.db")?;
    let t = store.create_thread(None, "Scoped", ThreadMode::Act, None, None)?;
    let both = add_node(&store, &t.id, NodeRole::User, "cobalt lantern blueprint")?;
    add_node(&store, &t.id, NodeRole::User, "cobalt alloy note")?;
    let scope = crate::ScopedHistoryQuery {
        thread_id: &t.id,
        allow_cross_thread: false,
        workspace_root: None,
    };
    let hits = store.search_nodes_scoped("cobalt lantern", &scope, 10)?;
    assert_eq!(hits.len(), 1);
    assert_eq!(first_hit(&hits)?.node_id, both.id);
    let fallback = store.search_nodes_scoped("cobalt missingterm", &scope, 10)?;
    assert_eq!(fallback.len(), 2);
    Ok(())
}

#[test]
fn split_mixed_terms_separates_latin_and_cjk_script_boundaries() {
    assert_eq!(
        crate::search::split_mixed_terms("API設計"),
        vec!["API", "設計"]
    );
    assert_eq!(
        crate::search::split_mixed_terms("設計API"),
        vec!["設計", "API"]
    );
    assert_eq!(
        crate::search::split_mixed_terms("hello世界rust"),
        vec!["hello", "世界", "rust"]
    );
}

fn upsert_ws(store: &StorageHandle, id: &str, name: &str, root: &str, ts: i64) -> BistreResult<()> {
    let (id, name, root) = (id.to_owned(), name.to_owned(), root.to_owned());
    store.write(move |c| {
        crate::project_repo::upsert_workspace_on(c, &id, &name, Some(&root), "", ts)
    })
}

fn assert_scoped_fallback_bounds(
    store: &StorageHandle,
    t1_id: &str,
    t_priv_id: &str,
    t_mixed_priv_id: &str,
    t_beta_id: &str,
    t_no_ws_id: &str,
) -> BistreResult<()> {
    let cross = |tid: &str, root: Option<&str>| {
        let q = crate::ScopedHistoryQuery {
            thread_id: tid,
            allow_cross_thread: true,
            workspace_root: root,
        };
        store.search_nodes_scoped("alpha_token", &q, 20)
    };
    let hits = cross(t1_id, Some("/repo/alpha"))?;
    assert_eq!(hits.len(), 2);
    assert!(hits.iter().all(|h| {
        ![t_priv_id, t_mixed_priv_id, t_beta_id, t_no_ws_id].contains(&h.thread_id.as_str())
    }));

    let priv_hits = cross(t_priv_id, Some("/repo/alpha"))?;
    assert_eq!(priv_hits.len(), 3);
    assert!(priv_hits.iter().any(|h| h.thread_id == t_priv_id));
    assert!(priv_hits.iter().all(|h| h.thread_id != t_mixed_priv_id));

    let blank_hits = cross(t1_id, Some("   "))?;
    assert_eq!(blank_hits.len(), 4);
    assert!(
        blank_hits
            .iter()
            .all(|h| h.thread_id != t_priv_id && h.thread_id != t_mixed_priv_id)
    );
    Ok(())
}

#[test]
fn scoped_history_scan_fallback_enforces_workspace_and_privacy() -> BistreResult<()> {
    let (_dir, store) = open_temp_store("scoped_scan_fallback.db")?;
    upsert_ws(&store, "ws_alpha", "Alpha WS", "/repo/alpha", 1)?;
    upsert_ws(&store, "ws_beta", "Beta WS", "/repo/beta", 2)?;
    let mk = |ws: Option<&str>, title: &str, topic: Option<&str>| {
        store.create_thread(ws.map(str::to_owned), title, ThreadMode::Act, topic, None)
    };
    let t1 = mk(Some("ws_alpha"), "Work 1", None)?;
    let t2 = mk(Some("ws_alpha"), "Work 2", None)?;
    let t_priv = mk(Some("ws_alpha"), "Private", Some("private"))?;
    let t_mixed_priv = mk(Some("ws_alpha"), "Mixed Private", Some("Private"))?;
    let t_beta = mk(Some("ws_beta"), "Beta", None)?;
    let t_no_ws = mk(None, "No WS", None)?;
    for (tid, body) in [
        (&t1.id, "alpha_token unique_one"),
        (&t2.id, "alpha_token unique_two"),
        (&t_priv.id, "alpha_token secret_private_payload"),
        (&t_mixed_priv.id, "alpha_token mixed_private_payload"),
        (&t_beta.id, "alpha_token beta_ws_payload"),
        (&t_no_ws.id, "alpha_token no_ws_payload"),
    ] {
        add_node(&store, tid, NodeRole::Assistant, body)?;
    }

    // 1. Stale FTS fallback path
    store.fts_stale.store(true, Ordering::Release);
    assert_scoped_fallback_bounds(
        &store,
        &t1.id,
        &t_priv.id,
        &t_mixed_priv.id,
        &t_beta.id,
        &t_no_ws.id,
    )?;

    // 2. Corrupt FTS5 vtab fallback path (also persists search.fts_stale)
    store.fts_stale.store(false, Ordering::Release);
    store.write_tx(|tx| {
        tx.execute("DELETE FROM nodes_fts_data WHERE id = 1", [])
            .map_err(crate::map_sqlite_err)?;
        Ok(())
    })?;
    assert_scoped_fallback_bounds(
        &store,
        &t1.id,
        &t_priv.id,
        &t_mixed_priv.id,
        &t_beta.id,
        &t_no_ws.id,
    )?;
    assert!(store.fts_stale.load(Ordering::Acquire));
    assert_eq!(store.get_kv_meta("search.fts_stale")?.as_deref(), Some("1"));
    Ok(())
}
