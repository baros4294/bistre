//! Automated release preparation: conventional commit `SemVer` inference and `CHANGELOG.md` updates.

mod changelog;

use std::path::Path;

use serde::Serialize;

use changelog::classify_commit;
pub use changelog::{infer_release_bump, prepend_changelog_section, render_changelog_section};

use crate::io_util::{read_string_opt, run_cmd, write_string};
use crate::version::{AppVersion, read_app_version, write_app_version};

/// `SemVer` increment inferred from conventional commits since the previous release tag.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum ReleaseBump {
    Major,
    Minor,
    Patch,
}

impl ReleaseBump {
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Major => "major",
            Self::Minor => "minor",
            Self::Patch => "patch",
        }
    }

    pub fn parse(raw: &str) -> Result<Self, String> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "major" => Ok(Self::Major),
            "minor" => Ok(Self::Minor),
            "patch" => Ok(Self::Patch),
            other => Err(format!(
                "invalid `--bump` value `{other}` (expected `major`, `minor`, or `patch`)"
            )),
        }
    }
}

/// Options for `bistre-tool release-prepare`.
#[derive(Debug, Clone, Default)]
pub struct ReleasePrepareOptions {
    pub dry_run: bool,
    pub to_ref: Option<String>,
    pub bump_override: Option<ReleaseBump>,
    pub version_override: Option<String>,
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

fn commit_messages_since(
    repo_root: &Path,
    base_tag: &str,
    to_ref: &str,
) -> Result<Vec<String>, String> {
    let range = format!("{base_tag}..{to_ref}");
    let out = run_cmd(
        "git",
        &["log", "--no-merges", "-z", "--format=%B", &range],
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
        .split('\0')
        .map(str::trim)
        .filter(|entry| !entry.is_empty())
        .map(str::to_owned)
        .collect())
}

fn infer_bump_between(current: &AppVersion, next: &AppVersion) -> ReleaseBump {
    if next.major > current.major {
        ReleaseBump::Major
    } else if next.minor > current.minor {
        ReleaseBump::Minor
    } else {
        ReleaseBump::Patch
    }
}

fn resolve_explicit_version(
    current: &AppVersion,
    explicit: &str,
) -> Result<(AppVersion, ReleaseBump), String> {
    let trimmed = explicit.trim();
    if matches!(trimmed, "major" | "minor" | "patch") {
        return Err(format!(
            "option `--version` expects an explicit `X.Y.Z[-pre]` version, got `{trimmed}` (use `--bump` instead)"
        ));
    }
    let next = current.bumped(trimmed)?;
    let bump = infer_bump_between(current, &next);
    Ok((next, bump))
}

/// Inspects commits since the latest `v*.*.*` tag, computes the next `SemVer` version and
/// `CHANGELOG.md` entry, and applies them when `!opts.dry_run`.
pub fn prepare_release(
    repo_root: &Path,
    opts: &ReleasePrepareOptions,
) -> Result<ReleasePrepareReport, String> {
    if opts.bump_override.is_some() && opts.version_override.is_some() {
        return Err("options `--bump` and `--version` cannot be used together".to_owned());
    }

    let to_ref = opts.to_ref.as_deref().unwrap_or("HEAD");
    let base_tag = latest_release_tag(repo_root, to_ref)?;
    let current = read_app_version(repo_root)?;
    let commits = commit_messages_since(repo_root, &base_tag, to_ref)?;
    let user_facing_commits = commits
        .iter()
        .filter(|c| classify_commit(c).is_some())
        .count();

    let base_semver = base_tag.strip_prefix('v').unwrap_or(&base_tag);
    if opts.version_override.is_none()
        && let Some(tag_ver) = AppVersion::parse(base_semver, current.build)
        && current > tag_ver
    {
        return Ok(no_release_report(
            base_tag,
            &current,
            commits.len(),
            user_facing_commits,
        ));
    }

    let (next, bump) = if let Some(explicit) = opts.version_override.as_deref() {
        resolve_explicit_version(&current, explicit)?
    } else if let Some(override_bump) = opts.bump_override {
        (current.bumped(override_bump.as_str())?, override_bump)
    } else {
        let Some(inferred) = infer_release_bump(&commits) else {
            return Ok(no_release_report(
                base_tag,
                &current,
                commits.len(),
                user_facing_commits,
            ));
        };
        (current.bumped(inferred.as_str())?, inferred)
    };

    let next_tag = format!("v{}", next.semver());
    let section = render_changelog_section(&next_tag, &commits);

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
        total_commits: commits.len(),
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
