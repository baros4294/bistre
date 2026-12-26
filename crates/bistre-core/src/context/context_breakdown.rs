//! What fills the next request (the composer's context breakdown), counted with the same
//! builders a run uses: the system prompt and its Write-mode story or workspace instructions
//! from the turn-context builder, the tool catalog schema by schema, the projected history
//! (tool calls and reasoning included), attachments, and the unsent draft. Deferred MCP
//! schemas are listed but not sent. Core owns every number; the app maps each closed
//! [`ContextCategoryKind`] to its own words.

pub(crate) use crate::context::cost::{InvariantBreakdown, InvariantBreakdownCache};

use bistre_protocol::{BistreResult, MoneyMicros, NodeRecord};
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
    #[serde(default)]
    pub disabled: bool,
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
    /// Estimated pre-send cost of the next request in micro-USD, when model rates are known.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub estimated_request_cost_micros: Option<MoneyMicros>,
    /// Prompt cache hit percentage (`0..=100`) observed on the most recent assistant turn.
    #[serde(default)]
    pub prompt_cache_hit_pct: Option<u8>,
    /// Whether `total_sent()` was calibrated against an exact provider token-counting endpoint.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub exact_tokens: bool,
}

impl ContextBreakdown {
    /// Everything the next request sends (draft included, deferred schemas not).
    #[must_use]
    pub fn total_sent(&self) -> u64 {
        self.categories
            .iter()
            .filter(|c| c.sent)
            .fold(0_u64, |a, c| a.saturating_add(c.tokens))
    }

    /// Tokens of one category (0 when the row is absent).
    #[must_use]
    pub fn tokens_of(&self, kind: ContextCategoryKind) -> u64 {
        self.categories
            .iter()
            .find(|c| c.kind == kind)
            .map_or(0, |c| c.tokens)
    }

    /// Calibrates sent category tokens proportionally to `exact_total`, updates pre-send cost,
    /// and marks this breakdown as provider-exact.
    pub(crate) fn apply_exact_total(
        &mut self,
        exact_total: u64,
        cost_ctx: &crate::context::cost::RequestCostContext,
    ) {
        let weights: Vec<u64> = self
            .categories
            .iter()
            .filter(|c| c.sent)
            .map(|c| c.tokens)
            .collect();
        if !weights.is_empty() {
            let calibrated =
                bistre_protocol::token_count_wire::calibrate_category_tokens(&weights, exact_total);
            for (cat, tok) in self
                .categories
                .iter_mut()
                .filter(|c| c.sent)
                .zip(calibrated)
            {
                cat.tokens = tok;
            }
        }
        self.estimated_request_cost_micros =
            crate::context::cost::estimate_request_cost_from_context(cost_ctx, exact_total);
        self.exact_tokens = true;
    }
}

/// Tokens one tool schema adds to a request.
pub(crate) fn tool_schema_tokens(schema: &Value, model: Option<&str>) -> u64 {
    compaction::estimate_tokens_for_model(&schema.to_string(), model)
}

pub(crate) fn schema_name(schema: &Value) -> &str {
    schema.get("name").and_then(Value::as_str).unwrap_or("")
}

fn first_non_empty(candidates: &[Option<&str>]) -> Option<String> {
    candidates
        .iter()
        .copied()
        .flatten()
        .map(str::trim)
        .find(|s| !s.is_empty())
        .map(str::to_owned)
}

fn load_turn_catalog(
    storage: &StorageHandle,
    thread_id: &str,
    mode: bistre_protocol::ThreadMode,
    history: &[NodeRecord],
) -> BistreResult<crate::agent_tools::ActiveToolCatalog> {
    let mut catalog =
        crate::agent_tools::resolve_active_tool_catalog(storage, Some(thread_id), mode)?;
    crate::agent_tools::offer_turn_tools(&mut catalog, storage, thread_id, mode, history);
    Ok(catalog)
}

/// Token sum and count for all attachments on `history`.
fn attachment_totals(
    history: &[NodeRecord],
    data_dir: Option<&std::path::Path>,
    model_ref: Option<&str>,
) -> (u64, u32) {
    let mut totals = (0_u64, 0_u32);
    for node in history {
        for att in crate::attachments::parse_node_attachments(node.provider_meta_json.as_deref()) {
            let est = data_dir.map_or(512, |d| {
                crate::attachments::estimate_attachment_tokens_for_model(d, &att, model_ref)
            });
            totals = (totals.0.saturating_add(est), totals.1.saturating_add(1));
        }
    }
    totals
}

fn assemble_base_categories(
    history: &[NodeRecord],
    model_ref: Option<&str>,
    prompts: (u64, u64, u64),
    tools: &ToolRows,
    att: (u64, u32),
) -> Vec<ContextCategory> {
    use ContextCategoryKind as K;
    let msgs = compaction::estimate_branch_tokens_for_model("", history, model_ref);
    let turns = u32::try_from(history.len()).unwrap_or(u32::MAX);
    let (bi, ms, df) = (tools.built_in, tools.mcp_sent, tools.deferred);
    [
        (K::Messages, msgs, Some(turns), true),
        (K::BuiltInTools, bi.0, Some(bi.1), true),
        (K::McpTools, ms.0, Some(ms.1), true),
        (K::SystemPrompt, prompts.0, None, true),
        (K::ProjectInstructions, prompts.1, None, true),
        (K::WorkspaceInstructions, prompts.2, None, true),
        (K::Attachments, att.0, Some(att.1), true),
        (K::DeferredMcpTools, df.0, Some(df.1), false),
    ]
    .into_iter()
    .filter(|r| r.1 > 0)
    .map(|(kind, tokens, count, sent)| ContextCategory {
        kind,
        tokens,
        count,
        sent,
    })
    .collect()
}

/// Builds the draft-independent breakdown snapshot for the branch ending at `leaf_id`.
/// `rates_for` resolves the model's pricing and context window from core's price registry.
pub(crate) fn build_invariant_breakdown(
    storage: &StorageHandle,
    data_dir: Option<&std::path::Path>,
    thread_id: &str,
    leaf_id: &str,
    rates_for: &dyn Fn(&str) -> Option<crate::registry::ModelRates>,
) -> BistreResult<InvariantBreakdown> {
    use crate::{context::cost, engine::engine_queries, engine_runs, provider_prefs};
    let (thread, assistant) = engine_queries::load_thread_context(storage, thread_id)?;
    let (settings, asst) = (storage.load_settings()?, assistant.as_ref());
    let base_prompt = thread
        .system_prompt_override
        .clone()
        .unwrap_or_else(|| asst.map_or_else(String::new, |a| a.system_prompt.clone()));
    let def = provider_prefs::load_default_models(storage);
    let provider_id = first_non_empty(&[
        thread.provider_id_override.as_deref(),
        asst.map(|a| a.default_provider_id.as_str()),
        Some(&def.global_provider_id),
        Some(&settings.active_provider_id),
    ]);
    let model = first_non_empty(&[
        thread.model_id_override.as_deref(),
        asst.map(|a| a.default_model_id.as_str()),
        Some(&def.global_model_id),
        Some(&settings.active_model_id),
    ]);
    let (m_ref, pid) = (model.as_deref(), provider_id.as_deref());
    let prov_adv = pid.map(|id| provider_prefs::load_provider_advanced(storage, id));
    let rates = m_ref.and_then(rates_for);
    let limit_tokens =
        m_ref.and_then(|m| cost::context_limit(prov_adv.as_ref(), m, rates.as_ref()));
    let base_prompt =
        engine_runs::with_user_name(base_prompt, &settings.user_display_name, thread.mode);
    let (history, _mode, effective) =
        engine_runs::load_turn_context(storage, thread_id, leaf_id, &base_prompt)?;
    let est = |s: &str| compaction::estimate_tokens_for_model(s, m_ref);
    let sys_t = est(&base_prompt);
    let proj_t = 0_u64;
    let ws_t = est(&effective).saturating_sub(sys_t);
    let tools = tool_rows(storage, &thread, &history, m_ref)?;
    let att = attachment_totals(&history, data_dir, m_ref);
    let categories = assemble_base_categories(&history, m_ref, (sys_t, proj_t, ws_t), &tools, att);
    let pct = u64::from(settings.auto_compact_at_percent.clamp(50, 95));
    let reserve_tokens =
        limit_tokens.map_or(0, |lim| lim.saturating_sub(lim.saturating_mul(pct) / 100));
    let cost_ctx = cost::resolve_request_cost_context(
        storage,
        thread_id,
        pid,
        prov_adv.as_ref(),
        rates,
        tools.tools_enabled,
    )?;
    let base = ContextBreakdown {
        categories,
        limit_tokens,
        reserve_tokens,
        mcp: tools.servers,
        mcp_truncated: tools.truncated,
        estimated_request_cost_micros: None,
        prompt_cache_hit_pct:
            crate::context::turn_context::cache_metrics::latest_prompt_cache_hit_pct(&history),
        exact_tokens: false,
    };
    Ok(InvariantBreakdown {
        model,
        base,
        cost_ctx,
    })
}

/// Builds the breakdown for the branch ending at `leaf_id`. `rates_for` resolves the model's
/// pricing and context window from core's price registry.
#[cfg(test)]
pub(crate) fn branch_context_breakdown(
    storage: &StorageHandle,
    data_dir: Option<&std::path::Path>,
    thread_id: &str,
    leaf_id: &str,
    draft: &str,
    rates_for: &dyn Fn(&str) -> Option<crate::registry::ModelRates>,
) -> BistreResult<ContextBreakdown> {
    Ok(
        build_invariant_breakdown(storage, data_dir, thread_id, leaf_id, rates_for)?
            .with_draft(draft),
    )
}
/// Token sums (and counts) of the tool rows, plus the per-server MCP list.
#[derive(Default)]
struct ToolRows {
    built_in: (u64, u32),
    mcp_sent: (u64, u32),
    deferred: (u64, u32),
    servers: Vec<McpServerUsage>,
    truncated: bool,
    tools_enabled: bool,
}

/// Tools, schema by schema, exactly as the catalog sends them; deferred MCP schemas apart.
fn tool_rows(
    storage: &StorageHandle,
    thread: &bistre_protocol::ThreadSummary,
    history: &[NodeRecord],
    model: Option<&str>,
) -> BistreResult<ToolRows> {
    let catalog = load_turn_catalog(storage, &thread.id, thread.mode, history)?;
    let mut rows = ToolRows {
        tools_enabled: catalog.trust_preset != bistre_protocol::TrustPreset::Off,
        ..ToolRows::default()
    };
    let mut sink = crate::mcp::agent_dispatch::McpUsageSink::new(
        &mut rows.servers,
        &mut rows.truncated,
        (MAX_SERVERS, MAX_TOOLS),
    );
    let bump = |a: (u64, u32), t: u64| (a.0.saturating_add(t), a.1.saturating_add(1));
    for schema in &catalog.canonical_schemas {
        let (name, tokens) = (schema_name(schema), tool_schema_tokens(schema, model));
        if name.starts_with("mcp__") || name == "mcp_schema" || name == "mcp_call" {
            rows.mcp_sent = bump(rows.mcp_sent, tokens);
            if let Some((srv, remote)) = catalog.mcp_dispatch.get(name) {
                sink.push(srv, remote.clone(), tokens, false, false);
            }
        } else {
            rows.built_in = bump(rows.built_in, tokens);
        }
    }
    let mut deferred: Vec<(&String, &Value)> = catalog.deferred_mcp_schemas.iter().collect();
    bistre_protocol::sort_by_thin(&mut deferred, &mut |a, b| {
        bistre_protocol::token_count_wire::cmp_str_key_value_ref(a, b)
    });
    for (exposed, schema) in deferred {
        let tokens = tool_schema_tokens(schema, model);
        rows.deferred = bump(rows.deferred, tokens);
        if let Some((srv, remote)) = catalog.mcp_dispatch.get(exposed) {
            sink.push(srv, remote.clone(), tokens, true, false);
        }
    }
    crate::mcp::agent_dispatch::append_disabled_mcp_tools(&catalog, &mut sink);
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

pub(crate) fn prepare_inspected_turn(
    storage: &StorageHandle,
    settings: &bistre_protocol::AppSettings,
    thread: &bistre_protocol::ThreadSummary,
    assistant: Option<&bistre_protocol::AssistantRecord>,
    reads: Option<crate::registry::ModalitySet>,
    leaf_override: Option<&str>,
    draft: &str,
) -> BistreResult<(
    Vec<NodeRecord>,
    String,
    crate::agent_tools::ActiveToolCatalog,
)> {
    let base = first_non_empty(&[
        thread.system_prompt_override.as_deref(),
        assistant.map(|a| a.system_prompt.as_str()),
    ])
    .unwrap_or_default();
    let base = crate::engine_runs::with_user_name(base, &settings.user_display_name, thread.mode);
    let leaf = leaf_override
        .filter(|s| !s.trim().is_empty())
        .or(thread.active_head_node_id.as_deref())
        .unwrap_or("");
    let (mut history, mode, prompt) =
        crate::engine_runs::load_turn_context(storage, &thread.id, leaf, &base)?;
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
    let catalog = load_turn_catalog(storage, &thread.id, mode, &history)?;
    Ok((history, prompt, catalog))
}

impl crate::InProcessEngine {
    /// Builds the exact credential-free wire request core would send for `thread_id` (plus
    /// optional unsent `draft`). Fails closed on invalid custom headers/body or missing provider.
    pub(crate) fn inspect_next_request_inner(
        &self,
        thread_id: &str,
        draft: &str,
    ) -> BistreResult<InspectedRequest> {
        use crate::{
            media_gen, paid_tools, provider_prefs, providers, replay_policy, turn_context,
        };
        let settings = self.storage.load_settings()?;
        let (thread, assistant) =
            crate::engine::engine_queries::load_thread_context(&self.storage, thread_id)?;
        let (provider, _keys, model, gen_params) =
            self.resolve_execution_target(&settings, &thread, assistant.as_ref(), (None, None))?;
        let adv = provider_prefs::load_provider_advanced(&self.storage, &provider.id);
        let spoken = adv.speaking(&provider);
        let prices = self.pricing().snapshot();
        let rates = prices.lookup(&crate::registry::CatalogScope::of(&spoken), &model);
        let wired = media_gen::chat_wire_for(spoken, rates.as_ref());
        let overrides = provider_prefs::load_provider_overrides(&self.storage, &provider.id)?;
        let reads = rates.as_ref().and_then(|r| r.input_modalities);
        let (history, prompt, catalog) = prepare_inspected_turn(
            &self.storage,
            &settings,
            &thread,
            assistant.as_ref(),
            reads,
            None,
            draft,
        )?;
        let tools_wire = catalog.wire_tools_for_dialect(wired.dialect);
        let tools_json = catalog.canonical_json();
        let replay = replay_policy::ReplayContext::new(
            wired.dialect,
            &wired.id,
            &model,
            &prompt,
            &tools_json,
            Some(thread_id),
        );
        let store = provider_prefs::stores_on_server(
            settings.provider_stateless_default,
            wired.use_server_state_cache,
        );
        let chain = adv
            .use_stateful_chaining
            .then(|| replay_policy::chain_plan(&history, &replay, store))
            .flatten();
        let tools_on = catalog.trust_preset != bistre_protocol::TrustPreset::Off;
        let media_pick = media_gen::load_media_pick(&self.storage);
        let capped = turn_context::spending_capped(&self.storage, thread_id);
        let opts = providers::StreamRequestOptions {
            replay_ctx: Some(&replay),
            tools_wire: (!tools_wire.is_empty()).then_some(tools_wire.as_slice()),
            previous_server_id: chain.as_ref().map(|c| c.previous_id.as_str()),
            chain_first_new_index: chain.as_ref().map_or(0, |c| c.first_new_index),
            store,
            private_requests: settings.provider_stateless_default,
            allow_insecure_http: adv.allow_insecure_http,
            anthropic_cache_1h: adv.anthropic_cache_1h,
            anthropic_server_compaction: adv.enable_server_compaction,
            endpoint_path: adv.endpoint_path.as_deref(),
            auth_mode: adv.auth_mode,
            disable_legacy_fallback: !adv.use_legacy_fallback,
            reply_prefill: provider_prefs::load_thread_reply_prefill(&self.storage, thread_id),
            extra_headers: overrides.headers,
            extra_body_fields: overrides.body_fields,
            media_out: adv
                .output_modalities(&model, rates.clone())
                .unwrap_or_default(),
            reads,
            voice: media_pick
                .audio
                .voice
                .as_deref()
                .or_else(|| prices.voice(&model)),
            media_pick: media_pick.clone(),
            provider_tools: turn_context::provider_tools_on(
                &self.storage,
                thread_id,
                &adv,
                tools_on,
            ),
            paid_tools: paid_tools::paid_tools(
                &adv,
                wired.dialect,
                rates.as_ref(),
                tools_on,
                capped,
            ),
            ..providers::StreamRequestOptions::default()
        };
        let empty = std::collections::HashMap::new();
        let base_url = wired.base_url.trim_end_matches('/');
        let wire = providers::build_stream_request_full(
            wired.dialect,
            base_url,
            &model,
            &prompt,
            &history,
            gen_params,
            store,
            Some(&self.data_dir),
            &empty,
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

fn redacted_headers(headers: &http::header::HeaderMap) -> Vec<(String, String)> {
    const SECRET: [&str; 4] = ["authorization", "x-api-key", "x-goog-api-key", "api-key"];
    headers
        .iter()
        .filter(|(n, _)| !SECRET.contains(&n.as_str()))
        .filter_map(|(n, v)| {
            crate::ok_opt(v.to_str()).map(|s| (n.as_str().to_owned(), s.to_owned()))
        })
        .collect()
}

#[cfg(test)]
#[path = "cost/breakdown_tests.rs"]
mod tests;
