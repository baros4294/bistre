//! Unified pure-Rust action stream index, trigger-prefix router, and fuzzy ranker
//! shared by `@` mentions, `/` slash commands, and the Command Palette.
//!
//! Zero I/O dependencies: callers supply candidate [`ActionItemInput`] records and
//! raw input or explicit trigger + query, and receive a deterministically ranked
//! [`ActionStreamProjection`].

mod scoring;
#[cfg(test)]
mod tests;

use scoring::score_action_item;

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
    !ch.is_whitespace() && !ch.is_control()
}

fn utf16_len(s: &str) -> usize {
    s.chars().map(char::len_utf16).sum()
}

/// Maps an optional UTF-16 code-unit caret offset to a valid UTF-8 byte boundary and its
/// exact UTF-16 offset without splitting a surrogate pair. Out-of-range offsets clamp to end.
fn clamp_utf16_cursor(s: &str, cursor_utf16: Option<usize>) -> (usize, usize) {
    let total_utf16 = utf16_len(s);
    let Some(target) = cursor_utf16 else {
        return (s.len(), total_utf16);
    };
    if target >= total_utf16 {
        return (s.len(), total_utf16);
    }
    let mut utf16_pos = 0usize;
    for (byte_idx, ch) in s.char_indices() {
        let ch_utf16 = ch.len_utf16();
        if target <= utf16_pos || target < utf16_pos + ch_utf16 {
            return (byte_idx, utf16_pos);
        }
        utf16_pos += ch_utf16;
    }
    (s.len(), total_utf16)
}

/// Parses composer or palette text up to `cursor_utf16` into a canonical [`ActionTriggerRoute`].
///
/// Rules:
/// - Leading `/` (ignoring leading whitespace) with no spaces before the caret routes to
///   [`ActionTriggerKind::Slash`].
/// - A `@token` before the caret preceded by start-of-string or whitespace routes to
///   [`ActionTriggerKind::Mention`].
/// - Otherwise routes to [`ActionTriggerKind::Palette`] with the trimmed query.
/// - `replace_start` and `replace_end` are UTF-16 code-unit offsets into `raw_input`.
#[must_use]
pub fn parse_action_trigger(raw_input: &str, cursor_utf16: Option<usize>) -> ActionTriggerRoute {
    let (prefix_byte_end, prefix_utf16_end) = clamp_utf16_cursor(raw_input, cursor_utf16);
    let prefix = raw_input.get(..prefix_byte_end).unwrap_or(raw_input);

    let trimmed_start = prefix.trim_start();
    let leading_ws_bytes = prefix.len().saturating_sub(trimmed_start.len());
    if let Some(after_slash) = trimmed_start.strip_prefix('/')
        && !after_slash.contains(char::is_whitespace)
    {
        let leading_ws_utf16 = prefix.get(..leading_ws_bytes).map_or(0, utf16_len);
        return ActionTriggerRoute {
            trigger: ActionTriggerKind::Slash,
            prefix: "/".to_owned(),
            query: after_slash.to_owned(),
            replace_start: leading_ws_utf16,
            replace_end: prefix_utf16_end,
        };
    }

    if let Some(at_pos) = prefix.rfind('@')
        && let Some((before, with_at)) = prefix.split_at_checked(at_pos)
        && let Some(after) = with_at.strip_prefix('@')
    {
        let preceded_ok = before.chars().next_back().is_none_or(char::is_whitespace);
        if preceded_ok && after.chars().all(is_mention_char) {
            return ActionTriggerRoute {
                trigger: ActionTriggerKind::Mention,
                prefix: "@".to_owned(),
                query: after.to_owned(),
                replace_start: utf16_len(before),
                replace_end: prefix_utf16_end,
            };
        }
    }

    let trimmed = prefix.trim();
    ActionTriggerRoute {
        trigger: ActionTriggerKind::Palette,
        prefix: String::new(),
        query: trimmed.to_owned(),
        replace_start: 0,
        replace_end: prefix_utf16_end,
    }
}

/// Queries, filters, and ranks candidate actions using a single deterministic Rust fuzzy scorer.
#[must_use]
pub fn query_action_stream(req: &ActionQueryRequest) -> ActionStreamProjection {
    let route = match req.raw_input.as_deref() {
        Some(raw) => parse_action_trigger(raw, None),
        None => ActionTriggerRoute {
            trigger: req.trigger,
            prefix: req.trigger.prefix().to_owned(),
            query: req.query.trim().to_owned(),
            replace_start: 0,
            replace_end: utf16_len(&req.query),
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
