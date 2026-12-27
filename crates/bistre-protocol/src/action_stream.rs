//! Unified pure-Rust action stream index, trigger-prefix router, and fuzzy ranker
//! shared by `@` mentions, `/` slash commands, and the Command Palette.
//!
//! Zero I/O dependencies: callers supply candidate [`ActionItemInput`] records and
//! raw input or explicit trigger + query, and receive a deterministically ranked
//! [`ActionStreamProjection`].

/// Schema version for [`ActionStreamProjection`] wire payloads.
pub const ACTION_STREAM_SCHEMA_VERSION: u32 = 1;

/// Default maximum results returned when `ActionQueryRequest::limit` is `0`.
pub const DEFAULT_ACTION_STREAM_LIMIT: usize = 64;

/// Hard upper bound on results returned per query.
pub const MAX_ACTION_STREAM_LIMIT: usize = 256;

/// Trigger surface routing an action-stream query.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum ActionTriggerKind {
    #[default]
    Palette,
    Slash,
    Mention,
    Unknown,
}

impl ActionTriggerKind {
    #[must_use]
    pub const fn prefix(self) -> &'static str {
        match self {
            Self::Slash => "/",
            Self::Mention => "@",
            Self::Palette | Self::Unknown => "",
        }
    }
}

/// Origin category of an indexed action item.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum ActionSourceKind {
    #[default]
    BuiltinCommand,
    SlashCommand,
    Skill,
    PromptTemplate,
    MentionKind,
    WorkspaceFile,
    Thread,
    Assistant,
    McpServer,
    BranchFork,
    Unknown,
}

/// Parsed trigger route extracted from raw composer or palette text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActionTriggerRoute {
    pub trigger: ActionTriggerKind,
    pub prefix: String,
    pub query: String,
    pub replace_start: usize,
    pub replace_end: usize,
}

/// One candidate entry submitted to the unified action stream ranker.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActionItemInput {
    pub id: String,
    pub trigger: ActionTriggerKind,
    pub source: ActionSourceKind,
    pub command_text: String,
    pub label: String,
    pub description: String,
    pub section: String,
    pub badge: String,
    pub shortcut: String,
    pub keywords: Vec<String>,
    pub usage_count: u32,
    pub recency_ms: i64,
    pub is_key_combo: bool,
    pub icon_key: String,
}

/// Request payload for [`query_action_stream`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActionQueryRequest {
    pub trigger: ActionTriggerKind,
    pub query: String,
    pub raw_input: Option<String>,
    pub limit: usize,
    pub items: Vec<ActionItemInput>,
}

/// One ranked entry in [`ActionStreamProjection`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActionStreamItem {
    pub id: String,
    pub source: ActionSourceKind,
    pub command_text: String,
    pub label: String,
    pub description: String,
    pub section: String,
    pub badge: String,
    pub shortcut: String,
    pub is_key_combo: bool,
    pub icon_key: String,
    pub score: i32,
}

/// Ranked projection returned by [`query_action_stream`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActionStreamProjection {
    pub schema_version: u32,
    pub route: ActionTriggerRoute,
    pub total_matches: usize,
    pub items: Vec<ActionStreamItem>,
}

fn is_mention_char(ch: char) -> bool {
    ch.is_ascii_alphanumeric() || matches!(ch, '.' | '_' | '/' | ':' | '-')
}

/// Parses composer or palette text into a canonical [`ActionTriggerRoute`].
///
/// Rules:
/// - Leading `/` (ignoring leading whitespace) with no spaces routes to [`ActionTriggerKind::Slash`].
/// - A trailing `@token` preceded by start-of-string or whitespace routes to [`ActionTriggerKind::Mention`].
/// - Otherwise routes to [`ActionTriggerKind::Palette`] with the trimmed query.
#[must_use]
pub fn parse_action_trigger(raw_input: &str) -> ActionTriggerRoute {
    let trimmed_start = raw_input.trim_start();
    let leading_ws = raw_input.len().saturating_sub(trimmed_start.len());
    if let Some(after_slash) = trimmed_start.strip_prefix('/')
        && !after_slash.contains(char::is_whitespace)
    {
        return ActionTriggerRoute {
            trigger: ActionTriggerKind::Slash,
            prefix: "/".to_owned(),
            query: after_slash.to_owned(),
            replace_start: leading_ws,
            replace_end: raw_input.len(),
        };
    }

    if let Some(at_pos) = raw_input.rfind('@') {
        let before = raw_input.get(..at_pos).unwrap_or("");
        let after = raw_input.get(at_pos + 1..).unwrap_or("");
        let preceded_ok = before.chars().next_back().is_none_or(char::is_whitespace);
        if preceded_ok && after.chars().all(is_mention_char) {
            return ActionTriggerRoute {
                trigger: ActionTriggerKind::Mention,
                prefix: "@".to_owned(),
                query: after.to_owned(),
                replace_start: at_pos,
                replace_end: raw_input.len(),
            };
        }
    }

    let trimmed = raw_input.trim();
    ActionTriggerRoute {
        trigger: ActionTriggerKind::Palette,
        prefix: String::new(),
        query: trimmed.to_owned(),
        replace_start: 0,
        replace_end: raw_input.len(),
    }
}

/// Queries, filters, and ranks candidate actions using a single deterministic Rust fuzzy scorer.
#[must_use]
pub fn query_action_stream(req: &ActionQueryRequest) -> ActionStreamProjection {
    let route = match req.raw_input.as_deref() {
        Some(raw) => parse_action_trigger(raw),
        None => ActionTriggerRoute {
            trigger: req.trigger,
            prefix: req.trigger.prefix().to_owned(),
            query: req.query.trim().to_owned(),
            replace_start: 0,
            replace_end: req.query.len(),
        },
    };
    let needle = route.query.trim().to_lowercase();
    let needle_chars: Vec<char> = needle.chars().collect();
    let limit = if req.limit == 0 {
        DEFAULT_ACTION_STREAM_LIMIT
    } else {
        req.limit.min(MAX_ACTION_STREAM_LIMIT)
    };

    let mut ranked: Vec<(i32, u32, i64, usize, &ActionItemInput)> =
        Vec::with_capacity(req.items.len());
    for (idx, item) in req.items.iter().enumerate() {
        if let Some(score) = score_action_item(item, route.trigger, &needle, &needle_chars) {
            ranked.push((score, item.usage_count, item.recency_ms, idx, item));
        }
    }

    let total_matches = ranked.len();
    crate::sort_stable_by_thin(&mut ranked, &mut |a, b| {
        b.0.cmp(&a.0)
            .then_with(|| b.1.cmp(&a.1))
            .then_with(|| b.2.cmp(&a.2))
            .then_with(|| a.3.cmp(&b.3))
    });

    let items = ranked
        .into_iter()
        .take(limit)
        .map(|(score, _, _, _, item)| ActionStreamItem {
            id: item.id.clone(),
            source: item.source,
            command_text: item.command_text.clone(),
            label: item.label.clone(),
            description: item.description.clone(),
            section: item.section.clone(),
            badge: item.badge.clone(),
            shortcut: item.shortcut.clone(),
            is_key_combo: item.is_key_combo,
            icon_key: item.icon_key.clone(),
            score,
        })
        .collect();

    ActionStreamProjection {
        schema_version: ACTION_STREAM_SCHEMA_VERSION,
        route,
        total_matches,
        items,
    }
}

fn score_action_item(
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
        return Some(10_000 + slash_boost);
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
        return Some(weight + 120);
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
        return Some(weight + 2_000);
    }
    if haystack.starts_with(needle) {
        let len_penalty = i32::try_from(haystack.chars().count()).unwrap_or(100);
        return Some(weight + 1_200 - len_penalty);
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
        if hc == qc {
            score += 40;
            let prev_char = hi.checked_sub(1).and_then(|p| hay_chars.get(p).copied());
            if hi == 0 {
                score += 65;
            } else if is_word_boundary(prev_char) {
                score += 55;
            }
            if prev_match.is_some_and(|p| p + 1 == hi) {
                consecutive += 1;
                score += 35 + consecutive * 10;
            } else {
                consecutive = 0;
                if let Some(p) = prev_match {
                    let gap = i32::try_from(hi.saturating_sub(p + 1)).unwrap_or(32);
                    score -= gap.min(20);
                }
            }
            prev_match = Some(hi);
            qi += 1;
        }
    }

    if qi == needle_chars.len() {
        if haystack.contains(needle) {
            score += 220;
        }
        let len_penalty = i32::try_from(hay_chars.len()).unwrap_or(100);
        Some(score - len_penalty)
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_item(id: &str, token: &str, label: &str, desc: &str) -> ActionItemInput {
        ActionItemInput {
            id: id.to_owned(),
            trigger: ActionTriggerKind::Slash,
            source: ActionSourceKind::SlashCommand,
            command_text: token.to_owned(),
            label: label.to_owned(),
            description: desc.to_owned(),
            section: String::new(),
            badge: String::new(),
            shortcut: String::new(),
            keywords: Vec::new(),
            usage_count: 0,
            recency_ms: 0,
            is_key_combo: false,
            icon_key: String::new(),
        }
    }

    #[test]
    fn parse_action_trigger_routes_slash_mention_and_palette() {
        let slash = parse_action_trigger("  /comp");
        assert_eq!(slash.trigger, ActionTriggerKind::Slash);
        assert_eq!(slash.prefix, "/");
        assert_eq!(slash.query, "comp");
        assert_eq!(slash.replace_start, 2);

        let mention = parse_action_trigger("check @file:src/main.rs");
        assert_eq!(mention.trigger, ActionTriggerKind::Mention);
        assert_eq!(mention.prefix, "@");
        assert_eq!(mention.query, "file:src/main.rs");
        assert_eq!(mention.replace_start, 6);

        let email = parse_action_trigger("user@example.com");
        assert_eq!(email.trigger, ActionTriggerKind::Palette);
        assert_eq!(email.prefix, "");

        let spaced_slash = parse_action_trigger("/btw what is rust");
        assert_eq!(spaced_slash.trigger, ActionTriggerKind::Palette);
    }

    #[test]
    fn query_action_stream_ranks_exact_prefix_fuzzy_and_usage() {
        let mut prompt_hi = sample_item("p1", "/prompt:1", "Compare drafts", "Prompt body");
        prompt_hi.source = ActionSourceKind::PromptTemplate;
        prompt_hi.usage_count = 12;

        let mut prompt_lo = sample_item("p2", "/prompt:2", "Compare drafts", "Prompt body");
        prompt_lo.source = ActionSourceKind::PromptTemplate;
        prompt_lo.usage_count = 2;

        let req = ActionQueryRequest {
            trigger: ActionTriggerKind::Slash,
            query: "compare".to_owned(),
            raw_input: None,
            limit: 10,
            items: vec![
                prompt_lo,
                sample_item("c1", "/compare", "/compare", "Compare sibling branches"),
                prompt_hi,
                sample_item("c2", "/clear", "/clear", "Start a new chat"),
            ],
        };
        let proj = query_action_stream(&req);
        assert_eq!(proj.schema_version, ACTION_STREAM_SCHEMA_VERSION);
        assert_eq!(proj.total_matches, 3);
        let ids: Vec<&str> = proj.items.iter().map(|i| i.id.as_str()).collect();
        assert_eq!(ids, vec!["c1", "p1", "p2"]);
    }

    #[test]
    fn fuzzy_acronym_and_unicode_queries_match_deterministically() {
        let mut a1 = sample_item("a1", "new_chat", "New Folio", "Create chat");
        a1.trigger = ActionTriggerKind::Palette;
        a1.source = ActionSourceKind::BuiltinCommand;

        let mut a2 = sample_item("a2", "settings", "Settings", "Open settings");
        a2.trigger = ActionTriggerKind::Palette;
        a2.source = ActionSourceKind::BuiltinCommand;

        let mut a3 = sample_item("a3", "ar", "البحث في المحادثة", "بحث");
        a3.trigger = ActionTriggerKind::Palette;
        a3.source = ActionSourceKind::BuiltinCommand;

        let acronym = query_action_stream(&ActionQueryRequest {
            trigger: ActionTriggerKind::Palette,
            query: "nf".to_owned(),
            raw_input: None,
            limit: 10,
            items: vec![a2.clone(), a1.clone()],
        });
        assert_eq!(acronym.items.len(), 1);
        assert_eq!(acronym.items.first().map(|i| i.id.as_str()), Some("a1"));

        let arabic = query_action_stream(&ActionQueryRequest {
            trigger: ActionTriggerKind::Palette,
            query: "المحادثة".to_owned(),
            raw_input: None,
            limit: 10,
            items: vec![a1, a2, a3],
        });
        assert_eq!(arabic.items.len(), 1);
        assert_eq!(arabic.items.first().map(|i| i.id.as_str()), Some("a3"));
    }

    #[test]
    fn unknown_action_enums_round_trip_and_reject_bad_tags()
    -> Result<(), Box<dyn std::error::Error>> {
        let proj = ActionStreamProjection {
            schema_version: ACTION_STREAM_SCHEMA_VERSION,
            route: ActionTriggerRoute {
                trigger: ActionTriggerKind::Unknown,
                prefix: String::new(),
                query: "q".to_owned(),
                replace_start: 0,
                replace_end: 1,
            },
            total_matches: 1,
            items: vec![ActionStreamItem {
                id: "u1".to_owned(),
                source: ActionSourceKind::Unknown,
                command_text: String::new(),
                label: "Unknown".to_owned(),
                description: String::new(),
                section: String::new(),
                badge: String::new(),
                shortcut: String::new(),
                is_key_combo: false,
                icon_key: String::new(),
                score: 0,
            }],
        };
        let encoded = crate::encode_action_stream_projection(&proj)?;
        let decoded = crate::decode_action_stream_projection(&encoded)?;
        assert_eq!(decoded, proj);

        let mut bad_route = crate::encode_action_trigger_route(&proj.route)?;
        if let Some(tag) = bad_route.get_mut(1) {
            *tag = 99;
        }
        assert!(crate::decode_action_trigger_route(&bad_route).is_err());
        Ok(())
    }
}
