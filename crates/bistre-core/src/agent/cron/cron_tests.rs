//! Unit & async tests for `agent/cron.rs`, `cron/schedule.rs`, and `cron/worktree.rs`
//! (`3B D4-6`, `D4-7`).

use bistre_protocol::{
    BistreError, CronJobRecord, CronJobStatus, DiagnosticKey, RunStatus, ThreadMode,
    UnattendedPolicy,
};
use bistre_storage::{AgentRunUpdate, CreateAgentRunParams, StorageHandle};
use tempfile::tempdir;

use super::*;
use crate::test_support::{MockServer, Scripted};
use bistre_protocol::civil_date::days_from_civil;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn utc(y: i64, mo: u32, d: u32, h: i64, mi: i64) -> i64 {
    (days_from_civil(y, mo, d) * 1440 + h * 60 + mi) * 60_000
}

fn sample_job(name: &str, schedule_expr: &str, prompt: &str, next_run_ms: i64) -> CronJobRecord {
    CronJobRecord {
        id: String::new(),
        name: name.to_owned(),
        workspace_id: "default".to_owned(),
        assistant_id: "default_assistant".to_owned(),
        schedule_expr: schedule_expr.to_owned(),
        prompt: prompt.to_owned(),
        mode: ThreadMode::Act,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        use_worktree: false,
        enabled: true,
        next_run_ms,
        last_run_id: None,
        last_status: CronJobStatus::Idle,
    }
}

#[test]
fn all_five_cron_fields_slash_one_dom_dow_semantics_are_honoured() -> TestResult {
    // Saturday 2026-11-28 10:00 UTC.
    let sat = utc(2026, 11, 28, 10, 0);
    assert_eq!(
        compute_next_run_unix_ms("30 9 * * 1-5", sat)?,
        utc(2026, 11, 30, 9, 30)
    );
    assert_eq!(
        compute_next_run_unix_ms("0 0 1 * *", sat)?,
        utc(2026, 12, 1, 0, 0)
    );
    assert_eq!(
        compute_next_run_unix_ms("0 12 29 2 *", sat)?,
        utc(2028, 2, 29, 12, 0)
    );
    // Restricted DOM + restricted DOW: 13th OR Friday (Friday 2026-12-04 comes first).
    assert_eq!(
        compute_next_run_unix_ms("0 0 13 * 5", sat)?,
        utc(2026, 12, 4, 0, 0)
    );
    // `*/1` DOM is unrestricted: `0 9 */1 * 1` runs ONLY on Mondays (2026-11-30), NOT Sunday!
    assert_eq!(
        compute_next_run_unix_ms("0 9 */1 * 1", sat)?,
        utc(2026, 11, 30, 9, 0)
    );
    // `*/1` DOW is unrestricted: `0 9 13 * */1` runs ONLY on the 13th (2026-12-13), NOT Sunday!
    assert_eq!(
        compute_next_run_unix_ms("0 9 13 * */1", sat)?,
        utc(2026, 12, 13, 9, 0)
    );
    assert_eq!(
        compute_next_run_unix_ms("15,45 8-18/2 * * 7", sat)?,
        utc(2026, 11, 29, 8, 15)
    );
    for bad in [
        "61 * * * *",
        "* * 32 * *",
        "* * * 13 *",
        "5-1 * * * *",
        "* * * * * *",
    ] {
        assert!(compute_next_run_unix_ms(bad, sat).is_err(), "{bad}");
    }
    Ok(())
}

#[test]
fn cron_timezone_handles_iana_offsets_spring_forward_fall_back_dst() -> TestResult {
    // Winter vs summer in Europe/Berlin (+01:00 in Jan, +02:00 in Jul).
    let jan = utc(2026, 1, 10, 7, 0);
    assert_eq!(
        compute_next_run_unix_ms("TZ=Europe/Berlin 0 9 * * *", jan)?,
        utc(2026, 1, 10, 8, 0)
    );
    let jul = utc(2026, 7, 10, 6, 0);
    assert_eq!(
        compute_next_run_unix_ms("CRON_TZ=Europe/Berlin 0 9 * * *", jul)?,
        utc(2026, 7, 10, 7, 0)
    );
    // Fixed UTC+05:30 offset.
    assert_eq!(
        compute_next_run_unix_ms("TZ=UTC+05:30 30 9 * * *", jan)?,
        utc(2026, 1, 11, 4, 0)
    );
    // Spring-forward in America/New_York: 2026-03-08 02:00 EST -> 03:00 EDT (07:00 UTC).
    // 02:30 local does not exist; runs once at 07:00 UTC (03:00 EDT), next day 06:30 UTC (02:30 EDT).
    let before_spring = utc(2026, 3, 8, 6, 30);
    let spring_run = compute_next_run_unix_ms("TZ=America/New_York 30 2 * * *", before_spring)?;
    assert_eq!(spring_run, utc(2026, 3, 8, 7, 0));
    assert_eq!(
        compute_next_run_unix_ms("TZ=America/New_York 30 2 * * *", spring_run)?,
        utc(2026, 3, 9, 6, 30)
    );
    // Fall-back in America/New_York: 2026-11-01 01:30 occurs at 05:30 UTC (EDT) & 06:30 UTC (EST).
    // Fires ONCE on the first occurrence (05:30 UTC), then advances to 2026-11-02 06:30 UTC!
    let before_fall = utc(2026, 11, 1, 5, 0);
    let fall_run = compute_next_run_unix_ms("TZ=America/New_York 30 1 * * *", before_fall)?;
    assert_eq!(fall_run, utc(2026, 11, 1, 5, 30));
    assert_eq!(
        compute_next_run_unix_ms("TZ=America/New_York 30 1 * * *", fall_run)?,
        utc(2026, 11, 2, 6, 30)
    );
    // Unknown timezone fails closed.
    assert!(compute_next_run_unix_ms("TZ=Mars/Olympus 0 9 * * *", jan).is_err());
    Ok(())
}

#[test]
fn non_overlap_claim_blocks_duplicate_launch_misfires_coalesce() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("cron.sqlite"))?;
    let t0 = utc(2026, 6, 1, 8, 0);
    // Job overdue by 10 hours (600 missed 1-minute slots after overnight sleep).
    let saved = storage.upsert_cron_job(sample_job(
        "Slow job",
        "every 1m",
        "Check",
        t0 - 10 * 3_600_000,
    ))?;

    let first = poll_due_cron_jobs_with_next_due(&storage, t0)?;
    assert_eq!(
        first.due_jobs.len(),
        1,
        "10 hours of missed slots coalesce to 1 run"
    );
    assert_eq!(first.next_due_ms, Some(t0 + 60_000));
    let claimed = first.due_jobs.first().ok_or("claimed job")?;
    assert_eq!(claimed.job.last_status, CronJobStatus::Started);
    assert_eq!(claimed.job.next_run_ms, t0 + 60_000);

    // 1 minute later while still running (in-memory claim + durable active run): MUST NOT overlap!
    let thread = storage.create_thread(None, "Slow job", ThreadMode::Act, None, None)?;
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 5,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    storage.update_cron_job_run_state(
        saved.id.clone(),
        Some(thread.id.clone()),
        CronJobStatus::Started,
    )?;

    let t1 = t0 + 60_000;
    let during_run = poll_due_cron_jobs_with_next_due(&storage, t1)?;
    assert_eq!(during_run.due_jobs.len(), 0);
    assert_eq!(during_run.next_due_ms, Some(t1 + 60_000));
    let mid = storage.list_cron_jobs()?.into_iter().next().ok_or("job")?;
    assert_eq!(mid.next_run_ms, t1 + 60_000);
    assert_eq!(mid.last_status, CronJobStatus::Started);

    // Once the run transitions to Failed, polling reconciles job out of "started" -> "failed:*".
    storage.update_agent_run(
        run.id,
        AgentRunUpdate {
            status: Some(RunStatus::Failed),
            error_key: Some(Some(
                DiagnosticKey::ProviderRequestFailed.as_key().to_owned(),
            )),
            ..AgentRunUpdate::default()
        },
    )?;
    let after_fail = poll_due_cron_jobs_with_next_due(&storage, t1)?;
    assert_eq!(after_fail.due_jobs.len(), 0);
    assert_eq!(after_fail.next_due_ms, Some(t1 + 60_000));
    let settled = storage.list_cron_jobs()?.into_iter().next().ok_or("job")?;
    assert_eq!(
        settled.last_status,
        CronJobStatus::Failed(Some("diag.provider.request_failed".to_owned()))
    );
    Ok(())
}

#[test]
fn a_bad_schedule_turns_its_job_off() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("cron.sqlite"))?;
    let now = 1_700_000_000_000_i64;
    storage.upsert_cron_job(sample_job("Broken", "99 * * * *", "x", now - 1))?;
    let outcome = poll_due_cron_jobs_with_next_due(&storage, now)?;
    assert_eq!(outcome.due_jobs.len(), 0);
    assert_eq!(outcome.next_due_ms, None);
    let job = storage.list_cron_jobs()?.into_iter().next().ok_or("job")?;
    assert!(!job.enabled && job.last_status == CronJobStatus::InvalidSchedule);
    Ok(())
}

#[tokio::test]
async fn positive_cron_worktree_pruning_never_touches_manual_or_active() -> TestResult {
    let data = tempdir()?;
    let src = tempdir()?;
    bistre_protocol::atomic_write_bytes(&src.path().join("file.txt"), b"hello")?;
    let storage = StorageHandle::open(data.path().join("cron.sqlite"))?;

    // Create 3 registered cron worktrees: #0 completed (oldest), #1 active run, #2 completed (newest).
    let active_thread = storage.create_thread(None, "Active cron", ThreadMode::Act, None, None)?;
    let wt0 =
        create_isolated_cron_worktree(&storage, data.path(), src.path(), "j0", "t-old").await?;
    let wt1 =
        create_isolated_cron_worktree(&storage, data.path(), src.path(), "j1", &active_thread.id)
            .await?;
    let wt2 =
        create_isolated_cron_worktree(&storage, data.path(), src.path(), "j2", "t-new").await?;
    storage.create_agent_run(CreateAgentRunParams {
        thread_id: active_thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 5,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: Some(wt1.display().to_string()),
    })?;

    let root = cron_worktrees_root(data.path());
    // Unregistered manual/subagent folders MUST NEVER be touched (even with bistre-cron- prefix!).
    let manual_dir = data
        .path()
        .join("scheduled_worktrees")
        .join("manual-user-wt");
    let subagent_dir = root.join("wt-subagent-1");
    let unregistered_prefixed = root.join("bistre-cron-unregistered-manual");
    for d in [&manual_dir, &subagent_dir, &unregistered_prefixed] {
        std::fs::create_dir_all(d)?;
    }

    assert!(is_positive_cron_worktree_path(&wt0, &root));
    assert!(!is_positive_cron_worktree_path(&subagent_dir, &root));
    assert!(!is_positive_cron_worktree_path(&manual_dir, &root));

    let removed = prune_completed_cron_worktrees(&storage, data.path(), 1).await?;
    assert_eq!(
        removed, 1,
        "only the oldest completed registered cron worktree is pruned"
    );
    assert!(std::fs::symlink_metadata(&wt0).is_err());
    assert!(
        std::fs::symlink_metadata(&wt1).is_ok(),
        "active run worktree kept"
    );
    assert!(
        std::fs::symlink_metadata(&wt2).is_ok(),
        "newest completed kept"
    );
    assert!(
        std::fs::symlink_metadata(&manual_dir).is_ok(),
        "manual worktree untouched"
    );
    assert!(
        std::fs::symlink_metadata(&subagent_dir).is_ok(),
        "subagent worktree untouched"
    );
    assert!(
        std::fs::symlink_metadata(&unregistered_prefixed).is_ok(),
        "unregistered folder untouched"
    );
    Ok(())
}

#[tokio::test]
async fn cron_worktree_creation_fails_closed_transitions_async_failure() -> TestResult {
    let dir = tempdir()?;
    // 1. Fail-closed worktree creation when no workspace root is configured.
    let engine = InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let storage = engine.storage();
    let mut job = sample_job("Isolated fail", "every 5m", "Do work", 0);
    job.use_worktree = true;
    let saved = storage.upsert_cron_job(job)?;
    let err = engine
        .start_scheduled_run(saved.clone())
        .await
        .err()
        .ok_or("missing workspace root must fail closed when use_worktree=true")?;
    assert_eq!(err.key, DiagnosticKey::StorageNotFound);
    assert_eq!(
        err.detail_code.as_deref(),
        Some("cron_workspace_root_missing")
    );
    let after_fail = storage.list_cron_jobs()?.into_iter().next().ok_or("job")?;
    assert!(
        matches!(after_fail.last_status, CronJobStatus::Failed(Some(_))),
        "failed start must not remain started: {:?}",
        after_fail.last_status
    );

    // 2. Async provider failure (HTTP 401) transitions job cleanly out of "started" -> "failed:*".
    let server = MockServer::start(vec![Scripted::status(401)]).await?;
    let prov = engine
        .create_provider(
            "Local".to_owned(),
            bistre_protocol::ProviderDialect::CustomOpenAi,
            format!("{}/v1", server.base()),
            "test-chat-model".to_owned(),
            String::new(),
            String::new(),
            Some("k".to_owned()),
        )
        .await?;
    let mut settings = storage.load_settings()?;
    settings.active_provider_id = prov.id;
    "test-chat-model".clone_into(&mut settings.active_model_id);
    storage.save_settings(settings)?;

    let mut async_job = sample_job("Async fail", "every 5m", "Trigger 401", 0);
    async_job.use_worktree = false;
    let saved_async = storage.upsert_cron_job(async_job)?;
    let mut rx = engine.subscribe_events();
    let tid = engine.start_scheduled_run(saved_async.clone()).await?;
    let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
    while tokio::time::Instant::now() < deadline {
        let Ok(ev) = tokio::time::timeout(std::time::Duration::from_millis(200), rx.recv()).await
        else {
            continue;
        };
        if matches!(ev, Ok(EngineEvent::RunFinished { ref thread_id, .. }) if thread_id == &tid) {
            break;
        }
    }
    // Wait briefly for the watcher task to persist the terminal cron status.
    for _ in 0..20 {
        let row = storage
            .list_cron_jobs()?
            .into_iter()
            .find(|j| j.id == saved_async.id)
            .ok_or("async job")?;
        if row.last_status != CronJobStatus::Started {
            assert!(
                matches!(row.last_status, CronJobStatus::Failed(Some(_))),
                "expected failed terminal status, got {:?}",
                row.last_status
            );
            drop(server.finish().await);
            return Ok(());
        }
        tokio::time::sleep(std::time::Duration::from_millis(25)).await;
    }
    Err(BistreError::with_detail(DiagnosticKey::InternalError, "cron_stuck_started").into())
}

#[tokio::test]
async fn notify_cron_scheduler_wakes_waiter_immediately() {
    let wake = cron_wake_notify();
    let fut = wake.notified();
    tokio::pin!(fut);
    fut.as_mut().enable();
    notify_cron_scheduler();
    assert!(
        tokio::time::timeout(std::time::Duration::from_secs(1), fut)
            .await
            .is_ok()
    );
}

#[test]
fn poll_due_cron_jobs_next_due_returns_earliest_enabled_deadline() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("cron.sqlite"))?;
    let now = utc(2026, 6, 1, 10, 0);
    storage.upsert_cron_job(sample_job("Due", "every 5m", "Run now", now - 1_000))?;
    storage.upsert_cron_job(sample_job("Soon", "every 10m", "Run soon", now + 120_000))?;
    let mut disabled = sample_job("Disabled", "every 1m", "Skip", now + 10_000);
    disabled.enabled = false;
    storage.upsert_cron_job(disabled)?;

    let outcome = poll_due_cron_jobs_with_next_due(&storage, now)?;
    assert_eq!(outcome.due_jobs.len(), 1);
    assert_eq!(outcome.next_due_ms, Some(now + 120_000));
    Ok(())
}

#[tokio::test(flavor = "current_thread")]
async fn prune_completed_cron_worktrees_runs_off_worker_skips_write() -> TestResult {
    let data = tempdir()?;
    let src = tempdir()?;
    bistre_protocol::atomic_write_bytes(&src.path().join("file.txt"), b"hello")?;
    let storage = StorageHandle::open(data.path().join("cron.sqlite"))?;

    let wt = create_isolated_cron_worktree(&storage, data.path(), src.path(), "j0", "t0").await?;
    let writes_before = storage.write_commit_count();

    // Quiescing the SQLite read pool blocks any read until `quiesce` is dropped by the
    // concurrent async task. If `prune_completed_cron_worktrees` ran SQLite reads on this
    // `current_thread` async worker, it would deadlock until the timeout.
    let quiesce = storage.quiesce_read_pool();
    let prune_fut = prune_completed_cron_worktrees(&storage, data.path(), MAX_SCHEDULED_WORKTREES);
    let release_fut = async move {
        tokio::task::yield_now().await;
        tokio::task::yield_now().await;
        drop(quiesce);
    };
    let (removed_res, ()) = tokio::time::timeout(std::time::Duration::from_secs(5), async move {
        tokio::join!(prune_fut, release_fut)
    })
    .await?;
    assert_eq!(removed_res?, 0);
    assert_eq!(
        storage.write_commit_count(),
        writes_before,
        "prune must perform zero SQLite writes when removed == 0"
    );
    assert!(std::fs::symlink_metadata(&wt).is_ok());
    Ok(())
}

#[test]
fn recurring_second_fire_clears_last_run_id_preserves_claim() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("cron.sqlite"))?;
    let t0 = utc(2026, 6, 1, 9, 0);
    let saved = storage.upsert_cron_job(sample_job("Recurring", "every 1m", "Ping", t0))?;

    // First fire completes and records its thread ID in `last_run_id`.
    let first = poll_due_cron_jobs_with_next_due(&storage, t0)?;
    assert_eq!(first.due_jobs.len(), 1);
    let thread1 = storage.create_thread(None, "Recurring", ThreadMode::Act, None, None)?;
    let run1 = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread1.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 5,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    storage.update_agent_run(
        run1.id,
        AgentRunUpdate {
            status: Some(RunStatus::Completed),
            ..AgentRunUpdate::default()
        },
    )?;
    storage.update_cron_job_run_state(
        saved.id.clone(),
        Some(thread1.id),
        CronJobStatus::Completed,
    )?;
    drop(first);

    // Second fire claims the job; `last_run_id` must be cleared so reconciliation cannot inspect run1.
    let t1 = t0 + 60_000;
    let second = poll_due_cron_jobs_with_next_due(&storage, t1)?;
    assert_eq!(second.due_jobs.len(), 1);
    let claimed = second.due_jobs.first().ok_or("second claimed job")?;
    assert_eq!(claimed.job.last_status, CronJobStatus::Started);
    assert_eq!(claimed.job.last_run_id, None);

    // Polling again before `start_claimed_run_inner` persists the new thread ID must keep
    // `last_status == "started"` and block overlapping launches while the claim is held.
    let t2 = t1 + 60_000;
    let overlap_poll = poll_due_cron_jobs_with_next_due(&storage, t2)?;
    assert_eq!(overlap_poll.due_jobs.len(), 0);
    let mid = storage.list_cron_jobs()?.into_iter().next().ok_or("job")?;
    assert_eq!(mid.last_status, CronJobStatus::Started);
    assert_eq!(mid.last_run_id, None);

    // Simulating a daemon restart (in-memory claim lost) before thread ID persistence transitions
    // the interrupted launch to `failed:interrupted`, never prematurely `completed`.
    drop(second);
    let after_restart = poll_due_cron_jobs_with_next_due(&storage, t2)?;
    assert_eq!(after_restart.due_jobs.len(), 0);
    let settled = storage.list_cron_jobs()?.into_iter().next().ok_or("job")?;
    assert_eq!(
        settled.last_status,
        CronJobStatus::Failed(Some("interrupted".to_owned()))
    );
    assert_eq!(settled.last_run_id, None);
    Ok(())
}

#[test]
fn terminal_settlement_releases_claim_atomically_prunes_stale() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("cron.sqlite"))?;
    let t0 = utc(2026, 6, 1, 11, 0);
    let saved = storage.upsert_cron_job(sample_job("Atomic settle", "every 1m", "Ping", t0))?;

    // 1. Atomic settlement releases the claim before/with terminal SQLite status, so an immediate
    // poll at the next due slot never sees a stale claim or silently advances `next_run_ms`.
    let first = poll_due_cron_jobs_with_next_due(&storage, t0)?;
    assert_eq!(first.due_jobs.len(), 1);
    let first_token = first.due_jobs.first().ok_or("first job")?.claim_token();
    assert!(CRON_CLAIMS.has_claim(&storage, &saved.id));

    let thread = storage.create_thread(None, "Atomic settle", ThreadMode::Act, None, None)?;
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 5,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    CRON_CLAIMS.record_started(&storage, saved.id.clone(), first_token, thread.id.clone());
    storage.update_agent_run(
        run.id,
        AgentRunUpdate {
            status: Some(RunStatus::Completed),
            ..AgentRunUpdate::default()
        },
    )?;
    assert!(CRON_CLAIMS.settle_if_terminal(&storage, &saved.id, first_token, &thread.id));
    assert!(!CRON_CLAIMS.has_claim(&storage, &saved.id));
    drop(first);

    let t1 = t0 + 60_000;
    let second = poll_due_cron_jobs_with_next_due(&storage, t1)?;
    assert_eq!(second.due_jobs.len(), 1);
    assert_eq!(second.next_due_ms, Some(t1 + 60_000));

    // 2. Even if SQLite transitions to a terminal status outside `CRON_CLAIMS`, polling must prune
    // the stale in-memory claim rather than skipping the due run and advancing `next_run_ms`.
    storage.update_cron_job_run_state(
        saved.id.clone(),
        Some(thread.id),
        CronJobStatus::Completed,
    )?;
    let t2 = t1 + 60_000;
    let third = poll_due_cron_jobs_with_next_due(&storage, t2)?;
    assert_eq!(third.due_jobs.len(), 1);
    assert_eq!(third.next_due_ms, Some(t2 + 60_000));
    drop(second);

    // 3. Disabling an in-flight claimed job preserves its live claim during reconciliation,
    // while settling or deleting the job prunes it.
    let mut disabled = third.due_jobs.first().ok_or("third job")?.job.clone();
    disabled.enabled = false;
    storage.upsert_cron_job(disabled)?;
    let after_disable = poll_due_cron_jobs_with_next_due(&storage, t2 + 60_000)?;
    assert_eq!(after_disable.due_jobs.len(), 0);
    assert!(CRON_CLAIMS.has_claim(&storage, &saved.id));
    drop(third);
    assert!(!CRON_CLAIMS.has_claim(&storage, &saved.id));

    let mut reenabled = storage.list_cron_jobs()?.into_iter().next().ok_or("job")?;
    reenabled.enabled = true;
    reenabled.last_status = CronJobStatus::Completed;
    storage.upsert_cron_job(reenabled)?;
    let fourth = poll_due_cron_jobs_with_next_due(&storage, t2 + 60_000)?;
    assert_eq!(fourth.due_jobs.len(), 1);
    assert!(CRON_CLAIMS.has_claim(&storage, &saved.id));

    storage.delete_cron_job(saved.id.clone())?;
    let after_delete = poll_due_cron_jobs_with_next_due(&storage, t2 + 120_000)?;
    assert_eq!(after_delete.due_jobs.len(), 0);
    assert!(!CRON_CLAIMS.has_claim(&storage, &saved.id));
    drop(fourth);
    Ok(())
}

fn sample_run_record(
    status: RunStatus,
    error_key: Option<&str>,
) -> bistre_protocol::AgentRunRecord {
    bistre_protocol::AgentRunRecord {
        id: "run-1".to_owned(),
        thread_id: "thread-1".to_owned(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        status,
        step_index: 0,
        max_steps: 5,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
        retry_after_ms: None,
        last_heartbeat_ms: 0,
        partial_text_buffer: String::new(),
        partial_thinking_buffer: String::new(),
        cost_micros: bistre_protocol::MoneyMicros::ZERO,
        error_key: error_key.map(str::to_owned),
        created_at_ms: 0,
        updated_at_ms: 0,
        spawn_depth: 0,
        worktree_owner: None,
        held_by: None,
        stop_reason: None,
        base_commit_sha: None,
        conflict_diff: None,
        profile_name: None,
    }
}

#[test]
fn classify_run_for_cron_maps_all_run_statuses_exhaustively() {
    let active = [
        RunStatus::Running,
        RunStatus::WaitingApproval,
        RunStatus::WaitingForTasks,
        RunStatus::BackoffWait,
        RunStatus::SleepPaused,
        RunStatus::IndeterminateHalt,
    ];
    for status in active {
        assert_eq!(
            classify_run_for_cron(&sample_run_record(status, None)),
            CronRunOutcome::Active,
            "{status:?} must classify as Active"
        );
    }

    let settled = [
        (RunStatus::Completed, None, "completed"),
        (RunStatus::Cancelled, None, "cancelled"),
        (RunStatus::Incomplete, None, "failed:incomplete"),
        (RunStatus::Incomplete, Some("   "), "failed:incomplete"),
        (
            RunStatus::Incomplete,
            Some(" diag.provider.max_tokens "),
            "failed:diag.provider.max_tokens",
        ),
        (RunStatus::Interrupted, None, "interrupted"),
        (RunStatus::Interrupted, Some("  "), "interrupted"),
        (
            RunStatus::Interrupted,
            Some(" diag.provider.stream_broken "),
            "interrupted:diag.provider.stream_broken",
        ),
        (RunStatus::Stopped, None, "stopped"),
        (RunStatus::ReviewPending, None, "review_pending"),
        (RunStatus::ConflictPreserved, None, "conflict_preserved"),
        (RunStatus::Failed, None, "failed"),
        (RunStatus::Failed, Some("  "), "failed"),
        (
            RunStatus::Failed,
            Some(" diag.provider.request_failed "),
            "failed:diag.provider.request_failed",
        ),
    ];
    assert_eq!(active.len() + 8, 14);
    for (status, error_key, expected) in settled {
        let outcome = classify_run_for_cron(&sample_run_record(status, error_key));
        assert_eq!(
            CronJobStatus::try_parse(expected).map(CronRunOutcome::Settled),
            Some(outcome.clone())
        );
        if let CronRunOutcome::Settled(label) = outcome {
            assert!(
                !label.is_inflight(),
                "settled status {label:?} for {status:?} must not be inflight"
            );
        }
    }
}

const UNWEDGED_STATUS_CASES: [(RunStatus, Option<&str>, &str); 5] = [
    (RunStatus::Interrupted, None, "interrupted"),
    (
        RunStatus::Interrupted,
        Some("diag.provider.stream_broken"),
        "interrupted:diag.provider.stream_broken",
    ),
    (RunStatus::Stopped, None, "stopped"),
    (RunStatus::ReviewPending, None, "review_pending"),
    (RunStatus::ConflictPreserved, None, "conflict_preserved"),
];

#[test]
fn settle_if_terminal_unwedges_non_active_statuses_allows_next_tick() -> TestResult {
    let t0 = utc(2026, 6, 1, 12, 0);
    for (status, error_key, expected) in UNWEDGED_STATUS_CASES {
        let dir = tempdir()?;
        let storage = StorageHandle::open(dir.path().join("cron.sqlite"))?;
        let saved = storage.upsert_cron_job(sample_job("Settle proof", "every 1m", "Ping", t0))?;

        let first = poll_due_cron_jobs_with_next_due(&storage, t0)?;
        assert_eq!(first.due_jobs.len(), 1);
        let first_token = first.due_jobs.first().ok_or("first job")?.claim_token();
        assert!(CRON_CLAIMS.has_claim(&storage, &saved.id));

        let thread = storage.create_thread(None, "Settle proof", ThreadMode::Act, None, None)?;
        let run = storage.create_agent_run(CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: None,
            mode: ThreadMode::Act,
            max_steps: 5,
            unattended_policy: UnattendedPolicy::PauseAndNotify,
            worktree_path: None,
        })?;
        CRON_CLAIMS.record_started(&storage, saved.id.clone(), first_token, thread.id.clone());
        storage.update_agent_run(
            run.id,
            AgentRunUpdate {
                status: Some(status),
                error_key: error_key.map(|k| Some(k.to_owned())),
                ..AgentRunUpdate::default()
            },
        )?;

        assert!(CRON_CLAIMS.settle_if_terminal(&storage, &saved.id, first_token, &thread.id));
        assert!(!CRON_CLAIMS.has_claim(&storage, &saved.id));
        drop(first);
        let settled = storage.list_cron_jobs()?.into_iter().next().ok_or("job")?;
        assert_eq!(settled.last_status.to_storage_string(), expected);
        assert!(!settled.last_status.is_inflight());

        let next = poll_due_cron_jobs_with_next_due(&storage, t0 + 60_000)?;
        assert_eq!(next.due_jobs.len(), 1);
        drop(next);
    }
    Ok(())
}

#[test]
fn poll_reconciliation_unwedges_non_active_statuses_allows_next() -> TestResult {
    let t0 = utc(2026, 6, 1, 13, 0);
    for (status, error_key, expected) in UNWEDGED_STATUS_CASES {
        let dir = tempdir()?;
        let storage = StorageHandle::open(dir.path().join("cron.sqlite"))?;
        let saved =
            storage.upsert_cron_job(sample_job("Reconcile proof", "every 1m", "Ping", t0))?;

        let first = poll_due_cron_jobs_with_next_due(&storage, t0)?;
        assert_eq!(first.due_jobs.len(), 1);
        let first_token = first.due_jobs.first().ok_or("first job")?.claim_token();
        assert!(CRON_CLAIMS.has_claim(&storage, &saved.id));

        let thread = storage.create_thread(None, "Reconcile proof", ThreadMode::Act, None, None)?;
        let run = storage.create_agent_run(CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: None,
            mode: ThreadMode::Act,
            max_steps: 5,
            unattended_policy: UnattendedPolicy::PauseAndNotify,
            worktree_path: None,
        })?;
        CRON_CLAIMS.record_started(&storage, saved.id.clone(), first_token, thread.id.clone());
        storage.update_agent_run(
            run.id,
            AgentRunUpdate {
                status: Some(status),
                error_key: error_key.map(|k| Some(k.to_owned())),
                ..AgentRunUpdate::default()
            },
        )?;

        let reconciled = poll_due_cron_jobs_with_next_due(&storage, t0 + 1_000)?;
        assert_eq!(reconciled.due_jobs.len(), 0);
        assert!(!CRON_CLAIMS.has_claim(&storage, &saved.id));
        drop(first);
        let settled = storage.list_cron_jobs()?.into_iter().next().ok_or("job")?;
        assert_eq!(settled.last_status.to_storage_string(), expected);
        assert!(!settled.last_status.is_inflight());

        let next = poll_due_cron_jobs_with_next_due(&storage, t0 + 60_000)?;
        assert_eq!(next.due_jobs.len(), 1);
        drop(next);
    }
    Ok(())
}

#[test]
fn cron_schedule_fails_closed_interval_overflow_extreme() {
    assert!(compute_next_run_unix_ms("every 999999999999999d", 1_000).is_err());
    assert!(compute_next_run_unix_ms("every 10s", i64::MAX - 1_000).is_err());
    assert!(compute_next_run_unix_ms("* * * * *", i64::MAX).is_err());
    assert!(compute_next_run_unix_ms("TZ=America/New_York * * * * *", i64::MAX).is_err());
    assert!(compute_next_run_unix_ms("TZ= * * * * *", 1_700_000_000_000).is_err());
    assert!(compute_next_run_unix_ms("TZ=Mars/Olympus * * * * *", 1_700_000_000_000).is_err());
    assert!(compute_next_run_unix_ms("TZ=UTC", 1_700_000_000_000).is_err());
}

#[test]
fn cron_prod_files_stay_within_450_sloc_budget() -> TestResult {
    let manifest = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    for rel in [
        "src/agent/cron.rs",
        "src/agent/cron/coordinator.rs",
        "src/agent/cron/schedule.rs",
        "src/agent/cron/tz.rs",
    ] {
        let src = bistre_protocol::read_bounded_to_string(&manifest.join(rel), 16 * 1024 * 1024)?;
        let sloc = src
            .lines()
            .filter(|l| {
                let t = l.trim();
                !t.is_empty() && !t.starts_with("//")
            })
            .count();
        assert!(
            (30..=450).contains(&sloc),
            "{rel}: {sloc} prod SLOC (expected 30..=450)"
        );
    }
    Ok(())
}

async fn configure_gated_provider(
    engine: &InProcessEngine,
) -> Result<
    (
        Arc<tokio::sync::Notify>,
        Arc<tokio::sync::Notify>,
        tokio::task::JoinHandle<()>,
    ),
    Box<dyn std::error::Error>,
> {
    use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let entered = Arc::new(tokio::sync::Notify::new());
    let release = Arc::new(tokio::sync::Notify::new());
    let entered_srv = Arc::clone(&entered);
    let release_srv = Arc::clone(&release);
    let server = crate::task_spawn::spawn_erased(async move {
        if let Ok((mut socket, _)) = listener.accept().await {
            let mut buf = [0_u8; 4096];
            let _read = socket.read(&mut buf).await;
            entered_srv.notify_waiters();
            release_srv.notified().await;
            let body = "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":null}]}\n\n\
data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n\
data: [DONE]\n\n";
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            let _wrote = socket.write_all(resp.as_bytes()).await;
        }
    });
    let prov = engine
        .create_provider(
            "Gated Local".to_owned(),
            bistre_protocol::ProviderDialect::CustomOpenAi,
            format!("http://{addr}/v1"),
            "test-chat-model".to_owned(),
            String::new(),
            String::new(),
            Some("k".to_owned()),
        )
        .await?;
    let storage = engine.storage();
    let mut settings = storage.load_settings()?;
    settings.active_provider_id = prov.id;
    "test-chat-model".clone_into(&mut settings.active_model_id);
    storage.save_settings(settings)?;
    Ok((entered, release, server))
}

async fn wait_for_cron_settled(
    storage: &StorageHandle,
    job_id: &str,
) -> Result<CronJobStatus, Box<dyn std::error::Error>> {
    for _ in 0..80 {
        let row = storage
            .list_cron_jobs()?
            .into_iter()
            .find(|j| j.id == job_id)
            .ok_or("cron job missing")?;
        if !row.last_status.is_inflight() {
            return Ok(row.last_status);
        }
        tokio::time::sleep(std::time::Duration::from_millis(25)).await;
    }
    Err(BistreError::with_detail(DiagnosticKey::InternalError, "cron_stuck_started").into())
}

#[tokio::test]
async fn concurrent_manual_start_rejects_overlap_without_mutating_state() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let (entered, release, server) = configure_gated_provider(&engine).await?;
    let storage = engine.storage();
    let saved = storage.upsert_cron_job(sample_job("Manual overlap", "every 5m", "Ping", 0))?;

    let (first, second) = tokio::join!(
        engine.start_scheduled_run(saved.clone()),
        engine.start_scheduled_run(saved.clone()),
    );
    let (winner_tid, err) = match (first, second) {
        (Ok(tid), Err(err)) | (Err(err), Ok(tid)) => (tid, err),
        (Ok(a), Ok(b)) => {
            return Err(format!("both concurrent runs started: {a} and {b}").into());
        }
        (Err(a), Err(b)) => {
            return Err(format!("both concurrent runs failed: {a:?} and {b:?}").into());
        }
    };
    assert_eq!(err.key, DiagnosticKey::RuntimeAlreadyRunning);
    tokio::time::timeout(std::time::Duration::from_secs(5), entered.notified()).await?;

    let threads = engine.list_threads(None).await?;
    assert_eq!(threads.len(), 1);
    let during = storage
        .list_cron_jobs()?
        .into_iter()
        .find(|j| j.id == saved.id)
        .ok_or("job")?;
    assert_eq!(during.last_status, CronJobStatus::Started);
    assert_eq!(during.last_run_id.as_deref(), Some(winner_tid.as_str()));

    release.notify_waiters();
    server.await?;
    assert_eq!(
        wait_for_cron_settled(&storage, &saved.id).await?,
        CronJobStatus::Completed
    );
    assert!(!CRON_CLAIMS.has_claim(&storage, &saved.id));
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn manual_start_rejected_while_scheduled_poll_holds_claim() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let (entered, release, server) = configure_gated_provider(&engine).await?;
    let storage = engine.storage();
    let t0 = utc(2026, 6, 2, 9, 0);
    let saved = storage.upsert_cron_job(sample_job("Poll vs manual", "every 5m", "Ping", t0))?;

    let polled = poll_due_cron_jobs_with_next_due(&storage, t0)?;
    assert_eq!(polled.due_jobs.len(), 1);
    let claimed = polled.due_jobs.into_iter().next().ok_or("claimed job")?;

    let pre_launch_err = engine
        .start_scheduled_run(saved.clone())
        .await
        .err()
        .ok_or("manual run must be rejected while poll claim is held")?;
    assert_eq!(pre_launch_err.key, DiagnosticKey::RuntimeAlreadyRunning);

    let tid = engine.start_claimed_run(claimed).await?;
    tokio::time::timeout(std::time::Duration::from_secs(5), entered.notified()).await?;

    let in_flight_err = engine
        .start_scheduled_run(saved.clone())
        .await
        .err()
        .ok_or("manual run must be rejected while scheduled run is active")?;
    assert_eq!(in_flight_err.key, DiagnosticKey::RuntimeAlreadyRunning);
    let mid = storage
        .list_cron_jobs()?
        .into_iter()
        .find(|j| j.id == saved.id)
        .ok_or("job")?;
    assert_eq!(mid.last_status, CronJobStatus::Started);
    assert_eq!(mid.last_run_id.as_deref(), Some(tid.as_str()));

    release.notify_waiters();
    server.await?;
    assert_eq!(
        wait_for_cron_settled(&storage, &saved.id).await?,
        CronJobStatus::Completed
    );
    assert!(!CRON_CLAIMS.has_claim(&storage, &saved.id));
    engine.shutdown().await?;
    Ok(())
}

#[test]
fn poll_during_manual_startup_window_avoids_run_missing() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("cron.sqlite"))?;
    let t0 = utc(2026, 6, 2, 10, 0);
    let saved = storage.upsert_cron_job(sample_job("Startup window", "every 1m", "Ping", t0))?;

    let guard = CRON_CLAIMS.try_acquire_manual(&storage, &saved.id)?;
    let thread = storage.create_thread(None, "Startup window", ThreadMode::Act, None, None)?;
    CRON_CLAIMS.record_started(
        &storage,
        saved.id.clone(),
        guard.claim_token(),
        thread.id.clone(),
    );

    // Poll between `record_started` and `create_agent_run`: held guard protects `Started`.
    let during_startup = poll_due_cron_jobs_with_next_due(&storage, t0 + 60_000)?;
    assert_eq!(during_startup.due_jobs.len(), 0);
    let row = storage
        .list_cron_jobs()?
        .into_iter()
        .find(|j| j.id == saved.id)
        .ok_or("job")?;
    assert_eq!(row.last_status, CronJobStatus::Started);
    assert_eq!(row.last_run_id.as_deref(), Some(thread.id.as_str()));
    assert!(CRON_CLAIMS.has_claim(&storage, &saved.id));

    drop(guard);
    assert!(!CRON_CLAIMS.has_claim(&storage, &saved.id));
    Ok(())
}

#[tokio::test]
async fn manual_run_of_disabled_job_retains_claim_across_polls_until_settled() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let (entered, release, server) = configure_gated_provider(&engine).await?;
    let storage = engine.storage();
    let t0 = utc(2026, 6, 2, 11, 0);
    let mut job = sample_job("Disabled manual", "every 1m", "Ping", t0 - 60_000);
    job.enabled = false;
    let saved = storage.upsert_cron_job(job)?;

    let tid = engine.start_scheduled_run(saved.clone()).await?;
    tokio::time::timeout(std::time::Duration::from_secs(5), entered.notified()).await?;
    assert!(CRON_CLAIMS.has_claim(&storage, &saved.id));

    let poll_during = poll_due_cron_jobs_with_next_due(&storage, t0)?;
    assert_eq!(poll_during.due_jobs.len(), 0);
    assert!(CRON_CLAIMS.has_claim(&storage, &saved.id));
    let overlap_err = engine
        .start_scheduled_run(saved.clone())
        .await
        .err()
        .ok_or("disabled in-flight job must still reject overlapping manual trigger")?;
    assert_eq!(overlap_err.key, DiagnosticKey::RuntimeAlreadyRunning);

    let mid = storage
        .list_cron_jobs()?
        .into_iter()
        .find(|j| j.id == saved.id)
        .ok_or("job")?;
    assert!(!mid.enabled);
    assert_eq!(mid.last_status, CronJobStatus::Started);
    assert_eq!(mid.last_run_id.as_deref(), Some(tid.as_str()));

    release.notify_waiters();
    server.await?;
    assert_eq!(
        wait_for_cron_settled(&storage, &saved.id).await?,
        CronJobStatus::Completed
    );
    assert!(!CRON_CLAIMS.has_claim(&storage, &saved.id));
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test(flavor = "current_thread")]
async fn guard_drop_cancelled_future_releases_claim_preserves_later_token() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let storage = engine.storage();
    let t0 = utc(2026, 6, 2, 12, 0);
    let saved = storage.upsert_cron_job(sample_job("Guard drop", "every 1m", "Ping", t0))?;

    // 1. Dropping a ClaimedCronJob releases its claim automatically.
    let first_poll = poll_due_cron_jobs_with_next_due(&storage, t0)?;
    let claimed = first_poll.due_jobs.into_iter().next().ok_or("claimed")?;
    let token1 = claimed.claim_token();
    assert_eq!(CRON_CLAIMS.claim_token(&storage, &saved.id), Some(token1));
    drop(claimed);
    assert!(!CRON_CLAIMS.has_claim(&storage, &saved.id));

    // 2. Dropping a stale guard after a newer claim token took over leaves the newer token intact.
    let guard1 = CRON_CLAIMS.try_acquire_manual(&storage, &saved.id)?;
    let stale_token = guard1.claim_token();
    storage.update_cron_job_run_state(saved.id.clone(), None, CronJobStatus::Completed)?;
    let guard2 = CRON_CLAIMS.try_acquire_manual(&storage, &saved.id)?;
    let active_token = guard2.claim_token();
    assert!(active_token > stale_token);
    drop(guard1);
    assert_eq!(
        CRON_CLAIMS.claim_token(&storage, &saved.id),
        Some(active_token)
    );
    drop(guard2);
    assert!(!CRON_CLAIMS.has_claim(&storage, &saved.id));

    // 3. Dropping a cancelled start_claimed_run future releases its guard automatically.
    storage.update_cron_job_run_state(saved.id.clone(), None, CronJobStatus::Completed)?;
    let guard3 = CRON_CLAIMS.try_acquire_manual(&storage, &saved.id)?;
    let token3 = guard3.claim_token();
    assert_eq!(CRON_CLAIMS.claim_token(&storage, &saved.id), Some(token3));
    let quiesce = storage.quiesce_read_pool();
    let mut launch = engine.start_claimed_run(ClaimedCronJob::new(saved.clone(), guard3));
    let timed_out = tokio::time::timeout(std::time::Duration::from_millis(20), &mut launch)
        .await
        .is_err();
    assert!(timed_out);
    drop(launch);
    drop(quiesce);
    assert!(!CRON_CLAIMS.has_claim(&storage, &saved.id));
    engine.shutdown().await?;
    Ok(())
}
