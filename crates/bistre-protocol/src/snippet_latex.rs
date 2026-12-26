//! Pure-Rust single-pass LaTeX math normalizer for search snippets.

use crate::snippet_markdown::SnippetWriter;

/// Returns `true` when `trimmed` is a standalone display-math delimiter line (`$$`, `\[`, or `\]`).
pub(crate) fn is_display_math_fence(trimmed: &str) -> bool {
    matches!(trimmed, "$$" | "\\[" | "\\]")
}

/// Matches inline `$...$` or single-line display `$$...$$` starting at byte `i`.
///
/// Preserves currency amounts like `$10` and `$10 to $20` by requiring non-whitespace after an
/// opening `$`, non-whitespace before a closing `$`, and a non-digit after a closing `$`.
pub(crate) fn match_dollar_math<'a>(
    s: &'a str,
    bytes: &[u8],
    i: usize,
) -> Option<(&'a str, usize)> {
    if bytes.get(i + 1) == Some(&b'$') {
        return match_delimited(s, bytes, i + 2, *b"$$");
    }
    let inner_start = i + 1;
    let first = s.get(inner_start..)?.chars().next()?;
    if first.is_whitespace() || first == '$' {
        return None;
    }
    let mut j = inner_start + first.len_utf8();
    while j < bytes.len() {
        if bytes.get(j) == Some(&b'$') && bytes.get(j.saturating_sub(1)) != Some(&b'\\') {
            let inner = s.get(inner_start..j)?;
            let last_ok = inner
                .chars()
                .next_back()
                .is_some_and(|c| !c.is_whitespace());
            let next_is_digit = bytes.get(j + 1).is_some_and(u8::is_ascii_digit);
            if last_ok && !next_is_digit {
                return Some((inner, j + 1));
            }
        }
        j += 1;
    }
    None
}

/// Matches inline `\(...\)` or display `\[...\]` starting at byte `i` (where `bytes[i] == b'\\'`).
pub(crate) fn match_backslash_math<'a>(
    s: &'a str,
    bytes: &[u8],
    i: usize,
) -> Option<(&'a str, usize)> {
    match bytes.get(i + 1).copied()? {
        b'(' => match_delimited(s, bytes, i + 2, *b"\\)"),
        b'[' => match_delimited(s, bytes, i + 2, *b"\\]"),
        _ => None,
    }
}

fn match_delimited<'a>(
    s: &'a str,
    bytes: &[u8],
    inner_start: usize,
    close: [u8; 2],
) -> Option<(&'a str, usize)> {
    let [c0, c1] = close;
    let mut j = inner_start;
    while j + 1 < bytes.len() {
        if bytes.get(j) == Some(&c0) && bytes.get(j + 1) == Some(&c1) {
            let inner = s.get(inner_start..j)?.trim();
            return Some((inner, j + 2));
        }
        j += 1;
    }
    None
}

/// Normalizes a LaTeX math expression into readable plain text inside `w`.
pub(crate) fn normalize_latex_into(expr: &str, depth: u8, w: &mut SnippetWriter) {
    if depth >= 6 {
        w.push_str(expr);
        return;
    }
    let bytes = expr.as_bytes();
    let mut i = 0;
    while let Some(&b) = bytes.get(i) {
        match b {
            b'\\' => i = consume_latex_command(expr, bytes, i, depth, w),
            b'{' | b'}' => i += 1,
            b if b < 0x80 => {
                w.push_char(char::from(b));
                i += 1;
            }
            _ => match expr.get(i..).and_then(|tail| tail.chars().next()) {
                Some(ch) => {
                    w.push_char(ch);
                    i += ch.len_utf8();
                }
                None => break,
            },
        }
    }
}

fn consume_latex_command(
    expr: &str,
    bytes: &[u8],
    i: usize,
    depth: u8,
    w: &mut SnippetWriter,
) -> usize {
    let start = i + 1;
    let Some(&first) = bytes.get(start) else {
        return start;
    };
    if !first.is_ascii_alphabetic() {
        return consume_symbol_escape(first, start + 1, w);
    }
    let mut end = start + 1;
    while bytes.get(end).is_some_and(u8::is_ascii_alphabetic) {
        end += 1;
    }
    let cmd = expr.get(start..end).unwrap_or("");
    dispatch_latex_command(cmd, expr, bytes, end, depth, w)
}

fn consume_symbol_escape(sym: u8, next_i: usize, w: &mut SnippetWriter) -> usize {
    match sym {
        b',' | b';' | b':' | b' ' | b'!' | b'\\' => w.push_space(),
        b'%' | b'$' | b'_' | b'{' | b'}' | b'&' | b'#' | b'|' => w.push_char(char::from(sym)),
        _ => {}
    }
    next_i
}

fn dispatch_latex_command(
    cmd: &str,
    expr: &str,
    bytes: &[u8],
    after_cmd: usize,
    depth: u8,
    w: &mut SnippetWriter,
) -> usize {
    if cmd == "frac" || cmd == "dfrac" || cmd == "tfrac" {
        return rewrite_frac(expr, bytes, after_cmd, depth, w);
    }
    if cmd == "sqrt" {
        return rewrite_sqrt(expr, bytes, after_cmd, depth, w);
    }
    if matches!(cmd, "quad" | "qquad") {
        w.push_space();
        return after_cmd;
    }
    if matches!(cmd, "left" | "right") {
        let next = skip_ws(bytes, after_cmd);
        return if bytes.get(next) == Some(&b'.') {
            next + 1
        } else {
            next
        };
    }
    if is_text_wrapper_cmd(cmd) {
        if let Some((arg, next)) = read_braced_arg(expr, bytes, after_cmd) {
            normalize_latex_into(arg, depth + 1, w);
            return next;
        }
        return after_cmd;
    }
    if let Some(mapped) = map_latex_symbol(cmd) {
        w.push_str(mapped);
    } else if is_math_func_cmd(cmd) {
        w.push_str(cmd);
    }
    after_cmd
}

fn rewrite_frac(
    expr: &str,
    bytes: &[u8],
    after_cmd: usize,
    depth: u8,
    w: &mut SnippetWriter,
) -> usize {
    let Some((num, after_num)) = read_braced_arg(expr, bytes, after_cmd) else {
        return after_cmd;
    };
    let Some((den, after_den)) = read_braced_arg(expr, bytes, after_num) else {
        normalize_latex_into(num, depth + 1, w);
        return after_num;
    };
    normalize_latex_into(num, depth + 1, w);
    w.push_str(" / ");
    normalize_latex_into(den, depth + 1, w);
    after_den
}

fn rewrite_sqrt(
    expr: &str,
    bytes: &[u8],
    after_cmd: usize,
    depth: u8,
    w: &mut SnippetWriter,
) -> usize {
    let mut pos = skip_ws(bytes, after_cmd);
    if bytes.get(pos) == Some(&b'[')
        && let Some(rel) = bytes
            .get(pos + 1..)
            .and_then(|s| s.iter().position(|&c| c == b']'))
    {
        pos = pos + 2 + rel;
    }
    let Some((arg, next)) = read_braced_arg(expr, bytes, pos) else {
        w.push_str("sqrt");
        return pos;
    };
    w.push_str("sqrt(");
    normalize_latex_into(arg, depth + 1, w);
    w.push_char(')');
    next
}

fn skip_ws(bytes: &[u8], mut i: usize) -> usize {
    while bytes.get(i).is_some_and(u8::is_ascii_whitespace) {
        i += 1;
    }
    i
}

fn read_braced_arg<'a>(expr: &'a str, bytes: &[u8], start: usize) -> Option<(&'a str, usize)> {
    let open = skip_ws(bytes, start);
    if bytes.get(open) != Some(&b'{') {
        return None;
    }
    let mut depth = 1_u32;
    let mut j = open + 1;
    while let Some(&b) = bytes.get(j) {
        if b == b'\\' {
            j += 2;
            continue;
        }
        if b == b'{' {
            depth += 1;
        } else if b == b'}' {
            depth -= 1;
            if depth == 0 {
                return Some((expr.get(open + 1..j)?, j + 1));
            }
        }
        j += 1;
    }
    None
}

fn is_text_wrapper_cmd(cmd: &str) -> bool {
    matches!(
        cmd,
        "text"
            | "mathrm"
            | "mathbf"
            | "mathit"
            | "mathsf"
            | "mathtt"
            | "mathcal"
            | "mathbb"
            | "operatorname"
            | "textbf"
            | "textit"
            | "texttt"
            | "emph"
    )
}

fn is_math_func_cmd(cmd: &str) -> bool {
    matches!(
        cmd,
        "sin"
            | "cos"
            | "tan"
            | "log"
            | "ln"
            | "exp"
            | "lim"
            | "min"
            | "max"
            | "arg"
            | "det"
            | "mod"
    )
}

fn map_latex_symbol(cmd: &str) -> Option<&'static str> {
    let s = match cmd {
        "alpha" => "\u{03B1}",
        "beta" => "\u{03B2}",
        "gamma" => "\u{03B3}",
        "delta" => "\u{03B4}",
        "epsilon" | "varepsilon" => "\u{03B5}",
        "zeta" => "\u{03B6}",
        "eta" => "\u{03B7}",
        "theta" | "vartheta" => "\u{03B8}",
        "iota" => "\u{03B9}",
        "kappa" => "\u{03BA}",
        "lambda" => "\u{03BB}",
        "mu" => "\u{03BC}",
        "nu" => "\u{03BD}",
        "xi" => "\u{03BE}",
        "pi" => "\u{03C0}",
        "rho" => "\u{03C1}",
        "sigma" => "\u{03C3}",
        "tau" => "\u{03C4}",
        "upsilon" => "\u{03C5}",
        "phi" | "varphi" => "\u{03C6}",
        "chi" => "\u{03C7}",
        "psi" => "\u{03C8}",
        "omega" => "\u{03C9}",
        "Gamma" => "\u{0393}",
        "Delta" => "\u{0394}",
        "Theta" => "\u{0398}",
        "Lambda" => "\u{039B}",
        "Xi" => "\u{039E}",
        "Pi" => "\u{03A0}",
        "Sigma" => "\u{03A3}",
        "Upsilon" => "\u{03A5}",
        "Phi" => "\u{03A6}",
        "Psi" => "\u{03A8}",
        "Omega" => "\u{03A9}",
        "times" => "\u{00D7}",
        "cdot" => "\u{00B7}",
        "pm" => "\u{00B1}",
        "mp" => "\u{2213}",
        "le" | "leq" => "\u{2264}",
        "ge" | "geq" => "\u{2265}",
        "ne" | "neq" => "\u{2260}",
        "approx" => "\u{2248}",
        "equiv" => "\u{2261}",
        "infty" => "\u{221E}",
        "to" | "rightarrow" => "\u{2192}",
        "leftarrow" => "\u{2190}",
        "Rightarrow" => "\u{21D2}",
        "Leftarrow" => "\u{21D0}",
        "leftrightarrow" => "\u{2194}",
        "sum" => "\u{2211}",
        "prod" => "\u{220F}",
        "int" => "\u{222B}",
        "partial" => "\u{2202}",
        "nabla" => "\u{2207}",
        "in" => "\u{2208}",
        "notin" => "\u{2209}",
        "subset" => "\u{2282}",
        "subseteq" => "\u{2286}",
        "cup" => "\u{222A}",
        "cap" => "\u{2229}",
        "forall" => "\u{2200}",
        "exists" => "\u{2203}",
        "ldots" | "cdots" | "dots" => "...",
        _ => return None,
    };
    Some(s)
}
