//! Static CI/repo guard banning standalone colorized left-border blockquote
//! and callout bars in `apps/bistre_app/lib/**/*.dart`.
//!
//! Enforces two permanent rules when a `Border`/`BorderDirectional` is NOT
//! paired with a rounded-rectangle container:
//! 1. No standalone `Border(left: BorderSide(width: > 1.5))` or
//!    `BorderDirectional(start: BorderSide(width: > 1.5))` (including ternary widths).
//! 2. No standalone left-only `Border(left: ...)` or start-only
//!    `BorderDirectional(start: ...)` using colorized accent/status tokens
//!    (`accentBrass`, `accentWax`, `statusOk`, `statusWarn`, `statusErr`) or
//!    raw `Color(` / `Colors.` values.
//!
//! Pairing a colorized left-border accent with rounded-rectangle corners
//! (non-zero `BorderRadius` on the same `BoxDecoration`, or a wrapping
//! `ClipRRect` / rounded-rectangle container) or using clean rounded-rectangle
//! containers (`FolioSurface.callout`, `BistreRadius.card` / `BistreRadius.chip`)
//! with uniform 1px `borderHairline` borders is allowed (see `docs/UI_DESIGN.md`).

use std::sync::LazyLock;

use regex_lite::Regex;

use crate::Finding;

const RULE_NAME: &str = "no-colorized-blockquote-border";
const MAX_START_BORDER_WIDTH: f64 = 1.5;
const MAX_ENCLOSING_CALL_DEPTH: usize = 6;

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

/// Scans a production Dart file for banned standalone colorized left-border blockquote/callout bars.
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
        let Some(reason) = check_border_side_violation(side_expr, left_only) else {
            continue;
        };
        if is_inside_rounded_rectangle_container(&stripped, full.start()) {
            continue;
        }
        let line_no = stripped.get(..full.start()).map_or(1, |prefix| {
            prefix.bytes().filter(|&b| b == b'\n').count() + 1
        });
        findings.push(Finding::error(
            rel,
            line_no,
            RULE_NAME,
            format!(
                "Banned standalone colorized left-border blockquote/callout bar without rounded-rectangle corners ({reason})."
            ),
            "Pair colorized left-border accents with rounded-rectangle corners (`BorderRadius` on the `BoxDecoration` or a wrapping `ClipRRect`/rounded-rectangle container), or use a rounded-rectangle container (`FolioSurface.callout`, `BistreRadius.card`/`chip`) with uniform 1px `borderHairline` borders (see `docs/UI_DESIGN.md`).",
        ));
    }
}

fn is_inside_rounded_rectangle_container(src: &str, call_start: usize) -> bool {
    let mut cursor = call_start;
    for _ in 0..MAX_ENCLOSING_CALL_DEPTH {
        let Some((open_idx, callee)) = find_enclosing_call(src, cursor) else {
            break;
        };
        let Some(body) = balanced_paren_slice(src, open_idx) else {
            break;
        };
        if call_provides_rounded_corners(callee, body) {
            return true;
        }
        cursor = open_idx;
    }
    false
}

fn find_enclosing_call(src: &str, pos: usize) -> Option<(usize, &str)> {
    let bytes = src.as_bytes();
    let mut paren_depth: usize = 0;
    let mut bracket_depth: usize = 0;
    let mut brace_depth: usize = 0;
    let mut i = pos;
    while i > 0 {
        i -= 1;
        match *bytes.get(i)? {
            b')' => paren_depth += 1,
            b']' => bracket_depth += 1,
            b'}' => brace_depth += 1,
            b'[' => {
                if bracket_depth == 0 {
                    return None;
                }
                bracket_depth -= 1;
            }
            b'{' => {
                if brace_depth == 0 {
                    return None;
                }
                brace_depth -= 1;
            }
            b'(' => {
                if paren_depth == 0 && bracket_depth == 0 && brace_depth == 0 {
                    let callee = extract_callee_name(src, i)?;
                    return Some((i, callee));
                }
                paren_depth = paren_depth.saturating_sub(1);
            }
            _ => {}
        }
    }
    None
}

fn extract_callee_name(src: &str, open_paren: usize) -> Option<&str> {
    let bytes = src.as_bytes();
    let mut end = open_paren;
    while end > 0 && bytes.get(end - 1)?.is_ascii_whitespace() {
        end -= 1;
    }
    let mut start = end;
    while start > 0 {
        let b = *bytes.get(start - 1)?;
        if b.is_ascii_alphanumeric() || b == b'_' || b == b'.' {
            start -= 1;
        } else {
            break;
        }
    }
    let name = src.get(start..end)?;
    if name.is_empty() { None } else { Some(name) }
}

fn call_provides_rounded_corners(callee: &str, body: &str) -> bool {
    let base = callee.split('.').next().unwrap_or(callee);
    match base {
        "BoxDecoration" | "ClipRRect" | "PhysicalModel" => {
            has_non_zero_border_radius_arg(body, "borderRadius:")
        }
        "DecoratedBox" | "Container" | "AnimatedContainer" => {
            extract_named_arg_slice(body, "decoration:").is_some_and(decoration_has_rounded_corners)
        }
        "FolioSurface" => {
            if let Some(custom) = extract_named_arg_slice(body, "customBorderRadius:")
                && custom.trim() != "null"
            {
                return !is_zero_radius_expr(custom);
            }
            if let Some(radius) = extract_named_arg_slice(body, "borderRadius:") {
                return !is_zero_radius_expr(radius);
            }
            true
        }
        _ => false,
    }
}

fn decoration_has_rounded_corners(dec_expr: &str) -> bool {
    let trimmed = dec_expr.trim();
    if let Some(open_rel) = trimmed.find('(')
        && let Some(args) = balanced_paren_slice(trimmed, open_rel)
    {
        let prefix = trimmed.get(..open_rel).unwrap_or("").trim();
        let name = prefix
            .rsplit([' ', '\n', '\t', '.'])
            .next()
            .unwrap_or(prefix);
        if name == "BoxDecoration" {
            return has_non_zero_border_radius_arg(args, "borderRadius:");
        }
        if name == "bistreBox" || name == "bistreCard" {
            return extract_named_arg_slice(args, "radius:")
                .is_none_or(|r| !is_zero_radius_expr(r));
        }
        if name == "ShapeDecoration" {
            return extract_named_arg_slice(args, "shape:").is_some_and(shape_has_rounded_corners);
        }
    }
    false
}

fn shape_has_rounded_corners(shape_expr: &str) -> bool {
    let trimmed = shape_expr.trim();
    if !(trimmed.contains("RoundedRectangleBorder")
        || trimmed.contains("ContinuousRectangleBorder"))
    {
        return false;
    }
    let Some(open_rel) = trimmed.find('(') else {
        return false;
    };
    let Some(args) = balanced_paren_slice(trimmed, open_rel) else {
        return false;
    };
    has_non_zero_border_radius_arg(args, "borderRadius:")
}

fn has_non_zero_border_radius_arg(body: &str, key: &str) -> bool {
    extract_named_arg_slice(body, key).is_some_and(|expr| !is_zero_radius_expr(expr))
}

fn is_zero_radius_expr(expr: &str) -> bool {
    let t = expr.trim();
    if t.is_empty() || t == "null" {
        return true;
    }
    if let Ok(v) = t.parse::<f64>() {
        return v <= 0.0;
    }
    if t.rsplit_once('.').is_some_and(|(_, tail)| tail == "zero") {
        return true;
    }
    if (t.contains("BorderRadius.circular") || t.contains("BorderRadiusDirectional.circular"))
        && let Some(open_rel) = t.find('(')
        && let Some(inner) = balanced_paren_slice(t, open_rel)
        && let Ok(v) = inner.trim().parse::<f64>()
    {
        return v <= 0.0;
    }
    if (t.contains("BorderRadius.all") || t.contains("BorderRadiusDirectional.all"))
        && let Some(open_rel) = t.find('(')
        && let Some(inner) = balanced_paren_slice(t, open_rel)
    {
        return is_zero_radius_expr(inner);
    }
    if t.contains("Radius.circular")
        && let Some(open_rel) = t.find('(')
        && let Some(inner) = balanced_paren_slice(t, open_rel)
        && let Ok(v) = inner.trim().parse::<f64>()
    {
        return v <= 0.0;
    }
    false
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
