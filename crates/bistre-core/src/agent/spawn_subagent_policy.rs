//! Policy, capability narrowing, catalog construction, cancel-guard, and synthetic history
//! helpers for stateless `spawn_subagent` turns.

use std::collections::BTreeSet;
use std::path::PathBuf;
use std::sync::{Arc, LazyLock};
use std::time::Duration;

use bistre_protocol::finish::{OptStr, OptU64};
use bistre_protocol::{
    BistreError, BistreResult, CapabilityNarrowRequest, CapabilityToken, DiagnosticKey,
    MoneyMicros, NetworkHostScope, NodeRecord, NodeRole, ProviderProfile, SpendBudgetNarrow,
    ThreadMode, ToolRiskTier, ToolScope,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use uuid::Uuid;

use crate::agent::RunApprovalPolicy;
use crate::agent_tools::{ActiveToolCatalog, ToolPermission, permission_key};
use crate::credentials::KeyRing;
use crate::engine_runs::StreamServices;
use crate::providers::{AtomicStopSignal, RunStopReason};
use crate::replay_policy::{StoredToolCall, StoredToolResult};
use crate::tool_batch::SubagentToolCallOutcome;

/// Hard ceiling on steps a stateless subagent may execute.
pub(crate) const MAX_SUBAGENT_STEPS: u32 = 12;
/// Hard wall-clock ceiling per stateless subagent invocation.
pub(crate) const SUBAGENT_TIMEOUT: Duration = Duration::from_secs(90);
/// Maximum characters returned from a subagent back to its parent turn.
pub(crate) const MAX_SUBAGENT_OUTPUT_CHARS: usize = 16_000;

const READ_ONLY_TOOLS: &[&str] = &["read", "grep", "glob", "diff"];
const READ_WRITE_TOOLS: &[&str] = &["read", "grep", "glob", "diff", "edit", "write", "shell"];

/// Shared parent-turn provider/cancellation/policy context passed through tool dispatch.
pub(crate) struct HelperContext<'a, 's> {
    pub(crate) provider: &'a ProviderProfile,
    pub(crate) keys: &'a KeyRing,
    pub(crate) model: &'a str,
    pub(crate) cancel_flag: &'a Arc<AtomicStopSignal>,
    pub(crate) approval_stop_flag: &'a Arc<AtomicStopSignal>,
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

    pub(crate) const fn system_prompt(self) -> &'static str {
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

/// Parsed parameters for one `spawn_subagent` invocation.
pub(crate) struct SubagentRequest<'a> {
    pub(crate) task: &'a str,
    pub(crate) mode: SubagentMode,
    pub(crate) max_steps: u32,
}

#[derive(Default, Deserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct RawSubagentRequest<'a> {
    task: OptStr<'a>,
    mode: OptStr<'a>,
    max_steps: OptU64,
}

/// Parses and validates `task`, `mode`, and `max_steps` from tool arguments.
pub(crate) fn parse_subagent_request(args: &Value) -> BistreResult<SubagentRequest<'_>> {
    let raw = RawSubagentRequest::deserialize(args)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "missing_task"))?;
    let task = match raw.task.0 {
        Some(std::borrow::Cow::Borrowed(s)) if !s.trim().is_empty() => s.trim(),
        _ => {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "missing_task",
            ));
        }
    };
    let mode = raw
        .mode
        .as_deref()
        .map_or(SubagentMode::Explore, SubagentMode::parse);
    let max_steps = raw
        .max_steps
        .0
        .and_then(|v| match u32::try_from(v) {
            Ok(n) => Some(n),
            Err(_) => None,
        })
        .map_or(6, |v| v.clamp(1, MAX_SUBAGENT_STEPS));
    Ok(SubagentRequest {
        task,
        mode,
        max_steps,
    })
}

static SPAWN_SUBAGENT_SCHEMA: LazyLock<Value> = LazyLock::new(|| {
    crate::tools::parse_schema(
        r#"{"name":"spawn_subagent","description":"Spawn a stateless bounded subagent to inspect files or perform a focused task, returning a structured result to this turn.","parameters":{"type":"object","properties":{"task":{"type":"string","description":"Clear, self-contained task prompt for the subagent."},"mode":{"type":"string","enum":["explore","verifier","worker"],"description":"Capability mode: explore (read-only), verifier (read-only), or worker (read/write if parent allows)."},"max_steps":{"type":"integer","description":"Optional step budget (1..=12, default 6)."}},"required":["task"]}}"#,
    )
});

/// Canonical tool schema for `spawn_subagent`.
#[must_use]
pub(crate) fn spawn_subagent_schema() -> Value {
    SPAWN_SUBAGENT_SCHEMA.clone()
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

pub(crate) fn build_subagent_catalog(
    mode: SubagentMode,
    parent_catalog: &ActiveToolCatalog,
    allowed: &[String],
    child_token: CapabilityToken,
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
    let child_roots = child_token.claims().workspace_roots.clone();
    ActiveToolCatalog {
        canonical_schemas: child_schemas,
        workspace_root: child_roots.first().cloned(),
        workspace_roots: child_roots,
        hook_roots: parent_catalog.hook_roots.clone(),
        permissions: parent_catalog.permissions.clone(),
        trust_preset: child_token.claims().trust_preset,
        policy_unreadable: parent_catalog.policy_unreadable,
        read_only: child_token.claims().read_only || mode.is_read_only(),
        capability_token: Some(child_token),
        ..ActiveToolCatalog::default()
    }
}

fn resolve_subagent_workspace_roots(
    parent_roots: &[PathBuf],
    args: &Value,
) -> BistreResult<Option<Vec<PathBuf>>> {
    let Some(sub) = args
        .get("workspace_subpath")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    else {
        return Ok(None);
    };
    let parent_root = parent_roots
        .first()
        .ok_or_else(|| crate::tool_spill::err_path_denied("no_workspace_bound"))?;
    let confined =
        bistre_crypto::fs_confinement::resolve_confined_dir(parent_root, std::path::Path::new(sub))
            .map_err(|_| crate::tool_spill::err_path_denied("capability_path_denied"))?;
    Ok(Some(vec![confined]))
}

pub(crate) fn narrow_subagent_capability(
    services: &StreamServices,
    parent_catalog: &ActiveToolCatalog,
    mode: SubagentMode,
    subagent_id: &str,
    allowed: &[String],
    args: &Value,
    timeout: Duration,
) -> BistreResult<CapabilityToken> {
    let parent_token = parent_catalog
        .capability_token
        .as_ref()
        .ok_or_else(|| crate::tool_spill::err_approval("capability_token_missing"))?;
    let now_ms = services.now_unix_ms();
    let parent_verified = services
        .broker
        .authority()
        .verify(parent_token, now_ms)
        .map_err(BistreError::from)?;
    let p = parent_verified.claims();
    let timeout_ms = i64::try_from(timeout.as_millis()).unwrap_or(i64::MAX);
    let expires_at_ms = now_ms.saturating_add(timeout_ms).min(p.expires_at_ms);
    let read_only = mode.is_read_only() || p.read_only;
    let max_risk_tier = if read_only {
        ToolRiskTier::Tier0ReadOnly
    } else if p.max_risk_tier.as_u8() < ToolRiskTier::Tier2ExternalSideEffect.as_u8() {
        p.max_risk_tier
    } else {
        ToolRiskTier::Tier2ExternalSideEffect
    };
    let tool_set: BTreeSet<String> = allowed
        .iter()
        .filter(|name| p.tool_scope.allows(name, permission_key(name)))
        .cloned()
        .collect();
    let tool_scope = if tool_set.is_empty() {
        ToolScope::DenyAll
    } else {
        ToolScope::AllowList(tool_set)
    };
    let spend_budget = match args.get("max_spend_micros").and_then(Value::as_i64) {
        Some(cap) => SpendBudgetNarrow::Cap(MoneyMicros::from_micros(cap)),
        None => SpendBudgetNarrow::Inherit,
    };
    let workspace_roots = resolve_subagent_workspace_roots(&p.workspace_roots, args)?;
    let req = CapabilityNarrowRequest {
        turn_id: Some(format!("{}:sub:{subagent_id}", p.turn_id)),
        expires_at_ms: Some(expires_at_ms),
        read_only: Some(read_only),
        max_risk_tier: Some(max_risk_tier),
        workspace_roots,
        network_hosts: Some(NetworkHostScope::DenyAll),
        tool_scope: Some(tool_scope),
        spend_budget,
    };
    services
        .broker
        .authority()
        .narrow(parent_token, &req, now_ms)
        .map_err(BistreError::from)
}

/// Scoped per-subagent cancel flag that mirrors the parent flag and triggers on drop
/// without mutating the parent turn's cancel flag.
pub(crate) struct SubagentCancelGuard {
    pub(crate) child: Arc<AtomicStopSignal>,
    mirror: Option<tokio::task::JoinHandle<()>>,
}

impl SubagentCancelGuard {
    pub(crate) fn new(parent: &Arc<AtomicStopSignal>) -> Self {
        let initial = parent.load();
        let child = Arc::new(AtomicStopSignal::with_reason(initial));
        let mirror = if initial == RunStopReason::None {
            let parent_c = Arc::clone(parent);
            let child_c = Arc::clone(&child);
            Some(crate::task_spawn::spawn_erased(async move {
                crate::providers::until_cancelled(&parent_c).await;
                child_c.trigger(parent_c.load());
            }))
        } else {
            None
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

#[derive(Serialize)]
struct SubagentToolCallsMeta<'a> {
    tool_calls: &'a [StoredToolCall],
}

#[derive(Serialize)]
struct SubagentToolResultMeta<'a> {
    tool_result: &'a StoredToolResult,
}

fn encode_subagent_meta<T: Serialize>(meta: &T, label: &'static str) -> Option<String> {
    match serde_json::to_string(meta) {
        Ok(encoded) => Some(encoded),
        Err(err) => {
            tracing::warn!(%err, label, "subagent synthetic turn metadata encode failed");
            None
        }
    }
}

pub(crate) fn append_subagent_tool_turn(
    history: &mut Vec<NodeRecord>,
    thread_id: &str,
    assistant_text: String,
    stored_calls: &[StoredToolCall],
    outcomes: Vec<SubagentToolCallOutcome>,
) {
    let assistant_meta = encode_subagent_meta(
        &SubagentToolCallsMeta {
            tool_calls: stored_calls,
        },
        "tool_calls",
    );
    history.push(synthetic_node(
        thread_id,
        NodeRole::Assistant,
        assistant_text,
        assistant_meta,
    ));
    for item in outcomes {
        let tool_result = StoredToolResult {
            call_id: item.call_id,
            name: item.tool_name,
            is_error: item.is_error,
            media_attachments: Vec::new(),
        };
        let tool_meta = encode_subagent_meta(
            &SubagentToolResultMeta {
                tool_result: &tool_result,
            },
            "tool_result",
        );
        history.push(synthetic_node(
            thread_id,
            NodeRole::Tool,
            item.output_text,
            tool_meta,
        ));
    }
}

pub(crate) fn synthetic_node(
    thread_id: &str,
    role: NodeRole,
    content: String,
    provider_meta_json: Option<String>,
) -> NodeRecord {
    NodeRecord {
        id: Uuid::now_v7().to_string(),
        thread_id: thread_id.to_owned(),
        parent_id: None,
        role,
        content,
        provider_meta_json,
        created_at_ms: crate::turn_context::utc_now_unix_ms(),
    }
}
