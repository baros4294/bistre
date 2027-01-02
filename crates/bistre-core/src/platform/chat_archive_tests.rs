use super::*;
use crate::attachments::store_attachment_bytes;
use bistre_protocol::DiagnosticKey;
use tempfile::tempdir;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn exp_wire_fmt_one_pass_blob_dedup() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let att_a = store_attachment_bytes(
        dir.path(),
        "a.png".to_owned(),
        "image/png".to_owned(),
        b"alpha",
    )?;
    let att_b = store_attachment_bytes(
        dir.path(),
        "b.png".to_owned(),
        "image/png".to_owned(),
        b"beta",
    )?;
    let t1 = storage.create_thread(None, "First", ThreadMode::Act, None, None)?;
    storage.append_node(
        t1.id.clone(),
        None,
        NodeRole::User,
        "one".to_owned(),
        Some(serde_json::json!({ "attachments": [att_a, att_b] }).to_string()),
    )?;
    storage.append_node(
        t1.id,
        None,
        NodeRole::User,
        "two".to_owned(),
        Some(serde_json::json!({ "attachments": [att_a] }).to_string()),
    )?;
    let t2 = storage.create_thread(None, "Second", ThreadMode::Plan, None, None)?;
    storage.append_node(t2.id, None, NodeRole::User, "plain".to_owned(), None)?;

    let exported = export_all_threads_with_blobs(&storage)?;
    assert_eq!(
        exported.attachment_rel_paths,
        vec![att_a.blob_rel_path.clone(), att_b.blob_rel_path.clone()]
    );
    let parsed: serde_json::Value = serde_json::from_str(&exported.json)?;
    assert_eq!(
        parsed
            .get("format_version")
            .and_then(serde_json::Value::as_u64),
        Some(1)
    );
    assert!(
        parsed
            .get("exported_at_ms")
            .and_then(serde_json::Value::as_i64)
            .is_some()
    );
    let plain_node = parsed
        .pointer("/threads")
        .and_then(serde_json::Value::as_array)
        .and_then(|arr| {
            arr.iter()
                .find(|t| t.get("title").and_then(serde_json::Value::as_str) == Some("Second"))
        })
        .and_then(|t| t.pointer("/nodes/0"))
        .ok_or("missing Second node")?;
    assert_eq!(plain_node.get("parent_id"), Some(&serde_json::Value::Null));
    assert!(plain_node.get("provider_meta_json").is_none());
    Ok(())
}

#[test]
fn imp_ok_v1_bundle_rej_legacy() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;

    let v1_bundle = serde_json::json!({
        "format_version": 1,
        "exported_at_ms": 100,
        "threads": [{
            "title": "FromV1",
            "mode": "act",
            "nodes": [{ "id": "n1", "parent_id": null, "role": "user", "content": "hi" }]
        }]
    })
    .to_string();
    assert_eq!(import_threads_json(&storage, &v1_bundle)?, 1);

    let legacy_single = serde_json::json!({
        "title": "Single",
        "mode": "plan",
        "nodes": [{ "id": "n2", "role": "user", "content": "solo" }]
    })
    .to_string();
    assert!(import_threads_json(&storage, &legacy_single).is_err());

    let legacy_pair = serde_json::json!({
        "thread": { "title": "Legacy", "mode": "act", "topic": "notes" },
        "nodes": [{ "id": "n3", "parent_id": null, "role": "assistant", "content": "ok" }]
    })
    .to_string();
    assert!(import_threads_json(&storage, &legacy_pair).is_err());

    let titles: Vec<String> = storage
        .list_threads(None)?
        .into_iter()
        .map(|t| t.title)
        .collect();
    assert_eq!(titles, vec!["FromV1".to_owned()]);
    Ok(())
}

#[test]
fn prepare_chat_imp_keeps_ver_cnt() -> TestResult {
    let v0 = r#"{"format_version":0,"exported_at_ms":1,"threads":[]}"#;
    let err_v0 = prepare_chat_import(v0, None)
        .err()
        .ok_or("expected v0 error")?;
    assert_eq!(
        err_v0.detail_code.as_deref(),
        Some("import_unsupported_version:v0")
    );

    let v9 = r#"{"format_version":9,"exported_at_ms":1,"threads":[]}"#;
    let err_v9 = prepare_chat_import(v9, None)
        .err()
        .ok_or("expected v9 error")?;
    assert_eq!(
        err_v9.detail_code.as_deref(),
        Some("import_unsupported_version:v9")
    );

    let too_many_threads: Vec<serde_json::Value> = (0..=MAX_IMPORT_THREADS)
        .map(|i| serde_json::json!({ "title": format!("T{i}"), "mode": "act", "nodes": [] }))
        .collect();
    let thread_cap_json = serde_json::json!({
        "format_version": 1,
        "exported_at_ms": 1,
        "threads": too_many_threads
    })
    .to_string();
    let err_threads = prepare_chat_import(&thread_cap_json, None)
        .err()
        .ok_or("expected thread cap error")?;
    assert_eq!(
        err_threads.detail_code.as_deref(),
        Some("import_thread_cap_exceeded")
    );

    let too_many_nodes: Vec<serde_json::Value> = (0..=MAX_IMPORT_NODES_PER_THREAD)
        .map(|i| {
            serde_json::json!({
                "id": format!("n{i}"),
                "parent_id": null,
                "role": "user",
                "content": "x"
            })
        })
        .collect();
    let node_cap_json = serde_json::json!({
        "format_version": 1,
        "exported_at_ms": 1,
        "threads": [{
            "title": "Big",
            "mode": "act",
            "nodes": too_many_nodes
        }]
    })
    .to_string();
    let err_nodes = prepare_chat_import(&node_cap_json, None)
        .err()
        .ok_or("expected node cap error")?;
    assert_eq!(
        err_nodes.detail_code.as_deref(),
        Some("import_node_cap_exceeded")
    );
    Ok(())
}

#[test]
fn prepare_chat_imp_get_valid_blobs() -> TestResult {
    let dir = tempdir()?;
    let valid_json = serde_json::json!({
        "format_version": 1,
        "exported_at_ms": 1,
        "threads": [{
            "title": "Files",
            "mode": "act",
            "nodes": [{
                "id": "n1",
                "parent_id": null,
                "role": "user",
                "content": "see",
                "provider_meta_json": serde_json::json!({
                    "attachments": [
                        { "blob_rel_path": "attachments/abcd.png" },
                        { "blob_rel_path": "attachments\\ef01.txt" }
                    ]
                }).to_string()
            }]
        }]
    })
    .to_string();
    let prepared = prepare_chat_import(&valid_json, Some(dir.path()))?;
    assert!(prepared.referenced_blobs.contains("attachments/abcd.png"));
    assert!(prepared.referenced_blobs.contains("attachments/ef01.txt"));
    assert_eq!(prepared.referenced_blobs.len(), 2);

    for bad_path in [
        "../secret.bin",
        r"\\server\share\a.png",
        "attachments/a/b.png",
        "attachments/CON",
    ] {
        let bad_json = serde_json::json!({
            "format_version": 1,
            "exported_at_ms": 1,
            "threads": [{
                "title": "Bad",
                "mode": "act",
                "nodes": [{
                    "id": "n1",
                    "role": "user",
                    "content": "x",
                    "provider_meta_json": serde_json::json!({
                        "attachments": [{ "blob_rel_path": bad_path }]
                    }).to_string()
                }]
            }]
        })
        .to_string();
        let err = prepare_chat_import(&bad_json, Some(dir.path()))
            .err()
            .ok_or("expected path denial")?;
        assert_eq!(err.key, DiagnosticKey::ToolPathDenied);
        assert_eq!(
            err.detail_code.as_deref(),
            Some("import_attachment_path_denied")
        );
    }

    for bad_meta in [
        r#"{"attachments":[{}]}"#,
        r#"{"attachments":[{"blob_rel_path":null}]}"#,
        r#"{"attachments":[{"blob_rel_path":123}]}"#,
        r#"{"attachments":[null]}"#,
        r#"{"attachments":["attachments/abcd.png"]}"#,
    ] {
        let bad_json = serde_json::json!({
            "format_version": 1,
            "exported_at_ms": 1,
            "threads": [{
                "title": "BadMeta",
                "mode": "act",
                "nodes": [{
                    "id": "n1",
                    "role": "user",
                    "content": "x",
                    "provider_meta_json": bad_meta
                }]
            }]
        })
        .to_string();
        let err = prepare_chat_import(&bad_json, Some(dir.path()))
            .err()
            .ok_or("expected malformed attachment metadata denial")?;
        assert_eq!(err.key, DiagnosticKey::ToolPathDenied);
        assert_eq!(
            err.detail_code.as_deref(),
            Some("import_attachment_path_denied")
        );
    }
    Ok(())
}
