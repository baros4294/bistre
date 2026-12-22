//! Prompt cache hit percentage computation across provider dialects.

use bistre_protocol::NodeRecord;
use serde_json::Value;

use crate::catalog::registry::ModelRates;

/// Resolves the effective cached-input price ratio in permille (`0..=1000`) from catalog
/// [`ModelRates`] and locality. Local endpoints always return `1000` (no cloud cache discount).
#[must_use]
pub(crate) fn effective_cache_ratio_permille(rates: Option<&ModelRates>, is_local: bool) -> u64 {
    if is_local {
        return 1_000;
    }
    rates.map_or(100, cache_ratio_permille)
}

/// Cached-input to fresh-input price ratio in permille (`0..=1000`).
/// Returns `1000` when no cached discount is configured (uncached or local pricing).
#[must_use]
pub(crate) fn cache_ratio_permille(rates: &ModelRates) -> u64 {
    let Ok(input) = u64::try_from(rates.input_per_mtok) else {
        return 1_000;
    };
    if input == 0 {
        return 1_000;
    }
    let Some(cached_raw) = rates.cached_input_per_mtok else {
        return 1_000;
    };
    let Ok(cached) = u64::try_from(cached_raw) else {
        return 1_000;
    };
    let ratio = u128::from(cached).saturating_mul(1_000) / u128::from(input);
    u64::try_from(ratio.min(1_000)).unwrap_or(1_000)
}

/// Computes the prompt cache hit percentage (`0..=100`) from the latest assistant turn metadata
/// without double-counting OpenAI/Gemini cached tokens or Anthropic 1h cache writes.
#[must_use]
pub fn latest_prompt_cache_hit_pct(history: &[NodeRecord]) -> Option<u8> {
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
    let cache_write = usage
        .get("cache_creation_input_tokens")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let cache_write_1h = usage
        .get("cache_creation_1h_input_tokens")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let dialect = meta
        .get("origin")
        .and_then(|o| o.get("dialect"))
        .and_then(Value::as_str);
    let is_anthropic = dialect == Some("anthropic") || cache_write > 0 || cache_write_1h > 0;
    let total_in = if is_anthropic {
        input
            .saturating_add(cached)
            .saturating_add(cache_write.max(cache_write_1h))
    } else {
        input.max(cached)
    };
    if total_in == 0 {
        return None;
    }
    let pct = cached.saturating_mul(100) / total_in;
    match u8::try_from(pct.min(100)) {
        Ok(v) => Some(v),
        Err(_) => None,
    }
}
