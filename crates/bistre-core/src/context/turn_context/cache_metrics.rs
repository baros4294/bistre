//! Prompt cache hit percentage computation across provider dialects.

use bistre_protocol::{NodeRecord, ProviderDialect, UsageMetrics};
use serde_json::Value;

use crate::catalog::registry::ModelRates;

/// Resolves the effective cached-input price ratio in permille (`0..=1000`) from catalog
/// [`ModelRates`] and locality. Local endpoints always return `1000` (no cloud cache discount).
#[must_use]
pub(crate) fn effective_cache_ratio_permille(rates: Option<&ModelRates>, is_local: bool) -> u64 {
    if is_local {
        1_000
    } else {
        rates.map_or(100, cache_ratio_permille)
    }
}

/// Cached-input to fresh-input price ratio in permille (`0..=1000`).
/// Returns `1000` when no cached discount is configured (uncached or local pricing).
#[must_use]
pub(crate) fn cache_ratio_permille(rates: &ModelRates) -> u64 {
    let (Ok(input), Some(Ok(cached))) = (
        u64::try_from(rates.input_per_mtok),
        rates.cached_input_per_mtok.map(u64::try_from),
    ) else {
        return 1_000;
    };
    if input == 0 {
        return 1_000;
    }
    let ratio = u128::from(cached).saturating_mul(1_000) / u128::from(input);
    u64::try_from(ratio.min(1_000)).unwrap_or(1_000)
}

/// Computes the prompt cache hit percentage (`0..=100`) from the latest assistant turn metadata
/// without double-counting OpenAI/Gemini cached tokens or Anthropic 1h cache writes.
#[must_use]
pub(crate) fn latest_prompt_cache_hit_pct(history: &[NodeRecord]) -> Option<u8> {
    let last_asst = history
        .iter()
        .rev()
        .find(|n| n.role == bistre_protocol::NodeRole::Assistant)?;
    let Ok(meta) = serde_json::from_str::<Value>(last_asst.provider_meta_json.as_deref()?) else {
        return None;
    };
    let usage = meta.get("usage")?;
    let u = |k: &str| usage.get(k).and_then(Value::as_u64).unwrap_or(0);
    let (input, cached, cache_write, cache_write_1h) = (
        u("input_tokens"),
        u("cached_input_tokens"),
        u("cache_creation_input_tokens"),
        u("cache_creation_1h_input_tokens"),
    );
    let dialect = meta
        .get("origin")
        .and_then(|o| o.get("dialect"))
        .and_then(Value::as_str);
    let total_in = if dialect == Some("anthropic") || cache_write > 0 || cache_write_1h > 0 {
        input
            .saturating_add(cached)
            .saturating_add(cache_write.max(cache_write_1h))
    } else {
        input.max(cached)
    };
    if total_in == 0 {
        return None;
    }
    match u8::try_from((cached.saturating_mul(100) / total_in).min(100)) {
        Ok(v) => Some(v),
        Err(_) => None,
    }
}

/// Computes total prompt tokens for `dialect` without double-counting Anthropic 1h cache writes
/// or OpenAI/Gemini cached tokens.
#[must_use]
pub(crate) fn total_prompt_tokens_for_dialect(
    dialect: ProviderDialect,
    usage: &UsageMetrics,
) -> u64 {
    if dialect == ProviderDialect::Anthropic {
        usage
            .input_tokens
            .saturating_add(usage.cached_input_tokens)
            .saturating_add(
                usage
                    .cache_creation_input_tokens
                    .max(usage.cache_creation_1h_input_tokens),
            )
    } else {
        usage.input_tokens.max(usage.cached_input_tokens)
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;

    use bistre_protocol::{GenerationParams, NodeRecord, NodeRole, ProviderDialect, UsageMetrics};
    use serde_json::{Value, json};

    use super::{
        effective_cache_ratio_permille, latest_prompt_cache_hit_pct,
        total_prompt_tokens_for_dialect,
    };
    use crate::catalog::registry::ModelRates;
    use crate::compaction::{
        TurnToolCompactionPolicy, compact_tool_outputs_for_turn, compact_tool_outputs_with_policy,
    };
    use crate::context::replay_policy::{
        ReplayContext, TurnOriginMeta, can_replay_opaque_reasoning,
    };
    use crate::context::turn_context::scaled_keep_recent_tokens;

    const TEST_CHAT_MODEL: &str = "test-chat-model";
    const TEST_REASONING_MODEL: &str = "test-reasoning-model";

    fn node(id: &str, role: NodeRole, content: &str, meta: Option<Value>) -> NodeRecord {
        NodeRecord {
            id: id.to_owned(),
            thread_id: "t-eval".to_owned(),
            parent_id: None,
            role,
            content: content.to_owned(),
            provider_meta_json: meta.map(|v| v.to_string()),
            created_at_ms: 1,
        }
    }

    fn wire_tools_with_deferred_mcp(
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

    fn build_request_body(
        dialect: ProviderDialect,
        system: &str,
        history: &[NodeRecord],
        opts: &crate::providers::StreamRequestOptions<'_>,
    ) -> Value {
        crate::providers::build_stream_request_full(
            dialect,
            "https://example.invalid/v1",
            TEST_CHAT_MODEL,
            system,
            history,
            GenerationParams::default(),
            opts.store,
            None,
            &HashMap::<String, String>::new(),
            opts,
        )
        .body
        .unwrap_or_default()
    }

    #[test]
    fn replay_tools_hash_preserves_opaque_reasoning() -> Result<(), serde_json::Error> {
        let tools_step0 = wire_tools_with_deferred_mcp(ProviderDialect::Anthropic, 0);
        let tools_json = serde_json::to_string(&tools_step0)?;
        let ctx0 = ReplayContext::new(
            ProviderDialect::Anthropic,
            "prov-1",
            TEST_REASONING_MODEL,
            "frozen system prompt",
            &tools_json,
            Some("t-1"),
        );
        let ctx1 = ReplayContext::new(
            ProviderDialect::Anthropic,
            "prov-1",
            TEST_REASONING_MODEL,
            "frozen system prompt",
            &tools_json,
            Some("t-1"),
        );
        assert_eq!(ctx0.tools_hash, ctx1.tools_hash);
        assert_eq!(ctx0.system_hash, ctx1.system_hash);

        let origin = TurnOriginMeta {
            dialect: ProviderDialect::Anthropic,
            provider_id: "prov-1".to_owned(),
            model_id: TEST_REASONING_MODEL.to_owned(),
            system_hash: ctx0.system_hash.clone(),
            tools_hash: ctx0.tools_hash.clone(),
        };
        assert!(can_replay_opaque_reasoning(Some(&origin), &ctx1, false));

        let drifted = ReplayContext::new(
            ProviderDialect::Anthropic,
            "prov-1",
            TEST_REASONING_MODEL,
            "frozen system prompt",
            "[]",
            Some("t-1"),
        );
        assert_ne!(ctx0.tools_hash, drifted.tools_hash);
        assert!(!can_replay_opaque_reasoning(Some(&origin), &drifted, false));
        Ok(())
    }

    #[test]
    fn anthropic_single_deferral_stable_context() {
        let anth_tools = wire_tools_with_deferred_mcp(ProviderDialect::Anthropic, 3);
        assert!(anth_tools.iter().any(|t| {
            t.get("type").and_then(Value::as_str) == Some("tool_search_tool_bm25_20251119")
        }));
        assert!(!anth_tools.iter().any(|t| matches!(
            t.get("name").and_then(Value::as_str),
            Some("mcp_search" | "mcp_schema" | "mcp_call")
        )));
        let openai_tools = wire_tools_with_deferred_mcp(ProviderDialect::OpenAi, 3);
        assert!(
            openai_tools
                .iter()
                .any(|t| t.get("name").and_then(Value::as_str) == Some("mcp_search"))
        );

        let make_hist = |n: usize| -> Vec<NodeRecord> {
            (0..n)
                .map(|i| {
                    let role = if i % 2 == 0 {
                        NodeRole::User
                    } else {
                        NodeRole::Assistant
                    };
                    node(&format!("n{i}"), role, "hi", None)
                })
                .collect()
        };
        let short = make_hist(4);
        let long = make_hist(10);
        let req = |h: &[NodeRecord], compact: bool| {
            let opts = crate::providers::StreamRequestOptions {
                tools_wire: Some(&anth_tools),
                store: false,
                private_requests: true,
                anthropic_server_compaction: compact,
                ..crate::providers::StreamRequestOptions::default()
            };
            build_request_body(ProviderDialect::Anthropic, "sys", h, &opts)
        };
        assert!(req(&short, false).get("context_management").is_none());
        assert!(req(&long, false).get("context_management").is_none());
        let on_short = req(&short, true);
        let on_long = req(&long, true);
        assert_eq!(
            on_short.get("context_management"),
            on_long.get("context_management")
        );
        assert!(on_short.get("context_management").is_some());
    }

    #[test]
    fn gemini_chained_interactions_omit_system() {
        let history = vec![node("u1", NodeRole::User, "Hello", None)];
        let gem = |prev: Option<&str>, store: bool, cc: Option<&str>| {
            let opts = crate::providers::StreamRequestOptions {
                previous_server_id: prev,
                store,
                private_requests: !store,
                gemini_cached_content: cc,
                ..crate::providers::StreamRequestOptions::default()
            };
            build_request_body(
                ProviderDialect::GoogleGemini,
                "Pinned system instructions",
                &history,
                &opts,
            )
        };
        assert!(gem(None, true, None).get("system_instruction").is_some());
        let chained = gem(Some("inter_prev_1"), true, None);
        assert_eq!(
            chained
                .get("previous_interaction_id")
                .and_then(Value::as_str),
            Some("inter_prev_1")
        );
        assert!(chained.get("system_instruction").is_none());
        let cached_gc = gem(None, false, Some("cachedContents/abc123"));
        assert_eq!(
            cached_gc.get("cachedContent").and_then(Value::as_str),
            Some("cachedContents/abc123")
        );
        assert!(cached_gc.get("systemInstruction").is_none() && cached_gc.get("tools").is_none());
    }

    #[test]
    fn sixteenth_unread_tool_uses_rate_ratio() -> Result<(), &'static str> {
        let big = "x".repeat(4_000);
        let mut history = vec![node("u0", NodeRole::User, "Run 16 tools.", None)];
        for i in 1..=16 {
            history.push(node(
                &format!("a{i}"),
                NodeRole::Assistant,
                "",
                Some(json!({ "tool_calls": [{ "id": format!("c{i}"), "name": "fs_read", "arguments": "{}" }] })),
            ));
            history.push(node(
                &format!("t{i}"),
                NodeRole::Tool,
                &format!("result {i}: {big}"),
                Some(json!({ "tool_call_id": format!("c{i}"), "tool_name": "fs_read" })),
            ));
        }

        let policy = TurnToolCompactionPolicy {
            max_tool_chars: 1_200,
            ctx_window: Some(25_000),
            base_tokens: 1_000,
            cache_ratio_permille: 100,
            is_continuing: false,
            history_open_available: false,
        };
        let compacted = compact_tool_outputs_for_turn(&history, &policy);
        let last_tool = compacted
            .iter()
            .find(|n| n.id == "t16")
            .ok_or("t16 present")?;
        let orig_last = history.last().ok_or("history non-empty")?;
        assert_eq!(last_tool.content.len(), orig_last.content.len());

        history.push(node("a17", NodeRole::Assistant, "Reviewed t16.", None));
        let after_read = compact_tool_outputs_with_policy(&history, 1_200, 100, false, false);
        let t16_after = after_read
            .iter()
            .find(|n| n.id == "t16")
            .ok_or("t16 after read")?;
        assert!(t16_after.content.len() < big.len());

        let r1 = ModelRates {
            input_per_mtok: 3_000_000,
            cached_input_per_mtok: Some(300_000),
            ..ModelRates::default()
        };
        let r2 = ModelRates {
            input_per_mtok: 2_000_000,
            cached_input_per_mtok: Some(1_000_000),
            ..ModelRates::default()
        };
        assert_eq!(effective_cache_ratio_permille(Some(&r1), false), 100);
        assert_eq!(effective_cache_ratio_permille(Some(&r2), false), 500);
        assert_eq!(effective_cache_ratio_permille(None, true), 1_000);
        Ok(())
    }

    #[test]
    fn scaled_keep_recent_cache_accounting() {
        assert_eq!(scaled_keep_recent_tokens(None), 15_000);
        assert_eq!(scaled_keep_recent_tokens(Some(8_000)), 2_000);
        assert_eq!(scaled_keep_recent_tokens(Some(200_000)), 25_000);
        assert_eq!(scaled_keep_recent_tokens(Some(1_000_000)), 64_000);

        let anth_usage = UsageMetrics {
            input_tokens: 1_000,
            cached_input_tokens: 4_000,
            cache_creation_input_tokens: 2_000,
            cache_creation_1h_input_tokens: 2_000,
            ..UsageMetrics::default()
        };
        assert_eq!(
            total_prompt_tokens_for_dialect(ProviderDialect::Anthropic, &anth_usage),
            7_000
        );

        let oai_usage = UsageMetrics {
            input_tokens: 10_000,
            cached_input_tokens: 8_000,
            ..UsageMetrics::default()
        };
        assert_eq!(
            total_prompt_tokens_for_dialect(ProviderDialect::OpenAi, &oai_usage),
            10_000
        );
        assert_eq!(
            total_prompt_tokens_for_dialect(ProviderDialect::GoogleGemini, &oai_usage),
            10_000
        );

        let mk = |id, meta| vec![node(id, NodeRole::Assistant, "ok", Some(meta))];
        let oai_hist = mk(
            "a1",
            json!({"origin":{"dialect":"openai"},"usage":{"input_tokens":10_000,"cached_input_tokens":8_000}}),
        );
        let gem_hist = mk(
            "a2",
            json!({"origin":{"dialect":"google_gemini"},"usage":{"input_tokens":10_000,"cached_input_tokens":5_000}}),
        );
        let anth_hist = mk(
            "a3",
            json!({"origin":{"dialect":"anthropic"},"usage":{"input_tokens":1_000,"cached_input_tokens":7_000,"cache_creation_input_tokens":2_000,"cache_creation_1h_input_tokens":2_000}}),
        );
        assert_eq!(latest_prompt_cache_hit_pct(&oai_hist), Some(80));
        assert_eq!(latest_prompt_cache_hit_pct(&gem_hist), Some(50));
        assert_eq!(latest_prompt_cache_hit_pct(&anth_hist), Some(70));
    }
}
