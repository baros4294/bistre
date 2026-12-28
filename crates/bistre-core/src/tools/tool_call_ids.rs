//! Tool-call id sanitizing and healing of malformed or duplicate calls (split out of `tools.rs`).

#[cfg(test)]
use crate::context::parsed_history::ParsedHistory;
use crate::replay_policy::{ParsedTurnWireMeta, blake3_short_hash};
use crate::tools::ParsedToolCall;
use bistre_protocol::{NodeRecord, NodeRole};
use serde_json::value::RawValue;
use std::borrow::Cow;
use std::collections::{HashMap, HashSet};

/// Maximum replayed tool-call ID length (default across Responses, Anthropic, Gemini).
pub(crate) const MAX_TOOL_CALL_ID_LEN: usize = 64;
/// Maximum tool-call ID length enforced by `OpenAI` Chat Completions (`/chat/completions`).
pub(crate) const OPENAI_CHAT_MAX_TOOL_CALL_ID_LEN: usize = 40;

/// The ids a history's tool calls and results are sent with. A result pairs with the latest
/// earlier call of its id that is still open; a call or result left unpaired (a deleted or
/// edited branch) is not sent. A paired id that is unique in the history and already
/// `[A-Za-z0-9_-]{1,64}` is sent as stored, so a replay to the model that made it keeps every
/// link to it; any other pair (a reused `call_0` from a provider that sends no ids, or an id
/// stored before sanitizing) gets one new deterministic id for both call and result.
#[derive(Debug, Default)]
pub(crate) struct ToolIdPlan {
    /// `(assistant node index, stored call id)` -> wire id.
    calls: HashMap<(usize, String), String>,
    /// Tool node index -> wire id.
    results: HashMap<usize, String>,
}

impl ToolIdPlan {
    #[cfg(test)]
    #[must_use]
    pub(crate) fn new(history: &[NodeRecord]) -> Self {
        Self::new_with_max_len(history, MAX_TOOL_CALL_ID_LEN)
    }

    /// Builds a paired wire ID plan enforcing `max_len` (e.g. `40` for `OpenAI` Chat Completions).
    /// Any ID exceeding `max_len`, containing unsafe characters, or reused across turns is
    /// deterministically remapped to a collision-free `<= max_len` token for both call and result.
    #[cfg(test)]
    #[must_use]
    pub(crate) fn new_with_max_len(history: &[NodeRecord], max_len: usize) -> Self {
        let parsed = ParsedHistory::from_slice(history);
        Self::with_metas_bounded(parsed.nodes(), parsed.metas(), max_len, 0)
    }

    /// [`Self::new_with_max_len`] reusing pre-parsed `metas` aligned 1:1 with `history`.
    /// When `chain_skip > 0`, tool results at `tool >= chain_skip` answering a server-owned
    /// assistant turn (`asst < chain_skip`) keep their stored `call_id` verbatim.
    #[must_use]
    pub(crate) fn with_metas_bounded(
        history: &[NodeRecord],
        metas: &[ParsedTurnWireMeta],
        max_len: usize,
        chain_skip: usize,
    ) -> Self {
        let cap = max_len.clamp(8, MAX_TOOL_CALL_ID_LEN);
        let mut open: HashMap<String, usize> = HashMap::new();
        let mut pairs: Vec<(usize, String, usize)> = Vec::new();
        for (idx, (node, meta)) in history.iter().zip(metas).enumerate() {
            match node.role {
                NodeRole::Assistant => {
                    for call in &meta.tool_calls {
                        if !call.call_id.is_empty() {
                            open.insert(call.call_id.clone(), idx);
                        }
                    }
                }
                NodeRole::Tool => {
                    if let Some(res) = meta.tool_result.as_ref()
                        && let Some(asst) = open.remove(&res.call_id)
                    {
                        pairs.push((asst, res.call_id.clone(), idx));
                    }
                }
                _ => {}
            }
        }
        let mut uses: HashMap<&str, usize> = HashMap::new();
        for (_, id, _) in &pairs {
            *uses.entry(id.as_str()).or_default() += 1;
        }
        let mut used_wire: HashSet<String> = HashSet::new();
        let mut plan = Self::default();
        for (asst, id, tool) in &pairs {
            if *asst < chain_skip && *tool >= chain_skip {
                used_wire.insert(id.clone());
                plan.results.insert(*tool, id.clone());
                plan.calls.insert((*asst, id.clone()), id.clone());
            }
        }
        for (asst, id, tool) in &pairs {
            if *asst < chain_skip && *tool >= chain_skip {
                continue;
            }
            let candidate = if uses.get(id.as_str()) == Some(&1) && is_wire_safe_len(id, cap) {
                id.clone()
            } else {
                let raw = format!(
                    "call_{}",
                    blake3_short_hash(&format!(
                        "{}:{asst}:{id}",
                        history.get(*asst).map_or("", |n| n.id.as_str())
                    ))
                );
                raw.get(..cap.min(raw.len())).unwrap_or(&raw).to_owned()
            };
            let wire = ensure_unique_with_cap(&candidate, &mut used_wire, cap);
            plan.results.insert(*tool, wire.clone());
            plan.calls.insert((*asst, id.clone()), wire);
        }
        plan
    }

    /// The wire id of the call `call_id` stored on assistant node `node_idx`; `None` when it
    /// has no result and is not sent.
    #[must_use]
    pub(crate) fn call(&self, node_idx: usize, call_id: &str) -> Option<&str> {
        self.calls
            .get(&(node_idx, call_id.to_owned()))
            .map(String::as_str)
    }

    /// The wire id of the result on tool node `node_idx`; `None` when it answers no call.
    #[must_use]
    pub(crate) fn result(&self, node_idx: usize) -> Option<&str> {
        self.results.get(&node_idx).map(String::as_str)
    }
}

fn is_wire_safe_len(id: &str, max_len: usize) -> bool {
    !id.is_empty()
        && id.len() <= max_len
        && id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
}

fn ensure_unique_with_cap(base: &str, used: &mut HashSet<String>, max_len: usize) -> String {
    let mut id = base.to_owned();
    let mut n = 1_usize;
    while !used.insert(id.clone()) {
        n += 1;
        let suffix = format!("_{n}");
        let keep = max_len.saturating_sub(suffix.len()).min(base.len());
        id = format!("{}{suffix}", base.get(..keep).unwrap_or(base));
    }
    id
}

/// `ReplayToolCallIds`: restricts IDs to `[A-Za-z0-9_-]{1,64}` and makes them unique, so a
/// provider never rejects replayed history over a foreign or duplicated call ID.
pub(crate) fn sanitize_tool_call_id<S: std::hash::BuildHasher>(
    raw: &str,
    seen: &mut HashSet<String, S>,
    ordinal: usize,
) -> String {
    let mut id: String = raw
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '_' || *c == '-')
        .take(MAX_TOOL_CALL_ID_LEN)
        .collect();
    if id.is_empty() {
        id = format!("call_{ordinal}");
    }
    let base = id.clone();
    let mut n = 1_usize;
    while !seen.insert(id.clone()) {
        n += 1;
        let suffix = format!("_{n}");
        let keep = MAX_TOOL_CALL_ID_LEN
            .saturating_sub(suffix.len())
            .min(base.len());
        id = format!("{}{suffix}", base.get(..keep).unwrap_or(&base));
    }
    id
}

/// Computes byte ranges covered by `CommonMark` Markdown fenced code blocks (`` ``` `` / `~~~`).
fn fenced_code_byte_ranges(text: &str) -> Vec<(usize, usize)> {
    let mut ranges = Vec::new();
    let mut open: Option<(char, usize, usize)> = None;
    let mut offset = 0_usize;
    for raw_line in text.split_inclusive('\n') {
        let line = raw_line.strip_suffix('\n').unwrap_or(raw_line);
        let line = line.strip_suffix('\r').unwrap_or(line);
        let spaces = line.bytes().take_while(|&b| b == b' ').count();
        if spaces <= 3 {
            let trimmed = line.get(spaces..).unwrap_or("");
            if let Some(first) = trimmed.chars().next().filter(|&c| c == '`' || c == '~') {
                let count = trimmed.chars().take_while(|&c| c == first).count();
                let rest = trimmed.get(count..).unwrap_or("");
                if count >= 3 {
                    match open {
                        None => {
                            if first != '`' || !rest.contains('`') {
                                open = Some((first, count, offset));
                            }
                        }
                        Some((m, mlen, start))
                            if m == first && count >= mlen && rest.trim().is_empty() =>
                        {
                            ranges.push((start, offset.saturating_add(raw_line.len())));
                            open = None;
                        }
                        Some(_) => {}
                    }
                }
            }
        }
        offset = offset.saturating_add(raw_line.len());
    }
    if let Some((_, _, start)) = open {
        ranges.push((start, text.len()));
    }
    ranges
}

fn overlaps_any_range(start: usize, end: usize, ranges: &[(usize, usize)]) -> bool {
    ranges.iter().any(|&(rs, re)| start < re && end > rs)
}

/// Self-healing tool-call parser: recovers XML-leaked `<tool_call>{...}</tool_call>` and
/// `<function_call>{...}</function_call>` calls emitted as plain text by local/open models,
/// skipping Markdown fenced code blocks and deduplicating identical invocations.
#[cfg(test)]
pub(crate) fn sanitize_tool_calls(
    native_calls: Vec<ParsedToolCall>,
    assistant_text: &str,
) -> (Vec<ParsedToolCall>, String) {
    sanitize_tool_calls_filtered(native_calls, assistant_text, None)
}

fn collect_xml_tool_matches<'a>(
    assistant_text: &'a str,
    fenced: &[(usize, usize)],
) -> Vec<(usize, usize, &'a str)> {
    const TAGS: [(&str, &str); 2] = [
        ("<tool_call>", "</tool_call>"),
        ("<function_call>", "</function_call>"),
    ];
    let mut matches = Vec::new();
    let mut cursor = 0_usize;
    while let Some(rel) = assistant_text.get(cursor..).and_then(|s| s.find('<')) {
        let open_start = cursor + rel;
        let Some(rest) = assistant_text.get(open_start..) else {
            break;
        };
        let Some((open_tag, close_tag)) = TAGS.iter().find(|(open, _)| rest.starts_with(open))
        else {
            cursor = open_start + 1;
            continue;
        };
        let inner_start = open_start + open_tag.len();
        let Some(close_rel) = assistant_text
            .get(inner_start..)
            .and_then(|s| s.find(close_tag))
        else {
            cursor = inner_start;
            continue;
        };
        let inner_end = inner_start + close_rel;
        let whole_end = inner_end + close_tag.len();
        let inner = assistant_text
            .get(inner_start..inner_end)
            .map_or("", str::trim_ascii);
        if inner.starts_with('{') && inner.ends_with('}') {
            if !overlaps_any_range(open_start, whole_end, fenced) {
                matches.push((open_start, whole_end, inner));
            }
            cursor = whole_end;
        } else {
            cursor = inner_start;
        }
    }
    matches
}

#[derive(serde::Deserialize)]
struct XmlToolCallWire<'a> {
    #[serde(borrow)]
    name: Cow<'a, str>,
    #[serde(default, borrow)]
    arguments: Option<&'a RawValue>,
}

fn splice_removed_ranges(text: &str, remove_ranges: &[(usize, usize)]) -> String {
    let mut cleaned = String::with_capacity(text.len());
    let mut cursor = 0_usize;
    for &(start, end) in remove_ranges {
        if start >= cursor
            && let Some(seg) = text.get(cursor..start)
        {
            cleaned.push_str(seg);
        }
        cursor = cursor.max(end);
    }
    if let Some(tail) = text.get(cursor..) {
        cleaned.push_str(tail);
    }
    cleaned.trim().to_owned()
}

/// Like [`sanitize_tool_calls`], additionally requiring extracted tool names to match an
/// exact declared tool name when `allowed_tool_names` is `Some`.
pub(crate) fn sanitize_tool_calls_filtered(
    native_calls: Vec<ParsedToolCall>,
    assistant_text: &str,
    allowed_tool_names: Option<&HashSet<String>>,
) -> (Vec<ParsedToolCall>, String) {
    let mut out = Vec::new();
    let mut seen: HashSet<(String, String)> = HashSet::new();
    let mut seen_ids: HashSet<String> = HashSet::new();

    for mut call in native_calls {
        let sig = (call.name.clone(), call.arguments.to_string());
        if seen.insert(sig) {
            call.id = sanitize_tool_call_id(&call.id, &mut seen_ids, out.len() + 1);
            out.push(call);
        }
    }

    let fenced = fenced_code_byte_ranges(assistant_text);
    let matches = collect_xml_tool_matches(assistant_text, &fenced);
    let mut healed_idx: u32 = 0;
    let mut remove_ranges: Vec<(usize, usize)> = Vec::new();
    for (start, end, json_slice) in matches {
        let Ok(wire) = serde_json::from_str::<XmlToolCallWire<'_>>(json_slice) else {
            continue;
        };
        let name = wire.name.as_ref();
        if name.is_empty() {
            continue;
        }
        if allowed_tool_names.is_some_and(|allowed| !allowed.contains(name)) {
            continue;
        }
        let args = match wire.arguments {
            Some(raw) => match bistre_protocol::to_json_value(&raw) {
                Ok(val) => val,
                Err(_) => continue,
            },
            None => serde_json::Value::Object(serde_json::Map::new()),
        };
        remove_ranges.push((start, end));
        let sig = (name.to_owned(), args.to_string());
        if seen.insert(sig) {
            healed_idx = healed_idx.saturating_add(1);
            out.push(ParsedToolCall {
                id: sanitize_tool_call_id(
                    &format!("healed_call_{healed_idx}"),
                    &mut seen_ids,
                    out.len() + 1,
                ),
                name: name.to_owned(),
                arguments: args,
                healed_from_text: true,
            });
        }
    }

    let cleaned = if remove_ranges.is_empty() {
        assistant_text.to_owned()
    } else {
        splice_removed_ranges(assistant_text, &remove_ranges)
    };
    (out, cleaned)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn xml_tag_scanner_handles_multiline_mixed_unclosed_and_non_json_tags() {
        let raw = concat!(
            "Intro\n",
            "<tool_call>not json</tool_call>\n",
            "<tool_call>\n  {\"name\":\"read\",\"arguments\":{\"path\":\"a.rs\"}}\n</tool_call>\n",
            "<tool_call>{\"name\":\"unclosed\"}\n",
            "<function_call>\t{\"name\":\"write\",\"arguments\":{\"path\":\"b.rs\"}}\t</function_call>\n",
            "Outro"
        );
        let (calls, cleaned) = sanitize_tool_calls(Vec::new(), raw);
        assert_eq!(calls.len(), 2);
        assert_eq!(calls.first().map(|c| c.name.as_str()), Some("read"));
        assert_eq!(
            calls.first().map(|c| &c.arguments),
            Some(&json!({"path": "a.rs"}))
        );
        assert_eq!(calls.get(1).map(|c| c.name.as_str()), Some("write"));
        assert_eq!(
            calls.get(1).map(|c| &c.arguments),
            Some(&json!({"path": "b.rs"}))
        );
        assert!(cleaned.contains("Intro"));
        assert!(cleaned.contains("not json"));
        assert!(cleaned.contains("Outro"));
        assert!(!cleaned.contains("a.rs"));
        assert!(!cleaned.contains("b.rs"));
    }

    #[test]
    fn sanitize_tool_calls_filtered_rejects_unallowed_and_defaults_missing_arguments() {
        let allowed: HashSet<String> = ["read", "list"].into_iter().map(str::to_owned).collect();
        let raw = concat!(
            "Before\n",
            "<tool_call>{\"name\":\"shell\",\"arguments\":{\"cmd\":\"rm -rf /\",\"nested\":[1,2,3]}}</tool_call>\n",
            "<tool_call>{\"name\":\"read\",\"arguments\":{\"path\":\"src/lib.rs\"}}</tool_call>\n",
            "<tool_call>{\"name\":\"list\"}</tool_call>\n",
            "<tool_call>{\"name\":\"\",\"arguments\":{}}</tool_call>\n",
            "After"
        );
        let native = vec![ParsedToolCall {
            id: "call_native".to_owned(),
            name: "read".to_owned(),
            arguments: json!({"path": "src/lib.rs"}),
            healed_from_text: false,
        }];
        let (calls, cleaned) = sanitize_tool_calls_filtered(native, raw, Some(&allowed));
        assert_eq!(calls.len(), 2);
        assert_eq!(calls.first().map(|c| c.name.as_str()), Some("read"));
        assert_eq!(calls.first().map(|c| c.healed_from_text), Some(false));
        assert_eq!(calls.get(1).map(|c| c.name.as_str()), Some("list"));
        assert_eq!(calls.get(1).map(|c| &c.arguments), Some(&json!({})));
        assert_eq!(calls.get(1).map(|c| c.healed_from_text), Some(true));
        assert!(cleaned.contains("shell"));
        assert!(cleaned.contains("Before"));
        assert!(cleaned.contains("After"));
        assert!(!cleaned.contains("src/lib.rs"));
    }
}
