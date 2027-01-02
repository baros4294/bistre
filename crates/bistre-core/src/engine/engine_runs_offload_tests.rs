//! Current-thread Tokio proof tests verifying that `execute_durable_stream_loop`,
//! `DurableRun::prepare_step`, `DurableRun::prepare_hydrated_tool_catalog`, and
//! `RunEffectAdapter` persistence offload SQLite I/O onto Tokio's blocking pool without starving
//! the async worker.

use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll, Waker};
use std::time::Instant;

use bistre_protocol::{
    AppSettings, DiagnosticKey, GenerationParams, MoneyMicros, NodeRole, ProviderDialect,
    ProviderProfile, RunStatus, ThreadMode, TrustPreset, UnattendedPolicy,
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
use crate::off_worker::test_util::{
    BlockingPoolGate, assert_future_runs_on_blocking_pool, run_with_single_blocking_thread,
};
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
    events_tx: broadcast::Sender<crate::BroadcastEvent>,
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
        let engine = InProcessEngine::open_for_test(
            dir.path(),
            bistre_platform::http_clients::provider_client()?,
        )?;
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
            #[cfg(feature = "desktop-host")]
            pending_speculative_prefetch: None,
            pending_steering: None,
            turn_snapshot: None,
        }
    }
}

/// Proves `fut` executes in exactly one `off_worker::blocking` hop with zero inline SQLite
/// read-pool checkouts on the async worker before or after that hop.
async fn assert_single_blocking_hop_no_inline_sqlite<T, Fut>(
    storage: &bistre_storage::StorageHandle,
    fut: Fut,
) -> Result<T, Box<dyn std::error::Error>>
where
    Fut: Future<Output = T>,
{
    let gate1 = BlockingPoolGate::acquire()?;
    let mut fut = Box::pin(fut);
    let waker = Waker::noop();
    let mut cx = Context::from_waker(waker);

    // First poll while both the blocking pool and read pool are held: must offload (Pending)
    // without touching SQLite inline.
    let first_poll = {
        let _quiesce = storage.quiesce_read_pool();
        Pin::as_mut(&mut fut).poll(&mut cx)
    };
    gate1.release().await?;
    assert!(
        matches!(first_poll, Poll::Pending),
        "future completed inline instead of offloading onto the blocking pool"
    );

    // Acquiring gate2 on a single-blocking-thread runtime blocks until hop #1 finishes, then
    // holds the sole blocking thread again. Polling with the read pool quiesced must now complete
    // immediately (Ready), proving no second blocking hop and no post-hop inline SQLite reads.
    let gate2 = BlockingPoolGate::acquire()?;
    let second_poll = {
        let _quiesce = storage.quiesce_read_pool();
        Pin::as_mut(&mut fut).poll(&mut cx)
    };
    gate2.release().await?;
    match second_poll {
        Poll::Ready(val) => Ok(val),
        Poll::Pending => {
            Err("future spawned more than one blocking-pool hop instead of coalescing".into())
        }
    }
}

#[test]
fn prepare_step_runs_in_single_blocking_hop_with_zero_inline_sqlite() -> TestResult {
    run_with_single_blocking_thread(|| async {
        let harness = OffloadHarness::new()?;
        let mut run = harness.durable_run();

        let cold =
            assert_single_blocking_hop_no_inline_sqlite(&harness.storage, run.prepare_step())
                .await?;
        let super::engine_runs::StepPrep::Ready(cold_step) = cold else {
            return Err("expected Ready on cold prepare_step".into());
        };
        assert_eq!(cold_step.ctx_window, Some(64_000));
        assert!(cold_step.tool_catalog.capability_token.is_some());

        let warm =
            assert_single_blocking_hop_no_inline_sqlite(&harness.storage, run.prepare_step())
                .await?;
        let super::engine_runs::StepPrep::Ready(warm_step) = warm else {
            return Err("expected Ready on warm prepare_step".into());
        };
        assert_eq!(warm_step.ctx_window, Some(64_000));
        assert_eq!(
            warm_step.effective_system_prompt,
            cold_step.effective_system_prompt
        );
        Ok(())
    })
}

#[test]
fn prepare_hydrated_tool_catalog_runs_in_single_blocking_hop() -> TestResult {
    run_with_single_blocking_thread(|| async {
        let harness = OffloadHarness::new()?;
        let mut run = harness.durable_run();

        let (catalog, branch_tokens, ctx_window) = assert_single_blocking_hop_no_inline_sqlite(
            &harness.storage,
            run.prepare_hydrated_tool_catalog(1),
        )
        .await?
        .map_err(|(err, _)| err)?;
        assert!(catalog.capability_token.is_some());
        assert!(branch_tokens > 0);
        assert_eq!(ctx_window, Some(64_000));
        Ok(())
    })
}

#[test]
fn handle_effect_sync_ui_step_offload_persistence_on_current_thread() -> TestResult {
    run_with_single_blocking_thread(|| async {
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

        let prepared = assert_single_blocking_hop_no_inline_sqlite(
            &harness.storage,
            run.prepare_llm_step(1, 0, "req-coalesced".to_owned()),
        )
        .await?;
        let super::engine_runs::StepPrep::Ready(step) = prepared else {
            return Err("expected Ready from prepare_llm_step".into());
        };
        assert!(step.step_rec_id.is_some());
        let steps = harness.storage.list_run_steps(&harness.run_id)?;
        assert_eq!(steps.len(), 1);

        let tr_res = assert_future_runs_on_blocking_pool(Box::pin(run.handle_effect(
            &mut state,
            RunEffect::TransitionStatus {
                from: RunStatus::Running,
                to: RunStatus::WaitingForTasks,
                error_key: None,
            },
        )))
        .await??;
        assert!(tr_res.is_none());
        let mid = harness
            .storage
            .get_agent_run(&harness.run_id)?
            .ok_or("missing persisted agent run")?;
        assert_eq!(mid.status, RunStatus::WaitingForTasks);

        let resume_res = assert_future_runs_on_blocking_pool(Box::pin(run.handle_effect(
            &mut state,
            RunEffect::TransitionStatus {
                from: RunStatus::WaitingForTasks,
                to: RunStatus::Running,
                error_key: None,
            },
        )))
        .await??;
        assert!(resume_res.is_none());

        let diag_res = assert_future_runs_on_blocking_pool(Box::pin(run.handle_effect(
            &mut state,
            RunEffect::EmitDiagnostic {
                key: DiagnosticKey::ProviderStreamInterrupted,
                detail_code: Some("offload_test".to_owned()),
            },
        )))
        .await??;
        assert!(diag_res.is_none());

        let fin_res = assert_future_runs_on_blocking_pool(Box::pin(run.handle_effect(
            &mut state,
            RunEffect::FinalizeRun {
                final_status: RunStatus::Completed,
                error_key: None,
                step_index: 1,
                total_cost: MoneyMicros::ZERO,
            },
        )))
        .await??;
        assert!(fin_res.is_none());

        let persisted = harness
            .storage
            .get_agent_run(&harness.run_id)?
            .ok_or("missing persisted agent run")?;
        assert_eq!(persisted.status, RunStatus::Completed);
        Ok(())
    })
}

#[test]
fn execute_durable_stream_loop_startup_offloads_on_current_thread() -> TestResult {
    run_with_single_blocking_thread(|| async {
        let harness = OffloadHarness::new()?;
        harness.stop_signal.request_user_cancel();

        let exit = assert_future_runs_on_blocking_pool(Box::pin(execute_durable_stream_loop(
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
        assert_eq!(exit.node_id, "stream-node-start");
        assert!(exit.cancelled);
        assert!(!exit.failed);
        let persisted = harness
            .storage
            .get_agent_run(&harness.run_id)?
            .ok_or("missing persisted agent run")?;
        assert_eq!(persisted.status, RunStatus::Cancelled);
        Ok(())
    })
}

#[tokio::test(flavor = "current_thread")]
async fn build_stream_options_uses_precomputed_prefs_zero_sqlite_reads() -> TestResult {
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

#[test]
fn post_stream_ok_and_err_run_in_single_blocking_hop_with_zero_inline_sqlite() -> TestResult {
    run_with_single_blocking_thread(|| async {
        let harness = OffloadHarness::new()?;
        let mut run = harness.durable_run();
        let state = RunMachineState::new(RunMachineConfig {
            run_id: harness.run_id.clone(),
            thread_id: harness.thread_id.clone(),
            kind: RunKind::Primary,
            max_steps: 4,
            max_transport_retries: 2,
            max_consecutive_tool_failures: 3,
        });

        let super::engine_runs::StepPrep::Ready(mut step) =
            assert_single_blocking_hop_no_inline_sqlite(
                &harness.storage,
                run.prepare_llm_step(1, 0, "req-ok".to_owned()),
            )
            .await?
        else {
            return Err("expected Ready from prepare_llm_step".into());
        };
        let step_id = step.step_rec_id.take();
        let ok_outcome = crate::providers::StreamOutcome {
            full_text: "Coalesced post-stream commit.".to_owned(),
            finish: Some(bistre_protocol::finish::FinishKind::Stop),
            ..crate::providers::StreamOutcome::default()
        };
        let ev = assert_single_blocking_hop_no_inline_sqlite(
            &harness.storage,
            run.handle_stream_ok(
                &state,
                &mut step,
                ("req-ok", step_id.as_deref(), 15),
                ok_outcome,
            ),
        )
        .await?;
        let super::run_machine::RunEvent::StreamCompleted(hop) = ev else {
            return Err("expected StreamCompleted".into());
        };
        assert!(hop.assistant_node_id.is_some());
        assert!(hop.commit_failed_key.is_none());

        let err = bistre_protocol::BistreError::new(DiagnosticKey::ProviderAuthFailed);
        let err_ev = assert_single_blocking_hop_no_inline_sqlite(
            &harness.storage,
            run.handle_stream_err(&state, &mut step, ("req-err", step_id.as_deref(), 5), err),
        )
        .await?;
        assert!(matches!(
            err_ev,
            super::run_machine::RunEvent::StreamFailed { .. }
        ));
        Ok(())
    })
}

#[test]
fn resolve_tool_steer_runs_in_single_blocking_hop_with_zero_inline_sqlite() -> TestResult {
    run_with_single_blocking_thread(|| async {
        let harness = OffloadHarness::new()?;
        harness.storage.enqueue_steering_message(
            harness.thread_id.clone(),
            Some(harness.run_id.clone()),
            "pivot to tests",
            "[]".to_owned(),
            bistre_protocol::SteeringLane::Steer,
        )?;
        let mut run = harness.durable_run();
        run.pending_steering = Some(super::engine_runs::PendingSteering::ToolSteer);
        let mut state = RunMachineState::new(RunMachineConfig {
            run_id: harness.run_id.clone(),
            thread_id: harness.thread_id.clone(),
            kind: RunKind::Primary,
            max_steps: 4,
            max_transport_retries: 2,
            max_consecutive_tool_failures: 3,
        });

        let ev = assert_single_blocking_hop_no_inline_sqlite(
            &harness.storage,
            Box::pin(run.handle_effect(&mut state, RunEffect::ResolveSteering)),
        )
        .await??;
        assert!(matches!(
            ev,
            Some(super::run_machine::RunEvent::SteeringResolved {
                has_work: true,
                cancelled: false,
                failed_key: None,
            })
        ));
        assert_eq!(
            harness
                .storage
                .list_pending_steering(&harness.thread_id)?
                .len(),
            0
        );
        Ok(())
    })
}
