//! Deterministic, bounded normalization and syntactic repair for streamed tool-call JSON objects.

const MAX_TOOL_JSON_REPAIR_BYTES: usize = 256 * 1024;
const MAX_TOOL_JSON_REPAIR_DEPTH: usize = 64;

/// Validates any JSON value without allocating a `serde_json::Value` DOM.
pub(crate) fn is_valid_json(trimmed: &str) -> bool {
    serde_json::from_str::<serde::de::IgnoredAny>(trimmed).is_ok()
}

/// Validates a JSON object (already trimmed) without allocating a `serde_json::Value` DOM.
pub(crate) fn is_valid_json_object(trimmed: &str) -> bool {
    trimmed.starts_with('{') && is_valid_json(trimmed)
}

pub(crate) fn normalize_tool_args(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Some("{}".to_owned());
    }
    if is_valid_json_object(trimmed) {
        return Some(raw.to_owned());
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
    is_valid_json_object(&out).then_some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn zero_dom_json_validation_handles_objects_primitives_and_garbage() {
        assert!(is_valid_json("{}"));
        assert!(is_valid_json(r#"{"a":[1,true,null,"x"]}"#));
        assert!(is_valid_json("[1,2,3]"));
        assert!(is_valid_json(r#""hello""#));
        assert!(is_valid_json("42"));
        assert!(is_valid_json("null"));
        assert!(!is_valid_json(""));
        assert!(!is_valid_json("   "));
        assert!(!is_valid_json("{}{}"));
        assert!(!is_valid_json(r#"{"a":1} trailing"#));

        assert!(is_valid_json_object("{}"));
        assert!(is_valid_json_object(r#"{"nested":{"k":"v"}}"#));
        assert!(!is_valid_json_object(" {}"));
        assert!(!is_valid_json_object("[1,2]"));
        assert!(!is_valid_json_object(r#""str""#));
        assert!(!is_valid_json_object("123"));
        assert!(!is_valid_json_object("true"));
        assert!(!is_valid_json_object("null"));
        assert!(!is_valid_json_object(r#"{"a":1} garbage"#));
        assert!(!is_valid_json_object(r#"{"a":1"#));
    }

    #[test]
    fn normalize_tool_args_handles_whitespace_non_objects_and_repairs() {
        assert_eq!(normalize_tool_args(""), Some("{}".to_owned()));
        assert_eq!(normalize_tool_args("  \n\t "), Some("{}".to_owned()));
        assert_eq!(
            normalize_tool_args("  {\"path\":\"a.rs\"}  "),
            Some("  {\"path\":\"a.rs\"}  ".to_owned())
        );
        assert_eq!(normalize_tool_args("[1,2,3]"), None);
        assert_eq!(normalize_tool_args(r#""just a string""#), None);
        assert_eq!(normalize_tool_args("42"), None);
        assert_eq!(normalize_tool_args(r#"{"a":1} trailing"#), None);
        assert_eq!(
            normalize_tool_args(r#"{"a":1,}"#),
            Some(r#"{"a":1}"#.to_owned())
        );
        assert_eq!(
            normalize_tool_args(r#"{"a":[1,2,"#),
            Some(r#"{"a":[1,2]}"#.to_owned())
        );
        assert_eq!(normalize_tool_args(r#"{"a":"unterminated"#), None);
    }
}
