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
fn list_cron_jobs_round_trips_use_worktree_and_enabled_flags() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("cron-flags.sqlite"))?;
    let enabled_only = storage.upsert_cron_job(CronJobRecord {
        id: "cron-enabled-only".to_owned(),
        name: "Enabled without worktree".to_owned(),
        workspace_id: DEFAULT_WORKSPACE_ID.to_owned(),
        assistant_id: DEFAULT_ASSISTANT_ID.to_owned(),
        schedule_expr: "every 1h".to_owned(),
        prompt: "check".to_owned(),
        mode: ThreadMode::Act,
        unattended_policy: UnattendedPolicy::default(),
        use_worktree: false,
        enabled: true,
        next_run_ms: 1000,
        last_run_id: None,
        last_status: "idle".to_owned(),
    })?;
    let worktree_disabled = storage.upsert_cron_job(CronJobRecord {
        id: "cron-worktree-disabled".to_owned(),
        name: "Disabled with worktree".to_owned(),
        workspace_id: DEFAULT_WORKSPACE_ID.to_owned(),
        assistant_id: DEFAULT_ASSISTANT_ID.to_owned(),
        schedule_expr: "every 2h".to_owned(),
        prompt: "audit".to_owned(),
        mode: ThreadMode::Plan,
        unattended_policy: UnattendedPolicy::DenyTier2AndContinue,
        use_worktree: true,
        enabled: false,
        next_run_ms: 2000,
        last_run_id: None,
        last_status: "idle".to_owned(),
    })?;

    let jobs = storage.list_cron_jobs()?;
    let first = jobs
        .iter()
        .find(|j| j.id == enabled_only.id)
        .ok_or("missing enabled_only job")?;
    assert!(!first.use_worktree);
    assert!(first.enabled);

    let second = jobs
        .iter()
        .find(|j| j.id == worktree_disabled.id)
        .ok_or("missing worktree_disabled job")?;
    assert!(second.use_worktree);
    assert!(!second.enabled);
    Ok(())
}
