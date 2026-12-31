//! Executable replay, crash-recovery, cancellation, and cron durability tests for unified
//! resume hydration, `BackoffWait` workers, and status-driven cron settlement.

use std::collections::VecDeque;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bistre_core::cron::{poll_due_cron_jobs_with_next_due, release_cron_claim};
use bistre_core::run_machine::transitions::transition_agent_run;
use bistre_core::run_machine::{
    FinishKind, ManualClock, ProviderStreamRequest, ProviderStreamTransport, RuntimeClock,
    StoredToolCall, StreamOutcome,
};
use bistre_core::{BoxFuture, InProcessEngine};
use bistre_protocol::{
    BistreError, BistreResult, CronJobRecord, DiagnosticKey, EngineEvent, NodeRole,
    ProviderDialect, RunStatus, SystemPowerEvent, ThreadMode, ToolRiskTier, TrustPreset,
    UnattendedPolicy, atomic_write_bytes, lock_or_recover,
};
use bistre_storage::{
    AgentRunUpdate, AtomicToolPreDispatch, CreateAgentRunParams, ToolIntentState,
};
use tokio::sync::Notify;

type TestResult<T = ()> = Result<T, Box<dyn std::error::Error>>;

struct ScriptedTransport {
    turns: Mutex<VecDeque<BistreResult<StreamOutcome>>>,
    requests: Mutex<Vec<ProviderStreamRequest>>,
    gate_first: Option<(Arc<Notify>, Arc<Notify>)>,
}

impl ScriptedTransport {
    fn new(turns: Vec<BistreResult<StreamOutcome>>) -> Arc<Self> {
        Arc::new(Self {
            turns: Mutex::new(VecDeque::from(turns)),
            requests: Mutex::new(Vec::new()),
            gate_first: None,
        })
    }

    fn gated(
        turns: Vec<BistreResult<StreamOutcome>>,
        first_started: Arc<Notify>,
        release_first: Arc<Notify>,
    ) -> Arc<Self> {
        Arc::new(Self {
            turns: Mutex::new(VecDeque::from(turns)),
            requests: Mutex::new(Vec::new()),
            gate_first: Some((first_started, release_first)),
        })
    }

    fn recorded_requests(&self) -> Vec<ProviderStreamRequest> {
        lock_or_recover(&self.requests, "scripted_requests").clone()
    }
}

impl ProviderStreamTransport for ScriptedTransport {
    fn stream_turn<'a>(
        &'a self,
        request: &'a ProviderStreamRequest,
    ) -> BoxFuture<'a, BistreResult<StreamOutcome>> {
        Box::pin(async move {
            let turn_idx = {
                let mut reqs = lock_or_recover(&self.requests, "scripted_requests");
                reqs.push(request.clone());
                reqs.len()
            };
            if turn_idx == 1
                && let Some((ref started, ref release)) = self.gate_first
            {
                started.notify_waiters();
                release.notified().await;
            }
            lock_or_recover(&self.turns, "scripted_turns")
                .pop_front()
                .ok_or_else(|| BistreError::new(DiagnosticKey::InternalError))?
        })
    }
}

fn text_outcome(text: &str) -> StreamOutcome {
    let mut out = StreamOutcome::default();
    text.clone_into(&mut out.full_text);
    out.finish = Some(FinishKind::Stop);
    out
}

async fn wait_for_run_finished(
    rx: &mut bistre_core::EngineEventReceiver,
    thread_id: &str,
) -> TestResult<(bool, bool)> {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    loop {
        let ev = tokio::time::timeout_at(deadline, rx.recv()).await??;
        if let EngineEvent::RunFinished {
            thread_id: tid,
            cancelled,
            failed,
            ..
        } = ev
            && tid == thread_id
        {
            return Ok((cancelled, failed));
        }
    }
}

async fn open_replay_engine(
    data_dir: &Path,
    ws_dir: Option<&Path>,
    clock: Option<Arc<dyn RuntimeClock>>,
    transport: Arc<dyn ProviderStreamTransport>,
    trust: TrustPreset,
) -> TestResult<(Arc<InProcessEngine>, String)> {
    let mut builder = InProcessEngine::replay_builder(data_dir).with_transport(transport);
    if let Some(ws) = ws_dir {
        builder = builder.with_workspace(ws);
    }
    if let Some(c) = clock {
        builder = builder.with_clock(c);
    }
    let engine = builder.build()?;
    let mut settings = engine.storage().load_settings()?;
    settings.trust_preset = trust;
    engine.storage().save_settings(settings)?;
    let provider = engine
        .create_provider(
            "Replay".to_owned(),
            ProviderDialect::OpenAi,
            "http://127.0.0.1:1/v1".to_owned(),
            "test-chat-model".to_owned(),
            "openai".to_owned(),
            String::new(),
            Some("sk-replay-test".to_owned()),
        )
        .await?;
    let mut settings = engine.storage().load_settings()?;
    settings.active_provider_id.clone_from(&provider.id);
    "test-chat-model".clone_into(&mut settings.active_model_id);
    engine.storage().save_settings(settings)?;
    Ok((engine, provider.id))
}

fn seed_interrupted_tool_run(
    engine: &InProcessEngine,
    thread_id: &str,
    call: &StoredToolCall,
    risk_tier: ToolRiskTier,
    replay_safe: bool,
    now_ms: i64,
) -> TestResult<String> {
    let user_node = engine.storage().append_node(
        thread_id.to_owned(),
        None,
        NodeRole::User,
        "Run tool".to_owned(),
        None,
    )?;
    let asst_meta = serde_json::json!({ "tool_calls": [call] }).to_string();
    let _asst_node = engine.storage().append_node(
        thread_id.to_owned(),
        Some(user_node.id.clone()),
        NodeRole::Assistant,
        String::new(),
        Some(asst_meta),
    )?;
    let run = engine.storage().create_agent_run(CreateAgentRunParams {
        thread_id: thread_id.to_owned(),
        parent_run_id: None,
        root_node_id: Some(user_node.id),
        mode: ThreadMode::Act,
        max_steps: 8,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    let _step = engine
        .storage()
        .commit_tool_pre_dispatch(AtomicToolPreDispatch {
            run_id: run.id.clone(),
            step_index: 1,
            tool_call_id: call.call_id.clone(),
            tool_name: call.name.clone(),
            risk_tier,
            idempotency_key: format!("{}:tool:{}", run.id, call.call_id),
            arguments_json: call.arguments_json.clone(),
            replay_safe,
            now_ms,
        })?;
    Ok(run.id)
}

#[tokio::test]
async fn replay_resume_executes_pending_tool_intent_without_did_not() -> TestResult {
    let data = tempfile::tempdir()?;
    let ws = tempfile::tempdir()?;
    atomic_write_bytes(&ws.path().join("notes.txt"), b"hydrated-tool-body")?;
    let transport = ScriptedTransport::new(vec![Ok(text_outcome("Read complete."))]);
    let clock = Arc::new(ManualClock::new(1_700_000_000_000));
    let (engine, provider_id) = open_replay_engine(
        data.path(),
        Some(ws.path()),
        Some(clock),
        Arc::clone(&transport) as Arc<dyn ProviderStreamTransport>,
        TrustPreset::GuidedCraft,
    )
    .await?;
    let thread = engine.storage().create_thread(
        None,
        "Replay pending read",
        ThreadMode::Act,
        Some(&provider_id),
        Some("test-chat-model"),
    )?;
    let call = StoredToolCall {
        call_id: "call_read_resume".to_owned(),
        name: "read".to_owned(),
        arguments_json: r#"{"path":"notes.txt"}"#.to_owned(),
        thought_signature: None,
    };
    let run_id = seed_interrupted_tool_run(
        &engine,
        &thread.id,
        &call,
        ToolRiskTier::Tier0ReadOnly,
        true,
        1_700_000_000_000,
    )?;
    transition_agent_run(
        &engine.storage(),
        &run_id,
        AgentRunUpdate {
            status: Some(RunStatus::SleepPaused),
            ..AgentRunUpdate::default()
        },
    )?;

    let mut rx = engine.subscribe_events();
    let actions = engine
        .notify_power_event(SystemPowerEvent::DidResume)
        .await?;
    assert_eq!(actions, 1);
    let (cancelled, failed) = wait_for_run_finished(&mut rx, &thread.id).await?;
    assert!(!cancelled && !failed);

    let nodes = engine.storage().list_nodes(&thread.id)?;
    let tool_nodes: Vec<_> = nodes.iter().filter(|n| n.role == NodeRole::Tool).collect();
    assert_eq!(tool_nodes.len(), 1);
    let tool_content = tool_nodes.first().map_or("", |n| n.content.as_str());
    assert!(
        tool_content.contains("hydrated-tool-body"),
        "unexpected tool content: {tool_content}"
    );
    let intents = engine.storage().list_tool_execution_intents(&run_id)?;
    assert_eq!(
        intents.first().map(|i| i.state),
        Some(ToolIntentState::Completed)
    );
    let reqs = transport.recorded_requests();
    assert_eq!(reqs.len(), 1);
    let saw_synthetic_err = reqs.iter().any(|req| {
        req.history
            .iter()
            .any(|node| node.content.contains("TOOL_CALL_DID_NOT_RUN"))
    });
    assert!(!saw_synthetic_err);
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn replay_indeterminate_retry_executes_authorized_tool_before_model() -> TestResult {
    let data = tempfile::tempdir()?;
    let ws = tempfile::tempdir()?;
    atomic_write_bytes(&ws.path().join("target.txt"), b"before-retry")?;
    let transport = ScriptedTransport::new(vec![Ok(text_outcome("Edit applied."))]);
    let clock = Arc::new(ManualClock::new(1_700_000_000_000));
    let (engine, provider_id) = open_replay_engine(
        data.path(),
        Some(ws.path()),
        Some(clock),
        Arc::clone(&transport) as Arc<dyn ProviderStreamTransport>,
        TrustPreset::UnchainedSandbox,
    )
    .await?;
    let thread = engine.storage().create_thread(
        None,
        "Indeterminate retry",
        ThreadMode::Act,
        Some(&provider_id),
        Some("test-chat-model"),
    )?;
    let call = StoredToolCall {
        call_id: "call_edit_retry".to_owned(),
        name: "edit".to_owned(),
        arguments_json:
            r#"{"path":"target.txt","target":"before-retry","replacement":"after-retry"}"#
                .to_owned(),
        thought_signature: None,
    };
    let run_id = seed_interrupted_tool_run(
        &engine,
        &thread.id,
        &call,
        ToolRiskTier::Tier1ReversibleEdit,
        false,
        1_700_000_000_000,
    )?;
    transition_agent_run(
        &engine.storage(),
        &run_id,
        AgentRunUpdate {
            status: Some(RunStatus::SleepPaused),
            ..AgentRunUpdate::default()
        },
    )?;

    let halted = engine
        .notify_power_event(SystemPowerEvent::DidResume)
        .await?;
    assert_eq!(halted, 1);
    assert_eq!(
        engine.storage().get_agent_run(&run_id)?.map(|r| r.status),
        Some(RunStatus::IndeterminateHalt)
    );

    let mut rx = engine.subscribe_events();
    let resolved = engine
        .resolve_indeterminate_run(run_id.clone(), false)
        .await?;
    assert_eq!(resolved.status, RunStatus::Running);
    let (cancelled, failed) = wait_for_run_finished(&mut rx, &thread.id).await?;
    assert!(!cancelled && !failed);

    let nodes = engine.storage().list_nodes(&thread.id)?;
    assert_eq!(nodes.iter().filter(|n| n.role == NodeRole::Tool).count(), 1);
    let reqs = transport.recorded_requests();
    assert_eq!(reqs.len(), 1);
    assert!(
        reqs.first()
            .is_some_and(|r| r.history.iter().any(|n| n.role == NodeRole::Tool))
    );
    let updated =
        bistre_protocol::read_bounded_to_string(&ws.path().join("target.txt"), 16 * 1024 * 1024)?;
    assert_eq!(updated, "after-retry");
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn replay_backoff_wait_survives_suspend_resumes_on_manual_clock() -> TestResult {
    let dir = tempfile::tempdir()?;
    let t0 = 1_700_000_000_000_i64;
    let retry_after_ms = t0 + 45_000;
    let clock = Arc::new(ManualClock::new(t0));
    let transport = ScriptedTransport::new(vec![Ok(text_outcome("Resumed after wait."))]);
    let (engine, provider_id) = open_replay_engine(
        dir.path(),
        None,
        Some(Arc::clone(&clock) as Arc<dyn RuntimeClock>),
        Arc::clone(&transport) as Arc<dyn ProviderStreamTransport>,
        TrustPreset::GuidedCraft,
    )
    .await?;
    let thread = engine.storage().create_thread(
        None,
        "Backoff resume",
        ThreadMode::Act,
        Some(&provider_id),
        Some("test-chat-model"),
    )?;
    let root = engine.storage().append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "Retry me".to_owned(),
        None,
    )?;
    let run = engine.storage().create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: Some(root.id),
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    transition_agent_run(
        &engine.storage(),
        &run.id,
        AgentRunUpdate {
            status: Some(RunStatus::BackoffWait),
            retry_after_ms: Some(Some(retry_after_ms)),
            ..AgentRunUpdate::default()
        },
    )?;

    let paused = engine
        .notify_power_event(SystemPowerEvent::WillSuspend)
        .await?;
    assert_eq!(paused, 0);
    let mut rx = engine.subscribe_events();
    let resumed = engine
        .notify_power_event(SystemPowerEvent::DidResume)
        .await?;
    assert_eq!(resumed, 1);
    let (cancelled, failed) = wait_for_run_finished(&mut rx, &thread.id).await?;
    assert!(!cancelled && !failed);
    assert!(clock.now_unix_ms() >= retry_after_ms);
    let stored = engine
        .storage()
        .get_agent_run(&run.id)?
        .ok_or("missing run")?;
    assert_eq!(stored.status, RunStatus::Completed);
    assert_eq!(stored.retry_after_ms, None);
    assert_eq!(transport.recorded_requests().len(), 1);
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn cancel_active_run_cancels_live_backoff_parked_runs() -> TestResult {
    let dir = tempfile::tempdir()?;
    let transport = ScriptedTransport::new(vec![Ok(text_outcome("Unused"))]);
    let (engine, provider_id) =
        open_replay_engine(dir.path(), None, None, transport, TrustPreset::GuidedCraft).await?;

    let live_thread = engine.storage().create_thread(
        None,
        "Live backoff cancel",
        ThreadMode::Act,
        Some(&provider_id),
        Some("test-chat-model"),
    )?;
    let live_root = engine.storage().append_node(
        live_thread.id.clone(),
        None,
        NodeRole::User,
        "wait".to_owned(),
        None,
    )?;
    let live_run = engine.storage().create_agent_run(CreateAgentRunParams {
        thread_id: live_thread.id.clone(),
        parent_run_id: None,
        root_node_id: Some(live_root.id),
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    let far_future = i64::try_from(
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)?
            .as_millis(),
    )? + 300_000;
    transition_agent_run(
        &engine.storage(),
        &live_run.id,
        AgentRunUpdate {
            status: Some(RunStatus::BackoffWait),
            retry_after_ms: Some(Some(far_future)),
            ..AgentRunUpdate::default()
        },
    )?;
    let mut rx = engine.subscribe_events();
    let resumed = engine
        .notify_power_event(SystemPowerEvent::DidResume)
        .await?;
    assert_eq!(resumed, 1);
    assert!(engine.cancel_active_run(live_thread.id.clone()).await?);
    let (cancelled, failed) = wait_for_run_finished(&mut rx, &live_thread.id).await?;
    assert!(cancelled && !failed);
    let live_stored = engine
        .storage()
        .get_agent_run(&live_run.id)?
        .ok_or("missing live run")?;
    assert_eq!(live_stored.status, RunStatus::Cancelled);
    assert_eq!(live_stored.retry_after_ms, None);

    for status in [
        RunStatus::SleepPaused,
        RunStatus::BackoffWait,
        RunStatus::IndeterminateHalt,
    ] {
        let th = engine.storage().create_thread(
            None,
            "Parked cancel",
            ThreadMode::Act,
            Some(&provider_id),
            Some("test-chat-model"),
        )?;
        let call = StoredToolCall {
            call_id: format!("call_{}", status.as_str()),
            name: "read".to_owned(),
            arguments_json: r#"{"path":"x"}"#.to_owned(),
            thought_signature: None,
        };
        let rid = seed_interrupted_tool_run(
            &engine,
            &th.id,
            &call,
            ToolRiskTier::Tier0ReadOnly,
            true,
            1_700_000_000_000,
        )?;
        transition_agent_run(
            &engine.storage(),
            &rid,
            AgentRunUpdate {
                status: Some(status),
                retry_after_ms: Some((status == RunStatus::BackoffWait).then_some(far_future)),
                ..AgentRunUpdate::default()
            },
        )?;
        assert!(engine.cancel_active_run(th.id).await?);
        let stored = engine.storage().get_agent_run(&rid)?.ok_or("missing")?;
        assert_eq!(stored.status, RunStatus::Cancelled);
        assert_eq!(stored.retry_after_ms, None);
        let intents = engine.storage().list_tool_execution_intents(&rid)?;
        assert_eq!(
            intents.first().map(|i| i.state),
            Some(ToolIntentState::Failed)
        );
    }
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn cron_run_survives_suspend_without_duplicate_launch_settles() -> TestResult {
    let dir = tempfile::tempdir()?;
    let started = Arc::new(Notify::new());
    let gate = Arc::new(Notify::new());
    let transport = ScriptedTransport::gated(
        vec![
            Err(BistreError::new(DiagnosticKey::RunInterrupted)),
            Ok(text_outcome("Scheduled run completed after wake.")),
        ],
        Arc::clone(&started),
        Arc::clone(&gate),
    );
    let (engine, _) =
        open_replay_engine(dir.path(), None, None, transport, TrustPreset::GuidedCraft).await?;

    let t0 = 1_700_000_000_000_i64;
    let saved = engine.storage().upsert_cron_job(CronJobRecord {
        id: String::new(),
        name: "Durable cron".to_owned(),
        workspace_id: "default".to_owned(),
        assistant_id: String::new(),
        schedule_expr: "every 1m".to_owned(),
        prompt: "Run scheduled check".to_owned(),
        mode: ThreadMode::Act,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        use_worktree: false,
        enabled: true,
        next_run_ms: t0 - 60_000,
        last_run_id: None,
        last_status: bistre_protocol::CronJobStatus::Idle,
    })?;
    let poll_first = poll_due_cron_jobs_with_next_due(&engine.storage(), t0)?;
    assert_eq!(poll_first.due_jobs.len(), 1);
    let claimed = poll_first
        .due_jobs
        .first()
        .ok_or("missing due job")?
        .clone();

    let mut rx = engine.subscribe_events();
    let thread_id = engine.start_scheduled_run(claimed).await?;
    started.notified().await;

    let paused = engine
        .notify_power_event(SystemPowerEvent::WillSuspend)
        .await?;
    assert_eq!(paused, 0);
    gate.notify_waiters();
    let (suspend_cancelled, suspend_failed) = wait_for_run_finished(&mut rx, &thread_id).await?;
    assert!(!suspend_cancelled && !suspend_failed);
    let jobs_paused = engine.storage().list_cron_jobs()?;
    let paused_job = jobs_paused
        .iter()
        .find(|j| j.id == saved.id)
        .ok_or("missing paused job")?;
    assert_eq!(
        paused_job.last_status,
        bistre_protocol::CronJobStatus::Started
    );

    let poll_while_paused = poll_due_cron_jobs_with_next_due(&engine.storage(), t0 + 120_000)?;
    assert_eq!(poll_while_paused.due_jobs.len(), 0);

    let resumed = engine
        .notify_power_event(SystemPowerEvent::DidResume)
        .await?;
    assert_eq!(resumed, 1);
    let (cancelled, failed) = wait_for_run_finished(&mut rx, &thread_id).await?;
    assert!(!cancelled && !failed);

    let mut settled = None;
    for _ in 0..50 {
        let jobs = engine.storage().list_cron_jobs()?;
        if let Some(job) = jobs.iter().find(|j| j.id == saved.id)
            && job.last_status == bistre_protocol::CronJobStatus::Completed
        {
            settled = Some(job.last_status.clone());
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert_eq!(settled, Some(bistre_protocol::CronJobStatus::Completed));

    let poll_after = poll_due_cron_jobs_with_next_due(&engine.storage(), t0 + 300_000)?;
    assert_eq!(poll_after.due_jobs.len(), 1);
    release_cron_claim(&engine.storage(), &saved.id);
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn hydrated_replay_tool_batch_enforces_worktree_sandbox_isolation() -> TestResult {
    let data = tempfile::tempdir()?;
    let live_ws = tempfile::tempdir()?;
    let worktree = tempfile::tempdir()?;
    atomic_write_bytes(&live_ws.path().join("target.txt"), b"original")?;
    atomic_write_bytes(&worktree.path().join("target.txt"), b"original")?;
    let transport = ScriptedTransport::new(vec![Ok(text_outcome("Sandbox edit complete."))]);
    let clock = Arc::new(ManualClock::new(1_700_000_000_000));
    let (engine, provider_id) = open_replay_engine(
        data.path(),
        Some(live_ws.path()),
        Some(clock),
        Arc::clone(&transport) as Arc<dyn ProviderStreamTransport>,
        TrustPreset::GuidedCraft,
    )
    .await?;
    let thread = engine.storage().create_thread(
        None,
        "Replay worktree sandbox",
        ThreadMode::Act,
        Some(&provider_id),
        Some("test-chat-model"),
    )?;
    let call = StoredToolCall {
        call_id: "call_edit_worktree".to_owned(),
        name: "edit".to_owned(),
        arguments_json: serde_json::json!({
            "path": "target.txt",
            "target": "original",
            "replacement": "sandbox-replay-edit"
        })
        .to_string(),
        thought_signature: None,
    };
    let user_node = engine.storage().append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "Update target.txt".to_owned(),
        None,
    )?;
    let asst_meta = serde_json::json!({ "tool_calls": [&call] }).to_string();
    let _asst_node = engine.storage().append_node(
        thread.id.clone(),
        Some(user_node.id.clone()),
        NodeRole::Assistant,
        String::new(),
        Some(asst_meta),
    )?;
    let run = engine.storage().create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: Some(user_node.id),
        mode: ThreadMode::Act,
        max_steps: 8,
        unattended_policy: UnattendedPolicy::SandboxWorktreeAuto,
        worktree_path: Some(worktree.path().display().to_string()),
    })?;
    let _step = engine
        .storage()
        .commit_tool_pre_dispatch(AtomicToolPreDispatch {
            run_id: run.id.clone(),
            step_index: 1,
            tool_call_id: call.call_id.clone(),
            tool_name: call.name.clone(),
            risk_tier: ToolRiskTier::Tier1ReversibleEdit,
            idempotency_key: format!("{}:tool:{}", run.id, call.call_id),
            arguments_json: call.arguments_json.clone(),
            replay_safe: false,
            now_ms: 1_700_000_000_000,
        })?;
    transition_agent_run(
        &engine.storage(),
        &run.id,
        AgentRunUpdate {
            status: Some(RunStatus::SleepPaused),
            ..AgentRunUpdate::default()
        },
    )?;

    let halted = engine
        .notify_power_event(SystemPowerEvent::DidResume)
        .await?;
    assert_eq!(halted, 1);
    assert_eq!(
        engine.storage().get_agent_run(&run.id)?.map(|r| r.status),
        Some(RunStatus::IndeterminateHalt)
    );

    let mut rx = engine.subscribe_events();
    let resolved = engine
        .resolve_indeterminate_run(run.id.clone(), false)
        .await?;
    assert_eq!(resolved.status, RunStatus::Running);
    let (cancelled, failed) = wait_for_run_finished(&mut rx, &thread.id).await?;
    assert!(!cancelled && !failed);

    assert_eq!(
        bistre_protocol::read_bounded_to_string(
            &worktree.path().join("target.txt"),
            16 * 1024 * 1024
        )?,
        "sandbox-replay-edit"
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(
            &live_ws.path().join("target.txt"),
            16 * 1024 * 1024
        )?,
        "original"
    );
    engine.shutdown().await?;
    Ok(())
}
