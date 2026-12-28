//! Declarative version propagation and verification across all versioned repository surfaces.

use std::fmt::Write as _;
use std::path::Path;
use std::sync::LazyLock;
use std::time::{SystemTime, UNIX_EPOCH};

use regex_lite::Regex;

use crate::Finding;
use crate::io_util::{read_string_opt, write_string};
use crate::version::{AppVersion, extract_pubspec_version, extract_workspace_version};

const VERSION_SYNC_FIX_HINT: &str = "Sync all versioned manifests, installers, AppStream metadata, and README links via `just bump` (see `docs/CI_AND_RELEASE.md` Versioning).";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SurfaceKind {
    CargoToml,
    CargoLock,
    PubspecYaml,
    InnoSetup,
    LinuxMetainfo,
    Readme,
}

const VERSION_SURFACES: &[(&str, SurfaceKind, bool)] = &[
    ("Cargo.toml", SurfaceKind::CargoToml, true),
    ("Cargo.lock", SurfaceKind::CargoLock, false),
    (
        "apps/bistre_app/pubspec.yaml",
        SurfaceKind::PubspecYaml,
        true,
    ),
    ("packaging/windows/bistre.iss", SurfaceKind::InnoSetup, true),
    (
        "packaging/linux/dev.bistre.bistre_app.metainfo.xml",
        SurfaceKind::LinuxMetainfo,
        true,
    ),
    ("README.md", SurfaceKind::Readme, true),
];

struct ReadmeAnchor {
    label: &'static str,
    re: Option<Regex>,
}

fn compile_re(pattern: &str) -> Option<Regex> {
    match Regex::new(pattern) {
        Ok(re) => Some(re),
        Err(_) => None,
    }
}

fn push_version_error(
    findings: &mut Vec<Finding>,
    file: &str,
    line: usize,
    message: impl Into<String>,
) {
    findings.push(Finding::error(
        file,
        line,
        "version-sync",
        message,
        VERSION_SYNC_FIX_HINT,
    ));
}

static CARGO_LOCK_PKG_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile_re(r#"(name = "bistre-[a-z-]+"\r?\nversion = )"([^"]+)""#));

static INNO_VERSION_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile_re(r#"(#define\s+MyAppVersion\s+)"([^"]+)""#));

static METAINFO_RELEASE_VER_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile_re(r#"<release\b[^>]*\bversion="([^"]+)""#));

static README_ANCHORS: LazyLock<[ReadmeAnchor; 5]> = LazyLock::new(|| {
    const SEM: &str = r"[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.]+)?";
    let defs: [(&'static str, String); 5] = [
        (
            "release download tag URL",
            format!(r"(releases/download/v)({SEM})(/)"),
        ),
        (
            "release download asset filename",
            format!(r"(releases/download/v{SEM}/bistre-v)({SEM})(-(?:windows|linux|android)-)"),
        ),
        (
            "header changelog version link",
            format!(
                r#"((?:<a href="CHANGELOG\.md">|\[)v)({SEM})( Changelog(?:</a>|\]\(CHANGELOG\.md\)))"#
            ),
        ),
        (
            "Platform ABI policy heading",
            format!(r"(Platform ABI policy \(v)({SEM})(\))"),
        ),
        (
            "Platform ABI policy unsupported notice",
            format!(r"(unsupported in v)({SEM})(\.)"),
        ),
    ];
    defs.map(|(label, pat)| ReadmeAnchor {
        label,
        re: compile_re(&pat),
    })
});

/// Returns today's UTC date formatted as `YYYY-MM-DD`.
pub(crate) fn current_utc_date() -> Result<String, String> {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|err| format!("system clock before UNIX_EPOCH: {err}"))?
        .as_secs();
    let days = i64::try_from(secs / 86_400)
        .map_err(|err| format!("UTC day count overflowed i64: {err}"))?;
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if month <= 2 { y + 1 } else { y };
    Ok(format!("{year:04}-{month:02}-{day:02}"))
}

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

/// Verifies `README.md` Rust, Flutter, and Android NDK versions match `rust-toolchain.toml`
/// and `.github/workflows/ci.yml`.
pub(crate) fn check_readme_toolchain_parity(repo_root: &Path, findings: &mut Vec<Finding>) {
    crate::doc_checks::verify_readme_toolchain_parity(repo_root, findings);
}

/// Verifies every required versioned surface matches `Cargo.toml` `[workspace.package] version`.
pub(crate) fn verify_all_version_surfaces(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(cargo_toml) = read_string_opt(&repo_root.join("Cargo.toml")) else {
        push_version_error(findings, "Cargo.toml", 1, "Missing root Cargo.toml.");
        return;
    };
    let Some(expected_sem) = extract_workspace_version(&cargo_toml) else {
        push_version_error(
            findings,
            "Cargo.toml",
            1,
            "Missing [workspace.package] version in Cargo.toml.",
        );
        return;
    };
    if AppVersion::parse(&expected_sem, 0).is_none() {
        push_version_error(
            findings,
            "Cargo.toml",
            1,
            format!("Invalid SemVer version in Cargo.toml: `{expected_sem}`."),
        );
        return;
    }

    for &(rel_path, kind, required) in VERSION_SURFACES {
        if !required || kind == SurfaceKind::CargoToml {
            continue;
        }
        let Some(text) = read_string_opt(&repo_root.join(rel_path)) else {
            push_version_error(findings, rel_path, 1, format!("Missing {rel_path}."));
            continue;
        };
        match kind {
            SurfaceKind::CargoToml | SurfaceKind::CargoLock => {}
            SurfaceKind::PubspecYaml => verify_pubspec(rel_path, &text, &expected_sem, findings),
            SurfaceKind::InnoSetup => verify_inno(rel_path, &text, &expected_sem, findings),
            SurfaceKind::LinuxMetainfo => verify_metainfo(rel_path, &text, &expected_sem, findings),
            SurfaceKind::Readme => verify_readme(rel_path, &text, &expected_sem, findings),
        }
    }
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

fn verify_pubspec(rel: &str, text: &str, expected_sem: &str, findings: &mut Vec<Finding>) {
    match extract_pubspec_version(text) {
        Some((pub_ver, _)) if pub_ver == expected_sem => {}
        Some((pub_ver, _)) => {
            let line = text
                .lines()
                .enumerate()
                .find_map(|(i, l)| l.trim_start().starts_with("version:").then_some(i + 1))
                .unwrap_or(1);
            push_version_error(
                findings,
                rel,
                line,
                format!("Cargo.toml ({expected_sem}) and {rel} ({pub_ver}) differ."),
            );
        }
        None => push_version_error(findings, rel, 1, format!("Missing version in {rel}.")),
    }
}

fn verify_inno(rel: &str, text: &str, expected_sem: &str, findings: &mut Vec<Finding>) {
    let Some(re) = INNO_VERSION_RE.as_ref() else {
        return;
    };
    let Some(caps) = re.captures(text) else {
        push_version_error(
            findings,
            rel,
            1,
            format!("Missing `#define MyAppVersion` in {rel}."),
        );
        return;
    };
    if let Some(m) = caps.get(2)
        && m.as_str() != expected_sem
    {
        push_version_error(
            findings,
            rel,
            line_number_at_offset(text, m.start()),
            format!(
                "`#define MyAppVersion` ({}) in {rel} differs from Cargo.toml ({expected_sem}).",
                m.as_str()
            ),
        );
    }
}

fn verify_metainfo(rel: &str, text: &str, expected_sem: &str, findings: &mut Vec<Finding>) {
    let Some(re) = METAINFO_RELEASE_VER_RE.as_ref() else {
        return;
    };
    let mut in_releases = false;
    let mut releases_line = 1_usize;
    for (idx, line) in text.lines().enumerate() {
        let trimmed = line.trim();
        if trimmed == "<releases>" {
            in_releases = true;
            releases_line = idx + 1;
        } else if in_releases && trimmed == "</releases>" {
            break;
        } else if in_releases && let Some(m) = re.captures(line).and_then(|c| c.get(1)) {
            if m.as_str() != expected_sem {
                push_version_error(
                    findings,
                    rel,
                    idx + 1,
                    format!(
                        "Top AppStream `<release>` version ({}) in {rel} differs from Cargo.toml ({expected_sem}).",
                        m.as_str()
                    ),
                );
            }
            return;
        }
    }
    push_version_error(
        findings,
        rel,
        releases_line,
        format!("Missing `<release version=\"...\">` inside `<releases>` in {rel}."),
    );
}

fn verify_readme(rel: &str, text: &str, expected_sem: &str, findings: &mut Vec<Finding>) {
    for anchor in README_ANCHORS.iter() {
        let Some(re) = anchor.re.as_ref() else {
            continue;
        };
        let mut matched_any = false;
        for caps in re.captures_iter(text) {
            matched_any = true;
            if let Some(m) = caps.get(2)
                && m.as_str() != expected_sem
            {
                push_version_error(
                    findings,
                    rel,
                    line_number_at_offset(text, m.start()),
                    format!(
                        "README {} references v{}, expected v{expected_sem} (from Cargo.toml).",
                        anchor.label,
                        m.as_str()
                    ),
                );
            }
        }
        if !matched_any {
            push_version_error(
                findings,
                rel,
                1,
                format!("Missing {} in {rel}.", anchor.label),
            );
        }
    }
}

fn line_eol(line: &str) -> &'static str {
    if line.ends_with("\r\n") {
        "\r\n"
    } else if line.ends_with('\n') {
        "\n"
    } else {
        ""
    }
}

fn line_number_at_offset(text: &str, byte_offset: usize) -> usize {
    text.get(..byte_offset).map_or(1, |prefix| {
        prefix.bytes().filter(|&b| b == b'\n').count() + 1
    })
}
