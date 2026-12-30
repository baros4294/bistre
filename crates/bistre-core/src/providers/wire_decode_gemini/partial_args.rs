//! `JSONPath` parsing, slot descent, and partial argument patching for Gemini tool calls.

use bistre_protocol::ThinDeserialize;
use std::borrow::Cow;

use serde::Deserialize;
use serde::de::IgnoredAny;
use serde_json::Value;
use serde_json::value::RawValue;

use super::super::wire_stream::GeminiPartialCallAcc;

const MAX_GEMINI_PARTIAL_PATH_STEPS: usize = 32;
const MAX_GEMINI_PARTIAL_ARRAY_INDEX: usize = 256;

enum JsonPathStep<'a> {
    Key(&'a str),
    Index(usize),
}

enum PartialLeafValue<'a> {
    Str(&'a str),
    Number(serde_json::Number),
    Bool(bool),
    Null,
}

enum GeminiPartialArgsWire<'a> {
    Entries(Vec<GeminiPartialEntryWire<'a>>),
    Map(serde_json::Map<String, Value>),
}

impl<'de: 'a, 'a> Deserialize<'de> for GeminiPartialArgsWire<'a> {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct PartialArgsVisitor;
        impl<'de> serde::de::Visitor<'de> for PartialArgsVisitor {
            type Value = GeminiPartialArgsWire<'de>;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a JSON array of partial argument entries or a JSON object")
            }

            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                let mut entries = Vec::new();
                while let Some(entry) = seq.next_element::<GeminiPartialEntryWire<'de>>()? {
                    entries.push(entry);
                }
                Ok(GeminiPartialArgsWire::Entries(entries))
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                let mut out = serde_json::Map::new();
                while let Some((k, v)) = map.next_entry::<String, Value>()? {
                    out.insert(k, v);
                }
                Ok(GeminiPartialArgsWire::Map(out))
            }
        }
        deserializer.deserialize_any(PartialArgsVisitor)
    }
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct GeminiPartialEntryWire<'a> {
    #[thin_serde(rename = "jsonPath", alias = "json_path", borrow)]
    json_path: Option<Cow<'a, str>>,
    #[thin_serde(rename = "stringValue", alias = "string_value", borrow)]
    string_value: Option<Cow<'a, str>>,
    #[thin_serde(rename = "numberValue", alias = "number_value")]
    number_value: Option<serde_json::Number>,
    #[thin_serde(rename = "boolValue", alias = "bool_value")]
    bool_value: Option<bool>,
    #[thin_serde(
        rename = "nullValue",
        alias = "null_value",
        deserialize_with = "deserialize_present"
    )]
    null_value: bool,
}

fn deserialize_present<'de, D: serde::Deserializer<'de>>(d: D) -> Result<bool, D::Error> {
    IgnoredAny::deserialize(d).map(|_| true)
}

fn parse_bracket_index(after_open: &str) -> Option<(usize, &str)> {
    let (idx_raw, after) = after_open.split_once(']')?;
    let idx = crate::ok_opt(idx_raw.trim().parse::<usize>())?;
    (idx < MAX_GEMINI_PARTIAL_ARRAY_INDEX).then_some((idx, after.trim()))
}

fn parse_gemini_json_path(raw: &str) -> Option<Vec<JsonPathStep<'_>>> {
    let trimmed = raw
        .trim()
        .strip_prefix('$')
        .unwrap_or_else(|| raw.trim())
        .trim_start_matches('.');
    if trimmed.is_empty() {
        return None;
    }
    let mut steps = Vec::new();
    for seg in trimmed.split('.') {
        let mut rest = seg.trim();
        if rest.is_empty() {
            continue;
        }
        if !rest.starts_with('[') {
            if let Some((head, tail)) = rest.split_once('[') {
                let key = head.trim();
                if !key.is_empty() {
                    steps.push(JsonPathStep::Key(key));
                }
                let (idx, after) = parse_bracket_index(tail)?;
                steps.push(JsonPathStep::Index(idx));
                rest = after;
            } else {
                steps.push(JsonPathStep::Key(rest));
                continue;
            }
        }
        while let Some(after_open) = rest.strip_prefix('[') {
            let (idx, after) = parse_bracket_index(after_open)?;
            steps.push(JsonPathStep::Index(idx));
            rest = after;
        }
        if !rest.is_empty() || steps.len() > MAX_GEMINI_PARTIAL_PATH_STEPS {
            return None;
        }
    }
    if steps.is_empty()
        || steps.len() > MAX_GEMINI_PARTIAL_PATH_STEPS
        || !matches!(steps.first(), Some(JsonPathStep::Key(_)))
    {
        return None;
    }
    Some(steps)
}

fn descend_partial_slot<'a>(cur: &'a mut Value, step: &JsonPathStep<'_>) -> Option<&'a mut Value> {
    match step {
        JsonPathStep::Key(k) => {
            if !cur.is_object() {
                *cur = Value::Object(serde_json::Map::new());
            }
            Some(
                cur.as_object_mut()?
                    .entry((*k).to_owned())
                    .or_insert(Value::Null),
            )
        }
        JsonPathStep::Index(idx) => {
            if !cur.is_array() {
                *cur = Value::Array(Vec::new());
            }
            let arr = cur.as_array_mut()?;
            if arr.len() <= *idx {
                arr.resize(*idx + 1, Value::Null);
            }
            arr.get_mut(*idx)
        }
    }
}

fn apply_gemini_partial_entry_wire(
    obj: &mut serde_json::Map<String, Value>,
    entry: GeminiPartialEntryWire<'_>,
) {
    let leaf = if let Some(s) = entry.string_value.as_deref() {
        PartialLeafValue::Str(s)
    } else if let Some(n) = entry.number_value {
        PartialLeafValue::Number(n)
    } else if let Some(b) = entry.bool_value {
        PartialLeafValue::Bool(b)
    } else if entry.null_value {
        PartialLeafValue::Null
    } else {
        return;
    };
    let raw = entry.json_path.as_deref().unwrap_or("");
    let Some(steps) = parse_gemini_json_path(raw) else {
        return;
    };
    let Some((JsonPathStep::Key(root_key), rest)) = steps.split_first() else {
        return;
    };
    let mut slot = obj.entry((*root_key).to_owned()).or_insert(Value::Null);
    for step in rest {
        let Some(next) = descend_partial_slot(slot, step) else {
            return;
        };
        slot = next;
    }
    match leaf {
        PartialLeafValue::Str(s) => {
            if let Value::String(existing) = slot {
                existing.push_str(s);
            } else {
                *slot = Value::String(s.to_owned());
            }
        }
        PartialLeafValue::Number(n) => *slot = Value::Number(n),
        PartialLeafValue::Bool(b) => *slot = Value::Bool(b),
        PartialLeafValue::Null => *slot = Value::Null,
    }
}

#[cfg(test)]
pub(crate) fn apply_gemini_partial_entry(obj: &mut serde_json::Map<String, Value>, entry: &Value) {
    let raw = entry.to_string();
    if let Ok(wire) = serde_json::from_str::<GeminiPartialEntryWire<'_>>(&raw) {
        apply_gemini_partial_entry_wire(obj, wire);
    }
}

pub(super) fn merge_gemini_partial_args(
    acc: &mut GeminiPartialCallAcc,
    partial_args_raw: &RawValue,
) {
    let Ok(partial_args) =
        serde_json::from_str::<GeminiPartialArgsWire<'_>>(partial_args_raw.get())
    else {
        return;
    };
    if let Some(raw) = acc.raw_arguments.take()
        && let Ok(GeminiPartialArgsWire::Map(seed)) =
            serde_json::from_str::<GeminiPartialArgsWire<'_>>(&raw)
    {
        acc.args_map = seed;
    }
    match partial_args {
        GeminiPartialArgsWire::Entries(items) => {
            for entry in items {
                apply_gemini_partial_entry_wire(&mut acc.args_map, entry);
            }
        }
        GeminiPartialArgsWire::Map(map) => {
            for (k, v) in map {
                acc.args_map.insert(k, v);
            }
        }
    }
}
