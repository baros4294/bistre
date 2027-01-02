//! Bounded TTL/LRU cache and proportional largest-remainder calibration for exact token counts.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::{ProviderDialect, lock_or_recover};

/// Default maximum entries held in [`ExactTokenCountCache`].
pub const DEFAULT_CACHE_MAX_ENTRIES: usize = 256;
/// Default time-to-live for cached exact provider token counts.
pub const DEFAULT_CACHE_TTL: Duration = Duration::from_secs(300);

/// Canonical cache key combining provider dialect, provider ID, model ID, and a BLAKE3 digest of
/// the deterministic serialized token-counting JSON payload bytes.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct TokenCountCacheKey {
    pub dialect: ProviderDialect,
    pub provider_id: String,
    pub model_id: String,
    pub content_hash: [u8; 32],
}

impl TokenCountCacheKey {
    /// Builds a deterministic cache key from the provider identity and canonical count-request bytes.
    #[must_use]
    pub fn from_request(
        dialect: ProviderDialect,
        provider_id: &str,
        model_id: &str,
        body: &[u8],
    ) -> Self {
        Self {
            dialect,
            provider_id: provider_id.trim().to_owned(),
            model_id: model_id.trim().to_owned(),
            content_hash: *blake3::hash(body).as_bytes(),
        }
    }
}

#[derive(Debug, Clone, Copy)]
struct CacheEntry {
    tokens: u64,
    inserted_at: Instant,
    last_used_seq: u64,
}

#[derive(Debug)]
struct CacheState {
    entries: HashMap<TokenCountCacheKey, CacheEntry>,
    max_entries: usize,
    ttl: Duration,
    seq: u64,
}

/// Thread-safe bounded TTL/LRU cache for exact provider token counts.
#[derive(Debug, Clone)]
pub struct ExactTokenCountCache {
    state: Arc<Mutex<CacheState>>,
}

impl Default for ExactTokenCountCache {
    fn default() -> Self {
        Self::with_limits(DEFAULT_CACHE_MAX_ENTRIES, DEFAULT_CACHE_TTL)
    }
}

impl ExactTokenCountCache {
    /// Creates a cache with explicit entry capacity (clamped to at least 1) and TTL.
    #[must_use]
    pub fn with_limits(max_entries: usize, ttl: Duration) -> Self {
        Self {
            state: Arc::new(Mutex::new(CacheState {
                entries: HashMap::new(),
                max_entries: max_entries.max(1),
                ttl,
                seq: 0,
            })),
        }
    }

    /// Looks up a cached exact token count using `Instant::now()`.
    #[must_use]
    pub fn get(&self, key: &TokenCountCacheKey) -> Option<u64> {
        self.get_at(key, Instant::now())
    }

    /// Looks up a cached exact token count at an explicit monotonic timestamp.
    #[must_use]
    pub fn get_at(&self, key: &TokenCountCacheKey, now: Instant) -> Option<u64> {
        let mut st = lock_or_recover(&self.state, "exact_token_cache");
        let ttl = st.ttl;
        let expired = st
            .entries
            .get(key)
            .is_some_and(|e| now.saturating_duration_since(e.inserted_at) >= ttl);
        if expired {
            st.entries.remove(key);
            return None;
        }
        st.seq = st.seq.saturating_add(1);
        let next_seq = st.seq;
        if let Some(entry) = st.entries.get_mut(key) {
            entry.last_used_seq = next_seq;
            return Some(entry.tokens);
        }
        None
    }

    /// Inserts or updates a cached exact token count using `Instant::now()`.
    pub fn insert(&self, key: TokenCountCacheKey, tokens: u64) {
        self.insert_at(key, tokens, Instant::now());
    }

    /// Inserts or updates a cached exact token count at an explicit monotonic timestamp.
    pub fn insert_at(&self, key: TokenCountCacheKey, tokens: u64, now: Instant) {
        let mut st = lock_or_recover(&self.state, "exact_token_cache");
        let ttl = st.ttl;
        st.entries
            .retain(|_, e| now.saturating_duration_since(e.inserted_at) < ttl);
        if !st.entries.contains_key(&key)
            && st.entries.len() >= st.max_entries
            && let Some(lru_key) = st
                .entries
                .iter()
                .min_by_key(|(_, e)| e.last_used_seq)
                .map(|(k, _)| k.clone())
        {
            st.entries.remove(&lru_key);
        }
        st.seq = st.seq.saturating_add(1);
        let seq = st.seq;
        st.entries.insert(
            key,
            CacheEntry {
                tokens,
                inserted_at: now,
                last_used_seq: seq,
            },
        );
    }

    /// Evicts all cached counts associated with `provider_id`.
    pub fn invalidate_provider(&self, provider_id: &str) {
        let trimmed = provider_id.trim();
        let mut st = lock_or_recover(&self.state, "exact_token_cache");
        st.entries.retain(|k, _| k.provider_id != trimmed);
    }

    /// Removes all cached entries and shrinks table capacity.
    pub fn clear(&self) {
        let mut st = lock_or_recover(&self.state, "exact_token_cache");
        st.entries.clear();
        st.entries.shrink_to_fit();
    }

    /// Returns the number of entries currently stored in the cache.
    #[must_use]
    pub fn len(&self) -> usize {
        lock_or_recover(&self.state, "exact_token_cache")
            .entries
            .len()
    }

    /// Returns `true` when the cache holds no entries.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
}

/// Scales heuristic category token weights proportionally using largest-remainder integer math
/// so that the returned values sum exactly to `exact_total`.
#[must_use]
pub fn calibrate_category_tokens(weights: &[u64], exact_total: u64) -> Vec<u64> {
    let total_weight = weights.iter().copied().fold(0_u64, u64::saturating_add);
    if weights.is_empty() || total_weight == 0 {
        return weights.to_vec();
    }
    let denom = u128::from(total_weight);
    let target = u128::from(exact_total);
    let mut scaled = Vec::with_capacity(weights.len());
    let mut remainders: Vec<(usize, u128)> = Vec::with_capacity(weights.len());
    let mut floor_sum = 0_u64;
    for (idx, &w) in weights.iter().enumerate() {
        let num = u128::from(w) * target;
        let q = u64::try_from(num / denom).unwrap_or(u64::MAX);
        let rem = num % denom;
        floor_sum = floor_sum.saturating_add(q);
        scaled.push(q);
        remainders.push((idx, rem));
    }
    let mut deficit = exact_total.saturating_sub(floor_sum);
    crate::sort_by_thin(&mut remainders, &mut |a, b| {
        b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0))
    });
    for (idx, _) in remainders {
        if deficit == 0 {
            break;
        }
        if let Some(slot) = scaled.get_mut(idx) {
            *slot = slot.saturating_add(1);
            deficit = deficit.saturating_sub(1);
        }
    }
    scaled
}
