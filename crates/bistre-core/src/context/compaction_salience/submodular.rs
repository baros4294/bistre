//! Structural fact-atom extraction, `O(N)` template-frequency noise collapsing, and Minoux
//! lazy-greedy submodular packing for local compaction summaries (`D4-3`).

use std::cmp::{Ordering, Reverse};
use std::collections::{BinaryHeap, HashMap, HashSet};

use bistre_protocol::{NodeRecord, NodeRole};

use super::{
    BIT_DIRECTIVE, SIGNAL_PROTECTED_MASK, collapse_ws_clip, normalize_template_line,
    score_lexical_mask, score_mask_weight,
};

/// Maximum extracted fact-atom units retained per turn.
const MAX_UNITS_PER_TURN: usize = 10;
/// Maximum candidate fact-atoms fed into Minoux lazy-greedy submodular selection.
const MAX_SUMMARY_CANDIDATES: usize = 220;
const MAX_FEATURES_PER_ATOM: usize = 12;
const TEMPLATE_REPEAT_THRESHOLD: usize = 3;

#[derive(Clone)]
struct FactAtom {
    turn_idx: usize,
    line_idx: usize,
    mask: u16,
    salience: u16,
    features: Vec<u64>,
    text: String,
    cost: usize,
}

#[derive(Clone, Copy)]
struct TemplateWindow {
    count: usize,
    first: (usize, usize),
    last: (usize, usize),
}

fn fnv1a_64(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in bytes {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0100_0000_01b3);
    }
    h
}

fn extract_atom_features(text: &str) -> Vec<u64> {
    let mut out = Vec::with_capacity(MAX_FEATURES_PER_ATOM);
    for tok in text.split(|c: char| !c.is_alphanumeric() && !matches!(c, '_' | '.' | '/' | ':')) {
        if tok.chars().count() < 3 {
            continue;
        }
        let hash = fnv1a_64(tok.to_lowercase().as_bytes());
        if !out.contains(&hash) {
            out.push(hash);
            if out.len() >= MAX_FEATURES_PER_ATOM {
                break;
            }
        }
    }
    out
}

/// Upper bound on distinct normalized template keys tracked per compaction pass (`R2-E13`).
const MAX_TEMPLATE_KEYS: usize = 4_096;

fn collect_template_frequencies(nodes: &[&NodeRecord]) -> HashMap<String, TemplateWindow> {
    let mut freq: HashMap<String, TemplateWindow> = HashMap::new();
    for (t_idx, node) in nodes.iter().enumerate() {
        for (l_idx, raw_ln) in node.content.lines().enumerate() {
            let trimmed = raw_ln.trim();
            if trimmed.is_empty() {
                continue;
            }
            let key = normalize_template_line(trimmed);
            if key.is_empty() {
                continue;
            }
            if let Some(w) = freq.get_mut(&key) {
                w.count = w.count.saturating_add(1);
                w.last = (t_idx, l_idx);
            } else if freq.len() < MAX_TEMPLATE_KEYS {
                freq.insert(
                    key,
                    TemplateWindow {
                        count: 1,
                        first: (t_idx, l_idx),
                        last: (t_idx, l_idx),
                    },
                );
            }
        }
    }
    freq
}

fn is_collapsed_noise_line(
    templates: &HashMap<String, TemplateWindow>,
    key: &str,
    mask: u16,
    pos: (usize, usize),
) -> bool {
    templates.get(key).is_some_and(|win| {
        win.count >= TEMPLATE_REPEAT_THRESHOLD
            && (mask & SIGNAL_PROTECTED_MASK) == 0
            && win.first != pos
            && win.last != pos
    })
}

fn extract_user_atom(turn_idx: usize, node: &NodeRecord) -> Vec<FactAtom> {
    let clipped = collapse_ws_clip(&node.content, 220);
    if clipped.is_empty() {
        return Vec::new();
    }
    let mask = score_lexical_mask(&clipped) | BIT_DIRECTIVE;
    let text = format!("- User ({}): {clipped}", node.id);
    let cost = text.chars().count().saturating_add(1);
    vec![FactAtom {
        turn_idx,
        line_idx: 0,
        mask,
        salience: score_mask_weight(mask).saturating_add(20),
        features: extract_atom_features(&clipped),
        text,
        cost,
    }]
}

fn extract_turn_atoms(
    turn_idx: usize,
    node: &NodeRecord,
    templates: &HashMap<String, TemplateWindow>,
) -> Vec<FactAtom> {
    if node.role == NodeRole::User {
        return extract_user_atom(turn_idx, node);
    }
    let mut atoms = Vec::new();
    let mut local_seen: HashSet<String> = HashSet::new();
    for (line_idx, raw_ln) in node.content.lines().enumerate() {
        let trimmed = raw_ln.trim();
        if trimmed.is_empty() {
            continue;
        }
        let mask = score_lexical_mask(trimmed);
        let key = normalize_template_line(trimmed);
        if is_collapsed_noise_line(templates, &key, mask, (turn_idx, line_idx)) {
            continue;
        }
        let weight = score_mask_weight(mask);
        if weight < 10 && line_idx > 0 {
            continue;
        }
        let cleaned = collapse_ws_clip(trimmed, 150);
        if cleaned.is_empty() || !local_seen.insert(cleaned.clone()) {
            continue;
        }
        let text = format!("* [{}] {cleaned}", node.id);
        let cost = text.chars().count().saturating_add(1);
        atoms.push(FactAtom {
            turn_idx,
            line_idx,
            mask,
            salience: weight.max(6),
            features: extract_atom_features(&cleaned),
            text,
            cost,
        });
    }
    if atoms.len() > MAX_UNITS_PER_TURN {
        atoms.sort_by(|a, b| {
            b.salience
                .cmp(&a.salience)
                .then_with(|| a.line_idx.cmp(&b.line_idx))
        });
        atoms.truncate(MAX_UNITS_PER_TURN);
        atoms.sort_by_key(|a| a.line_idx);
    }
    atoms
}

fn collect_bounded_candidates(
    nodes: &[&NodeRecord],
    templates: &HashMap<String, TemplateWindow>,
) -> Vec<FactAtom> {
    let mut all: Vec<FactAtom> = Vec::new();
    let mut top_heap: BinaryHeap<Reverse<(u16, usize, usize)>> =
        BinaryHeap::with_capacity(MAX_SUMMARY_CANDIDATES + 1);
    for (turn_idx, node) in nodes.iter().enumerate() {
        for atom in extract_turn_atoms(turn_idx, node, templates) {
            let slot = all.len();
            let priority = (atom.salience, turn_idx, slot);
            if top_heap.len() < MAX_SUMMARY_CANDIDATES {
                all.push(atom);
                top_heap.push(Reverse(priority));
            } else if let Some(&Reverse(min_p)) = top_heap.peek()
                && priority > min_p
            {
                all.push(atom);
                top_heap.pop();
                top_heap.push(Reverse(priority));
            }
        }
    }
    let mut kept_slots: Vec<usize> = top_heap
        .into_iter()
        .map(|Reverse((_, _, slot))| slot)
        .collect();
    kept_slots.sort_unstable();
    let mut kept = Vec::with_capacity(kept_slots.len());
    let mut all_opts: Vec<Option<FactAtom>> = all.into_iter().map(Some).collect();
    for slot in kept_slots {
        if let Some(atom) = all_opts.get_mut(slot).and_then(Option::take) {
            kept.push(atom);
        }
    }
    kept
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct LazyEntry {
    score_bits: u64,
    step: usize,
    idx: usize,
}

impl Ord for LazyEntry {
    fn cmp(&self, other: &Self) -> Ordering {
        self.score_bits
            .cmp(&other.score_bits)
            .then_with(|| other.idx.cmp(&self.idx))
    }
}

impl PartialOrd for LazyEntry {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

fn finite_score_bits(score: f64) -> u64 {
    let clamped = if score.is_finite() && score > 0.0 {
        score
    } else {
        0.0
    };
    clamped.to_bits()
}

fn marginal_gain(
    atom: &FactAtom,
    covered_mask: u16,
    feat_counts: &HashMap<u64, u32>,
    turn_counts: &HashMap<usize, u32>,
) -> f64 {
    let mut feat_gain = 0.0_f64;
    for f in &atom.features {
        let seen = f64::from(feat_counts.get(f).copied().unwrap_or(0));
        feat_gain += 1.0 / (1.0 + seen);
    }
    let new_bits = f64::from((atom.mask & !covered_mask).count_ones());
    let old_bits = f64::from((atom.mask & covered_mask).count_ones());
    let mask_gain = new_bits * 0.6 + old_bits * 0.15;
    let turn_seen = f64::from(turn_counts.get(&atom.turn_idx).copied().unwrap_or(0));
    let turn_gain = 0.8 / (1.0 + turn_seen);
    let raw_value = f64::from(atom.salience) * 0.12 + feat_gain + mask_gain + turn_gain;
    let denom = u32::try_from(atom.cost.max(16))
        .map_or(16.0, f64::from)
        .powf(0.65);
    raw_value / denom
}

fn pack_submodular_lazy_greedy(candidates: &[FactAtom], char_budget: usize) -> Vec<usize> {
    let mut heap = BinaryHeap::with_capacity(candidates.len());
    let empty_feat = HashMap::new();
    let empty_turn = HashMap::new();
    for (idx, atom) in candidates.iter().enumerate() {
        let g = marginal_gain(atom, 0, &empty_feat, &empty_turn);
        heap.push(LazyEntry {
            score_bits: finite_score_bits(g),
            step: 0,
            idx,
        });
    }
    let mut selected = Vec::new();
    let mut covered_mask = 0_u16;
    let mut feat_counts: HashMap<u64, u32> = HashMap::new();
    let mut turn_counts: HashMap<usize, u32> = HashMap::new();
    let mut used_chars = 0_usize;
    let mut step = 0_usize;
    while let Some(top) = heap.pop() {
        let Some(atom) = candidates.get(top.idx) else {
            continue;
        };
        if !selected.is_empty() && used_chars.saturating_add(atom.cost) > char_budget {
            continue;
        }
        if top.step == step {
            selected.push(top.idx);
            covered_mask |= atom.mask;
            for &f in &atom.features {
                let entry = feat_counts.entry(f).or_insert(0);
                *entry = entry.saturating_add(1);
            }
            let t_entry = turn_counts.entry(atom.turn_idx).or_insert(0);
            *t_entry = t_entry.saturating_add(1);
            used_chars = used_chars.saturating_add(atom.cost);
            step = step.saturating_add(1);
            if char_budget.saturating_sub(used_chars) < 24 {
                break;
            }
        } else {
            let fresh = marginal_gain(atom, covered_mask, &feat_counts, &turn_counts);
            heap.push(LazyEntry {
                score_bits: finite_score_bits(fresh),
                step,
                idx: top.idx,
            });
        }
    }
    selected.sort_by_key(|&idx| {
        candidates
            .get(idx)
            .map_or((usize::MAX, usize::MAX), |a| (a.turn_idx, a.line_idx))
    });
    selected
}

/// Deterministic local chronological summary (`max_chars` bounded) built via `O(N)` template
/// collapsing, 14-bit bitmask fact-atom extraction (`<= 10`/turn, `<= 220` candidates), and
/// Minoux lazy-greedy submodular packing.
#[must_use]
pub(crate) fn synthesize_local_summary_evolved(nodes: &[&NodeRecord], max_chars: usize) -> String {
    let header = format!(
        "Context summary ({} earlier messages condensed; original history preserved locally):",
        nodes.len()
    );
    let templates = collect_template_frequencies(nodes);
    let candidates = collect_bounded_candidates(nodes, &templates);
    let body_budget = max_chars.saturating_sub(header.chars().count().saturating_add(2));
    let picked = pack_submodular_lazy_greedy(&candidates, body_budget);
    let mut out = String::with_capacity(max_chars.min(4_096));
    out.push_str(&header);
    for idx in picked {
        if let Some(atom) = candidates.get(idx) {
            out.push('\n');
            out.push_str(&atom.text);
        }
    }
    if out.chars().count() <= max_chars {
        out
    } else {
        out.chars().take(max_chars).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use bistre_protocol::NodeRole;

    #[test]
    fn collect_template_frequencies_bounds_cardinality() {
        let mut lines = String::new();
        for i in 0..(MAX_TEMPLATE_KEYS + 500) {
            let mut n = i;
            let mut suffix = String::with_capacity(5);
            for _ in 0..5 {
                let ch = char::from(b'a' + u8::try_from(n % 26).unwrap_or(0));
                suffix.push(ch);
                n /= 26;
            }
            lines.push_str("unique-log-template-alpha-");
            lines.push_str(&suffix);
            lines.push_str("-omega\n");
        }
        let node = NodeRecord {
            id: "n1".to_owned(),
            thread_id: "t1".to_owned(),
            parent_id: None,
            role: NodeRole::Tool,
            content: lines,
            provider_meta_json: None,
            created_at_ms: 0,
        };
        let freq = collect_template_frequencies(&[&node]);
        assert_eq!(freq.len(), MAX_TEMPLATE_KEYS);
    }
}
