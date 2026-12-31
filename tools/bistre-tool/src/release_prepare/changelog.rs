//! Conventional commit classification, `SemVer` bump inference, and `CHANGELOG.md` rendering.

use super::ReleaseBump;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum CommitCategory {
    Breaking,
    Added,
    Fixed,
    Internal,
}

fn has_breaking_change_footer(body: &str) -> bool {
    body.lines().any(|line| {
        let trimmed = line.trim_start();
        trimmed.starts_with("BREAKING CHANGE:") || trimmed.starts_with("BREAKING-CHANGE:")
    })
}

pub(super) fn classify_commit(message: &str) -> Option<(CommitCategory, &str)> {
    let trimmed = message.trim();
    if trimmed.is_empty() {
        return None;
    }
    let (subject, body) = match trimmed.split_once('\n') {
        Some((s, b)) => (s.trim(), b),
        None => (trimmed, ""),
    };
    let footer_breaking = has_breaking_change_footer(body);

    let Some((prefix, rest)) = subject.split_once(':') else {
        return footer_breaking.then_some((CommitCategory::Breaking, subject));
    };
    let desc = rest.trim();
    if desc.is_empty() {
        return None;
    }
    let (without_bang, has_bang) = match prefix.strip_suffix('!') {
        Some(p) => (p, true),
        None => (prefix, false),
    };
    let kind = match without_bang.split_once('(') {
        Some((k, scope_rest)) if scope_rest.ends_with(')') => k,
        Some(_) => return footer_breaking.then_some((CommitCategory::Breaking, subject)),
        None => without_bang,
    };
    if kind.is_empty() || !kind.bytes().all(|b| b.is_ascii_alphabetic()) {
        return footer_breaking.then_some((CommitCategory::Breaking, subject));
    }
    if has_bang || footer_breaking {
        return Some((CommitCategory::Breaking, desc));
    }
    let category = match kind.to_ascii_lowercase().as_str() {
        "feat" => CommitCategory::Added,
        "fix" => CommitCategory::Fixed,
        "perf" | "refactor" => CommitCategory::Internal,
        _ => return None,
    };
    Some((category, desc))
}

/// Infers `Major` if any breaking commit (`!:` or `BREAKING CHANGE:` / `BREAKING-CHANGE:` footer)
/// exists, `Minor` if any `feat` commit exists, `Patch` if only `fix`/`perf`/`refactor` exist,
/// or `None` when only maintenance (`chore`/`docs`/`ci`/`test`) or unrecognized commits exist.
#[must_use]
pub fn infer_release_bump(commits: &[String]) -> Option<ReleaseBump> {
    let mut bump: Option<ReleaseBump> = None;
    for commit in commits {
        match classify_commit(commit) {
            Some((CommitCategory::Breaking, _)) => return Some(ReleaseBump::Major),
            Some((CommitCategory::Added, _)) => {
                bump = Some(ReleaseBump::Minor);
            }
            Some((CommitCategory::Fixed | CommitCategory::Internal, _)) if bump.is_none() => {
                bump = Some(ReleaseBump::Patch);
            }
            Some((CommitCategory::Fixed | CommitCategory::Internal, _)) | None => {}
        }
    }
    bump
}

fn sanitize_changelog_bullet(raw: &str) -> String {
    let em_dash = char::from_u32(0x2014).unwrap_or('-');
    let mut out = String::with_capacity(raw.len());
    let mut prev_space = false;
    for ch in raw.trim().chars() {
        if ch == em_dash {
            if !prev_space && !out.is_empty() {
                out.push(' ');
            }
            out.push('-');
            out.push(' ');
            prev_space = true;
        } else if ch.is_whitespace() {
            if !prev_space && !out.is_empty() {
                out.push(' ');
                prev_space = true;
            }
        } else {
            out.push(ch);
            prev_space = false;
        }
    }
    out.trim().to_owned()
}

/// Renders a deterministic minimal-markdown `## vX.Y.Z` changelog section grouped by
/// `Breaking Changes`, `Added`, `Fixed`, and `Internal` with zero U+2014 em dashes.
#[must_use]
pub fn render_changelog_section(tag: &str, commits: &[String]) -> String {
    let mut breaking = Vec::new();
    let mut added = Vec::new();
    let mut fixed = Vec::new();
    let mut internal = Vec::new();
    for commit in commits {
        let Some((cat, desc)) = classify_commit(commit) else {
            continue;
        };
        let clean = sanitize_changelog_bullet(desc);
        if clean.is_empty() {
            continue;
        }
        match cat {
            CommitCategory::Breaking => breaking.push(clean),
            CommitCategory::Added => added.push(clean),
            CommitCategory::Fixed => fixed.push(clean),
            CommitCategory::Internal => internal.push(clean),
        }
    }
    let mut out = format!("## {tag}\n");
    for (heading, items) in [
        ("Breaking Changes", &breaking),
        ("Added", &added),
        ("Fixed", &fixed),
        ("Internal", &internal),
    ] {
        if items.is_empty() {
            continue;
        }
        crate::scan_util::push_fmt(&mut out, format_args!("\n### {heading}\n\n"));
        for item in items {
            crate::scan_util::push_fmt(&mut out, format_args!("- {item}\n"));
        }
    }
    out.trim_end().to_owned()
}

/// Prepends `section` to `CHANGELOG.md` before the first `## ` heading, replacing an
/// existing `## <tag>` section idempotently when already present.
#[must_use]
pub fn prepend_changelog_section(existing: &str, tag: &str, section: &str) -> String {
    let normalized = existing.replace("\r\n", "\n");
    let target_heading = format!("## {}", tag.trim()).to_ascii_lowercase();
    let lines: Vec<&str> = normalized.lines().collect();

    if let Some(start) = lines
        .iter()
        .position(|line| line.trim().to_ascii_lowercase() == target_heading)
    {
        let end = lines
            .iter()
            .enumerate()
            .skip(start + 1)
            .find_map(|(idx, line)| line.starts_with("## ").then_some(idx))
            .unwrap_or(lines.len());
        let prefix = lines.get(..start).unwrap_or_default().join("\n");
        let suffix = lines.get(end..).unwrap_or_default().join("\n");
        return join_changelog_parts(&prefix, section, &suffix);
    }

    if let Some(first_release) = lines.iter().position(|line| line.starts_with("## ")) {
        let prefix = lines.get(..first_release).unwrap_or_default().join("\n");
        let suffix = lines.get(first_release..).unwrap_or_default().join("\n");
        return join_changelog_parts(&prefix, section, &suffix);
    }

    let trimmed = normalized.trim();
    if trimmed.is_empty() {
        format!("# Changelog\n\n{}\n", section.trim())
    } else {
        format!("{trimmed}\n\n{}\n", section.trim())
    }
}

fn join_changelog_parts(prefix: &str, section: &str, suffix: &str) -> String {
    let mut out = String::new();
    let p = prefix.trim_end();
    if !p.is_empty() {
        out.push_str(p);
        out.push_str("\n\n");
    }
    out.push_str(section.trim());
    let s = suffix.trim_start();
    if !s.is_empty() {
        out.push_str("\n\n");
        out.push_str(s);
    }
    if !out.ends_with('\n') {
        out.push('\n');
    }
    out
}
