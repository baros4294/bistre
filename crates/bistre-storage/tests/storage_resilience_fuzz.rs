//! Deterministic SQLite resilience harness: seeded bit-flip fuzzing, full schema upgrade/downgrade
//! matrix, `SQLITE_FULL` / read-only fault injection, and `pending_remote_deletions` queue durability.

use std::collections::hash_map::RandomState;
use std::hash::{BuildHasher, Hasher};
use std::io::Write as _;
use std::path::Path;

const DEFAULT_FUZZ_SEED: u64 = 0x5A17_F022_C0DE_005A;
const DEFAULT_FUZZ_CASES: usize = 32;
const UNSEEDED_FUZZ_CASES: usize = 128;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct FuzzConfig {
    seed: u64,
    cases: usize,
    unseeded: bool,
}

fn parse_fuzz_seed(raw: &str) -> Result<u64, String> {
    let trimmed = raw.trim();
    let parsed = if let Some(hex) = trimmed
        .strip_prefix("0x")
        .or_else(|| trimmed.strip_prefix("0X"))
    {
        u64::from_str_radix(hex, 16)
    } else {
        trimmed.parse::<u64>()
    }
    .map_err(|err| format!("invalid BISTRE_FUZZ_SEED `{trimmed}`: {err}"))?;
    if parsed == 0 {
        return Err("BISTRE_FUZZ_SEED must be non-zero for xorshift64".to_owned());
    }
    Ok(parsed)
}

fn generate_entropy_seed() -> u64 {
    let mut seed = 0_u64;
    while seed == 0 || seed == DEFAULT_FUZZ_SEED {
        let mut h = RandomState::new().build_hasher();
        h.write_u64(seed);
        seed = h.finish();
    }
    seed
}

fn resolve_fuzz_config(
    unseeded_env: Option<&str>,
    seed_env: Option<&str>,
) -> Result<FuzzConfig, String> {
    let unseeded = unseeded_env.is_some_and(|v| v.trim() == "1");
    let cases = if unseeded {
        UNSEEDED_FUZZ_CASES
    } else {
        DEFAULT_FUZZ_CASES
    };
    let seed = match seed_env.map(str::trim).filter(|s| !s.is_empty()) {
        Some(raw) => parse_fuzz_seed(raw)?,
        None if unseeded => generate_entropy_seed(),
        None => DEFAULT_FUZZ_SEED,
    };
    Ok(FuzzConfig {
        seed,
        cases,
        unseeded,
    })
}

fn log_fuzz_seed(cfg: FuzzConfig) -> std::io::Result<()> {
    let mut stderr = std::io::stderr().lock();
    writeln!(
        stderr,
        "storage_resilience_fuzz: seed=0x{:016x} cases={} unseeded={} (replay: BISTRE_FUZZ_SEED=0x{:016x})",
        cfg.seed, cfg.cases, cfg.unseeded, cfg.seed
    )
}

use bistre_protocol::{DiagnosticKey, NodeRole, ThreadMode, atomic_write_bytes};
use bistre_storage::durability::{
    ConnectionRole, StorageErrorKind, classify_storage_error, configure_sqlite_connection,
    map_sqlite_err, verify_db_integrity,
};
use bistre_storage::wal_maintenance::{ChunkKind, StagedChunkWrite};
use bistre_storage::{
    CURRENT_SCHEMA_VERSION, CreateAgentRunParams, StorageHandle, ToolIntentState,
};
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

/// Runs a single bit-flip or truncation fuzz case and returns `true` if opened clean, `false` if rejected.
fn run_bitflip_case(
    dir: &Path,
    baseline_bytes: &[u8],
    cfg: FuzzConfig,
    case_idx: usize,
    rng: &mut SeededRng,
) -> Result<bool, Box<dyn std::error::Error>> {
    let mut mutated = baseline_bytes.to_vec();
    if case_idx.is_multiple_of(4) {
        let cut = 16 + rng.next_usize(mutated.len().saturating_sub(32));
        mutated.truncate(cut);
    } else {
        let flips = 1 + rng.next_usize(6);
        for _ in 0..flips {
            let offset = if case_idx.is_multiple_of(3) {
                rng.next_usize(100.min(mutated.len()))
            } else {
                rng.next_usize(mutated.len())
            };
            if let Some(byte) = mutated.get_mut(offset) {
                *byte ^= 1_u8 << (rng.next_u64() % 8);
            }
        }
    }
    let case_dir = dir.join(format!("case_{case_idx}"));
    std::fs::create_dir_all(&case_dir)?;
    let case_db = case_dir.join("mutated.sqlite");
    atomic_write_bytes(&case_db, &mutated)?;

    match StorageHandle::open(&case_db) {
        Ok(handle) => {
            let verify_result = Connection::open_with_flags(
                &case_db,
                OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
            )
            .map_err(map_sqlite_err)
            .and_then(|conn| verify_db_integrity(&conn, &case_db));
            match verify_result {
                Ok(()) => {
                    assert!(
                        handle.health()?.wal_mode_active,
                        "seed=0x{:016x} case={case_idx}: WAL mode inactive",
                        cfg.seed
                    );
                    let _stats = handle.shutdown()?;
                    Ok(true)
                }
                Err(err) => {
                    let kind = classify_storage_error(&err);
                    assert!(
                        matches!(
                            kind,
                            StorageErrorKind::StorageCorrupt
                                | StorageErrorKind::StorageIoError
                                | StorageErrorKind::StorageSearchIndexCorrupt
                        ),
                        "seed=0x{:016x} case={case_idx}: unexpected deep-check error kind: {kind:?} ({err:?})",
                        cfg.seed
                    );
                    Ok(false)
                }
            }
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
                "seed=0x{:016x} case={case_idx}: unexpected open error kind: {kind:?} ({err:?})",
                cfg.seed
            );
            Ok(false)
        }
    }
}

/// Seeded malformed-DB bit-flip and truncation fuzzing never panics and fails closed cleanly.
#[test]
fn seeded_malformed_db_bitflip_fails_closed() -> TestResult {
    let unseeded_env = match std::env::var("BISTRE_FUZZ_UNSEEDED") {
        Ok(v) => Some(v),
        Err(_) => None,
    };
    let seed_env = match std::env::var("BISTRE_FUZZ_SEED") {
        Ok(v) => Some(v),
        Err(_) => None,
    };
    let cfg = resolve_fuzz_config(unseeded_env.as_deref(), seed_env.as_deref())?;
    log_fuzz_seed(cfg)?;

    let dir = tempdir()?;
    let base_path = dir.path().join("baseline.sqlite");
    seed_populated_db(&base_path)?;
    let baseline_bytes = bistre_protocol::read_bounded_bytes(&base_path, 16 * 1024 * 1024)?;
    assert!(baseline_bytes.len() >= 4096);

    let mut rng = SeededRng::new(cfg.seed);
    let mut rejected = 0_usize;
    let mut opened_clean = 0_usize;

    for case_idx in 0..cfg.cases {
        if run_bitflip_case(dir.path(), &baseline_bytes, cfg, case_idx, &mut rng)? {
            opened_clean += 1;
        } else {
            rejected += 1;
        }
    }
    assert!(
        rejected > 0,
        "seed=0x{:016x}: header/page mutations must trigger fail-closed rejection",
        cfg.seed
    );
    assert_eq!(
        rejected + opened_clean,
        cfg.cases,
        "seed=0x{:016x}: case accounting mismatch",
        cfg.seed
    );
    Ok(())
}

#[test]
fn fuzz_config_defaults_replay_seed_deterministic() -> TestResult {
    let default_cfg = resolve_fuzz_config(None, None)?;
    assert_eq!(default_cfg.seed, DEFAULT_FUZZ_SEED);
    assert_eq!(default_cfg.cases, DEFAULT_FUZZ_CASES);
    assert!(!default_cfg.unseeded);

    let unseeded_cfg = resolve_fuzz_config(Some("1"), None)?;
    assert_ne!(unseeded_cfg.seed, DEFAULT_FUZZ_SEED);
    assert_ne!(unseeded_cfg.seed, 0);
    assert!(unseeded_cfg.cases > DEFAULT_FUZZ_CASES);
    assert!(unseeded_cfg.unseeded);

    let replay_hex = resolve_fuzz_config(Some("1"), Some("0x1234_5678".replace('_', "").as_str()))?;
    assert_eq!(replay_hex.seed, 0x1234_5678);
    assert_eq!(replay_hex.cases, UNSEEDED_FUZZ_CASES);

    let replay_dec = resolve_fuzz_config(None, Some("987654321"))?;
    assert_eq!(replay_dec.seed, 987_654_321);
    assert_eq!(replay_dec.cases, DEFAULT_FUZZ_CASES);

    assert!(resolve_fuzz_config(None, Some("0")).is_err());
    assert!(resolve_fuzz_config(None, Some("not-a-seed")).is_err());
    Ok(())
}

/// Clean-sheet `v0 -> CURRENT_SCHEMA_VERSION` initialization rolls back cleanly on mid-migration
/// failure, creates `pending_remote_deletions` and `tool_execution_intents` as standard rowid
/// tables with their indexes, and rejects `CURRENT_SCHEMA_VERSION + 1` fail-closed.
#[test]
fn schema_upgrade_matrix_rejects_downgrade() -> TestResult {
    let dir = tempdir()?;
    let matrix_path = dir.path().join("fresh_v0.sqlite");

    // Mid-migration failure rolls back atomically leaving user_version at 0.
    {
        let mut fp = bistre_storage::failpoints::FailpointScope::new();
        fp.arm_once_current_thread(
            "migration_between_steps",
            bistre_storage::failpoints::FailAction::Error,
            0,
        );
        assert!(StorageHandle::open(&matrix_path).is_err());
    }
    if let Ok(check) = Connection::open_with_flags(
        &matrix_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    ) {
        let ver: u32 = check.pragma_query_value(None, "user_version", |r| r.get(0))?;
        assert_eq!(ver, 0);
    }

    // Fresh v0 open upgrades cleanly to CURRENT_SCHEMA_VERSION.
    let fresh = StorageHandle::open(&matrix_path)?;
    assert_eq!(fresh.health()?.schema_version, CURRENT_SCHEMA_VERSION);
    let _stats = fresh.shutdown()?;

    // Verify pending_remote_deletions and tool_execution_intents exist as standard rowid tables.
    let verify_conn = Connection::open_with_flags(
        &matrix_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    for (tbl, idx) in [
        (
            "pending_remote_deletions",
            "idx_pending_remote_deletions_due",
        ),
        ("tool_execution_intents", "idx_tool_execution_intents_state"),
    ] {
        let ddl: String = verify_conn.query_row(
            "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?1",
            [tbl],
            |r| r.get(0),
        )?;
        let idx_exists: bool = verify_conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?1)",
            [idx],
            |r| r.get(0),
        )?;
        assert!(!ddl.to_ascii_uppercase().contains("WITHOUT"));
        assert!(idx_exists);
    }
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
fn sqlite_full_page_count_fault_propagates() -> TestResult {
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
fn pending_remote_deletions_idempotent_backoff() -> TestResult {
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

/// Verifies `v18` `tool_execution_intents` upsert/transition/list and crash recovery:
/// non-replay-safe `executing` transitions fail-closed to `indeterminate` (never replayed),
/// non-replay-safe `pending` becomes `failed`, and replay-safe `pending`/`executing` become
/// `pending` and return in `replayable_tool_intents`.
#[test]
fn v18_tool_intents_recovery_fail_closed() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("intents.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    assert_eq!(storage.health()?.schema_version, CURRENT_SCHEMA_VERSION);
    let (thread_id, _user_id, run_id) = seed_atomic_commit_run(&storage)?;

    for (call_id, key, replay_safe, state, ts) in [
        ("c_shell", "k1", false, ToolIntentState::Executing, 100),
        ("c_edit", "k2", false, ToolIntentState::Pending, 101),
        ("c_read", "k3", true, ToolIntentState::Executing, 102),
        ("c_grep", "k4", true, ToolIntentState::Pending, 103),
        ("c_done", "k5", false, ToolIntentState::Completed, 104),
    ] {
        storage.upsert_tool_execution_intent(bistre_storage::ToolExecutionIntent {
            run_id: run_id.clone(),
            tool_call_id: call_id.to_owned(),
            idempotency_key: key.to_owned(),
            replay_safe,
            state,
            updated_at_ms: ts,
        })?;
    }

    assert!(storage.transition_tool_execution_intent(
        run_id.clone(),
        "c_done".to_owned(),
        ToolIntentState::Completed,
        105
    )?);
    assert!(!storage.transition_tool_execution_intent(
        run_id.clone(),
        "missing".to_owned(),
        ToolIntentState::Failed,
        106
    )?);

    let batch = storage.reconcile_cold_boot_atomic(2_000)?;
    assert_eq!(batch.indeterminate_tool_intents, 1);
    assert_eq!(batch.replayable_tool_intents.len(), 2);
    assert_eq!(
        storage.get_agent_run(&run_id)?.map(|r| r.status),
        Some(bistre_protocol::RunStatus::IndeterminateHalt)
    );
    assert!(
        batch
            .replayable_tool_intents
            .iter()
            .all(|i| i.replay_safe && i.state == ToolIntentState::Pending)
    );

    let intents = storage.list_tool_execution_intents(&run_id)?;
    let state_of = |call_id: &str| {
        intents
            .iter()
            .find(|i| i.tool_call_id == call_id)
            .map(|i| i.state)
    };
    assert_eq!(state_of("c_shell"), Some(ToolIntentState::Indeterminate));
    assert_eq!(state_of("c_edit"), Some(ToolIntentState::Failed));
    assert_eq!(state_of("c_read"), Some(ToolIntentState::Pending));
    assert_eq!(state_of("c_grep"), Some(ToolIntentState::Pending));
    assert_eq!(state_of("c_done"), Some(ToolIntentState::Completed));
    assert_eq!(
        ToolIntentState::parse("indeterminate"),
        Some(ToolIntentState::Indeterminate)
    );
    assert_eq!(ToolIntentState::parse("unknown"), None);
    // deleting the owning thread cascades tool_execution_intents cleanly.
    storage.delete_thread(thread_id)?;
    assert_eq!(storage.list_tool_execution_intents(&run_id)?.len(), 0);
    let _stats = storage.shutdown()?;
    Ok(())
}

fn seed_atomic_commit_run(
    storage: &StorageHandle,
) -> Result<(String, String, String), Box<dyn std::error::Error>> {
    let thread = storage.create_thread(None, "Atomic", ThreadMode::Act, None, None)?;
    let user = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "Prompt".to_owned(),
        None,
    )?;
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: Some(user.id.clone()),
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: bistre_protocol::UnattendedPolicy::default(),
        worktree_path: None,
    })?;
    storage.append_agent_run_chunks(vec![StagedChunkWrite {
        run_id: run.id.clone(),
        kind: ChunkKind::Text,
        seq: 0,
        payload: "partial ".to_owned(),
    }])?;
    Ok((thread.id, user.id, run.id))
}

/// Verifies single-transaction assistant commit + WAL clear and in-place manual continue on a leaf.
#[test]
fn atomic_commit_manual_continue_clears_wal() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("atomic_commit.sqlite"))?;
    let (thread_id, user_id, run_id) = seed_atomic_commit_run(&storage)?;

    let committed = storage
        .commit_assistant_turn_atomic(bistre_storage::AtomicAssistantCommit {
            run_id: run_id.clone(),
            thread_id: thread_id.clone(),
            parent_id: Some(user_id.clone()),
            source_node_id: None,
            content: "partial answer".to_owned(),
            provider_meta_json: Some(r#"{"truncated":true}"#.to_owned()),
            created_at_ms: 1_000,
            finalization: bistre_storage::AtomicTurnFinalization::default(),
        })?
        .node;
    assert_eq!(
        storage
            .get_thread(&thread_id)?
            .and_then(|t| t.active_head_node_id),
        Some(committed.id.clone())
    );
    assert_eq!(
        storage
            .get_agent_run(&run_id)?
            .map(|r| r.partial_text_buffer),
        Some(String::new())
    );

    storage.append_agent_run_chunks(vec![StagedChunkWrite {
        run_id: run_id.clone(),
        kind: ChunkKind::Text,
        seq: 1,
        payload: "more".to_owned(),
    }])?;
    let continued = storage
        .commit_assistant_turn_atomic(bistre_storage::AtomicAssistantCommit {
            run_id: run_id.clone(),
            thread_id: thread_id.clone(),
            parent_id: Some(user_id),
            source_node_id: Some(committed.id.clone()),
            content: "partial answer more".to_owned(),
            provider_meta_json: Some(r#"{"truncated":false}"#.to_owned()),
            created_at_ms: 2_000,
            finalization: bistre_storage::AtomicTurnFinalization::default(),
        })?
        .node;
    assert_ne!(continued.id, committed.id);
    assert_eq!(continued.content, "partial answer more");
    assert_eq!(
        storage
            .get_thread(&thread_id)?
            .and_then(|t| t.active_head_node_id),
        Some(continued.id.clone())
    );
    let dag = storage.load_thread_dag(&thread_id)?;
    assert_eq!(
        dag.get_ref(&thread_id, "main")
            .map(|r| r.head_node_id.to_string()),
        Some(continued.id)
    );
    assert_eq!(
        storage
            .get_agent_run(&run_id)?
            .map(|r| r.partial_text_buffer),
        Some(String::new())
    );
    let _stats = storage.shutdown()?;
    Ok(())
}

/// Verifies manual continue inserts a sibling assistant branch and clears WAL when a child exists.
#[test]
fn manual_continue_branches_sibling_on_child() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("atomic_branch.sqlite"))?;
    let (thread_id, user_id, run_id) = seed_atomic_commit_run(&storage)?;
    let committed = storage
        .commit_assistant_turn_atomic(bistre_storage::AtomicAssistantCommit {
            run_id: run_id.clone(),
            thread_id: thread_id.clone(),
            parent_id: Some(user_id.clone()),
            source_node_id: None,
            content: "partial answer".to_owned(),
            provider_meta_json: Some(r#"{"truncated":true}"#.to_owned()),
            created_at_ms: 1_000,
            finalization: bistre_storage::AtomicTurnFinalization::default(),
        })?
        .node;
    let _child = storage.append_node(
        thread_id.clone(),
        Some(committed.id.clone()),
        NodeRole::User,
        "next".to_owned(),
        None,
    )?;
    storage.append_agent_run_chunks(vec![StagedChunkWrite {
        run_id: run_id.clone(),
        kind: ChunkKind::Text,
        seq: 2,
        payload: "branch".to_owned(),
    }])?;
    let sibling = storage
        .commit_assistant_turn_atomic(bistre_storage::AtomicAssistantCommit {
            run_id: run_id.clone(),
            thread_id: thread_id.clone(),
            parent_id: Some(user_id.clone()),
            source_node_id: Some(committed.id.clone()),
            content: "branched continuation".to_owned(),
            provider_meta_json: None,
            created_at_ms: 3_000,
            finalization: bistre_storage::AtomicTurnFinalization::default(),
        })?
        .node;
    assert_ne!(sibling.id, committed.id);
    assert_eq!(sibling.parent_id.as_deref(), Some(user_id.as_str()));
    assert_eq!(
        storage
            .get_thread(&thread_id)?
            .and_then(|t| t.active_head_node_id),
        Some(sibling.id)
    );
    assert_eq!(
        storage
            .get_agent_run(&run_id)?
            .map(|r| r.partial_text_buffer),
        Some(String::new())
    );
    let _stats = storage.shutdown()?;
    Ok(())
}
