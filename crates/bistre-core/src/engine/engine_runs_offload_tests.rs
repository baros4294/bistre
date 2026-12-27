//! Current-thread Tokio proof tests verifying that `execute_durable_stream_loop`,
//! `DurableRun::ensure_turn_snapshot`, and `RunEffectAdapter` persistence offload SQLite I/O
//! onto Tokio's blocking pool without starving the async worker.

use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Instant;

use bistre_protocol::{
    AppSettings, DiagnosticKey, EngineEvent, GenerationParams, MoneyMicros, NodeRole,
    ProviderDialect, ProviderProfile, RunStatus, ThreadMode, TrustPreset, UnattendedPolicy,
};
use bistre_storage::CreateAgentRunParams;
use bistre_storage::wal_maintenance::StreamingWalCheckpointer;
use serde_json::json;
use tempfile::{TempDir, tempdir};

use super::engine_runs::{DurableRun, execute_durable_stream_loop};
use super::run_machine::interpreter::{RunEffectAdapter, RunMachineHydration};
use super::run_machine::{RunEffect, RunKind, RunMachineConfig, RunMachineState};
use crate::agent::RunApprovalPolicy;
use crate::credentials::KeyRing;
use crate::providers::AtomicStopSignal;
use crate::registry::{CatalogScope, ModalitySet};
use crate::tests::test_support::{self, TEST_CHAT_MODEL};
use crate::turn_context::StreamServices;
use crate::{InProcessEngine, broadcast};

type TestResult = Result<(), Box<dyn std::error::Error>>;

struct OffloadHarness {
    _dir: TempDir,
    storage: Arc<bistre_storage::StorageHandle>,
    services: StreamServices,
    events_tx: broadcast::Sender<EngineEvent>,
    stop_signal: Arc<AtomicStopSignal>,
    provider: ProviderProfile,
    keys: KeyRing,
    thread_id: String,
    leaf_id: String,
    run_id: String,
}

impl OffloadHarness {
    fn new() -> Result<Self, Box<dyn std::error::Error>> {
        let dir = tempdir()?;
        let engine =
            InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
        let storage = engine.storage();
        storage.save_settings(AppSettings {
            trust_preset: TrustPreset::Strict,
            wallet_daily_ceiling_micros: None,
            ..AppSettings::default()
        })?;
        let provider =
            test_support::provider(ProviderDialect::OpenAi, "https://api.example.test/v1");
        storage.set_kv_meta(
            format!("provider.adv:{}", provider.id),
            json!({ "modelOverrides": { TEST_CHAT_MODEL: { "contextLimit": 64_000 } } })
                .to_string(),
        )?;
        let thread = storage.create_thread(None, "Offload Proof", ThreadMode::Act, None, None)?;
        let user_node = storage.append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "Verify async worker offload.".to_owned(),
            None,
        )?;
        let run_rec = storage.create_agent_run(CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: Some(user_node.id.clone()),
            mode: ThreadMode::Act,
            max_steps: 4,
            unattended_policy: UnattendedPolicy::default(),
            worktree_path: None,
        })?;
        let wake = Arc::new(tokio::sync::Notify::new());
        let services = engine.stream_services(&wake)?;
        let (events_tx, _) = broadcast::channel(64);
        Ok(Self {
            _dir: dir,
            storage,
            services,
            events_tx,
            stop_signal: Arc::new(AtomicStopSignal::new()),
            provider,
            keys: test_support::keys(&["sk-test-key"]),
            thread_id: thread.id,
            leaf_id: user_node.id,
            run_id: run_rec.id,
        })
    }

    fn durable_run(&self) -> DurableRun<'_> {
        DurableRun {
            storage: &self.storage,
            services: &self.services,
            events_tx: &self.events_tx,
            stop_signal: &self.stop_signal,
            thread_id: &self.thread_id,
            run_id: &self.run_id,
            provider: &self.provider,
            keys: &self.keys,
            model: TEST_CHAT_MODEL,
            system_prompt: "You are a helpful assistant.",
            gen_params: GenerationParams::default(),
            stateless_default: false,
            is_local: false,
            scope: CatalogScope::of(&self.provider),
            model_rates: None,
            media_out: ModalitySet::default(),
            reads: None,
            catalog_voice: None,
            media_pick: crate::media_wire::MediaPick::default(),
            run_policy: RunApprovalPolicy::load(&self.storage, &self.run_id),
            persistent_mode: false,
            run_started: Instant::now(),
            current_parent_id: self.leaf_id.clone(),
            current_stream_node_id: "stream-node-0".to_owned(),
            last_ui_step_index: 0,
            cum_in_tokens: 0,
            cum_cached_tokens: 0,
            cum_out_tokens: 0,
            last_ctx_tokens: 0,
            any_cost_known: false,
            task_control_offered: false,
            prune_offered: false,
            retry_started: None,
            pending_retry_err: None,
            reactive_wakeups: 0,
            accumulated_res: None,
            manual_continue_source_id: None,
            disable_chain_next_step: false,
            overflow_compacted_step: None,
            resume_paused: false,
            last_workspace_root: None,
            frozen_prefix: super::prefix::FrozenPrefixState::default(),
            wal_ck: Mutex::new(StreamingWalCheckpointer::default()),
            last_wal_backpressure_warn: Mutex::new(None),
            pending_tool_ctx: None,
            pending_steering: None,
            turn_snapshot: None,
        }
    }
}

async fn run_with_current_thread_ticker<T, Fut>(
    fut: Fut,
) -> Result<(T, usize), tokio::task::JoinError>
where
    Fut: Future<Output = T>,
{
    let done = Arc::new(AtomicBool::new(false));
    let ticks = Arc::new(AtomicUsize::new(0));
    let done_bg = Arc::clone(&done);
    let ticks_bg = Arc::clone(&ticks);
    let ticker = tokio::spawn(async move {
        while !done_bg.load(Ordering::Relaxed) {
            ticks_bg.fetch_add(1, Ordering::Relaxed);
            tokio::task::yield_now().await;
        }
    });
    let out = fut.await;
    done.store(true, Ordering::Relaxed);
    ticker.await?;
    Ok((out, ticks.load(Ordering::Relaxed)))
}

#[tokio::test(flavor = "current_thread")]
async fn ensure_turn_snapshot_offloads_to_blocking_pool_on_current_thread() -> TestResult {
    let harness = OffloadHarness::new()?;
    let mut run = harness.durable_run();

    let (first_res, miss_ticks) = run_with_current_thread_ticker(async {
        let snap = run.ensure_turn_snapshot().await.map_err(|(e, _)| e)?;
        Ok::<(ThreadMode, Option<u64>), bistre_protocol::BistreError>((snap.mode, snap.ctx_window))
    })
    .await?;
    let (mode, ctx_window) = first_res?;
    assert_eq!(mode, ThreadMode::Act);
    assert_eq!(ctx_window, Some(64_000));
    assert!(
        miss_ticks >= 1,
        "ensure_turn_snapshot cache miss must yield current-thread worker to blocking pool"
    );

    let (second_res, hit_ticks) = run_with_current_thread_ticker(async {
        let snap = run.ensure_turn_snapshot().await.map_err(|(e, _)| e)?;
        Ok::<ThreadMode, bistre_protocol::BistreError>(snap.mode)
    })
    .await?;
    assert_eq!(second_res?, ThreadMode::Act);
    assert!(
        hit_ticks >= 1,
        "ensure_turn_snapshot mode check must yield current-thread worker to blocking pool"
    );
    Ok(())
}

#[tokio::test(flavor = "current_thread")]
async fn handle_effect_and_sync_ui_step_offload_persistence_on_current_thread() -> TestResult {
    let harness = OffloadHarness::new()?;
    let mut run = harness.durable_run();
    let mut state = RunMachineState::new(RunMachineConfig {
        run_id: harness.run_id.clone(),
        thread_id: harness.thread_id.clone(),
        kind: RunKind::Primary,
        max_steps: 4,
        max_transport_retries: 2,
        max_consecutive_tool_failures: 3,
    });

    let ((), sync_ticks) = run_with_current_thread_ticker(run.sync_ui_step(1)).await?;
    assert!(sync_ticks >= 1, "sync_ui_step must offload emit_logged");

    let (tr_res, tr_ticks) = run_with_current_thread_ticker(Box::pin(run.handle_effect(
        &mut state,
        RunEffect::TransitionStatus {
            from: RunStatus::Running,
            to: RunStatus::WaitingForTasks,
            error_key: None,
        },
    )))
    .await?;
    assert!(tr_res?.is_none());
    assert!(
        tr_ticks >= 1,
        "TransitionStatus must offload persist_live_status"
    );
    let mid = harness
        .storage
        .get_agent_run(&harness.run_id)?
        .ok_or("missing persisted agent run")?;
    assert_eq!(mid.status, RunStatus::WaitingForTasks);

    let (resume_res, resume_ticks) = run_with_current_thread_ticker(Box::pin(run.handle_effect(
        &mut state,
        RunEffect::TransitionStatus {
            from: RunStatus::WaitingForTasks,
            to: RunStatus::Running,
            error_key: None,
        },
    )))
    .await?;
    assert!(resume_res?.is_none());
    assert!(resume_ticks >= 1, "resume TransitionStatus must offload");

    let (diag_res, diag_ticks) = run_with_current_thread_ticker(Box::pin(run.handle_effect(
        &mut state,
        RunEffect::EmitDiagnostic {
            key: DiagnosticKey::ProviderStreamInterrupted,
            detail_code: Some("offload_test".to_owned()),
        },
    )))
    .await?;
    assert!(diag_res?.is_none());
    assert!(
        diag_ticks >= 1,
        "EmitDiagnostic must offload emit_diag_logged"
    );

    let (fin_res, fin_ticks) = run_with_current_thread_ticker(Box::pin(run.handle_effect(
        &mut state,
        RunEffect::FinalizeRun {
            final_status: RunStatus::Completed,
            error_key: None,
            step_index: 1,
            total_cost: MoneyMicros::ZERO,
        },
    )))
    .await?;
    assert!(fin_res?.is_none());
    assert!(fin_ticks >= 1, "FinalizeRun must offload finish_run");

    let persisted = harness
        .storage
        .get_agent_run(&harness.run_id)?
        .ok_or("missing persisted agent run")?;
    assert_eq!(persisted.status, RunStatus::Completed);
    Ok(())
}

#[tokio::test(flavor = "current_thread")]
async fn execute_durable_stream_loop_startup_offloads_on_current_thread() -> TestResult {
    let harness = OffloadHarness::new()?;
    harness.stop_signal.request_user_cancel();

    let ((stream_node_id, cancelled, failed), ticks) =
        run_with_current_thread_ticker(Box::pin(execute_durable_stream_loop(
            &harness.storage,
            &harness.services,
            &harness.events_tx,
            &harness.stop_signal,
            &harness.thread_id,
            &harness.run_id,
            harness.leaf_id.clone(),
            "stream-node-start".to_owned(),
            &harness.provider,
            &harness.keys,
            TEST_CHAT_MODEL,
            "You are a helpful assistant.",
            GenerationParams::default(),
            false,
            4,
            RunMachineHydration::default(),
        )))
        .await?;
    assert_eq!(stream_node_id, "stream-node-start");
    assert!(cancelled);
    assert!(!failed);
    assert!(
        ticks >= 1,
        "execute_durable_stream_loop startup reads must offload onto blocking pool"
    );
    let persisted = harness
        .storage
        .get_agent_run(&harness.run_id)?
        .ok_or("missing persisted agent run")?;
    assert_eq!(persisted.status, RunStatus::Cancelled);
    Ok(())
}

#[tokio::test(flavor = "current_thread")]
async fn build_stream_options_uses_precomputed_prefs_with_zero_sqlite_reads() -> TestResult {
    let harness = OffloadHarness::new()?;
    harness.storage.set_kv_meta(
        format!("thread_reply_prefill:{}", harness.thread_id),
        "Sure, here is".to_owned(),
    )?;
    harness.storage.set_kv_meta(
        format!("provider.adv:{}", harness.provider.id),
        json!({
            "providerTools": true,
            "modelOverrides": { TEST_CHAT_MODEL: { "contextLimit": 64_000 } }
        })
        .to_string(),
    )?;
    crate::capability_cache::record_capability(
        &harness.storage,
        harness.provider.dialect,
        &harness.provider.base_url,
        TEST_CHAT_MODEL,
        crate::capability_cache::CachedCapability::NoStreamOptions,
        harness.services.now_unix_ms(),
    );

    let mut run = harness.durable_run();
    let super::engine_runs::StepPrep::Ready(step) = run.prepare_step().await else {
        return Err("expected PreparedStep::Ready".into());
    };

    // Holding the read-pool quiesce guard on this thread guarantees any synchronous SQLite read
    // inside `build_stream_options` would deadlock instead of returning immediately.
    let _quiesce = harness.storage.quiesce_read_pool();
    let opts = run.build_stream_options(&step, "req-zero-sql", &[]);
    assert_eq!(opts.reply_prefill.as_deref(), Some("Sure, here is"));
    assert!(opts.provider_tools);
    assert!(
        opts.cached_caps
            .contains(&crate::capability_cache::CachedCapability::NoStreamOptions)
    );
    Ok(())
}
