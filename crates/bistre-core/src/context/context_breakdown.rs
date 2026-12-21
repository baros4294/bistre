//! What fills the next request (the composer's context breakdown), counted with the same
//! builders a run uses: the system prompt and its Write-mode story or workspace instructions
//! from the turn-context builder, the tool catalog schema by schema, the projected history
//! (tool calls and reasoning included), attachments, and the unsent draft. Deferred MCP
//! schemas are listed but not sent. Core owns every number; the app maps each closed
//! [`ContextCategoryKind`] to its own words.

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, NodeRecord};
use bistre_storage::StorageHandle;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::compaction;

/// Longest per-server and per-tool lists in a breakdown.
const MAX_SERVERS: usize = 64;
const MAX_TOOLS: usize = 512;

/// A row of the breakdown, in display order.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ContextCategoryKind {
    Messages,
    BuiltInTools,
    McpTools,
    SystemPrompt,
    /// The chat's project instructions.
    ProjectInstructions,
    WorkspaceInstructions,
    SkillsIndex,
    LoadedSkills,
    SavedMemory,
    WorkspaceRules,
    Attachments,
    Draft,
    /// Deferred MCP schemas: loaded on demand, never part of the total.
    DeferredMcpTools,
}

impl ContextCategoryKind {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Messages => "messages",
            Self::BuiltInTools => "built_in_tools",
            Self::McpTools => "mcp_tools",
            Self::SystemPrompt => "system_prompt",
            Self::ProjectInstructions => "project_instructions",
            Self::WorkspaceInstructions => "workspace_instructions",
            Self::SkillsIndex => "skills_index",
            Self::LoadedSkills => "loaded_skills",
            Self::SavedMemory => "saved_memory",
            Self::WorkspaceRules => "workspace_rules",
            Self::Attachments => "attachments",
            Self::Draft => "draft",
            Self::DeferredMcpTools => "deferred_mcp_tools",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ContextCategory {
    pub kind: ContextCategoryKind,
    pub tokens: u64,
    /// Turns, attachments, or tools, where a count means something.
    pub count: Option<u32>,
    /// Part of the next request (deferred schemas are not).
    pub sent: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct McpToolUsage {
    pub name: String,
    pub tokens: u64,
    pub deferred: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct McpServerUsage {
    pub server_id: String,
    pub label: String,
    pub tools: Vec<McpToolUsage>,
}

/// The whole breakdown; rows with 0 tokens are left out.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ContextBreakdown {
    pub categories: Vec<ContextCategory>,
    /// The model's context window, when known.
    pub limit_tokens: Option<u64>,
    /// The share of the window kept free before an automatic shorten.
    pub reserve_tokens: u64,
    pub mcp: Vec<McpServerUsage>,
    /// More servers or tools existed than the lists hold.
    pub mcp_truncated: bool,
    /// Prompt cache hit percentage (`0..=100`) observed on the most recent assistant turn.
    #[serde(default)]
    pub prompt_cache_hit_pct: Option<u8>,
}

impl ContextBreakdown {
    /// Everything the next request sends (draft included, deferred schemas not).
    #[must_use]
    pub fn total_sent(&self) -> u64 {
        self.categories
            .iter()
            .filter(|c| c.sent)
            .fold(0_u64, |acc, c| acc.saturating_add(c.tokens))
    }

    /// Tokens of one category (0 when the row is absent).
    #[must_use]
    pub fn tokens_of(&self, kind: ContextCategoryKind) -> u64 {
        self.categories
            .iter()
            .find(|c| c.kind == kind)
            .map_or(0, |c| c.tokens)
    }
}

/// Tokens one tool schema adds to a request.
pub(crate) fn tool_schema_tokens(schema: &Value, model: Option<&str>) -> u64 {
    compaction::estimate_tokens_for_model(&schema.to_string(), model)
}

fn schema_name(schema: &Value) -> &str {
    schema.get("name").and_then(Value::as_str).unwrap_or("")
}

fn non_empty_trimmed(opt: Option<&str>) -> Option<String> {
    opt.map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
}

/// The model a thread's next turn uses: its override, else its assistant's default, else the
/// active model from Settings.
fn model_for(
    thread: &bistre_protocol::ThreadSummary,
    assistant: Option<&bistre_protocol::AssistantRecord>,
    settings: &bistre_protocol::AppSettings,
    global_model: &str,
) -> Option<String> {
    non_empty_trimmed(thread.model_id_override.as_deref())
        .or_else(|| non_empty_trimmed(assistant.map(|a| a.default_model_id.as_str())))
        // Settings > Default models before the last pick, as the run resolves it.
        .or_else(|| non_empty_trimmed(Some(global_model)))
        .or_else(|| non_empty_trimmed(Some(&settings.active_model_id)))
}

/// The provider a thread's next turn uses: its override, else its assistant's default, else
/// Settings > Default models, else the active pick.
fn provider_for(
    thread: &bistre_protocol::ThreadSummary,
    assistant: Option<&bistre_protocol::AssistantRecord>,
    settings: &bistre_protocol::AppSettings,
    global_provider: &str,
) -> Option<String> {
    non_empty_trimmed(thread.provider_id_override.as_deref())
        .or_else(|| non_empty_trimmed(assistant.map(|a| a.default_provider_id.as_str())))
        .or_else(|| non_empty_trimmed(Some(global_provider)))
        .or_else(|| non_empty_trimmed(Some(&settings.active_provider_id)))
}

/// Token sum and count for all attachments on `history`.
fn attachment_totals(history: &[NodeRecord], data_dir: Option<&std::path::Path>) -> (u64, u32) {
    let mut totals = (0_u64, 0_u32);
    for node in history {
        for att in crate::attachments::parse_node_attachments(node.provider_meta_json.as_deref()) {
            let est = data_dir.map_or(512, |dir| {
                crate::attachments::estimate_attachment_tokens(dir, &att)
            });
            totals = (totals.0.saturating_add(est), totals.1.saturating_add(1));
        }
    }
    totals
}

/// The model's context window: the provider's per-model override, else `limit_for`.
fn context_limit(
    storage: &StorageHandle,
    provider_id: Option<&str>,
    model: &str,
    limit_for: &dyn Fn(&str) -> Option<u64>,
) -> Option<u64> {
    provider_id
        .and_then(|pid| {
            crate::provider_prefs::load_provider_advanced(storage, pid)
                .model_overrides
                .get(model)
                .and_then(|ov| ov.context_tokens)
                .map(u64::from)
        })
        .or_else(|| limit_for(model))
}

/// Builds the breakdown for the branch ending at `leaf_id`. `limit_for` resolves the model's
/// context window (core's price registry).
pub(crate) fn branch_context_breakdown(
    storage: &StorageHandle,
    data_dir: Option<&std::path::Path>,
    thread_id: &str,
    leaf_id: &str,
    draft: &str,
    limit_for: &dyn Fn(&str) -> Option<u64>,
) -> BistreResult<ContextBreakdown> {
    let thread = storage
        .get_thread(thread_id)?
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    let settings = storage.load_settings()?;
    let assistant = storage
        .list_assistants()?
        .into_iter()
        .find(|a| a.id == thread.assistant_id);
    let base_prompt = match thread.system_prompt_override.clone() {
        Some(prompt) => prompt,
        None => assistant
            .as_ref()
            .map_or_else(String::new, |a| a.system_prompt.clone()),
    };
    let defaults = crate::provider_prefs::load_default_models(storage);
    let provider_id = provider_for(
        &thread,
        assistant.as_ref(),
        &settings,
        &defaults.global_provider_id,
    );
    let model = model_for(
        &thread,
        assistant.as_ref(),
        &settings,
        &defaults.global_model_id,
    );
    let model_ref = model.as_deref();
    let limit_tokens =
        model_ref.and_then(|m| context_limit(storage, provider_id.as_deref(), m, limit_for));
    let base_prompt =
        crate::engine_runs::with_user_name(base_prompt, &settings.user_display_name, thread.mode);
    // The same builder the run uses: projected history and the effective system prompt.
    let (history, _mode, effective_prompt) =
        crate::engine_runs::load_turn_context(storage, thread_id, leaf_id, &base_prompt)?;
    let system_tokens = compaction::estimate_tokens_for_model(&base_prompt, model_ref);
    let project_tokens = crate::projects::project_instructions(storage, thread_id)?
        .map_or(0, |block| {
            compaction::estimate_tokens_for_model(&block, model_ref)
        });
    let workspace_tokens = compaction::estimate_tokens_for_model(&effective_prompt, model_ref)
        .saturating_sub(system_tokens)
        .saturating_sub(project_tokens);

    let tools = tool_rows(storage, &thread, &history, model_ref)?;
    let (built_in, mcp_sent, deferred) = (tools.built_in, tools.mcp_sent, tools.deferred);

    let attachments = attachment_totals(&history, data_dir);
    let messages = compaction::estimate_branch_tokens_for_model("", &history, model_ref);
    let turns = u32::try_from(history.len()).unwrap_or(u32::MAX);
    let draft_tokens = compaction::estimate_tokens_for_model(draft.trim(), model_ref);

    let rows = [
        (ContextCategoryKind::Messages, messages, Some(turns), true),
        (
            ContextCategoryKind::BuiltInTools,
            built_in.0,
            Some(built_in.1),
            true,
        ),
        (
            ContextCategoryKind::McpTools,
            mcp_sent.0,
            Some(mcp_sent.1),
            true,
        ),
        (ContextCategoryKind::SystemPrompt, system_tokens, None, true),
        (
            ContextCategoryKind::ProjectInstructions,
            project_tokens,
            None,
            true,
        ),
        (
            ContextCategoryKind::WorkspaceInstructions,
            workspace_tokens,
            None,
            true,
        ),
        (
            ContextCategoryKind::Attachments,
            attachments.0,
            Some(attachments.1),
            true,
        ),
        (ContextCategoryKind::Draft, draft_tokens, None, true),
        (
            ContextCategoryKind::DeferredMcpTools,
            deferred.0,
            Some(deferred.1),
            false,
        ),
    ];
    let categories = rows
        .into_iter()
        .filter(|(_, tokens, _, _)| *tokens > 0)
        .map(|(kind, tokens, count, sent)| ContextCategory {
            kind,
            tokens,
            count,
            sent,
        })
        .collect();
    let reserve_tokens = limit_tokens.map_or(0, |limit| {
        let reserve = compaction::auto_compact_reserve_percent(settings.auto_compact_at_percent);
        limit.saturating_mul(u64::from(reserve)) / 100
    });
    let prompt_cache_hit_pct = latest_prompt_cache_hit_pct(&history);
    Ok(ContextBreakdown {
        categories,
        limit_tokens,
        reserve_tokens,
        mcp: tools.servers,
        mcp_truncated: tools.truncated,
        prompt_cache_hit_pct,
    })
}

fn latest_prompt_cache_hit_pct(history: &[NodeRecord]) -> Option<u8> {
    let last_asst = history
        .iter()
        .rev()
        .find(|n| n.role == bistre_protocol::NodeRole::Assistant)?;
    let Ok(meta) = serde_json::from_str::<Value>(last_asst.provider_meta_json.as_deref()?) else {
        return None;
    };
    let usage = meta.get("usage")?;
    let input = usage
        .get("input_tokens")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let cached = usage
        .get("cached_input_tokens")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let total_in = input.saturating_add(cached);
    if total_in == 0 {
        return None;
    }
    let pct = cached.saturating_mul(100) / total_in;
    match u8::try_from(pct.min(100)) {
        Ok(v) => Some(v),
        Err(_) => None,
    }
}

/// Token sums (and counts) of the tool rows, plus the per-server MCP list.
struct ToolRows {
    built_in: (u64, u32),
    mcp_sent: (u64, u32),
    deferred: (u64, u32),
    servers: Vec<McpServerUsage>,
    truncated: bool,
}

/// Tools, schema by schema, exactly as the catalog sends them; deferred MCP schemas apart.
fn tool_rows(
    storage: &StorageHandle,
    thread: &bistre_protocol::ThreadSummary,
    history: &[NodeRecord],
    model: Option<&str>,
) -> BistreResult<ToolRows> {
    let mut catalog =
        crate::agent_tools::resolve_active_tool_catalog(storage, Some(&thread.id), thread.mode)?;
    crate::agent_tools::offer_turn_tools(&mut catalog, storage, &thread.id, thread.mode, history);
    let mut rows = ToolRows {
        built_in: (0, 0),
        mcp_sent: (0, 0),
        deferred: (0, 0),
        servers: Vec::new(),
        truncated: false,
    };
    let mut listed = 0_usize;
    let mut add = |rows: &mut ToolRows, exposed: &str, tokens: u64, deferred: bool| {
        let Some((srv, remote)) = catalog.mcp_dispatch.get(exposed) else {
            return;
        };
        if listed >= MAX_TOOLS {
            rows.truncated = true;
            return;
        }
        let server = if let Some(existing) = rows.servers.iter_mut().find(|s| s.server_id == srv.id)
        {
            existing
        } else {
            if rows.servers.len() >= MAX_SERVERS {
                rows.truncated = true;
                return;
            }
            rows.servers.push(McpServerUsage {
                server_id: srv.id.clone(),
                label: srv.name.clone(),
                tools: Vec::new(),
            });
            let Some(last) = rows.servers.last_mut() else {
                return;
            };
            last
        };
        server.tools.push(McpToolUsage {
            name: remote.clone(),
            tokens,
            deferred,
        });
        listed += 1;
    };
    let bump =
        |acc: (u64, u32), tokens: u64| (acc.0.saturating_add(tokens), acc.1.saturating_add(1));
    for schema in &catalog.canonical_schemas {
        let name = schema_name(schema);
        let tokens = tool_schema_tokens(schema, model);
        if name.starts_with("mcp__") || name == "mcp_schema" || name == "mcp_call" {
            rows.mcp_sent = bump(rows.mcp_sent, tokens);
            add(&mut rows, name, tokens, false);
        } else {
            rows.built_in = bump(rows.built_in, tokens);
        }
    }
    let mut deferred_names: Vec<&String> = catalog.deferred_mcp_schemas.keys().collect();
    deferred_names.sort();
    for exposed in deferred_names {
        let tokens = catalog
            .deferred_mcp_schemas
            .get(exposed)
            .map_or(0, |s| tool_schema_tokens(s, model));
        rows.deferred = bump(rows.deferred, tokens);
        add(&mut rows, exposed, tokens, true);
    }
    Ok(rows)
}

/// Credential-free snapshot of the exact wire request core would send next for a chat.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InspectedRequest {
    pub method: String,
    pub url: String,
    pub dialect: String,
    pub model: String,
    pub headers: Vec<(String, String)>,
    pub body_json: String,
}

fn prepare_inspected_turn(
    storage: &StorageHandle,
    settings: &bistre_protocol::AppSettings,
    thread: &bistre_protocol::ThreadSummary,
    assistant: Option<&bistre_protocol::AssistantRecord>,
    reads: Option<crate::registry::ModalitySet>,
    draft: &str,
) -> BistreResult<(
    Vec<NodeRecord>,
    String,
    crate::agent_tools::ActiveToolCatalog,
)> {
    let base_prompt = thread
        .system_prompt_override
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
        .or_else(|| assistant.map(|a| a.system_prompt.clone()))
        .unwrap_or_default();
    let base_prompt =
        crate::engine_runs::with_user_name(base_prompt, &settings.user_display_name, thread.mode);
    let leaf = thread.active_head_node_id.as_deref().unwrap_or("");
    let (mut history, thread_mode, effective_system_prompt) =
        crate::engine_runs::load_turn_context(storage, &thread.id, leaf, &base_prompt)?;
    crate::media_wire::carry_generated_media(&mut history, reads);
    if !draft.trim().is_empty() {
        history.push(NodeRecord {
            id: "draft-preview".to_owned(),
            thread_id: thread.id.clone(),
            parent_id: thread.active_head_node_id.clone(),
            role: bistre_protocol::NodeRole::User,
            content: draft.trim().to_owned(),
            provider_meta_json: None,
            created_at_ms: crate::engine_runs::utc_now_unix_ms(),
        });
    }
    let mut tool_catalog =
        crate::agent_tools::resolve_active_tool_catalog(storage, Some(&thread.id), thread_mode)?;
    crate::agent_tools::offer_turn_tools(
        &mut tool_catalog,
        storage,
        &thread.id,
        thread_mode,
        &history,
    );
    Ok((history, effective_system_prompt, tool_catalog))
}

impl crate::InProcessEngine {
    /// Builds the exact credential-free wire request core would send for `thread_id` (plus
    /// optional unsent `draft`). Fails closed on invalid custom headers/body or missing provider.
    pub(crate) fn inspect_next_request_inner(
        &self,
        thread_id: &str,
        draft: &str,
    ) -> BistreResult<InspectedRequest> {
        let settings = self.storage.load_settings()?;
        let thread = self
            .storage
            .get_thread(thread_id)?
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let assistant = self
            .storage
            .list_assistants()?
            .into_iter()
            .find(|a| a.id == thread.assistant_id);
        let (provider, _keys, model, gen_params) =
            self.resolve_execution_target(&settings, &thread, assistant.as_ref())?;
        let prov_adv = crate::provider_prefs::load_provider_advanced(&self.storage, &provider.id);
        let spoken = prov_adv.speaking(&provider);
        let prices = self.pricing.snapshot();
        let rates = prices.lookup(&crate::registry::CatalogScope::of(&spoken), &model);
        let wired = crate::media_gen::chat_wire_for(spoken, rates.as_ref());
        let overrides =
            crate::provider_prefs::load_provider_overrides(&self.storage, &provider.id)?;
        let reads = rates.as_ref().and_then(|r| r.input_modalities);
        let (history, effective_system_prompt, tool_catalog) = prepare_inspected_turn(
            &self.storage,
            &settings,
            &thread,
            assistant.as_ref(),
            reads,
            draft,
        )?;
        let tools_wire = tool_catalog.wire_tools_for_dialect(wired.dialect);
        let tools_canonical = tool_catalog.canonical_json();
        let replay_ctx = crate::replay_policy::ReplayContext::new(
            wired.dialect,
            &wired.id,
            &model,
            &effective_system_prompt,
            &tools_canonical,
            Some(thread_id),
        );
        let store_enabled = crate::provider_prefs::stores_on_server(
            settings.provider_stateless_default,
            wired.use_server_state_cache,
        );
        let chain = prov_adv
            .use_stateful_chaining
            .then(|| crate::replay_policy::chain_plan(&history, &replay_ctx, store_enabled))
            .flatten();
        let reply_prefill =
            crate::provider_prefs::load_thread_reply_prefill(&self.storage, thread_id);
        let tools_enabled = tool_catalog.trust_preset != bistre_protocol::TrustPreset::Off;
        let media_pick = crate::media_gen::load_media_pick(&self.storage);
        let opts = crate::providers::StreamRequestOptions {
            replay_ctx: Some(&replay_ctx),
            tools_wire: (!tools_wire.is_empty()).then_some(tools_wire.as_slice()),
            previous_server_id: chain.as_ref().map(|c| c.previous_id.as_str()),
            chain_first_new_index: chain.as_ref().map_or(0, |c| c.first_new_index),
            store: store_enabled,
            private_requests: settings.provider_stateless_default,
            allow_insecure_http: prov_adv.allow_insecure_http,
            anthropic_cache_1h: prov_adv.anthropic_cache_1h,
            anthropic_server_compaction: prov_adv.enable_server_compaction,
            endpoint_path: prov_adv.endpoint_path.as_deref(),
            auth_mode: prov_adv.auth_mode,
            disable_legacy_fallback: !prov_adv.use_legacy_fallback,
            reply_prefill,
            extra_headers: overrides.headers,
            extra_body_fields: overrides.body_fields,
            media_out: prov_adv
                .output_modalities(&model, rates.clone())
                .unwrap_or_default(),
            reads,
            voice: media_pick
                .audio
                .voice
                .as_deref()
                .or_else(|| prices.voice(&model)),
            media_pick: media_pick.clone(),
            provider_tools: crate::turn_context::provider_tools_on(
                &self.storage,
                thread_id,
                &prov_adv,
                tools_enabled,
            ),
            paid_tools: crate::paid_tools::paid_tools(
                &prov_adv,
                wired.dialect,
                rates.as_ref(),
                tools_enabled,
                crate::turn_context::spending_capped(&self.storage, thread_id),
            ),
            ..crate::providers::StreamRequestOptions::default()
        };
        let empty_uploads = std::collections::HashMap::new();
        let wire = crate::providers::build_stream_request_full(
            wired.dialect,
            wired.base_url.trim_end_matches('/'),
            &model,
            &effective_system_prompt,
            &history,
            gen_params,
            store_enabled,
            Some(&self.data_dir),
            &empty_uploads,
            &opts,
        );
        let body_json = wire.body.map_or_else(
            || "{}".to_owned(),
            |v| serde_json::to_string_pretty(&v).unwrap_or_else(|_| v.to_string()),
        );
        Ok(InspectedRequest {
            method: wire.method.as_str().to_owned(),
            url: wire.url,
            dialect: wired.dialect.as_str().to_owned(),
            model,
            headers: redacted_headers(&wire.headers),
            body_json,
        })
    }
}

fn redacted_headers(headers: &reqwest::header::HeaderMap) -> Vec<(String, String)> {
    headers
        .iter()
        .filter(|(name, _)| {
            !matches!(
                name.as_str(),
                "authorization" | "x-api-key" | "x-goog-api-key" | "api-key"
            )
        })
        .filter_map(|(name, value)| match value.to_str() {
            Ok(v) => Some((name.as_str().to_owned(), v.to_owned())),
            Err(_) => None,
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use bistre_protocol::NodeRole;
    use bistre_protocol::ThreadMode;

    /// The tool rows add up to exactly what a run counts for the same catalog.
    #[test]
    fn tool_rows_sum_to_the_tokens_a_run_sends() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("b.sqlite"))?;
        let ws = dir.path().join("ws");
        std::fs::create_dir_all(&ws)?;
        storage.set_kv_meta(
            "agent.workspace_root".to_owned(),
            ws.to_string_lossy().into_owned(),
        )?;
        let thread = storage.create_thread(None, "t", ThreadMode::Act, None, None)?;
        let user = storage.append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "hi".to_owned(),
            None,
        )?;
        let b = branch_context_breakdown(&storage, None, &thread.id, &user.id, "", &|_| None)?;
        let tools = b.tokens_of(ContextCategoryKind::BuiltInTools)
            + b.tokens_of(ContextCategoryKind::McpTools);
        assert!(tools > 0, "a bound workspace exposes the file tools");
        assert_eq!(
            tools,
            crate::agent_tools::resolve_active_tool_catalog(&storage, None, ThreadMode::Act)?
                .schema_tokens(None)
        );
        assert_eq!(b.reserve_tokens, 0, "no window known, nothing reserved");
        Ok(())
    }
}
