//! Automated release preparation: conventional commit `SemVer` inference and `CHANGELOG.md` updates.

use std::fmt::Write as _;
use std::path::Path;

use serde::Serialize;

use crate::io_util::{read_string_opt, run_cmd, write_string};
use crate::version::{AppVersion, read_app_version, write_app_version};

/// `SemVer` increment inferred from conventional commits since the previous release tag.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum ReleaseBump {
    Minor,
    Patch,
}

impl ReleaseBump {
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Minor => "minor",
            Self::Patch => "patch",
        }
    }
}

/// Options for `bistre-tool release-prepare`.
#[derive(Debug, Clone, Default)]
pub struct ReleasePrepareOptions {
    pub dry_run: bool,
    pub to_ref: Option<String>,
}

/// Structured summary returned by `prepare_release`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ReleasePrepareReport {
    pub needs_release: bool,
    pub base_tag: String,
    pub current_version: String,
    pub current_semver: String,
    pub next_version: Option<String>,
    pub next_semver: Option<String>,
    pub bump: Option<ReleaseBump>,
    pub total_commits: usize,
    pub user_facing_commits: usize,
    pub changelog_section: Option<String>,
    pub applied: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CommitCategory {
    Added,
    Fixed,
    Internal,
}

fn classify_subject(subject: &str) -> Option<(CommitCategory, &str)> {
    let trimmed = subject.trim();
    let (prefix, rest) = trimmed.split_once(':')?;
    let desc = rest.trim();
    if desc.is_empty() {
        return None;
    }
    let without_bang = prefix.strip_suffix('!').unwrap_or(prefix);
    let kind = match without_bang.split_once('(') {
        Some((k, scope_rest)) if scope_rest.ends_with(')') => k,
        Some(_) => return None,
        None => without_bang,
    };
    if kind.is_empty() || !kind.bytes().all(|b| b.is_ascii_alphabetic()) {
        return None;
    }
    let category = match kind.to_ascii_lowercase().as_str() {
        "feat" => CommitCategory::Added,
        "fix" => CommitCategory::Fixed,
        "perf" | "refactor" => CommitCategory::Internal,
        _ => return None,
    };
    Some((category, desc))
}

/// Infers `Minor` if any `feat` commit exists, `Patch` if only `fix`/`perf`/`refactor` exist,
/// or `None` when only maintenance (`chore`/`docs`/`ci`/`test`) or unrecognized commits exist.
#[must_use]
pub fn infer_release_bump(subjects: &[String]) -> Option<ReleaseBump> {
    let mut bump: Option<ReleaseBump> = None;
    for subject in subjects {
        match classify_subject(subject) {
            Some((CommitCategory::Added, _)) => return Some(ReleaseBump::Minor),
            Some((CommitCategory::Fixed | CommitCategory::Internal, _)) => {
                bump = Some(ReleaseBump::Patch);
            }
            None => {}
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
/// `Added`, `Fixed`, and `Internal` with zero U+2014 em dashes.
#[must_use]
pub fn render_changelog_section(tag: &str, subjects: &[String]) -> String {
    let mut added = Vec::new();
    let mut fixed = Vec::new();
    let mut internal = Vec::new();
    for subject in subjects {
        let Some((cat, desc)) = classify_subject(subject) else {
            continue;
        };
        let clean = sanitize_changelog_bullet(desc);
        if clean.is_empty() {
            continue;
        }
        match cat {
            CommitCategory::Added => added.push(clean),
            CommitCategory::Fixed => fixed.push(clean),
            CommitCategory::Internal => internal.push(clean),
        }
    }
    let mut out = format!("## {tag}\n");
    for (heading, items) in [
        ("Added", &added),
        ("Fixed", &fixed),
        ("Internal", &internal),
    ] {
        if items.is_empty() {
            continue;
        }
        let _ = write!(out, "\n### {heading}\n\n");
        for item in items {
            let _ = writeln!(out, "- {item}");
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

fn latest_release_tag(repo_root: &Path, to_ref: &str) -> Result<String, String> {
    let out = run_cmd(
        "git",
        &[
            "tag",
            "--merged",
            to_ref,
            "--list",
            "v*.*.*",
            "--sort=-v:refname",
        ],
        repo_root,
    )?;
    if !out.status.success() {
        return Err(format!(
            "git tag --merged {to_ref} failed: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    let stdout = String::from_utf8_lossy(&out.stdout);
    stdout
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .map(str::to_owned)
        .ok_or_else(|| format!("no v*.*.* release tag reachable from `{to_ref}`"))
}

fn commit_subjects_since(
    repo_root: &Path,
    base_tag: &str,
    to_ref: &str,
) -> Result<Vec<String>, String> {
    let range = format!("{base_tag}..{to_ref}");
    let out = run_cmd(
        "git",
        &["log", "--no-merges", "--format=%s", &range],
        repo_root,
    )?;
    if !out.status.success() {
        return Err(format!(
            "git log {range} failed: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    let stdout = String::from_utf8_lossy(&out.stdout);
    Ok(stdout
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .map(str::to_owned)
        .collect())
}

/// Inspects commits since the latest `v*.*.*` tag, computes the next `SemVer` version and
/// `CHANGELOG.md` entry, and applies them when `!opts.dry_run`.
pub fn prepare_release(
    repo_root: &Path,
    opts: &ReleasePrepareOptions,
) -> Result<ReleasePrepareReport, String> {
    let to_ref = opts.to_ref.as_deref().unwrap_or("HEAD");
    let base_tag = latest_release_tag(repo_root, to_ref)?;
    let current = read_app_version(repo_root)?;
    let subjects = commit_subjects_since(repo_root, &base_tag, to_ref)?;
    let user_facing_commits = subjects
        .iter()
        .filter(|s| classify_subject(s).is_some())
        .count();

    let base_semver = base_tag.strip_prefix('v').unwrap_or(&base_tag);
    if let Some(tag_ver) = AppVersion::parse(base_semver, current.build)
        && current > tag_ver
    {
        return Ok(no_release_report(
            base_tag,
            &current,
            subjects.len(),
            user_facing_commits,
        ));
    }

    let Some(bump) = infer_release_bump(&subjects) else {
        return Ok(no_release_report(
            base_tag,
            &current,
            subjects.len(),
            user_facing_commits,
        ));
    };

    let next = current.bumped(bump.as_str())?;
    let next_tag = format!("v{}", next.semver());
    let section = render_changelog_section(&next_tag, &subjects);

    if !opts.dry_run {
        write_app_version(repo_root, &next)?;
        let changelog_path = repo_root.join("CHANGELOG.md");
        let existing = read_string_opt(&changelog_path).unwrap_or_default();
        let updated = prepend_changelog_section(&existing, &next_tag, &section);
        write_string(&changelog_path, &updated)?;
    }

    Ok(ReleasePrepareReport {
        needs_release: true,
        base_tag,
        current_version: current.to_string(),
        current_semver: current.semver(),
        next_version: Some(next.to_string()),
        next_semver: Some(next.semver()),
        bump: Some(bump),
        total_commits: subjects.len(),
        user_facing_commits,
        changelog_section: Some(section),
        applied: !opts.dry_run,
    })
}

fn no_release_report(
    base_tag: String,
    current: &AppVersion,
    total_commits: usize,
    user_facing_commits: usize,
) -> ReleasePrepareReport {
    ReleasePrepareReport {
        needs_release: false,
        base_tag,
        current_version: current.to_string(),
        current_semver: current.semver(),
        next_version: None,
        next_semver: None,
        bump: None,
        total_commits,
        user_facing_commits,
        changelog_section: None,
        applied: false,
    }
}
