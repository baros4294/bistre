//! Deterministic SQLite resilience harness: seeded bit-flip fuzzing, full schema upgrade/downgrade
//! matrix, `SQLITE_FULL` / read-only fault injection, and `pending_remote_deletions` queue durability.

use std::path::Path;

use bistre_protocol::{DiagnosticKey, NodeRole, ThreadMode, atomic_write_bytes};
use bistre_storage::durability::{
    ConnectionRole, StorageErrorKind, classify_storage_error, configure_sqlite_connection,
    map_sqlite_err, verify_db_integrity,
};
use bistre_storage::{CURRENT_SCHEMA_VERSION, StorageHandle};
use rusqlite::{Connection, OpenFlags};
use tempfile::tempdir;

type TestResult = Result<(), Box<dyn std::error::Error>>;

/// Deterministic seeded xorshift64 generator (zero external PRNG dependency).
struct SeededRng(u64);

impl SeededRng {
    const fn new(seed: u64) -> Self {
        Self(seed)
    }

    const fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }

    fn next_usize(&mut self, upper: usize) -> usize {
        if upper == 0 {
            return 0;
        }
        let raw = self.next_u64() % u64::try_from(upper).unwrap_or(1);
        usize::try_from(raw).unwrap_or(0)
    }
}

fn seed_populated_db(path: &Path) -> TestResult {
    let storage = StorageHandle::open(path)?;
    let thread = storage.create_thread(None, "Resilience Fixture", ThreadMode::Act, None, None)?;
    let _node = storage.append_node(
        thread.id,
        None,
        NodeRole::User,
        "durable baseline content".to_owned(),
        None,
    )?;
    let _queued = storage.enqueue_pending_remote_deletion(
        "prov_seed".to_owned(),
        "files/seed_1".to_owned(),
        1_700_000_000_000,
    )?;
    let _stats = storage.shutdown()?;
    Ok(())
}

/// Seeded malformed-DB bit-flip and truncation fuzzing never panics and fails closed cleanly.
#[test]
fn seeded_malformed_db_bitflip_fuzz_never_panics_and_fails_closed() -> TestResult {
    let dir = tempdir()?;
    let base_path = dir.path().join("baseline.sqlite");
    seed_populated_db(&base_path)?;
    let baseline_bytes = std::fs::read(&base_path)?;
    assert!(baseline_bytes.len() >= 4096);

    let mut rng = SeededRng::new(0x5A17_F022_C0DE_005A);
    let mut rejected = 0_usize;
    let mut opened_clean = 0_usize;

    for case_idx in 0..32_usize {
        let mut mutated = baseline_bytes.clone();
        if case_idx % 4 == 0 {
            let cut = 16 + rng.next_usize(mutated.len().saturating_sub(32));
            mutated.truncate(cut);
        } else {
            let flips = 1 + rng.next_usize(6);
            for _ in 0..flips {
                let offset = if case_idx % 3 == 0 {
                    rng.next_usize(100.min(mutated.len()))
                } else {
                    rng.next_usize(mutated.len())
                };
                if let Some(byte) = mutated.get_mut(offset) {
                    let bit = 1_u8 << (rng.next_u64() % 8);
                    *byte ^= bit;
                }
            }
        }
        let case_dir = dir.path().join(format!("case_{case_idx}"));
        std::fs::create_dir_all(&case_dir)?;
        let case_db = case_dir.join("mutated.sqlite");
        atomic_write_bytes(&case_db, &mutated)?;

        match StorageHandle::open(&case_db) {
            Ok(handle) => {
                assert!(handle.bootstrap_integrity_verified());
                opened_clean += 1;
                let _stats = handle.shutdown()?;
            }
            Err(err) => {
                let kind = classify_storage_error(&err);
                assert!(
                    matches!(
                        kind,
                        StorageErrorKind::StorageCorrupt
                            | StorageErrorKind::StorageIoError
                            | StorageErrorKind::StorageDowngradeUnsupported
                            | StorageErrorKind::StorageMigrationFailed
                    ),
                    "unexpected error kind for corrupted DB: {kind:?} ({err:?})"
                );
                rejected += 1;
            }
        }
    }
    assert!(
        rejected > 0,
        "header/page mutations must trigger fail-closed rejection"
    );
    assert_eq!(rejected + opened_clean, 32);
    Ok(())
}

/// Full `v0..=CURRENT_SCHEMA_VERSION` upgrade matrix reaches current version, creates
/// `pending_remote_deletions` as a standard rowid table with its due-index, and rejects
/// `CURRENT_SCHEMA_VERSION + 1` fail-closed.
#[test]
fn full_schema_upgrade_matrix_reaches_current_and_rejects_downgrade() -> TestResult {
    let dir = tempdir()?;
    // Fresh v0 open upgrades cleanly to CURRENT_SCHEMA_VERSION.
    let fresh_path = dir.path().join("fresh_v0.sqlite");
    let fresh = StorageHandle::open(&fresh_path)?;
    assert_eq!(fresh.health()?.schema_version, CURRENT_SCHEMA_VERSION);
    let _stats = fresh.shutdown()?;

    // Re-stamp every prior version `1..CURRENT_SCHEMA_VERSION` on an existing DB and verify
    // idempotent migration back to CURRENT_SCHEMA_VERSION without data loss.
    let matrix_path = dir.path().join("matrix.sqlite");
    seed_populated_db(&matrix_path)?;
    for from_v in 1..CURRENT_SCHEMA_VERSION {
        let conn = Connection::open_with_flags(
            &matrix_path,
            OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )?;
        if from_v == CURRENT_SCHEMA_VERSION - 1 {
            conn.execute_batch(
                "DROP INDEX IF EXISTS idx_pending_remote_deletions_due;
                 DROP TABLE IF EXISTS pending_remote_deletions;",
            )?;
        }
        conn.pragma_update(None, "user_version", from_v)?;
        drop(conn);

        let upgraded = StorageHandle::open(&matrix_path)?;
        assert_eq!(upgraded.health()?.schema_version, CURRENT_SCHEMA_VERSION);
        let _stats = upgraded.shutdown()?;
    }

    // Verify pending_remote_deletions table + index exist as a standard rowid-backed table.
    let verify_conn = Connection::open_with_flags(
        &matrix_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    let table_ddl: String = verify_conn.query_row(
        "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'pending_remote_deletions'",
        [],
        |r| r.get(0),
    )?;
    let due_idx_exists: bool = verify_conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = 'idx_pending_remote_deletions_due')",
        [],
        |r| r.get(0),
    )?;
    assert!(!table_ddl.to_ascii_uppercase().contains("WITHOUT"));
    assert!(due_idx_exists);
    drop(verify_conn);

    // Future schema downgrade (`CURRENT_SCHEMA_VERSION + 1`) fails closed.
    let conn = Connection::open_with_flags(
        &matrix_path,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    conn.pragma_update(None, "user_version", CURRENT_SCHEMA_VERSION + 1)?;
    drop(conn);
    let err = StorageHandle::open(&matrix_path)
        .err()
        .ok_or("future schema version must be rejected")?;
    assert_eq!(
        classify_storage_error(&err),
        StorageErrorKind::StorageDowngradeUnsupported
    );
    Ok(())
}

/// Fault-injects `SQLITE_FULL` via `PRAGMA max_page_count` and verifies typed `StorageDiskFull`
/// propagation plus post-fault integrity preservation without panics or corruption.
#[test]
fn sqlite_full_max_page_count_fault_injection_propagates_cleanly() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("disk_full.sqlite");
    seed_populated_db(&db_path)?;

    let conn = Connection::open_with_flags(
        &db_path,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    configure_sqlite_connection(&conn, ConnectionRole::ReadWrite)?;
    let page_count: i64 = conn.pragma_query_value(None, "page_count", |r| r.get(0))?;
    conn.pragma_update(None, "max_page_count", page_count)?;

    // Attempt a large write exceeding the active page ceiling to trigger genuine SQLITE_FULL.
    let payload = "X".repeat(128 * 1024);
    let write_err = conn
        .execute(
            "INSERT INTO kv_meta (key, value) VALUES (?1, ?2)",
            rusqlite::params!["fault.enospc", payload],
        )
        .err()
        .ok_or("expected SQLITE_FULL when exceeding PRAGMA max_page_count")?;
    let mapped = map_sqlite_err(write_err);
    assert_eq!(mapped.key, DiagnosticKey::StorageDiskFull);
    assert_eq!(
        classify_storage_error(&mapped),
        StorageErrorKind::StorageDiskFull
    );

    // Integrity remains intact and reopening via StorageHandle succeeds cleanly.
    verify_db_integrity(&conn, &db_path)?;
    drop(conn);
    let reopened = StorageHandle::open(&db_path)?;
    assert_eq!(reopened.health()?.schema_version, CURRENT_SCHEMA_VERSION);
    assert_eq!(reopened.get_kv_meta("fault.enospc")?, None);
    let _stats = reopened.shutdown()?;
    Ok(())
}

/// Verifies `pending_remote_deletions` idempotent enqueue, due-time & attempt-cap filtering,
/// backoff update, and single/provider removal across DB reopen.
#[test]
fn pending_remote_deletions_queue_idempotency_backoff_and_reopen() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("pending_deletions.sqlite");
    let now = 1_700_000_000_000_i64;
    let (id_a, id_b) = {
        let storage = StorageHandle::open(&db_path)?;
        let first_id =
            storage.enqueue_pending_remote_deletion("p1".to_owned(), "f1".to_owned(), now)?;
        let dup_id =
            storage.enqueue_pending_remote_deletion("p1".to_owned(), "f1".to_owned(), now + 500)?;
        assert_eq!(
            first_id, dup_id,
            "duplicate (provider_id, file_id) must be idempotent"
        );
        let second_id =
            storage.enqueue_pending_remote_deletion("p1".to_owned(), "f2".to_owned(), now + 10)?;
        let _other =
            storage.enqueue_pending_remote_deletion("p2".to_owned(), "f3".to_owned(), now + 20)?;
        let _stats = storage.shutdown()?;
        (first_id, second_id)
    };

    let reopened = StorageHandle::open(&db_path)?;
    let due_now = reopened.list_due_pending_remote_deletions(now + 20, 5, 10)?;
    assert_eq!(due_now.len(), 3);
    assert_eq!(due_now.first().map(|r| r.id.as_str()), Some(id_a.as_str()));

    // Mark an attempt with future retry time; row drops out of immediate due list.
    reopened.mark_pending_remote_deletion_attempt(id_a.clone(), now + 60_000)?;
    let due_after_backoff = reopened.list_due_pending_remote_deletions(now + 20, 5, 10)?;
    assert_eq!(due_after_backoff.len(), 2);
    let due_later = reopened.list_due_pending_remote_deletions(now + 60_000, 5, 10)?;
    let updated_a = due_later
        .iter()
        .find(|r| r.id == id_a)
        .ok_or("missing retried row")?;
    assert_eq!(updated_a.attempts, 1);

    // Exhausted max_attempts rows are excluded from due results.
    let capped = reopened.list_due_pending_remote_deletions(now + 60_000, 1, 10)?;
    assert!(!capped.iter().any(|r| r.id == id_a));

    // Removal by id, by (provider_id, file_id), and clear by provider.
    reopened.remove_pending_remote_deletion(id_b)?;
    reopened.remove_pending_remote_deletion_by_file("p1".to_owned(), "f1".to_owned())?;
    let cleared = reopened.clear_pending_remote_deletions_for_provider("p2".to_owned())?;
    assert_eq!(cleared, 1);
    assert_eq!(
        reopened
            .list_due_pending_remote_deletions(now + 120_000, 10, 10)?
            .len(),
        0
    );
    let _stats = reopened.shutdown()?;
    Ok(())
}
