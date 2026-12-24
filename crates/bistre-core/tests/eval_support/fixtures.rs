//! Versioned JSON fixture definitions for `agent_replay_eval`.

use std::collections::HashMap;
use std::path::PathBuf;

use bistre_core::run_machine::{FinishKind, StoredToolCall, StreamOutcome};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ProviderDialect};
use serde::Deserialize;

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
pub(crate) struct RunFixture {
    pub(crate) schema_version: u32,
    pub(crate) model: String,
    pub(crate) initial_clock_ms: i64,
    pub(crate) user_prompt: String,
    pub(crate) llm_turns: Vec<ScriptedLlmTurn>,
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
    pub(crate) model: String,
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
pub(crate) struct SubagentDelegationFixture {
    pub(crate) schema_version: u32,
    pub(crate) model: String,
    pub(crate) initial_clock_ms: i64,
    pub(crate) user_prompt: String,
    pub(crate) workspace_files: HashMap<String, String>,
    pub(crate) parent_turns: Vec<ScriptedLlmTurn>,
    pub(crate) subagent_turns: Vec<ScriptedLlmTurn>,
    pub(crate) expected: SubagentDelegationExpected,
}

#[derive(Debug, Deserialize)]
pub(crate) struct SubagentDelegationExpected {
    pub(crate) final_status: String,
    pub(crate) final_assistant_text: String,
    pub(crate) expect_waiting_for_tasks: bool,
    pub(crate) expected_subagent_status: String,
    pub(crate) expected_subagent_intent_states: Vec<String>,
}

#[derive(Debug, Deserialize)]
pub(crate) struct CrashPowerFixture {
    pub(crate) schema_version: u32,
    pub(crate) model: String,
    pub(crate) initial_clock_ms: i64,
    pub(crate) workspace_files: HashMap<String, String>,
    pub(crate) boot_recovery: BootCrashCase,
    pub(crate) power_recovery: PowerSuspendCase,
}

#[derive(Debug, Deserialize)]
pub(crate) struct BootCrashCase {
    pub(crate) user_prompt: String,
    pub(crate) pre_crash_turns: Vec<ScriptedLlmTurn>,
    pub(crate) resume_turns: Vec<ScriptedLlmTurn>,
    pub(crate) expected_resumed_text: String,
}

#[derive(Debug, Deserialize)]
pub(crate) struct PowerSuspendCase {
    pub(crate) user_prompt: String,
    pub(crate) turns: Vec<ScriptedLlmTurn>,
    pub(crate) expected_after_power_status: String,
}

#[derive(Debug, Deserialize)]
pub(crate) struct SteerFixture {
    pub(crate) schema_version: u32,
    pub(crate) model: String,
    pub(crate) initial_clock_ms: i64,
    pub(crate) user_prompt: String,
    pub(crate) workspace_files: HashMap<String, String>,
    pub(crate) steer_message: String,
    pub(crate) llm_turns: Vec<ScriptedLlmTurn>,
    pub(crate) expected: SteerExpected,
}

#[derive(Debug, Deserialize)]
pub(crate) struct SteerExpected {
    pub(crate) final_status: String,
    pub(crate) final_assistant_text: String,
    pub(crate) expected_steer_injected: bool,
}

#[derive(Debug, Deserialize)]
pub(crate) struct WaitingApprovalFixture {
    pub(crate) schema_version: u32,
    pub(crate) model: String,
    pub(crate) initial_clock_ms: i64,
    pub(crate) workspace_files: HashMap<String, String>,
    pub(crate) grant_case: ApprovalCase,
    pub(crate) deny_case: ApprovalCase,
}

#[derive(Debug, Deserialize)]
pub(crate) struct ApprovalCase {
    pub(crate) user_prompt: String,
    pub(crate) llm_turns: Vec<ScriptedLlmTurn>,
    pub(crate) expected_file_content: String,
    pub(crate) expected_assistant_text: String,
}

#[derive(Debug, Deserialize)]
pub(crate) struct PlanModeFixture {
    pub(crate) schema_version: u32,
    pub(crate) model: String,
    pub(crate) initial_clock_ms: i64,
    pub(crate) ask_user_case: PlanPauseCase,
    pub(crate) exit_plan_case: PlanPauseCase,
}

#[derive(Debug, Deserialize)]
pub(crate) struct PlanPauseCase {
    pub(crate) user_prompt: String,
    pub(crate) llm_turns: Vec<ScriptedLlmTurn>,
    pub(crate) expected_tool_name: String,
    pub(crate) expected_llm_calls: usize,
}

#[derive(Debug, Deserialize)]
pub(crate) struct OverflowCompactionFixture {
    pub(crate) schema_version: u32,
    pub(crate) model: String,
    pub(crate) initial_clock_ms: i64,
    pub(crate) seed_pairs: usize,
    pub(crate) user_prompt: String,
    pub(crate) llm_turns: Vec<ScriptedLlmTurn>,
    pub(crate) expected: OverflowExpected,
}

#[derive(Debug, Deserialize)]
pub(crate) struct OverflowExpected {
    pub(crate) final_status: String,
    pub(crate) final_assistant_text: String,
    pub(crate) expected_llm_calls: usize,
}

#[derive(Debug, Deserialize)]
pub(crate) struct ToolFailureBreakerFixture {
    pub(crate) schema_version: u32,
    pub(crate) model: String,
    pub(crate) initial_clock_ms: i64,
    pub(crate) user_prompt: String,
    pub(crate) llm_turns: Vec<ScriptedLlmTurn>,
    pub(crate) expected: BreakerExpected,
}

#[derive(Debug, Deserialize)]
pub(crate) struct BreakerExpected {
    pub(crate) final_status: String,
    pub(crate) expected_error_detail: String,
    pub(crate) expected_llm_calls: usize,
}

#[derive(Debug, Deserialize)]
pub(crate) struct WorktreeConflictFixture {
    pub(crate) schema_version: u32,
    pub(crate) model: String,
    pub(crate) initial_clock_ms: i64,
    pub(crate) base_file_path: String,
    pub(crate) base_file_content: String,
    pub(crate) user_prompt: String,
    pub(crate) parent_turns: Vec<ScriptedLlmTurn>,
    pub(crate) worker_a_turns: Vec<ScriptedLlmTurn>,
    pub(crate) worker_b_turns: Vec<ScriptedLlmTurn>,
    pub(crate) expected: WorktreeConflictExpected,
}

#[derive(Debug, Deserialize)]
pub(crate) struct WorktreeConflictExpected {
    pub(crate) final_status: String,
    pub(crate) expected_worker_count: usize,
    pub(crate) expected_conflict_on_second_apply: bool,
}

#[derive(Debug, Deserialize)]
pub(crate) struct McpFailoverFixture {
    pub(crate) schema_version: u32,
    pub(crate) model: String,
    pub(crate) initial_clock_ms: i64,
    pub(crate) server_id: String,
    pub(crate) server_name: String,
    pub(crate) remote_tool_name: String,
    pub(crate) tool_result_text: String,
    pub(crate) user_prompt: String,
    pub(crate) llm_turns: Vec<ScriptedLlmTurn>,
    pub(crate) expected: McpFailoverExpected,
}

#[derive(Debug, Deserialize)]
pub(crate) struct McpFailoverExpected {
    pub(crate) final_status: String,
    pub(crate) final_assistant_text: String,
    pub(crate) expected_negotiated_protocol: String,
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
                    "ProviderContextOverflow" => DiagnosticKey::ProviderContextOverflow,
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
                out.full_text.clone_from(text);
                out.dispatched = true;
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
