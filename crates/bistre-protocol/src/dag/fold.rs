//! Pure, storage-independent Branch Folding engine over the Content-Addressed Node DAG.
//!
//! Replaces multi-tier compaction heuristics with deterministic fold-point selection,
//! content-addressed `NodePayload::BranchFold` nodes, active context projection, and
//! lossless branch unfolding.

use serde::Deserialize;
use serde::de::IgnoredAny;

use crate::{BistreResult, NodeRole};

use super::replay::project_folded_context;
use super::{DagNode, InMemoryDag, NodeId, NodeKind, NodePayload};

/// Default character cap for a deterministic branch fold summary.
pub const DEFAULT_FOLD_SUMMARY_CHARS: usize = 6_000;
/// Minimum character budget reserved for a fold summary when squeezing into a tight window.
pub const MIN_FOLD_SUMMARY_CHARS: usize = 64;

/// Deterministic context-budget parameters controlling branch folding.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FoldBudget {
    /// Strict target upper bound in tokens for the projected active context (0 = force fold by tail budget).
    pub max_context_tokens: u64,
    /// Verbatim token budget preserved at the recent tail of the branch.
    pub keep_recent_tokens: u64,
    /// Minimum number of recent atomic turn groups preserved verbatim at the tail.
    pub min_recent_groups: usize,
    /// Maximum characters permitted in the fold summary body.
    pub max_summary_chars: usize,
}

impl FoldBudget {
    /// Builds a deterministic fold budget scaled for a context window of `max_context_tokens`.
    #[must_use]
    pub fn for_window(max_context_tokens: u64) -> Self {
        let keep_recent = (max_context_tokens / 4).max(1);
        Self {
            max_context_tokens,
            keep_recent_tokens: keep_recent,
            min_recent_groups: 2,
            max_summary_chars: DEFAULT_FOLD_SUMMARY_CHARS,
        }
    }

    /// Builds an explicit fold budget with custom recent-tail retention.
    #[must_use]
    pub const fn with_recent(
        max_context_tokens: u64,
        keep_recent_tokens: u64,
        min_recent_groups: usize,
    ) -> Self {
        Self {
            max_context_tokens,
            keep_recent_tokens,
            min_recent_groups,
            max_summary_chars: DEFAULT_FOLD_SUMMARY_CHARS,
        }
    }
}

/// Deterministic fold plan produced by [`plan_branch_fold`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FoldPlan {
    /// Preserved ancestor immediately preceding the folded span (e.g. pinned prefix), if any.
    pub fold_ancestor: Option<NodeId>,
    /// Content-addressed head of the folded span.
    pub folded_branch_head: NodeId,
    /// Chronological IDs of active nodes collapsed into the fold.
    pub folded_node_ids: Vec<NodeId>,
    /// Chronological IDs of recent tail nodes re-anchored after the fold.
    pub kept_node_ids: Vec<NodeId>,
    /// Cumulative number of original nodes covered by this fold.
    pub folded_count: u32,
}

/// Input parameters for [`fold_branch_in_dag`].
#[derive(Debug, Clone, Copy)]
pub struct FoldBranchRequest<'a> {
    pub thread_id: &'a str,
    pub head_id: &'a NodeId,
    pub budget: FoldBudget,
    pub pinned_start: Option<&'a NodeId>,
    pub ref_name: Option<&'a str>,
    pub created_at_ms: i64,
}

/// Outcome of executing [`fold_branch_in_dag`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FoldOutcome {
    /// Active context already fits within budget or has no foldable prefix.
    Unchanged {
        head_id: NodeId,
        projected_tokens: u64,
    },
    /// A new content-addressed `BranchFold` node was created and recent turns re-anchored.
    Folded {
        fold_node: Box<DagNode>,
        new_head_id: NodeId,
        reanchored_tail: Vec<DagNode>,
        projected_tokens: u64,
    },
}

/// Deterministic storage-independent token estimator for a [`DagNode`] (`ceil(bytes / 4) + 4`).
#[must_use]
pub fn default_dag_node_tokens(node: &DagNode) -> u64 {
    let bytes: usize = match &node.payload {
        NodePayload::Message {
            content,
            provider_meta_json,
            ..
        } => content
            .len()
            .saturating_add(provider_meta_json.as_deref().map_or(0, str::len)),
        NodePayload::BranchFold { summary, .. } => summary.len(),
        NodePayload::Plan {
            title, body_json, ..
        } => title.len().saturating_add(body_json.len()),
        NodePayload::ToolCall {
            tool_name,
            input_json,
            output_json,
            ..
        } => tool_name
            .len()
            .saturating_add(input_json.len())
            .saturating_add(output_json.len()),
        NodePayload::Artifact {
            filename,
            extracted_text,
            ..
        } => filename.len().saturating_add(extracted_text.len()),
        NodePayload::Diff { file_path, .. } => file_path.len(),
        NodePayload::SessionMeta { key, value } => key.len().saturating_add(value.len()),
    };
    u64::try_from(bytes.div_ceil(4))
        .unwrap_or(u64::MAX)
        .saturating_add(4)
}

fn dag_node_is_tool_result(node: &DagNode) -> bool {
    matches!(
        &node.payload,
        NodePayload::Message {
            role: NodeRole::Tool,
            ..
        }
    )
}

#[derive(Deserialize)]
struct ToolCallsProbe {
    #[serde(default)]
    tool_calls: Option<Vec<IgnoredAny>>,
}

fn dag_node_has_tool_calls(node: &DagNode) -> bool {
    let NodePayload::Message {
        role: NodeRole::Assistant,
        provider_meta_json: Some(raw),
        ..
    } = &node.payload
    else {
        return false;
    };
    if !raw.contains("\"tool_calls\"") {
        return false;
    }
    let Ok(probe) = serde_json::from_str::<ToolCallsProbe>(raw) else {
        return false;
    };
    probe.tool_calls.is_some_and(|a| !a.is_empty())
}

/// Partitions `nodes` into atomic turn groups `[start, end)` so an assistant turn with
/// tool calls is never separated from its immediately following `NodeRole::Tool` results.
#[must_use]
pub fn partition_dag_turn_groups(nodes: &[&DagNode]) -> Vec<(usize, usize)> {
    let mut groups: Vec<(usize, usize)> = Vec::with_capacity(nodes.len());
    let mut i = 0_usize;
    while let Some(&node) = nodes.get(i) {
        if dag_node_is_tool_result(node) {
            if let Some((_, end)) = groups.last_mut() {
                *end = i.saturating_add(1);
            } else {
                groups.push((i, i.saturating_add(1)));
            }
            i += 1;
            continue;
        }
        let start = i;
        i += 1;
        if dag_node_has_tool_calls(node) {
            while nodes.get(i).is_some_and(|n| dag_node_is_tool_result(n)) {
                i += 1;
            }
        }
        groups.push((start, i));
    }
    groups
}

fn sum_tokens(nodes: &[&DagNode], token_fn: &dyn Fn(&DagNode) -> u64) -> u64 {
    nodes
        .iter()
        .fold(0_u64, |acc, n| acc.saturating_add(token_fn(n)))
}

fn cumulative_folded_count(nodes: &[&DagNode]) -> u32 {
    nodes.iter().fold(0_u32, |acc, n| match n.payload {
        NodePayload::BranchFold { folded_count, .. } => acc.saturating_add(folded_count),
        _ => acc.saturating_add(1),
    })
}

fn select_split_index_direct(
    foldable: &[&DagNode],
    budget: &FoldBudget,
    tail_token_cap: Option<u64>,
    token_fn: &dyn Fn(&DagNode) -> u64,
) -> Option<(usize, u64)> {
    if foldable.len() < 2 {
        return None;
    }
    let min_groups = budget.min_recent_groups;
    let effective_keep = tail_token_cap.map_or(budget.keep_recent_tokens, |cap| {
        budget.keep_recent_tokens.min(cap)
    });
    let (mut kept_tokens, mut kept_groups, mut split_idx) = (0_u64, 0_usize, foldable.len());
    let mut end = foldable.len();
    while end > 0 {
        let mut start = end - 1;
        while start > 0
            && foldable
                .get(start)
                .is_some_and(|n| dag_node_is_tool_result(n))
        {
            start -= 1;
        }
        // If we are at the very first group (`start == 0`), folding nothing is invalid.
        if start == 0 {
            break;
        }
        let group_tokens = sum_tokens(foldable.get(start..end).unwrap_or_default(), token_fn);
        let next_tokens = kept_tokens.saturating_add(group_tokens);
        let exceeds_hard_cap = tail_token_cap.is_some_and(|cap| next_tokens > cap);
        if kept_groups >= min_groups && next_tokens > effective_keep {
            break;
        }
        if kept_groups > 0 && exceeds_hard_cap {
            break;
        }
        kept_tokens = next_tokens;
        kept_groups = kept_groups.saturating_add(1);
        split_idx = start;
        end = start;
    }
    (split_idx > 0 && split_idx < foldable.len()).then_some((split_idx, kept_tokens))
}

struct FoldSplit {
    prefix_end: usize,
    kept_start: usize,
    fold_ancestor: Option<NodeId>,
    folded_branch_head: NodeId,
    folded_count: u32,
    retained_tokens: u64,
}

fn exceeds_token_budget(
    nodes: &[&DagNode],
    limit: u64,
    token_fn: &dyn Fn(&DagNode) -> u64,
) -> bool {
    let mut acc = 0_u64;
    for node in nodes {
        acc = acc.saturating_add(token_fn(node));
        if acc > limit {
            return true;
        }
    }
    false
}

fn plan_branch_fold_split(
    active: &[&DagNode],
    budget: &FoldBudget,
    pinned_start: Option<&NodeId>,
    token_fn: &dyn Fn(&DagNode) -> u64,
) -> Option<FoldSplit> {
    let pin_pos = pinned_start.and_then(|pin| active.iter().position(|n| &n.id == pin));
    let pin_start = pin_pos.unwrap_or(0);
    if budget.max_context_tokens > 0
        && !exceeds_token_budget(
            active.get(pin_start..).unwrap_or_default(),
            budget.max_context_tokens,
            token_fn,
        )
    {
        return None;
    }
    let prefix_end = pin_pos.map_or(0, |pos| {
        let mut end = pos.saturating_add(1);
        while active.get(end).is_some_and(|n| dag_node_is_tool_result(n)) {
            end = end.saturating_add(1);
        }
        end
    });
    let fold_ancestor = prefix_end
        .checked_sub(1)
        .and_then(|idx| active.get(idx))
        .map(|n| n.id);
    let foldable = active.get(prefix_end..).unwrap_or_default();
    if foldable.len() < 2 {
        return None;
    }
    let pinned_tokens = if prefix_end > pin_start {
        sum_tokens(
            active.get(pin_start..prefix_end).unwrap_or_default(),
            token_fn,
        )
    } else {
        0
    };
    let summary_floor_tokens = u64::try_from(MIN_FOLD_SUMMARY_CHARS / 4 + 4).unwrap_or(20);
    let tail_cap = (budget.max_context_tokens > 0).then(|| {
        budget
            .max_context_tokens
            .saturating_sub(pinned_tokens.saturating_add(summary_floor_tokens))
    });
    let (split_idx, kept_tokens) = select_split_index_direct(foldable, budget, tail_cap, token_fn)?;
    let to_fold = foldable.get(..split_idx)?;
    if to_fold.is_empty()
        || (to_fold.len() == 1
            && to_fold
                .first()
                .is_some_and(|n| n.kind == NodeKind::BranchFold))
    {
        return None;
    }
    let folded_branch_head = to_fold.last()?.id;
    Some(FoldSplit {
        prefix_end,
        kept_start: prefix_end.saturating_add(split_idx),
        fold_ancestor,
        folded_branch_head,
        folded_count: cumulative_folded_count(to_fold),
        retained_tokens: pinned_tokens.saturating_add(kept_tokens),
    })
}

/// Deterministically selects a fold point over `active` respecting `budget` and `pinned_start`.
///
/// Returns `None` when `active` already fits within `budget.max_context_tokens` or when no
/// non-trivial prefix can be folded without violating atomic turn-group or idempotency bounds.
#[must_use]
pub fn plan_branch_fold(
    active: &[&DagNode],
    budget: &FoldBudget,
    pinned_start: Option<&NodeId>,
    token_fn: &dyn Fn(&DagNode) -> u64,
) -> Option<FoldPlan> {
    let split = plan_branch_fold_split(active, budget, pinned_start, token_fn)?;
    let to_fold = active.get(split.prefix_end..split.kept_start)?;
    let kept = active.get(split.kept_start..)?;
    Some(FoldPlan {
        fold_ancestor: split.fold_ancestor,
        folded_branch_head: split.folded_branch_head,
        folded_node_ids: to_fold.iter().map(|n| n.id).collect(),
        kept_node_ids: kept.iter().map(|n| n.id).collect(),
        folded_count: split.folded_count,
    })
}

fn build_fold_node_from_parts(
    thread_id: String,
    fold_ancestor: Option<NodeId>,
    folded_branch_head: NodeId,
    folded_count: u32,
    summary: String,
    created_at_ms: i64,
) -> BistreResult<DagNode> {
    let mut parents = Vec::with_capacity(2);
    if let Some(anc) = fold_ancestor
        && anc != folded_branch_head
    {
        parents.push(anc);
    }
    parents.push(folded_branch_head);
    let payload = NodePayload::BranchFold {
        summary,
        folded_branch_head,
        folded_count,
    };
    DagNode::new(thread_id, parents, payload, created_at_ms)
}

/// Builds a content-addressed [`DagNode`] with `NodePayload::BranchFold` linking
/// `fold_ancestor` (when present) and `folded_branch_head`.
pub fn build_branch_fold_node(
    thread_id: String,
    plan: &FoldPlan,
    summary: String,
    created_at_ms: i64,
) -> BistreResult<DagNode> {
    build_fold_node_from_parts(
        thread_id,
        plan.fold_ancestor,
        plan.folded_branch_head,
        plan.folded_count,
        summary,
        created_at_ms,
    )
}

/// Truncates `text` to at most `max_chars` Unicode scalar values without splitting UTF-8 codepoints.
#[must_use]
pub fn truncate_summary_chars(text: &str, max_chars: usize) -> String {
    let trimmed = text.trim();
    if trimmed.len() <= max_chars {
        return trimmed.to_owned();
    }
    if trimmed.chars().count() <= max_chars {
        return trimmed.to_owned();
    }
    if max_chars <= 3 {
        return trimmed.chars().take(max_chars).collect();
    }
    let mut out: String = trimmed.chars().take(max_chars - 3).collect();
    out.push_str("...");
    out
}

fn truncate_summary_owned(text: String, max_chars: usize) -> String {
    let trimmed = text.trim();
    if trimmed.len() == text.len()
        && (trimmed.len() <= max_chars || trimmed.chars().count() <= max_chars)
    {
        return text;
    }
    truncate_summary_chars(trimmed, max_chars)
}

struct BoundedSummaryWriter {
    buf: String,
    max_chars: usize,
    chars_written: usize,
    truncated: bool,
}

impl BoundedSummaryWriter {
    fn new(max_chars: usize) -> Self {
        Self {
            buf: String::with_capacity(max_chars.min(16_384)),
            max_chars,
            chars_written: 0,
            truncated: false,
        }
    }

    fn is_full(&self) -> bool {
        self.truncated
    }

    fn push_str(&mut self, s: &str) {
        if self.truncated || s.is_empty() {
            return;
        }
        let rem = self.max_chars.saturating_sub(self.chars_written);
        if s.is_ascii() {
            if s.len() <= rem {
                self.buf.push_str(s);
                self.chars_written = self.chars_written.saturating_add(s.len());
            } else {
                if let Some(prefix) = s.get(..rem) {
                    self.buf.push_str(prefix);
                    self.chars_written = self.max_chars;
                }
                self.truncated = true;
            }
            return;
        }
        for ch in s.chars() {
            if self.chars_written >= self.max_chars {
                self.truncated = true;
                return;
            }
            self.buf.push(ch);
            self.chars_written = self.chars_written.saturating_add(1);
        }
    }

    fn push_u32(&mut self, mut n: u32) {
        let mut digits = [0_u8; 10];
        let mut pos = digits.len();
        loop {
            pos -= 1;
            if let Some(slot) = digits.get_mut(pos) {
                *slot = b'0' + u8::try_from(n % 10).unwrap_or(0);
            }
            n /= 10;
            if n == 0 {
                break;
            }
        }
        if let Some(slice) = digits.get(pos..)
            && let Ok(s) = core::str::from_utf8(slice)
        {
            self.push_str(s);
        }
    }

    fn push_truncated_trimmed(&mut self, text: &str, max_item_chars: usize) {
        let trimmed = text.trim();
        if trimmed.len() <= max_item_chars {
            self.push_str(trimmed);
            return;
        }
        if trimmed.is_ascii() {
            if max_item_chars <= 3 {
                if let Some(prefix) = trimmed.get(..max_item_chars) {
                    self.push_str(prefix);
                }
            } else if let Some(prefix) = trimmed.get(..max_item_chars - 3) {
                self.push_str(prefix);
                self.push_str("...");
            }
            return;
        }
        if let Some((cut_byte, _)) = trimmed.char_indices().nth(max_item_chars) {
            if max_item_chars <= 3 {
                if let Some(prefix) = trimmed.get(..cut_byte) {
                    self.push_str(prefix);
                }
            } else if let Some((ellip_byte, _)) = trimmed.char_indices().nth(max_item_chars - 3)
                && let Some(prefix) = trimmed.get(..ellip_byte)
            {
                self.push_str(prefix);
                self.push_str("...");
            }
        } else {
            self.push_str(trimmed);
        }
    }

    fn finish(mut self) -> String {
        if self.truncated {
            if self.max_chars > 3 {
                for _ in 0..3 {
                    self.buf.pop();
                }
                self.buf.push_str("...");
            }
        } else {
            let trimmed_len = self.buf.trim_end().len();
            self.buf.truncate(trimmed_len);
        }
        self.buf
    }
}

/// Deterministic fallback summary generator over folded DAG nodes, strictly bounded to `max_chars`.
#[must_use]
pub fn deterministic_fold_summary(nodes: &[&DagNode], max_chars: usize) -> String {
    let mut w = BoundedSummaryWriter::new(max_chars);
    w.push_str("[Folded ");
    w.push_u32(cumulative_folded_count(nodes));
    w.push_str(" nodes]");
    let per_item = (max_chars / nodes.len().max(1)).clamp(32, 240);
    for node in nodes {
        if w.is_full() {
            break;
        }
        w.push_str("\n");
        match &node.payload {
            NodePayload::Message { role, content, .. } => {
                w.push_str(role.as_str());
                w.push_str(": ");
                w.push_truncated_trimmed(content, per_item);
            }
            NodePayload::BranchFold {
                summary,
                folded_count,
                ..
            } => {
                w.push_str("prior_fold(");
                w.push_u32(*folded_count);
                w.push_str("): ");
                w.push_truncated_trimmed(summary, per_item);
            }
            NodePayload::ToolCall {
                tool_name, status, ..
            } => {
                w.push_str("tool(");
                w.push_str(tool_name);
                w.push_str("): ");
                w.push_str(status);
            }
            NodePayload::Plan { title, status, .. } => {
                w.push_str("plan(");
                w.push_str(status);
                w.push_str("): ");
                w.push_str(title);
            }
            NodePayload::Diff { file_path, .. } => {
                w.push_str("diff: ");
                w.push_str(file_path);
            }
            NodePayload::Artifact { filename, .. } => {
                w.push_str("artifact: ");
                w.push_str(filename);
            }
            NodePayload::SessionMeta { key, .. } => {
                w.push_str("meta: ");
                w.push_str(key);
            }
        }
    }
    w.finish()
}

fn summary_char_cap(budget: &FoldBudget, pinned_and_kept_tokens: u64) -> usize {
    if budget.max_context_tokens == 0 {
        return budget.max_summary_chars.max(MIN_FOLD_SUMMARY_CHARS);
    }
    let avail_tokens = budget
        .max_context_tokens
        .saturating_sub(pinned_and_kept_tokens)
        .saturating_sub(4);
    let token_chars = usize::try_from(avail_tokens.saturating_mul(4)).unwrap_or(usize::MAX);
    token_chars.min(budget.max_summary_chars).max(16)
}

pub(super) fn reanchor_tail_in_dag(
    dag: &mut InMemoryDag,
    thread_id: &str,
    fold_node_id: NodeId,
    kept_payloads: Vec<(NodePayload, i64)>,
    ref_info: Option<(&str, i64)>,
) -> BistreResult<(Vec<DagNode>, NodeId)> {
    let mut cursor = fold_node_id;
    let mut reanchored = Vec::with_capacity(kept_payloads.len());
    for (payload, ts) in kept_payloads {
        let node = DagNode::new(thread_id.to_owned(), vec![cursor], payload, ts)?;
        cursor = node.id;
        dag.insert_verified(node.clone())?;
        reanchored.push(node);
    }
    if let Some((ref_name, ts)) = ref_info {
        dag.set_ref(thread_id.to_owned(), ref_name, cursor, ts)?;
    }
    Ok((reanchored, cursor))
}

/// Executes a deterministic branch fold inside `dag`, persisting the content-addressed
/// `BranchFold` node, re-anchoring kept tail nodes on top of it, and updating `req.ref_name`.
pub fn fold_branch_in_dag(
    dag: &mut InMemoryDag,
    req: &FoldBranchRequest<'_>,
    summarize: impl FnOnce(&[&DagNode], usize) -> String,
    token_fn: &dyn Fn(&DagNode) -> u64,
) -> BistreResult<FoldOutcome> {
    let active = project_folded_context(dag, req.head_id)?;
    let Some(split) = plan_branch_fold_split(&active, &req.budget, req.pinned_start, token_fn)
    else {
        let pin_start = req
            .pinned_start
            .and_then(|pin| active.iter().position(|n| &n.id == pin))
            .unwrap_or(0);
        let visible_active = active.get(pin_start..).unwrap_or_default();
        return Ok(FoldOutcome::Unchanged {
            head_id: *req.head_id,
            projected_tokens: sum_tokens(visible_active, token_fn),
        });
    };
    let to_fold = active
        .get(split.prefix_end..split.kept_start)
        .unwrap_or_default();
    let kept = active.get(split.kept_start..).unwrap_or_default();
    let retained_tokens = split.retained_tokens;
    let char_cap = summary_char_cap(&req.budget, retained_tokens);
    let bounded_summary = truncate_summary_owned(summarize(to_fold, char_cap), char_cap);
    let kept_payloads: Vec<(NodePayload, i64)> = kept
        .iter()
        .map(|n| (n.payload.clone(), n.created_at_ms))
        .collect();
    let fold_node = build_fold_node_from_parts(
        req.thread_id.to_owned(),
        split.fold_ancestor,
        split.folded_branch_head,
        split.folded_count,
        bounded_summary,
        req.created_at_ms,
    )?;
    let projected_tokens = retained_tokens.saturating_add(token_fn(&fold_node));
    let fold_node_id = fold_node.id;
    dag.insert_verified(fold_node.clone())?;
    let (reanchored_tail, cursor) = reanchor_tail_in_dag(
        dag,
        req.thread_id,
        fold_node_id,
        kept_payloads,
        req.ref_name.map(|r| (r, req.created_at_ms)),
    )?;
    Ok(FoldOutcome::Folded {
        fold_node: Box::new(fold_node),
        new_head_id: cursor,
        reanchored_tail,
        projected_tokens,
    })
}
