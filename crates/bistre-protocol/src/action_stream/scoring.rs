//! Deterministic fuzzy scoring for unified action-stream candidates.

use super::{ActionItemInput, ActionSourceKind, ActionTriggerKind};

pub(super) fn score_action_item(
    item: &ActionItemInput,
    trigger: ActionTriggerKind,
    needle: &str,
    needle_chars: &[char],
) -> Option<i32> {
    if needle_chars.is_empty() {
        // Preserve natural source ordering when the query is empty; slight boost for primary commands.
        let base = match item.source {
            ActionSourceKind::SlashCommand | ActionSourceKind::BuiltinCommand => 10,
            ActionSourceKind::MentionKind => 8,
            _ => 0,
        };
        return Some(base);
    }

    let token_clean = item
        .command_text
        .trim()
        .trim_start_matches(['/', '@'])
        .to_lowercase();
    let label_lower = item.label.trim().to_lowercase();
    let label_clean = label_lower.trim_start_matches(['/', '@']);

    // Exact match on stripped token or label gets top rank.
    if token_clean == needle || label_clean == needle || label_lower == needle {
        let slash_boost = if trigger == ActionTriggerKind::Slash
            && item.source == ActionSourceKind::SlashCommand
        {
            200
        } else {
            0
        };
        return Some(10_000_i32.saturating_add(slash_boost));
    }

    let mut best: Option<i32> = None;
    let mut consider = |candidate: Option<i32>| {
        if let Some(s) = candidate {
            best = Some(best.map_or(s, |prev| prev.max(s)));
        }
    };

    consider(fuzzy_score_field(label_clean, needle, needle_chars, 500));
    consider(fuzzy_score_field(&token_clean, needle, needle_chars, 460));
    for kw in &item.keywords {
        let kw_lower = kw.trim().to_lowercase();
        if !kw_lower.is_empty() {
            consider(fuzzy_score_field(&kw_lower, needle, needle_chars, 320));
        }
    }
    if !item.description.is_empty() {
        let desc_lower = item.description.to_lowercase();
        consider(substring_or_fuzzy(&desc_lower, needle, needle_chars, 160));
    }
    if !item.section.is_empty() {
        let sec_lower = item.section.to_lowercase();
        consider(substring_or_fuzzy(&sec_lower, needle, needle_chars, 120));
    }
    if !item.shortcut.is_empty() {
        let sc_lower = item.shortcut.to_lowercase();
        consider(substring_or_fuzzy(&sc_lower, needle, needle_chars, 100));
    }
    best
}

fn substring_or_fuzzy(
    haystack: &str,
    needle: &str,
    needle_chars: &[char],
    weight: i32,
) -> Option<i32> {
    if haystack.contains(needle) {
        return Some(weight.saturating_add(120));
    }
    // Only run full subsequence matching on short fields to avoid noisy description hits.
    if haystack.len() <= 64 {
        return fuzzy_score_field(haystack, needle, needle_chars, weight);
    }
    None
}

fn is_word_boundary(prev: Option<char>) -> bool {
    prev.is_none_or(|c| !c.is_alphanumeric())
}

fn fuzzy_score_field(
    haystack: &str,
    needle: &str,
    needle_chars: &[char],
    weight: i32,
) -> Option<i32> {
    if haystack.is_empty() || needle_chars.is_empty() {
        return None;
    }
    if haystack == needle {
        return Some(weight.saturating_add(2_000));
    }
    if haystack.starts_with(needle) {
        let len_penalty = i32::try_from(haystack.chars().count()).unwrap_or(100);
        return Some(weight.saturating_add(1_200).saturating_sub(len_penalty));
    }

    let hay_chars: Vec<char> = haystack.chars().collect();
    let mut qi = 0usize;
    let mut score: i32 = weight;
    let mut prev_match: Option<usize> = None;
    let mut consecutive: i32 = 0;

    for (hi, &hc) in hay_chars.iter().enumerate() {
        let Some(&qc) = needle_chars.get(qi) else {
            break;
        };
        if hc != qc {
            continue;
        }
        score = score.saturating_add(40);
        let prev_char = hi.checked_sub(1).and_then(|p| hay_chars.get(p).copied());
        if hi == 0 {
            score = score.saturating_add(65);
        } else if is_word_boundary(prev_char) {
            score = score.saturating_add(55);
        }
        if prev_match.is_some_and(|p| p + 1 == hi) {
            consecutive = consecutive.saturating_add(1);
            score = score.saturating_add(35_i32.saturating_add(consecutive.saturating_mul(10)));
        } else {
            consecutive = 0;
            if let Some(p) = prev_match {
                let gap = i32::try_from(hi.saturating_sub(p + 1)).unwrap_or(32);
                score = score.saturating_sub(gap.min(20));
            }
        }
        prev_match = Some(hi);
        qi += 1;
    }

    if qi == needle_chars.len() {
        if haystack.contains(needle) {
            score = score.saturating_add(220);
        }
        let len_penalty = i32::try_from(hay_chars.len()).unwrap_or(100);
        Some(score.saturating_sub(len_penalty))
    } else {
        None
    }
}
