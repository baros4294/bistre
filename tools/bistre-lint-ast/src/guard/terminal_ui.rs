//! Editorial banners, aligned check rows, verdict footers, word wrapping, and Markdown summaries.
//!
//! 1:1 mirror of `tools/bistre_i18n/lib/src/cli_ui/terminal_reporter.dart`.

use crate::Finding;
use crate::guard::fs_util::push_fmt;
pub(crate) use crate::guard::terminal_tokens::{
    CheckStatus, DEFAULT_MAX_VIOLATIONS, PALETTE_ACCENT, PALETTE_ACCENT_SOFT, PALETTE_BORDER,
    PALETTE_ERROR, PALETTE_MUTED, PALETTE_SUCCESS, PALETTE_TEXT, PALETTE_WARNING, PaletteColor,
    SLOW_CHECK_THRESHOLD_MS, SNIPPET_CONTEXT_LINES, TerminalCapabilities, TerminalStyle,
    visible_len,
};

#[derive(Debug, Clone)]
pub(crate) struct CheckRow {
    pub(crate) status: CheckStatus,
    pub(crate) label: String,
    pub(crate) detail: String,
    pub(crate) elapsed_ms: Option<u128>,
}

pub(crate) fn truncate_plain(input: &str, max_chars: usize) -> String {
    if max_chars == 0 {
        return String::new();
    }
    if input.chars().count() <= max_chars {
        return input.to_owned();
    }
    if max_chars <= 3 {
        return input.chars().take(max_chars).collect();
    }
    let mut out: String = input.chars().take(max_chars - 3).collect();
    out.push_str("...");
    out
}

pub(crate) fn format_duration(ms: u128) -> String {
    if ms < 1000 {
        return format!("{ms}ms");
    }
    if ms < 60_000 {
        let hundredths = (ms + 5) / 10;
        return format!("{}.{:02}s", hundredths / 100, hundredths % 100);
    }
    let total_sec = ms / 1000;
    format!("{}m {}s", total_sec / 60, total_sec % 60)
}

pub(crate) fn wrap_words(text: &str, max_width: usize) -> Vec<String> {
    let cap = max_width.max(16);
    let mut out = Vec::new();
    for para in text.split('\n') {
        let trimmed = para.trim_end();
        if trimmed.is_empty() {
            out.push(String::new());
            continue;
        }
        let mut line = String::new();
        for word in trimmed.split_whitespace() {
            if line.is_empty() {
                line.push_str(word);
            } else if line.chars().count() + 1 + word.chars().count() <= cap {
                line.push(' ');
                line.push_str(word);
            } else {
                out.push(line);
                line = String::from(word);
            }
        }
        if !line.is_empty() {
            out.push(line);
        }
    }
    if out.is_empty() {
        out.push(String::new());
    }
    out
}

pub(crate) fn render_banner(
    style: &TerminalStyle,
    title: &str,
    subtitle: &str,
    meta: &str,
) -> String {
    let g = style.glyphs;
    let inner = style.caps.width.saturating_sub(2);
    let top = style.paint(
        &format!(
            "{}{}{}",
            g.top_left,
            g.horizontal.repeat(inner),
            g.top_right
        ),
        PALETTE_BORDER,
        false,
    );
    let bot = style.paint(
        &format!(
            "{}{}{}",
            g.bottom_left,
            g.horizontal.repeat(inner),
            g.bottom_right
        ),
        PALETTE_BORDER,
        false,
    );
    let left = format!(
        "{} {} {}",
        style.paint("bistre", PALETTE_ACCENT, true),
        style.paint(g.pointer, PALETTE_MUTED, false),
        style.paint(title, PALETTE_TEXT, true)
    );
    let right = if meta.is_empty() {
        String::new()
    } else {
        style.paint(&format!("[{meta}]"), PALETTE_ACCENT_SOFT, false)
    };
    let mut out = format!(
        "{top}\n{}\n",
        box_row(style, &left, &right, inner, PALETTE_BORDER)
    );
    if !subtitle.is_empty() {
        let sub = style.paint(
            &truncate_plain(subtitle, inner.saturating_sub(2)),
            PALETTE_MUTED,
            false,
        );
        push_fmt(
            &mut out,
            format_args!("{}\n", box_row(style, &sub, "", inner, PALETTE_BORDER)),
        );
    }
    out.push_str(&bot);
    out
}

pub(crate) fn render_check_row(
    style: &TerminalStyle,
    row: &CheckRow,
    label_width: usize,
) -> String {
    let g = style.glyphs;
    let glyph = match row.status {
        CheckStatus::Pass => style.paint(g.pass, PALETTE_SUCCESS, true),
        CheckStatus::Fail => style.paint(g.fail, PALETTE_ERROR, true),
        CheckStatus::Warn => style.paint(g.warn, PALETTE_WARNING, true),
        CheckStatus::Skip => style.paint(g.skip, PALETTE_MUTED, false),
    };
    let pad = label_width.saturating_sub(row.label.len());
    let padded = format!("{}{}", row.label, " ".repeat(pad));
    let label_styled = if row.status == CheckStatus::Fail {
        style.paint(&padded, PALETTE_ERROR, true)
    } else {
        style.paint(&padded, PALETTE_TEXT, false)
    };
    let detail_styled = if row.detail.is_empty() {
        String::new()
    } else {
        format!("  {}", style.paint(&row.detail, PALETTE_MUTED, false))
    };
    let left = format!("  {glyph}  {label_styled}{detail_styled}");
    let Some(ms) = row.elapsed_ms else {
        return left;
    };
    let tone = if ms >= SLOW_CHECK_THRESHOLD_MS {
        PALETTE_WARNING
    } else {
        PALETTE_MUTED
    };
    let right = style.paint(&format_duration(ms), tone, false);
    let gap = style
        .caps
        .width
        .saturating_sub(visible_len(&left) + visible_len(&right));
    let spacer = if gap > 2 {
        " ".repeat(gap)
    } else {
        "  ".to_owned()
    };
    format!("{left}{spacer}{right}")
}

pub(crate) fn render_verdict(
    style: &TerminalStyle,
    passed: bool,
    title: &str,
    summary: &str,
    elapsed_ms: u128,
    next_hint: &str,
) -> String {
    let g = style.glyphs;
    let inner = style.caps.width.saturating_sub(2);
    let tone = if passed {
        PALETTE_SUCCESS
    } else {
        PALETTE_ERROR
    };
    let badge = style.paint(if passed { g.pass } else { g.fail }, tone, true);
    let title_styled = style.paint(title, tone, true);
    let right = style.paint(&format_duration(elapsed_ms), PALETTE_MUTED, false);
    let mut out = format!(
        "{}\n{}\n",
        style.paint(
            &format!(
                "{}{}{}",
                g.top_left,
                g.horizontal.repeat(inner),
                g.top_right
            ),
            tone,
            false
        ),
        box_row(
            style,
            &format!("{badge}  {title_styled}"),
            &right,
            inner,
            tone
        ),
    );
    if !summary.is_empty() {
        for line in wrap_words(summary, inner.saturating_sub(2)) {
            let styled = style.paint(&line, PALETTE_TEXT, false);
            push_fmt(
                &mut out,
                format_args!("{}\n", box_row(style, &styled, "", inner, tone)),
            );
        }
    }
    if !next_hint.is_empty() {
        let hint = format!(
            "{} {}",
            style.paint("next:", PALETTE_ACCENT_SOFT, true),
            style.paint(next_hint, PALETTE_MUTED, false)
        );
        push_fmt(
            &mut out,
            format_args!("{}\n", box_row(style, &hint, "", inner, tone)),
        );
    }
    out.push_str(&style.paint(
        &format!(
            "{}{}{}",
            g.bottom_left,
            g.horizontal.repeat(inner),
            g.bottom_right
        ),
        tone,
        false,
    ));
    out
}

pub(crate) fn render_summary_markdown(
    title: &str,
    passed: bool,
    rows: &[CheckRow],
    findings: &[Finding],
    repro_cmd: &str,
) -> String {
    let word = if passed { "PASS" } else { "FAIL" };
    let mut out = format!("## {title} - {word}\n\n");
    if !rows.is_empty() {
        out.push_str("| Status | Check | Detail | Duration |\n|---|---|---|---|\n");
        for r in rows {
            let st = match r.status {
                CheckStatus::Pass => "PASS",
                CheckStatus::Fail => "FAIL",
                CheckStatus::Warn => "WARN",
                CheckStatus::Skip => "SKIP",
            };
            let dur = r.elapsed_ms.map_or_else(|| "-".to_owned(), format_duration);
            let detail = if r.detail.is_empty() {
                "-".to_owned()
            } else {
                escape_md_cell(&r.detail)
            };
            push_fmt(
                &mut out,
                format_args!(
                    "| {st} | {} | {detail} | {dur} |\n",
                    escape_md_cell(&r.label)
                ),
            );
        }
        out.push('\n');
    }
    if !findings.is_empty() {
        push_fmt(
            &mut out,
            format_args!("### Violations ({})\n\n", findings.len()),
        );
        for f in findings {
            let loc = if f.file.is_empty() {
                String::new()
            } else if f.line > 0 {
                format!("`{}:{}` ", f.file, f.line)
            } else {
                format!("`{}` ", f.file)
            };
            let fix = if f.fix_hint.is_empty() {
                String::new()
            } else {
                format!(" Fix: {}", f.fix_hint)
            };
            push_fmt(
                &mut out,
                format_args!("- **[{}]** {loc}{}{fix}\n", f.rule, f.message),
            );
        }
        out.push('\n');
    }
    if !repro_cmd.is_empty() {
        push_fmt(
            &mut out,
            format_args!("### Local Repro\n\n```sh\n{repro_cmd}\n```\n"),
        );
    }
    out
}

fn box_row(
    style: &TerminalStyle,
    left: &str,
    right: &str,
    inner_width: usize,
    border_color: PaletteColor,
) -> String {
    let content_width = inner_width.saturating_sub(2);
    let used = visible_len(left) + visible_len(right);
    let gap = content_width.saturating_sub(used);
    let middle = if right.is_empty() {
        " ".repeat(gap)
    } else {
        " ".repeat(gap.max(1))
    };
    let v = style.paint(style.glyphs.vertical, border_color, false);
    format!("{v} {left}{middle}{right} {v}")
}

fn escape_md_cell(val: &str) -> String {
    val.replace('|', "\\|").replace('\n', " ")
}
