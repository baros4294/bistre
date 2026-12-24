//! Unit tests and multi-step preparation benchmarks for [`super::engine_runs_step`].

use std::cell::Cell;
use std::io::Write;
use std::sync::atomic::AtomicBool;
use std::sync::{Arc, Mutex};
use std::time::Instant;

use bistre_protocol::{
    AppSettings, GenerationParams, NodeRole, ProviderDialect, ProviderProfile, ThreadMode,
    ThreadPatch, TrustPreset,
};
use bistre_storage::wal_maintenance::StreamingWalCheckpointer;
use serde_json::json;
use tempfile::{TempDir, tempdir};

use super::engine_runs::{DurableRun, PreparedStep, StepPrep};
use super::run_machine::{RunKind, RunMachineConfig, RunMachineState};
use crate::agent::RunApprovalPolicy;
use crate::credentials::KeyRing;
use crate::registry::{CatalogScope, ModalitySet};
use crate::tests::test_support::{self, TEST_CHAT_MODEL};
use crate::turn_context::StreamServices;
use crate::{InProcessEngine, broadcast};

#[derive(Default, Debug, Clone, Copy, PartialEq, Eq)]
struct StepCounters {
    append_agent_prompt: usize,
    resolve_catalog: usize,
    full_branch_tokens: usize,
    schema_tokens: usize,
}

thread_local! {
    static COUNTERS: Cell<StepCounters> = Cell::new(StepCounters::default());
}

fn bump(f: impl FnOnce(&mut StepCounters)) {
    COUNTERS.with(|c| {
        let mut v = c.get();
        f(&mut v);
        c.set(v);
    });
}

pub(crate) fn note_append_agent_prompt_context() {
    bump(|v| v.append_agent_prompt += 1);
}

pub(crate) fn note_resolve_turn_tool_catalog_strict() {
    bump(|v| v.resolve_catalog += 1);
}

pub(crate) fn note_full_branch_token_estimate() {
    bump(|v| v.full_branch_tokens += 1);
}

pub(crate) fn note_schema_tokens_scan() {
    bump(|v| v.schema_tokens += 1);
}

fn reset_counters() {
    COUNTERS.with(|c| c.set(StepCounters::default()));
}

fn read_counters() -> StepCounters {
    COUNTERS.with(Cell::get)
}

struct StepTestHarness {
    _dir: TempDir,
    storage: Arc<bistre_storage::StorageHandle>,
    services: StreamServices,
    events_tx: broadcast::Sender<crate::EngineEvent>,
    cancel_flag: Arc<AtomicBool>,
    provider: ProviderProfile,
    keys: KeyRing,
    thread_id: String,
    leaf_id: String,
}

impl StepTestHarness {
    fn new(
        history_nodes: usize,
        mcp_tool_count: usize,
    ) -> Result<Self, Box<dyn std::error::Error>> {
        let dir = tempdir()?;
        let workspace = dir.path().join("workspace");
        std::fs::create_dir_all(&workspace)?;
        std::fs::File::create(workspace.join("AGENTS.md"))?
            .write_all(b"# Workspace Instructions\nVerify changes.\n")?;
        for idx in 0..4 {
            let skill_dir = workspace
                .join(".agents/skills")
                .join(format!("skill-{idx}"));
            std::fs::create_dir_all(&skill_dir)?;
            let body =
                format!("---\nname: skill-{idx}\ndescription: Skill {idx}\n---\nBody {idx}.\n");
            std::fs::File::create(skill_dir.join("SKILL.md"))?.write_all(body.as_bytes())?;
        }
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
            json!({ "modelOverrides": { TEST_CHAT_MODEL: { "contextLimit": 128_000 } } })
                .to_string(),
        )?;
        storage.set_kv_meta(
            "agent.workspace_root".to_owned(),
            workspace.to_string_lossy().into_owned(),
        )?;
        storage.upsert_memory_entry(
            None,
            "global".to_owned(),
            String::new(),
            "preferred_style".to_owned(),
            "Keep responses concise.".to_owned(),
            None,
            true,
        )?;
        seed_mcp_cache(&storage, mcp_tool_count)?;
        let thread = storage.create_thread(None, "Step Test", ThreadMode::Act, None, None)?;
        let leaf_id = seed_history(&storage, &thread.id, history_nodes)?;
        let wake = Arc::new(tokio::sync::Notify::new());
        let services = engine.stream_services(&wake)?;
        let (events_tx, _) = broadcast::channel(64);
        Ok(Self {
            _dir: dir,
            storage,
            services,
            events_tx,
            cancel_flag: Arc::new(AtomicBool::new(false)),
            provider,
            keys: test_support::keys(&["sk-test-key"]),
            thread_id: thread.id,
            leaf_id,
        })
    }

    fn durable_run(&self) -> DurableRun<'_> {
        DurableRun {
            storage: &self.storage,
            services: &self.services,
            events_tx: &self.events_tx,
            cancel_flag: &self.cancel_flag,
            thread_id: &self.thread_id,
            run_id: "run-step-bench",
            provider: &self.provider,
            keys: &self.keys,
            model: TEST_CHAT_MODEL,
            system_prompt: "You are a helpful coding assistant.",
            gen_params: GenerationParams::default(),
            stateless_default: false,
            is_local: false,
            scope: CatalogScope::of(&self.provider),
            model_rates: None,
            media_out: ModalitySet::default(),
            reads: None,
            catalog_voice: None,
            media_pick: crate::media_wire::MediaPick::default(),
            run_policy: RunApprovalPolicy::load(&self.storage, "run-step-bench"),
            persistent_mode: false,
            run_started: Instant::now(),
            current_parent_id: self.leaf_id.clone(),
            current_stream_node_id: "stream-node".to_owned(),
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
            compaction_count: 0,
            last_compaction_step: None,
            reactive_wakeups: 0,
            accumulated_res: None,
            manual_continue_source_id: None,
            disable_chain_next_step: false,
            resume_paused: false,
            last_workspace_root: None,
            frozen_prefix: super::prefix::FrozenPrefixState::default(),
            compaction_frontier: None,
            wal_ck: Mutex::new(StreamingWalCheckpointer::default()),
            last_wal_backpressure_warn: Mutex::new(None),
            run_finalized_in_commit: false,
            pending_tool_ctx: None,
            pending_steering: None,
        }
    }

    fn machine_state(&self) -> RunMachineState {
        RunMachineState::new(RunMachineConfig {
            run_id: "run-step-bench".to_owned(),
            thread_id: self.thread_id.clone(),
            kind: RunKind::Primary,
            max_steps: 20,
            max_transport_retries: 6,
            max_consecutive_tool_failures: 5,
        })
    }
}

fn seed_mcp_cache(
    storage: &bistre_storage::StorageHandle,
    count: usize,
) -> Result<(), Box<dyn std::error::Error>> {
    storage.set_kv_meta(
        "agent.mcp_servers".to_owned(),
        json!([{
            "id": "bench-srv", "name": "Bench MCP", "transport": "http",
            "command": "", "args": [], "url": "http://127.0.0.1:9999", "enabled": true
        }])
        .to_string(),
    )?;
    let tools: Vec<_> = (0..count)
        .map(|i| {
            json!({
                "server_id": "bench-srv",
                "name": format!("mcp_tool_{i:02}"),
                "description": format!("Cached MCP tool {i}"),
                "input_schema": {
                    "type": "object",
                    "properties": { "query": { "type": "string" }, "limit": { "type": "integer" } },
                    "required": ["query"]
                }
            })
        })
        .collect();
    storage.set_kv_meta(
        "mcp.tools_cache:bench-srv".to_owned(),
        json!(tools).to_string(),
    )?;
    Ok(())
}

fn seed_history(
    storage: &bistre_storage::StorageHandle,
    thread_id: &str,
    history_nodes: usize,
) -> Result<String, Box<dyn std::error::Error>> {
    let mut parent = None;
    for i in 0..history_nodes {
        let role = if i % 2 == 0 {
            NodeRole::User
        } else {
            NodeRole::Assistant
        };
        let node = storage.append_node(
            thread_id.to_owned(),
            parent,
            role,
            format!("Turn {i}: investigating architecture and validating step budgets."),
            None,
        )?;
        parent = Some(node.id);
    }
    if history_nodes.is_multiple_of(2) {
        let node = storage.append_node(
            thread_id.to_owned(),
            parent,
            NodeRole::User,
            "Continue to the next step.".to_owned(),
            None,
        )?;
        parent = Some(node.id);
    }
    Ok(parent.ok_or("missing history leaf")?)
}

async fn prepare_ready_with_state(
    run: &mut DurableRun<'_>,
    state: &RunMachineState,
) -> Result<Box<PreparedStep>, Box<dyn std::error::Error>> {
    match run.prepare_step(state, None).await {
        StepPrep::Ready(p) => Ok(p),
        _ => Err("prepare_step did not return Ready".into()),
    }
}

async fn prepare_ready(
    run: &mut DurableRun<'_>,
) -> Result<Box<PreparedStep>, Box<dyn std::error::Error>> {
    let state = RunMachineState::new(RunMachineConfig {
        run_id: run.run_id.to_owned(),
        thread_id: run.thread_id.to_owned(),
        kind: RunKind::Primary,
        max_steps: 20,
        max_transport_retries: 6,
        max_consecutive_tool_failures: 5,
    });
    prepare_ready_with_state(run, &state).await
}

fn fresh_total_tokens(step: &PreparedStep) -> u64 {
    crate::compaction::estimate_branch_tokens_for_model(
        &step.effective_system_prompt,
        &step.history,
        Some(TEST_CHAT_MODEL),
    )
    .saturating_add(step.tool_catalog.schema_tokens(Some(TEST_CHAT_MODEL)))
}

#[tokio::test]
async fn multi_step_prepare_step_benchmark_and_counts() -> Result<(), Box<dyn std::error::Error>> {
    let harness = StepTestHarness::new(40, 12)?;
    let mut run = harness.durable_run();
    let _warmup = crate::compaction::estimate_tokens_for_text("warmup");
    reset_counters();
    let mut first_prompt = String::new();
    for step_idx in 0..10 {
        let prepared = prepare_ready(&mut run).await?;
        if step_idx == 0 {
            first_prompt = prepared.effective_system_prompt;
        } else {
            assert_eq!(prepared.effective_system_prompt, first_prompt);
        }
    }
    let counts = read_counters();
    assert_ne!(first_prompt, "");
    assert_eq!(counts.append_agent_prompt, 1);
    assert_eq!(counts.resolve_catalog, 10);
    assert_eq!(counts.full_branch_tokens, 0);
    assert_eq!(counts.schema_tokens, 10);
    Ok(())
}

#[tokio::test]
async fn thread_mode_switch_rebuilds_frozen_prompt_and_base_tokens()
-> Result<(), Box<dyn std::error::Error>> {
    let harness = StepTestHarness::new(4, 2)?;
    let mut run = harness.durable_run();
    reset_counters();
    let step1 = prepare_ready(&mut run).await?;
    let act_tokens = crate::compaction::estimate_tokens_for_text(&step1.effective_system_prompt);
    assert_eq!(read_counters().append_agent_prompt, 1);
    assert_eq!(
        run.frozen_prefix
            .system_prompt
            .as_ref()
            .map(|(m, _, t)| (*m, *t)),
        Some((ThreadMode::Act, act_tokens))
    );

    reset_counters();
    let step2 = prepare_ready(&mut run).await?;
    assert_eq!(read_counters().append_agent_prompt, 0);
    assert_eq!(step2.effective_system_prompt, step1.effective_system_prompt);

    harness.storage.update_thread(
        harness.thread_id.clone(),
        ThreadPatch {
            mode: Some(ThreadMode::Plan),
            ..ThreadPatch::default()
        },
    )?;
    reset_counters();
    let step3 = prepare_ready(&mut run).await?;
    let plan_tokens = crate::compaction::estimate_tokens_for_text(&step3.effective_system_prompt);
    assert_eq!(read_counters().append_agent_prompt, 1);
    assert_ne!(step3.effective_system_prompt, step1.effective_system_prompt);
    assert_eq!(
        run.frozen_prefix
            .system_prompt
            .as_ref()
            .map(|(m, _, t)| (*m, *t)),
        Some((ThreadMode::Plan, plan_tokens))
    );
    Ok(())
}

#[tokio::test]
async fn history_open_available_matches_compacted_non_compacted_and_disabled_permission()
-> Result<(), Box<dyn std::error::Error>> {
    let harness = StepTestHarness::new(1, 0)?;
    let append_masked =
        |parent: Option<String>, cid: &str| -> Result<String, Box<dyn std::error::Error>> {
            let a = harness.storage.append_node(
                harness.thread_id.clone(),
                parent,
                NodeRole::Assistant,
                "calling tool".to_owned(),
                Some(
                    json!({ "tool_calls": [{ "id": cid, "name": "read", "arguments": "{}" }] })
                        .to_string(),
                ),
            )?;
            let t = harness.storage.append_node(
                harness.thread_id.clone(),
                Some(a.id),
                NodeRole::Tool,
                "large tool output payload".to_owned(),
                Some(json!({ "tool_call_id": cid, "tool_name": "read" }).to_string()),
            )?;
            harness.storage.set_kv_meta(
                format!("thread_masked_tools:{}", harness.thread_id),
                json!([t.id]).to_string(),
            )?;
            Ok(t.id)
        };
    let t1 = append_masked(Some(harness.leaf_id.clone()), "tc-1")?;
    let mut run = harness.durable_run();
    run.current_parent_id = t1.clone();

    reset_counters();
    let non_compacted = prepare_ready(&mut run).await?;
    assert_eq!(read_counters().resolve_catalog, 1);
    assert!(
        non_compacted
            .history
            .iter()
            .all(|n| !n.content.contains("history_open"))
    );

    let summary = harness.storage.append_node(
        harness.thread_id.clone(),
        Some(t1),
        NodeRole::CompactionSummary,
        "Summary of prior turns".to_owned(),
        Some(json!({ "compacted_count": 3 }).to_string()),
    )?;
    run.current_parent_id = append_masked(Some(summary.id), "tc-2")?;
    reset_counters();
    let compacted = prepare_ready(&mut run).await?;
    assert_eq!(read_counters().resolve_catalog, 1);
    assert!(
        compacted
            .history
            .iter()
            .any(|n| n.content.contains("history_open"))
    );

    harness.storage.set_kv_meta(
        "agent.tool_permissions".to_owned(),
        json!({ "history_open": "off" }).to_string(),
    )?;
    reset_counters();
    let disabled = prepare_ready(&mut run).await?;
    assert_eq!(read_counters().resolve_catalog, 1);
    assert!(
        disabled
            .history
            .iter()
            .all(|n| !n.content.contains("history_open"))
    );
    Ok(())
}

#[tokio::test]
async fn step_token_estimate_matches_fresh_bpe_across_goal_dynamic_tools_and_continuation()
-> Result<(), Box<dyn std::error::Error>> {
    let harness = StepTestHarness::new(6, 4)?;
    crate::goal::set_objective(
        &harness.storage,
        &harness.thread_id,
        "Verify token estimates",
    )?;
    let mut run = harness.durable_run();
    run.task_control_offered = true;
    run.prune_offered = true;

    reset_counters();
    let step_normal = prepare_ready(&mut run).await?;
    assert_eq!(read_counters().full_branch_tokens, 0);
    assert_eq!(read_counters().schema_tokens, 1);
    assert_eq!(
        step_normal.estimated_input_tokens,
        fresh_total_tokens(&step_normal)
    );

    let mut state = harness.machine_state();
    state.auto_continue_count = 1;
    state.incomplete_reason = Some(crate::continuation::IncompleteReason::StreamInterrupted);
    run.accumulated_res = Some(crate::providers::StreamOutcome {
        full_text: "Partial answer that stopped mid-sentence while explaining step prep."
            .to_owned(),
        ..crate::providers::StreamOutcome::default()
    });
    reset_counters();
    let step_cont = prepare_ready_with_state(&mut run, &state).await?;
    assert_eq!(read_counters().full_branch_tokens, 0);
    assert_eq!(read_counters().schema_tokens, 1);
    assert!(step_cont.hop_is_continuation);
    assert_eq!(
        step_cont.estimated_input_tokens,
        fresh_total_tokens(&step_cont)
    );
    Ok(())
}

#[test]
fn maybe_precompact_counts_success_resets_ctx() -> Result<(), Box<dyn std::error::Error>> {
    // 1. Short history where compact_before_send returns None: compaction_count stays 0.
    let small = StepTestHarness::new(2, 0)?;
    let mut run_small = small.durable_run();
    run_small.last_ctx_tokens = 120_000;
    assert!(!run_small.maybe_precompact(0, Some(128_000), 120_000));
    assert_eq!(run_small.compaction_count, 0);
    assert_eq!(run_small.last_compaction_step, None);
    assert_eq!(run_small.last_ctx_tokens, 120_000);

    // 2. Large history where compact_before_send succeeds: count increments and last_ctx_tokens resets.
    let large = StepTestHarness::new(40, 0)?;
    for idx in 0..20 {
        let content = format!("Turn {idx} payload: {}", "z".repeat(1_200));
        let u = large.storage.append_node(
            large.thread_id.clone(),
            Some(
                large
                    .storage
                    .get_thread(&large.thread_id)?
                    .and_then(|t| t.active_head_node_id)
                    .unwrap_or_else(|| large.leaf_id.clone()),
            ),
            NodeRole::User,
            content.clone(),
            None,
        )?;
        large.storage.append_node(
            large.thread_id.clone(),
            Some(u.id),
            NodeRole::Assistant,
            content,
            None,
        )?;
    }
    let mut run_large = large.durable_run();
    run_large.current_parent_id = large
        .storage
        .get_thread(&large.thread_id)?
        .and_then(|t| t.active_head_node_id)
        .ok_or("missing head")?;
    run_large.last_ctx_tokens = 120_000;
    assert!(run_large.maybe_precompact(0, Some(32_000), 30_000));
    assert_eq!(run_large.compaction_count, 1);
    assert_eq!(run_large.last_compaction_step, Some(0));
    assert_eq!(run_large.last_ctx_tokens, 0);
    Ok(())
}

#[tokio::test]
async fn prepare_step_reuses_frontier_cache() -> Result<(), Box<dyn std::error::Error>> {
    let harness = StepTestHarness::new(2, 0)?;
    let mut parent = harness.leaf_id.clone();
    for idx in 0..20_usize {
        let a = harness.storage.append_node(
            harness.thread_id.clone(),
            Some(parent),
            NodeRole::Assistant,
            format!("Calling tool {idx}"),
            Some(
                json!({ "tool_calls": [{ "id": format!("call-{idx}"), "name": "read", "arguments": r#"{"path":"src/lib.rs"}"# }] })
                    .to_string(),
            ),
        )?;
        let t = harness.storage.append_node(
            harness.thread_id.clone(),
            Some(a.id),
            NodeRole::Tool,
            format!("# src/lib.rs (lines 1..80)\n{}", "line content ".repeat(180)),
            Some(json!({ "tool_result": { "call_id": format!("call-{idx}"), "name": "read", "is_error": false } }).to_string()),
        )?;
        parent = t.id;
    }
    let tail_asst = harness.storage.append_node(
        harness.thread_id.clone(),
        Some(parent),
        NodeRole::Assistant,
        "Analyzed reads.".to_owned(),
        None,
    )?;
    let u_next = harness.storage.append_node(
        harness.thread_id.clone(),
        Some(tail_asst.id),
        NodeRole::User,
        "Continue step 1.".to_owned(),
        None,
    )?;
    harness.storage.set_kv_meta(
        format!("provider.adv:{}", harness.provider.id),
        json!({ "modelOverrides": { TEST_CHAT_MODEL: { "contextLimit": 8_000 } } }).to_string(),
    )?;
    let mut run = harness.durable_run();
    run.current_parent_id = u_next.id;

    crate::compaction::reset_read_index_full_build_count();
    let _step1 = prepare_ready(&mut run).await?;
    let frontier1 = run.compaction_frontier.as_ref().ok_or("frontier1")?;
    let frozen_upto = frontier1.compact_upto_idx().ok_or("frozen_upto")?;
    let frozen_arcs: Vec<Arc<bistre_protocol::NodeRecord>> = frontier1
        .nodes()
        .get(..=frozen_upto)
        .ok_or("frozen_arcs")?
        .to_vec();
    assert_eq!(crate::compaction::read_index_full_build_count(), 0);

    let u_step2 = harness.storage.append_node(
        harness.thread_id.clone(),
        Some(run.current_parent_id.clone()),
        NodeRole::User,
        "Continue step 2.".to_owned(),
        None,
    )?;
    run.current_parent_id = u_step2.id;
    let _step2 = prepare_ready(&mut run).await?;
    assert_eq!(crate::compaction::read_index_full_build_count(), 0);
    let frontier2 = run.compaction_frontier.as_ref().ok_or("frontier2")?;
    for (idx, prev) in frozen_arcs.iter().enumerate() {
        let cur = frontier2.nodes().get(idx).ok_or("cur node")?;
        assert!(Arc::ptr_eq(prev, cur));
    }
    Ok(())
}
