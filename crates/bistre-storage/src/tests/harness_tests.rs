//! Unit tests for `harness.rs`.

use super::*;
use crate::{DEFAULT_ASSISTANT_ID, DEFAULT_WORKSPACE_ID};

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
fn cron_job_row_round_trips_boolean_flags() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("cron.sqlite"))?;
    let enabled_with_worktree = storage.upsert_cron_job(CronJobRecord {
        id: "cron-enabled".to_owned(),
        name: "Enabled worktree job".to_owned(),
        workspace_id: DEFAULT_WORKSPACE_ID.to_owned(),
        assistant_id: DEFAULT_ASSISTANT_ID.to_owned(),
        schedule_expr: "0 * * * *".to_owned(),
        prompt: "Audit".to_owned(),
        mode: ThreadMode::Act,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        use_worktree: true,
        enabled: true,
        next_run_ms: 100,
        last_run_id: None,
        last_status: "idle".to_owned(),
    })?;
    let disabled_no_worktree = storage.upsert_cron_job(CronJobRecord {
        id: "cron-disabled".to_owned(),
        name: "Disabled direct job".to_owned(),
        workspace_id: DEFAULT_WORKSPACE_ID.to_owned(),
        assistant_id: DEFAULT_ASSISTANT_ID.to_owned(),
        schedule_expr: "30 * * * *".to_owned(),
        prompt: "Check".to_owned(),
        mode: ThreadMode::Act,
        unattended_policy: UnattendedPolicy::DenyTier2AndContinue,
        use_worktree: false,
        enabled: false,
        next_run_ms: 200,
        last_run_id: None,
        last_status: "idle".to_owned(),
    })?;

    let jobs = storage.list_cron_jobs()?;
    assert_eq!(jobs.len(), 2);
    let first = jobs
        .iter()
        .find(|j| j.id == enabled_with_worktree.id)
        .ok_or("missing enabled cron job")?;
    assert!(first.use_worktree);
    assert!(first.enabled);
    let second = jobs
        .iter()
        .find(|j| j.id == disabled_no_worktree.id)
        .ok_or("missing disabled cron job")?;
    assert!(!second.use_worktree);
    assert!(!second.enabled);
    Ok(())
}
