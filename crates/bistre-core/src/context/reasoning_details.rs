//! `OpenRouter` `reasoning_details` on Chat Completions: the reasoning entries a model streams,
//! kept as raw JSON (every field, no fixed list of `type` or `format` values) and sent back
//! unmodified and in order on assistant tool-call turns, as the `OpenRouter` reasoning tokens
//! guide requires. A different target model gets only the entries that carry no encrypted or
//! signed payload, which it could not verify.

use std::borrow::Cow;
use std::collections::{BTreeMap, HashMap};

use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;

use crate::replay_policy::{
    ParsedTurnWireMeta, RawJsonValue, ReasoningBlock, ReplayContext, can_replay_opaque_reasoning,
};

/// The `type` of an encrypted entry: never merged with another fragment, never readable.
const ENCRYPTED_TYPE: &str = "reasoning.encrypted";
/// What `OpenRouter` may stream in place of encrypted reasoning; never shown as thinking.
const REDACTED_PLACEHOLDER: &str = "[REDACTED]";
/// String fields a streamed entry spreads over fragments of the same `index`.
const APPENDED_FIELDS: [&str; 3] = ["text", "summary", "signature"];
/// Most entries kept for one reply; later ones are dropped and logged.
const MAX_ENTRIES_PER_REPLY: usize = 256;

struct BorrowedStr<'de>(Cow<'de, str>);

impl<'de> Deserialize<'de> for BorrowedStr<'de> {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct StrVisitor;
        impl<'de> serde::de::Visitor<'de> for StrVisitor {
            type Value = BorrowedStr<'de>;
            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a JSON string")
            }
            fn visit_borrowed_str<E>(self, v: &'de str) -> Result<Self::Value, E> {
                Ok(BorrowedStr(Cow::Borrowed(v)))
            }
            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
                Ok(BorrowedStr(Cow::Owned(v.to_owned())))
            }
            fn visit_string<E>(self, v: String) -> Result<Self::Value, E> {
                Ok(BorrowedStr(Cow::Owned(v)))
            }
        }
        deserializer.deserialize_str(StrVisitor)
    }
}

pub(crate) struct RawObjectPairs<'de>(pub(crate) Vec<(Cow<'de, str>, &'de RawValue)>);

impl<'de> Deserialize<'de> for RawObjectPairs<'de> {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct MapVisitor;
        impl<'de> serde::de::Visitor<'de> for MapVisitor {
            type Value = RawObjectPairs<'de>;
            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a JSON object")
            }
            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                let mut pairs = Vec::with_capacity(map.size_hint().unwrap_or(4));
                while let Some((BorrowedStr(k), v)) =
                    map.next_entry::<BorrowedStr<'de>, &'de RawValue>()?
                {
                    pairs.push((k, v));
                }
                Ok(RawObjectPairs(pairs))
            }
        }
        deserializer.deserialize_map(MapVisitor)
    }
}

#[derive(Debug)]
enum DetailField {
    Null,
    Str(String),
    Raw(Box<RawValue>),
}

impl DetailField {
    fn from_raw(raw: &RawValue) -> Self {
        let s = raw.get().trim();
        if s == "null" {
            return Self::Null;
        }
        if let Some(decoded) = decode_raw_str(raw) {
            return Self::Str(decoded.into_owned());
        }
        Self::Raw(raw.to_owned())
    }

    fn as_str(&self) -> Option<&str> {
        match self {
            Self::Str(s) => Some(s.as_str()),
            Self::Null | Self::Raw(_) => None,
        }
    }

    fn matches_raw(&self, raw: &RawValue) -> bool {
        let s = raw.get().trim();
        match self {
            Self::Null => s == "null",
            Self::Str(cur) => decode_raw_str(raw).is_some_and(|d| d.as_ref() == cur.as_str()),
            Self::Raw(cur) => cur.get().trim() == s,
        }
    }
}

impl Serialize for DetailField {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Self::Null => serializer.serialize_unit(),
            Self::Str(s) => serializer.serialize_str(s),
            Self::Raw(r) => r.serialize(serializer),
        }
    }
}

fn decode_raw_str(raw: &RawValue) -> Option<Cow<'_, str>> {
    let s = raw.get().trim();
    if !s.starts_with('"') {
        return None;
    }
    crate::ok_opt(serde_json::from_str::<BorrowedStr<'_>>(s)).map(|b| b.0)
}

fn find_field<'a>(pairs: &'a [(Cow<'a, str>, &'a RawValue)], name: &str) -> Option<&'a RawValue> {
    pairs
        .iter()
        .rev()
        .find_map(|(k, v)| (k.as_ref() == name).then_some(*v))
}

/// Builds a reply's entries from streamed fragments. Fragments of one `index` and `type` join
/// into one entry (their text, summary, and signature concatenate); an encrypted entry, a
/// changed `type` or `id`, or a fragment without `index` starts a new entry.
#[derive(Debug, Default)]
pub(crate) struct DetailsAssembler {
    entries: Vec<BTreeMap<String, DetailField>>,
    /// `index` -> position in `entries` of the entry that index is still building.
    open: HashMap<u64, usize>,
    dropped: usize,
}

impl DetailsAssembler {
    /// Parses one raw JSON `reasoning_details` fragment without building a `Value` DOM,
    /// extracts readable thinking text into `readable_out` when requested, and merges or
    /// appends the entry into the reply buffer.
    pub(crate) fn push_raw(&mut self, raw: &RawValue, readable_out: Option<&mut String>) {
        let Ok(RawObjectPairs(pairs)) = serde_json::from_str::<RawObjectPairs<'_>>(raw.get())
        else {
            return;
        };
        let frag_kind = find_field(&pairs, "type").and_then(decode_raw_str);
        if let Some(out) = readable_out
            && frag_kind.as_deref() != Some(ENCRYPTED_TYPE)
        {
            for key in ["text", "summary"] {
                if let Some(t) = find_field(&pairs, key).and_then(decode_raw_str)
                    && !is_placeholder(&t)
                {
                    out.push_str(&t);
                }
            }
        }
        let index = find_field(&pairs, "index")
            .and_then(|v| crate::ok_opt(serde_json::from_str::<u64>(v.get().trim())));
        let frag_id = find_field(&pairs, "id");
        if let Some(pos) = index.and_then(|i| self.open.get(&i).copied())
            && let Some(entry) = self.entries.get_mut(pos)
            && joins(entry, frag_kind.as_deref(), frag_id)
        {
            merge_pairs(entry, &pairs);
            return;
        }
        if self.entries.len() >= MAX_ENTRIES_PER_REPLY {
            self.dropped = self.dropped.saturating_add(1);
            return;
        }
        let mut entry = BTreeMap::new();
        for (k, v) in pairs {
            entry.insert(k.into_owned(), DetailField::from_raw(v));
        }
        self.entries.push(entry);
        if let Some(i) = index {
            self.open.insert(i, self.entries.len() - 1);
        }
    }

    /// The finished entries, in the order they started.
    pub(crate) fn finish(self) -> Vec<RawJsonValue> {
        if self.dropped > 0 {
            tracing::warn!(
                dropped = self.dropped,
                kept = MAX_ENTRIES_PER_REPLY,
                "reasoning_details entries over the per-reply cap were dropped"
            );
        }
        self.entries
            .into_iter()
            .filter_map(|entry| {
                crate::ok_opt(serde_json::value::to_raw_value(&entry)).map(RawJsonValue::from_boxed)
            })
            .collect()
    }
}

fn joins(
    entry: &BTreeMap<String, DetailField>,
    frag_kind: Option<&str>,
    frag_id: Option<&RawValue>,
) -> bool {
    let kind = entry.get("type").and_then(DetailField::as_str);
    let same_kind = frag_kind.is_none_or(|t| Some(t) == kind);
    let same_id = match (entry.get("id"), frag_id) {
        (Some(a), Some(b)) if !matches!(a, DetailField::Null) && b.get().trim() != "null" => {
            a.matches_raw(b)
        }
        _ => true,
    };
    same_kind && same_id && kind != Some(ENCRYPTED_TYPE)
}

fn merge_pairs(entry: &mut BTreeMap<String, DetailField>, pairs: &[(Cow<'_, str>, &RawValue)]) {
    for (key, raw_val) in pairs {
        match entry.get_mut(key.as_ref()) {
            Some(DetailField::Str(cur)) if APPENDED_FIELDS.contains(&key.as_ref()) => {
                if let Some(more) = decode_raw_str(raw_val) {
                    cur.push_str(&more);
                }
            }
            None | Some(DetailField::Null) => {
                entry.insert(key.as_ref().to_owned(), DetailField::from_raw(raw_val));
            }
            // The first value of `id`, `format`, and other fields stands.
            _ => {}
        }
    }
}

/// Whether a reasoning string is only `OpenRouter`'s stand-in for hidden reasoning.
pub(crate) fn is_placeholder(text: &str) -> bool {
    text.trim() == REDACTED_PLACEHOLDER
}

/// An entry another model can take: neither encrypted nor signed.
fn portable(entry: &RawJsonValue) -> bool {
    let Ok(RawObjectPairs(pairs)) = serde_json::from_str::<RawObjectPairs<'_>>(entry.get()) else {
        return false;
    };
    let encrypted = find_field(&pairs, "type")
        .and_then(decode_raw_str)
        .as_deref()
        == Some(ENCRYPTED_TYPE);
    let signed = find_field(&pairs, "signature")
        .is_some_and(|s| s.get().trim() != "null" && decode_raw_str(s).as_deref() != Some(""));
    !encrypted && !signed
}

/// The entries to send back with a stored assistant tool-call turn: all of them, unmodified and
/// in order, to the model (and unchanged prefix) that made them; to any other target only the
/// portable ones. `made_before_compaction` marks a turn whose prefix a compaction rewrote.
pub(crate) fn replay_for_target<'a>(
    meta: &'a ParsedTurnWireMeta,
    target: &ReplayContext,
    made_before_compaction: bool,
) -> Vec<&'a RawJsonValue> {
    let same_origin =
        can_replay_opaque_reasoning(meta.origin.as_ref(), target, made_before_compaction);
    meta.reasoning_blocks
        .iter()
        .filter_map(|b| match b {
            ReasoningBlock::OpenRouterDetails { details } => Some(details),
            _ => None,
        })
        .flatten()
        .filter(|d| same_origin || portable(d))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::replay_policy::{TurnOriginMeta, blake3_short_hash};
    use bistre_protocol::ProviderDialect;

    fn assemble(fragments: &[&str]) -> (Vec<RawJsonValue>, String) {
        let mut asm = DetailsAssembler::default();
        let mut readable = String::new();
        for f in fragments {
            if let Ok(raw_val) = RawValue::from_string((*f).to_owned()) {
                asm.push_raw(&raw_val, Some(&mut readable));
            }
        }
        (asm.finish(), readable)
    }

    #[test]
    fn fragments_join_by_index_and_keep_every_raw_field() -> Result<(), serde_json::Error> {
        let (out, readable) = assemble(&[
            r#"{"type":"reasoning.text","index":0,"format":"anthropic-claude-v1","text":"Let me "}"#,
            r#"{"type":"reasoning.text","index":0,"text":"check."}"#,
            r#"{"type":"reasoning.text","index":0,"signature":"sig-a","extra":{"k":1}}"#,
        ]);
        assert_eq!(readable, "Let me check.");
        assert_eq!(
            out,
            [RawJsonValue::from_raw_str(
                r#"{"extra":{"k":1},"format":"anthropic-claude-v1","index":0,"signature":"sig-a","text":"Let me check.","type":"reasoning.text"}"#,
            )?]
        );
        Ok(())
    }

    #[test]
    fn distinct_encrypted_blocks_are_never_merged() {
        let (out, _) = assemble(&[
            r#"{"type":"reasoning.encrypted","index":0,"id":"tool_1","data":"AAA"}"#,
            r#"{"type":"reasoning.encrypted","index":0,"id":"tool_2","data":"BBB"}"#,
            r#"{"type":"reasoning.encrypted","index":0,"data":"CCC"}"#,
            r#"{"type":"reasoning.summary","index":0,"summary":"x"}"#,
            r#"{"type":"reasoning.text","text":"no index"}"#,
            r#"{"type":"reasoning.text","text":"no index either"}"#,
        ]);
        let data: Vec<Option<String>> = out
            .iter()
            .map(|e| {
                crate::ok_opt(serde_json::from_str::<RawObjectPairs<'_>>(e.get())).and_then(
                    |RawObjectPairs(pairs)| {
                        find_field(&pairs, "data")
                            .and_then(decode_raw_str)
                            .map(Cow::into_owned)
                    },
                )
            })
            .collect();
        assert_eq!(
            data.get(..3),
            Some(
                &[
                    Some("AAA".to_owned()),
                    Some("BBB".to_owned()),
                    Some("CCC".to_owned())
                ][..]
            )
        );
        assert_eq!(out.len(), 6, "{out:?}");
    }

    #[test]
    fn readable_text_skips_encrypted_and_placeholder_entries() {
        let (_, readable) = assemble(&[
            r#"{"type":"reasoning.text","text":"Plan."}"#,
            r#"{"type":"reasoning.encrypted","data":"opaque"}"#,
            r#"{"type":"reasoning.text","text":"[REDACTED]"}"#,
            r#"{"type":"reasoning.summary","summary":" Done."}"#,
        ]);
        assert_eq!(readable, "Plan. Done.");
        assert!(is_placeholder(" [REDACTED] "));
    }

    #[test]
    fn push_raw_ignores_non_objects_handles_escapes_and_replaces_null_on_merge()
    -> Result<(), serde_json::Error> {
        let (out, readable) = assemble(&[
            "null",
            "42",
            r#"["ignored"]"#,
            r#"{"type":"reasoning.text","index":0,"id":null,"text":"line1\n","signature":null}"#,
            r#"{"type":"reasoning.text","index":0,"id":"id_1","text":"\"quoted\"","signature":"sig-1"}"#,
        ]);
        assert_eq!(readable, "line1\n\"quoted\"");
        assert_eq!(
            out,
            [RawJsonValue::from_raw_str(
                r#"{"id":"id_1","index":0,"signature":"sig-1","text":"line1\n\"quoted\"","type":"reasoning.text"}"#,
            )?]
        );
        Ok(())
    }

    #[test]
    fn replay_is_whole_for_the_origin_and_portable_only_after_a_switch()
    -> Result<(), serde_json::Error> {
        let details = vec![
            RawJsonValue::from_raw_str(r#"{"type":"reasoning.text","text":"a","signature":"s"}"#)?,
            RawJsonValue::from_raw_str(r#"{"type":"reasoning.summary","summary":"b"}"#)?,
            RawJsonValue::from_raw_str(r#"{"type":"reasoning.encrypted","data":"c"}"#)?,
            RawJsonValue::from_raw_str(r#"{"type":"reasoning.text","text":"d","signature":null}"#)?,
            RawJsonValue::from_raw_str(r#"{"type":"reasoning.text","text":"e","signature":""}"#)?,
        ];
        let meta = ParsedTurnWireMeta {
            origin: Some(TurnOriginMeta {
                dialect: ProviderDialect::CustomOpenAi,
                provider_id: "openrouter".to_owned(),
                model_id: "vendor/m1".to_owned(),
                system_hash: blake3_short_hash("sys"),
                tools_hash: blake3_short_hash("tools"),
            }),
            reasoning_blocks: vec![ReasoningBlock::OpenRouterDetails {
                details: details.clone(),
            }],
            ..ParsedTurnWireMeta::default()
        };
        let ctx = |model: &str| {
            ReplayContext::new(
                ProviderDialect::CustomOpenAi,
                "openrouter",
                model,
                "sys",
                "tools",
                Some("t"),
            )
        };
        let same = replay_for_target(&meta, &ctx("vendor/m1"), false);
        let expected_refs: Vec<&RawJsonValue> = details.iter().collect();
        assert_eq!(same, expected_refs);
        if let Some(ReasoningBlock::OpenRouterDetails { details: stored }) =
            meta.reasoning_blocks.first()
        {
            for (replayed, orig) in same.iter().zip(stored.iter()) {
                assert!(std::ptr::eq(*replayed, orig));
            }
        }
        let switched = replay_for_target(&meta, &ctx("vendor/m2"), false);
        let expected_switched = [
            RawJsonValue::from_raw_str(r#"{"type":"reasoning.summary","summary":"b"}"#)?,
            RawJsonValue::from_raw_str(r#"{"type":"reasoning.text","text":"d","signature":null}"#)?,
            RawJsonValue::from_raw_str(r#"{"type":"reasoning.text","text":"e","signature":""}"#)?,
        ];
        assert_eq!(
            switched,
            expected_switched.iter().collect::<Vec<&RawJsonValue>>()
        );
        let compacted = replay_for_target(&meta, &ctx("vendor/m1"), true);
        assert_eq!(
            compacted, switched,
            "a rewritten prefix strips signed entries"
        );
        Ok(())
    }
}
