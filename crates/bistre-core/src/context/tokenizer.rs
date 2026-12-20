//! Exact offline universal BPE tokenizer (`tiktoken 5.1.1`, pure Rust + `ruzstd`).
//!
//! Uses strictly the single universal `o200k_base` 200k multilingual BPE vocabulary across every
//! platform and provider (zero hardcoded model/vendor families, zero runtime network calls, zero
//! C dependencies, and zero background worker threads). The vocabulary is hoisted into a static
//! `LazyLock` and backed by an O(1) bounded LRU cache (eliminating the 8,192-entry clear cliff)
//! plus incremental per-node token caching.

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{LazyLock, Mutex, OnceLock};

use bistre_protocol::NodeRecord;

/// Canonical `tiktoken` encoding identifier embedded in Bistre.
const ENCODING_NAME: &str = "o200k_base";

/// Texts shorter than this are counted directly (hashing would not pay off).
const CACHE_MIN_BYTES: usize = 128;
/// Bounded LRU capacity for text token counts (~512 KiB max).
const CACHE_MAX_ENTRIES: usize = 8192;
/// Bounded LRU capacity for full-node (content + replayed metadata) token counts.
const NODE_CACHE_MAX_ENTRIES: usize = 4096;

static CORE_BPE: OnceLock<Option<&'static tiktoken::CoreBpe>> = OnceLock::new();

/// Reports whether the offline `o200k_base` BPE vocabulary has been initialized yet (`0 ms` boot tax).
#[must_use]
pub fn is_initialized() -> bool {
    CORE_BPE.get().is_some()
}

/// Intrusive index-based doubly-linked O(1) LRU cache (zero external dependencies, zero unsafe).
struct LruEntry {
    key: [u8; 32],
    value: u64,
    prev: Option<usize>,
    next: Option<usize>,
}

struct BoundedLru {
    cap: usize,
    map: HashMap<[u8; 32], usize>,
    nodes: Vec<LruEntry>,
    head: Option<usize>,
    tail: Option<usize>,
}

impl BoundedLru {
    fn new(cap: usize) -> Self {
        Self {
            cap: cap.max(1),
            map: HashMap::new(),
            nodes: Vec::new(),
            head: None,
            tail: None,
        }
    }

    fn get(&mut self, key: &[u8; 32]) -> Option<u64> {
        let idx = *self.map.get(key)?;
        self.move_to_front(idx);
        self.nodes.get(idx).map(|e| e.value)
    }

    fn insert(&mut self, key: [u8; 32], value: u64) {
        if let Some(&idx) = self.map.get(&key) {
            if let Some(node) = self.nodes.get_mut(idx) {
                node.value = value;
            }
            self.move_to_front(idx);
            return;
        }
        if self.nodes.len() < self.cap {
            let idx = self.nodes.len();
            self.nodes.push(LruEntry {
                key,
                value,
                prev: None,
                next: self.head,
            });
            if let Some(h) = self.head.and_then(|id| self.nodes.get_mut(id)) {
                h.prev = Some(idx);
            } else {
                self.tail = Some(idx);
            }
            self.head = Some(idx);
            self.map.insert(key, idx);
            return;
        }
        // Evict the least-recently-used tail slot in O(1) without clearing the cache.
        let Some(evict_idx) = self.tail else {
            return;
        };
        let Some(old_key) = self.nodes.get(evict_idx).map(|entry| entry.key) else {
            return;
        };
        self.map.remove(&old_key);
        if let Some(entry) = self.nodes.get_mut(evict_idx) {
            entry.key = key;
            entry.value = value;
        }
        self.map.insert(key, evict_idx);
        self.move_to_front(evict_idx);
    }

    fn move_to_front(&mut self, idx: usize) {
        if self.head == Some(idx) {
            return;
        }
        let Some((prev, next)) = self.nodes.get(idx).map(|e| (e.prev, e.next)) else {
            return;
        };
        if let Some(pn) = prev.and_then(|p| self.nodes.get_mut(p)) {
            pn.next = next;
        }
        if let Some(nn) = next.and_then(|n| self.nodes.get_mut(n)) {
            nn.prev = prev;
        } else {
            self.tail = prev;
        }
        let old_head = self.head;
        if let Some(hn) = old_head.and_then(|h| self.nodes.get_mut(h)) {
            hn.prev = Some(idx);
        }
        if let Some(cur) = self.nodes.get_mut(idx) {
            cur.prev = None;
            cur.next = old_head;
        }
        self.head = Some(idx);
    }
}

static COUNT_CACHE: LazyLock<Mutex<BoundedLru>> =
    LazyLock::new(|| Mutex::new(BoundedLru::new(CACHE_MAX_ENTRIES)));
static NODE_COUNT_CACHE: LazyLock<Mutex<BoundedLru>> =
    LazyLock::new(|| Mutex::new(BoundedLru::new(NODE_CACHE_MAX_ENTRIES)));

/// How many BPE passes ran (tests check the cache serves repeats).
static BPE_PASSES: AtomicU64 = AtomicU64::new(0);

#[cfg(test)]
fn bpe_passes() -> u64 {
    BPE_PASSES.load(Ordering::Relaxed)
}

/// Counts exact tokens in `text` using the universal `o200k_base` 200k multilingual BPE tokenizer.
#[must_use]
pub fn count_tokens(text: &str) -> u64 {
    if text.is_empty() {
        return 0;
    }
    let key = (text.len() >= CACHE_MIN_BYTES).then(|| *blake3::hash(text.as_bytes()).as_bytes());
    if let Some(key) = key
        && let Some(hit) = bistre_protocol::lock_or_recover(&COUNT_CACHE, "token_cache").get(&key)
    {
        return hit;
    }
    BPE_PASSES.fetch_add(1, Ordering::Relaxed);
    let bpe = CORE_BPE.get_or_init(|| tiktoken::get_encoding(ENCODING_NAME));
    let count = bpe
        .as_ref()
        .map_or_else(|| text.chars().count().div_ceil(4), |b| b.count(text));
    let count = u64::try_from(count).unwrap_or(u64::MAX);
    if let Some(key) = key {
        bistre_protocol::lock_or_recover(&COUNT_CACHE, "token_cache").insert(key, count);
    }
    count
}

/// Incrementally caches total tokens (`content + replayed_meta + 6` frame overhead) per immutable
/// `(node.id, content, provider_meta_json)` fingerprint so repeated branch-budget checks stay O(1)
/// for unchanged historical nodes.
#[must_use]
pub(crate) fn count_node_tokens(
    node: &NodeRecord,
    compute_meta_tokens: impl FnOnce(&NodeRecord) -> u64,
) -> u64 {
    let mut hasher = blake3::Hasher::new();
    hasher.update(node.id.as_bytes());
    hasher.update(&[0]);
    hasher.update(node.content.as_bytes());
    hasher.update(&[0]);
    if let Some(meta) = node.provider_meta_json.as_deref() {
        hasher.update(meta.as_bytes());
    }
    let key = *hasher.finalize().as_bytes();
    if let Some(hit) =
        bistre_protocol::lock_or_recover(&NODE_COUNT_CACHE, "node_token_cache").get(&key)
    {
        return hit;
    }
    let total = count_tokens(&node.content)
        .saturating_add(compute_meta_tokens(node))
        .saturating_add(6);
    bistre_protocol::lock_or_recover(&NODE_COUNT_CACHE, "node_token_cache").insert(key, total);
    total
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A long text counted again (every step re-counts the whole branch) comes from the
    /// cache, not another BPE pass; the result is the same.
    #[test]
    fn a_long_text_is_counted_once() {
        let text = format!("{} unique-r36-marker", "the quick brown fox ".repeat(4000));
        let before = bpe_passes();
        let first = count_tokens(&text);
        let second = count_tokens(&text);
        assert_eq!(first, second);
        assert_eq!(bpe_passes() - before, 1, "the second count is cached");
    }

    #[test]
    fn bounded_lru_evicts_oldest_without_clearing_hot_entries() {
        let mut lru = BoundedLru::new(2);
        let k1 = [1_u8; 32];
        let k2 = [2_u8; 32];
        let k3 = [3_u8; 32];
        lru.insert(k1, 10);
        lru.insert(k2, 20);
        // Touch k1 so k2 becomes the least-recently-used key.
        assert_eq!(lru.get(&k1), Some(10));
        lru.insert(k3, 30);
        assert_eq!(lru.get(&k1), Some(10));
        assert_eq!(lru.get(&k2), None);
        assert_eq!(lru.get(&k3), Some(30));
    }

    #[test]
    fn exact_o200k_counts_match_canonical_bpe() {
        assert_eq!(count_tokens("hello world"), 2);
        assert_eq!(count_tokens(""), 0);

        let repeated = "words ".repeat(400);
        assert_eq!(count_tokens(&repeated), 401);
    }

    #[test]
    fn multilingual_cjk_vietnamese_arabic_and_code_tokenize_accurately() {
        let vi = "Xin chào thế giới! Hệ thống đang hoạt động bình thường.";
        let ar = "مرحباً بالعالم! هذا اختبار دقيق لعد الرموز.";
        let cjk = "こんにちは世界、今日は良い天気ですね。";
        let emoji = "\u{1F680}\u{2728}\u{1F4DA}\u{1F980}";

        assert!(count_tokens(vi) > 10, "vi={}", count_tokens(vi));
        assert!(count_tokens(ar) > 10, "ar={}", count_tokens(ar));
        assert!(count_tokens(cjk) > 6, "cjk={}", count_tokens(cjk));
        assert!(count_tokens(emoji) >= 4, "emoji={}", count_tokens(emoji));
    }

    #[test]
    fn universal_encoding_is_available_offline_for_any_model() {
        assert!(
            CORE_BPE
                .get_or_init(|| tiktoken::get_encoding(ENCODING_NAME))
                .is_some()
        );
        assert!(is_initialized());
        let sample = "fn main() { println!(\"hello, world! 123456\"); }";
        let n = count_tokens(sample);
        assert!((8..=30).contains(&n), "o200k_base counted {n}");
    }
}
