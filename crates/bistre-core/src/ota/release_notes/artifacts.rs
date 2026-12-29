//! Release artifact classification, checksum loading, and `dist/` inventory for release notes.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use bistre_protocol::read_bounded_to_string;

use crate::ota::release_verify::parse_checksum_line;

/// Maximum size for checksum files (2 MiB).
pub(super) const MAX_TEXT_BYTES: usize = 2 * 1024 * 1024;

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
