//! Persistent 24-hour negative capability cache (Spec 02 §4).
//!
//! Remembers endpoint/model wire quirks discovered via HTTP 400 heals (such as `step_list`,
//! unsupported `stream_options`, `max_completion_tokens`, or `thinkingBudget`) so subsequent
//! turns skip the wasted 400 round-trip. Format-versioned in SQLite `kv_meta` and bounded to
//! [`MAX_CACHE_ENTRIES`].

use bistre_protocol::ThinDeserialize;
use std::collections::HashMap;
use std::fmt;

use bistre_storage::StorageHandle;
use serde::Serialize;
use serde::de::{Deserializer, MapAccess, Visitor};
use serde_json::value::RawValue;

/// Persisted `kv_meta` key; bump version suffix on schema change to rebuild cleanly.
const CAP_CACHE_KV_KEY: &str = "provider.cap_cache.v1";
/// 24-hour TTL in milliseconds (Spec 02 §4).
pub(crate) const CAP_CACHE_TTL_MS: i64 = 24 * 60 * 60 * 1_000;
/// Hard bound on stored `(endpoint_hash, model_id, capability)` entries.
const MAX_CACHE_ENTRIES: usize = 256;

/// Wire capability quirk cached after a provider rejects a field or format.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum CachedCapability {
    GeminiStepList,
    GeminiTurnList,
    NoStreamOptions,
    UseMaxCompletionTokens,
    NoSamplingWithThinking,
    NoAnthropicThinkingDisplay,
    GeminiThinkingBudget,
    NoReasoning,
    NoServiceTier,
    NoAnthropicAdaptiveThinking,
    NoAnthropicTopLevelCache,
    NoGeminiApiRevision,
}

impl CachedCapability {
    const ALL: [Self; 12] = [
        Self::GeminiStepList,
        Self::GeminiTurnList,
        Self::NoStreamOptions,
        Self::UseMaxCompletionTokens,
        Self::NoSamplingWithThinking,
        Self::NoAnthropicThinkingDisplay,
        Self::GeminiThinkingBudget,
        Self::NoReasoning,
        Self::NoServiceTier,
        Self::NoAnthropicAdaptiveThinking,
        Self::NoAnthropicTopLevelCache,
        Self::NoGeminiApiRevision,
    ];

    #[must_use]
    pub const fn as_str(self) -> &'static str {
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
            Self::NoAnthropicAdaptiveThinking => "no_anthropic_adaptive_thinking",
            Self::NoAnthropicTopLevelCache => "no_anthropic_top_level_cache",
            Self::NoGeminiApiRevision => "no_gemini_api_revision",
        }
    }

    /// Maps an applied [`crate::error_policy::HealEvent`] to the capability quirk worth caching
    /// for 24 h.
    #[must_use]
    pub(crate) const fn from_heal_event(event: crate::error_policy::HealEvent) -> Option<Self> {
        use crate::error_policy::HealEvent as H;
        match event {
            H::ConvertGeminiTurnsToSteps => Some(Self::GeminiStepList),
            H::ConvertGeminiStepsToTurns => Some(Self::GeminiTurnList),
            H::StripStreamOptions => Some(Self::NoStreamOptions),
            H::UseMaxCompletionTokens => Some(Self::UseMaxCompletionTokens),
            H::StripSamplingParams => Some(Self::NoSamplingWithThinking),
            H::StripAnthropicThinkingDisplay => Some(Self::NoAnthropicThinkingDisplay),
            H::GeminiThinkingLevelToBudget => Some(Self::GeminiThinkingBudget),
            H::DropReasoning => Some(Self::NoReasoning),
            H::StripServiceTier => Some(Self::NoServiceTier),
            H::StripAnthropicAdaptiveThinking => Some(Self::NoAnthropicAdaptiveThinking),
            H::DowngradeAnthropicTopLevelCacheToBlock => Some(Self::NoAnthropicTopLevelCache),
            H::StripGeminiApiRevision => Some(Self::NoGeminiApiRevision),
            H::StripOpaqueThoughtSignatures
            | H::StripContextManagement
            | H::StripAllAnthropicBeta
            | H::StripFilesApiBeta
            | H::StripReplyPrefill
            | H::StripPromptCacheControl
            | H::StripInclude
            | H::FallbackInputFileToExtractedText
            | H::UseMaxTokens
            | H::StripBuiltinTools
            | H::DropReasoningOnce
            | H::FallbackGeminiGenerateContent => None,
        }
    }
}

/// Deterministic 16-hex hash of `(dialect, normalized_base_url)`.
#[must_use]
pub fn endpoint_hash(dialect: bistre_protocol::ProviderDialect, base_url: &str) -> String {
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

fn deserialize_tolerant_entries<'de, D: Deserializer<'de>>(
    deserializer: D,
) -> Result<HashMap<String, i64>, D::Error> {
    struct EntriesVisitor;

    impl<'de> Visitor<'de> for EntriesVisitor {
        type Value = HashMap<String, i64>;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("a map of capability keys to expiry timestamps")
        }

        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            let mut out = HashMap::new();
            while let Some((key, raw)) = map.next_entry::<String, &'de RawValue>()? {
                if let Ok(exp) = serde_json::from_str::<i64>(raw.get()) {
                    out.insert(key, exp);
                }
            }
            Ok(out)
        }
    }

    deserializer.deserialize_map(EntriesVisitor)
}

#[derive(ThinDeserialize)]
struct DecodedCapabilityCache {
    v: u64,
    #[thin_serde(deserialize_with = "deserialize_tolerant_entries")]
    entries: HashMap<String, i64>,
}

#[derive(Serialize)]
struct PersistedCapabilityCache<'a> {
    v: u64,
    entries: &'a HashMap<String, i64>,
}

fn load_map(storage: &StorageHandle, now_ms: i64) -> HashMap<String, i64> {
    let Ok(Some(raw)) = storage.get_kv_meta(CAP_CACHE_KV_KEY) else {
        return HashMap::new();
    };
    let Ok(mut decoded) = serde_json::from_str::<DecodedCapabilityCache>(&raw) else {
        return HashMap::new();
    };
    if decoded.v != 1 {
        return HashMap::new();
    }
    decoded
        .entries
        .retain(|k, exp| *exp > now_ms && !k.ends_with(":no_openrouter_zdr"));
    decoded.entries
}

/// Returns all non-expired negative capabilities for `(dialect, base_url, model_id)`.
#[must_use]
pub fn active_capabilities(
    storage: &StorageHandle,
    dialect: bistre_protocol::ProviderDialect,
    base_url: &str,
    model_id: &str,
    now_ms: i64,
) -> Vec<CachedCapability> {
    let ep = endpoint_hash(dialect, base_url);
    let map = load_map(storage, now_ms);
    CachedCapability::ALL
        .into_iter()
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
    let payload = PersistedCapabilityCache {
        v: 1,
        entries: &map,
    };
    if let Ok(json) = serde_json::to_string(&payload)
        && let Err(err) = storage.set_kv_meta(CAP_CACHE_KV_KEY.to_owned(), json)
    {
        crate::events::warn_err(&err, "failed to persist negative capability cache");
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use bistre_protocol::{GenerationParams, ProviderDialect};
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

        let history = crate::test_support::user_turn("hi");
        let opts = crate::providers::StreamRequestOptions {
            cached_caps: vec![
                CachedCapability::NoStreamOptions,
                CachedCapability::UseMaxCompletionTokens,
            ],
            ..crate::providers::StreamRequestOptions::default()
        };
        let req = crate::request_body::build_stream_request_full(
            ProviderDialect::CustomOpenAi,
            "https://api.example.com/v1",
            "test-model",
            "",
            &history,
            GenerationParams {
                max_output_tokens: Some(1_024),
                ..GenerationParams::default()
            },
            false,
            None,
            &HashMap::new(),
            &opts,
        );
        assert!(matches!(
            req.body,
            Some(crate::privacy_policy::WireBody::JsonBytes(_))
        ));
        let body = req.body_value();
        assert!(body.get("stream_options").is_none());
        assert!(body.get("max_tokens").is_none());
        assert_eq!(body.get("max_completion_tokens"), Some(&json!(1_024)));
        Ok(())
    }

    #[test]
    fn capability_cache_tolerates_malformed_entries_and_filters_legacy_key()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("cap_tolerant.db"))?;
        let ep = endpoint_hash(
            ProviderDialect::GoogleGemini,
            "https://generativelanguage.googleapis.com",
        );
        let valid_key = cache_key(&ep, "test-model", CachedCapability::GeminiStepList);
        let raw = format!(
            r#"{{"v":1,"entries":{{"{valid_key}":2000,"bad_str":"nope","bad_obj":{{"a":1}},"expired":500,"{ep}:test-model:no_openrouter_zdr":2000}}}}"#
        );
        storage.set_kv_meta(CAP_CACHE_KV_KEY.to_owned(), raw)?;
        let active = active_capabilities(
            &storage,
            ProviderDialect::GoogleGemini,
            "https://generativelanguage.googleapis.com",
            "test-model",
            1_000,
        );
        assert_eq!(active, vec![CachedCapability::GeminiStepList]);
        Ok(())
    }
}
