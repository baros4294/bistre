//! GitHub Actions `if:` expression evaluation for `pull_request` trigger analysis.

/// Evaluates whether a GitHub Actions job `if:` expression can be true on `pull_request`.
pub(crate) fn expr_allows_pull_request(expr: &str) -> bool {
    let unwrapped = unwrap_gha_expr(expr.trim());
    let trimmed = strip_outer_parens(unwrapped);
    let or_parts = split_top_level(trimmed, "||");
    if or_parts.len() > 1 {
        return or_parts.iter().any(|p| expr_allows_pull_request(p));
    }
    let and_parts = split_top_level(trimmed, "&&");
    if and_parts.len() > 1 {
        return and_parts.iter().all(|p| expr_allows_pull_request(p));
    }
    if let Some(negated) = trimmed.strip_prefix('!') {
        let inner_compact: String = strip_outer_parens(negated.trim())
            .chars()
            .filter(|c| !c.is_whitespace())
            .collect();
        if matches_event_eq(&inner_compact, "pull_request")
            || matches_event_eq(&inner_compact, "pull_request_target")
        {
            return false;
        }
    }
    atom_allows_pull_request(trimmed)
}

fn unwrap_gha_expr(s: &str) -> &str {
    if let Some(rest) = s.strip_prefix("${{")
        && let Some(inner) = rest.strip_suffix("}}")
    {
        return inner.trim();
    }
    s
}

fn strip_quotes(s: &str) -> &str {
    s.trim_matches(['\'', '"'])
}

fn matches_event_eq(compact: &str, event: &str) -> bool {
    if let Some(rhs) = compact.strip_prefix("github.event_name==") {
        return strip_quotes(rhs) == event;
    }
    if let Some(lhs) = compact.strip_suffix("==github.event_name") {
        return strip_quotes(lhs) == event;
    }
    false
}

fn atom_allows_pull_request(atom: &str) -> bool {
    let compact: String = atom.chars().filter(|c| !c.is_whitespace()).collect();
    if let Some(rhs) = compact.strip_prefix("github.event_name!=") {
        let ev = strip_quotes(rhs);
        if ev == "pull_request" || ev == "pull_request_target" {
            return false;
        }
    }
    if let Some(lhs) = compact.strip_suffix("!=github.event_name") {
        let ev = strip_quotes(lhs);
        if ev == "pull_request" || ev == "pull_request_target" {
            return false;
        }
    }
    if let Some(rhs) = compact.strip_prefix("github.event_name==") {
        let ev = strip_quotes(rhs);
        return ev == "pull_request" || ev == "pull_request_target";
    }
    if let Some(lhs) = compact.strip_suffix("==github.event_name") {
        let ev = strip_quotes(lhs);
        return ev == "pull_request" || ev == "pull_request_target";
    }
    if let Some(rhs) = compact.strip_prefix("github.ref==")
        && strip_quotes(rhs) == "refs/heads/main"
    {
        return false;
    }
    if let Some(lhs) = compact.strip_suffix("==github.ref")
        && strip_quotes(lhs) == "refs/heads/main"
    {
        return false;
    }
    if let Some(rhs) = compact.strip_prefix("github.ref_name==")
        && strip_quotes(rhs) == "main"
    {
        return false;
    }
    if let Some(lhs) = compact.strip_suffix("==github.ref_name")
        && strip_quotes(lhs) == "main"
    {
        return false;
    }
    !(compact == "startsWith(github.ref,'refs/tags/')"
        || compact == "startsWith(github.ref,\"refs/tags/\")"
        || compact == "startsWith(github.ref,'refs/heads/main')"
        || compact == "startsWith(github.ref,\"refs/heads/main\")")
}

fn strip_outer_parens(mut s: &str) -> &str {
    loop {
        if !(s.starts_with('(') && s.ends_with(')')) {
            return s;
        }
        let mut depth = 0usize;
        let mut wraps_all = true;
        for (idx, b) in s.bytes().enumerate() {
            match b {
                b'(' => depth += 1,
                b')' => {
                    depth = depth.saturating_sub(1);
                    if depth == 0 && idx + 1 < s.len() {
                        wraps_all = false;
                        break;
                    }
                }
                _ => {}
            }
        }
        if wraps_all {
            s = s.get(1..s.len().saturating_sub(1)).unwrap_or(s).trim();
        } else {
            return s;
        }
    }
}

fn split_top_level<'a>(s: &'a str, op: &str) -> Vec<&'a str> {
    let bytes = s.as_bytes();
    let op_bytes = op.as_bytes();
    let mut parts = Vec::new();
    let mut depth = 0usize;
    let mut in_single = false;
    let mut in_double = false;
    let mut start = 0usize;
    let mut i = 0usize;
    while i < bytes.len() {
        let b = bytes.get(i).copied().unwrap_or_default();
        if b == b'\'' && !in_double {
            in_single = !in_single;
        } else if b == b'"' && !in_single {
            in_double = !in_double;
        } else if !in_single && !in_double {
            if b == b'(' {
                depth += 1;
            } else if b == b')' {
                depth = depth.saturating_sub(1);
            } else if depth == 0 && bytes.get(i..i + op_bytes.len()) == Some(op_bytes) {
                if let Some(seg) = s.get(start..i) {
                    parts.push(seg.trim());
                }
                i += op_bytes.len();
                start = i;
                continue;
            }
        }
        i += 1;
    }
    if let Some(tail) = s.get(start..) {
        parts.push(tail.trim());
    }
    parts
}
