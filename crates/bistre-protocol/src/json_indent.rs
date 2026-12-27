//! Non-generic byte-level JSON indenter for human-readable exports and CLI output.
//!
//! Operating on compact JSON bytes avoids monomorphizing `serde_json::ser::PrettyFormatter`
//! across dozens of domain types while producing standard 2-space indented JSON.

/// Formats compact UTF-8 JSON bytes into 2-space indented JSON matching `serde_json` pretty output.
pub fn indent_compact_json(compact: &[u8]) -> String {
    let bytes = indent_compact_json_bytes(compact);
    match String::from_utf8(bytes) {
        Ok(s) => s,
        Err(err) => String::from_utf8_lossy(err.as_bytes()).into_owned(),
    }
}

/// Formats compact JSON bytes into 2-space indented JSON bytes.
pub fn indent_compact_json_bytes(compact: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(compact.len().saturating_add(compact.len() / 4));
    let mut depth: usize = 0;
    let mut in_string = false;
    let mut escaped = false;
    let mut iter = compact.iter().copied().peekable();

    while let Some(b) = iter.next() {
        if in_string {
            out.push(b);
            if escaped {
                escaped = false;
            } else if b == b'\\' {
                escaped = true;
            } else if b == b'"' {
                in_string = false;
            }
            continue;
        }

        match b {
            b' ' | b'\t' | b'\r' | b'\n' => {}
            b'"' => {
                in_string = true;
                out.push(b'"');
            }
            b'{' | b'[' => {
                out.push(b);
                let closing = if b == b'{' { b'}' } else { b']' };
                skip_ascii_ws(&mut iter);
                if iter.peek() == Some(&closing) {
                    if let Some(end) = iter.next() {
                        out.push(end);
                    }
                } else {
                    depth = depth.saturating_add(1);
                    push_newline_indent(&mut out, depth);
                }
            }
            b'}' | b']' => {
                depth = depth.saturating_sub(1);
                push_newline_indent(&mut out, depth);
                out.push(b);
            }
            b',' => {
                out.push(b',');
                push_newline_indent(&mut out, depth);
            }
            b':' => {
                out.push(b':');
                out.push(b' ');
            }
            other => out.push(other),
        }
    }

    out
}

fn skip_ascii_ws(iter: &mut std::iter::Peekable<std::iter::Copied<std::slice::Iter<'_, u8>>>) {
    while let Some(&next) = iter.peek() {
        if matches!(next, b' ' | b'\t' | b'\r' | b'\n') {
            let _ = iter.next();
        } else {
            break;
        }
    }
}

fn push_newline_indent(out: &mut Vec<u8>, depth: usize) {
    out.push(b'\n');
    let spaces = depth.saturating_mul(2);
    out.resize(out.len().saturating_add(spaces), b' ');
}

#[cfg(test)]
mod tests {
    use super::indent_compact_json;

    #[test]
    fn indents_nested_objects_arrays_and_escaped_strings() {
        let compact = br#"{"a":1,"empty_obj":{},"empty_arr":[],"msg":"hi \"[x]\" \\ {y}","nested":{"list":[true,false,null]}}"#;
        let indented = indent_compact_json(compact);
        let expected = concat!(
            "{\n",
            "  \"a\": 1,\n",
            "  \"empty_obj\": {},\n",
            "  \"empty_arr\": [],\n",
            "  \"msg\": \"hi \\\"[x]\\\" \\\\ {y}\",\n",
            "  \"nested\": {\n",
            "    \"list\": [\n",
            "      true,\n",
            "      false,\n",
            "      null\n",
            "    ]\n",
            "  }\n",
            "}"
        );
        assert_eq!(indented, expected);
    }

    #[test]
    fn preserves_utf8_and_empty_containers_with_whitespace() {
        let raw = " { \"k\" : [  ] , \"text\" : \"caf\u{00e9}\" } ";
        let indented = indent_compact_json(raw.as_bytes());
        assert_eq!(indented, "{\n  \"k\": [],\n  \"text\": \"caf\u{00e9}\"\n}");
    }
}
