//! Pure protocol-level compaction types, budget/break-even math, policy hashing, and
//! effective-history projection shared between `bistre-storage` and `bistre-core`.

pub mod projection;

use serde::{Deserialize, Serialize};

pub use projection::{
    SummaryMetaInput, build_summary_meta_json, condensed_messages, extract_provenance_refs,
    from_pin, history_opens_with_summary, parse_meta_json, partition_atomic_turn_groups,
    plan_image_retention, prior_summary_lineage, project_effective_history, slice_after_pin,
    split_branch_recent_turns, split_branch_with_policy, summary_meta_bounds,
};

/// Default token budget retained verbatim at the tail during compaction.
pub const DEFAULT_KEEP_RECENT_TOKENS: u64 = 15_000;
/// Default minimum atomic turn groups preserved verbatim at the tail during compaction.
pub const DEFAULT_MIN_RECENT_TURN_GROUPS: usize = 4;
/// Character budget for cross-provider reasoning handoff (head + tail, never opaque signatures).
pub const MAX_CROSS_PROVIDER_REASONING_CHARS: usize = 8_000;
/// Lowest allowed auto-compaction trigger percentage.
pub const AUTO_COMPACT_MIN_PERCENT: u8 = 50;
/// Highest allowed auto-compaction trigger percentage.
pub const AUTO_COMPACT_MAX_PERCENT: u8 = 95;

/// Tail-retention budget policy for `CompactionService::compact`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CompactionBudget {
    /// Scales verbatim tail retention by token budget and cache ratio, with an optional
    /// turn-count fallback when the branch is too short for the token budget alone.
    Tokens {
        keep_recent_tokens: u64,
        min_recent_turn_groups: usize,
        cache_ratio_permille: u64,
        fallback_keep_turns: Option<usize>,
    },
    /// Retains at least the specified number of recent turns (minimum 2) on atomic boundaries.
    RecentTurns(usize),
}

impl CompactionBudget {
    /// Standard scaled token-budget policy with a 4-turn atomic fallback.
    #[must_use]
    pub fn scaled_with_fallback(ctx_window: Option<u64>, cache_ratio_permille: u64) -> Self {
        Self::Tokens {
            keep_recent_tokens: scaled_keep_recent_tokens(ctx_window),
            min_recent_turn_groups: DEFAULT_MIN_RECENT_TURN_GROUPS,
            cache_ratio_permille,
            fallback_keep_turns: Some(4),
        }
    }
}

/// Policy protecting live working context and KV-cache prefix stability during compaction.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CompactionPolicy {
    pub keep_recent_tokens: u64,
    pub min_recent_turn_groups: usize,
    pub cache_ratio_permille: u64,
}

impl CompactionPolicy {
    #[must_use]
    pub const fn for_cache_ratio(
        keep_recent_tokens: u64,
        min_recent_turn_groups: usize,
        cache_ratio_permille: u64,
    ) -> Self {
        Self {
            keep_recent_tokens,
            min_recent_turn_groups,
            cache_ratio_permille,
        }
    }

    /// Computes the protected recent-turn suffix floor honoring `cache_ratio_permille`.
    #[must_use]
    pub const fn effective_turn_group_floor(self) -> usize {
        let bonus = if self.cache_ratio_permille <= 150 {
            2
        } else if self.cache_ratio_permille <= 250 {
            1
        } else {
            0
        };
        let base = if self.min_recent_turn_groups == 0 {
            1
        } else {
            self.min_recent_turn_groups
        };
        base.saturating_add(bonus)
    }
}

/// Lightweight SQLite-persisted checkpoint for `CompactionFrontier` keyed by
/// `(thread_id, branch_head_id, policy_hash)`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PersistedCompactionFrontier {
    pub thread_id: String,
    pub branch_head_id: String,
    pub policy_hash: u64,
    pub compact_upto_idx: Option<usize>,
    pub compact_upto_node_id: Option<String>,
    pub latest_summary_id: Option<String>,
    pub total_tokens: u64,
}

/// Scales the verbatim tail token budget proportionally to `ctx_window` (12.5%, clamped to
/// `2_000..=64_000`), falling back to [`DEFAULT_KEEP_RECENT_TOKENS`] when unknown.
#[must_use]
pub fn scaled_keep_recent_tokens(ctx_window: Option<u64>) -> u64 {
    match ctx_window.filter(|&w| w > 0) {
        Some(win) => (win / 8).clamp(2_000, 64_000),
        None => DEFAULT_KEEP_RECENT_TOKENS,
    }
}

/// Share of the context window kept free when auto-compaction triggers.
#[must_use]
pub fn auto_compact_reserve_percent(at_percent: u8) -> u8 {
    100 - at_percent.clamp(AUTO_COMPACT_MIN_PERCENT, AUTO_COMPACT_MAX_PERCENT)
}

/// Returns `true` when `estimated_tokens` crosses the configurable compaction reserve threshold.
#[must_use]
pub fn should_auto_compact(
    estimated_tokens: u64,
    context_window_tokens: u64,
    reserve_percent: u8,
) -> bool {
    if context_window_tokens == 0 {
        return false;
    }
    let clamped_reserve = reserve_percent.min(50);
    let active_limit = context_window_tokens.saturating_mul(100 - u64::from(clamped_reserve)) / 100;
    estimated_tokens >= active_limit
}

/// Closed-form prefix-cache break-even test (`arXiv:2611.22238`):
/// returns `true` only when `R * c * B > (1 - c) * S`, where `c = cache_ratio_permille / 1000`.
#[must_use]
pub fn cache_break_even_allows(
    removed_tokens: u64,
    suffix_tokens: u64,
    remaining_turns_est: u64,
    cache_ratio_permille: u64,
) -> bool {
    if removed_tokens == 0 {
        return false;
    }
    let c = cache_ratio_permille.min(1_000);
    let lhs = u128::from(remaining_turns_est)
        .saturating_mul(u128::from(c))
        .saturating_mul(u128::from(removed_tokens));
    lhs > u128::from(1_000 - c).saturating_mul(u128::from(suffix_tokens))
}

/// Counts trailing tool nodes that follow the last assistant turn and therefore have not yet been
/// observed by the model.
#[must_use]
pub fn trailing_unread_tool_count(
    total_nodes: usize,
    last_is_tool: bool,
    last_assistant_idx: Option<usize>,
    tool_positions: &[usize],
) -> usize {
    if tool_positions.is_empty() {
        return 0;
    }
    match last_assistant_idx {
        Some(last_asst) => tool_positions
            .iter()
            .rev()
            .take_while(|&&p| p > last_asst)
            .count(),
        None => usize::from(total_nodes > 0 && last_is_tool),
    }
}

/// Batch size for quantized tool-output compaction on low-cache-price cloud APIs (`c <= 0.25`).
pub const TOOL_COMPACTION_STEP_QUANTUM: usize = 16;
/// Faster batch quantum for uncached / local endpoints (`c > 0.25`) where prefix rewrites are cheap.
pub const TOOL_COMPACTION_LOCAL_QUANTUM: usize = 8;
/// Context fill percentage below which tool outputs remain completely verbatim (`PM-P1-11`).
pub const TOOL_COMPACTION_TRIGGER_PERCENT: u64 = 60;

/// Gate parameters for threshold-controlled turn-level tool-output compaction (`PM-P1-11`, `D4-2`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TurnToolCompactionPolicy {
    pub max_tool_chars: usize,
    pub ctx_window: Option<u64>,
    pub base_tokens: u64,
    pub cache_ratio_permille: u64,
    pub is_continuing: bool,
    pub history_open_available: bool,
}

/// Projection options controlling continuation-aware tool compaction and recall-hint gating.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TurnHistoryOptions {
    pub keep_assistant_tail: bool,
    pub is_continuing: bool,
    pub ctx_window: Option<u64>,
    pub base_tokens: u64,
    pub cache_ratio_permille: u64,
    pub history_open_available: Option<bool>,
    pub history_open_permitted: Option<bool>,
}

impl Default for TurnHistoryOptions {
    fn default() -> Self {
        Self {
            keep_assistant_tail: false,
            is_continuing: false,
            ctx_window: None,
            base_tokens: 0,
            cache_ratio_permille: 100,
            history_open_available: None,
            history_open_permitted: None,
        }
    }
}

/// Formats reasoning text for cross-provider replay (head + tail within 8,000 chars).
#[must_use]
pub fn format_cross_provider_reasoning_handoff(reasoning: &str) -> String {
    let trimmed = reasoning.trim();
    let char_count = trimmed.chars().count();
    if char_count <= MAX_CROSS_PROVIDER_REASONING_CHARS {
        return trimmed.to_owned();
    }
    let half = MAX_CROSS_PROVIDER_REASONING_CHARS / 2;
    let head: String = trimmed.chars().take(half).collect();
    let tail: String = trimmed.chars().skip(char_count - half).collect();
    format!(
        "{head}\n[... {} chars omitted ...]\n{tail}",
        char_count - (half * 2)
    )
}

/// Extracts the file path from a `# path (lines ...)` tool-output header when present.
#[must_use]
pub fn read_header_path(content: &str) -> Option<&str> {
    let first = content.lines().next()?.strip_prefix("# ")?;
    let path = first.split(" (lines ").next()?.trim();
    (!path.is_empty() && !path.starts_with("blob:")).then_some(path)
}

/// Appends a deterministic provenance footer to a compaction summary body.
#[must_use]
pub fn append_provenance_footer(
    mut body: String,
    count: usize,
    span: (&str, &str),
    touched_files: &[String],
    blob_refs: &[String],
    include_recall_hint: bool,
) -> String {
    if body.contains("[provenance:") {
        return body;
    }
    let mut parts = vec![format!("covered={count} msgs ({}..{})", span.0, span.1)];
    if !touched_files.is_empty() {
        parts.push(format!("files={}", touched_files.join(", ")));
    }
    if !blob_refs.is_empty() {
        parts.push(format!("blobs={}", blob_refs.join(", ")));
    }
    if include_recall_hint {
        parts.push("recall via history_search/history_open".to_owned());
    }
    body.push_str("\n\n[provenance: ");
    body.push_str(&parts.join(" | "));
    body.push(']');
    body
}

const FNV_OFFSET_BASIS: u64 = 0xcbf2_9ce4_8422_2325;
const FNV_PRIME: u64 = 0x0100_0000_01b3;

fn fnv_bytes(h: &mut u64, bytes: &[u8]) {
    for &b in bytes {
        *h ^= u64::from(b);
        *h = h.wrapping_mul(FNV_PRIME);
    }
}

fn fnv_str(h: &mut u64, s: &str) {
    fnv_bytes(h, &(s.len() as u64).to_le_bytes());
    fnv_bytes(h, s.as_bytes());
}

/// Computes a deterministic 64-bit policy fingerprint across tool-compaction settings and active
/// client-side history filters so persisted frontier checkpoints invalidate on any policy change.
#[must_use]
pub fn compute_frontier_policy_hash(
    compaction_cfg: (usize, u64, bool),
    pinned_start_node_id: Option<&str>,
    excluded_ids: &[String],
    masked_tool_ids: &[String],
    history_limit: Option<usize>,
) -> u64 {
    let (max_tool_chars, cache_ratio_permille, history_open_available) = compaction_cfg;
    let mut h = FNV_OFFSET_BASIS;
    fnv_bytes(&mut h, &(max_tool_chars as u64).to_le_bytes());
    fnv_bytes(&mut h, &cache_ratio_permille.to_le_bytes());
    fnv_bytes(&mut h, &[u8::from(history_open_available)]);
    fnv_bytes(&mut h, &[u8::from(pinned_start_node_id.is_some())]);
    if let Some(pin) = pinned_start_node_id {
        fnv_str(&mut h, pin);
    }
    for list in [excluded_ids, masked_tool_ids] {
        fnv_bytes(&mut h, &(list.len() as u64).to_le_bytes());
        for id in list {
            fnv_str(&mut h, id);
        }
    }
    fnv_bytes(&mut h, &[u8::from(history_limit.is_some())]);
    if let Some(lim) = history_limit {
        fnv_bytes(&mut h, &(lim as u64).to_le_bytes());
    }
    h
}
