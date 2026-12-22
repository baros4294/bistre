//! Shared fixture definitions and deterministic test ports for `agent_replay_eval`.

use std::collections::{HashMap, VecDeque};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use bistre_core::run_machine::driver::{KernelContinuationConfig, KernelDriver};
use bistre_core::run_machine::ports::{
    LlmStepRequest, LlmTransport, ManualClock, SequentialIdGen, ToolExecutionOutput, ToolRuntime,
};
use bistre_core::run_machine::{ContinuationPlan, FinishKind, StoredToolCall, StreamOutcome};
use bistre_protocol::{
    AgentRunRecord, BistreError, BistreResult, DiagnosticKey, EngineEvent, NodeRole,
    ProviderDialect, ThreadMode, ToolRiskTier, UnattendedPolicy,
};
use bistre_storage::{CreateAgentRunParams, StorageHandle};
use serde::Deserialize;
use tokio::sync::broadcast;

pub(crate) type EvalResult<T = ()> = Result<T, Box<dyn std::error::Error>>;

pub(crate) fn load_fixture<T: for<'de> Deserialize<'de>>(name: &str) -> EvalResult<T> {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("fixtures")
        .join("evals")
        .join(name);
    Ok(serde_json::from_str(&std::fs::read_to_string(path)?)?)
}

#[derive(Debug, Deserialize)]
pub(crate) struct ScriptedToolCall {
    pub(crate) call_id: String,
    pub(crate) name: String,
    pub(crate) arguments_json: String,
}

#[derive(Debug, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub(crate) enum ScriptedLlmTurn {
    Error {
        diagnostic: String,
        detail: String,
    },
    Ok {
        text: String,
        finish_kind: String,
        tool_calls: Vec<ScriptedToolCall>,
    },
}

#[derive(Debug, Deserialize)]
pub(crate) struct ScriptedToolOut {
    pub(crate) ok: bool,
    pub(crate) output_text: String,
}

#[derive(Debug, Deserialize)]
pub(crate) struct RunFixture {
    pub(crate) schema_version: u32,
    pub(crate) model: String,
    pub(crate) provider_id: String,
    pub(crate) initial_clock_ms: i64,
    pub(crate) max_steps: u32,
    pub(crate) max_transport_retries: u32,
    pub(crate) user_prompt: String,
    pub(crate) llm_turns: Vec<ScriptedLlmTurn>,
    pub(crate) tool_outputs: HashMap<String, ScriptedToolOut>,
    pub(crate) expected: RunExpected,
}

#[derive(Debug, Deserialize)]
pub(crate) struct RunExpected {
    pub(crate) final_status: String,
    pub(crate) final_assistant_text: String,
    #[serde(default)]
    pub(crate) request_id_suffixes: Vec<String>,
    #[serde(default)]
    pub(crate) forbidden_tool_substrings: Vec<String>,
    #[serde(default)]
    pub(crate) intent_states: Vec<String>,
}

#[derive(Debug, Deserialize)]
pub(crate) struct ContinuationFixture {
    pub(crate) schema_version: u32,
    pub(crate) model: String,
    pub(crate) provider_id: String,
    pub(crate) initial_clock_ms: i64,
    pub(crate) cases: Vec<ContinuationCase>,
}

#[derive(Debug, Deserialize)]
pub(crate) struct ContinuationCase {
    pub(crate) name: String,
    pub(crate) dialect: String,
    pub(crate) store_enabled: bool,
    pub(crate) background_long_decode: bool,
    pub(crate) use_stateful_chaining: bool,
    pub(crate) hop1_text: String,
    pub(crate) hop1_response_id: Option<String>,
    pub(crate) hop1_seq: Option<u64>,
    pub(crate) hop1_continuation_token: Option<String>,
    pub(crate) hop2_text: String,
    pub(crate) expected_tier: String,
    pub(crate) expected_plan_calls: u32,
}

#[derive(Debug, Deserialize)]
pub(crate) struct PrefetchFixture {
    pub(crate) schema_version: u32,
    pub(crate) initial_clock_ms: i64,
    pub(crate) prefetch_calls: Vec<ScriptedToolCall>,
    pub(crate) expected: PrefetchExpected,
}

#[derive(Debug, Deserialize)]
pub(crate) struct PrefetchExpected {
    pub(crate) illegal_transition_error: String,
    pub(crate) expected_intent_count: usize,
}

#[derive(Debug, Deserialize)]
pub(crate) struct RecoveryFixture {
    pub(crate) schema_version: u32,
    pub(crate) initial_clock_ms: i64,
    pub(crate) boot_recovery: BootRecoveryCase,
    pub(crate) power_recovery: PowerRecoveryCase,
}

#[derive(Debug, Deserialize)]
pub(crate) struct BootRecoveryCase {
    pub(crate) safe_tool_name: String,
    pub(crate) safe_call_id: String,
    pub(crate) unsafe_tool_name: String,
    pub(crate) unsafe_call_id: String,
}

#[derive(Debug, Deserialize)]
pub(crate) struct PowerRecoveryCase {
    pub(crate) non_idempotent_tool_name: String,
    pub(crate) non_idempotent_call_id: String,
    pub(crate) expected_edit_status: String,
}

pub(crate) struct QueueLlm {
    turns: Mutex<VecDeque<BistreResult<StreamOutcome>>>,
    seen_continuations: Mutex<Vec<Option<ContinuationPlan>>>,
}

impl QueueLlm {
    pub(crate) fn new(turns: Vec<BistreResult<StreamOutcome>>) -> Self {
        Self {
            turns: Mutex::new(turns.into()),
            seen_continuations: Mutex::new(Vec::new()),
        }
    }
}

impl LlmTransport for QueueLlm {
    fn stream_step<'a>(
        &'a self,
        request: &'a LlmStepRequest,
    ) -> bistre_core::BoxFuture<'a, BistreResult<StreamOutcome>> {
        Box::pin(async move {
            if let Ok(mut seen) = self.seen_continuations.lock() {
                seen.push(request.continuation.clone());
            }
            self.turns
                .lock()
                .map_err(|_| BistreError::new(DiagnosticKey::InvalidInput))?
                .pop_front()
                .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, "no_turn"))?
        })
    }
}

pub(crate) struct MapToolRuntime {
    pub(crate) outputs: HashMap<String, (bool, String)>,
}

impl ToolRuntime for MapToolRuntime {
    fn execute_tool<'a>(
        &'a self,
        _run_id: &'a str,
        _thread_id: &'a str,
        call: &'a StoredToolCall,
    ) -> bistre_core::BoxFuture<'a, BistreResult<ToolExecutionOutput>> {
        Box::pin(async move {
            let (ok, text) = self.outputs.get(&call.call_id).cloned().unwrap_or_else(|| {
                (
                    false,
                    format!("missing fixture output for {}", call.call_id),
                )
            });
            Ok(ToolExecutionOutput {
                tool_name: call.name.clone(),
                risk_tier: ToolRiskTier::Tier0ReadOnly,
                ok,
                summary: call.name.clone(),
                output_text: text,
                diff_text: None,
                checkpoint_id: None,
                duration_ms: 0,
                media_attachments: Vec::new(),
            })
        })
    }
}

pub(crate) fn parse_dialect(raw: &str) -> ProviderDialect {
    match raw {
        "gemini" | "google_gemini" => ProviderDialect::GoogleGemini,
        "anthropic" => ProviderDialect::Anthropic,
        "custom_openai" => ProviderDialect::CustomOpenAi,
        _ => ProviderDialect::OpenAi,
    }
}

pub(crate) fn build_turns(turns: &[ScriptedLlmTurn]) -> Vec<BistreResult<StreamOutcome>> {
    turns
        .iter()
        .map(|turn| match turn {
            ScriptedLlmTurn::Error { diagnostic, detail } => {
                let key = match diagnostic.as_str() {
                    "ProviderRateLimited" => DiagnosticKey::ProviderRateLimited,
                    _ => DiagnosticKey::ProviderStreamInterrupted,
                };
                Err(BistreError::with_detail(key, detail.clone()))
            }
            ScriptedLlmTurn::Ok {
                text,
                finish_kind,
                tool_calls,
            } => {
                let mut out = StreamOutcome::default();
                out.full_text = text.clone();
                out.finish = Some(match finish_kind.as_str() {
                    "tool_use" => FinishKind::ToolUse,
                    "length" => FinishKind::Length,
                    _ => FinishKind::Stop,
                });
                out.tool_calls = tool_calls
                    .iter()
                    .map(|c| StoredToolCall {
                        call_id: c.call_id.clone(),
                        name: c.name.clone(),
                        arguments_json: c.arguments_json.clone(),
                        thought_signature: None,
                    })
                    .collect();
                Ok(out)
            }
        })
        .collect()
}

pub(crate) fn setup_storage_and_thread(
    prompt: &str,
) -> EvalResult<(tempfile::TempDir, Arc<StorageHandle>, String, String)> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("eval.db"))?;
    let thread = storage.create_thread(None, "eval-thread", ThreadMode::Act, None, None)?;
    let user_node = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        prompt.to_owned(),
        None,
    )?;
    Ok((dir, storage, thread.id, user_node.id))
}

pub(crate) fn create_eval_run(
    storage: &StorageHandle,
    thread_id: &str,
    parent_run_id: Option<String>,
    root_node_id: Option<String>,
    max_steps: u32,
) -> EvalResult<AgentRunRecord> {
    Ok(storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread_id.to_owned(),
        parent_run_id,
        root_node_id,
        mode: ThreadMode::Act,
        max_steps,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?)
}

pub(crate) fn make_driver(
    storage: &Arc<StorageHandle>,
    initial_clock_ms: i64,
    id_prefix: &str,
    turns: Vec<BistreResult<StreamOutcome>>,
    outputs: HashMap<String, (bool, String)>,
    continuation_cfg: KernelContinuationConfig,
) -> KernelDriver<ManualClock, SequentialIdGen, QueueLlm, MapToolRuntime> {
    let (events_tx, _) = broadcast::channel::<EngineEvent>(64);
    KernelDriver {
        storage: Arc::clone(storage),
        events_tx,
        clock: ManualClock::new(initial_clock_ms),
        id_gen: SequentialIdGen::new(id_prefix),
        llm: QueueLlm::new(turns),
        tools: MapToolRuntime { outputs },
        continuation_cfg,
    }
}
