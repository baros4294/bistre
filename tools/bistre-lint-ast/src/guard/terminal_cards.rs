//! Ariadne-style source-snippet failure cards, GitHub Actions annotations, and JSON/JSONL emitters.
//!
//! 1:1 mirror of `tools/bistre_i18n/lib/src/cli_ui/diagnostic_card.dart`.

use std::path::Path;

use crate::Finding;
use crate::guard::fs_util::{push_fmt, read_string_opt};
use crate::guard::terminal_ui::{
    PALETTE_ACCENT, PALETTE_ACCENT_SOFT, PALETTE_BORDER, PALETTE_ERROR, PALETTE_MUTED,
    PALETTE_TEXT, PALETTE_WARNING, PaletteColor, SNIPPET_CONTEXT_LINES, TerminalStyle,
    truncate_plain, visible_len, wrap_words,
};

/// Renders one Ariadne-inspired diagnostic card with optional 2..3 line code frame and `^^^` carets.
pub(crate) fn render_diagnostic_card(
    finding: &Finding,
    style: &TerminalStyle,
    repo_root: Option<&Path>,
    repro_cmd: &str,
) -> String {
    let g = style.glyphs;
    let width = style.caps.width;
    let accent = severity_color(&finding.severity);
    let v_bar = style.paint(g.vertical, PALETTE_BORDER, false);
    let loc_label = location_label(finding);
    let display_loc = format_location(&loc_label, &finding.file, style, repo_root);
    let rule_name = if finding.rule.is_empty() {
        "error"
    } else {
        finding.rule.as_str()
    };
    let rule_pill = style.pill(rule_name, accent);
    let corner = style.paint(
        &format!("{}{}", g.top_left, g.horizontal),
        PALETTE_BORDER,
        false,
    );
    let header_core = if display_loc.is_empty() {
        format!("{corner} {rule_pill} ")
    } else {
        format!("{corner} {rule_pill} {display_loc} ")
    };
    let rem = width.saturating_sub(visible_len(&header_core));
    let top_fill = if rem > 1 {
        style.paint(&g.horizontal.repeat(rem - 1), PALETTE_BORDER, false)
    } else {
        String::new()
    };
    let mut out = format!("{header_core}{top_fill}\n");

    let body_width = width.saturating_sub(4).max(24);
    for wrapped in wrap_words(&finding.message, body_width) {
        push_fmt(
            &mut out,
            format_args!("{v_bar}  {}\n", style.paint(&wrapped, PALETTE_TEXT, false)),
        );
    }

    if finding.line > 0
        && !finding.file.is_empty()
        && let Some(root) = repo_root
        && let Some(text) = read_string_opt(&root.join(&finding.file))
    {
        let lines: Vec<&str> = text.lines().collect();
        if finding.line <= lines.len() {
            push_fmt(&mut out, format_args!("{v_bar}\n"));
            write_code_frame(&mut out, &lines, finding.line, accent, style, &v_bar);
        }
    }

    write_card_footer(&mut out, finding, style, &v_bar, repro_cmd);
    out
}

fn write_card_footer(
    out: &mut String,
    finding: &Finding,
    style: &TerminalStyle,
    v_bar: &str,
    repro_cmd: &str,
) {
    let g = style.glyphs;
    let width = style.caps.width;
    let body_width = width.saturating_sub(4).max(24);
    if !finding.fix_hint.is_empty() || !repro_cmd.is_empty() {
        push_fmt(out, format_args!("{v_bar}\n"));
    }
    if !finding.fix_hint.is_empty() {
        let prefix = style.paint("fix:", PALETTE_ACCENT_SOFT, true);
        for (i, line) in wrap_words(&finding.fix_hint, body_width.saturating_sub(5))
            .into_iter()
            .enumerate()
        {
            let lead = if i == 0 {
                format!("{prefix} ")
            } else {
                "     ".to_owned()
            };
            push_fmt(
                out,
                format_args!(
                    "{v_bar}  {lead}{}\n",
                    style.paint(&line, PALETTE_MUTED, false)
                ),
            );
        }
    }
    if !repro_cmd.is_empty() {
        let prefix = style.paint("run:", PALETTE_ACCENT, true);
        push_fmt(
            out,
            format_args!(
                "{v_bar}  {prefix} {}\n",
                style.paint(repro_cmd, PALETTE_TEXT, false)
            ),
        );
    }
    let bot_len = width.saturating_sub(2).max(1);
    out.push_str(&style.paint(
        &format!("{}{}", g.bottom_left, g.horizontal.repeat(bot_len)),
        PALETTE_BORDER,
        false,
    ));
}

/// Formats one GitHub Actions workflow annotation (`::error file=...,line=...,title=...::...`).
pub(crate) fn format_github_annotation(finding: &Finding) -> String {
    let level = match finding.severity.to_ascii_lowercase().as_str() {
        "warning" | "warn" => "warning",
        "notice" | "info" => "notice",
        _ => "error",
    };
    let mut props = Vec::new();
    if !finding.file.is_empty() {
        props.push(format!("file={}", escape_gh_prop(&finding.file)));
    }
    if finding.line > 0 {
        props.push(format!("line={}", finding.line));
    }
    if !finding.rule.is_empty() {
        props.push(format!("title={}", escape_gh_prop(&finding.rule)));
    }
    let body = if finding.fix_hint.is_empty() || finding.message.contains("Fix:") {
        finding.message.clone()
    } else {
        format!("{} Fix: {}", finding.message, finding.fix_hint)
    };
    let prop_str = if props.is_empty() {
        String::new()
    } else {
        format!(" {}", props.join(","))
    };
    format!("::{level}{prop_str}::{}", escape_gh_data(&body))
}

fn location_label(f: &Finding) -> String {
    if f.file.is_empty() {
        String::new()
    } else if f.line > 0 {
        format!("{}:{}", f.file, f.line)
    } else {
        f.file.clone()
    }
}

fn format_location(
    loc_label: &str,
    file: &str,
    style: &TerminalStyle,
    repo_root: Option<&Path>,
) -> String {
    if loc_label.is_empty() {
        return String::new();
    }
    let abs = if Path::new(file).is_absolute() {
        Some(file.to_owned())
    } else {
        repo_root.map(|r| r.join(file).to_string_lossy().into_owned())
    };
    let linked = match abs {
        Some(ref p) => style.file_link(loc_label, p),
        None => loc_label.to_owned(),
    };
    style.paint(&linked, PALETTE_ACCENT_SOFT, false)
}

fn severity_color(severity: &str) -> PaletteColor {
    match severity.to_ascii_lowercase().as_str() {
        "warning" | "warn" => PALETTE_WARNING,
        "notice" | "info" => PALETTE_ACCENT,
        _ => PALETTE_ERROR,
    }
}

fn write_code_frame(
    out: &mut String,
    lines: &[&str],
    target_line: usize,
    accent: PaletteColor,
    style: &TerminalStyle,
    v_bar: &str,
) {
    let g = style.glyphs;
    let width = style.caps.width;
    let start = target_line.saturating_sub(SNIPPET_CONTEXT_LINES).max(1);
    let end = (target_line + SNIPPET_CONTEXT_LINES).min(lines.len());
    let gutter_digits = end.to_string().len().max(3);
    let code_cap = width.saturating_sub(gutter_digits + 8).max(24);
    let inner_sep = style.paint(g.vertical, PALETTE_BORDER, false);

    for n in start..=end {
        let raw = lines.get(n - 1).copied().unwrap_or("").replace('\t', "  ");
        let clipped = truncate_plain(raw.trim_end(), code_cap);
        let num_str = format!("{n:>gutter_digits$}");
        if n == target_line {
            let num_styled = style.paint(&num_str, accent, true);
            let code_styled = style.paint(&clipped, PALETTE_TEXT, false);
            push_fmt(
                out,
                format_args!("{v_bar}  {num_styled} {inner_sep} {code_styled}\n"),
            );
            let (caret_start, caret_len) = compute_caret_span(&clipped);
            let blank_gutter = " ".repeat(gutter_digits);
            let carets = style.paint(&g.caret.repeat(caret_len), accent, true);
            push_fmt(
                out,
                format_args!(
                    "{v_bar}  {blank_gutter} {inner_sep} {}{carets}\n",
                    " ".repeat(caret_start)
                ),
            );
        } else {
            let num_styled = style.paint(&num_str, PALETTE_MUTED, false);
            let code_styled = style.paint(&clipped, PALETTE_MUTED, false);
            push_fmt(
                out,
                format_args!("{v_bar}  {num_styled} {inner_sep} {code_styled}\n"),
            );
        }
    }
}

fn compute_caret_span(display_line: &str) -> (usize, usize) {
    if display_line.is_empty() {
        return (0, 1);
    }
    let start = display_line.chars().take_while(|&c| c == ' ').count();
    let trimmed_len = display_line.trim_end().chars().count();
    if start >= trimmed_len {
        return (0, 1);
    }
    let span = (trimmed_len - start).clamp(1, 56);
    (start, span)
}

fn escape_gh_data(val: &str) -> String {
    val.replace('%', "%25")
        .replace('\r', "%0D")
        .replace('\n', "%0A")
}

fn escape_gh_prop(val: &str) -> String {
    escape_gh_data(val).replace(':', "%3A").replace(',', "%2C")
}
