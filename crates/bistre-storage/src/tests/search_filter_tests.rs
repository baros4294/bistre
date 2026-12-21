use std::sync::Arc;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, NodeRole, ProjectRecord, SearchNodesFilter,
    ThreadMode,
};
use rusqlite::params;
use tempfile::tempdir;

use crate::StorageHandle;

fn open_temp_store(name: &str) -> BistreResult<(tempfile::TempDir, Arc<StorageHandle>)> {
    let dir = tempdir().map_err(|_| BistreError::new(DiagnosticKey::StorageIoError))?;
    let store = StorageHandle::open_test_ephemeral(dir.path().join(name))?;
    Ok((dir, store))
}

fn make_project(id: &str, name: &str) -> ProjectRecord {
    ProjectRecord {
        id: id.to_owned(),
        name: name.to_owned(),
        folder_path: String::new(),
        instructions: String::new(),
        created_at_ms: 1_000,
    }
}

#[test]
fn filtered_search_hydrates_title_and_workspace_and_filters_by_project_and_role() -> BistreResult<()>
{
    let (_dir, store) = open_temp_store("filtered_proj_role.db")?;
    store.save_project(make_project("proj-a", "Alpha"))?;
    store.save_project(make_project("proj-b", "Beta"))?;
    let t_a = store.create_thread(
        Some("proj-a".into()),
        "Design Notes",
        ThreadMode::Act,
        None,
        None,
    )?;
    let t_b = store.create_thread(
        Some("proj-b".into()),
        "Release Plan",
        ThreadMode::Act,
        None,
        None,
    )?;
    for (tid, role, text) in [
        (&t_a.id, NodeRole::User, "zephyr architecture draft"),
        (&t_a.id, NodeRole::Assistant, "zephyr architecture summary"),
        (&t_b.id, NodeRole::Assistant, "zephyr release checklist"),
    ] {
        store.append_node(tid.clone(), None, role, text.to_owned(), None)?;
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
    let first_ast = proj_a_assistant
        .first()
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageIoError))?;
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
    let first_legacy = legacy_hits
        .first()
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageIoError))?;
    assert_eq!(first_legacy.thread_title, "Release Plan");
    Ok(())
}

#[test]
fn filtered_search_applies_date_and_project_predicates_before_limit() -> BistreResult<()> {
    let dir = tempdir().map_err(|_| BistreError::new(DiagnosticKey::StorageIoError))?;
    let db_path = dir.path().join("filtered_pre_limit.db");
    let store = StorageHandle::open_test_ephemeral(&db_path)?;
    store.save_project(make_project("proj-old", "Archive"))?;
    store.save_project(make_project("proj-new", "Active"))?;

    let t_old = store.create_thread(
        Some("proj-old".to_owned()),
        "Archive Thread",
        ThreadMode::Act,
        None,
        None,
    )?;
    let t_new = store.create_thread(
        Some("proj-new".to_owned()),
        "Busy Thread",
        ThreadMode::Act,
        None,
        None,
    )?;

    let old_node = store.append_node(
        t_old.id.clone(),
        None,
        NodeRole::Assistant,
        "quasar benchmark baseline".to_owned(),
        None,
    )?;
    for idx in 0..12 {
        store.append_node(
            t_new.id.clone(),
            None,
            NodeRole::Assistant,
            format!("quasar benchmark iteration {idx} quasar"),
            None,
        )?;
    }
    let write_conn = rusqlite::Connection::open(&db_path)
        .map_err(|_| BistreError::new(DiagnosticKey::StorageIoError))?;
    write_conn
        .execute(
            "UPDATE nodes SET created_at_ms = ?1 WHERE id = ?2",
            params![1_000_000_i64, old_node.id],
        )
        .map_err(|_| BistreError::new(DiagnosticKey::StorageIoError))?;

    let proj_only = store.search_nodes_filtered(
        "quasar",
        None,
        3,
        &SearchNodesFilter {
            workspace_id: Some("proj-old".to_owned()),
            ..Default::default()
        },
    )?;
    assert_eq!(proj_only.len(), 1);
    let first_proj = proj_only
        .first()
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageIoError))?;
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
    let first_date = date_only
        .first()
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageIoError))?;
    assert_eq!(first_date.node_id, old_node.id);
    Ok(())
}

#[test]
fn filtered_search_works_across_trigram_cjk_hybrid_and_short_scan_paths() -> BistreResult<()> {
    let (_dir, store) = open_temp_store("filtered_cjk_scan.db")?;
    store.save_project(make_project("proj-jp", "Tokyo"))?;
    store.save_project(make_project("proj-other", "Other"))?;

    let t_jp = store.create_thread(
        Some("proj-jp".to_owned()),
        "設計メモ",
        ThreadMode::Act,
        None,
        None,
    )?;
    let t_other = store.create_thread(
        Some("proj-other".to_owned()),
        "雑記",
        ThreadMode::Act,
        None,
        None,
    )?;

    store.append_node(
        t_jp.id.clone(),
        None,
        NodeRole::User,
        "API設計ドキュメントとgo".to_owned(),
        None,
    )?;
    store.append_node(
        t_other.id.clone(),
        None,
        NodeRole::Assistant,
        "API設計ドキュメントとgo".to_owned(),
        None,
    )?;

    let filter = SearchNodesFilter {
        workspace_id: Some("proj-jp".to_owned()),
        role: Some(NodeRole::User),
        ..Default::default()
    };
    let tri_hits = store.search_nodes_filtered("ドキュメント", None, 10, &filter)?;
    assert_eq!(tri_hits.len(), 1);
    let first_tri = tri_hits
        .first()
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageIoError))?;
    assert_eq!(first_tri.thread_title, "設計メモ");

    let hybrid_hits = store.search_nodes_filtered("API設計", None, 10, &filter)?;
    assert_eq!(hybrid_hits.len(), 1);
    let first_hybrid = hybrid_hits
        .first()
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageIoError))?;
    assert_eq!(first_hybrid.workspace_id, "proj-jp");

    let short_hits = store.search_nodes_filtered("go", None, 10, &filter)?;
    assert_eq!(short_hits.len(), 1);
    let first_short = short_hits
        .first()
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageIoError))?;
    assert_eq!(first_short.thread_id, t_jp.id);
    assert_ne!(first_short.thread_id, t_other.id);
    Ok(())
}
