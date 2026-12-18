//! Persistent 24-hour negative capability cache (Spec 02 §4).
//!
//! Remembers endpoint/model wire quirks discovered via HTTP 400 heals (such as `step_list`,
//! unsupported `stream_options`, `max_completion_tokens`, or `thinkingBudget`) so subsequent
//! turns skip the wasted 400 round-trip. Format-versioned in SQLite `kv_meta` and bounded to
//! [`MAX_CACHE_ENTRIES`].

use std::collections::HashMap;

use bistre_storage::StorageHandle;
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Persisted `kv_meta` key; bump version suffix on schema change to rebuild cleanly.
const CAP_CACHE_KV_KEY: &str = "provider.cap_cache.v1";
/// 24-hour TTL in milliseconds (Spec 02 §4).
pub(crate) const CAP_CACHE_TTL_MS: i64 = 24 * 60 * 60 * 1_000;
/// Hard bound on stored `(endpoint_hash, model_id, capability)` entries.
const MAX_CACHE_ENTRIES: usize = 256;

/// Wire capability quirk cached after a provider rejects a field or format.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) enum CachedCapability {
    GeminiStepList,
    GeminiTurnList,
    NoStreamOptions,
    UseMaxCompletionTokens,
    NoSamplingWithThinking,
    NoAnthropicThinkingDisplay,
    GeminiThinkingBudget,
    NoReasoning,
    NoServiceTier,
    NoOpenRouterZdr,
    NoAnthropicAdaptiveThinking,
    NoAnthropicTopLevelCache,
    NoAnthropicApiVersion2026,
    NoGeminiApiRevision,
}

impl CachedCapability {
    #[must_use]
    pub(crate) const fn as_str(self) -> &'static str {
        match self {
            Self::GeminiStepList => "gemini_step_list",
            Self::GeminiTurnList => "gemini_turn_list",
            Self::NoStreamOptions => "no_stream_options",
            Self::UseMaxCompletionTokens => "use_max_completion_tokens",
            Self::NoSamplingWithThinking => "no_sampling_with_thinking",
            Self::NoAnthropicThinkingDisplay => "no_anthropic_thinking_display",
            Self::GeminiThinkingBudget => "gemini_thinking_budget",
            Self::NoReasoning => "no_reasoning",
            Self::NoServiceTier => "no_service_tier",
            Self::NoOpenRouterZdr => "no_openrouter_zdr",
            Self::NoAnthropicAdaptiveThinking => "no_anthropic_adaptive_thinking",
            Self::NoAnthropicTopLevelCache => "no_anthropic_top_level_cache",
            Self::NoAnthropicApiVersion2026 => "no_anthropic_api_version_2026",
            Self::NoGeminiApiRevision => "no_gemini_api_revision",
        }
    }

    /// Maps an applied `Http400Heal` code to the capability quirk worth caching for 24 h.
    #[must_use]
    pub(crate) fn from_heal_code(code: &str) -> Option<Self> {
        match code {
            "heal_gemini_step_list" => Some(Self::GeminiStepList),
            "heal_gemini_turn_list" => Some(Self::GeminiTurnList),
            "heal_strip_stream_options" => Some(Self::NoStreamOptions),
            "heal_toggle_max_tokens_field" => Some(Self::UseMaxCompletionTokens),
            "heal_strip_sampling_params" => Some(Self::NoSamplingWithThinking),
            "heal_strip_thinking_display" => Some(Self::NoAnthropicThinkingDisplay),
            "heal_thinking_level_to_budget" => Some(Self::GeminiThinkingBudget),
            "heal_drop_reasoning" => Some(Self::NoReasoning),
            "heal_strip_service_tier" => Some(Self::NoServiceTier),
            "heal_strip_openrouter_zdr" => Some(Self::NoOpenRouterZdr),
            "heal_strip_adaptive_thinking" => Some(Self::NoAnthropicAdaptiveThinking),
            "heal_downgrade_anthropic_top_cache" => Some(Self::NoAnthropicTopLevelCache),
            "heal_anthropic_api_version_legacy" => Some(Self::NoAnthropicApiVersion2026),
            "heal_strip_gemini_api_revision" => Some(Self::NoGeminiApiRevision),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct PersistedCache {
    v: u32,
    entries: HashMap<String, i64>,
}

/// Deterministic 16-hex hash of `(dialect, normalized_base_url)`.
#[must_use]
pub(crate) fn endpoint_hash(dialect: bistre_protocol::ProviderDialect, base_url: &str) -> String {
    let clean = dialect.api_root(base_url).trim_end_matches('/');
    let mut h = blake3::Hasher::new();
    h.update(dialect.as_str().as_bytes());
    h.update(b":");
    h.update(clean.as_bytes());
    let hex = h.finalize().to_hex();
    hex.as_str().chars().take(16).collect()
}

fn cache_key(ep_hash: &str, model_id: &str, cap: CachedCapability) -> String {
    format!("{ep_hash}:{model_id}:{}", cap.as_str())
}

fn load_map(storage: &StorageHandle, now_ms: i64) -> HashMap<String, i64> {
    let Ok(Some(raw)) = storage.get_kv_meta(CAP_CACHE_KV_KEY) else {
        return HashMap::new();
    };
    let Ok(parsed) = serde_json::from_str::<PersistedCache>(&raw) else {
        return HashMap::new();
    };
    if parsed.v != 1 {
        return HashMap::new();
    }
    parsed
        .entries
        .into_iter()
        .filter(|(_, exp)| *exp > now_ms)
        .collect()
}

/// Returns all non-expired negative capabilities for `(dialect, base_url, model_id)`.
#[must_use]
pub(crate) fn active_capabilities(
    storage: &StorageHandle,
    dialect: bistre_protocol::ProviderDialect,
    base_url: &str,
    model_id: &str,
    now_ms: i64,
) -> Vec<CachedCapability> {
    let ep = endpoint_hash(dialect, base_url);
    let map = load_map(storage, now_ms);
    let all = [
        CachedCapability::GeminiStepList,
        CachedCapability::GeminiTurnList,
        CachedCapability::NoStreamOptions,
        CachedCapability::UseMaxCompletionTokens,
        CachedCapability::NoSamplingWithThinking,
        CachedCapability::NoAnthropicThinkingDisplay,
        CachedCapability::GeminiThinkingBudget,
        CachedCapability::NoReasoning,
        CachedCapability::NoServiceTier,
        CachedCapability::NoOpenRouterZdr,
        CachedCapability::NoAnthropicAdaptiveThinking,
        CachedCapability::NoAnthropicTopLevelCache,
        CachedCapability::NoAnthropicApiVersion2026,
        CachedCapability::NoGeminiApiRevision,
    ];
    all.into_iter()
        .filter(|cap| {
            map.get(&cache_key(&ep, model_id, *cap))
                .is_some_and(|e| *e > now_ms)
        })
        .collect()
}

/// Records a discovered negative capability for 24 h, pruning expired and oldest entries.
pub(crate) fn record_capability(
    storage: &StorageHandle,
    dialect: bistre_protocol::ProviderDialect,
    base_url: &str,
    model_id: &str,
    cap: CachedCapability,
    now_ms: i64,
) {
    let ep = endpoint_hash(dialect, base_url);
    let mut map = load_map(storage, now_ms);
    map.insert(
        cache_key(&ep, model_id, cap),
        now_ms.saturating_add(CAP_CACHE_TTL_MS),
    );
    while map.len() > MAX_CACHE_ENTRIES {
        let oldest = map
            .iter()
            .min_by_key(|(_, exp)| **exp)
            .map(|(k, _)| k.clone());
        let Some(k) = oldest else {
            break;
        };
        map.remove(&k);
    }
    let payload = PersistedCache { v: 1, entries: map };
    if let Ok(json) = serde_json::to_string(&payload)
        && let Err(err) = storage.set_kv_meta(CAP_CACHE_KV_KEY.to_owned(), json)
    {
        tracing::warn!(
            key = err.key.as_key(),
            "failed to persist negative capability cache"
        );
    }
}

/// Applies cached negative capabilities proactively to an outbound JSON request body so
/// subsequent turns skip known HTTP 400 round-trips. Returns `true` if any field changed.
pub(crate) fn apply_cached_capabilities(caps: &[CachedCapability], body: &mut Value) -> bool {
    use crate::error_policy::Http400Heal;
    let mut changed = false;
    for &cap in caps {
        match cap {
            CachedCapability::GeminiStepList => {
                changed |= Http400Heal::ConvertGeminiTurnsToSteps.apply(body);
            }
            CachedCapability::GeminiTurnList => {
                changed |= Http400Heal::ConvertGeminiStepsToTurns.apply(body);
            }
            CachedCapability::NoStreamOptions => {
                changed |= Http400Heal::StripStreamOptions.apply(body);
            }
            CachedCapability::UseMaxCompletionTokens => {
                if let Some(obj) = body.as_object_mut()
                    && let Some(v) = obj.remove("max_tokens")
                {
                    obj.insert("max_completion_tokens".to_owned(), v);
                    changed = true;
                }
            }
            CachedCapability::NoSamplingWithThinking => {
                changed |= Http400Heal::StripSamplingParams.apply(body);
            }
            CachedCapability::NoAnthropicThinkingDisplay => {
                changed |= Http400Heal::StripAnthropicThinkingDisplay.apply(body);
            }
            CachedCapability::GeminiThinkingBudget => {
                changed |= Http400Heal::GeminiThinkingLevelToBudget.apply(body);
            }
            CachedCapability::NoReasoning => {
                changed |= Http400Heal::DropReasoning.apply(body);
            }
            CachedCapability::NoServiceTier => {
                changed |= Http400Heal::StripServiceTier.apply(body);
            }
            CachedCapability::NoOpenRouterZdr => {
                changed |= Http400Heal::StripOpenRouterZdr.apply(body);
            }
            CachedCapability::NoAnthropicAdaptiveThinking => {
                changed |= Http400Heal::StripAnthropicAdaptiveThinking.apply(body);
            }
            CachedCapability::NoAnthropicTopLevelCache => {
                changed |= Http400Heal::DowngradeAnthropicTopLevelCacheToBlock.apply(body);
            }
            CachedCapability::NoAnthropicApiVersion2026 | CachedCapability::NoGeminiApiRevision => {
            }
        }
    }
    changed
}

#[cfg(test)]
mod tests {
    use super::*;
    use bistre_protocol::ProviderDialect;
    use serde_json::json;

    #[test]
    fn capability_cache_persists_and_expires_after_24h() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("cap.db"))?;
        let t0 = 1_700_000_000_000_i64;
        record_capability(
            &storage,
            ProviderDialect::GoogleGemini,
            "https://generativelanguage.googleapis.com",
            "test-model",
            CachedCapability::GeminiStepList,
            t0,
        );
        let active = active_capabilities(
            &storage,
            ProviderDialect::GoogleGemini,
            "https://generativelanguage.googleapis.com",
            "test-model",
            t0 + 1_000,
        );
        assert_eq!(active, vec![CachedCapability::GeminiStepList]);
        let expired = active_capabilities(
            &storage,
            ProviderDialect::GoogleGemini,
            "https://generativelanguage.googleapis.com",
            "test-model",
            t0 + CAP_CACHE_TTL_MS + 1,
        );
        assert_eq!(expired, Vec::new());

        let mut body = json!({
            "stream_options": {"include_usage": true},
            "max_tokens": 1024,
        });
        apply_cached_capabilities(
            &[
                CachedCapability::NoStreamOptions,
                CachedCapability::UseMaxCompletionTokens,
            ],
            &mut body,
        );
        assert!(body.get("stream_options").is_none());
        assert!(body.get("max_tokens").is_none());
        assert_eq!(body.get("max_completion_tokens"), Some(&json!(1024)));
        Ok(())
    }
}
