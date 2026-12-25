//! Seeded deterministic ZIP fuzz and property tests for `sync::archive` unpacking,
//! entry-count/size bombs, zip-slip path traversal, symlink confinement, and round-trips.

use std::io::Write as _;

use bistre_crypto::{LocalSecretVault, VaultKey};
use bistre_protocol::DiagnosticKey;
use bistre_storage::StorageHandle;
use proptest::prelude::*;
use proptest::test_runner::{Config, RngSeed};
use tempfile::tempdir;

use super::{
    ARCHIVE_DB_NAME, ARCHIVE_META_NAME, ARCHIVE_PROVIDERS_NAME, ArchiveBudget, MAX_ARCHIVE_ENTRIES,
    MAX_PROVIDER_BUNDLE_BYTES, MAX_SINGLE_ATTACHMENT_BYTES, MAX_TOTAL_UNPACK_BYTES,
    SyncArchiveMeta, collect_provider_secrets_json, extract_entry_to_file, package_sync_archive,
    package_sync_archive_with_budget, parse_staged_secrets, read_archive_meta,
    read_bounded_zip_entry, rollback_database, sanitize_attachment_rel_path, unpack_sync_archive,
};
use crate::sync::SYNC_FORMAT_VERSION;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn make_zip(entries: &[(&str, &[u8])]) -> Result<Vec<u8>, Box<dyn std::error::Error>> {
    let mut writer = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
    let opts = zip::write::SimpleFileOptions::default()
        .compression_method(zip::CompressionMethod::Deflated);
    for (name, data) in entries {
        writer.start_file(*name, opts)?;
        writer.write_all(data)?;
    }
    Ok(writer.finish()?.into_inner())
}

fn open_test_env() -> Result<
    (
        tempfile::TempDir,
        std::sync::Arc<StorageHandle>,
        LocalSecretVault,
    ),
    Box<dyn std::error::Error>,
> {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("sync.sqlite"))?;
    let vault = LocalSecretVault::open(dir.path(), Some(VaultKey::generate()?))?;
    Ok((dir, storage, vault))
}

#[test]
fn entry_count_bomb_and_unsupported_version_are_rejected_before_extraction() -> TestResult {
    let (dir, storage, vault) = open_test_env()?;
    let meta = format!(
        r#"{{"format_version":{SYNC_FORMAT_VERSION},"schema_version":1,"created_at_ms":1,"includes_providers":false}}"#
    );
    let mut owned: Vec<(String, Vec<u8>)> = Vec::with_capacity(MAX_ARCHIVE_ENTRIES + 3);
    owned.push((ARCHIVE_META_NAME.to_owned(), meta.into_bytes()));
    owned.push((ARCHIVE_DB_NAME.to_owned(), b"not-a-db".to_vec()));
    for i in 0..=MAX_ARCHIVE_ENTRIES {
        owned.push((format!("attachments/f_{i}.bin"), b"x".to_vec()));
    }
    let refs: Vec<(&str, &[u8])> = owned
        .iter()
        .map(|(n, b)| (n.as_str(), b.as_slice()))
        .collect();
    let bomb = make_zip(&refs)?;
    let err = unpack_sync_archive(dir.path(), &storage, &vault, &bomb, false, &[])
        .err()
        .ok_or("expected entry bomb error")?;
    assert_eq!(err.key, DiagnosticKey::SyncFailed);
    assert_eq!(
        err.detail_code.as_deref(),
        Some("sync_zip_too_many_entries")
    );

    let future_meta = format!(
        r#"{{"format_version":{},"schema_version":1,"created_at_ms":1,"includes_providers":false}}"#,
        SYNC_FORMAT_VERSION + 1
    );
    let future_zip = make_zip(&[(ARCHIVE_META_NAME, future_meta.as_bytes())])?;
    let ver_err = unpack_sync_archive(dir.path(), &storage, &vault, &future_zip, false, &[])
        .err()
        .ok_or("expected unsupported version error")?;
    assert_eq!(
        ver_err.detail_code.as_deref(),
        Some("sync_archive_unsupported_version")
    );
    Ok(())
}

#[test]
fn oversized_attachment_and_provider_bundle_bombs_are_rejected_via_streaming_cap() -> TestResult {
    let (dir, storage, vault) = open_test_env()?;
    let (valid_zip, _) =
        package_sync_archive(dir.path(), &storage, &vault, false, 1_700_000_000_000)?;
    let mut reader = zip::ZipArchive::new(std::io::Cursor::new(&valid_zip))?;
    let mut db_bytes = Vec::new();
    std::io::Read::read_to_end(&mut reader.by_name(ARCHIVE_DB_NAME)?, &mut db_bytes)?;
    let meta_no_prov = format!(
        r#"{{"format_version":{SYNC_FORMAT_VERSION},"schema_version":1,"created_at_ms":1,"includes_providers":false}}"#
    );
    let big_att = vec![b'A'; MAX_SINGLE_ATTACHMENT_BYTES + 1024];
    let att_bomb = make_zip(&[
        (ARCHIVE_META_NAME, meta_no_prov.as_bytes()),
        (ARCHIVE_DB_NAME, &db_bytes),
        ("attachments/bomb.bin", &big_att),
    ])?;
    let err = unpack_sync_archive(dir.path(), &storage, &vault, &att_bomb, false, &[])
        .err()
        .ok_or("expected attachment bomb error")?;
    assert_eq!(err.detail_code.as_deref(), Some("sync_archive_too_large"));

    let meta_with_prov = format!(
        r#"{{"format_version":{SYNC_FORMAT_VERSION},"schema_version":1,"created_at_ms":1,"includes_providers":true}}"#
    );
    let big_prov = vec![b'B'; MAX_PROVIDER_BUNDLE_BYTES + 1024];
    let prov_bomb = make_zip(&[
        (ARCHIVE_META_NAME, meta_with_prov.as_bytes()),
        (ARCHIVE_DB_NAME, &db_bytes),
        (ARCHIVE_PROVIDERS_NAME, &big_prov),
    ])?;
    let prov_err = unpack_sync_archive(dir.path(), &storage, &vault, &prov_bomb, true, &[])
        .err()
        .ok_or("expected provider bomb error")?;
    assert_eq!(
        prov_err.detail_code.as_deref(),
        Some("sync_providers_too_large")
    );
    Ok(())
}

#[cfg(unix)]
#[test]
fn symlink_destination_under_attachments_is_rejected() -> TestResult {
    let (dir, storage, vault) = open_test_env()?;
    let (valid_zip, _) =
        package_sync_archive(dir.path(), &storage, &vault, false, 1_700_000_000_000)?;
    let mut reader = zip::ZipArchive::new(std::io::Cursor::new(&valid_zip))?;
    let mut db_bytes = Vec::new();
    std::io::Read::read_to_end(&mut reader.by_name(ARCHIVE_DB_NAME)?, &mut db_bytes)?;
    let meta = format!(
        r#"{{"format_version":{SYNC_FORMAT_VERSION},"schema_version":1,"created_at_ms":1,"includes_providers":false}}"#
    );
    let archive = make_zip(&[
        (ARCHIVE_META_NAME, meta.as_bytes()),
        (ARCHIVE_DB_NAME, &db_bytes),
        ("attachments/escape.txt", b"payload"),
    ])?;

    let att_dir = dir.path().join("attachments");
    std::fs::create_dir_all(&att_dir)?;
    let outside = dir.path().join("outside.txt");
    std::fs::File::create(&outside)?.write_all(b"original")?;
    std::os::unix::fs::symlink(&outside, att_dir.join("escape.txt"))?;

    let err = unpack_sync_archive(dir.path(), &storage, &vault, &archive, false, &[])
        .err()
        .ok_or("expected symlink error")?;
    assert_eq!(err.key, DiagnosticKey::ToolPathDenied);
    assert_eq!(err.detail_code.as_deref(), Some("sync_att_symlink"));
    assert_eq!(std::fs::read(&outside)?, b"original");
    Ok(())
}

#[test]
fn arbitrary_bytes_never_panic_unpack_sync_archive() -> TestResult {
    let (dir, storage, vault) = open_test_env()?;
    let config = Config {
        rng_seed: RngSeed::Fixed(0x57CC_A1C5),
        failure_persistence: None,
        ..Config::default()
    };
    let mut runner = proptest::test_runner::TestRunner::new(config);
    let strategy = prop::collection::vec(any::<u8>(), 0..512);
    runner
        .run(&strategy, |raw| {
            let res = unpack_sync_archive(dir.path(), &storage, &vault, &raw, true, &[]);
            prop_assert!(res.is_err());
            Ok(())
        })
        .map_err(|e| format!("{e:?}"))?;
    Ok(())
}

proptest! {
    #![proptest_config(Config {
        rng_seed: RngSeed::Fixed(0x57CC_A1C4),
        failure_persistence: None,
        ..Config::default()
    })]

    #[test]
    fn fuzzed_traversal_and_control_attachment_paths_are_rejected(
        kind in 0_u8..=6,
        seg in "[a-z0-9_]{1,12}",
    ) {
        let bad = match kind {
            0 => format!("../{seg}.bin"),
            1 => format!("attachments/../{seg}.bin"),
            2 => format!("attachments/sub/../../{seg}.bin"),
            3 => format!("/attachments/{seg}.bin"),
            4 => format!("attachments/C:/{seg}.bin"),
            5 => format!("attachments/{seg}\0.bin"),
            _ => format!("other_dir/{seg}.bin"),
        };
        prop_assert!(sanitize_attachment_rel_path(&bad).is_none());

        let good = format!("attachments/{seg}.bin");
        prop_assert_eq!(sanitize_attachment_rel_path(&good), Some(good));
    }
}

#[test]
fn archive_size_cap_boundaries() -> TestResult {
    assert_eq!(MAX_SINGLE_ATTACHMENT_BYTES, 52_428_800);
    assert_eq!(MAX_TOTAL_UNPACK_BYTES, 536_870_912);

    assert_eq!(
        read_bounded_zip_entry(&b"abcd"[..], 4, "r", "too_big")?,
        b"abcd"
    );
    let over_err = read_bounded_zip_entry(&b"abcde"[..], 4, "r", "too_big")
        .err()
        .ok_or("expected cap overflow error")?;
    assert_eq!(over_err.detail_code.as_deref(), Some("too_big"));

    let padded_meta = format!(
        r#"{{"format_version":{SYNC_FORMAT_VERSION},"schema_version":1,"created_at_ms":1,"includes_providers":false}}{}"#,
        " ".repeat(2_048)
    );
    let padded_zip = make_zip(&[(ARCHIVE_META_NAME, padded_meta.as_bytes())])?;
    let mut padded_reader = zip::ZipArchive::new(std::io::Cursor::new(padded_zip.as_slice()))?;
    assert_eq!(
        read_archive_meta(&mut padded_reader)?.meta.format_version,
        SYNC_FORMAT_VERSION
    );

    let dir = tempdir()?;
    let payload = b"12345678";
    let payload_zip = make_zip(&[(ARCHIVE_DB_NAME, payload)])?;
    let mut exact_reader = zip::ZipArchive::new(std::io::Cursor::new(payload_zip.as_slice()))?;
    let mut exact_total = MAX_TOTAL_UNPACK_BYTES - payload.len() as u64;
    extract_entry_to_file(
        &mut exact_reader,
        ARCHIVE_DB_NAME,
        &dir.path().join("exact.bin"),
        &mut exact_total,
    )?;
    assert_eq!(exact_total, MAX_TOTAL_UNPACK_BYTES);

    let mut over_reader = zip::ZipArchive::new(std::io::Cursor::new(payload_zip.as_slice()))?;
    let mut over_total = MAX_TOTAL_UNPACK_BYTES - (payload.len() as u64 - 1);
    let extract_err = extract_entry_to_file(
        &mut over_reader,
        ARCHIVE_DB_NAME,
        &dir.path().join("over.bin"),
        &mut over_total,
    )
    .err()
    .ok_or("expected total unpack cap overflow")?;
    assert_eq!(
        extract_err.detail_code.as_deref(),
        Some("sync_archive_too_large")
    );
    Ok(())
}

#[test]
fn archive_max_entries_rollback() -> TestResult {
    let (dir, storage, vault) = open_test_env()?;
    let meta = format!(
        r#"{{"format_version":{SYNC_FORMAT_VERSION},"schema_version":1,"created_at_ms":1,"includes_providers":false}}"#
    );
    let mut owned: Vec<(String, Vec<u8>)> = Vec::with_capacity(MAX_ARCHIVE_ENTRIES);
    owned.push((ARCHIVE_META_NAME.to_owned(), meta.into_bytes()));
    for i in 1..MAX_ARCHIVE_ENTRIES {
        owned.push((format!("other/e_{i}.txt"), b"x".to_vec()));
    }
    let refs: Vec<(&str, &[u8])> = owned
        .iter()
        .map(|(n, b)| (n.as_str(), b.as_slice()))
        .collect();
    let exact_zip = make_zip(&refs)?;
    let exact_err = unpack_sync_archive(dir.path(), &storage, &vault, &exact_zip, false, &[])
        .err()
        .ok_or("expected missing DB error at exact entry limit")?;
    assert_eq!(exact_err.detail_code.as_deref(), Some("sync_db_missing"));

    let bundle_json = br#"{"format_version":1,"secrets":[],"mcp_secrets":[{"vault_key":"mcp_env:s1:K","value":"ok"},{"vault_key":"disallowed:key","value":"evil"},{"vault_key":"mcp_env:s1:EMPTY","value":""}]}"#;
    let secrets_zip = make_zip(&[(ARCHIVE_PROVIDERS_NAME, bundle_json)])?;
    let mut sec_reader = zip::ZipArchive::new(std::io::Cursor::new(secrets_zip.as_slice()))?;
    let mut sec_bytes = 0_u64;
    let (entries, prov_count) = parse_staged_secrets(&mut sec_reader, &mut sec_bytes)?;
    assert_eq!(prov_count, 0);
    assert_eq!(entries.len(), 1);
    assert_eq!(
        entries.first().map(|(k, _)| k.as_str()),
        Some("mcp_env:s1:K")
    );

    storage.create_thread(
        None,
        "Before Mutation",
        bistre_protocol::ThreadMode::Act,
        None,
        None,
    )?;
    let safety = dir.path().join("safety.sqlite3");
    storage.backup_database(&safety)?;
    storage.create_thread(
        None,
        "After Mutation",
        bistre_protocol::ThreadMode::Act,
        None,
        None,
    )?;
    assert_eq!(storage.list_threads(None)?.len(), 2);
    rollback_database(&storage, &safety.to_string_lossy());
    let titles: Vec<String> = storage
        .list_threads(None)?
        .into_iter()
        .map(|t| t.title)
        .collect();
    assert_eq!(titles, vec!["Before Mutation"]);
    Ok(())
}

#[test]
fn unpack_skips_disabled_provider_restore() -> TestResult {
    let (dir_a, storage_a, vault_a) = open_test_env()?;
    let prov = storage_a.create_provider(
        "OptOut Prov",
        bistre_protocol::ProviderDialect::CustomOpenAi,
        "https://example.invalid/v1",
        "test-chat-model",
        "",
        "",
    )?;
    vault_a.put(&crate::InProcessEngine::vault_key(&prov.id), b"sk-skip-me")?;
    let (archive, _) = package_sync_archive(dir_a.path(), &storage_a, &vault_a, true, 1_000)?;

    let dir_b = tempdir()?;
    let storage_b = StorageHandle::open_test_ephemeral(dir_b.path().join("sync.sqlite"))?;
    let vault_b = LocalSecretVault::open(dir_b.path(), Some(VaultKey::generate()?))?;
    bistre_protocol::atomic_write_bytes_private(
        &dir_b.path().join(bistre_crypto::LOCAL_VAULT_FILE),
        b"{not-json",
    )?;

    let report = unpack_sync_archive(dir_b.path(), &storage_b, &vault_b, &archive, false, &[])?;
    assert_eq!(report.restored_providers, 0);
    assert_eq!(
        std::fs::read(dir_b.path().join(bistre_crypto::LOCAL_VAULT_FILE))?,
        b"{not-json"
    );
    Ok(())
}

fn attach_node_refs(
    storage: &StorageHandle,
    rel_paths: &[String],
) -> Result<(), Box<dyn std::error::Error>> {
    let thread =
        storage.create_thread(None, "Limits", bistre_protocol::ThreadMode::Act, None, None)?;
    let items: Vec<String> = rel_paths
        .iter()
        .enumerate()
        .map(|(i, rel)| format!(r#"{{"id":"a{i}","name":"f{i}","mime_type":"application/octet-stream","blob_rel_path":"{rel}","size_bytes":1,"blake3_hex":"00"}}"#))
        .collect();
    let meta = format!(r#"{{"attachments":[{}]}}"#, items.join(","));
    storage.append_node(
        thread.id,
        None,
        bistre_protocol::NodeRole::User,
        "m".to_owned(),
        Some(meta),
    )?;
    Ok(())
}

#[test]
fn package_rejects_invalid_attachment_files() -> TestResult {
    let (dir, storage, vault) = open_test_env()?;
    attach_node_refs(&storage, &["attachments/missing.bin".to_owned()])?;
    let missing = package_sync_archive(dir.path(), &storage, &vault, false, 1_000)
        .err()
        .ok_or("expected missing attachment error")?;
    assert_eq!(missing.key, DiagnosticKey::SyncFailed);
    assert_eq!(missing.detail_code.as_deref(), Some("sync_att_missing"));

    let att_path = dir.path().join("attachments/missing.bin");
    std::fs::create_dir_all(&att_path)?;
    let dir_err = package_sync_archive(dir.path(), &storage, &vault, false, 1_000)
        .err()
        .ok_or("expected non-file error")?;
    assert_eq!(dir_err.detail_code.as_deref(), Some("sync_att_not_file"));

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        use std::os::unix::net::UnixListener;
        std::fs::remove_dir(&att_path)?;
        let _sock = UnixListener::bind(&att_path)?;
        let sock_err = package_sync_archive(dir.path(), &storage, &vault, false, 1_000)
            .err()
            .ok_or("expected socket non-file error")?;
        assert_eq!(sock_err.detail_code.as_deref(), Some("sync_att_not_file"));

        std::fs::remove_file(&att_path)?;
        let outside = dir.path().join("outside.bin");
        bistre_protocol::atomic_write_bytes_private(&outside, b"secret")?;
        std::os::unix::fs::symlink(&outside, &att_path)?;
        let sym = package_sync_archive(dir.path(), &storage, &vault, false, 1_000)
            .err()
            .ok_or("expected symlink error")?;
        assert_eq!(sym.detail_code.as_deref(), Some("sync_att_symlink"));

        std::fs::remove_file(&att_path)?;
        bistre_protocol::atomic_write_bytes_private(&att_path, b"locked")?;
        std::fs::set_permissions(&att_path, std::fs::Permissions::from_mode(0o000))?;
        let unread = package_sync_archive(dir.path(), &storage, &vault, false, 1_000);
        std::fs::set_permissions(&att_path, std::fs::Permissions::from_mode(0o600))?;
        if let Err(err) = unread {
            assert_eq!(err.detail_code.as_deref(), Some("sync_att_unreadable"));
        }
    }
    Ok(())
}

#[test]
fn package_enforces_attachment_size_entry_caps() -> TestResult {
    let (dir, storage, vault) = open_test_env()?;
    std::fs::create_dir_all(dir.path().join("attachments"))?;
    std::fs::File::create(dir.path().join("attachments/huge.bin"))?
        .set_len(MAX_SINGLE_ATTACHMENT_BYTES as u64 + 1)?;
    attach_node_refs(&storage, &["attachments/huge.bin".to_owned()])?;
    let size_err = package_sync_archive(dir.path(), &storage, &vault, false, 1_000)
        .err()
        .ok_or("expected single size error")?;
    assert_eq!(size_err.detail_code.as_deref(), Some("sync_att_too_large"));

    let (dir2, storage2, vault2) = open_test_env()?;
    let many: Vec<String> = (0..=(MAX_ARCHIVE_ENTRIES - 2))
        .map(|i| format!("attachments/item_{i}.bin"))
        .collect();
    attach_node_refs(&storage2, &many)?;
    let count_err = package_sync_archive(dir2.path(), &storage2, &vault2, false, 1_000)
        .err()
        .ok_or("expected entry cap error")?;
    assert_eq!(
        count_err.detail_code.as_deref(),
        Some("sync_zip_too_many_entries")
    );
    Ok(())
}

#[test]
fn package_enforces_total_archive_budgets() -> TestResult {
    let (dir, storage, vault) = open_test_env()?;
    bistre_protocol::atomic_write_bytes_private(
        &dir.path().join("attachments/a.bin"),
        &[b'A'; 64],
    )?;
    bistre_protocol::atomic_write_bytes_private(
        &dir.path().join("attachments/b.bin"),
        &[b'B'; 64],
    )?;
    attach_node_refs(
        &storage,
        &[
            "attachments/a.bin".to_owned(),
            "attachments/b.bin".to_owned(),
        ],
    )?;

    let entry_budget = ArchiveBudget {
        entries_left: 4,
        bytes_left: MAX_TOTAL_UNPACK_BYTES,
        single_cap: MAX_SINGLE_ATTACHMENT_BYTES as u64,
    };
    package_sync_archive_with_budget(dir.path(), &storage, &vault, false, 1_000, entry_budget)?;
    let prov_err =
        package_sync_archive_with_budget(dir.path(), &storage, &vault, true, 1_000, entry_budget)
            .err()
            .ok_or("expected providers entry to trip max_entries")?;
    assert_eq!(
        prov_err.detail_code.as_deref(),
        Some("sync_zip_too_many_entries")
    );

    let tmp_db = dir.path().join("probe.sqlite3");
    storage.backup_database(&tmp_db)?;
    let tight = ArchiveBudget {
        entries_left: MAX_ARCHIVE_ENTRIES,
        bytes_left: std::fs::metadata(&tmp_db)?.len() + 120,
        single_cap: MAX_SINGLE_ATTACHMENT_BYTES as u64,
    };
    let total_err =
        package_sync_archive_with_budget(dir.path(), &storage, &vault, false, 1_000, tight)
            .err()
            .ok_or("expected total byte cap error")?;
    assert_eq!(
        total_err.detail_code.as_deref(),
        Some("sync_archive_too_large")
    );
    Ok(())
}

#[test]
fn package_exact_budget_boundaries() -> TestResult {
    let (dir, storage, vault) = open_test_env()?;
    bistre_protocol::atomic_write_bytes_private(
        &dir.path().join("attachments/exact.bin"),
        &[b'E'; 64],
    )?;
    attach_node_refs(&storage, &["attachments/exact.bin".to_owned()])?;

    let health = storage.health()?;
    let exact_sha = bistre_crypto::sha256_hex(&[b'E'; 64]);
    let meta_len = u64::try_from(
        serde_json::to_vec(&super::ArchiveMetaWire {
            meta: SyncArchiveMeta {
                format_version: SYNC_FORMAT_VERSION,
                schema_version: health.schema_version,
                created_at_ms: 1_000,
                includes_providers: false,
            },
            attachment_sha256s: std::collections::HashMap::from([(
                "attachments/exact.bin".to_owned(),
                exact_sha,
            )]),
        })?
        .len(),
    )?;
    let tmp_db = dir.path().join("exact-probe.sqlite3");
    storage.backup_database(&tmp_db)?;
    let db_len = std::fs::metadata(&tmp_db)?.len();

    let exact_budget = ArchiveBudget {
        entries_left: 3,
        bytes_left: meta_len + db_len + 64,
        single_cap: 64,
    };
    let (archive, schema) =
        package_sync_archive_with_budget(dir.path(), &storage, &vault, false, 1_000, exact_budget)?;
    assert_ne!(archive.len(), 0);
    assert_eq!(schema, health.schema_version);

    vault.put("mcp_env:boundary", b"x")?;
    let overhead = collect_provider_secrets_json(&storage, &vault)?.len() - 1;
    let exact_secret = vec![b'x'; MAX_PROVIDER_BUNDLE_BYTES - overhead];
    vault.put("mcp_env:boundary", &exact_secret)?;
    assert_eq!(
        collect_provider_secrets_json(&storage, &vault)?.len(),
        MAX_PROVIDER_BUNDLE_BYTES
    );
    let (with_prov, _) = package_sync_archive(dir.path(), &storage, &vault, true, 1_000)?;
    assert_ne!(with_prov.len(), 0);

    let over_secret = vec![b'x'; MAX_PROVIDER_BUNDLE_BYTES - overhead + 1];
    vault.put("mcp_env:boundary", &over_secret)?;
    let prov_err = package_sync_archive(dir.path(), &storage, &vault, true, 1_000)
        .err()
        .ok_or("expected oversized provider bundle error")?;
    assert_eq!(prov_err.key, DiagnosticKey::SyncFailed);
    assert_eq!(
        prov_err.detail_code.as_deref(),
        Some("sync_providers_too_large")
    );
    Ok(())
}
