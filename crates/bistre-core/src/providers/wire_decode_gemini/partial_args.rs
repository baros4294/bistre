//! `JSONPath` parsing, slot descent, and partial argument patching for Gemini tool calls.

use serde_json::Value;
use serde_json::value::RawValue;

const MAX_GEMINI_PARTIAL_PATH_STEPS: usize = 32;
const MAX_GEMINI_PARTIAL_ARRAY_INDEX: usize = 256;

enum JsonPathStep<'a> {
    Key(&'a str),
    Index(usize),
}

enum PartialLeafValue<'a> {
    Str(&'a str),
    Val(&'a Value),
    Null,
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

pub(crate) fn apply_gemini_partial_entry(obj: &mut serde_json::Map<String, Value>, entry: &Value) {
    let field = |a, b| entry.get(a).or_else(|| entry.get(b));
    let leaf = if let Some(s) = field("stringValue", "string_value").and_then(Value::as_str) {
        PartialLeafValue::Str(s)
    } else if let Some(v) =
        field("numberValue", "number_value").or_else(|| field("boolValue", "bool_value"))
    {
        PartialLeafValue::Val(v)
    } else if field("nullValue", "null_value").is_some() {
        PartialLeafValue::Null
    } else {
        return;
    };
    let raw = field("jsonPath", "json_path")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or("");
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
            let prev = slot.as_str().unwrap_or("");
            *slot = Value::String(format!("{prev}{s}"));
        }
        PartialLeafValue::Val(v) => *slot = v.clone(),
        PartialLeafValue::Null => *slot = Value::Null,
    }
}

pub(super) fn merge_gemini_partial_args(target: &mut String, partial_args_raw: &RawValue) {
    let Ok(partial_args) = serde_json::from_str::<Value>(partial_args_raw.get()) else {
        return;
    };
    let mut obj = crate::ok_opt(serde_json::from_str::<serde_json::Map<String, Value>>(
        target,
    ))
    .unwrap_or_default();
    if let Some(items) = partial_args.as_array() {
        for entry in items {
            apply_gemini_partial_entry(&mut obj, entry);
        }
    } else if let Some(map) = partial_args.as_object() {
        for (k, v) in map {
            obj.insert(k.clone(), v.clone());
        }
    }
    *target = Value::Object(obj).to_string();
}
