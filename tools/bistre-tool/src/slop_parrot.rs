//! Tautological docstring guard (`no-parrot-docstring`) for production Rust and Dart.

use std::sync::LazyLock;

use regex_lite::Regex;

use crate::Finding;

fn compile_re(pat: &str) -> Option<Regex> {
    match Regex::new(pat) {
        Ok(re) => Some(re),
        Err(_) => None,
    }
}

static RUST_FN_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile_re(
        r"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(?:unsafe\s+)?(?:const\s+)?fn\s+([a-zA-Z_][a-zA-Z0-9_]*)",
    )
});

static DART_FN_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile_re(r"^\s*(?:static\s+)?(?:[\w<>?,\s]+\s+)?([a-zA-Z_][a-zA-Z0-9_]*)\s*\(")
});

static PARROT_NEW_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile_re(r"(?i)^creates?\s+a\s+new\s+[a-z0-9_`]+(?:\s+instance)?$"));

fn camel_to_words(name: &str) -> String {
    let mut out = String::with_capacity(name.len() + 4);
    let mut prev_lower = false;
    for ch in name.chars() {
        if ch.is_ascii_uppercase() && prev_lower {
            out.push(' ');
        }
        out.push(ch.to_ascii_lowercase());
        prev_lower = ch.is_ascii_lowercase() || ch.is_ascii_digit();
    }
    out
}

fn is_parrot_doc(fn_name: &str, doc: &str, prod_rust: bool) -> bool {
    let low = doc.trim().trim_end_matches('.').to_ascii_lowercase();
    let words = if prod_rust {
        if fn_name == "new" {
            return PARROT_NEW_RE.as_ref().is_some_and(|re| re.is_match(&low));
        }
        fn_name.replace('_', " ")
    } else {
        camel_to_words(fn_name)
    };
    if let Some(stem) = words.strip_prefix("get ") {
        return low == format!("gets the {stem}")
            || low == format!("get the {stem}")
            || low == format!("returns the {stem}")
            || low == format!("gets {stem}")
            || low == format!("returns {stem}");
    }
    if let Some(stem) = words.strip_prefix("set ") {
        return low == format!("sets the {stem}")
            || low == format!("set the {stem}")
            || low == format!("sets {stem}");
    }
    if let Some(stem) = words.strip_prefix("is ") {
        return low == format!("returns true if {stem}")
            || low == format!("returns whether {stem}")
            || low == format!("checks if {stem}")
            || low == format!("checks whether {stem}");
    }
    false
}

/// Scans production Rust or Dart files for single-line docstrings that trivially
/// restate the immediately following function name.
pub(crate) fn scan_parrot_docstrings(
    rel: &str,
    text: &str,
    prod_rust: bool,
    findings: &mut Vec<Finding>,
) {
    let scan_text = if prod_rust {
        crate::checks::strip_inline_cfg_test(text)
    } else {
        text
    };
    let lines: Vec<&str> = scan_text.lines().collect();
    let Some(fn_re) = (if prod_rust {
        RUST_FN_RE.as_ref()
    } else {
        DART_FN_RE.as_ref()
    }) else {
        return;
    };

    for (i, line) in lines.iter().enumerate() {
        let Some(fn_name) = fn_re
            .captures(line)
            .and_then(|c| c.get(1))
            .map(|m| m.as_str())
        else {
            continue;
        };
        if !prod_rust
            && matches!(
                fn_name,
                "if" | "for" | "while" | "switch" | "return" | "catch" | "super"
            )
        {
            continue;
        }

        let mut j = i;
        while j > 0 {
            let prev = lines.get(j - 1).map_or("", |s| s.trim());
            let is_attr = if prod_rust {
                prev.starts_with("#[")
            } else {
                prev.starts_with('@')
            };
            if is_attr {
                j -= 1;
            } else {
                break;
            }
        }
        let mut docs: Vec<(usize, &str)> = Vec::new();
        while j > 0 {
            let prev = lines.get(j - 1).map_or("", |s| s.trim());
            if let Some(rest) = prev.strip_prefix("///") {
                docs.push((j, rest.trim()));
                j -= 1;
            } else {
                break;
            }
        }
        if docs.len() == 1
            && let Some(&(doc_line, doc_text)) = docs.first()
            && is_parrot_doc(fn_name, doc_text, prod_rust)
        {
            findings.push(Finding::error(
                rel,
                doc_line,
                "no-parrot-docstring",
                format!(
                    "Tautological docstring `/// {doc_text}` trivially restates `{fn_name}`."
                ),
                "Delete the parrot docstring or document a non-obvious invariant, error condition, or side effect.",
            ));
        }
    }
}
