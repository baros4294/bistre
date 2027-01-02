use super::*;
use crate::agent_tools::ActiveToolCatalog;
use std::path::PathBuf;
use std::time::Duration;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn test_call(id: &str, name: &str, args_json: &str) -> StoredToolCall {
    StoredToolCall {
        call_id: id.to_owned(),
        name: name.to_owned(),
        arguments_json: args_json.to_owned(),
        thought_signature: None,
    }
}

struct PrefetchTestEnv {
    dir: tempfile::TempDir,
    engine: Arc<crate::InProcessEngine>,
    services: StreamServices,
    catalog: ActiveToolCatalog,
    thread_id: String,
    run_id: String,
    assistant_id: Option<String>,
    policy: RunApprovalPolicy,
}

impl PrefetchTestEnv {
    fn open(
        title: &str,
        turn_label: &str,
        with_assistant: bool,
    ) -> Result<Self, Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let ws = dir.path().join("ws");
        std::fs::create_dir_all(&ws)?;
        bistre_protocol::atomic_write_bytes(&ws.join("a.txt"), b"alpha\n")?;
        bistre_protocol::atomic_write_bytes(&ws.join("b.txt"), b"beta\n")?;

        let client = bistre_platform::http_clients::provider_client()?;
        let engine = crate::InProcessEngine::open_for_test(dir.path(), client)?;
        let thread = engine.storage.create_thread(
            None,
            title,
            bistre_protocol::ThreadMode::Act,
            None,
            None,
        )?;
        let assistant_id = if with_assistant {
            Some(
                engine
                    .storage
                    .append_node(
                        thread.id.clone(),
                        None,
                        bistre_protocol::NodeRole::Assistant,
                        "prefetch".to_owned(),
                        None,
                    )?
                    .id,
            )
        } else {
            None
        };
        let run = engine
            .storage
            .create_agent_run(bistre_storage::CreateAgentRunParams {
                thread_id: thread.id.clone(),
                parent_run_id: None,
                root_node_id: assistant_id.clone(),
                mode: bistre_protocol::ThreadMode::Act,
                max_steps: 8,
                unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
                worktree_path: None,
            })?;
        let wake = Arc::new(tokio::sync::Notify::new());
        let services = engine.stream_services(&wake)?;
        let mut catalog = ActiveToolCatalog {
            canonical_schemas: vec![crate::WireFunctionDef::new(
                "read",
                "",
                crate::WireSchema::default_object(),
            )],
            trust_preset: TrustPreset::GuidedCraft,
            workspace_root: Some(ws.clone()),
            workspace_roots: vec![ws],
            ..ActiveToolCatalog::default()
        };
        catalog.capability_token = Some(services.broker.mint_turn_capability(
            &engine.storage,
            &catalog,
            &thread.id,
            &run.id,
            turn_label.to_owned(),
            services.now_unix_ms(),
        )?);
        let policy = RunApprovalPolicy::load(&engine.storage, &run.id);
        Ok(Self {
            dir,
            engine,
            services,
            catalog,
            thread_id: thread.id,
            run_id: run.id,
            assistant_id,
            policy,
        })
    }

    fn ctx(&self) -> PrefetchCtx<'_> {
        PrefetchCtx {
            storage: &self.engine.storage,
            services: &self.services,
            catalog: &self.catalog,
            thread_id: &self.thread_id,
            run_id: &self.run_id,
        }
    }
}

#[tokio::test]
async fn non_idem_web_tools_excluded() -> TestResult {
    let dir = tempfile::tempdir()?;
    let client = bistre_platform::http_clients::provider_client()?;
    let engine = crate::InProcessEngine::open_for_test(dir.path(), client)?;
    let wake = Arc::new(tokio::sync::Notify::new());
    let services = engine.stream_services(&wake)?;
    let mut catalog = ActiveToolCatalog {
        canonical_schemas: vec![
            crate::WireFunctionDef::new("read", "", crate::WireSchema::default_object()),
            crate::WireFunctionDef::new("glob", "", crate::WireSchema::default_object()),
        ],
        trust_preset: TrustPreset::GuidedCraft,
        workspace_roots: vec![PathBuf::from(dir.path())],
        ..ActiveToolCatalog::default()
    };
    catalog.capability_token = Some(services.broker.mint_turn_capability(
        &engine.storage,
        &catalog,
        "t1",
        "r1",
        "turn:test".to_owned(),
        services.now_unix_ms(),
    )?);
    let policy = RunApprovalPolicy::load(&engine.storage, "r1");
    let ctx = PrefetchCtx {
        storage: &engine.storage,
        services: &services,
        catalog: &catalog,
        thread_id: "t1",
        run_id: "r1",
    };

    let web_calls = vec![
        test_call("c1", "web_fetch", r#"{"url":"https://example.com/a"}"#),
        test_call("c2", "web_search", r#"{"query":"bistre"}"#),
    ];
    let web_candidates = collect_prefetch_candidates(&ctx, 0, &policy, &web_calls).await;
    assert!(
        web_candidates.is_empty(),
        "web_fetch/web_search must never prefetch before intent persistence"
    );

    let local_reads = vec![
        test_call("c3", "read", r#"{"path":"a.txt"}"#),
        test_call("c4", "glob", r#"{"pattern":"*.txt"}"#),
    ];
    let local_candidates = collect_prefetch_candidates(&ctx, 0, &policy, &local_reads).await;
    assert_eq!(local_candidates.len(), 2);
    Ok(())
}

#[tokio::test]
async fn prefetch_chk_effective_hook() -> TestResult {
    let env = PrefetchTestEnv::open("prefetch-hooks", "turn:test", false)?;
    let hook_root = env.dir.path().join("hooks_root");
    std::fs::create_dir_all(hook_root.join(".bistre"))?;
    bistre_protocol::atomic_write_bytes(
        &hook_root.join(".bistre/hooks.json"),
        br#"[{"event":"pre_tool_use","command":"echo ok","tool_filter":"read","timeout_secs":5}]"#,
    )?;
    let cancel = Arc::new(AtomicStopSignal::new());
    let calls = vec![
        test_call("c1", "read", r#"{"path":"a.txt"}"#),
        test_call("c2", "read", r#"{"path":"b.txt"}"#),
    ];

    let mut hooked_catalog = env.catalog.clone();
    hooked_catalog.hook_roots = vec![hook_root];
    hooked_catalog.capability_token = Some(env.services.broker.mint_turn_capability(
        &env.engine.storage,
        &hooked_catalog,
        &env.thread_id,
        &env.run_id,
        "turn:hooked".to_owned(),
        env.services.now_unix_ms(),
    )?);
    let skipped = prefetch_parallel_reads(
        &env.engine.storage,
        &env.services,
        &hooked_catalog,
        &cancel,
        &env.thread_id,
        &env.run_id,
        0,
        &env.policy,
        &calls,
    )
    .await;
    assert!(skipped.is_empty());

    let ctx = env.ctx();
    let mut ready = collect_prefetch_candidates(&ctx, 0, &env.policy, &calls).await;
    ready.truncate(1);
    let partial = execute_ready_prefetch(&ctx, &cancel, ready).await;
    assert_eq!(partial.len(), 1);
    assert!(partial.get(&0).is_some_and(|hit| hit.outcome.is_ok()));

    assert_eq!(
        classify_tool_risk("glob", &serde_json::json!({})),
        ToolRiskTier::Tier0ReadOnly
    );
    assert_eq!(
        classify_tool_risk("write", &serde_json::json!({ "path": "a.txt" })),
        ToolRiskTier::Tier1ReversibleEdit
    );
    assert!(crate::tools::works_in_workspace("write"));
    Ok(())
}

#[tokio::test]
async fn execute_ready_prefetch_keeps_pre() -> TestResult {
    let env = PrefetchTestEnv::open("prefetch-cancel", "turn:cancel", false)?;
    let calls = vec![
        test_call("c1", "read", r#"{"path":"a.txt"}"#),
        test_call("c2", "read", r#"{"path":"b.txt"}"#),
    ];
    let ctx = env.ctx();
    let ready = collect_prefetch_candidates(&ctx, 0, &env.policy, &calls).await;
    assert_eq!(ready.len(), 2);

    let cancel = Arc::new(AtomicStopSignal::new());
    crate::providers::trigger_cancel(&cancel);
    let settled = execute_ready_prefetch(&ctx, &cancel, ready).await;
    assert_eq!(settled.len(), 2);
    for idx in [0, 1] {
        let hit = settled.get(&idx).ok_or("missing prefetched hit")?;
        assert!(hit.outcome.is_err());
        assert!(hit.pre_dispatch.step_id.is_some());
    }
    Ok(())
}

#[tokio::test]
async fn dropped_prefetch_future_settles() -> TestResult {
    let env = PrefetchTestEnv::open("prefetch-drop", "turn:drop", false)?;
    let calls = vec![
        test_call("c_drop_1", "read", r#"{"path":"a.txt"}"#),
        test_call("c_drop_2", "read", r#"{"path":"b.txt"}"#),
    ];
    let ctx = env.ctx();
    let ready = collect_prefetch_candidates(&ctx, 0, &env.policy, &calls).await;
    assert_eq!(ready.len(), 2);

    let cancel = Arc::new(AtomicStopSignal::new());
    let settled = Arc::new(tokio::sync::Notify::new());
    let mut guard = PrefetchSettlementGuard::new(&env.engine.storage, &env.run_id, ready.len());
    guard.on_settled = Some(Arc::clone(&settled));
    let mut join_set = crate::task_spawn::ErasedJoinSet::new();
    for (idx, call, _, step_seq, pre_dispatch) in ready {
        guard.register(idx, call.call_id, step_seq, pre_dispatch);
        join_set.spawn(async move { std::future::pending::<PrefetchTaskResult>().await });
    }
    {
        let fut = drive_prefetch_join_set(&mut guard, &mut join_set, &cancel);
        tokio::pin!(fut);
        tokio::select! {
            biased;
            _ = &mut fut => {}
            () = tokio::task::yield_now() => {}
        }
    }
    drop(guard);
    tokio::time::timeout(Duration::from_secs(5), settled.notified()).await?;

    let steps = env.engine.storage.list_run_steps(&env.run_id)?;
    assert_eq!(steps.len(), 2);
    assert!(
        steps
            .iter()
            .all(|s| s.status == bistre_protocol::RunStepStatus::Cancelled)
    );
    let intents = env
        .engine
        .storage
        .list_tool_execution_intents(&env.run_id)?;
    assert_eq!(intents.len(), 2);
    assert!(intents.iter().all(|i| i.state == ToolIntentState::Failed));
    Ok(())
}

#[tokio::test]
async fn panicked_prefetch_task_keeps() -> TestResult {
    let env = PrefetchTestEnv::open("prefetch-panic", "turn:panic", true)?;
    let calls = vec![
        test_call("c_panic_1", "read", r#"{"path":"a.txt"}"#),
        test_call("c_panic_2", "read", r#"{"path":"b.txt"}"#),
    ];
    let ctx = env.ctx();
    let ready = collect_prefetch_candidates(&ctx, 0, &env.policy, &calls).await;
    assert_eq!(ready.len(), 2);

    let mut guard = PrefetchSettlementGuard::new(&env.engine.storage, &env.run_id, ready.len());
    let mut join_set = crate::task_spawn::ErasedJoinSet::new();
    for (idx, call, _, step_seq, pre_dispatch) in ready {
        guard.register(idx, call.call_id, step_seq, pre_dispatch);
        join_set.spawn(async move {
            if idx == 0 {
                std::panic::resume_unwind(Box::new("simulated prefetch panic"));
            }
            (
                idx,
                1_u64,
                Ok(ToolExecutionOutput::simple(
                    "read",
                    ToolRiskTier::Tier0ReadOnly,
                    true,
                    "ok".to_owned(),
                    "beta\n".to_owned(),
                )),
                1,
            )
        });
    }
    let cancel = Arc::new(AtomicStopSignal::new());
    let settled = drive_prefetch_join_set(&mut guard, &mut join_set, &cancel).await;
    assert_eq!(settled.len(), 2);
    let panicked = settled.get(&0).ok_or("missing panicked prefetch handle")?;
    assert!(panicked.outcome.is_err());
    assert!(panicked.pre_dispatch.step_id.is_some());

    let mut parent_id = env.assistant_id.ok_or("missing assistant node")?;
    for (idx, call) in calls.iter().enumerate() {
        let hit = settled.get(&idx).ok_or("missing settled hit")?;
        let is_err = hit.outcome.is_err();
        let status = if is_err {
            bistre_protocol::RunStepStatus::Failed
        } else {
            bistre_protocol::RunStepStatus::Completed
        };
        let intent_state = if is_err {
            ToolIntentState::Failed
        } else {
            ToolIntentState::Completed
        };
        let step = hit.pre_dispatch.step_id.clone().map_or(
            bistre_storage::ToolStepSettlement::Skip,
            |step_id| bistre_storage::ToolStepSettlement::UpdateExisting {
                step_id,
                status,
                output_json: serde_json::json!({ "status": status.as_str() }).to_string(),
                duration_ms: hit.duration_ms,
            },
        );
        parent_id = crate::durability::finish_tool_post_dispatch(
            &env.engine.storage,
            &env.engine.events_tx,
            crate::durability::PostDispatchCommit {
                thread_id: &env.thread_id,
                run_id: &env.run_id,
                parent_id: &parent_id,
                call,
                risk_tier: ToolRiskTier::Tier0ReadOnly,
                intent_state: Some(intent_state),
                step,
                output_text: status.as_str(),
                is_error: is_err,
                media_attachments: Vec::new(),
                diff_text: None,
                checkpoint_id: None,
                duration_ms: hit.duration_ms,
            },
        );
    }
    let steps = env.engine.storage.list_run_steps(&env.run_id)?;
    assert!(
        steps
            .iter()
            .all(|s| s.status != bistre_protocol::RunStepStatus::Running)
    );
    let intents = env
        .engine
        .storage
        .list_tool_execution_intents(&env.run_id)?;
    assert!(
        intents
            .iter()
            .all(|i| i.state != ToolIntentState::Executing)
    );
    Ok(())
}

#[test]
fn prefetch_parallel_reads_runs() -> TestResult {
    use crate::off_worker::test_util::{
        assert_future_runs_blocking_pool, run_with_single_blocking_thread,
    };

    run_with_single_blocking_thread(|| async {
        let env = PrefetchTestEnv::open("prefetch-off-worker", "turn:off-worker", false)?;
        let cancel = Arc::new(AtomicStopSignal::new());
        let calls = vec![
            test_call("c_ow_1", "read", r#"{"path":"a.txt"}"#),
            test_call("c_ow_2", "read", r#"{"path":"b.txt"}"#),
        ];

        // Quiescing the SQLite read pool inside the future (after `BlockingPoolGate::acquire`
        // lets startup tasks settle) blocks `has_pending_steer_lane` until `quiesce` is dropped
        // by the concurrent async task. If it ran inline on this `current_thread` worker, it would
        // deadlock until the timeout.
        let (prefetched, ()) =
            assert_future_runs_blocking_pool(tokio::time::timeout(Duration::from_secs(5), async {
                let quiesce = env.engine.storage.quiesce_read_pool();
                let prefetch_fut = prefetch_parallel_reads(
                    &env.engine.storage,
                    &env.services,
                    &env.catalog,
                    &cancel,
                    &env.thread_id,
                    &env.run_id,
                    0,
                    &env.policy,
                    &calls,
                );
                let release_fut = async move {
                    tokio::task::yield_now().await;
                    tokio::task::yield_now().await;
                    drop(quiesce);
                };
                tokio::join!(prefetch_fut, release_fut)
            }))
            .await??;

        assert_eq!(prefetched.len(), 2);
        assert!(prefetched.get(&0).is_some_and(|hit| hit.outcome.is_ok()));
        assert!(prefetched.get(&1).is_some_and(|hit| hit.outcome.is_ok()));
        let steps = env.engine.storage.list_run_steps(&env.run_id)?;
        assert_eq!(steps.len(), 2);
        let intents = env
            .engine
            .storage
            .list_tool_execution_intents(&env.run_id)?;
        assert_eq!(intents.len(), 2);
        Ok(())
    })
}

#[tokio::test(flavor = "current_thread")]
async fn execute_ready_prefetch_loads() -> TestResult {
    let mut env = PrefetchTestEnv::open("prefetch-privacy", "turn:privacy", false)?;
    let recorder = Arc::new(std::sync::Mutex::new(
        bistre_protocol::replay::ReplayRecorder::new(
            "prefetch-privacy-test".to_owned(),
            bistre_protocol::replay::ReplayLineage::default(),
        ),
    ));
    env.services.replay_recorder = Some(Arc::clone(&recorder));
    let calls = vec![
        test_call("c_priv_1", "read", r#"{"path":"a.txt"}"#),
        test_call("c_priv_2", "read", r#"{"path":"b.txt"}"#),
    ];
    let ctx = env.ctx();
    let ready = collect_prefetch_candidates(&ctx, 0, &env.policy, &calls).await;
    assert_eq!(ready.len(), 2);

    // Hold the SQLite read pool while `execute_ready_prefetch` runs with `replay_recorder` active.
    // `load_private_reqs_fail_closed` checks out a SQLite reader; running it inline on this
    // `current_thread` worker would deadlock before `release_fut` can drop `quiesce`.
    let cancel = Arc::new(AtomicStopSignal::new());
    crate::providers::trigger_cancel(&cancel);
    let quiesce = env.engine.storage.quiesce_read_pool();
    let exec_fut = execute_ready_prefetch(&ctx, &cancel, ready);
    let release_fut = async move {
        tokio::task::yield_now().await;
        tokio::task::yield_now().await;
        drop(quiesce);
    };
    let (settled, ()) = tokio::time::timeout(Duration::from_secs(5), async move {
        tokio::join!(exec_fut, release_fut)
    })
    .await?;
    assert_eq!(settled.len(), 2);
    Ok(())
}

#[tokio::test(flavor = "current_thread")]
async fn prefetch_bounds_concurrency() -> TestResult {
    let env = PrefetchTestEnv::open("prefetch-bounds", "turn:bounds", false)?;
    let ctx = env.ctx();

    let many: Vec<StoredToolCall> = (0..(MAX_PREFETCH_CALLS + 4))
        .map(|i| {
            test_call(
                &format!("c_many_{i}"),
                "read",
                &format!(r#"{{"path":"f{i}.txt"}}"#),
            )
        })
        .collect();
    let bounded = collect_prefetch_candidates(&ctx, 0, &env.policy, &many).await;
    assert_eq!(bounded.len(), MAX_PREFETCH_CALLS);

    let dup_id_calls = vec![
        test_call("dup_id", "read", r#"{"path":"a.txt"}"#),
        test_call("dup_id", "read", r#"{"path":"b.txt"}"#),
        test_call("c_after_dup", "read", r#"{"path":"c.txt"}"#),
    ];
    let dup_id_ready = collect_prefetch_candidates(&ctx, 20, &env.policy, &dup_id_calls).await;
    assert!(dup_id_ready.is_empty());

    let dup_sig_calls = vec![
        test_call("s1", "read", r#"{"path":"same.txt"}"#),
        test_call("s2", "read", r#"{"path":"same.txt"}"#),
        test_call("s3", "read", r#"{"path":"other.txt"}"#),
    ];
    let dup_sig_ready = collect_prefetch_candidates(&ctx, 30, &env.policy, &dup_sig_calls).await;
    assert!(dup_sig_ready.is_empty());
    Ok(())
}

#[tokio::test]
async fn expanded_ro_allow_prefetches_blk() -> TestResult {
    let mut env = PrefetchTestEnv::open("prefetch-expanded", "turn:expanded", false)?;
    for name in [
        "diff",
        "history_search",
        "history_open",
        "mcp_schema",
        "skill_load",
    ] {
        env.catalog
            .canonical_schemas
            .push(crate::WireFunctionDef::new(
                name,
                "",
                crate::WireSchema::default_object(),
            ));
    }
    env.catalog.capability_token = Some(env.services.broker.mint_turn_capability(
        &env.engine.storage,
        &env.catalog,
        &env.thread_id,
        &env.run_id,
        "turn:expanded-cap".to_owned(),
        env.services.now_unix_ms(),
    )?);
    let ctx = env.ctx();
    let expanded_calls = vec![
        test_call("e1", "diff", r#"{"before":"a\n","after":"b\n"}"#),
        test_call("e2", "history_search", r#"{"query":"wal"}"#),
        test_call("e3", "history_open", r#"{"thread_id":"t1"}"#),
        test_call("e4", "mcp_schema", r#"{"tool":"demo"}"#),
        test_call("e5", "skill_load", r#"{"name":"demo"}"#),
    ];
    let ready = collect_prefetch_candidates(&ctx, 0, &env.policy, &expanded_calls).await;
    assert_eq!(ready.len(), 4, "all 4 Tier0 ReplaySafe tools must prefetch");
    assert_eq!(ready.first().map(|r| r.1.name.as_str()), Some("diff"));
    assert_eq!(ready.get(3).map(|r| r.1.name.as_str()), Some("mcp_schema"));

    // Asking permission on `read` fails closed immediately.
    env.catalog
        .permissions
        .insert("read".to_owned(), crate::agent_tools::ToolPermission::Ask);
    let ask_reads = vec![
        test_call("a1", "read", r#"{"path":"a.txt"}"#),
        test_call("a2", "read", r#"{"path":"b.txt"}"#),
    ];
    let blocked = collect_prefetch_candidates(&env.ctx(), 10, &env.policy, &ask_reads).await;
    assert!(blocked.is_empty(), "ToolPermission::Ask must fail closed");
    Ok(())
}

#[tokio::test]
async fn speculative_midstream_prefetch() -> TestResult {
    let env = PrefetchTestEnv::open("prefetch-spec", "turn:spec", false)?;
    let cancel = Arc::new(AtomicStopSignal::new());

    // 1. Dropped speculative prefetcher leaves zero SQLite rows.
    let mut dropped_sp = SpeculativePrefetcher::try_prepare(
        &env.engine.storage,
        &env.services,
        &env.catalog,
        &cancel,
        &env.thread_id,
        &env.run_id,
        &env.policy,
    )
    .await
    .ok_or("expected SpeculativePrefetcher")?;
    let c0 = test_call("sp_drop_0", "read", r#"{"path":"a.txt"}"#);
    dropped_sp.on_tool_call(0, &c0);
    assert!(dropped_sp.matches_call(0, &c0));
    drop(dropped_sp);
    assert_eq!(env.engine.storage.list_run_steps(&env.run_id)?.len(), 0);
    assert_eq!(
        env.engine
            .storage
            .list_tool_execution_intents(&env.run_id)?
            .len(),
        0
    );

    // 2. Handed-off speculative prefetcher adopts even a single leading read followed by edit.
    let mut sp = SpeculativePrefetcher::try_prepare(
        &env.engine.storage,
        &env.services,
        &env.catalog,
        &cancel,
        &env.thread_id,
        &env.run_id,
        &env.policy,
    )
    .await
    .ok_or("expected SpeculativePrefetcher")?;
    let calls = vec![
        test_call("sp_0", "read", r#"{"path":"a.txt"}"#),
        test_call(
            "sp_1",
            "edit",
            r#"{"path":"a.txt","old_string":"a","new_string":"b"}"#,
        ),
        test_call("sp_2", "read", r#"{"path":"b.txt"}"#),
    ];
    for (idx, call) in calls.iter().enumerate() {
        sp.on_tool_call(idx, call);
    }
    assert!(sp.matches_call(0, calls.first().ok_or("missing call 0")?));
    assert!(
        !sp.matches_call(2, calls.get(2).ok_or("missing call 2")?),
        "first mutating call must seal mid-stream speculative prefetch"
    );
    let hits = prefetch_segment_reads(
        &env.engine.storage,
        &env.services,
        &env.catalog,
        &cancel,
        &env.thread_id,
        &env.run_id,
        0,
        &env.policy,
        &calls,
        0,
        Some(sp),
    )
    .await;
    assert_eq!(hits.len(), 1);
    let out = hits
        .get(&0)
        .ok_or("missing adopted hit")?
        .outcome
        .as_ref()
        .map_err(ToString::to_string)?;
    assert!(out.output_text.contains("alpha"));
    assert_eq!(env.engine.storage.list_run_steps(&env.run_id)?.len(), 1);
    Ok(())
}

#[tokio::test]
async fn multi_segment_batch_prefetch() -> TestResult {
    let mut env = PrefetchTestEnv::open("prefetch-multi-seg", "turn:multi-seg", true)?;
    env.catalog
        .permissions
        .insert("edit".to_owned(), crate::agent_tools::ToolPermission::Allow);
    env.catalog
        .canonical_schemas
        .push(crate::WireFunctionDef::new(
            "write",
            "",
            crate::WireSchema::default_object(),
        ));
    env.catalog.capability_token = Some(env.services.broker.mint_turn_capability(
        &env.engine.storage,
        &env.catalog,
        &env.thread_id,
        &env.run_id,
        "turn:multi-seg-cap".to_owned(),
        env.services.now_unix_ms(),
    )?);
    let cancel = Arc::new(AtomicStopSignal::new());
    let prov = env
        .engine
        .storage
        .list_providers()?
        .into_iter()
        .next()
        .ok_or("no builtin provider seeded")?;
    let keys = crate::credentials::KeyRing::new(Vec::new());
    let helper = crate::agent::spawn_subagent::HelperContext {
        provider: &prov,
        keys: &keys,
        model: "test-chat-model",
        cancel_flag: &cancel,
        approval_stop_flag: &cancel,
        run_policy: &env.policy,
        run_stepper: None,
    };
    let calls = vec![
        test_call("ms_0", "write", r#"{"path":"c.txt","content":"gamma\n"}"#),
        test_call("ms_1", "read", r#"{"path":"c.txt"}"#),
        test_call("ms_2", "read", r#"{"path":"a.txt"}"#),
    ];
    let mut step_seq = 0_u32;
    let assistant_id = env.assistant_id.clone().ok_or("missing assistant")?;
    let outcome = crate::agent_tools::execute_tool_batch(
        &env.engine.storage,
        &env.services,
        &env.engine.events_tx,
        &cancel,
        &env.catalog,
        &env.thread_id,
        &env.run_id,
        &assistant_id,
        &mut step_seq,
        &calls,
        &helper,
        &env.policy,
        None,
    )
    .await;
    assert!(outcome.any_succeeded && !outcome.all_failed && !outcome.cancelled);
    assert_eq!(step_seq, 3);
    let nodes = env.engine.storage.list_nodes(&env.thread_id)?;
    let tool_outputs: Vec<&str> = nodes
        .iter()
        .filter(|n| n.role == bistre_protocol::NodeRole::Tool)
        .map(|n| n.content.as_str())
        .collect();
    assert_eq!(tool_outputs.len(), 3);
    assert!(
        tool_outputs.get(1).is_some_and(|t| t.contains("gamma")),
        "post-write parallel read must see freshly written content"
    );
    assert!(tool_outputs.get(2).is_some_and(|t| t.contains("alpha")));
    Ok(())
}

#[tokio::test]
async fn sub_parallel_segment_prefetch() -> TestResult {
    let env = PrefetchTestEnv::open("prefetch-subagent", "turn:subagent", false)?;
    let cancel = Arc::new(AtomicStopSignal::new());
    let prov = env
        .engine
        .storage
        .list_providers()?
        .into_iter()
        .next()
        .ok_or("no builtin provider seeded")?;
    let keys = crate::credentials::KeyRing::new(Vec::new());
    let helper = crate::agent::spawn_subagent::HelperContext {
        provider: &prov,
        keys: &keys,
        model: "test-chat-model",
        cancel_flag: &cancel,
        approval_stop_flag: &cancel,
        run_policy: &env.policy,
        run_stepper: None,
    };
    let calls = vec![
        test_call("sub_0", "read", r#"{"path":"a.txt"}"#),
        test_call("sub_1", "read", r#"{"path":"b.txt"}"#),
        test_call("sub_2", "edit", r#"{"path":"a.txt"}"#),
    ];
    let allowed = vec!["read".to_owned()];
    let batch = crate::tool_batch::execute_subagent_tool_batch(
        &env.engine.storage,
        &env.services,
        &env.engine.events_tx,
        &cancel,
        &env.catalog,
        &env.thread_id,
        &env.run_id,
        &calls,
        &helper,
        &env.policy,
        &allowed,
    )
    .await;
    assert!(!batch.cancelled);
    assert_eq!(batch.outcomes.len(), 3);
    let o0 = batch.outcomes.first().ok_or("missing subagent outcome 0")?;
    let o1 = batch.outcomes.get(1).ok_or("missing subagent outcome 1")?;
    let o2 = batch.outcomes.get(2).ok_or("missing subagent outcome 2")?;
    assert!(!o0.is_error && o0.output_text.contains("alpha"));
    assert!(!o1.is_error && o1.output_text.contains("beta"));
    assert!(o2.is_error && o2.output_text.contains("outside subagent allowlist"));
    assert_eq!(env.engine.storage.list_run_steps(&env.run_id)?.len(), 0);
    Ok(())
}

#[tokio::test]
async fn mismatched_speculative_call() -> TestResult {
    let env = PrefetchTestEnv::open("prefetch-spec-mismatch", "turn:spec-mismatch", false)?;
    let cancel = Arc::new(AtomicStopSignal::new());
    let mut sp = SpeculativePrefetcher::try_prepare(
        &env.engine.storage,
        &env.services,
        &env.catalog,
        &cancel,
        &env.thread_id,
        &env.run_id,
        &env.policy,
    )
    .await
    .ok_or("expected SpeculativePrefetcher")?;

    // Launch speculative read of a.txt at index 0 and let it complete in the JoinSet.
    sp.on_tool_call(0, &test_call("sp_m0", "read", r#"{"path":"a.txt"}"#));
    tokio::task::yield_now().await;
    tokio::time::sleep(Duration::from_millis(15)).await;

    // Committed batch changes call 0 to b.txt (same idx 0, different arguments!) + call 1 a.txt.
    let committed = vec![
        test_call("sp_m0", "read", r#"{"path":"b.txt"}"#),
        test_call("sp_m1", "read", r#"{"path":"a.txt"}"#),
    ];
    let hits = prefetch_segment_reads(
        &env.engine.storage,
        &env.services,
        &env.catalog,
        &cancel,
        &env.thread_id,
        &env.run_id,
        0,
        &env.policy,
        &committed,
        0,
        Some(sp),
    )
    .await;
    assert_eq!(hits.len(), 2);
    let out0 = hits
        .get(&0)
        .ok_or("missing committed hit 0")?
        .outcome
        .as_ref()
        .map_err(ToString::to_string)?;
    let out1 = hits
        .get(&1)
        .ok_or("missing committed hit 1")?
        .outcome
        .as_ref()
        .map_err(ToString::to_string)?;
    assert!(
        out0.output_text.contains("beta"),
        "stale speculative a.txt result corrupted committed b.txt read: {}",
        out0.output_text
    );
    assert!(out1.output_text.contains("alpha"));
    Ok(())
}
