//! Markdown block helper utilities: code block classification, GitHub callout
//! extraction, `<details>`/`<summary>` tag parsing, and `pulldown-cmark` mappers.

use pulldown_cmark::HeadingLevel;

use super::super::{CalloutKind, DisplayBlockKind, DisplayRun, DisplayRunKind};

pub(super) fn build_code_block_kind(language: Option<String>, mut buf: String) -> DisplayBlockKind {
    match language.as_deref().map(str::to_ascii_lowercase).as_deref() {
        Some("mermaid") => DisplayBlockKind::Mermaid { source: buf },
        Some("svg") => DisplayBlockKind::Svg { source: buf },
        Some("math" | "latex" | "tex") => DisplayBlockKind::Latex { expression: buf },
        _ => {
            let lang = language.unwrap_or_default();
            if buf.ends_with('\n') {
                buf.pop();
            }
            let is_svg = lang.eq_ignore_ascii_case("svg")
                || buf.trim_start().to_ascii_lowercase().starts_with("<svg");
            let line_count = count_code_lines(&buf);
            DisplayBlockKind::CodeBlock {
                language: lang,
                code: buf,
                line_count,
                is_open: false,
                is_svg,
                code_start_utf16: 0,
                code_end_utf16: 0,
            }
        }
    }
}

pub(super) fn strip_callout_from_runs(runs: &mut Vec<DisplayRun>) -> Option<CalloutKind> {
    let first = runs.first_mut()?;
    if first.kind != DisplayRunKind::Text || first.style != 0 {
        return None;
    }
    let trimmed = first.text.trim_start();
    let (callout, tag_len) = match_callout_marker(trimmed)?;
    let leading_ws = first.text.len().saturating_sub(trimmed.len());
    let after_marker = first
        .text
        .get(leading_ws + tag_len..)
        .unwrap_or("")
        .trim_start();
    if after_marker.is_empty() {
        runs.remove(0);
        if matches!(
            runs.first().map(|r| r.kind),
            Some(DisplayRunKind::SoftBreak | DisplayRunKind::HardBreak)
        ) {
            runs.remove(0);
        }
    } else {
        first.text = after_marker.to_owned();
    }
    Some(callout)
}

pub(super) fn rebuild_plain_from_runs(runs: &[DisplayRun]) -> String {
    let mut out = String::new();
    for run in runs {
        match run.kind {
            DisplayRunKind::SoftBreak => out.push(' '),
            DisplayRunKind::HardBreak => out.push('\n'),
            _ => out.push_str(&run.text),
        }
    }
    out
}

fn match_callout_marker(s: &str) -> Option<(CalloutKind, usize)> {
    const MARKERS: [(&str, CalloutKind); 5] = [
        ("[!NOTE]", CalloutKind::Note),
        ("[!TIP]", CalloutKind::Tip),
        ("[!IMPORTANT]", CalloutKind::Important),
        ("[!WARNING]", CalloutKind::Warning),
        ("[!CAUTION]", CalloutKind::Caution),
    ];
    for (tag, kind) in MARKERS {
        if let Some(prefix) = s.get(..tag.len())
            && prefix.eq_ignore_ascii_case(tag)
        {
            return Some((kind, tag.len()));
        }
    }
    None
}

pub(super) fn parse_details_open(plain: &str) -> Option<String> {
    let trimmed = plain.trim_start();
    let lower = trimmed.to_ascii_lowercase();
    if !lower.starts_with("<details") {
        return None;
    }
    let gt = trimmed.find('>')?;
    let after = trimmed.get(gt + 1..)?.trim();
    if after.is_empty() {
        return Some(String::new());
    }
    Some(parse_summary_tag(after).unwrap_or_default())
}

pub(super) fn parse_summary_tag(plain: &str) -> Option<String> {
    let trimmed = plain.trim();
    let lower = trimmed.to_ascii_lowercase();
    if !lower.starts_with("<summary") {
        return None;
    }
    let open_end = trimmed.find('>')?;
    let close_start = lower.rfind("</summary>")?;
    if close_start <= open_end {
        return None;
    }
    Some(trimmed.get(open_end + 1..close_start)?.trim().to_owned())
}

pub(super) fn is_details_close(plain: &str) -> bool {
    plain.trim().eq_ignore_ascii_case("</details>")
}

pub(super) fn heading_level_u8(level: HeadingLevel) -> u8 {
    match level {
        HeadingLevel::H1 => 1,
        HeadingLevel::H2 => 2,
        HeadingLevel::H3 => 3,
        HeadingLevel::H4 => 4,
        HeadingLevel::H5 => 5,
        HeadingLevel::H6 => 6,
    }
}

pub(super) fn non_empty_opt(s: &str) -> Option<String> {
    let trimmed = s.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}

pub(in super::super) fn count_code_lines(code: &str) -> u32 {
    if code.is_empty() {
        return 1;
    }
    let trimmed_end = code.trim_end_matches(|c: char| c <= ' ');
    if trimmed_end.is_empty() {
        return 1;
    }
    let newlines = trimmed_end.bytes().filter(|&b| b == b'\n').count();
    u32::try_from(newlines.saturating_add(1)).unwrap_or(u32::MAX)
}
