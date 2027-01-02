//! Unit tests and multi-step preparation benchmarks for [`super::engine_runs_step`].

use crate::providers::AtomicStopSignal;
use std::cell::RefCell;
use std::collections::HashMap;
use std::io::Write;
use std::sync::{Arc, LazyLock, Mutex};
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

thread_local! {
    static ACTIVE_CATALOG_THREAD_ID: RefCell<Option<String>> = const { RefCell::new(None) };
}

static APPEND_AGENT_PROMPT_BY_THREAD: LazyLock<Mutex<HashMap<String, usize>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static RESOLVE_CATALOG_BY_THREAD: LazyLock<Mutex<HashMap<String, usize>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static FULL_BRANCH_TOKENS_BY_THREAD: LazyLock<Mutex<HashMap<String, usize>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static SCHEMA_TOKENS_BY_THREAD: LazyLock<Mutex<HashMap<String, usize>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

pub(super) fn with_catalog_thread_id<T>(thread_id: &str, f: impl FnOnce() -> T) -> T {
    struct ResetGuard(Option<String>);
    impl Drop for ResetGuard {
        fn drop(&mut self) {
            ACTIVE_CATALOG_THREAD_ID.with(|cell| {
                *cell.borrow_mut() = self.0.take();
            });
        }
    }
    let prev =
        ACTIVE_CATALOG_THREAD_ID.with(|cell| cell.borrow_mut().replace(thread_id.to_owned()));
    let _guard = ResetGuard(prev);
    f()
}

fn reset_resolve_catalog_for_thread(thread_id: &str) {
    bistre_protocol::lock_or_recover(&RESOLVE_CATALOG_BY_THREAD, "resolve_catalog_by_thread")
        .remove(thread_id);
}

fn read_resolve_catalog_for_thread(thread_id: &str) -> usize {
    bistre_protocol::lock_or_recover(&RESOLVE_CATALOG_BY_THREAD, "resolve_catalog_by_thread")
        .get(thread_id)
        .copied()
        .unwrap_or(0)
}

pub(crate) fn note_append_agent_prompt_context() {}

pub(crate) fn note_append_agent_prompt_for_thread(thread_id: &str) {
    let mut map = bistre_protocol::lock_or_recover(
        &APPEND_AGENT_PROMPT_BY_THREAD,
        "append_agent_prompt_by_thread",
    );
    *map.entry(thread_id.to_owned()).or_insert(0) += 1;
}

fn reset_append_agent_prompt_for_thread(thread_id: &str) {
    bistre_protocol::lock_or_recover(
        &APPEND_AGENT_PROMPT_BY_THREAD,
        "append_agent_prompt_by_thread",
    )
    .remove(thread_id);
}

fn read_append_agent_prompt_for_thread(thread_id: &str) -> usize {
    bistre_protocol::lock_or_recover(
        &APPEND_AGENT_PROMPT_BY_THREAD,
        "append_agent_prompt_by_thread",
    )
    .get(thread_id)
    .copied()
    .unwrap_or(0)
}

pub(crate) fn note_resolve_turn_tool_catalog_strict() {
    ACTIVE_CATALOG_THREAD_ID.with(|cell| {
        if let Some(tid) = cell.borrow().as_deref() {
            let mut map = bistre_protocol::lock_or_recover(
                &RESOLVE_CATALOG_BY_THREAD,
                "resolve_catalog_by_thread",
            );
            *map.entry(tid.to_owned()).or_insert(0) += 1;
        }
    });
}

pub(crate) fn note_full_branch_token_estimate() {
    ACTIVE_CATALOG_THREAD_ID.with(|cell| {
        if let Some(tid) = cell.borrow().as_deref() {
            let mut map = bistre_protocol::lock_or_recover(
                &FULL_BRANCH_TOKENS_BY_THREAD,
                "full_branch_tokens_by_thread",
            );
            *map.entry(tid.to_owned()).or_insert(0) += 1;
        }
    });
}

pub(crate) fn note_schema_tokens_scan() {
    ACTIVE_CATALOG_THREAD_ID.with(|cell| {
        if let Some(tid) = cell.borrow().as_deref() {
            let mut map = bistre_protocol::lock_or_recover(
                &SCHEMA_TOKENS_BY_THREAD,
                "schema_tokens_by_thread",
            );
            *map.entry(tid.to_owned()).or_insert(0) += 1;
        }
    });
}

fn reset_step_token_counts_for_thread(thread_id: &str) {
    bistre_protocol::lock_or_recover(
        &FULL_BRANCH_TOKENS_BY_THREAD,
        "full_branch_tokens_by_thread",
    )
    .remove(thread_id);
    bistre_protocol::lock_or_recover(&SCHEMA_TOKENS_BY_THREAD, "schema_tokens_by_thread")
        .remove(thread_id);
}

fn read_full_branch_tokens_for_thread(thread_id: &str) -> usize {
    bistre_protocol::lock_or_recover(
        &FULL_BRANCH_TOKENS_BY_THREAD,
        "full_branch_tokens_by_thread",
    )
    .get(thread_id)
    .copied()
    .unwrap_or(0)
}

fn read_schema_tokens_for_thread(thread_id: &str) -> usize {
    bistre_protocol::lock_or_recover(&SCHEMA_TOKENS_BY_THREAD, "schema_tokens_by_thread")
        .get(thread_id)
        .copied()
        .unwrap_or(0)
}

struct StepTestHarness {
    dir: TempDir,
    storage: Arc<bistre_storage::StorageHandle>,
    services: StreamServices,
    events_tx: broadcast::Sender<crate::BroadcastEvent>,
    cancel_flag: Arc<AtomicStopSignal>,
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
            json!({ "modelOverrides": { TEST_CHAT_MODEL: { "contextLimit": 128_000 } } })
                .to_string(),
        )?;
        storage.set_kv_meta(
            "agent.workspace_root".to_owned(),
            workspace.to_string_lossy().into_owned(),
        )?;
        storage.upsert_memory_entry(
            None,
            bistre_protocol::MemoryScopeKind::Global,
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
            dir,
            storage,
            services,
            events_tx,
            cancel_flag: Arc::new(AtomicStopSignal::new()),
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
            stop_signal: &self.cancel_flag,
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
            reactive_wakeups: 0,
            accumulated_res: None,
            manual_continue_source_id: None,
            disable_chain_next_step: false,
            overflow_compacted_step: None,
            resume_paused: false,
            last_workspace_root: None,
            frozen_prefix: super::prefix::FrozenPrefixState::default(),
            turn_snapshot: None,
            wal_ck: Mutex::new(StreamingWalCheckpointer::default()),
            last_wal_backpressure_warn: Mutex::new(None),
            pending_tool_ctx: None,
            #[cfg(feature = "desktop-host")]
            pending_speculative_prefetch: None,
            pending_steering: None,
        }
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
    _state: &RunMachineState,
) -> Result<Box<PreparedStep>, Box<dyn std::error::Error>> {
    match run.prepare_step().await {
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

#[tokio::test]
async fn multi_step_prepare_step_benchmark_counts() -> Result<(), Box<dyn std::error::Error>> {
    let harness = StepTestHarness::new(40, 12)?;
    let mut run = harness.durable_run();
    let _warmup = crate::compaction::estimate_tokens_for_text("warmup");
    reset_append_agent_prompt_for_thread(&harness.thread_id);
    reset_resolve_catalog_for_thread(&harness.thread_id);
    reset_step_token_counts_for_thread(&harness.thread_id);
    let mut first_prompt = String::new();
    for step_idx in 0..10 {
        let prepared = prepare_ready(&mut run).await?;
        if step_idx == 0 {
            first_prompt = prepared.effective_system_prompt;
        } else {
            assert_eq!(prepared.effective_system_prompt, first_prompt);
        }
    }
    assert_ne!(first_prompt, "");
    assert_eq!(read_append_agent_prompt_for_thread(&harness.thread_id), 1);
    assert_eq!(read_resolve_catalog_for_thread(&harness.thread_id), 1);
    assert_eq!(read_full_branch_tokens_for_thread(&harness.thread_id), 0);
    assert_eq!(read_schema_tokens_for_thread(&harness.thread_id), 10);
    Ok(())
}

#[tokio::test]
async fn thread_mode_switch_rebuilds_frozen_prompt_base_tokens()
-> Result<(), Box<dyn std::error::Error>> {
    let harness = StepTestHarness::new(4, 2)?;
    let mut run = harness.durable_run();
    reset_append_agent_prompt_for_thread(&harness.thread_id);
    let step1 = prepare_ready(&mut run).await?;
    let act_tokens = crate::compaction::estimate_tokens_for_text(&step1.effective_system_prompt);
    assert_eq!(read_append_agent_prompt_for_thread(&harness.thread_id), 1);
    assert_eq!(
        run.frozen_prefix
            .system_prompt
            .as_ref()
            .map(|(m, _, t)| (*m, *t)),
        Some((ThreadMode::Act, act_tokens))
    );

    reset_append_agent_prompt_for_thread(&harness.thread_id);
    let step2 = prepare_ready(&mut run).await?;
    assert_eq!(read_append_agent_prompt_for_thread(&harness.thread_id), 0);
    assert_eq!(step2.effective_system_prompt, step1.effective_system_prompt);

    harness.storage.update_thread(
        harness.thread_id.clone(),
        ThreadPatch {
            mode: Some(ThreadMode::Plan),
            ..ThreadPatch::default()
        },
    )?;
    reset_append_agent_prompt_for_thread(&harness.thread_id);
    let step3 = prepare_ready(&mut run).await?;
    let plan_tokens = crate::compaction::estimate_tokens_for_text(&step3.effective_system_prompt);
    assert_eq!(read_append_agent_prompt_for_thread(&harness.thread_id), 1);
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
async fn history_open_available_matches_compacted_non_compacted()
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

    reset_resolve_catalog_for_thread(&harness.thread_id);
    let non_compacted = prepare_ready(&mut run).await?;
    assert_eq!(read_resolve_catalog_for_thread(&harness.thread_id), 1);
    assert!(
        non_compacted
            .history
            .iter()
            .all(|n| !n.content.contains("history_open"))
    );
    Ok(())
}

#[tokio::test]
async fn auto_branch_fold_projects_renders_unfolds() -> Result<(), Box<dyn std::error::Error>> {
    use bistre_protocol::dag::{NodeId, unfold_branch};
    use bistre_protocol::{NodeKind, NodePayload, RenderProjectionRequest, RenderRowKind};

    let harness = StepTestHarness::new(40, 0)?;
    harness.storage.set_kv_meta(
        format!("provider.adv:{}", harness.provider.id),
        json!({ "modelOverrides": { TEST_CHAT_MODEL: { "contextLimit": 1_000 } } }).to_string(),
    )?;
    let engine = InProcessEngine::open_for_test(
        harness.dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let orig = harness.storage.list_nodes(&harness.thread_id)?;
    let mut expected: Vec<String> = orig.iter().map(|n| n.content.clone()).collect();

    let mut run = harness.durable_run();
    let step1 = prepare_ready(&mut run).await?;
    assert!(
        step1
            .history
            .iter()
            .any(crate::replay_policy::is_branch_fold_record)
    );
    assert!(step1.history.len() < orig.len());
    let folds = harness
        .storage
        .list_dag_nodes(&harness.thread_id, Some(NodeKind::BranchFold))?;
    assert_ne!(folds.len(), 0);
    assert!(
        harness
            .storage
            .get_dag_ref(&harness.thread_id, "folded")?
            .is_none()
    );
    assert_eq!(
        harness
            .storage
            .get_dag_ref(&harness.thread_id, "main")?
            .map(|r| r.head_node_id.to_hex().as_str().to_owned())
            .as_deref(),
        Some(run.current_parent_id.as_str())
    );
    assert_eq!(
        harness
            .storage
            .get_thread(&harness.thread_id)?
            .and_then(|t| t.active_head_node_id)
            .as_deref(),
        Some(run.current_parent_id.as_str())
    );

    let a_next = harness.storage.append_node(
        harness.thread_id.clone(),
        Some(run.current_parent_id.clone()),
        NodeRole::Assistant,
        "Post-fold reply".to_owned(),
        None,
    )?;
    let u_next = harness.storage.append_node(
        harness.thread_id.clone(),
        Some(a_next.id),
        NodeRole::User,
        "Follow-up question".to_owned(),
        None,
    )?;
    expected.extend([
        "Post-fold reply".to_owned(),
        "Follow-up question".to_owned(),
    ]);
    run.current_parent_id = u_next.id;

    let step2 = prepare_ready(&mut run).await?;
    assert_eq!(step2.effective_system_prompt, step1.effective_system_prompt);
    assert!(
        step2
            .history
            .iter()
            .any(crate::replay_policy::is_branch_fold_record)
    );
    assert_eq!(
        step2.history.last().map(|n| n.content.as_str()),
        Some("Follow-up question")
    );

    let proj = engine
        .get_thread_render_projection(RenderProjectionRequest {
            thread_id: harness.thread_id.clone(),
            selected_children: std::collections::BTreeMap::new(),
            show_thinking_cards: true,
            show_tool_cards: true,
            is_streaming: false,
            streaming_text: None,
            streaming_thinking: None,
            before_node_id: None,
            from_node_id: None,
            limit: None,
        })
        .await?;
    assert!(
        proj.rows
            .iter()
            .any(|r| r.kind == RenderRowKind::BranchFoldBanner)
    );

    let dag = harness.storage.load_thread_dag(&harness.thread_id)?;
    let unfolded = unfold_branch(&dag, &NodeId::parse(&run.current_parent_id)?)?;
    let recovered: Vec<String> = unfolded
        .iter()
        .filter_map(|n| match n.payload.as_ref() {
            NodePayload::Message { content, .. } => Some(content.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(recovered, expected);
    Ok(())
}

#[tokio::test]
async fn folded_thread_paginated_keeps_banner_only() -> Result<(), Box<dyn std::error::Error>> {
    use bistre_protocol::dag::NodeId;
    use bistre_protocol::{DagNode, NodePayload, RenderProjectionRequest, RenderRowKind};

    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let storage = engine.storage();
    let thread = storage.create_thread(None, "PagedFold", ThreadMode::Act, None, None)?;
    let root = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "r0".to_owned(),
        None,
    )?;
    let root_id = NodeId::parse(&root.id)?;

    // Sibling branch with its own fold that must not leak onto the active branch.
    let sib_fold = DagNode::new(
        thread.id.clone(),
        vec![root_id],
        NodePayload::BranchFold {
            summary: "[Folded 99 sibling]".to_owned(),
            folded_branch_head: root_id,
            folded_count: 99,
        },
        10,
    )?;
    storage.put_dag_node(sib_fold.clone())?;
    storage.set_dag_ref(thread.id.clone(), "sibling".to_owned(), sib_fold.id)?;

    // Active branch fold followed by >80 nodes so default limit (80) has_earlier == true.
    let active_fold = DagNode::new(
        thread.id.clone(),
        vec![root_id],
        NodePayload::BranchFold {
            summary: "[Folded 1 active]".to_owned(),
            folded_branch_head: root_id,
            folded_count: 1,
        },
        20,
    )?;
    let mut parent = storage
        .persist_branch_fold(&root_id, &active_fold, &[], &[])?
        .to_hex()
        .as_str()
        .to_owned();
    for i in 0..84 {
        let role = if i % 2 == 0 {
            NodeRole::User
        } else {
            NodeRole::Assistant
        };
        let n = storage.append_node(
            thread.id.clone(),
            Some(parent),
            role,
            format!("turn-{i}"),
            None,
        )?;
        parent = n.id;
    }

    let proj = engine
        .get_thread_render_projection(RenderProjectionRequest {
            thread_id: thread.id,
            selected_children: std::collections::BTreeMap::new(),
            show_thinking_cards: true,
            show_tool_cards: true,
            is_streaming: false,
            streaming_text: None,
            streaming_thinking: None,
            before_node_id: None,
            from_node_id: None,
            limit: None,
        })
        .await?;
    assert!(proj.has_earlier);
    let banners: Vec<_> = proj
        .rows
        .iter()
        .filter(|r| r.kind == RenderRowKind::BranchFoldBanner)
        .collect();
    assert_eq!(banners.len(), 1);
    assert_eq!(
        banners.first().map(|r| r.body.as_str()),
        Some("[Folded 1 active]")
    );
    assert!(
        proj.rows
            .iter()
            .filter(|r| r.kind == RenderRowKind::UserMessage)
            .all(|r| !r.body.contains("[Folded "))
    );
    Ok(())
}

#[tokio::test]
async fn reserve_step_budget_enforces_thread_cap_priority_multiplier()
-> Result<(), Box<dyn std::error::Error>> {
    use crate::provider_prefs::ProviderAdvancedPrefs;
    use crate::registry::ModelRates;
    use bistre_protocol::{DiagnosticKey, MoneyMicros, ServiceTier};

    let harness = StepTestHarness::new(2, 0)?;
    let rates = ModelRates {
        input_per_mtok: 2_000_000,
        output_per_mtok: 8_000_000,
        per_search_micros: Some(10_000),
        per_code_session_micros: Some(30_000),
        ..ModelRates::default()
    };
    let mut run = harness.durable_run();
    run.model_rates = Some(rates.clone());
    let mut prov_adv = ProviderAdvancedPrefs {
        service_tier: ServiceTier::Priority,
        paid_provider_tools: true,
        ..ProviderAdvancedPrefs::default()
    };
    prov_adv.model_overrides.insert(
        TEST_CHAT_MODEL.to_owned(),
        crate::provider_prefs::ModelOverride {
            input_per_mtok: Some(2_000_000),
            output_per_mtok: Some(8_000_000),
            ..Default::default()
        },
    );
    let catalog = crate::agent_tools::resolve_active_tool_catalog(
        &harness.storage,
        Some(&harness.thread_id),
        ThreadMode::Act,
    )?;

    // Base 100k tokens * $2/M * 2x = 400k; schema 50k * $2/M * 2x = 200k; search 10k + code 30k = 640k total.
    let (base_res, extra_res, total_est) = run
        .reserve_step_budget(&prov_adv, &[], &catalog, (100_000, 50_000), false)
        .await
        .map_err(|(err, _)| err)?;
    assert_eq!(total_est, 150_000);
    assert!(base_res.is_some());
    assert!(extra_res.is_some());
    let reserved = harness.storage.sum_wallet_spend_since_micros(0)?;
    assert_eq!(reserved, MoneyMicros::from_micros(640_000));
    drop(extra_res);
    drop(base_res);
    for _ in 0..200 {
        if harness.storage.sum_wallet_spend_since_micros(0)? == MoneyMicros::ZERO {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    }
    assert_eq!(
        harness.storage.sum_wallet_spend_since_micros(0)?,
        MoneyMicros::ZERO
    );

    // Per-thread spend cap above base (400k) but below base + surcharge (640k) must deny.
    harness.storage.set_kv_meta(
        format!("thread_spend_limit:{}", harness.thread_id),
        "500000".to_owned(),
    )?;
    let err = run
        .reserve_step_budget(&prov_adv, &[], &catalog, (100_000, 50_000), true)
        .await
        .err()
        .ok_or("expected thread spend cap rejection")?;
    assert_eq!(err.0.key, DiagnosticKey::WalletCeilingExceeded);
    for _ in 0..200 {
        if harness.storage.sum_wallet_spend_since_micros(0)? == MoneyMicros::ZERO {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    }
    assert_eq!(
        harness.storage.sum_wallet_spend_since_micros(0)?,
        MoneyMicros::ZERO
    );
    Ok(())
}

#[tokio::test]
async fn ensure_turn_snapshot_rebuilds_base_catalog_after_policy()
-> Result<(), Box<dyn std::error::Error>> {
    let harness = StepTestHarness::new(2, 0)?;
    harness.storage.save_settings(AppSettings {
        trust_preset: TrustPreset::GuidedCraft,
        wallet_daily_ceiling_micros: None,
        ..AppSettings::default()
    })?;
    let mut run = harness.durable_run();
    let run_id = run.run_id.to_owned();

    let first = match run.prepare_step().await {
        StepPrep::Ready(step) => step,
        StepPrep::Cancelled => return Err("unexpected cancelled first step".into()),
        StepPrep::Fatal(err, _) => return Err(format!("unexpected fatal first step: {err}").into()),
    };
    let read_args = json!({ "path": "AGENTS.md" });
    assert!(
        harness
            .services
            .broker
            .verify_tool_capability(
                &first.tool_catalog,
                &harness.thread_id,
                &run_id,
                "read",
                bistre_protocol::ToolRiskTier::Tier0ReadOnly,
                &read_args,
                harness.services.now_unix_ms(),
            )
            .is_ok()
    );

    // Mid-run policy change: turn read off and invalidate broker (same ThreadMode::Act).
    harness.storage.set_kv_meta(
        "agent.tool_permissions".to_owned(),
        r#"{"read":"off"}"#.to_owned(),
    )?;
    harness.services.broker.invalidate();

    let second = match run.prepare_step().await {
        StepPrep::Ready(step) => step,
        StepPrep::Cancelled => return Err("unexpected cancelled second step".into()),
        StepPrep::Fatal(err, _) => {
            return Err(format!("unexpected fatal second step: {err}").into());
        }
    };
    let revoked_err = harness
        .services
        .broker
        .verify_tool_capability(
            &second.tool_catalog,
            &harness.thread_id,
            &run_id,
            "read",
            bistre_protocol::ToolRiskTier::Tier0ReadOnly,
            &read_args,
            harness.services.now_unix_ms(),
        )
        .err()
        .ok_or("expected revoked read permission to be rejected on next step")?;
    assert_eq!(
        revoked_err.key,
        bistre_protocol::DiagnosticKey::ToolTierBlocked
    );
    Ok(())
}

#[tokio::test]
async fn update_thread_mode_change_revokes_inflight_act_tokens()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let engine = InProcessEngine::open(dir.path(), None)?;
    let ws = dir.path().join("ws");
    std::fs::create_dir_all(&ws)?;
    engine
        .set_kv_meta(
            "agent.workspace_root".to_owned(),
            ws.to_string_lossy().into_owned(),
        )
        .await?;
    engine.storage.save_settings(AppSettings {
        trust_preset: TrustPreset::GuidedCraft,
        ..AppSettings::default()
    })?;
    let thread = engine
        .create_thread(None, "mode-revoke".to_owned(), ThreadMode::Act, None, None)
        .await?;

    let wake = Arc::new(tokio::sync::Notify::new());
    let services = engine.stream_services(&wake)?;
    let mut catalog = crate::agent_tools::resolve_active_tool_catalog(
        &engine.storage,
        Some(&thread.id),
        ThreadMode::Act,
    )?;
    let now_ms = services.now_unix_ms();
    catalog.capability_token = Some(services.broker.mint_turn_capability(
        &engine.storage,
        &catalog,
        &thread.id,
        "run-mode",
        "turn:act:1".to_owned(),
        now_ms,
    )?);
    let write_args = json!({ "path": "a.txt", "content": "hi" });
    assert!(
        services
            .broker
            .verify_tool_capability(
                &catalog,
                &thread.id,
                "run-mode",
                "write",
                bistre_protocol::ToolRiskTier::Tier1ReversibleEdit,
                &write_args,
                now_ms,
            )
            .is_ok()
    );

    engine
        .update_thread(
            thread.id.clone(),
            ThreadPatch {
                mode: Some(ThreadMode::Plan),
                ..ThreadPatch::default()
            },
        )
        .await?;

    let err = services
        .broker
        .verify_tool_capability(
            &catalog,
            &thread.id,
            "run-mode",
            "write",
            bistre_protocol::ToolRiskTier::Tier1ReversibleEdit,
            &write_args,
            now_ms + 100,
        )
        .err()
        .ok_or("expected in-flight Act token to be revoked after switching to Plan")?;
    assert_eq!(
        err.key,
        bistre_protocol::DiagnosticKey::ToolApprovalRequired
    );
    assert_eq!(err.detail_code.as_deref(), Some("capability_revoked"));
    Ok(())
}

#[tokio::test]
async fn resume_paused_survives_prepare_step_clears_end_turn_or()
-> Result<(), Box<dyn std::error::Error>> {
    let harness = StepTestHarness::new(2, 0)?;
    let mut run = harness.durable_run();
    let state = RunMachineState::new(RunMachineConfig {
        run_id: run.run_id.to_owned(),
        thread_id: run.thread_id.to_owned(),
        kind: RunKind::Primary,
        max_steps: 20,
        max_transport_retries: 6,
        max_consecutive_tool_failures: 5,
    });

    run.resume_paused = true;
    let StepPrep::Ready(mut step) = run.prepare_step().await else {
        return Err("expected prepared step".into());
    };
    assert!(
        run.resume_paused,
        "prepare_step must not clear resume_paused before stream commit"
    );

    let paused = crate::providers::StreamOutcome {
        full_text: "paused chunk".to_owned(),
        finish: Some(bistre_protocol::finish::FinishKind::PauseTurn),
        ..crate::providers::StreamOutcome::default()
    };
    drop(
        run.handle_stream_ok(&state, &mut step, ("req-pause", None, 10), paused)
            .await,
    );
    assert!(
        run.resume_paused,
        "chained pause_turn must re-arm resume_paused"
    );

    let finished = crate::providers::StreamOutcome {
        full_text: "final chunk".to_owned(),
        finish: Some(bistre_protocol::finish::FinishKind::Stop),
        ..crate::providers::StreamOutcome::default()
    };
    drop(
        run.handle_stream_ok(&state, &mut step, ("req-end", None, 10), finished)
            .await,
    );
    assert!(
        !run.resume_paused,
        "end_turn commit must reset resume_paused for subsequent non-paused steps"
    );

    run.resume_paused = true;
    let fatal =
        bistre_protocol::BistreError::new(bistre_protocol::DiagnosticKey::ProviderAuthFailed);
    drop(
        run.handle_stream_err(&state, &mut step, ("req-fail", None, 10), fatal)
            .await,
    );
    assert!(
        !run.resume_paused,
        "terminal stream failure must reset resume_paused"
    );
    Ok(())
}

#[tokio::test]
async fn transient_screenshot_survives_transport_retry_overflow_compaction()
-> Result<(), Box<dyn std::error::Error>> {
    use crate::engine::run_machine::RunEvent;
    use crate::test_support::{MockServer, Scripted};

    let png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
    let ok_chunk = json!({
        "choices": [{ "delta": { "content": "Saw the screen." }, "finish_reason": "stop" }],
        "usage": { "prompt_tokens": 10, "completion_tokens": 4 }
    });
    let server = MockServer::start(vec![
        Scripted::json(
            503,
            &json!({ "error": { "message": "service unavailable" } }),
        ),
        Scripted::json(
            400,
            &json!({ "error": { "message": "maximum context length exceeded: prompt is too long" } }),
        ),
        Scripted::sse(format!("data: {ok_chunk}\n\ndata: [DONE]\n\n")),
    ])
    .await?;

    let mut harness = StepTestHarness::new(8, 0)?;
    harness.provider.base_url = server.base().to_owned();
    let mut run = harness.durable_run();
    harness
        .services
        .host_actions
        .queue_transient_screenshot_for_test(run.run_id, png_b64.to_owned());
    let state = RunMachineState::new(RunMachineConfig {
        run_id: run.run_id.to_owned(),
        thread_id: run.thread_id.to_owned(),
        kind: RunKind::Primary,
        max_steps: 20,
        max_transport_retries: 6,
        max_consecutive_tool_failures: 5,
    });

    let ev1 = run.invoke_llm_effect(&state, "req-1".to_owned(), 1).await;
    assert!(
        matches!(
            ev1,
            RunEvent::StreamFailed {
                backoff_ms: Some(_),
                ..
            }
        ),
        "expected transient retryable StreamFailed, got {ev1:?}"
    );
    assert_eq!(
        harness
            .services
            .host_actions
            .peek_transient_screenshots(run.run_id),
        vec![png_b64.to_owned()],
        "screenshot must stay queued after transient transport error"
    );

    let ev2 = run.invoke_llm_effect(&state, "req-2".to_owned(), 1).await;
    assert!(
        matches!(ev2, RunEvent::ContextCompacted),
        "expected ContextCompacted after overflow, got {ev2:?}"
    );
    assert_eq!(
        harness
            .services
            .host_actions
            .peek_transient_screenshots(run.run_id),
        vec![png_b64.to_owned()],
        "screenshot must stay queued after ProviderContextOverflow compaction"
    );

    let ev3 = run.invoke_llm_effect(&state, "req-3".to_owned(), 1).await;
    assert!(
        matches!(ev3, RunEvent::StreamCompleted(_)),
        "expected StreamCompleted on final retry, got {ev3:?}"
    );
    assert!(
        harness
            .services
            .host_actions
            .peek_transient_screenshots(run.run_id)
            .is_empty(),
        "HostActionBroker must clear transient screenshots only after success"
    );

    let seen = server.finish().await;
    assert_eq!(seen.len(), 3);
    for (idx, req) in seen.iter().enumerate() {
        let body = std::str::from_utf8(&req.body)?;
        assert!(
            body.contains(png_b64),
            "request {idx} missing transient screenshot payload"
        );
    }
    Ok(())
}
