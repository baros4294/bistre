use super::*;
use bistre_protocol::{NodeRole, ThreadMode};
use bistre_storage::StorageHandle;

/// Cleaning never deletes an update that is staged to install; it removes only
/// unfinished downloads and slots for versions already installed.
#[test]
fn cleaning_keeps_a_staged_update() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let staged = dir.path().join("ota_staging").join("999.0.0");
    std::fs::create_dir_all(&staged)?;
    bistre_protocol::atomic_write_bytes(&staged.join("payload.bin"), b"signed payload")?;
    bistre_protocol::atomic_write_bytes(&staged.join("payload.bin.partial"), b"half")?;
    let old = dir.path().join("ota_staging").join("0.0.1");
    std::fs::create_dir_all(&old)?;
    bistre_protocol::atomic_write_bytes(&old.join("payload.bin"), b"installed long ago")?;
    clean_unused_storage_files(dir.path(), &storage)?;
    let exists = |p: &Path| std::fs::symlink_metadata(p).is_ok();
    assert!(exists(&staged.join("payload.bin")), "staged update stays");
    assert!(
        exists(&staged.join("payload.bin.partial")),
        "fresh partial stays"
    );
    assert!(!exists(&old.join("payload.bin")), "installed slot goes");
    crate::platform::storage_gc::clean_unused_storage_files_at(
        dir.path(),
        &storage,
        std::time::SystemTime::now(),
        std::time::Duration::ZERO,
    )?;
    assert!(exists(&staged.join("payload.bin")));
    assert!(!exists(&staged.join("payload.bin.partial")));
    Ok(())
}

#[test]
fn live_sqlite_db_is_never_deletable() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    for (name, body) in [
        ("bistre.sqlite", b"sqlite".as_slice()),
        ("bistre.sqlite-wal", b"wal"),
        ("bistre.sqlite-shm", b"shm"),
        ("vault.bin", b"secret"),
        ("cache.tmp", b"temp"),
    ] {
        bistre_protocol::atomic_write_bytes(&dir.path().join(name), body)?;
    }

    let files = list_storage_files(dir.path());
    for protected in [
        "bistre.sqlite",
        "bistre.sqlite-wal",
        "bistre.sqlite-shm",
        "vault.bin",
    ] {
        let entry = files
            .iter()
            .find(|f| f.rel_path == protected)
            .ok_or("missing")?;
        assert!(!entry.deletable, "{protected} must NOT be deletable");
        assert!(delete_storage_file(dir.path(), protected).is_err());
    }
    let tmp = files
        .iter()
        .find(|f| f.rel_path == "cache.tmp")
        .ok_or("missing tmp")?;
    assert!(tmp.deletable);
    assert_eq!(tmp.category, StorageFileCategory::Cache);
    Ok(())
}

#[test]
fn categorize_rel_path_maps_all_storage_categories() {
    let cases = [
        ("bistre.sqlite", StorageFileCategory::Database),
        ("bistre.db-wal", StorageFileCategory::Database),
        ("vault.bin", StorageFileCategory::Database),
        ("bistre_vault.json", StorageFileCategory::Database),
        ("attachments/spec.pdf", StorageFileCategory::Attachments),
        ("media/photo.png", StorageFileCategory::Media),
        ("updates/bistre-2.0.pkg", StorageFileCategory::Updates),
        (
            "ota_staging/2.0.0/payload.bin",
            StorageFileCategory::Updates,
        ),
        ("cache/models.json", StorageFileCategory::Cache),
        ("tmp_work/scratch.bin", StorageFileCategory::Cache),
        ("download.tmp", StorageFileCategory::Cache),
        ("notes/export.txt", StorageFileCategory::Other),
    ];
    for (rel_path, expected) in cases {
        assert_eq!(categorize_rel_path(rel_path), expected, "path={rel_path}");
    }
}

#[test]
fn export_import_preserves_sanitized_metadata() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let thread = storage.create_thread(None, "Meta", ThreadMode::Act, None, None)?;
    let meta = serde_json::json!({
        "thinking_text": "step 1",
        "signature": "opaque_sig_must_not_export",
        "encrypted_content": "enc_must_not_export",
        "input_tokens": 42,
        "tool_calls": [{ "call_id": "c1", "name": "read", "arguments_json": "{}", "thought_signature": "call_sig_must_not_export" }]
    })
    .to_string();
    storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::Assistant,
        "Answer".to_owned(),
        Some(meta),
    )?;
    let exported = export_all_threads_json(&storage)?;
    assert!(exported.contains("thinking_text"));
    assert!(!exported.contains("opaque_sig_must_not_export"));
    assert!(!exported.contains("enc_must_not_export"));
    assert!(!exported.contains("call_sig_must_not_export"), "{exported}");
    assert!(exported.contains("call_id"), "the call itself stays");

    let imported_count = import_threads_json(&storage, &exported)?;
    assert_eq!(imported_count, 1);
    let all = storage.list_threads(None)?;
    let imported = all
        .iter()
        .find(|t| t.id != thread.id)
        .ok_or("no imported")?;
    let nodes = storage.list_nodes(&imported.id)?;
    let first = nodes.first().and_then(|n| n.provider_meta_json.as_deref());
    assert!(first.unwrap_or("").contains("thinking_text"));
    Ok(())
}

fn engine_storage()
-> Result<(tempfile::TempDir, std::sync::Arc<StorageHandle>), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("s.sqlite"))?;
    Ok((dir, storage))
}

/// An imported settings file can never loosen trust or the spending limit unless the
/// user confirms, and unknown fields are refused.
#[test]
fn settings_import_never_loosens_safety_without_confirmation()
-> Result<(), Box<dyn std::error::Error>> {
    use bistre_protocol::TrustPreset as P;
    let (_dir, storage) = engine_storage()?;
    let mut current = storage.load_settings()?;
    current.trust_preset = P::Strict;
    current.wallet_daily_ceiling_micros =
        Some(bistre_protocol::MoneyMicros::from_micros(1_000_000));
    storage.save_settings(current.clone())?;

    let v2 = |s: &bistre_protocol::AppSettings| {
        serde_json::json!({ "version": 2, "settings": s }).to_string()
    };

    let mut looser = current.clone();
    looser.trust_preset = P::UnchainedSandbox;
    let raw = v2(&looser);
    let res = import_settings_json(&storage, &raw, false);
    assert_eq!(
        res.err().map(|e| e.key),
        Some(bistre_protocol::DiagnosticKey::ImportLoosensSafety)
    );
    assert_eq!(storage.load_settings()?.trust_preset, P::Strict);

    let mut uncapped = current.clone();
    uncapped.wallet_daily_ceiling_micros = None;
    let raw_uncapped = v2(&uncapped);
    assert!(import_settings_json(&storage, &raw_uncapped, false).is_err());

    let mut stricter = current.clone();
    stricter.trust_preset = P::Off;
    assert!(import_settings_json(&storage, &v2(&stricter), false).is_ok());

    assert!(import_settings_json(&storage, &raw, true).is_ok());
    assert_eq!(storage.load_settings()?.trust_preset, P::UnchainedSandbox);

    let unsupported = serde_json::json!({ "version": 99, "settings": &current });
    let res = import_settings_json(&storage, &unsupported.to_string(), true);
    let code = res.err().and_then(|e| e.detail_code);
    assert_eq!(code.as_deref(), Some("import_unsupported_version"));
    Ok(())
}
