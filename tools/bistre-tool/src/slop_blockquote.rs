//! Static CI/repo guard banning colorized left-border blockquote and callout styles
//! in `apps/bistre_app/lib/**/*.dart`.
//!
//! Enforces two permanent rules:
//! 1. No `Border(left: BorderSide(width: > 1.5))` or
//!    `BorderDirectional(start: BorderSide(width: > 1.5))` (including ternary widths).
//! 2. No left-only `Border(left: ...)` or start-only `BorderDirectional(start: ...)`
//!    using colorized accent/status tokens (`accentBrass`, `accentWax`, `statusOk`,
//!    `statusWarn`, `statusErr`) or raw `Color(` / `Colors.` values.
//!
//! Use clean rounded-rectangle containers (`FolioSurface.callout`,
//! `BistreRadius.card` / `BistreRadius.chip`) with uniform 1px `borderHairline`
//! borders instead (see `docs/UI_DESIGN.md`).

use std::sync::LazyLock;

use regex_lite::Regex;

use crate::Finding;

const RULE_NAME: &str = "no-colorized-blockquote-border";
const MAX_START_BORDER_WIDTH: f64 = 1.5;

fn compile_re(pattern: &str) -> Option<Regex> {
    match Regex::new(pattern) {
        Ok(re) => Some(re),
        Err(_) => None,
    }
}

static BORDER_CALL_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile_re(r"(?:^|[^A-Za-z0-9_])(BorderDirectional|Border)\s*\("));

static COLORIZED_TOKEN_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile_re(r"\b(?:accentBrass|accentWax|statusOk|statusWarn|statusErr|Colors)\b|\bColor\s*\(")
});

static NUMBER_RE: LazyLock<Option<Regex>> = LazyLock::new(|| compile_re(r"\b\d+(?:\.\d+)?\b"));

/// Scans a production Dart file for banned colorized left-border blockquote/callout styles.
pub(crate) fn scan_colorized_blockquote_borders(
    rel: &str,
    text: &str,
    findings: &mut Vec<Finding>,
) {
    let Some(call_re) = BORDER_CALL_RE.as_ref() else {
        return;
    };
    let stripped = strip_line_comments(text);
    for caps in call_re.captures_iter(&stripped) {
        let Some(full) = caps.get(0) else {
            continue;
        };
        let Some(kind) = caps.get(1).map(|m| m.as_str()) else {
            continue;
        };
        let open_paren = full.end().saturating_sub(1);
        let Some(body) = balanced_paren_slice(&stripped, open_paren) else {
            continue;
        };
        let (side_key, opposite_key) = if kind == "BorderDirectional" {
            ("start:", "end:")
        } else {
            ("left:", "right:")
        };
        let Some(side_expr) = extract_named_arg_slice(body, side_key) else {
            continue;
        };
        let left_only = extract_named_arg_slice(body, opposite_key).is_none();
        if let Some(reason) = check_border_side_violation(side_expr, left_only) {
            let line_no = stripped.get(..full.start()).map_or(1, |prefix| {
                prefix.bytes().filter(|&b| b == b'\n').count() + 1
            });
            findings.push(Finding::error(
                rel,
                line_no,
                RULE_NAME,
                format!("Banned colorized left-border blockquote/callout style ({reason})."),
                "Use a rounded-rectangle container (`FolioSurface.callout`, `BistreRadius.card`/`chip`) with uniform 1px `borderHairline` borders instead (see `docs/UI_DESIGN.md`).",
            ));
        }
    }
}

fn strip_line_comments(src: &str) -> String {
    let mut out = String::with_capacity(src.len());
    for line in src.split_inclusive('\n') {
        if let Some(idx) = line.find("//") {
            out.push_str(line.get(..idx).unwrap_or(""));
            if line.ends_with('\n') {
                out.push('\n');
            }
        } else {
            out.push_str(line);
        }
    }
    out
}

fn balanced_paren_slice(src: &str, open_idx: usize) -> Option<&str> {
    let bytes = src.as_bytes();
    if bytes.get(open_idx) != Some(&b'(') {
        return None;
    }
    let mut depth: usize = 0;
    for (offset, &b) in bytes.get(open_idx..)?.iter().enumerate() {
        match b {
            b'(' => depth += 1,
            b')' => {
                depth = depth.saturating_sub(1);
                if depth == 0 {
                    return src.get(open_idx + 1..open_idx + offset);
                }
            }
            _ => {}
        }
    }
    None
}

fn extract_named_arg_slice<'a>(args: &'a str, key: &str) -> Option<&'a str> {
    let bytes = args.as_bytes();
    let mut depth: usize = 0;
    let mut i = 0;
    while let Some(&b) = bytes.get(i) {
        match b {
            b'(' | b'[' | b'{' => depth += 1,
            b')' | b']' | b'}' => depth = depth.saturating_sub(1),
            _ if depth == 0 && args.get(i..)?.starts_with(key) => {
                let prev_ok = i == 0
                    || !bytes
                        .get(i - 1)
                        .is_some_and(|b| b.is_ascii_alphanumeric() || *b == b'_');
                if prev_ok {
                    let val_start = i + key.len();
                    return Some(slice_until_top_level_comma(args.get(val_start..)?));
                }
            }
            _ => {}
        }
        i += 1;
    }
    None
}

fn slice_until_top_level_comma(rest: &str) -> &str {
    let mut depth: usize = 0;
    for (idx, b) in rest.bytes().enumerate() {
        match b {
            b'(' | b'[' | b'{' => depth += 1,
            b')' | b']' | b'}' => depth = depth.saturating_sub(1),
            b',' if depth == 0 => return rest.get(..idx).unwrap_or(rest),
            _ => {}
        }
    }
    rest
}

fn check_border_side_violation(side_expr: &str, left_only: bool) -> Option<&'static str> {
    let mut cursor = 0;
    while let Some(rel_idx) = side_expr.get(cursor..).and_then(|s| s.find("BorderSide")) {
        let abs_idx = cursor + rel_idx;
        let after_name = abs_idx + "BorderSide".len();
        let Some(open_rel) = side_expr.get(after_name..).and_then(|s| s.find('(')) else {
            break;
        };
        let open_idx = after_name + open_rel;
        let Some(side_args) = balanced_paren_slice(side_expr, open_idx) else {
            break;
        };
        if let Some(width_expr) = extract_named_arg_slice(side_args, "width:")
            && has_width_exceeding_limit(width_expr)
        {
            return Some("left/start BorderSide width > 1.5 dp");
        }
        if left_only
            && let Some(color_expr) = extract_named_arg_slice(side_args, "color:")
            && COLORIZED_TOKEN_RE
                .as_ref()
                .is_some_and(|re| re.is_match(color_expr))
        {
            return Some("left-only/start-only colorized accent BorderSide");
        }
        cursor = open_idx + side_args.len() + 2;
    }
    None
}

fn has_width_exceeding_limit(width_expr: &str) -> bool {
    let Some(re) = NUMBER_RE.as_ref() else {
        return false;
    };
    re.find_iter(width_expr).any(|m| {
        m.as_str()
            .parse::<f64>()
            .is_ok_and(|v| v > MAX_START_BORDER_WIDTH)
    })
}
