//! Version parity verifiers for all versioned repository surfaces.

use std::path::Path;

use crate::Finding;
use crate::io_util::read_string_opt;
use crate::scan_util::{line_number_at, resolve_re};
use crate::version::{AppVersion, extract_pubspec_version, extract_workspace_version};

use super::{
    INNO_VERSION_RE, METAINFO_RELEASE_VER_RE, README_ANCHORS, SurfaceKind, VERSION_SURFACES,
    push_version_error,
};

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
    let Some(re) = resolve_re(&INNO_VERSION_RE, "INNO_VERSION_RE", findings) else {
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
            line_number_at(text, m.start()),
            format!(
                "`#define MyAppVersion` ({}) in {rel} differs from Cargo.toml ({expected_sem}).",
                m.as_str()
            ),
        );
    }
}

fn verify_metainfo(rel: &str, text: &str, expected_sem: &str, findings: &mut Vec<Finding>) {
    let Some(re) = resolve_re(
        &METAINFO_RELEASE_VER_RE,
        "METAINFO_RELEASE_VER_RE",
        findings,
    ) else {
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
        let re = match anchor.re.as_ref() {
            Ok(compiled) => compiled,
            Err(err) => {
                findings.push(Finding::error(
                    "tools/bistre-tool",
                    1,
                    "internal-regex",
                    format!("Static regex for README {} failed: {err}", anchor.label),
                    "Fix the invalid regex pattern in `tools/bistre-tool`.",
                ));
                continue;
            }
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
                    line_number_at(text, m.start()),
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
