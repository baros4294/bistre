use super::*;
use crate::attachments::store_attachment_bytes;
use bistre_protocol::ThreadMode;
use serde_json::Value;
use tempfile::tempdir;

type TestResult = Result<(), Box<dyn std::error::Error>>;

/// Every chat and its files survive a zip round trip, and a file changed inside the zip
/// stops the import before any chat is added.
#[test]
fn chats_their_files_round_trip_through_a_zip() -> TestResult {
    let src_dir = tempdir()?;
    let src = StorageHandle::open(src_dir.path().join("a.sqlite"))?;
    let att = store_attachment_bytes(
        src_dir.path(),
        "p.png".to_owned(),
        "image/png".to_owned(),
        b"png",
    )?;
    let t = src.create_thread(None, "Trip", ThreadMode::Act, None, None)?;
    src.append_node(
        t.id,
        None,
        NodeRole::User,
        "see".to_owned(),
        Some(serde_json::json!({ "attachments": [att] }).to_string()),
    )?;
    let zip_path = src_dir.path().join("chats.zip");
    assert_eq!(export_chats_zip(&src, src_dir.path(), &zip_path)?, 1);

    let dest_dir = tempdir()?;
    let dest = StorageHandle::open(dest_dir.path().join("b.sqlite"))?;
    assert_eq!(import_chats_zip(&dest, dest_dir.path(), &zip_path)?, 1);
    let blob = dest_dir.path().join(&att.blob_rel_path);
    assert_eq!(
        bistre_protocol::read_bounded_bytes(&blob, 16 * 1024 * 1024)?,
        b"png"
    );
    let imported = dest.list_threads(None)?;
    let [imported_thread] = imported.as_slice() else {
        return Err("expected 1 imported thread".into());
    };
    let files = chat_files::list(&dest, &imported_thread.id)?;
    assert_eq!(files.len(), 1);

    let bad = src_dir.path().join("bad.zip");
    let mut zip = bistre_platform::mini_zip::MiniZipWriter::new(std::fs::File::create(&bad)?);
    zip.start_file(CHATS_FILE, true)?;
    zip.write_all(crate::storage_files::export_all_threads_json(&src)?.as_bytes())?;
    zip.start_file(att.blob_rel_path.clone(), true)?;
    zip.write_all(b"changed")?;
    zip.finish()?;
    let fresh = StorageHandle::open(dest_dir.path().join("c.sqlite"))?;
    assert!(import_chats_zip(&fresh, dest_dir.path(), &bad).is_err());
    assert_eq!(fresh.list_threads(None)?, Vec::<ThreadSummary>::new());
    Ok(())
}

/// An assistant's opening message starts its new chats outside Write mode.
#[test]
fn an_opening_message_starts_the_assistants_new_chats() -> TestResult {
    let dir = tempdir()?;
    let s = StorageHandle::open(dir.path().join("g.sqlite"))?;
    let assistant = s
        .list_assistants()?
        .into_iter()
        .next()
        .ok_or("no assistant")?;
    s.set_kv_meta(
        format!("{GREETING_KEY_PREFIX}{}", assistant.id),
        "Hello there".to_owned(),
    )?;
    let chat = s.create_thread(None, "c", ThreadMode::Act, None, Some(&assistant.id))?;
    let opened = open_with_greeting(&s, chat)?;
    let nodes = s.list_nodes(&opened.id)?;
    let [first] = nodes.as_slice() else {
        return Err("expected 1 node".into());
    };
    assert_eq!(first.role, NodeRole::Assistant);
    let head = opened.active_head_node_id.as_deref();
    assert_eq!(head, Some(first.id.as_str()));
    Ok(())
}

#[test]
fn the_draft_prompt_follows_the_prompt_rules() {
    let breaks = crate::test_support::prompt_rule_breaks(DRAFT_MESSAGE_PROMPT);
    assert_eq!(breaks, Vec::<String>::new());
}

fn write_test_zip(path: &Path, chats_json: &str, blobs: &[(&str, &[u8])]) -> TestResult {
    let mut zip = bistre_platform::mini_zip::MiniZipWriter::new(std::fs::File::create(path)?);
    zip.start_file(CHATS_FILE, true)?;
    zip.write_all(chats_json.as_bytes())?;
    for (rel, bytes) in blobs {
        zip.start_file(*rel, true)?;
        zip.write_all(bytes)?;
    }
    zip.finish()?;
    Ok(())
}

#[test]
fn duplicate_zip_attachment_entries_succeed_valid_fail_before() -> TestResult {
    let src_dir = tempdir()?;
    let src = StorageHandle::open(src_dir.path().join("src.sqlite"))?;
    let att = store_attachment_bytes(
        src_dir.path(),
        "dup.png".to_owned(),
        "image/png".to_owned(),
        b"png-bytes",
    )?;
    let thread = src.create_thread(None, "Dup", ThreadMode::Act, None, None)?;
    src.append_node(
        thread.id,
        None,
        NodeRole::User,
        "see".to_owned(),
        Some(serde_json::json!({ "attachments": [att] }).to_string()),
    )?;
    let chats_json = crate::storage_files::export_all_threads_json(&src)?;

    let dup_ok = src_dir.path().join("dup_ok.zip");
    write_test_zip(
        &dup_ok,
        &chats_json,
        &[
            (&att.blob_rel_path, b"png-bytes"),
            (&att.blob_rel_path, b"png-bytes"),
        ],
    )?;
    let dest_ok_dir = tempdir()?;
    let dest_ok = StorageHandle::open(dest_ok_dir.path().join("ok.sqlite"))?;
    assert_eq!(import_chats_zip(&dest_ok, dest_ok_dir.path(), &dup_ok)?, 1);
    assert_eq!(
        bistre_protocol::read_bounded_bytes(
            &dest_ok_dir.path().join(&att.blob_rel_path),
            16 * 1024 * 1024
        )?,
        b"png-bytes"
    );
    assert_eq!(dest_ok.list_threads(None)?.len(), 1);

    let dup_bad = src_dir.path().join("dup_bad.zip");
    write_test_zip(
        &dup_bad,
        &chats_json,
        &[
            (&att.blob_rel_path, b"png-bytes"),
            (&att.blob_rel_path, b"corrupted"),
        ],
    )?;
    let dest_bad_dir = tempdir()?;
    let dest_bad = StorageHandle::open(dest_bad_dir.path().join("bad.sqlite"))?;
    assert!(import_chats_zip(&dest_bad, dest_bad_dir.path(), &dup_bad).is_err());
    assert_eq!(dest_bad.list_threads(None)?, Vec::<ThreadSummary>::new());
    assert_eq!(
        std::fs::symlink_metadata(dest_bad_dir.path().join(&att.blob_rel_path))
            .err()
            .map(|e| e.kind()),
        Some(std::io::ErrorKind::NotFound)
    );
    Ok(())
}

#[test]
fn promotion_failure_leaves_sqlite_unchanged_cleans_stage_dir() -> TestResult {
    let src_dir = tempdir()?;
    let src = StorageHandle::open(src_dir.path().join("src.sqlite"))?;
    let att = store_attachment_bytes(
        src_dir.path(),
        "fail.png".to_owned(),
        "image/png".to_owned(),
        b"payload",
    )?;
    let thread = src.create_thread(None, "PromoteFail", ThreadMode::Act, None, None)?;
    src.append_node(
        thread.id,
        None,
        NodeRole::User,
        "see".to_owned(),
        Some(serde_json::json!({ "attachments": [att] }).to_string()),
    )?;
    let zip_path = src_dir.path().join("chats.zip");
    assert_eq!(export_chats_zip(&src, src_dir.path(), &zip_path)?, 1);

    let dest_dir = tempdir()?;
    let dest = StorageHandle::open(dest_dir.path().join("dest.sqlite"))?;
    // Block `<data_dir>/attachments` with a regular file so promotion fails.
    bistre_protocol::atomic_write_bytes(&dest_dir.path().join("attachments"), b"blocker")?;
    let err = import_chats_zip(&dest, dest_dir.path(), &zip_path)
        .err()
        .ok_or("expected promotion error")?;
    assert_eq!(err.detail_code.as_deref(), Some("zip_promote"));
    assert_eq!(dest.list_threads(None)?, Vec::<ThreadSummary>::new());
    let leftover_stages: Vec<_> = std::fs::read_dir(dest_dir.path())?
        .flatten()
        .filter(|e| {
            e.file_name()
                .to_string_lossy()
                .starts_with(".bistre_import_stage_")
        })
        .collect();
    assert!(leftover_stages.is_empty());
    Ok(())
}

#[test]
fn sqlite_import_failure_rolls_back_only_newly_promoted_blobs() -> TestResult {
    let src_dir = tempdir()?;
    let src = StorageHandle::open(src_dir.path().join("src.sqlite"))?;
    let existing_att = store_attachment_bytes(
        src_dir.path(),
        "existing.png".to_owned(),
        "image/png".to_owned(),
        b"existing-blob",
    )?;
    let new_att = store_attachment_bytes(
        src_dir.path(),
        "new.png".to_owned(),
        "image/png".to_owned(),
        b"new-blob",
    )?;
    let thread = src.create_thread(None, "Rollback", ThreadMode::Act, None, None)?;
    src.append_node(
        thread.id,
        None,
        NodeRole::User,
        "both".to_owned(),
        Some(serde_json::json!({ "attachments": [existing_att, new_att] }).to_string()),
    )?;
    let mut archive: Value =
        serde_json::from_str(&crate::storage_files::export_all_threads_json(&src)?)?;
    if let Some(obj) = archive.as_object_mut() {
        obj.insert("format_version".to_owned(), serde_json::json!(999));
    }
    let zip_path = src_dir.path().join("bad_version.zip");
    write_test_zip(
        &zip_path,
        &archive.to_string(),
        &[
            (&existing_att.blob_rel_path, b"existing-blob"),
            (&new_att.blob_rel_path, b"new-blob"),
        ],
    )?;

    let dest_dir = tempdir()?;
    let dest = StorageHandle::open(dest_dir.path().join("dest.sqlite"))?;
    store_attachment_bytes(
        dest_dir.path(),
        "existing.png".to_owned(),
        "image/png".to_owned(),
        b"existing-blob",
    )?;

    assert!(import_chats_zip(&dest, dest_dir.path(), &zip_path).is_err());
    assert_eq!(dest.list_threads(None)?, Vec::<ThreadSummary>::new());
    assert_eq!(
        bistre_protocol::read_bounded_bytes(
            &dest_dir.path().join(&existing_att.blob_rel_path),
            16 * 1024 * 1024
        )?,
        b"existing-blob"
    );
    assert_eq!(
        std::fs::symlink_metadata(dest_dir.path().join(&new_att.blob_rel_path))
            .err()
            .map(|e| e.kind()),
        Some(std::io::ErrorKind::NotFound)
    );
    Ok(())
}

#[test]
fn cyclic_dag_sqlite_commit_failure_rolls_back_only_newly() -> TestResult {
    let src_dir = tempdir()?;
    let existing_att = store_attachment_bytes(
        src_dir.path(),
        "existing.png".to_owned(),
        "image/png".to_owned(),
        b"existing-blob",
    )?;
    let new_att = store_attachment_bytes(
        src_dir.path(),
        "new.png".to_owned(),
        "image/png".to_owned(),
        b"new-blob",
    )?;
    let cyclic_json = serde_json::json!({
        "format_version": 2,
        "exported_at_ms": 1,
        "threads": [{
            "title": "Cyclic",
            "mode": "act",
            "nodes": [
                {
                    "id": "a",
                    "parent_id": "b",
                    "role": "user",
                    "content": "1",
                    "provider_meta_json": serde_json::json!({
                        "attachments": [existing_att, new_att]
                    }).to_string()
                },
                {
                    "id": "b",
                    "parent_id": "a",
                    "role": "assistant",
                    "content": "2"
                }
            ]
        }]
    })
    .to_string();
    let zip_path = src_dir.path().join("cyclic.zip");
    write_test_zip(
        &zip_path,
        &cyclic_json,
        &[
            (&existing_att.blob_rel_path, b"existing-blob"),
            (&new_att.blob_rel_path, b"new-blob"),
        ],
    )?;

    let dest_dir = tempdir()?;
    let dest = StorageHandle::open(dest_dir.path().join("dest.sqlite"))?;
    store_attachment_bytes(
        dest_dir.path(),
        "existing.png".to_owned(),
        "image/png".to_owned(),
        b"existing-blob",
    )?;

    assert!(import_chats_zip(&dest, dest_dir.path(), &zip_path).is_err());
    assert_eq!(dest.list_threads(None)?, Vec::<ThreadSummary>::new());
    assert_eq!(
        bistre_protocol::read_bounded_bytes(
            &dest_dir.path().join(&existing_att.blob_rel_path),
            16 * 1024 * 1024
        )?,
        b"existing-blob"
    );
    assert_eq!(
        std::fs::symlink_metadata(dest_dir.path().join(&new_att.blob_rel_path))
            .err()
            .map(|e| e.kind()),
        Some(std::io::ErrorKind::NotFound)
    );
    Ok(())
}

#[test]
fn imported_attachments_dir_blobs_use_private_permissions() -> TestResult {
    let src_dir = tempdir()?;
    let src = StorageHandle::open(src_dir.path().join("src.sqlite"))?;
    let att = store_attachment_bytes(
        src_dir.path(),
        "priv.png".to_owned(),
        "image/png".to_owned(),
        b"secret-bytes",
    )?;
    let thread = src.create_thread(None, "Private", ThreadMode::Act, None, None)?;
    src.append_node(
        thread.id,
        None,
        NodeRole::User,
        "see".to_owned(),
        Some(serde_json::json!({ "attachments": [att] }).to_string()),
    )?;
    let zip_path = src_dir.path().join("priv.zip");
    assert_eq!(export_chats_zip(&src, src_dir.path(), &zip_path)?, 1);

    let dest_dir = tempdir()?;
    let dest = StorageHandle::open(dest_dir.path().join("dest.sqlite"))?;
    assert_eq!(import_chats_zip(&dest, dest_dir.path(), &zip_path)?, 1);
    let att_dir = dest_dir.path().join("attachments");
    let blob_path = dest_dir.path().join(&att.blob_rel_path);
    assert_eq!(
        bistre_protocol::read_bounded_bytes(&blob_path, 16 * 1024 * 1024)?,
        b"secret-bytes"
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        let dir_mode = std::fs::metadata(&att_dir)?.permissions().mode() & 0o777;
        let blob_mode = std::fs::metadata(&blob_path)?.permissions().mode() & 0o777;
        assert_eq!(dir_mode, 0o700);
        assert_eq!(blob_mode, 0o600);
    }
    #[cfg(not(unix))]
    {
        assert!(std::fs::metadata(&att_dir)?.is_dir());
    }
    Ok(())
}
