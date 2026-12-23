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
    ARCHIVE_DB_NAME, ARCHIVE_META_NAME, ARCHIVE_PROVIDERS_NAME, MAX_ARCHIVE_ENTRIES,
    MAX_PROVIDER_BUNDLE_BYTES, MAX_SINGLE_ATTACHMENT_BYTES, package_sync_archive,
    sanitize_attachment_rel_path, unpack_sync_archive,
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
