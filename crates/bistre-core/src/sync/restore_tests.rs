//! Two-phase transactional multi-store sync restore, attachment SHA-256 verification,
//! MCP secret round-trip, and local sync identity preservation tests.

use std::io::{Cursor, Read as _, Write as _};

use bistre_crypto::{LocalSecretVault, VaultKey, sha256_hex};
use bistre_protocol::{
    DiagnosticKey, ProviderDialect, ThreadMode, atomic_write_bytes_private, ensure_private_dir,
};
use bistre_storage::StorageHandle;

use crate::InProcessEngine;
use crate::sync::archive::{package_sync_archive, unpack_sync_archive};

type TestResult = Result<(), Box<dyn std::error::Error>>;

type TestStore = (
    tempfile::TempDir,
    std::sync::Arc<StorageHandle>,
    LocalSecretVault,
);

fn open_store(with_key: bool) -> Result<TestStore, Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let key = with_key.then(VaultKey::generate).transpose()?;
    let vault = LocalSecretVault::open(dir.path(), key)?;
    Ok((dir, storage, vault))
}

fn seed_provider(
    storage: &StorageHandle,
    vault: &LocalSecretVault,
    name: &str,
    secret: &[u8],
) -> Result<String, Box<dyn std::error::Error>> {
    let prov = storage.create_provider(
        name,
        ProviderDialect::CustomOpenAi,
        "https://example.invalid/v1",
        "test-chat-model",
        "",
        "",
    )?;
    vault.put(&InProcessEngine::vault_key(&prov.id), secret)?;
    Ok(prov.id)
}

fn thread_titles(storage: &StorageHandle) -> Result<Vec<String>, Box<dyn std::error::Error>> {
    Ok(storage
        .list_threads(None)?
        .into_iter()
        .map(|t| t.title)
        .collect())
}

fn rewrite_zip_entry(
    archive_bytes: &[u8],
    target_name: &str,
    replacement: &[u8],
) -> Result<Vec<u8>, Box<dyn std::error::Error>> {
    let mut src = zip::ZipArchive::new(Cursor::new(archive_bytes))?;
    let mut out = Cursor::new(Vec::new());
    let mut dst = zip::ZipWriter::new(&mut out);
    let opts = zip::write::SimpleFileOptions::default()
        .compression_method(zip::CompressionMethod::Deflated);
    for idx in 0..src.len() {
        let mut entry = src.by_index(idx)?;
        let name = entry.name()?.into_owned();
        let mut data = Vec::new();
        entry.read_to_end(&mut data)?;
        dst.start_file(&name, opts)?;
        dst.write_all(if name == target_name {
            replacement
        } else {
            &data
        })?;
    }
    dst.finish()?;
    Ok(out.into_inner())
}

#[test]
fn tampered_attachment_fails_staging_cleanly() -> TestResult {
    let (dir_a, storage_a, vault_a) = open_store(true)?;
    let (dir_b, storage_b, vault_b) = open_store(true)?;
    let thread_a = storage_a.create_thread(None, "Remote Thread", ThreadMode::Act, None, None)?;
    let good_bytes = b"authentic attachment payload";
    let expected_sha = sha256_hex(good_bytes);
    ensure_private_dir(&dir_a.path().join("attachments"))?;
    atomic_write_bytes_private(&dir_a.path().join("attachments/verified.bin"), good_bytes)?;
    storage_a.append_node(
        thread_a.id,
        None,
        bistre_protocol::NodeRole::User,
        "attachment".to_owned(),
        Some(format!(
            r#"{{"attachments":[{{"id":"a1","name":"verified.bin","mime_type":"application/octet-stream","size_bytes":{},"blake3_hex":"{expected_sha}","blob_rel_path":"attachments/verified.bin","extracted_text":null,"inline_text":false}}]}}"#,
            good_bytes.len()
        )),
    )?;
    let (archive, _) = package_sync_archive(dir_a.path(), &storage_a, &vault_a, false, 1_000)?;
    let tampered = rewrite_zip_entry(
        &archive,
        "attachments/verified.bin",
        b"tampered attachment payload!!",
    )?;

    storage_b.create_thread(None, "Local Untouched", ThreadMode::Act, None, None)?;
    storage_b.set_kv_meta(
        "sync.snapshot_config_v1".to_owned(),
        r#"{"device_id":"device-b-local"}"#.to_owned(),
    )?;
    ensure_private_dir(&dir_b.path().join("attachments"))?;
    atomic_write_bytes_private(
        &dir_b.path().join("attachments/verified.bin"),
        b"local-original",
    )?;
    vault_b.put("provider:local", b"sk-local-keep")?;

    let Err(err) = unpack_sync_archive(
        dir_b.path(),
        &storage_b,
        &vault_b,
        &tampered,
        false,
        &[(
            "sync.snapshot_config_v1",
            r#"{"device_id":"device-b-local","last_synced_revision":1}"#,
        )],
    ) else {
        return Err("tampered attachment must fail SHA-256 verification".into());
    };
    assert_eq!(err.key, DiagnosticKey::SyncFailed);
    assert_eq!(err.detail_code.as_deref(), Some("sync_att_sha256_mismatch"));

    // Live DB, attachments, vault, and local sync identity remain completely untouched.
    assert_eq!(thread_titles(&storage_b)?, vec!["Local Untouched"]);
    assert_eq!(
        std::fs::read(dir_b.path().join("attachments/verified.bin"))?,
        b"local-original"
    );
    assert_eq!(
        vault_b.get("provider:local")?.as_deref().map(Vec::as_slice),
        Some(b"sk-local-keep".as_slice())
    );
    assert_eq!(
        storage_b.get_kv_meta("sync.snapshot_config_v1")?.as_deref(),
        Some(r#"{"device_id":"device-b-local"}"#)
    );
    let stage_leftovers: Vec<_> = std::fs::read_dir(dir_b.path())?
        .flatten()
        .filter(|e| {
            let n = e.file_name().to_string_lossy().into_owned();
            n.contains("sync-att-stage") || n.contains("sync-pull.sqlite3")
        })
        .collect();
    assert!(stage_leftovers.is_empty());
    storage_a.shutdown()?;
    storage_b.shutdown()?;
    Ok(())
}

#[cfg(not(windows))]
#[test]
fn unavailable_vault_preserves_sync_identity() -> TestResult {
    let (dir_a, storage_a, vault_a) = open_store(true)?;
    let (dir_b, storage_b, vault_b) = open_store(false)?;
    storage_a.create_thread(None, "Remote Thread", ThreadMode::Act, None, None)?;
    seed_provider(&storage_a, &vault_a, "Remote Prov", b"sk-remote-999")?;
    let (archive, _) = package_sync_archive(dir_a.path(), &storage_a, &vault_a, true, 1_000)?;

    storage_b.create_thread(None, "Local Thread", ThreadMode::Act, None, None)?;
    storage_b.set_kv_meta(
        "sync.snapshot_config_v1".to_owned(),
        r#"{"device_id":"local-device-id"}"#.to_owned(),
    )?;

    let Err(err) = unpack_sync_archive(
        dir_b.path(),
        &storage_b,
        &vault_b,
        &archive,
        true,
        &[(
            "sync.snapshot_config_v1",
            r#"{"device_id":"local-device-id"}"#,
        )],
    ) else {
        return Err("unavailable vault must fail before swapping live DB".into());
    };
    assert_eq!(err.key, DiagnosticKey::CryptoVaultUnavailable);
    assert_eq!(thread_titles(&storage_b)?, vec!["Local Thread"]);
    assert_eq!(
        storage_b.get_kv_meta("sync.snapshot_config_v1")?.as_deref(),
        Some(r#"{"device_id":"local-device-id"}"#)
    );
    storage_a.shutdown()?;
    storage_b.shutdown()?;
    Ok(())
}

#[test]
fn sync_round_trip_preserves_mcp_secrets() -> TestResult {
    let (dir_a, storage_a, vault_a) = open_store(true)?;
    let (dir_b, storage_b, vault_b) = open_store(true)?;
    storage_a.create_thread(None, "Synced With MCP", ThreadMode::Act, None, None)?;
    let prov_id = seed_provider(&storage_a, &vault_a, "Synced Prov", b"sk-prov-123")?;
    vault_a.put("mcp_env:srv1:GITHUB_TOKEN", b"ghp-secret")?;
    vault_a.put("mcp_bearer:srv2", b"bearer-secret")?;
    vault_a.put("mcp_oauth:srv3", br#"{"access_token":"oa-secret"}"#)?;

    let (archive, _) = package_sync_archive(dir_a.path(), &storage_a, &vault_a, true, 1_000)?;
    let local_cfg = r#"{"device_id":"device-b-preserved","last_synced_revision":7}"#;
    let report = unpack_sync_archive(
        dir_b.path(),
        &storage_b,
        &vault_b,
        &archive,
        true,
        &[("sync.snapshot_config_v1", local_cfg)],
    )?;
    assert_eq!(report.restored_providers, 1);
    assert_eq!(
        storage_b.get_kv_meta("sync.snapshot_config_v1")?.as_deref(),
        Some(local_cfg)
    );
    let prov_key = InProcessEngine::vault_key(&prov_id);
    for (key, expected) in [
        (prov_key.as_str(), b"sk-prov-123".as_slice()),
        ("mcp_env:srv1:GITHUB_TOKEN", b"ghp-secret".as_slice()),
        ("mcp_bearer:srv2", b"bearer-secret".as_slice()),
        (
            "mcp_oauth:srv3",
            br#"{"access_token":"oa-secret"}"#.as_slice(),
        ),
    ] {
        assert_eq!(
            vault_b.get(key)?.as_deref().map(Vec::as_slice),
            Some(expected)
        );
    }
    storage_a.shutdown()?;
    storage_b.shutdown()?;
    Ok(())
}

#[test]
fn sync_unpack_accepts_legacy_bundle() -> TestResult {
    let (dir_a, storage_a, vault_a) = open_store(true)?;
    let (dir_b, storage_b, vault_b) = open_store(true)?;
    let prov_id = seed_provider(&storage_a, &vault_a, "Legacy Prov", b"sk-prov-123")?;
    let (archive, _) = package_sync_archive(dir_a.path(), &storage_a, &vault_a, true, 1_000)?;
    let legacy_json = format!(
        r#"{{"format_version":1,"secrets":[{{"provider_id":"{prov_id}","api_keys_text":"sk-legacy"}}]}}"#
    );
    let legacy_archive = rewrite_zip_entry(&archive, "providers.json", legacy_json.as_bytes())?;

    let local_cfg = r#"{"device_id":"device-b-preserved","last_synced_revision":7}"#;
    let legacy_report = unpack_sync_archive(
        dir_b.path(),
        &storage_b,
        &vault_b,
        &legacy_archive,
        true,
        &[("sync.snapshot_config_v1", local_cfg)],
    )?;
    assert_eq!(legacy_report.restored_providers, 1);
    assert_eq!(
        vault_b
            .get(&InProcessEngine::vault_key(&prov_id))?
            .as_deref()
            .map(Vec::as_slice),
        Some(b"sk-legacy".as_slice())
    );
    storage_a.shutdown()?;
    storage_b.shutdown()?;
    Ok(())
}
