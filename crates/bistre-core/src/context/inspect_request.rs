//! Credential-free next-request inspection and shared inspected-turn preparation, offloaded
//! onto Tokio's blocking pool so disk, SQLite, and wire assembly never stall async workers.

use bistre_protocol::ThinDeserialize;
use std::path::Path;

use bistre_protocol::{BistreResult, NodeRecord};
use bistre_storage::StorageHandle;
use serde::Serialize;

use super::context_breakdown::{first_non_empty, load_turn_catalog};
use crate::engine::execution_target::ExecutionTargetDeps;

/// Credential-free snapshot of the exact wire request core would send next for a chat.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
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
        thread_id: String,
        draft: String,
    ) -> crate::off_worker::OffWorkerFuture<InspectedRequest> {
        let deps = self.execution_target_deps();
        let data_dir = self.data_dir.clone();
        crate::off_worker::blocking(move || {
            build_inspected_request(&deps, &data_dir, &thread_id, &draft)
        })
    }
}

fn build_inspected_request(
    deps: &ExecutionTargetDeps,
    data_dir: &Path,
    thread_id: &str,
    draft: &str,
) -> BistreResult<InspectedRequest> {
    use crate::{media_gen, paid_tools, provider_prefs, providers, replay_policy, turn_context};

    let storage = &deps.storage;
    let settings = storage.load_settings()?;
    let (thread, assistant) =
        crate::engine::engine_queries::load_thread_context(storage, thread_id)?;
    let (provider, _keys, model, gen_params) =
        deps.resolve_execution_target(&settings, &thread, assistant.as_ref(), (None, None))?;
    let adv = provider_prefs::load_provider_advanced(storage, &provider.id);
    let spoken = adv.speaking(&provider);
    let rates = deps
        .prices
        .lookup(&crate::registry::CatalogScope::of(&spoken), &model);
    let wired = media_gen::chat_wire_for(spoken, rates.as_ref());
    let overrides = provider_prefs::load_provider_overrides(storage, &provider.id)?;
    let reads = rates.as_ref().and_then(|r| r.input_modalities);
    let (history, prompt, catalog) = prepare_inspected_turn(
        storage,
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
    let media_pick = media_gen::load_media_pick(storage);
    let capped = turn_context::spending_capped(storage, thread_id);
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
        reply_prefill: provider_prefs::load_thread_reply_prefill(storage, thread_id),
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
            .or_else(|| deps.prices.voice(&model)),
        media_pick: media_pick.clone(),
        provider_tools: turn_context::provider_tools_on(storage, thread_id, &adv, tools_on),
        paid_tools: paid_tools::paid_tools(&adv, wired.dialect, rates.as_ref(), tools_on, capped),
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
        Some(data_dir),
        &empty,
        &opts,
    );
    let body_json = wire.body.map_or_else(
        || "{}".to_owned(),
        |b| {
            let v = b.to_value();
            serde_json::to_string(&v).unwrap_or_else(|_| v.to_string())
        },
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

fn redacted_headers(headers: &bistre_platform::http_types::HeaderMap) -> Vec<(String, String)> {
    const SECRET: [&str; 4] = ["authorization", "x-api-key", "x-goog-api-key", "api-key"];
    headers
        .iter()
        .filter(|(n, _)| !SECRET.contains(&n.as_str()))
        .filter_map(|(n, v)| {
            crate::ok_opt(v.to_str()).map(|s| (n.as_str().to_owned(), s.to_owned()))
        })
        .collect()
}
