//! Deterministic GitHub Release Markdown renderer for `ota_manifest render-notes`.

mod artifacts;
mod changelog;

use std::path::Path;

pub(crate) use artifacts::fmt_size;
#[cfg(test)]
pub(crate) use artifacts::{ArtifactCategory, classify_artifact, parse_checksum_files};
use artifacts::{ArtifactEntry, collect_artifacts};
pub(crate) use changelog::extract_changelog_section;
use changelog::normalize_changelog;

use super::ota_manifest::OtaTarget;
use super::updater::OFFICIAL_RELEASE_PUBKEY_B64;

/// Inputs for deterministic GitHub Release Markdown rendering.
pub(crate) struct RenderNotesInput<'a> {
    pub(crate) dist_dir: &'a Path,
    pub(crate) tag: &'a str,
    pub(crate) repo: &'a str,
    pub(crate) raw_notes: &'a str,
    pub(crate) pubkey: &'a str,
    pub(crate) curated_section: &'a str,
}

fn download_link(repo: &str, tag: &str, filename: &str) -> String {
    if !repo.is_empty() && !tag.is_empty() {
        format!("[`{filename}`](https://github.com/{repo}/releases/download/{tag}/{filename})")
    } else {
        format!("`{filename}`")
    }
}

fn push_artifact_tables(
    lines: &mut Vec<String>,
    primary: &[ArtifactEntry],
    supply: &[ArtifactEntry],
    repo: &str,
    tag: &str,
) {
    if primary.is_empty() {
        lines.push(format!(
            "Release packages for `{tag}` are attached to this GitHub Release."
        ));
    } else {
        lines.push("| Platform | Architecture | Format | File | Size |".to_owned());
        lines.push("| :--- | :--- | :--- | :--- | ---: |".to_owned());
        for entry in primary {
            lines.push(format!(
                "| {} | `{}` | {} | {} | `{}` |",
                entry.platform,
                entry.arch,
                entry.fmt,
                download_link(repo, tag, &entry.filename),
                fmt_size(entry.size_bytes),
            ));
        }
    }

    if !supply.is_empty() {
        lines.push(String::new());
        lines.push("### Supply-Chain & Verification Artifacts".to_owned());
        lines.push(String::new());
        lines.push("| Category | Scope | Artifact | File | Size |".to_owned());
        lines.push("| :--- | :--- | :--- | :--- | ---: |".to_owned());
        for entry in supply {
            lines.push(format!(
                "| {} | `{}` | {} | {} | `{}` |",
                entry.platform,
                entry.arch,
                entry.fmt,
                download_link(repo, tag, &entry.filename),
                fmt_size(entry.size_bytes),
            ));
        }
    }
}

fn push_verification_section(
    lines: &mut Vec<String>,
    linux_sums: &str,
    win_setup: &str,
    pubkey_display: &str,
    sample_asset: &str,
    repo: &str,
) {
    lines.extend([
        String::new(),
        "## Offline Integrity & Signature Verification".to_owned(),
        String::new(),
        "> [!TIP]".to_owned(),
        "> Every desktop and Android release binary carries a GitHub Sigstore build-provenance"
            .to_owned(),
        "> attestation, and `manifest.json` is signed offline with Ed25519 Minisign using the"
            .to_owned(),
        "> public key embedded in `crates/bistre-core/src/ota/updater.rs`.".to_owned(),
        String::new(),
        "**1. Verify SHA-256 Checksums**".to_owned(),
        String::new(),
        "```bash".to_owned(),
        format!("sha256sum -c {linux_sums}"),
        "```".to_owned(),
        String::new(),
        "```powershell".to_owned(),
        format!("Get-FileHash .\\{win_setup} -Algorithm SHA256"),
        "```".to_owned(),
        String::new(),
        "**2. Verify Offline Ed25519 Minisign OTA Manifest**".to_owned(),
        String::new(),
        "```bash".to_owned(),
        format!("minisign -V -P {pubkey_display} -m manifest.json -x manifest.json.minisig"),
        "```".to_owned(),
        String::new(),
        "**3. Verify Sigstore Build-Provenance Attestation**".to_owned(),
        String::new(),
        "```bash".to_owned(),
        format!("gh attestation verify {sample_asset} --repo {repo}"),
        "```".to_owned(),
    ]);
}

/// Renders the deterministic GitHub Release Markdown body.
pub(crate) fn render_release_notes(input: &RenderNotesInput<'_>) -> String {
    let (primary, supply) = collect_artifacts(input.dist_dir);
    let channel = if input.tag.contains('-') {
        "Prerelease"
    } else {
        "Stable"
    };
    let changelog = normalize_changelog(input.raw_notes, input.tag, input.curated_section);

    let win_default = OtaTarget::WindowsX64.asset_file_name(input.tag);
    let win_setup = primary
        .iter()
        .find(|a| a.filename.ends_with("-windows-x64-setup.exe"))
        .map_or(win_default.as_str(), |a| a.filename.as_str());
    let linux_sums = supply
        .iter()
        .find(|a| a.filename == "sha256sums-linux-x64.txt")
        .map_or("sha256sums-linux-x64.txt", |a| a.filename.as_str());
    let linux_default = OtaTarget::LinuxX64.asset_file_name(input.tag);
    let sample_asset = primary
        .first()
        .map_or(linux_default.as_str(), |a| a.filename.as_str());
    let pubkey_display = if input.pubkey.trim().is_empty() {
        OFFICIAL_RELEASE_PUBKEY_B64
    } else {
        input.pubkey.trim()
    };

    let mut lines = vec![
        format!("# Bistre {}", input.tag),
        String::new(),
        format!(
            "Local-first, zero-telemetry AI workspace: **{channel}** release (`{}` platform packages, signed OTA manifest v2, CycloneDX SBOMs, and Sigstore build-provenance attestations).",
            primary.len()
        ),
        String::new(),
        "## Downloads by Platform".to_owned(),
        String::new(),
    ];

    push_artifact_tables(&mut lines, &primary, &supply, input.repo, input.tag);
    push_verification_section(
        &mut lines,
        linux_sums,
        win_setup,
        pubkey_display,
        sample_asset,
        input.repo,
    );

    let hashed: Vec<&ArtifactEntry> = primary.iter().filter(|e| !e.sha256.is_empty()).collect();
    if !hashed.is_empty() {
        lines.extend([
            String::new(),
            "<details><summary>SHA-256 Checksums</summary>".to_owned(),
            String::new(),
            "```text".to_owned(),
        ]);
        for entry in hashed {
            lines.push(format!("{}  {}", entry.sha256, entry.filename));
        }
        lines.extend(["```".to_owned(), String::new(), "</details>".to_owned()]);
    }

    lines.extend([
        String::new(),
        "## What Changed".to_owned(),
        String::new(),
        changelog,
        String::new(),
    ]);
    lines.join("\n")
}
