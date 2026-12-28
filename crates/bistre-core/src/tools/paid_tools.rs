//! The provider's tools billed per call (Anthropic and `OpenAI` web search, `OpenAI` code
//! interpreter): sent only when the user turns them on for the provider and the catalog prices
//! each call, and counted after the reply from the provider's usage report
//! (`UsageMetrics::{web_searches, code_sessions}`), so a reply can pass a spending limit
//! (Spec 06).

use bistre_protocol::ProviderDialect;
use serde::Serialize;
#[cfg(test)]
use serde_json::Value;

/// The provider's tools billed per call that a request sends.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct PaidTools {
    /// Anthropic `web_search`, `OpenAI` Responses `web_search`, or Gemini `google_search`.
    pub search: bool,
    /// `OpenAI` Responses `code_interpreter`.
    pub code: bool,
}

impl PaidTools {
    /// Whether any paid provider tool is active on this request.
    #[must_use]
    pub(crate) const fn any(self) -> bool {
        self.search || self.code
    }
}

/// The paid tools a request sends: turned on when tools are permitted (`trust_preset != Off`).
/// While a spending cap applies, only tools priced in the catalog are sent so their fee can be
/// checked; when spending is unlimited, an explicit user toggle works on unpriced models too.
pub(crate) fn paid_tools(
    prov_adv: &crate::provider_prefs::ProviderAdvancedPrefs,
    dialect: ProviderDialect,
    rates: Option<&crate::registry::ModelRates>,
    tools_permitted: bool,
    spending_capped: bool,
) -> PaidTools {
    let on = prov_adv.paid_provider_tools
        && tools_permitted
        && matches!(
            dialect,
            ProviderDialect::OpenAi | ProviderDialect::Anthropic | ProviderDialect::GoogleGemini
        );
    let allowed = |r: fn(&crate::registry::ModelRates) -> Option<i64>| {
        !spending_capped || rates.and_then(r).is_some()
    };
    PaidTools {
        search: on && allowed(|r| r.per_search_micros),
        code: on && dialect == ProviderDialect::OpenAi && allowed(|r| r.per_code_session_micros),
    }
}

/// Anthropic server-side Web Search tool version (verified against published Feb 2026 Messages API
/// dynamic-filtering specification) and maximum searches permitted per request.
const MAX_PROVIDER_SEARCHES: u32 = 5;

#[derive(Debug, Clone, Copy, Serialize)]
pub(crate) struct CodeInterpreterContainer {
    #[serde(rename = "type")]
    pub(crate) kind: &'static str,
}

/// Typed wire representation of a paid provider tool (zero DOM allocation).
#[derive(Debug, Clone, Copy, Serialize)]
#[serde(tag = "type")]
pub(crate) enum PaidToolWire {
    #[serde(rename = "web_search_20260209")]
    AnthropicWebSearch { name: &'static str, max_uses: u32 },
    #[serde(rename = "google_search")]
    GeminiSearch,
    #[serde(rename = "web_search")]
    OpenAiSearch,
    #[serde(rename = "code_interpreter")]
    OpenAiCodeInterpreter { container: CodeInterpreterContainer },
}

/// Returns up to two paid provider tool wire entries for `(dialect, paid)` without heap allocation.
#[must_use]
pub(crate) fn paid_tool_wires(
    dialect: ProviderDialect,
    paid: PaidTools,
) -> [Option<PaidToolWire>; 2] {
    let search = paid.search.then_some(match dialect {
        ProviderDialect::Anthropic => PaidToolWire::AnthropicWebSearch {
            name: "web_search",
            max_uses: MAX_PROVIDER_SEARCHES,
        },
        ProviderDialect::GoogleGemini => PaidToolWire::GeminiSearch,
        _ => PaidToolWire::OpenAiSearch,
    });
    let code = paid.code.then_some(PaidToolWire::OpenAiCodeInterpreter {
        container: CodeInterpreterContainer { kind: "auto" },
    });
    [search, code]
}

/// Returns `true` when `tool` is Bistre's `web_search` and replaced by a paid provider search tool.
#[must_use]
pub(crate) fn is_replaced_by_paid_search(
    paid: PaidTools,
    tool: &crate::agent_tools::WireTool,
) -> bool {
    paid.search && tool.name() == "web_search"
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::provider_prefs::ProviderAdvancedPrefs;
    use crate::providers::StreamRequestOptions;
    use crate::registry::ModelRates;
    use bistre_protocol::{GenerationParams, MoneyMicros, UsageMetrics};
    use serde_json::json;
    use std::collections::HashMap;

    fn priced() -> ModelRates {
        ModelRates {
            per_search_micros: Some(10_000),
            per_code_session_micros: Some(30_000),
            ..ModelRates::default()
        }
    }

    /// Off by default; on, only for Anthropic and `OpenAI`, only beside Bistre's tools, and
    /// only for a call the catalog prices.
    #[test]
    fn paid_tools_go_only_when_turned_on_and_priced() {
        let mut adv = ProviderAdvancedPrefs::default();
        let rates = priced();
        assert_eq!(
            paid_tools(&adv, ProviderDialect::OpenAi, Some(&rates), true, true),
            PaidTools::default()
        );
        adv.paid_provider_tools = true;
        assert_eq!(
            paid_tools(&adv, ProviderDialect::OpenAi, Some(&rates), true, true),
            PaidTools {
                search: true,
                code: true
            }
        );
        assert_eq!(
            paid_tools(&adv, ProviderDialect::Anthropic, Some(&rates), true, true),
            PaidTools {
                search: true,
                code: false
            }
        );
        assert_eq!(
            paid_tools(
                &adv,
                ProviderDialect::GoogleGemini,
                Some(&rates),
                true,
                true
            ),
            PaidTools {
                search: true,
                code: false
            }
        );
        assert_eq!(
            paid_tools(&adv, ProviderDialect::OpenAi, Some(&rates), false, true),
            PaidTools::default()
        );
        assert_eq!(
            paid_tools(&adv, ProviderDialect::OpenAi, None, true, true),
            PaidTools::default(),
            "an unpriced call is never sent while a spending limit is set"
        );
        assert_eq!(
            paid_tools(&adv, ProviderDialect::GoogleGemini, None, true, false),
            PaidTools {
                search: true,
                code: false
            },
            "unlimited spending honors explicit toggle on unpriced custom models"
        );
    }

    #[test]
    fn gemini_native_and_paid_tools_emit_without_function_tools_and_heal_strips_cleanly() {
        let options = StreamRequestOptions {
            tools_wire: None,
            provider_tools: true,
            paid_tools: PaidTools {
                search: true,
                code: false,
            },
            ..StreamRequestOptions::default()
        };
        let history = crate::test_support::user_turn("latest rust release?");
        let params = GenerationParams::default();
        let empty = HashMap::<String, String>::new();
        let req = crate::request_body::build_stream_request_full(
            ProviderDialect::GoogleGemini,
            "https://generativelanguage.googleapis.com",
            "m",
            "",
            &history,
            params.clone(),
            false,
            None,
            &empty,
            &options,
        );
        let interactions_tools = req
            .body_value()
            .get("tools")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        assert!(
            interactions_tools
                .iter()
                .any(|t| t["type"] == "google_search")
        );
        assert!(
            interactions_tools
                .iter()
                .any(|t| t.get("type") == Some(&json!("url_context")))
        );

        let mut gc_body = crate::request_body::build_stream_fallback_request_full(
            &crate::request_body::StreamFallbackInput {
                dialect: ProviderDialect::GoogleGemini,
                base: "https://generativelanguage.googleapis.com",
                model: "m",
                system_prompt: "",
                history: &history,
                gen_params: &params,
                data_dir: None,
                gemini_uris: &empty,
                options: &options,
            },
        )
        .map_or(Value::Null, |f| f.body_value());
        let gc_tools = gc_body
            .get("tools")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        assert!(gc_tools.iter().any(|t| t.get("google_search").is_some()));
        assert!(gc_tools.iter().any(|t| t.get("url_context").is_some()));

        assert!(crate::error_policy::Http400Heal::StripBuiltinTools.apply(&mut gc_body));
        assert!(
            gc_body.get("tools").is_none(),
            "empty tools array must be removed after stripping built-ins"
        );

        let mut usage = UsageMetrics::default();
        crate::wire_parse::merge_usage_of_frame(
            ProviderDialect::GoogleGemini,
            &json!({
                "candidates": [{
                    "groundingMetadata": {
                        "webSearchQueries": ["rust release", "rust 1.90"]
                    }
                }]
            }),
            &mut usage,
        );
        assert_eq!(usage.web_searches, 2);
    }

    fn tools_of(dialect: ProviderDialect, paid: PaidTools) -> Vec<String> {
        let schema = crate::WireSchema::from_value(&json!({"type": "object"}));
        let local: Vec<crate::WireTool> = ["web_search", "read"]
            .into_iter()
            .filter_map(|name| crate::WireTool::for_dialect(dialect, name, "d", schema.clone()))
            .collect();
        let options = StreamRequestOptions {
            tools_wire: Some(&local),
            paid_tools: paid,
            ..StreamRequestOptions::default()
        };
        let base = match dialect {
            ProviderDialect::Anthropic => "https://api.anthropic.com",
            _ => "https://api.openai.com/v1",
        };
        let body = crate::request_body::build_stream_request_full(
            dialect,
            base,
            "m",
            "",
            &crate::test_support::user_turn("news?"),
            GenerationParams::default(),
            false,
            None,
            &HashMap::<String, String>::new(),
            &options,
        )
        .body_value();
        body.get("tools")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .map(|t| {
                format!(
                    "{}:{}",
                    t.get("type").and_then(Value::as_str).unwrap_or("-"),
                    t.get("name").and_then(Value::as_str).unwrap_or("-")
                )
            })
            .collect()
    }

    /// The provider's search takes the place of Bistre's `web_search`; `OpenAI` also gets its
    /// code interpreter; nothing changes while they are off.
    #[test]
    fn paid_tools_replace_bistres_search_in_the_request() {
        let both = PaidTools {
            search: true,
            code: true,
        };
        let anthropic = tools_of(
            ProviderDialect::Anthropic,
            PaidTools {
                search: true,
                code: false,
            },
        );
        assert_eq!(anthropic, ["web_search_20260209:web_search", "-:read"]);
        let openai = tools_of(ProviderDialect::OpenAi, both);
        assert_eq!(
            openai.get(..2),
            Some(["web_search:-".to_owned(), "code_interpreter:-".to_owned()].as_slice())
        );
        assert_eq!(openai.len(), 3, "{openai:?}");
        assert!(
            !openai.iter().any(|t| t.ends_with(":web_search")),
            "{openai:?}"
        );
        let off = tools_of(ProviderDialect::OpenAi, PaidTools::default());
        assert!(off.iter().any(|t| t.ends_with(":web_search")), "{off:?}");
    }

    /// Searches and code sessions are counted from the finished reply and billed at the
    /// catalog's fee, on top of tokens.
    #[test]
    fn searches_and_code_sessions_are_counted_after_the_reply() {
        let mut claude = UsageMetrics::default();
        crate::wire_parse::merge_sse_usage(
            ProviderDialect::Anthropic,
            r#"{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":10,"server_tool_use":{"web_search_requests":3}}}"#,
            &mut claude,
        );
        assert_eq!(claude.web_searches, 3);
        let mut gpt = UsageMetrics::default();
        crate::wire_parse::merge_sse_usage(
            ProviderDialect::OpenAi,
            r#"{"type":"response.completed","response":{"usage":{"input_tokens":1,"output_tokens":1},"output":[{"type":"web_search_call","action":{"type":"search"}},{"type":"web_search_call","action":{"type":"open_page"}},{"type":"code_interpreter_call","container_id":"c1"},{"type":"code_interpreter_call","container_id":"c1"},{"type":"message"}]}}"#,
            &mut gpt,
        );
        assert_eq!((gpt.web_searches, gpt.code_sessions), (2, 1));
        let rates = ModelRates {
            per_search_micros: Some(50_000),
            per_code_session_micros: Some(30_000),
            ..ModelRates::default()
        };
        assert_eq!(
            rates
                .cost_for_dialect(ProviderDialect::OpenAi, &gpt)
                .map(MoneyMicros::as_micros),
            Some(130_000)
        );
        let unpriced = ModelRates {
            per_search_micros: None,
            ..rates
        };
        assert_eq!(
            unpriced.cost_for_dialect(ProviderDialect::OpenAi, &gpt),
            None
        );
    }
}
