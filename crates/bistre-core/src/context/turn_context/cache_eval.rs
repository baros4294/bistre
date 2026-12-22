//! Deterministic evaluation helpers for integration tests (`tests/context_cache_eval.rs`).
#![doc(hidden)]

use std::collections::HashMap;

use bistre_protocol::{GenerationParams, NodeRecord, ProviderDialect, UsageMetrics};
use serde_json::{Value, json};

pub use crate::context::replay_policy::{
    ReplayContext, TurnOriginMeta, can_replay_opaque_reasoning,
};
pub use crate::context::turn_context::cache_metrics::latest_prompt_cache_hit_pct;
pub use crate::context::turn_context::scaled_keep_recent_tokens;
pub use crate::engine::engine_runs_outcome::total_prompt_tokens_for_dialect;
pub use crate::providers::credentials::KeyRing;
pub use crate::providers::gemini_cache;
pub use crate::providers::privacy_policy::AuthMode;

/// Builds a wire request body for `dialect` with explicit chaining, compaction, and cache options.
#[expect(
    clippy::too_many_arguments,
    reason = "Direct parameter surface for deterministic request-body evaluation."
)]
#[must_use]
pub fn build_eval_request_body(
    dialect: ProviderDialect,
    model: &str,
    system: &str,
    history: &[NodeRecord],
    tools_wire: Option<&[Value]>,
    previous_server_id: Option<&str>,
    store: bool,
    anthropic_server_compaction: bool,
    gemini_cached_content: Option<&str>,
) -> Value {
    let opts = crate::providers::StreamRequestOptions {
        tools_wire,
        previous_server_id,
        store,
        private_requests: !store,
        anthropic_server_compaction,
        gemini_cached_content,
        ..crate::providers::StreamRequestOptions::default()
    };
    crate::providers::build_stream_request_full(
        dialect,
        "https://example.invalid/v1",
        model,
        system,
        history,
        GenerationParams::default(),
        store,
        None,
        &HashMap::<String, String>::new(),
        &opts,
    )
    .body
    .unwrap_or_default()
}

/// Builds dialect wire tools for a catalog containing built-in schemas plus `deferred_mcp_count`
/// deferred MCP tools and the `mcp_search`/`mcp_schema`/`mcp_call` meta-tools.
#[must_use]
pub fn wire_tools_with_deferred_mcp(
    dialect: ProviderDialect,
    deferred_mcp_count: usize,
) -> Vec<Value> {
    let mut catalog = crate::agent_tools::ActiveToolCatalog {
        canonical_schemas: crate::tools::builtin_tool_schemas(true),
        ..crate::agent_tools::ActiveToolCatalog::default()
    };
    for name in ["mcp_search", "mcp_schema", "mcp_call"] {
        catalog.canonical_schemas.push(json!({
            "name": name,
            "description": format!("Meta tool {name}"),
            "parameters": { "type": "object", "properties": {} }
        }));
    }
    for idx in 0..deferred_mcp_count {
        let name = format!("mcp__srv__tool_{idx}");
        catalog.deferred_mcp_schemas.insert(
            name.clone(),
            json!({
                "name": name,
                "description": format!("Deferred MCP tool {idx}"),
                "parameters": { "type": "object", "properties": {} }
            }),
        );
    }
    catalog.wire_tools_for_dialect(dialect)
}

/// Computes `effective_cache_ratio_permille` from raw per-million-token input rates.
#[must_use]
pub fn cache_ratio_from_rates(
    input_per_mtok: Option<i64>,
    cached_input_per_mtok: Option<i64>,
    is_local: bool,
) -> u64 {
    let rates = input_per_mtok.map(|input| crate::registry::ModelRates {
        input_per_mtok: input,
        cached_input_per_mtok,
        ..crate::registry::ModelRates::default()
    });
    crate::registry::effective_cache_ratio_permille(rates.as_ref(), is_local)
}

/// Builds a provider HTTP client with the crate's configured `rustls` crypto provider.
pub fn eval_http_client() -> bistre_protocol::BistreResult<reqwest::Client> {
    crate::http_clients::provider_client()
}

/// Convenience wrapper for `total_prompt_tokens_for_dialect`.
#[must_use]
pub fn prompt_tokens_for_dialect(dialect: ProviderDialect, usage: &UsageMetrics) -> u64 {
    total_prompt_tokens_for_dialect(dialect, usage)
}
