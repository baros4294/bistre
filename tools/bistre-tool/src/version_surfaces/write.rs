//! Version propagation writers for all versioned repository surfaces.

use std::fmt::Write as _;
use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

use crate::io_util::{read_string_opt, write_string};
use crate::version::AppVersion;

use super::{
    INNO_VERSION_RE, METAINFO_RELEASE_VER_RE, README_ANCHORS, SurfaceKind, VERSION_SURFACES,
    compile_re, line_eol,
};

static CARGO_LOCK_PKG_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile_re(r#"(name = "bistre-[a-z-]+"\r?\nversion = )"([^"]+)""#));

/// Computes and validates updated contents for all versioned surfaces in memory first, then
/// writes modified files so partial updates cannot occur on malformed or missing surfaces.
pub(crate) fn write_all_version_surfaces(
    repo_root: &Path,
    next: &AppVersion,
    utc_date: &str,
) -> Result<(), String> {
    let next_sem = next.semver();
    let next_full = next.to_string();
    let mut staged_writes: Vec<(&'static str, String)> = Vec::with_capacity(VERSION_SURFACES.len());

    for &(rel_path, kind, required) in VERSION_SURFACES {
        let Some(existing) = read_string_opt(&repo_root.join(rel_path)) else {
            if required {
                return Err(format!("failed to read {rel_path}"));
            }
            continue;
        };
        let updated = match kind {
            SurfaceKind::CargoToml => replace_workspace_version(&existing, &next_sem)?,
            SurfaceKind::CargoLock => replace_cargo_lock_versions(&existing, &next_sem)?,
            SurfaceKind::PubspecYaml => replace_pubspec_version(&existing, &next_full)?,
            SurfaceKind::InnoSetup => replace_inno_version(&existing, &next_sem)?,
            SurfaceKind::LinuxMetainfo => sync_metainfo_release(&existing, &next_sem, utc_date)?,
            SurfaceKind::Readme => sync_readme_versions(&existing, &next_sem)?,
        };
        if updated != existing {
            staged_writes.push((rel_path, updated));
        }
    }

    for (rel_path, content) in staged_writes {
        write_string(&repo_root.join(rel_path), &content)?;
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
            write!(out, "version = \"{next_sem}\"{}", line_eol(line))
                .map_err(|e| format!("failed to format Cargo.toml version: {e}"))?;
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

fn replace_cargo_lock_versions(lock: &str, next_sem: &str) -> Result<String, String> {
    let re = CARGO_LOCK_PKG_RE
        .as_ref()
        .ok_or_else(|| "failed to compile Cargo.lock regex".to_owned())?;
    Ok(re
        .replace_all(lock, format!(r#"${{1}}"{next_sem}""#))
        .into_owned())
}

fn replace_pubspec_version(pubspec: &str, next_full: &str) -> Result<String, String> {
    let mut replaced = false;
    let mut out = String::with_capacity(pubspec.len() + 16);
    for line in pubspec.split_inclusive('\n') {
        if !replaced && line.trim_start().starts_with("version:") {
            write!(out, "version: {next_full}{}", line_eol(line))
                .map_err(|e| format!("failed to format pubspec.yaml version: {e}"))?;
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

fn replace_inno_version(iss: &str, next_sem: &str) -> Result<String, String> {
    let re = INNO_VERSION_RE
        .as_ref()
        .ok_or_else(|| "failed to compile bistre.iss regex".to_owned())?;
    if !re.is_match(iss) {
        return Err("could not find `#define MyAppVersion` in packaging/windows/bistre.iss".into());
    }
    Ok(re
        .replace(iss, format!(r#"${{1}}"{next_sem}""#))
        .into_owned())
}

fn sync_metainfo_release(xml: &str, next_sem: &str, utc_date: &str) -> Result<String, String> {
    let re = METAINFO_RELEASE_VER_RE
        .as_ref()
        .ok_or_else(|| "failed to compile metainfo release regex".to_owned())?;
    let lines: Vec<&str> = xml.split_inclusive('\n').collect();
    let Some(open_idx) = lines.iter().position(|l| l.trim() == "<releases>") else {
        return Err(
            "missing <releases> block in packaging/linux/dev.bistre.bistre_app.metainfo.xml".into(),
        );
    };
    let Some(rel_close) = lines
        .get(open_idx + 1..)
        .and_then(|rest| rest.iter().position(|l| l.trim() == "</releases>"))
    else {
        return Err(
            "missing </releases> closing tag in packaging/linux/dev.bistre.bistre_app.metainfo.xml"
                .into(),
        );
    };
    let close_idx = open_idx + 1 + rel_close;
    let eol = lines.get(open_idx).map_or("\n", |line| line_eol(line));
    let indent = detect_release_indent(lines.get(open_idx..close_idx).unwrap_or_default());

    let mut out = String::with_capacity(xml.len() + 64);
    for line in lines.get(..=open_idx).unwrap_or_default() {
        out.push_str(line);
    }
    write!(
        out,
        "{indent}<release version=\"{next_sem}\" date=\"{utc_date}\" />{eol}"
    )
    .map_err(|e| format!("failed to format metainfo.xml release: {e}"))?;
    for line in lines.get(open_idx + 1..close_idx).unwrap_or_default() {
        let same_ver = re
            .captures(line)
            .and_then(|c| c.get(1))
            .is_some_and(|m| m.as_str() == next_sem);
        if !same_ver {
            out.push_str(line);
        }
    }
    for line in lines.get(close_idx..).unwrap_or_default() {
        out.push_str(line);
    }
    Ok(out)
}

fn detect_release_indent(releases_slice: &[&str]) -> String {
    for line in releases_slice.iter().skip(1) {
        if line.trim_start().starts_with("<release")
            && let Some(ws) = line.get(..(line.len() - line.trim_start().len()))
        {
            return ws.to_owned();
        }
    }
    if let Some(open) = releases_slice.first()
        && let Some(ws) = open.get(..(open.len() - open.trim_start().len()))
    {
        return format!("{ws}  ");
    }
    "    ".to_owned()
}

fn sync_readme_versions(readme: &str, next_sem: &str) -> Result<String, String> {
    let mut current = readme.to_owned();
    let replacement = format!("${{1}}{next_sem}${{3}}");
    for anchor in README_ANCHORS.iter() {
        let re = anchor
            .re
            .as_ref()
            .ok_or_else(|| format!("failed to compile README regex for {}", anchor.label))?;
        if !re.is_match(&current) {
            return Err(format!("could not find {} in README.md", anchor.label));
        }
        current = re.replace_all(&current, replacement.as_str()).into_owned();
    }
    Ok(current)
}
