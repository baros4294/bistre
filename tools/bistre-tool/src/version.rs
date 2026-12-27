//! Unified application version reader and bumper (`Cargo.toml` = `apps/bistre_app/pubspec.yaml`).

use std::cmp::Ordering;
use std::fmt::{self, Write as _};
use std::path::Path;

use regex_lite::Regex;

use crate::io_util::{read_string_opt, write_string};
pub use crate::release_prepare::{
    ReleaseBump, ReleasePrepareOptions, ReleasePrepareReport, infer_release_bump, prepare_release,
    prepend_changelog_section, render_changelog_section,
};

/// Unified `SemVer` 2.0.0 version plus monotonic Android build number (`versionCode`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AppVersion {
    pub major: u64,
    pub minor: u64,
    pub patch: u64,
    pub build: u64,
    pub pre_release: Option<String>,
}

impl AppVersion {
    /// Parses `X.Y.Z` or `X.Y.Z-prerelease` (`SemVer` 2.0.0); returns `None` on invalid input.
    #[must_use]
    pub fn parse(text: &str, build: u64) -> Option<Self> {
        let trimmed = text.trim();
        let (core, pre) = match trimmed.split_once('-') {
            Some((c, p)) => (c, Some(p)),
            None => (trimmed, None),
        };
        let mut parts = core.split('.');
        let Ok(major) = parts.next()?.parse::<u64>() else {
            return None;
        };
        let Ok(minor) = parts.next()?.parse::<u64>() else {
            return None;
        };
        let Ok(patch) = parts.next()?.parse::<u64>() else {
            return None;
        };
        if parts.next().is_some() {
            return None;
        }
        if let Some(p) = pre {
            if p.is_empty() {
                return None;
            }
            for ident in p.split('.') {
                if ident.is_empty()
                    || !ident.bytes().all(|b| b.is_ascii_alphanumeric())
                    || (ident.len() > 1
                        && ident.starts_with('0')
                        && ident.bytes().all(|b| b.is_ascii_digit()))
                {
                    return None;
                }
            }
        }
        Some(Self {
            major,
            minor,
            patch,
            build,
            pre_release: pre.map(str::to_owned),
        })
    }

    #[must_use]
    pub fn semver(&self) -> String {
        match &self.pre_release {
            Some(pre) => format!("{}.{}.{}-{pre}", self.major, self.minor, self.patch),
            None => format!("{}.{}.{}", self.major, self.minor, self.patch),
        }
    }

    /// Computes the next `patch`, `minor`, `major`, or explicit `X.Y.Z[-pre]` version.
    pub fn bumped(&self, part: &str) -> Result<Self, String> {
        match part {
            "major" => Ok(Self {
                major: self.major + 1,
                minor: 0,
                patch: 0,
                build: self.build + 1,
                pre_release: None,
            }),
            "minor" => Ok(Self {
                major: self.major,
                minor: self.minor + 1,
                patch: 0,
                build: self.build + 1,
                pre_release: None,
            }),
            "patch" => Ok(Self {
                major: self.major,
                minor: self.minor,
                patch: self.patch + 1,
                build: self.build + 1,
                pre_release: None,
            }),
            explicit => {
                let next = Self::parse(explicit, self.build + 1)
                    .ok_or_else(|| format!("invalid version or bump part: `{explicit}`"))?;
                if next.cmp(self) != Ordering::Greater {
                    return Err(format!(
                        "target version `{}` must be greater than current `{}`",
                        next.semver(),
                        self.semver()
                    ));
                }
                Ok(next)
            }
        }
    }
}

impl Ord for AppVersion {
    fn cmp(&self, other: &Self) -> Ordering {
        (self.major, self.minor, self.patch)
            .cmp(&(other.major, other.minor, other.patch))
            .then_with(|| match (&self.pre_release, &other.pre_release) {
                (None, None) => Ordering::Equal,
                (None, Some(_)) => Ordering::Greater,
                (Some(_), None) => Ordering::Less,
                (Some(a), Some(b)) => compare_prerelease(a, b),
            })
    }
}

impl PartialOrd for AppVersion {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl fmt::Display for AppVersion {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}+{}", self.semver(), self.build)
    }
}

fn compare_prerelease(a: &str, b: &str) -> Ordering {
    let a_parts: Vec<&str> = a.split('.').collect();
    let b_parts: Vec<&str> = b.split('.').collect();
    for (ai, bi) in a_parts.iter().zip(b_parts.iter()) {
        if ai == bi {
            continue;
        }
        return match (ai.parse::<u64>(), bi.parse::<u64>()) {
            (Ok(an), Ok(bn)) => an.cmp(&bn),
            (Ok(_), Err(_)) => Ordering::Less,
            (Err(_), Ok(_)) => Ordering::Greater,
            (Err(_), Err(_)) => ai.cmp(bi),
        };
    }
    a_parts.len().cmp(&b_parts.len())
}

/// Parses and cross-checks `Cargo.toml` and `apps/bistre_app/pubspec.yaml` versions.
pub fn parse_app_version(cargo_toml: &str, pubspec: &str) -> Result<AppVersion, String> {
    let cargo_ver = extract_workspace_version(cargo_toml)
        .ok_or_else(|| "missing [workspace.package] version in Cargo.toml".to_owned())?;
    let (pub_ver, build) = extract_pubspec_version(pubspec)
        .ok_or_else(|| "missing version in apps/bistre_app/pubspec.yaml".to_owned())?;
    if cargo_ver != pub_ver {
        return Err(format!(
            "Cargo.toml ({cargo_ver}) and apps/bistre_app/pubspec.yaml ({pub_ver}) differ"
        ));
    }
    AppVersion::parse(&cargo_ver, build)
        .ok_or_else(|| format!("invalid SemVer version: `{cargo_ver}`"))
}

fn extract_workspace_version(cargo_toml: &str) -> Option<String> {
    let mut in_ws_pkg = false;
    for line in cargo_toml.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with('[') {
            in_ws_pkg = trimmed == "[workspace.package]";
            continue;
        }
        if in_ws_pkg
            && let Some(rest) = trimmed.strip_prefix("version")
            && let Some(val) = rest.trim_start().strip_prefix('=')
        {
            let cleaned = val.trim().trim_matches('"');
            return Some(cleaned.to_owned());
        }
    }
    None
}

fn extract_pubspec_version(pubspec: &str) -> Option<(String, u64)> {
    for line in pubspec.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("version:") {
            let raw = rest.trim();
            let (ver, build_str) = match raw.split_once('+') {
                Some((v, b)) => (v, b),
                None => (raw, "0"),
            };
            let Ok(build) = build_str.parse::<u64>() else {
                return None;
            };
            return Some((ver.to_owned(), build));
        }
    }
    None
}

pub fn read_app_version(repo_root: &Path) -> Result<AppVersion, String> {
    let cargo = read_string_opt(&repo_root.join("Cargo.toml"))
        .ok_or_else(|| "failed to read Cargo.toml".to_owned())?;
    let pubspec = read_string_opt(&repo_root.join("apps/bistre_app/pubspec.yaml"))
        .ok_or_else(|| "failed to read apps/bistre_app/pubspec.yaml".to_owned())?;
    parse_app_version(&cargo, &pubspec)
}

pub fn write_app_version(repo_root: &Path, next: &AppVersion) -> Result<(), String> {
    let current = read_app_version(repo_root)?;
    let cur_sem = current.semver();
    let next_sem = next.semver();

    // 1. Cargo.toml
    let cargo_path = repo_root.join("Cargo.toml");
    let cargo =
        read_string_opt(&cargo_path).ok_or_else(|| "failed to read Cargo.toml".to_owned())?;
    let updated_cargo = replace_workspace_version(&cargo, &next_sem)?;
    write_string(&cargo_path, &updated_cargo)?;

    // 2. Cargo.lock (own bistre-* workspace packages)
    let lock_path = repo_root.join("Cargo.lock");
    if let Some(lock) = read_string_opt(&lock_path) {
        let pattern = format!(
            r#"(name = "bistre-[a-z-]+"\r?\nversion = )"{}""#,
            regex_lite::escape(&cur_sem)
        );
        if let Ok(re) = Regex::new(&pattern) {
            let replaced = re.replace_all(&lock, format!(r#"${{1}}"{next_sem}""#));
            if replaced.as_ref() != lock {
                write_string(&lock_path, replaced.as_ref())?;
            }
        }
    }

    // 3. apps/bistre_app/pubspec.yaml
    let pub_path = repo_root.join("apps/bistre_app/pubspec.yaml");
    let pubspec = read_string_opt(&pub_path)
        .ok_or_else(|| "failed to read apps/bistre_app/pubspec.yaml".to_owned())?;
    let updated_pub = replace_pubspec_version(&pubspec, &next.to_string())?;
    write_string(&pub_path, &updated_pub)?;

    // 4. packaging/windows/bistre.iss
    let iss_path = repo_root.join("packaging/windows/bistre.iss");
    if let Some(iss) = read_string_opt(&iss_path)
        && let Ok(re) = Regex::new(r#"(#define MyAppVersion )"[^"]+""#)
    {
        let updated = re.replace(&iss, format!(r#"${{1}}"{next_sem}""#));
        if updated.as_ref() != iss {
            write_string(&iss_path, updated.as_ref())?;
        }
    }

    Ok(())
}

fn replace_workspace_version(cargo_toml: &str, next_sem: &str) -> Result<String, String> {
    let mut in_ws_pkg = false;
    let mut replaced = false;
    let mut out = String::with_capacity(cargo_toml.len() + 16);
    for line in cargo_toml.split_inclusive('\n') {
        let trimmed = line.trim();
        if trimmed.starts_with('[') {
            in_ws_pkg = trimmed == "[workspace.package]";
        } else if in_ws_pkg && !replaced && trimmed.starts_with("version") && trimmed.contains('=')
        {
            let eol = if line.ends_with("\r\n") { "\r\n" } else { "\n" };
            let _ = write!(out, "version = \"{next_sem}\"{eol}");
            replaced = true;
            continue;
        }
        out.push_str(line);
    }
    if !replaced {
        return Err("could not update [workspace.package] version in Cargo.toml".into());
    }
    Ok(out)
}

fn replace_pubspec_version(pubspec: &str, next_full: &str) -> Result<String, String> {
    let mut replaced = false;
    let mut out = String::with_capacity(pubspec.len() + 16);
    for line in pubspec.split_inclusive('\n') {
        if !replaced && line.trim_start().starts_with("version:") {
            let eol = if line.ends_with("\r\n") { "\r\n" } else { "\n" };
            let _ = write!(out, "version: {next_full}{eol}");
            replaced = true;
            continue;
        }
        out.push_str(line);
    }
    if !replaced {
        return Err("could not update version in apps/bistre_app/pubspec.yaml".into());
    }
    Ok(out)
}
