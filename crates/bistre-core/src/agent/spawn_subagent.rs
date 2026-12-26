//! Stateless `spawn_subagent` runner (~240 LOC).
//!
//! Replaces the legacy 7.9kL dual-actor / git-worktree apparatus with a single,
//! bounded, stateless child turn that inherits clean read/write permissions from
//! the parent, never deadlocks on unserviced approval channels, and returns a
//! structured summary back to the parent turn.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, GenerationParams, NodeRecord, NodeRole,
    ProviderProfile, ReasoningEffort, SpendPurpose, ThreadMode, ToolRiskTier,
};
use bistre_storage::StorageHandle;
use serde_json::{Value, json};
use tokio::sync::broadcast;
use uuid::Uuid;

use crate::agent::RunApprovalPolicy;
use crate::agent_tools::{ActiveToolCatalog, ToolPermission, permission_key};
use crate::credentials::KeyRing;
use crate::engine_runs::StreamServices;
use crate::providers::{StreamRequestOptions, stream_completion_with_options};
use crate::replay_policy::StoredToolCall;
use crate::tool_batch::execute_subagent_tool_batch;
use crate::tools::ToolExecutionOutput;
use crate::tools::untrusted::wrap_untrusted;
use crate::turn_context::{PromptBudget, reserve_paid_request};

/// Hard ceiling on steps a stateless subagent may execute.
const MAX_SUBAGENT_STEPS: u32 = 12;
/// Hard wall-clock ceiling per stateless subagent invocation.
const SUBAGENT_TIMEOUT: Duration = Duration::from_secs(90);
/// Maximum characters returned from a subagent back to its parent turn.
const MAX_SUBAGENT_OUTPUT_CHARS: usize = 16_000;

const READ_ONLY_TOOLS: &[&str] = &["read", "grep", "glob", "diff"];
const READ_WRITE_TOOLS: &[&str] = &["read", "grep", "glob", "diff", "edit", "write", "shell"];

/// Shared parent-turn provider/cancellation/policy context passed through tool dispatch.
pub(crate) struct HelperContext<'a, 's> {
    pub(crate) provider: &'a ProviderProfile,
    pub(crate) keys: &'a KeyRing,
    pub(crate) model: &'a str,
    pub(crate) cancel_flag: &'a Arc<AtomicBool>,
    pub(crate) approval_stop_flag: &'a Arc<AtomicBool>,
    pub(crate) run_policy: &'a RunApprovalPolicy,
    pub(crate) run_stepper: Option<&'a crate::engine::run_machine::interpreter::LiveRunStepper<'s>>,
}

/// Subagent capability profile.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum SubagentMode {
    Explore,
    Verifier,
    Worker,
}

impl SubagentMode {
    pub(crate) fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "verifier" | "verify" => Self::Verifier,
            "worker" | "edit" | "write" => Self::Worker,
            _ => Self::Explore,
        }
    }

    pub(crate) const fn as_str(self) -> &'static str {
        match self {
            Self::Explore => "explore",
            Self::Verifier => "verifier",
            Self::Worker => "worker",
        }
    }

    pub(crate) const fn is_read_only(self) -> bool {
        !matches!(self, Self::Worker)
    }

    fn system_prompt(self) -> &'static str {
        match self {
            Self::Explore => {
                "Read-only explore subagent. Inspect files with read/grep/glob/diff and return a concise, factual summary with exact file paths and line numbers."
            }
            Self::Verifier => {
                "Independent read-only verifier. Verify the claim directly against workspace files and return confirmed or refuted with exact file paths and evidence."
            }
            Self::Worker => {
                "Focused worker subagent. Complete the requested task using the allowed workspace tools, verify your changes, and return a concise summary of edits and test results."
            }
        }
    }
}

/// Canonical tool schema for `spawn_subagent`.
#[must_use]
pub(crate) fn spawn_subagent_schema() -> Value {
    json!({
        "name": "spawn_subagent",
        "description": "Spawn a stateless bounded subagent to inspect files or perform a focused task, returning a structured result to this turn.",
        "parameters": crate::tools::parse_schema(
            r#"{"type":"object","properties":{"task":{"type":"string","description":"Clear, self-contained task prompt for the subagent."},"mode":{"type":"string","enum":["explore","verifier","worker"],"description":"Capability mode: explore (read-only), verifier (read-only), or worker (read/write if parent allows)."},"max_steps":{"type":"integer","description":"Optional step budget (1..=12, default 6)."}},"required":["task"]}"#
        )
    })
}

/// Computes the monotonically attenuated tool allowlist for a stateless subagent.
#[must_use]
pub(crate) fn allowed_tools_for_subagent(
    mode: SubagentMode,
    parent_thread_mode: ThreadMode,
    parent_catalog: &ActiveToolCatalog,
) -> Vec<String> {
    let effective_read_only = mode.is_read_only()
        || parent_thread_mode == ThreadMode::Plan
        || parent_catalog.policy_unreadable;
    let candidates = if effective_read_only {
        READ_ONLY_TOOLS
    } else {
        READ_WRITE_TOOLS
    };
    candidates
        .iter()
        .filter(|&&name| {
            parent_catalog
                .permissions
                .get(permission_key(name))
                .copied()
                .is_none_or(|p| p != ToolPermission::Off)
        })
        .map(|&name| name.to_owned())
        .collect()
}

fn build_subagent_catalog(
    mode: SubagentMode,
    parent_catalog: &ActiveToolCatalog,
    allowed: &[String],
) -> ActiveToolCatalog {
    let child_schemas: Vec<Value> = parent_catalog
        .canonical_schemas
        .iter()
        .filter(|schema| {
            schema
                .get("name")
                .and_then(Value::as_str)
                .is_some_and(|n| allowed.iter().any(|a| a == n))
        })
        .cloned()
        .collect();
    ActiveToolCatalog {
        canonical_schemas: child_schemas,
        workspace_root: parent_catalog.workspace_root.clone(),
        workspace_roots: parent_catalog.workspace_roots.clone(),
        hook_roots: parent_catalog.hook_roots.clone(),
        permissions: parent_catalog.permissions.clone(),
        trust_preset: parent_catalog.trust_preset,
        policy_unreadable: parent_catalog.policy_unreadable,
        read_only: mode.is_read_only() || parent_catalog.read_only,
        ..ActiveToolCatalog::default()
    }
}

fn settle_subagent_spend(
    reservation: Option<crate::wallet::SpendReservation>,
    services: &StreamServices,
    helper: &HelperContext<'_, '_>,
    prov_adv: &crate::provider_prefs::ProviderAdvancedPrefs,
    usage: &bistre_protocol::UsageMetrics,
) {
    let Some(reservation) = reservation else {
        return;
    };
    let rates = prov_adv.resolve_rates(
        helper.model,
        services.pricing.snapshot().lookup(
            &crate::registry::CatalogScope::of(helper.provider),
            helper.model,
        ),
    );
    let cost = crate::providers::estimate_cost_micros(helper.provider, rates, usage)
        .unwrap_or(bistre_protocol::MoneyMicros::ZERO);
    if let Err(err) = reservation.settle(
        cost,
        usage.input_tokens,
        usage.output_tokens,
        "settled".to_owned(),
    ) {
        tracing::warn!(
            key = err.key.as_key(),
            "subagent wallet spend settle failed"
        );
    }
}

/// Scoped per-subagent cancel flag that mirrors the parent flag and triggers on drop
/// without mutating the parent turn's cancel flag.
struct SubagentCancelGuard {
    child: Arc<AtomicBool>,
    mirror: Option<tokio::task::JoinHandle<()>>,
}

impl SubagentCancelGuard {
    fn new(parent: &Arc<AtomicBool>) -> Self {
        let child = Arc::new(AtomicBool::new(parent.load(Ordering::SeqCst)));
        let mirror = if child.load(Ordering::SeqCst) {
            None
        } else {
            let parent_c = Arc::clone(parent);
            let child_c = Arc::clone(&child);
            Some(tokio::spawn(async move {
                crate::providers::until_cancelled(&parent_c).await;
                crate::providers::trigger_cancel(&child_c);
            }))
        };
        Self { child, mirror }
    }
}

impl Drop for SubagentCancelGuard {
    fn drop(&mut self) {
        if let Some(handle) = self.mirror.take() {
            handle.abort();
        }
        crate::providers::trigger_cancel(&self.child);
    }
}

/// Entry point called by `agent_tools::dispatch_with_progress` for `spawn_subagent`.
#[expect(
    clippy::too_many_arguments,
    reason = "Forwards parent run handles so subagent turns share the parent tool pipeline."
)]
pub(crate) async fn dispatch_spawn_subagent(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    parent_catalog: &ActiveToolCatalog,
    helper: &HelperContext<'_, '_>,
    events_tx: &broadcast::Sender<EngineEvent>,
    thread_id: &str,
    run_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    dispatch_spawn_subagent_with_timeout(
        storage,
        services,
        parent_catalog,
        helper,
        events_tx,
        thread_id,
        run_id,
        args,
        SUBAGENT_TIMEOUT,
    )
    .await
}

#[expect(
    clippy::too_many_arguments,
    reason = "Forwards parent run handles with explicit timeout for deterministic testing."
)]
pub(crate) async fn dispatch_spawn_subagent_with_timeout(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    parent_catalog: &ActiveToolCatalog,
    helper: &HelperContext<'_, '_>,
    events_tx: &broadcast::Sender<EngineEvent>,
    thread_id: &str,
    run_id: &str,
    args: &Value,
    timeout: Duration,
) -> BistreResult<ToolExecutionOutput> {
    let task = args
        .get("task")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, "missing_task"))?;

    let mode = args
        .get("mode")
        .and_then(Value::as_str)
        .map_or(SubagentMode::Explore, SubagentMode::parse);
    let max_steps = args
        .get("max_steps")
        .and_then(Value::as_u64)
        .and_then(|v| match u32::try_from(v) {
            Ok(n) => Some(n),
            Err(_) => None,
        })
        .map_or(6, |v| v.clamp(1, MAX_SUBAGENT_STEPS));

    let parent_mode = if parent_catalog.read_only {
        ThreadMode::Plan
    } else {
        ThreadMode::Act
    };
    let allowed = allowed_tools_for_subagent(mode, parent_mode, parent_catalog);
    let sub_catalog = build_subagent_catalog(mode, parent_catalog, &allowed);
    let tools_wire = sub_catalog.wire_tools_for_dialect(helper.provider.dialect);
    let is_local = crate::net::is_loopback_url(&helper.provider.base_url);
    let subagent_id = Uuid::now_v7().to_string();

    let mut history = vec![synthetic_node(thread_id, NodeRole::User, task.to_owned())];
    let system_prompt = mode.system_prompt().to_owned();
    let prov_adv = crate::provider_prefs::load_provider_advanced(storage, &helper.provider.id);
    let cancel_guard = SubagentCancelGuard::new(helper.cancel_flag);
    let sub_cancel = Arc::clone(&cancel_guard.child);
    let sub_helper = HelperContext {
        provider: helper.provider,
        keys: helper.keys,
        model: helper.model,
        cancel_flag: &sub_cancel,
        approval_stop_flag: helper.approval_stop_flag,
        run_policy: helper.run_policy,
        run_stepper: helper.run_stepper,
    };
    let fut = async {
        let _cancel_guard = cancel_guard;
        let mut final_text = String::new();
        for step in 0..max_steps {
            if sub_cancel.load(Ordering::SeqCst) {
                return Err(BistreError::with_detail(
                    DiagnosticKey::ProviderRequestFailed,
                    "subagent_cancelled",
                ));
            }
            let reservation = if is_local {
                None
            } else {
                let (res, _) = reserve_paid_request(
                    storage,
                    services,
                    thread_id,
                    sub_helper.provider,
                    &prov_adv,
                    sub_helper.model,
                    PromptBudget::Prompt(&system_prompt),
                    &history,
                    SpendPurpose::Helper,
                )
                .await?;
                Some(res)
            };
            let gen_params = GenerationParams {
                reasoning_effort: ReasoningEffort::Low,
                ..GenerationParams::default()
            };
            let opts = StreamRequestOptions {
                tools_wire: (!tools_wire.is_empty()).then_some(tools_wire.as_slice()),
                private_requests: true,
                allow_insecure_http: prov_adv.allow_insecure_http,
                storage: Some(storage),
                endpoint_path: prov_adv.endpoint_path.as_deref(),
                auth_mode: prov_adv.auth_mode,
                disable_legacy_fallback: !prov_adv.use_legacy_fallback,
                ..StreamRequestOptions::default()
            };
            let outcome = stream_completion_with_options(
                &services.http,
                sub_helper.provider,
                sub_helper.keys,
                sub_helper.model,
                &system_prompt,
                &history,
                gen_params,
                Some(&services.data_dir),
                &opts,
                &sub_cancel,
                |_| {},
                |_| {},
            )
            .await?;

            settle_subagent_spend(
                reservation,
                services,
                &sub_helper,
                &prov_adv,
                &outcome.usage,
            );

            if outcome.cancelled || sub_cancel.load(Ordering::SeqCst) {
                return Err(BistreError::with_detail(
                    DiagnosticKey::ProviderRequestFailed,
                    "subagent_cancelled",
                ));
            }

            if !outcome.full_text.trim().is_empty() {
                final_text = outcome.full_text.clone();
            }
            if outcome.tool_calls.is_empty() {
                break;
            }
            history.push(synthetic_node(
                thread_id,
                NodeRole::Assistant,
                outcome.full_text,
            ));

            let stored_calls: Vec<StoredToolCall> = outcome
                .tool_calls
                .into_iter()
                .enumerate()
                .map(|(idx, call)| {
                    let raw_id = if call.call_id.trim().is_empty() {
                        format!("call_{idx}")
                    } else {
                        call.call_id
                    };
                    StoredToolCall {
                        call_id: format!("subagent:{subagent_id}:s{step}:{raw_id}"),
                        name: call.name,
                        arguments_json: call.arguments_json,
                        thought_signature: call.thought_signature,
                    }
                })
                .collect();
            let batch = execute_subagent_tool_batch(
                storage,
                services,
                events_tx,
                &sub_cancel,
                &sub_catalog,
                thread_id,
                run_id,
                &stored_calls,
                &sub_helper,
                sub_helper.run_policy,
                &allowed,
            )
            .await;
            if batch.cancelled {
                return Err(BistreError::with_detail(
                    DiagnosticKey::ProviderRequestFailed,
                    "subagent_cancelled",
                ));
            }
            history.push(synthetic_node(
                thread_id,
                NodeRole::User,
                batch.outputs.join("\n\n"),
            ));
        }
        Ok(final_text)
    };

    let raw_summary = match tokio::time::timeout(timeout, fut).await {
        Ok(Ok(text)) => text,
        Ok(Err(err)) => return Err(err),
        Err(_) => {
            return Err(BistreError::with_detail(
                DiagnosticKey::ProviderRequestFailed,
                "subagent_timeout",
            ));
        }
    };

    let bounded: String = raw_summary
        .chars()
        .take(MAX_SUBAGENT_OUTPUT_CHARS)
        .collect();
    let wrapped = wrap_untrusted(&format!("subagent:{}", mode.as_str()), &bounded);
    Ok(ToolExecutionOutput::simple(
        "spawn_subagent",
        ToolRiskTier::Tier2ExternalSideEffect,
        true,
        format!("subagent ({}) completed", mode.as_str()),
        wrapped,
    ))
}

fn synthetic_node(thread_id: &str, role: NodeRole, content: String) -> NodeRecord {
    NodeRecord {
        id: Uuid::now_v7().to_string(),
        thread_id: thread_id.to_owned(),
        parent_id: None,
        role,
        content,
        provider_meta_json: None,
        created_at_ms: crate::turn_context::utc_now_unix_ms(),
    }
}

#[cfg(test)]
#[path = "spawn_subagent_tests.rs"]
mod tests;
