//! Unit tests for `harness.rs`.

use super::*;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn oversized_step_output_spills_to_overflow_blob_and_hydrates_lazily() {
    let small = "{\"ok\":true}".to_owned();
    assert_eq!(spill_step_output(small.clone()), (small, None));
    let big = format!(
        "{{\"text\":\"{}\"}}",
        "x".repeat(MAX_INLINE_STEP_OUTPUT_BYTES + 10)
    );
    let (inline, blob) = spill_step_output(big.clone());
    assert!(inline.len() < 8 * 1024);
    assert!(inline.contains("\"overflow\":true"));
    assert_eq!(blob.map(String::from_utf8), Some(Ok(big)));
}

#[test]
fn spilled_step_output_round_trips_through_v8_schema() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("v8.sqlite"))?;
    let thread = storage.create_thread(None, "Spill", ThreadMode::Act, None, None)?;
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id,
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    let step = storage.record_run_step(
        run.id.clone(),
        0,
        RunStepKind::ToolCall,
        "shell".to_owned(),
        ToolRiskTier::Tier2ExternalSideEffect,
        "k0".to_owned(),
        "running".to_owned(),
        "{}".to_owned(),
        "{}".to_owned(),
        0,
        None,
    )?;
    let big = format!(
        "{{\"stdout\":\"{}\"}}",
        "y".repeat(MAX_INLINE_STEP_OUTPUT_BYTES * 2)
    );
    assert!(
        storage
            .complete_run_step(step.id.clone(), "completed".to_owned(), big.clone(), 5)
            .is_ok()
    );
    let listed = storage.list_run_steps(&run.id);
    assert!(listed.is_ok_and(|steps| {
        steps
            .first()
            .is_some_and(|s| s.output_json.len() < 8 * 1024)
    }));
    let conn = storage.open_reader()?;
    let overflow: Option<Vec<u8>> = conn.query_row(
        "SELECT result_overflow FROM run_steps WHERE id = ?1",
        [&step.id],
        |r| r.get(0),
    )?;
    assert_eq!(
        overflow.map(|b| String::from_utf8_lossy(&b).into_owned()),
        Some(big)
    );
    Ok(())
}

#[test]
fn corrupt_event_log_row_is_skipped_without_truncating_replay() -> TestResult {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("events.db");
    let storage = StorageHandle::open(&db_path)?;
    let ev = |ms| EngineEvent::DraftSaved {
        thread_id: "t1".to_owned(),
        updated_at_ms: ms,
    };
    let c1 = storage.append_engine_event_log(Some("t1".to_owned()), &ev(1))?;
    // Inject a corrupt JSON row directly between two valid rows.
    crate::durability::open_writer_connection(&db_path, false)?.execute(
        "INSERT INTO engine_events_log (thread_id, event_json, created_at_ms) VALUES ('t1', '{bad json', 2)",
        [],
    )?;
    let c3 = storage.append_engine_event_log(Some("t1".to_owned()), &ev(3))?;
    let page = storage.read_engine_events_after(0, 2)?;
    assert_eq!(page.len(), 2);
    assert_eq!(page.first().map(|e| e.cursor), Some(c1));
    assert_eq!(page.get(1).map(|e| e.cursor), Some(c3));
    Ok(())
}

#[test]
fn forward_version_unknown_event_log_row_is_skipped_benignly() -> TestResult {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("forward_events.db");
    let storage = StorageHandle::open(&db_path)?;
    let ev = |ms| EngineEvent::DraftSaved {
        thread_id: "t1".to_owned(),
        updated_at_ms: ms,
    };
    let c1 = storage.append_engine_event_log(Some("t1".to_owned()), &ev(1))?;
    crate::durability::open_writer_connection(&db_path, false)?.execute(
        "INSERT INTO engine_events_log (thread_id, event_json, created_at_ms) VALUES ('t1', '{\"kind\":\"future_event_variant\",\"payload\":123}', 2)",
        [],
    )?;
    let c3 = storage.append_engine_event_log(Some("t1".to_owned()), &ev(3))?;
    let page = storage.read_engine_events_after(0, 10)?;
    assert_eq!(page.len(), 2);
    assert_eq!(page.first().map(|e| e.cursor), Some(c1));
    assert_eq!(page.get(1).map(|e| e.cursor), Some(c3));
    Ok(())
}
