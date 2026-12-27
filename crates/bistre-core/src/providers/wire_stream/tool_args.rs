//! Deterministic, bounded normalization and syntactic repair for streamed tool-call JSON objects.

use serde_json::Value;

const MAX_TOOL_JSON_REPAIR_BYTES: usize = 256 * 1024;
const MAX_TOOL_JSON_REPAIR_DEPTH: usize = 64;

pub(crate) fn normalize_tool_args(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Some("{}".to_owned());
    }
    if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
        return val.is_object().then(|| raw.to_owned());
    }
    repair_tool_json_object(trimmed)
}

fn trim_trailing_comma(out: &mut String) {
    let trim_len = out.trim_end().len();
    if out.as_bytes().get(trim_len.saturating_sub(1)) == Some(&b',') {
        out.truncate(trim_len - 1);
    }
}

/// Deterministic, bounded syntactic repair for common gateway tool-argument glitches
/// (trailing commas before `}`/`]` and unclosed `{`/`[` delimiters outside strings).
fn repair_tool_json_object(trimmed: &str) -> Option<String> {
    if !trimmed.starts_with('{') || trimmed.len() > MAX_TOOL_JSON_REPAIR_BYTES {
        return None;
    }
    let mut out = String::with_capacity(trimmed.len() + 8);
    let mut stack: Vec<char> = Vec::new();
    let (mut in_string, mut escaped) = (false, false);
    for ch in trimmed.chars() {
        if in_string {
            out.push(ch);
            if escaped {
                escaped = false;
            } else if ch == '\\' {
                escaped = true;
            } else if ch == '"' {
                in_string = false;
            }
            continue;
        }
        match ch {
            '"' => in_string = true,
            '{' | '[' => {
                if stack.len() >= MAX_TOOL_JSON_REPAIR_DEPTH {
                    return None;
                }
                stack.push(if ch == '{' { '}' } else { ']' });
            }
            '}' | ']' => {
                trim_trailing_comma(&mut out);
                if stack.pop() != Some(ch) {
                    return None;
                }
            }
            _ => {}
        }
        out.push(ch);
    }
    if in_string {
        return None;
    }
    trim_trailing_comma(&mut out);
    while let Some(close) = stack.pop() {
        out.push(close);
    }
    crate::ok_opt(serde_json::from_str::<Value>(&out))
        .filter(Value::is_object)
        .map(|_| out)
}
