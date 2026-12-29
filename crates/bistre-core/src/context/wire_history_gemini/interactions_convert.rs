//! Google Gemini Interactions API `step_list` <-> `turn_list` format converters.

use serde_json::{Map, Value};

use super::interactions::{GeminiInteractionStep, GeminiInteractionTurn, GeminiTurnPart};

/// Converts typed Gemini Interactions `step_list` items into `turn_list` (`[{role, content}]`)
/// without allocating a `serde_json::Value` DOM.
pub(crate) fn steps_to_turns<'a>(
    steps: Vec<GeminiInteractionStep<'a>>,
) -> Vec<GeminiInteractionTurn<'a>> {
    let mut turns: Vec<GeminiInteractionTurn<'a>> = Vec::with_capacity(steps.len());
    let mut cur_role: Option<&'static str> = None;
    let mut cur_parts: Vec<GeminiTurnPart<'a>> = Vec::new();
    let flush = |turns: &mut Vec<GeminiInteractionTurn<'a>>,
                 cur_role: &mut Option<&'static str>,
                 cur_parts: &mut Vec<GeminiTurnPart<'a>>| {
        if let Some(role) = cur_role.take()
            && !cur_parts.is_empty()
        {
            turns.push(GeminiInteractionTurn {
                role,
                content: core::mem::take(cur_parts),
            });
        }
    };
    for step in steps {
        let target_role = match &step {
            GeminiInteractionStep::Thought { .. }
            | GeminiInteractionStep::FunctionCall { .. }
            | GeminiInteractionStep::Content {
                kind: "model_output",
                ..
            } => "model",
            _ => "user",
        };
        if cur_role != Some(target_role) {
            flush(&mut turns, &mut cur_role, &mut cur_parts);
            cur_role = Some(target_role);
        }
        match step {
            GeminiInteractionStep::Content { content, .. } => {
                cur_parts.extend(content.into_iter().map(GeminiTurnPart::Part));
            }
            other => cur_parts.push(GeminiTurnPart::Step(other)),
        }
    }
    flush(&mut turns, &mut cur_role, &mut cur_parts);
    turns
}

fn make_text_part_value(text: &str) -> Value {
    let mut part = Map::with_capacity(2);
    part.insert("type".to_owned(), Value::String("text".to_owned()));
    part.insert("text".to_owned(), Value::String(text.to_owned()));
    Value::Object(part)
}

/// Converts a Gemini Interactions `turn_list` (`[{role, content}]`) into a steps-based
/// `step_list` (`user_input`, `thought`, `function_call`, `function_result`, `model_output`).
/// Returns `false` if `input` is already step-formatted or empty.
pub(crate) fn convert_gemini_turn_list_to_step_list(input: &mut Vec<Value>) -> bool {
    let has_turns = input
        .iter()
        .any(|item| item.get("role").is_some() && item.get("type").is_none());
    if !has_turns {
        return false;
    }
    let mut steps: Vec<Value> = Vec::with_capacity(input.len());
    for item in input.drain(..) {
        let Some(role) = item.get("role").and_then(Value::as_str) else {
            steps.push(item);
            continue;
        };
        let parts = match item.get("content") {
            Some(Value::Array(arr)) => arr.clone(),
            Some(Value::String(text)) if !text.is_empty() => vec![make_text_part_value(text)],
            _ => Vec::new(),
        };
        let (wrapper, is_standalone): (&str, fn(&str) -> bool) = if role == "model" {
            ("model_output", |k| matches!(k, "thought" | "function_call"))
        } else {
            ("user_input", |k| k == "function_result")
        };
        let make_step = |wrapper: &str, content: Vec<Value>| {
            let mut obj = Map::with_capacity(2);
            obj.insert("type".to_owned(), Value::String(wrapper.to_owned()));
            obj.insert("content".to_owned(), Value::Array(content));
            Value::Object(obj)
        };
        let mut pending: Vec<Value> = Vec::new();
        for part in parts {
            let kind = part.get("type").and_then(Value::as_str).unwrap_or("");
            if is_standalone(kind) {
                if !pending.is_empty() {
                    steps.push(make_step(wrapper, core::mem::take(&mut pending)));
                }
                steps.push(part);
            } else {
                pending.push(part);
            }
        }
        if !pending.is_empty() {
            steps.push(make_step(wrapper, pending));
        }
    }
    *input = steps;
    true
}

/// Reverse compatibility helper: converts a steps-based `step_list` back into legacy `turn_list`
/// (`[{role, content}]`) only when an older proxy explicitly rejects `step_list` for `turn_list`.
/// Returns `false` if `input` is already turn-formatted or empty.
pub(crate) fn convert_gemini_step_list_to_turn_list(input: &mut Vec<Value>) -> bool {
    let has_steps = input
        .iter()
        .any(|item| item.get("type").is_some() && item.get("role").is_none());
    if !has_steps {
        return false;
    }
    let mut turns: Vec<Value> = Vec::with_capacity(input.len());
    let mut cur_role: Option<&'static str> = None;
    let mut cur_parts: Vec<Value> = Vec::new();
    let flush = |turns: &mut Vec<Value>,
                 cur_role: &mut Option<&'static str>,
                 cur_parts: &mut Vec<Value>| {
        if let Some(role) = cur_role.take()
            && !cur_parts.is_empty()
        {
            let mut turn = Map::with_capacity(2);
            turn.insert("role".to_owned(), Value::String(role.to_owned()));
            turn.insert(
                "content".to_owned(),
                Value::Array(core::mem::take(cur_parts)),
            );
            turns.push(Value::Object(turn));
        }
    };
    for item in input.drain(..) {
        if item.get("role").is_some() && item.get("type").is_none() {
            flush(&mut turns, &mut cur_role, &mut cur_parts);
            turns.push(item);
            continue;
        }
        let kind = item.get("type").and_then(Value::as_str).unwrap_or("");
        let target_role = match kind {
            "thought" | "function_call" | "model_output" => "model",
            _ => "user",
        };
        if cur_role != Some(target_role) {
            flush(&mut turns, &mut cur_role, &mut cur_parts);
            cur_role = Some(target_role);
        }
        match kind {
            "user_input" | "model_output" => {
                if let Some(parts) = item.get("content").and_then(Value::as_array) {
                    cur_parts.extend(parts.iter().cloned());
                } else if let Some(text) = item.get("text").and_then(Value::as_str) {
                    cur_parts.push(make_text_part_value(text));
                }
            }
            _ => cur_parts.push(item),
        }
    }
    flush(&mut turns, &mut cur_role, &mut cur_parts);
    *input = turns;
    true
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::{convert_gemini_step_list_to_turn_list, convert_gemini_turn_list_to_step_list};

    #[test]
    fn turn_list_converter_preserves_string_content_and_skips_empty_turns() {
        let mut items = vec![
            json!({"role": "user", "content": "hello"}),
            json!({"role": "model", "content": ""}),
            json!({"role": "model", "content": [{"type": "function_call", "id": "c1", "name": "ls", "arguments": {}}]}),
        ];
        assert!(convert_gemini_turn_list_to_step_list(&mut items));
        assert_eq!(items.len(), 2);
        assert_eq!(
            items.first().and_then(|v| v.get("type")),
            Some(&json!("user_input"))
        );
        assert_eq!(
            items.get(1).and_then(|v| v.get("type")),
            Some(&json!("function_call"))
        );
        // Already converted: idempotent false.
        assert!(!convert_gemini_turn_list_to_step_list(&mut items));
    }

    #[test]
    fn step_list_converter_handles_empty_and_malformed_steps_cleanly() {
        let mut empty: Vec<serde_json::Value> = Vec::new();
        assert!(!convert_gemini_step_list_to_turn_list(&mut empty));

        let mut steps = vec![
            json!({"type": "user_input", "text": "ping"}),
            json!({"type": "model_output", "content": []}),
            json!({"type": "function_call", "id": "c1", "name": "t", "arguments": {}}),
            json!({"type": "function_result", "call_id": "c1", "name": "t", "is_error": false, "result": "ok"}),
        ];
        assert!(convert_gemini_step_list_to_turn_list(&mut steps));
        assert_eq!(steps.len(), 3);
        assert_eq!(
            steps.first().and_then(|v| v.get("role")),
            Some(&json!("user"))
        );
        assert_eq!(
            steps.get(1).and_then(|v| v.get("role")),
            Some(&json!("model"))
        );
        assert_eq!(
            steps.get(2).and_then(|v| v.get("role")),
            Some(&json!("user"))
        );
    }
}
