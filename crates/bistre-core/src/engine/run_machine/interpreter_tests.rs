//! Acceptance tests for the unified `AgentRunMachine` `RunEffect` interpreter,
//! persisted `BackoffWait`, auto-resume branch/counter hydration, and boot recovery intents.

use std::sync::Arc;
use std::time::Duration;

use bistre_protocol::{
    BistreError, DiagnosticKey, MoneyMicros, NodeRole, ProviderDialect, RunStatus, RunStepKind,
    ThreadMode, ToolRiskTier, UnattendedPolicy,
};
use bistre_storage::{AgentRunUpdate, CreateAgentRunParams, ToolExecutionIntent, ToolIntentState};
use tempfile::tempdir;
use tokio::sync::Notify;

use crate::InProcessEngine;
use crate::agent::RecoveryAction;
use crate::engine::run_machine::RunEvent;
use crate::engine::run_machine::interpreter::wait_persisted_backoff;
use crate::tests::test_support::{MockServer, Scripted, TEST_LOCAL_MODEL};
use crate::turn_context::utc_now_unix_ms;

type TestRes = Result<(), Box<dyn std::error::Error>>;

fn primary_run_params(
    thread_id: &str,
    root_node_id: Option<String>,
    max_steps: u32,
) -> CreateAgentRunParams {
    CreateAgentRunParams {
        thread_id: thread_id.to_owned(),
        parent_run_id: None,
        root_node_id,
        mode: ThreadMode::Act,
        max_steps,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    }
}

#[tokio::test]
async fn persisted_backoff_reconciles_wait_until() -> TestRes {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let wake = Arc::new(Notify::new());
    let services = engine.stream_services(&wake)?;
    let thread = engine
        .storage
        .create_thread(None, "Backoff test", ThreadMode::Act, None, None)?;
    let root = engine.storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "hi".to_owned(),
        None,
    )?;
    let run = engine
        .storage
        .create_agent_run(primary_run_params(&thread.id, Some(root.id), 8))?;
    let cancel = Arc::new(crate::providers::AtomicStopSignal::new());
    let err = BistreError::with_http_retry(
        DiagnosticKey::ProviderRateLimited,
        bistre_protocol::HttpRetryMeta {
            status: 429,
            transient: false,
            retry_after_ms: Some(60_000),
            reason: None,
        },
    );
    let st_bg = Arc::clone(&engine.storage);
    let svc_bg = services.clone();
    let tx_bg = engine.events_tx.clone();
    let cancel_bg = Arc::clone(&cancel);
    let tid = thread.id.clone();
    let rid = run.id.clone();
    let handle = crate::task_spawn::spawn_erased_value(async move {
        wait_persisted_backoff(
            &st_bg,
            &svc_bg,
            &tx_bg,
            &cancel_bg,
            (&tid, Some(rid.as_str()), "scope:test", true),
            (Some(&err), 60_000, 1),
        )
        .await
    });
    let mut persisted = None;
    for _ in 0..40 {
        if let Some(rec) = engine.storage.get_agent_run(&run.id)?
            && rec.status == RunStatus::BackoffWait
        {
            persisted = Some(rec);
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    let rec = persisted.ok_or("expected RunStatus::BackoffWait to be persisted")?;
    assert_eq!(rec.status, RunStatus::BackoffWait);
    let retry_after_ms = rec
        .retry_after_ms
        .ok_or("expected non-null retry_after_ms")?;
    assert!(retry_after_ms > utc_now_unix_ms());
    let batch = engine
        .storage
        .reconcile_cold_boot_atomic(utc_now_unix_ms())?;
    assert_eq!(
        batch.actions,
        vec![RecoveryAction::WaitUntil {
            run_id: run.id.clone(),
            thread_id: thread.id.clone(),
            retry_after_ms,
        }]
    );
    cancel.request_user_cancel();
    services.wake.notify_waiters();
    let ev = handle.await?;
    assert!(matches!(ev, RunEvent::CancelRequested));
    Ok(())
}

fn seed_resumable_branch(
    st: &bistre_storage::StorageHandle,
    thread_id: &str,
    prior_cost: MoneyMicros,
) -> Result<(String, String, String), Box<dyn std::error::Error>> {
    let root = st.append_node(
        thread_id.to_owned(),
        None,
        NodeRole::User,
        "step 0".to_owned(),
        None,
    )?;
    let a1 = st.append_node(
        thread_id.to_owned(),
        Some(root.id.clone()),
        NodeRole::Assistant,
        "part 1".to_owned(),
        None,
    )?;
    let u2 = st.append_node(
        thread_id.to_owned(),
        Some(a1.id),
        NodeRole::User,
        "step 2".to_owned(),
        None,
    )?;
    let run = st.create_agent_run(primary_run_params(thread_id, Some(root.id.clone()), 8))?;
    let patch = AgentRunUpdate {
        step_index: Some(2),
        cost_micros: Some(prior_cost),
        ..AgentRunUpdate::default()
    };
    st.update_agent_run(run.id.clone(), patch)?;
    for seq in 0..3_u32 {
        st.record_run_step(
            run.id.clone(),
            seq,
            RunStepKind::LlmCall,
            TEST_LOCAL_MODEL.to_owned(),
            ToolRiskTier::Tier0ReadOnly,
            format!("prev-{seq}"),
            bistre_protocol::RunStepStatus::Completed,
            "{}".to_owned(),
            "{}".to_owned(),
            1,
            Some(utc_now_unix_ms()),
        )?;
    }
    Ok((root.id, u2.id, run.id))
}

#[tokio::test]
async fn auto_resume_hydrates_latest_branch() -> TestRes {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let server = MockServer::start(vec![Scripted::sse(
        "data: {\"choices\":[{\"delta\":{\"content\":\"resumed cleanly\"}}]}\n\ndata: [DONE]\n\n",
    )])
    .await?;
    let custom = engine
        .create_provider(
            "Mock Resume".to_owned(),
            ProviderDialect::CustomOpenAi,
            format!("{}/v1", server.base()),
            TEST_LOCAL_MODEL.to_owned(),
            String::new(),
            String::new(),
            None,
        )
        .await?;
    let mut settings = engine.storage.load_settings()?;
    settings.active_provider_id = custom.id;
    engine.storage.save_settings(settings)?;
    let thread = engine
        .create_thread(None, "Auto resume".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let st = &engine.storage;
    let prior_cost = MoneyMicros::from_micros(4_200);
    let (root_id, user2_id, run_id) = seed_resumable_branch(st, &thread.id, prior_cost)?;
    engine.resume_auto_resumed_run(&run_id, &thread.id);
    let mut finished = None;
    for _ in 0..100 {
        if let Some(rec) = st.get_agent_run(&run_id)?
            && matches!(
                rec.status,
                RunStatus::Completed | RunStatus::Failed | RunStatus::Cancelled
            )
        {
            finished = Some(rec);
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let rec = finished.ok_or("expected auto-resumed run to finish")?;
    assert_eq!(rec.status, RunStatus::Completed);
    assert!(rec.step_index >= 2);
    assert!(rec.cost_micros >= prior_cost);
    let nodes = st.list_nodes(&thread.id)?;
    let latest = nodes.last().ok_or("expected committed assistant node")?;
    assert_eq!(latest.role, NodeRole::Assistant);
    assert_eq!(latest.parent_id.as_deref(), Some(user2_id.as_str()));
    assert_ne!(latest.parent_id.as_deref(), Some(root_id.as_str()));
    let steps = st.list_run_steps(&run_id)?;
    assert!(steps.iter().any(|s| s.step_index >= 3));
    assert_eq!(server.finish().await.len(), 1);
    Ok(())
}

#[test]
fn boot_recovery_keeps_intents_uncompleted() -> TestRes {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let st = &engine.storage;
    let thread = st.create_thread(None, "Boot recovery", ThreadMode::Act, None, None)?;
    let root = st.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "go".to_owned(),
        None,
    )?;
    let failed_run =
        st.create_agent_run(primary_run_params(&thread.id, Some(root.id.clone()), 4))?;
    st.update_agent_run(
        failed_run.id.clone(),
        AgentRunUpdate {
            status: Some(RunStatus::Failed),
            error_key: Some(Some(DiagnosticKey::RunInterrupted.as_key().to_owned())),
            ..AgentRunUpdate::default()
        },
    )?;
    let live_run = st.create_agent_run(primary_run_params(&thread.id, Some(root.id), 4))?;
    let now = utc_now_unix_ms();
    let i1 = ToolExecutionIntent {
        run_id: failed_run.id.clone(),
        tool_call_id: "call_failed_run".to_owned(),
        idempotency_key: "k1".to_owned(),
        replay_safe: true,
        state: ToolIntentState::Pending,
        updated_at_ms: now,
    };
    let i2 = ToolExecutionIntent {
        run_id: live_run.id.clone(),
        tool_call_id: "call_live_run".to_owned(),
        idempotency_key: "k2".to_owned(),
        replay_safe: true,
        state: ToolIntentState::Pending,
        updated_at_ms: now,
    };
    st.upsert_tool_execution_intent(i1)?;
    st.upsert_tool_execution_intent(i2)?;
    let batch = st.reconcile_cold_boot_atomic(now)?;
    assert_eq!(batch.replayable_tool_intents.len(), 1);
    let failed_intents = st.list_tool_execution_intents(&failed_run.id)?;
    let live_intents = st.list_tool_execution_intents(&live_run.id)?;
    assert_eq!(failed_intents.len(), 1);
    assert_eq!(
        failed_intents.first().map(|i| i.state),
        Some(ToolIntentState::Failed)
    );
    assert_eq!(live_intents.len(), 1);
    assert_eq!(
        live_intents.first().map(|i| i.state),
        Some(ToolIntentState::Pending)
    );
    assert!(
        failed_intents
            .iter()
            .chain(&live_intents)
            .all(|i| i.state != ToolIntentState::Completed)
    );
    Ok(())
}

type AsyncHook = Box<dyn FnOnce() -> crate::BoxFuture<'static, ()> + Send>;

struct ScriptedReplayTransport {
    turns: std::sync::Mutex<std::collections::VecDeque<crate::wire_stream::StreamOutcome>>,
    on_first_turn: std::sync::Mutex<Option<AsyncHook>>,
}

impl ScriptedReplayTransport {
    fn new(
        turns: Vec<crate::wire_stream::StreamOutcome>,
        on_first_turn: Option<AsyncHook>,
    ) -> Arc<Self> {
        Arc::new(Self {
            turns: std::sync::Mutex::new(turns.into()),
            on_first_turn: std::sync::Mutex::new(on_first_turn),
        })
    }
}

impl crate::engine::run_machine::ProviderStreamTransport for ScriptedReplayTransport {
    fn stream_turn<'a>(
        &'a self,
        _request: &'a crate::engine::run_machine::ProviderStreamRequest,
    ) -> crate::BoxFuture<'a, bistre_protocol::BistreResult<crate::wire_stream::StreamOutcome>>
    {
        let hook = bistre_protocol::lock_or_recover(&self.on_first_turn, "on_first_turn").take();
        let next = bistre_protocol::lock_or_recover(&self.turns, "scripted_turns").pop_front();
        Box::pin(async move {
            if let Some(f) = hook {
                f().await;
            }
            next.ok_or_else(|| {
                BistreError::with_detail(DiagnosticKey::InternalError, "scripted_turns_exhausted")
            })
        })
    }
}

async fn setup_replay_engine(
    dir: &std::path::Path,
    transport: Arc<ScriptedReplayTransport>,
) -> Result<(Arc<InProcessEngine>, String), Box<dyn std::error::Error>> {
    let engine = InProcessEngine::replay_builder(dir)
        .with_transport(transport)
        .with_workspace(dir)
        .build()?;
    let provider = engine
        .create_provider(
            "Replay Provider".to_owned(),
            ProviderDialect::CustomOpenAi,
            "https://api.example.test/v1".to_owned(),
            TEST_LOCAL_MODEL.to_owned(),
            String::new(),
            String::new(),
            Some("sk-replay-test".to_owned()),
        )
        .await?;
    let mut settings = engine.storage.load_settings()?;
    settings.active_provider_id = provider.id;
    settings.active_model_id = TEST_LOCAL_MODEL.to_owned();
    settings.wallet_daily_ceiling_micros = None;
    engine.storage.save_settings(settings)?;
    let thread = engine
        .create_thread(None, "Replay test".to_owned(), ThreadMode::Act, None, None)
        .await?;
    Ok((engine, thread.id))
}

#[test]
fn waiting_for_tasks_reconciles_on_wake() -> TestRes {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let st = &engine.storage;
    let thread = st.create_thread(None, "Wake wait", ThreadMode::Act, None, None)?;
    let root = st.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "wait for tasks".to_owned(),
        None,
    )?;
    let run = st.create_agent_run(primary_run_params(&thread.id, Some(root.id), 4))?;
    st.update_agent_run(
        run.id.clone(),
        AgentRunUpdate {
            status: Some(RunStatus::WaitingForTasks),
            ..AgentRunUpdate::default()
        },
    )?;

    let active = st.list_agent_runs(None, true, 50)?;
    assert_eq!(active.len(), 1);
    assert_eq!(
        active.first().map(|r| r.status),
        Some(RunStatus::WaitingForTasks)
    );

    let batch = st.reconcile_cold_boot_atomic(utc_now_unix_ms())?;
    assert_eq!(
        batch.actions,
        vec![RecoveryAction::AutoResume {
            run_id: run.id.clone(),
            thread_id: thread.id,
        }]
    );
    let after = st.get_agent_run(&run.id)?.ok_or("missing run")?;
    assert_eq!(after.status, RunStatus::Running);
    Ok(())
}

#[tokio::test]
async fn reply_commit_waits_for_background_task_before_finalizing() -> TestRes {
    let dir = tempdir()?;
    let turns = vec![
        crate::wire_stream::StreamOutcome {
            full_text: "Waiting on background task.".to_owned(),
            dispatched: true,
            ..Default::default()
        },
        crate::wire_stream::StreamOutcome {
            full_text: "Background task finished.".to_owned(),
            dispatched: true,
            ..Default::default()
        },
    ];
    let transport = ScriptedReplayTransport::new(turns, None);
    let (engine, thread_id) = setup_replay_engine(dir.path(), Arc::clone(&transport)).await?;
    let bg_tasks = Arc::clone(engine.bg_tasks());
    let ws_dir = dir.path().to_path_buf();
    let tid_for_bg = thread_id.clone();
    *bistre_protocol::lock_or_recover(&transport.on_first_turn, "on_first_turn") =
        Some(Box::new(move || {
            Box::pin(async move {
                let cancel = Arc::new(crate::providers::AtomicStopSignal::new());
                let cmd = match bistre_platform::process_util::preferred_shell() {
                    bistre_platform::process_util::ShellKind::Pwsh
                    | bistre_platform::process_util::ShellKind::PowerShell => {
                        "Start-Sleep -Milliseconds 350; Write-Output bg-done"
                    }
                    bistre_platform::process_util::ShellKind::Cmd => {
                        "ping -n 2 127.0.0.1 > nul & echo bg-done"
                    }
                    bistre_platform::process_util::ShellKind::Sh => "sleep 0.35 && echo bg-done",
                };
                let spawned = bg_tasks
                    .run_or_background_shell(
                        &ws_dir,
                        &tid_for_bg,
                        "in-run",
                        cmd,
                        Some("Test bg task"),
                        crate::bg_tasks::ShellLaunchMode::ImmediateBackground { is_daemon: false },
                        &cancel,
                    )
                    .await;
                assert!(spawned.is_ok());
            })
        }));
    let mut rx = engine.subscribe_events();
    let _user = engine
        .send_and_stream_reply(thread_id.clone(), None, "Go".to_owned())
        .await?;
    let mut statuses = Vec::new();
    let done = tokio::time::timeout(Duration::from_secs(15), async {
        loop {
            match rx.recv().await {
                Ok(bistre_protocol::EngineEvent::RunStateChanged { run })
                    if run.thread_id == thread_id =>
                {
                    statuses.push(run.status);
                }
                Ok(bistre_protocol::EngineEvent::RunFinished {
                    thread_id: tid,
                    failed,
                    ..
                }) if tid == thread_id => return Ok::<bool, Box<dyn std::error::Error>>(failed),
                Ok(_) | Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {}
                Err(err) => return Err(err.into()),
            }
        }
    })
    .await??;
    assert!(!done);
    assert!(statuses.contains(&RunStatus::WaitingForTasks));
    assert_eq!(
        statuses
            .iter()
            .filter(|&&s| s == RunStatus::Completed)
            .count(),
        1
    );
    assert_eq!(statuses.last().copied(), Some(RunStatus::Completed));
    let nodes = engine.storage.list_nodes(&thread_id)?;
    let asst: Vec<_> = nodes
        .iter()
        .filter(|n| n.role == NodeRole::Assistant)
        .collect();
    assert_eq!(asst.len(), 2);
    Ok(())
}

#[tokio::test]
async fn sleep_pause_allows_live_completion_without_did_resume_respawn() -> TestRes {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let st = engine.storage();
    let thread = st.create_thread(None, "sleep-finish", ThreadMode::Act, None, None)?;
    let run = st.create_agent_run(primary_run_params(&thread.id, None, 4))?;
    let settings = st.load_settings()?;

    let suspend_actions = crate::agent::handle_power_event(
        &st,
        &settings,
        &engine.events_tx,
        bistre_protocol::SystemPowerEvent::WillSuspend,
        MoneyMicros::ZERO,
        &std::collections::HashSet::new(),
    )?;
    assert_eq!(suspend_actions, Vec::new());
    assert_eq!(
        st.get_agent_run(&run.id)?.map(|r| r.status),
        Some(RunStatus::SleepPaused)
    );

    crate::turn_context::finish_run(
        &st,
        &engine.events_tx,
        &thread.id,
        &run.id,
        RunStatus::Completed,
        None,
        1,
        MoneyMicros::ZERO,
    );
    assert_eq!(
        st.get_agent_run(&run.id)?.map(|r| r.status),
        Some(RunStatus::Completed)
    );

    let actions = crate::agent::handle_power_event(
        &st,
        &settings,
        &engine.events_tx,
        bistre_protocol::SystemPowerEvent::DidResume,
        MoneyMicros::ZERO,
        &std::collections::HashSet::new(),
    )?;
    assert_eq!(actions, Vec::new());
    assert_eq!(
        st.get_agent_run(&run.id)?.map(|r| r.status),
        Some(RunStatus::Completed)
    );
    Ok(())
}

#[tokio::test]
async fn backoff_wait_cooldown_survives_will_suspend_did_resume() -> TestRes {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let st = engine.storage();
    let thread = st.create_thread(None, "backoff-sleep", ThreadMode::Act, None, None)?;
    let run = st.create_agent_run(primary_run_params(&thread.id, None, 4))?;
    let retry_until = utc_now_unix_ms() + 120_000;
    st.update_agent_run(
        run.id.clone(),
        AgentRunUpdate {
            status: Some(RunStatus::BackoffWait),
            retry_after_ms: Some(Some(retry_until)),
            ..AgentRunUpdate::default()
        },
    )?;
    let settings = st.load_settings()?;

    let suspend_actions = crate::agent::handle_power_event(
        &st,
        &settings,
        &engine.events_tx,
        bistre_protocol::SystemPowerEvent::WillSuspend,
        MoneyMicros::ZERO,
        &std::collections::HashSet::new(),
    )?;
    assert_eq!(suspend_actions, Vec::new());
    assert_eq!(
        st.get_agent_run(&run.id)?.map(|r| r.status),
        Some(RunStatus::BackoffWait)
    );

    let actions = crate::agent::handle_power_event(
        &st,
        &settings,
        &engine.events_tx,
        bistre_protocol::SystemPowerEvent::DidResume,
        MoneyMicros::ZERO,
        &std::collections::HashSet::new(),
    )?;
    assert_eq!(
        actions,
        vec![RecoveryAction::WaitUntil {
            run_id: run.id.clone(),
            thread_id: thread.id,
            retry_after_ms: retry_until,
        }]
    );
    assert_eq!(
        st.get_agent_run(&run.id)?.map(|r| r.status),
        Some(RunStatus::BackoffWait)
    );
    Ok(())
}

#[tokio::test]
async fn live_wake_network_restore_preserve_waiting_for_tasks() -> TestRes {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let st = engine.storage();
    let thread = st.create_thread(None, "wait-live", ThreadMode::Act, None, None)?;
    let run = st.create_agent_run(primary_run_params(&thread.id, None, 4))?;
    st.update_agent_run(
        run.id.clone(),
        AgentRunUpdate {
            status: Some(RunStatus::WaitingForTasks),
            ..AgentRunUpdate::default()
        },
    )?;
    let settings = st.load_settings()?;

    for event in [
        bistre_protocol::SystemPowerEvent::DidResume,
        bistre_protocol::SystemPowerEvent::NetworkRestored,
    ] {
        let actions = crate::agent::handle_power_event(
            &st,
            &settings,
            &engine.events_tx,
            event,
            MoneyMicros::ZERO,
            &std::collections::HashSet::new(),
        )?;
        assert_eq!(actions, Vec::new());
        assert_eq!(
            st.get_agent_run(&run.id)?.map(|r| r.status),
            Some(RunStatus::WaitingForTasks)
        );
    }
    Ok(())
}

#[tokio::test]
async fn run_effect_loop_intercepts_cancel_before_queued_work_effect() -> TestRes {
    use super::{RunEffectAdapter, run_effect_loop};
    use crate::engine::run_machine::{RunEffect, RunMachineState};
    use bistre_protocol::BistreResult;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    struct CancelBeforeToolAdapter {
        cancelled: AtomicBool,
        tool_batches_executed: AtomicUsize,
        finalized_status: Option<RunStatus>,
    }

    impl RunEffectAdapter for CancelBeforeToolAdapter {
        fn is_cancelled(&self) -> bool {
            self.cancelled.load(Ordering::SeqCst)
        }

        fn handle_effect(
            &mut self,
            _state: &mut RunMachineState,
            effect: RunEffect,
        ) -> impl Future<Output = BistreResult<Option<RunEvent>>> {
            std::future::ready(match effect {
                RunEffect::InvokeLlm { .. } => {
                    self.cancelled.store(true, Ordering::SeqCst);
                    Ok(Some(RunEvent::StreamCompleted(
                        crate::engine::run_machine::StreamHopResult {
                            assistant_node_id: Some("asst-1".to_owned()),
                            pending_tool_calls: vec![crate::replay_policy::StoredToolCall {
                                call_id: "call-1".to_owned(),
                                name: "read".to_owned(),
                                arguments_json: "{}".to_owned(),
                                thought_signature: None,
                            }],
                            ..crate::engine::run_machine::StreamHopResult::default()
                        },
                    )))
                }
                RunEffect::ExecuteToolBatch { .. } => {
                    self.tool_batches_executed.fetch_add(1, Ordering::SeqCst);
                    Ok(Some(RunEvent::ToolBatchCompleted(
                        crate::engine::run_machine::ToolBatchResult {
                            any_succeeded: true,
                            all_failed: false,
                            cancelled: false,
                            waiting_for_user: false,
                            steered: false,
                        },
                    )))
                }
                RunEffect::FinalizeRun { final_status, .. } => {
                    self.finalized_status = Some(final_status);
                    Ok(None)
                }
                _ => Ok(None),
            })
        }
    }

    let state = RunMachineState::new(crate::engine::run_machine::RunMachineConfig {
        run_id: "run-cancel-mid-queue".to_owned(),
        thread_id: "thread-cancel-mid-queue".to_owned(),
        kind: crate::engine::run_machine::RunKind::Primary,
        max_steps: 4,
        max_transport_retries: 2,
        max_consecutive_tool_failures: 3,
    });
    let mut adapter = CancelBeforeToolAdapter {
        cancelled: AtomicBool::new(false),
        tool_batches_executed: AtomicUsize::new(0),
        finalized_status: None,
    };
    let terminal = run_effect_loop(state, &mut adapter).await?;
    assert_eq!(adapter.tool_batches_executed.load(Ordering::SeqCst), 0);
    assert!(terminal.cancelled);
    assert!(terminal.phase.is_terminal());
    assert_eq!(adapter.finalized_status, Some(RunStatus::Cancelled));
    Ok(())
}

#[tokio::test]
async fn resolve_latest_branch_node_returns_none_when_root_was_rewound() -> TestRes {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let st = engine.storage();
    let thread = st.create_thread(None, "rewind-root", ThreadMode::Act, None, None)?;
    let root = st.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "first".to_owned(),
        None,
    )?;
    let child = st.append_node(
        thread.id.clone(),
        Some(root.id.clone()),
        NodeRole::Assistant,
        "reply".to_owned(),
        None,
    )?;
    let nodes = st.list_nodes(&thread.id)?;
    assert_eq!(
        crate::engine::agent::resolve_latest_branch_node(&nodes, Some(&root.id)),
        Some(child.id)
    );
    assert_eq!(
        crate::engine::agent::resolve_latest_branch_node(&nodes, Some("deleted-rewound-root")),
        None
    );
    Ok(())
}

#[tokio::test]
async fn cancel_parked_run_clears_retry_after_ms_is_idempotent() -> TestRes {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let st = engine.storage();
    let thread = st.create_thread(None, "cancel-parked", ThreadMode::Act, None, None)?;
    let run = st.create_agent_run(primary_run_params(&thread.id, None, 4))?;
    st.update_agent_run(
        run.id.clone(),
        AgentRunUpdate {
            status: Some(RunStatus::BackoffWait),
            retry_after_ms: Some(Some(1_900_000_000_000)),
            ..AgentRunUpdate::default()
        },
    )?;

    let first = engine.cancel_active_run_inner(&thread.id).await?;
    assert!(first);
    let updated = st
        .get_agent_run(&run.id)?
        .ok_or("cancelled run must exist")?;
    assert_eq!(updated.status, RunStatus::Cancelled);
    assert_eq!(updated.retry_after_ms, None);

    let second = engine.cancel_active_run_inner(&thread.id).await?;
    assert!(!second);
    Ok(())
}

#[test]
fn cold_boot_restart_reconciles_all_run_states_atomically() -> TestRes {
    let dir = tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let now = utc_now_unix_ms();
    let future_deadline = now + 300_000;
    let past_deadline = now - 60_000;

    let ids = {
        let st = bistre_storage::StorageHandle::open(&db_path)?;
        let mk = |title: &str,
                  status: RunStatus,
                  retry: Option<i64>,
                  owner: Option<&str>|
         -> Result<String, Box<dyn std::error::Error>> {
            let th = st.create_thread(None, title, ThreadMode::Act, None, None)?;
            let run = st.create_agent_run(primary_run_params(&th.id, None, 4))?;
            st.update_agent_run(
                run.id.clone(),
                AgentRunUpdate {
                    status: Some(status),
                    retry_after_ms: Some(retry),
                    worktree_owner: owner.map(|o| Some(o.to_owned())),
                    ..AgentRunUpdate::default()
                },
            )?;
            Ok(run.id)
        };
        let running_safe = mk("running-safe", RunStatus::Running, None, None)?;
        st.upsert_tool_execution_intent(ToolExecutionIntent {
            run_id: running_safe.clone(),
            tool_call_id: "c_read".to_owned(),
            idempotency_key: "k_read".to_owned(),
            replay_safe: true,
            state: ToolIntentState::Executing,
            updated_at_ms: now,
        })?;
        let sleep_future = mk(
            "sleep-future",
            RunStatus::SleepPaused,
            Some(future_deadline),
            None,
        )?;
        let sleep_expired = mk(
            "sleep-expired",
            RunStatus::SleepPaused,
            Some(past_deadline),
            None,
        )?;
        let backoff_future = mk(
            "backoff-future",
            RunStatus::BackoffWait,
            Some(future_deadline),
            None,
        )?;
        let waiting = mk("waiting-approval", RunStatus::WaitingApproval, None, None)?;
        st.upsert_tool_execution_intent(ToolExecutionIntent {
            run_id: waiting.clone(),
            tool_call_id: "c_wait_read".to_owned(),
            idempotency_key: "k_wait_read".to_owned(),
            replay_safe: true,
            state: ToolIntentState::Pending,
            updated_at_ms: now,
        })?;
        let non_idem = mk("non-idem", RunStatus::Running, None, None)?;
        st.upsert_tool_execution_intent(ToolExecutionIntent {
            run_id: non_idem.clone(),
            tool_call_id: "c_shell".to_owned(),
            idempotency_key: "k_shell".to_owned(),
            replay_safe: false,
            state: ToolIntentState::Executing,
            updated_at_ms: now,
        })?;
        let already_halted = mk("halted", RunStatus::IndeterminateHalt, None, None)?;
        let subagent = mk("subagent", RunStatus::Running, None, Some("subagent"))?;
        st.shutdown()?;
        (
            running_safe,
            sleep_future,
            sleep_expired,
            backoff_future,
            waiting,
            non_idem,
            already_halted,
            subagent,
        )
    };

    // First real cold-boot restart via InProcessEngine::open.
    {
        let engine = InProcessEngine::open(dir.path(), None)?;
        let st = engine.storage();
        let status_of = |id: &str| st.get_agent_run(id).map(|r| r.map(|x| x.status));
        assert_eq!(status_of(&ids.0)?, Some(RunStatus::Running));
        assert_eq!(
            st.list_tool_execution_intents(&ids.0)?
                .first()
                .map(|i| i.state),
            Some(ToolIntentState::Pending)
        );
        let sf = st.get_agent_run(&ids.1)?.ok_or("missing sleep_future")?;
        assert_eq!(
            (sf.status, sf.retry_after_ms),
            (RunStatus::BackoffWait, Some(future_deadline))
        );
        assert_eq!(status_of(&ids.2)?, Some(RunStatus::Running));
        let bf = st.get_agent_run(&ids.3)?.ok_or("missing backoff_future")?;
        assert_eq!(
            (bf.status, bf.retry_after_ms),
            (RunStatus::BackoffWait, Some(future_deadline))
        );
        assert_eq!(status_of(&ids.4)?, Some(RunStatus::Interrupted));
        assert_eq!(
            st.list_tool_execution_intents(&ids.4)?
                .first()
                .map(|i| i.state),
            Some(ToolIntentState::Failed)
        );
        assert_eq!(status_of(&ids.5)?, Some(RunStatus::IndeterminateHalt));
        assert_eq!(
            st.list_tool_execution_intents(&ids.5)?
                .first()
                .map(|i| i.state),
            Some(ToolIntentState::Indeterminate)
        );
        assert_eq!(status_of(&ids.6)?, Some(RunStatus::IndeterminateHalt));
        let sub = st.get_agent_run(&ids.7)?.ok_or("missing subagent")?;
        assert_eq!(
            (sub.status, sub.stop_reason.as_deref()),
            (RunStatus::Interrupted, Some("daemon_restart"))
        );
    }

    // Second restart must preserve both IndeterminateHalt runs untouched.
    let reopened = InProcessEngine::open(dir.path(), None)?;
    assert_eq!(
        reopened.storage().get_agent_run(&ids.5)?.map(|r| r.status),
        Some(RunStatus::IndeterminateHalt)
    );
    assert_eq!(
        reopened.storage().get_agent_run(&ids.6)?.map(|r| r.status),
        Some(RunStatus::IndeterminateHalt)
    );
    Ok(())
}

#[tokio::test]
async fn cold_boot_open_schedules_auto_resume_worker_async() -> TestRes {
    let dir = tempdir()?;
    let mock = MockServer::start(vec![Scripted::sse(
        "data: {\"choices\":[{\"delta\":{\"content\":\"resumed after boot\"}}]}\n\ndata: [DONE]\n\n",
    )])
    .await?;

    let vault_bytes = [7_u8; 32];
    let (thread_id, run_id) = {
        let engine = InProcessEngine::open(
            dir.path(),
            Some(bistre_crypto::VaultKey::from_slice(&vault_bytes)?),
        )?;
        let custom = engine
            .create_provider(
                "Boot Resume".to_owned(),
                ProviderDialect::CustomOpenAi,
                format!("{}/v1", mock.base()),
                TEST_LOCAL_MODEL.to_owned(),
                String::new(),
                String::new(),
                None,
            )
            .await?;
        let mut settings = engine.storage.load_settings()?;
        settings.pricing_auto_refresh = false;
        settings.active_provider_id = custom.id;
        engine.storage.save_settings(settings)?;
        let thread = engine
            .create_thread(None, "auto-resume".to_owned(), ThreadMode::Act, None, None)
            .await?;
        let st = engine.storage();
        let root = st.append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "continue".to_owned(),
            None,
        )?;
        let run = st.create_agent_run(primary_run_params(&thread.id, Some(root.id), 4))?;
        engine.shutdown().await?;
        (thread.id, run.id)
    };

    // Reopen engine in Tokio runtime: open reconciles atomically and spawns async auto-resume.
    let reopened = InProcessEngine::open(
        dir.path(),
        Some(bistre_crypto::VaultKey::from_slice(&vault_bytes)?),
    )?;
    let mut final_status = None;
    for _ in 0..100 {
        if let Some(rec) = reopened.storage().get_agent_run(&run_id)?
            && rec.status == RunStatus::Completed
        {
            final_status = Some(rec.status);
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert_eq!(final_status, Some(RunStatus::Completed));
    let nodes = reopened.storage().list_nodes(&thread_id)?;
    assert!(
        nodes
            .iter()
            .any(|n| n.content.contains("resumed after boot"))
    );
    reopened.shutdown().await?;
    Ok(())
}
