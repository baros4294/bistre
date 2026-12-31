//! Version parity verifiers for all versioned repository surfaces.

use crate::Finding;
use crate::scan_util::{line_number_at, resolve_re};
use crate::version::{AppVersion, extract_pubspec_version, extract_workspace_version};
use crate::workspace::WorkspaceIndex;

use super::{
    INNO_VERSION_RE, METAINFO_RELEASE_VER_RE, README_ANCHORS, SurfaceKind, VERSION_SURFACES,
    push_version_error,
};

/// Verifies every required versioned surface matches `Cargo.toml` `[workspace.package] version`.
pub(crate) fn verify_all_version_surfaces(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    let Some(cargo_toml) = idx.get("Cargo.toml") else {
        push_version_error(
            findings,
            "Cargo.toml",
            1,
            "Version sync failed: root `Cargo.toml` is missing.",
        );
        return;
    };
    let Some(expected_sem) = extract_workspace_version(cargo_toml) else {
        push_version_error(
            findings,
            "Cargo.toml",
            1,
            "Version sync failed: `[workspace.package] version` is missing in `Cargo.toml`.",
        );
        return;
    };
    if AppVersion::parse(&expected_sem, 0).is_none() {
        push_version_error(
            findings,
            "Cargo.toml",
            1,
            format!("Invalid workspace SemVer: `Cargo.toml` declares `{expected_sem}`."),
        );
        return;
    }

    for &(rel_path, kind, required) in VERSION_SURFACES {
        if !required || kind == SurfaceKind::CargoToml {
            continue;
        }
        let Some(text) = idx.get(rel_path) else {
            push_version_error(
                findings,
                rel_path,
                1,
                format!("Missing versioned surface: `{rel_path}` is absent."),
            );
            continue;
        };
        match kind {
            SurfaceKind::CargoToml | SurfaceKind::CargoLock => {}
            SurfaceKind::PubspecYaml => verify_pubspec(rel_path, text, &expected_sem, findings),
            SurfaceKind::InnoSetup => verify_inno(rel_path, text, &expected_sem, findings),
            SurfaceKind::LinuxMetainfo => verify_metainfo(rel_path, text, &expected_sem, findings),
            SurfaceKind::Readme => verify_readme(rel_path, text, &expected_sem, findings),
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
                format!(
                    "Version drift: `Cargo.toml` ({expected_sem}) and `{rel}` ({pub_ver}) differ."
                ),
            );
        }
        None => push_version_error(
            findings,
            rel,
            1,
            format!("Missing version field: `{rel}` omits `version:`."),
        ),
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
            format!("Missing installer version: `#define MyAppVersion` is absent in `{rel}`."),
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
                "Version drift: `#define MyAppVersion` ({}) in `{rel}` differs from `Cargo.toml` ({expected_sem}).",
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
                        "Version drift: top AppStream `<release>` version ({}) in `{rel}` differs from `Cargo.toml` ({expected_sem}).",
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
        format!("Missing AppStream release: `<release version=\"...\">` is absent in `{rel}`."),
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
                    format!(
                        "Internal regex compile failure: README `{}` pattern failed ({err}).",
                        anchor.label
                    ),
                    "Fix the invalid regex pattern in `tools/bistre-tool` (see `docs/CI_RELEASE.md`).",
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
                        "Version drift: README {} references v{}, expected v{expected_sem} from `Cargo.toml`.",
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
                format!(
                    "Missing README version anchor: `{}` is absent in `{rel}`.",
                    anchor.label
                ),
            );
        }
    }
}
