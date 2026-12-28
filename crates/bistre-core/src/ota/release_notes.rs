//! Deterministic GitHub Release Markdown renderer for `ota_manifest render-notes`.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use bistre_protocol::read_bounded_to_string;

use super::ota_manifest::OtaTarget;
use super::release_verify::parse_checksum_line;
use super::updater::OFFICIAL_RELEASE_PUBKEY_B64;

/// Maximum size for checksum files, `CHANGELOG.md`, or raw GitHub notes (2 MiB).
const MAX_TEXT_BYTES: usize = 2 * 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ArtifactCategory {
    Primary,
    SupplyChain,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ArtifactMeta {
    pub(crate) order: u8,
    pub(crate) platform: &'static str,
    pub(crate) arch: String,
    pub(crate) fmt: &'static str,
    pub(crate) category: ArtifactCategory,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ArtifactEntry {
    pub(crate) platform: &'static str,
    pub(crate) arch: String,
    pub(crate) fmt: &'static str,
    pub(crate) filename: String,
    pub(crate) size_bytes: Option<u64>,
    pub(crate) sha256: String,
    pub(crate) category: ArtifactCategory,
}

/// Inputs for deterministic GitHub Release Markdown rendering.
pub(crate) struct RenderNotesInput<'a> {
    pub(crate) dist_dir: &'a Path,
    pub(crate) tag: &'a str,
    pub(crate) repo: &'a str,
    pub(crate) raw_notes: &'a str,
    pub(crate) pubkey: &'a str,
    pub(crate) curated_section: &'a str,
}

#[expect(
    clippy::cast_precision_loss,
    reason = "Human-readable KiB/MiB size formatting only needs 1-2 decimal places."
)]
pub(crate) fn fmt_size(size_bytes: Option<u64>) -> String {
    let Some(bytes) = size_bytes else {
        return "Signed at publish".to_owned();
    };
    if bytes < 1024 {
        return format!("{bytes} B");
    }
    if bytes < 1024 * 1024 {
        return format!("{:.1} KiB", (bytes as f64) / 1024.0);
    }
    format!("{:.2} MiB", (bytes as f64) / (1024.0 * 1024.0))
}

pub(crate) fn classify_artifact(name: &str) -> Option<ArtifactMeta> {
    let entry = |order, platform, arch: &str, fmt, category| ArtifactMeta {
        order,
        platform,
        arch: arch.to_owned(),
        fmt,
        category,
    };
    if name.ends_with("-windows-x64-setup.exe") {
        return Some(entry(
            10,
            "Windows",
            "x64",
            "Installer (`.exe`, OTA)",
            ArtifactCategory::Primary,
        ));
    }
    if name.ends_with("-windows-x64.zip") {
        return Some(entry(
            11,
            "Windows",
            "x64",
            "Portable (`.zip`)",
            ArtifactCategory::Primary,
        ));
    }
    if name.ends_with("-linux-x64.deb") {
        return Some(entry(
            20,
            "Linux",
            "x64",
            "Debian / Ubuntu (`.deb`, OTA)",
            ArtifactCategory::Primary,
        ));
    }
    if name.ends_with("-linux-x64.rpm") {
        return Some(entry(
            21,
            "Linux",
            "x64",
            "Fedora / RHEL (`.rpm`, OTA)",
            ArtifactCategory::Primary,
        ));
    }
    if name.ends_with("-linux-x64.AppImage") {
        return Some(entry(
            22,
            "Linux",
            "x64",
            "Universal AppImage (OTA)",
            ArtifactCategory::Primary,
        ));
    }
    if name.ends_with("-linux-x64.tar.gz") {
        return Some(entry(
            23,
            "Linux",
            "x64",
            "Portable (`.tar.gz`)",
            ArtifactCategory::Primary,
        ));
    }
    if name.ends_with("-android-arm64.apk") {
        return Some(entry(
            30,
            "Android",
            "arm64-v8a",
            "Direct APK (16 KiB, OTA)",
            ArtifactCategory::Primary,
        ));
    }
    classify_supply_chain(name)
}

fn classify_supply_chain(name: &str) -> Option<ArtifactMeta> {
    let entry = |order, platform, arch: &str, fmt| ArtifactMeta {
        order,
        platform,
        arch: arch.to_owned(),
        fmt,
        category: ArtifactCategory::SupplyChain,
    };
    if name == "manifest.json" {
        return Some(entry(40, "OTA Feed", "all", "Signed OTA Manifest v2"));
    }
    if name == "manifest.json.minisig" {
        return Some(entry(41, "OTA Feed", "all", "Ed25519 Minisign Signature"));
    }
    if name.ends_with("-engine-ipc.cdx.json") {
        return Some(entry(
            50,
            "Supply Chain",
            "desktop",
            "CycloneDX SBOM (IPC FFI)",
        ));
    }
    if name.ends_with("-engine-android.cdx.json") {
        return Some(entry(
            51,
            "Supply Chain",
            "android",
            "CycloneDX SBOM (In-Process FFI)",
        ));
    }
    if name.ends_with("-daemon.cdx.json") {
        return Some(entry(
            52,
            "Supply Chain",
            "desktop",
            "CycloneDX SBOM (Daemon)",
        ));
    }
    if let Some(target) = name
        .strip_prefix("sha256sums-")
        .and_then(|rest| rest.strip_suffix(".txt"))
    {
        return Some(entry(60, "Checksums", target, "SHA-256 Digest List"));
    }
    None
}

pub(crate) fn parse_checksum_files(dist_dir: &Path) -> BTreeMap<String, String> {
    let mut digests = BTreeMap::new();
    let Ok(read_dir) = std::fs::read_dir(dist_dir) else {
        return digests;
    };
    let mut sum_paths = Vec::new();
    for entry in read_dir.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if name_str.starts_with("sha256sums-")
            && Path::new(name_str)
                .extension()
                .is_some_and(|ext| ext.eq_ignore_ascii_case("txt"))
        {
            sum_paths.push(entry.path());
        }
    }
    sum_paths.sort();
    for path in sum_paths {
        let Ok(text) = read_bounded_to_string(&path, MAX_TEXT_BYTES) else {
            continue;
        };
        for raw in text.lines() {
            if let Some((filename, digest)) = parse_checksum_line(raw) {
                digests.insert(filename, digest);
            }
        }
    }
    digests
}

pub(crate) fn collect_artifacts(dist_dir: &Path) -> (Vec<ArtifactEntry>, Vec<ArtifactEntry>) {
    let known_digests = parse_checksum_files(dist_dir);
    let mut found_names = BTreeSet::new();
    let mut sortable: Vec<(u8, String, ArtifactEntry)> = Vec::new();

    if let Ok(read_dir) = std::fs::read_dir(dist_dir) {
        let mut items: Vec<_> = read_dir.flatten().map(|e| e.path()).collect();
        items.sort();
        for item in items {
            let Ok(meta) = std::fs::metadata(&item) else {
                continue;
            };
            if !meta.is_file() {
                continue;
            }
            let Some(name) = item.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            found_names.insert(name.to_owned());
            let Some(art) = classify_artifact(name) else {
                continue;
            };
            let mut digest = known_digests.get(name).cloned().unwrap_or_default();
            if digest.is_empty()
                && art.category == ArtifactCategory::Primary
                && let Ok((sha, _)) = bistre_crypto::sha256_file(&item)
            {
                digest = sha;
            }
            sortable.push((
                art.order,
                name.to_owned(),
                ArtifactEntry {
                    platform: art.platform,
                    arch: art.arch,
                    fmt: art.fmt,
                    filename: name.to_owned(),
                    size_bytes: Some(meta.len()),
                    sha256: digest,
                    category: art.category,
                },
            ));
        }
    }

    for ota_name in ["manifest.json", "manifest.json.minisig"] {
        if !found_names.contains(ota_name)
            && let Some(art) = classify_artifact(ota_name)
        {
            sortable.push((
                art.order,
                ota_name.to_owned(),
                ArtifactEntry {
                    platform: art.platform,
                    arch: art.arch,
                    fmt: art.fmt,
                    filename: ota_name.to_owned(),
                    size_bytes: None,
                    sha256: String::new(),
                    category: art.category,
                },
            ));
        }
    }

    sortable.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    let mut primary = Vec::new();
    let mut supply = Vec::new();
    for (_, _, entry) in sortable {
        match entry.category {
            ArtifactCategory::Primary => primary.push(entry),
            ArtifactCategory::SupplyChain => supply.push(entry),
        }
    }
    (primary, supply)
}

/// Extracts the curated `## vX.Y.Z` (or `## X.Y.Z`) section from `CHANGELOG.md`.
pub(crate) fn extract_changelog_section(changelog_path: &Path, tag: &str) -> String {
    let Ok(text) = read_bounded_to_string(changelog_path, MAX_TEXT_BYTES) else {
        return String::new();
    };
    let clean_tag = tag.trim();
    let bare = clean_tag.trim_start_matches(['v', 'V']);
    let wanted = [
        format!("v{bare}").to_ascii_lowercase(),
        bare.to_ascii_lowercase(),
        clean_tag.to_ascii_lowercase(),
    ];
    let lines: Vec<&str> = text.lines().collect();
    let mut start_idx = None;
    for (idx, line) in lines.iter().enumerate() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("##")
            && rest.starts_with(char::is_whitespace)
        {
            let heading = rest.trim();
            if !heading.contains(char::is_whitespace)
                && !heading.contains('#')
                && wanted.iter().any(|w| w == &heading.to_ascii_lowercase())
            {
                start_idx = Some(idx + 1);
                break;
            }
        }
    }
    let Some(start) = start_idx else {
        return String::new();
    };
    let mut end = lines.len();
    for (idx, line) in lines.iter().enumerate().skip(start) {
        if let Some(rest) = line.strip_prefix("##")
            && rest.starts_with(char::is_whitespace)
        {
            end = idx;
            break;
        }
    }
    lines
        .get(start..end)
        .map_or_else(String::new, |slice| slice.join("\n").trim().to_owned())
}

pub(crate) fn extract_full_changelog_line(raw_text: &str) -> String {
    for line in raw_text.lines() {
        let stripped = line.trim();
        let lower = stripped.to_ascii_lowercase();
        let is_bold = lower.starts_with("**full")
            && lower
                .strip_prefix("**full")
                .is_some_and(|r| r.trim_start().starts_with("changelog**:"));
        let is_plain = lower.starts_with("full")
            && lower
                .strip_prefix("full")
                .is_some_and(|r| r.trim_start().starts_with("changelog:"));
        if is_bold || is_plain {
            return stripped.to_owned();
        }
    }
    String::new()
}

fn is_whats_changed_heading(line: &str) -> bool {
    let trimmed = line.trim();
    let Some(rest) = trimmed.strip_prefix("##") else {
        return false;
    };
    if !rest.starts_with(char::is_whitespace) {
        return false;
    }
    let lower = rest.trim().to_ascii_lowercase();
    let words: Vec<&str> = lower.split_whitespace().collect();
    matches!(
        words.as_slice(),
        ["what's" | "what\u{2019}s" | "whats", "changed"]
    )
}

pub(crate) fn normalize_changelog(raw_text: &str, tag: &str, curated_section: &str) -> String {
    let curated = curated_section.trim();
    if !curated.is_empty() {
        let compare_line = extract_full_changelog_line(raw_text);
        if !compare_line.is_empty() && !curated.contains(&compare_line) {
            return format!("{curated}\n\n{compare_line}");
        }
        return curated.to_owned();
    }
    let cleaned = raw_text.trim();
    if cleaned.is_empty() {
        return format!("Bistre {tag} release.");
    }
    let lines: Vec<&str> = cleaned.lines().collect();
    if let Some(first) = lines.first()
        && is_whats_changed_heading(first)
    {
        let body = lines
            .get(1..)
            .map_or_else(String::new, |rest| rest.join("\n").trim().to_owned());
        return if body.is_empty() {
            format!("Bistre {tag} release.")
        } else {
            body
        };
    }
    cleaned.to_owned()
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
