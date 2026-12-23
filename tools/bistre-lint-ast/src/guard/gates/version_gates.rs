//! Toolchain and single-source `SemVer` version synchronization checks across Rust, Flutter, CI,
//! Windows resources, Linux `AppStream` metainfo, MCP handshakes, and `README.md`.

use std::collections::BTreeSet;
use std::path::Path;

use crate::Finding;
use crate::guard::fs_util::{lazy_re, read_string_opt};

lazy_re!(RE_RUST_CHANNEL, r#"channel\s*=\s*"([^"]+)""#);
lazy_re!(
    RE_FLUTTER_VER,
    r#"FLUTTER_VERSION:\s*"?([0-9]+\.[0-9]+\.[0-9]+)"?"#
);
lazy_re!(RE_NDK_VER, r#"ndkVersion\s*=\s*"([^"]+)""#);
lazy_re!(
    RE_WORKSPACE_PKG,
    r"(?s)\[workspace\.package\](.*?)(?:\n\[|$)"
);
lazy_re!(RE_TOML_VER, r#"(?m)^version\s*=\s*"([^"]+)""#);
lazy_re!(RE_ISS_VER, r#"#define\s+MyAppVersion\s+"([^"]+)""#);
lazy_re!(
    RE_METAINFO_RELEASES,
    r"(?s)<releases\b[^>]*>(.*?)</releases>"
);
lazy_re!(RE_METAINFO_RELEASE_TAG, r"<release\b([^>]*)>");
lazy_re!(RE_XML_VERSION_ATTR, r#"\bversion\s*=\s*"([^"]+)""#);
lazy_re!(
    RE_PUBSPEC_VER,
    r"(?m)^version:\s*([0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?)(?:\+([0-9]+))?"
);
lazy_re!(
    RE_RC_LITERAL,
    r#"#define VERSION_AS_(?:STRING\s+"|NUMBER\s+\d)"#
);
lazy_re!(RE_MCP_VER_LIT, r#""version"\s*:\s*"[0-9]"#);
lazy_re!(
    RE_README_RELEASE_URL,
    r"/releases/download/v(\d+\.\d+\.\d+(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?)/"
);
lazy_re!(
    RE_README_ARTIFACT,
    r"bistre-v(\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)*?)-(?:windows|linux|android)"
);
lazy_re!(
    RE_README_BADGE,
    r"version-v(\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)*?)-[0-9A-Fa-f]{6}\b"
);
lazy_re!(
    RE_README_ALT,
    r#"alt="Version v(\d+\.\d+\.\d+(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?)""#
);
lazy_re!(
    RE_README_POLICY_HEADER,
    r"Platform & ABI policy \(v(\d+\.\d+\.\d+(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?)\)"
);
lazy_re!(
    RE_README_POLICY_UNSUPPORTED,
    r"unsupported in v(\d+\.\d+\.\d+(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?)"
);

pub(crate) fn check_toolchain_and_version_sync(repo_root: &Path, findings: &mut Vec<Finding>) {
    let ci_text = read_string_opt(&repo_root.join(".github/workflows/ci.yml"));
    let rel_text = read_string_opt(&repo_root.join(".github/workflows/release.yml"));
    let readme_text = read_string_opt(&repo_root.join("README.md"));

    check_rust_toolchain_sync(
        repo_root,
        ci_text.as_deref(),
        rel_text.as_deref(),
        readme_text.as_deref(),
        findings,
    );
    check_flutter_and_ndk_sync(
        repo_root,
        ci_text.as_deref(),
        rel_text.as_deref(),
        readme_text.as_deref(),
        findings,
    );
    check_single_version_source(repo_root, readme_text.as_deref(), findings);
}

fn check_rust_toolchain_sync(
    repo_root: &Path,
    ci_text: Option<&str>,
    rel_text: Option<&str>,
    readme_text: Option<&str>,
    findings: &mut Vec<Finding>,
) {
    let (Some(root_tc), Some(ffi_tc)) = (
        read_string_opt(&repo_root.join("rust-toolchain.toml")),
        read_string_opt(&repo_root.join("crates/bistre-ffi/rust-toolchain.toml")),
    ) else {
        findings.push(Finding::error(
            "rust-toolchain.toml",
            1,
            "version-sync",
            "Missing rust-toolchain.toml file(s).",
            "Keep both root and crates/bistre-ffi/rust-toolchain.toml present and identical.",
        ));
        return;
    };
    if root_tc != ffi_tc {
        findings.push(Finding::error(
            "crates/bistre-ffi/rust-toolchain.toml",
            1,
            "version-sync",
            "crates/bistre-ffi/rust-toolchain.toml differs from root rust-toolchain.toml.",
            "Synchronize crates/bistre-ffi/rust-toolchain.toml with root rust-toolchain.toml.",
        ));
    }
    let Some(rust_ver) = RE_RUST_CHANNEL
        .as_ref()
        .and_then(|re| re.captures(&root_tc))
        .and_then(|c| c.get(1))
        .map(|m| m.as_str())
    else {
        findings.push(Finding::error(
            "rust-toolchain.toml",
            1,
            "version-sync",
            "Could not parse Rust channel in rust-toolchain.toml.",
            "Set `channel = \"<semver>\"` in rust-toolchain.toml.",
        ));
        return;
    };
    let msrv_needle = format!("msrv = \"{rust_ver}\"");
    if !read_string_opt(&repo_root.join("clippy.toml")).is_some_and(|t| t.contains(&msrv_needle)) {
        findings.push(Finding::error(
            "clippy.toml",
            1,
            "version-sync",
            format!("clippy.toml msrv does not match rust-toolchain.toml ({rust_ver})."),
            "Align clippy.toml msrv with rust-toolchain.toml.",
        ));
    }
    for (rel, content) in [
        (".github/workflows/ci.yml", ci_text),
        (".github/workflows/release.yml", rel_text),
        ("README.md", readme_text),
    ] {
        if let Some(txt) = content
            && !txt.contains(rust_ver)
        {
            findings.push(Finding::error(
                rel,
                1,
                "version-sync",
                format!("{rel} does not match Rust toolchain version {rust_ver}."),
                "Update Rust version references to match rust-toolchain.toml.",
            ));
        }
    }
}

fn check_flutter_and_ndk_sync(
    repo_root: &Path,
    ci_text: Option<&str>,
    rel_text: Option<&str>,
    readme_text: Option<&str>,
    findings: &mut Vec<Finding>,
) {
    if let Some(ci) = ci_text
        && let Some(fl_ver) = RE_FLUTTER_VER
            .as_ref()
            .and_then(|re| re.captures(ci))
            .and_then(|c| c.get(1))
            .map(|m| m.as_str())
    {
        for (rel, content) in [
            (".github/workflows/release.yml", rel_text),
            ("README.md", readme_text),
        ] {
            if let Some(txt) = content
                && !txt.contains(fl_ver)
            {
                findings.push(Finding::error(
                    rel,
                    1,
                    "version-sync",
                    format!("{rel} does not match Flutter version {fl_ver} in ci.yml."),
                    "Align Flutter version across ci.yml, release.yml, and README.md.",
                ));
            }
        }
    }
    if let Some(gradle) =
        read_string_opt(&repo_root.join("apps/bistre_app/android/app/build.gradle.kts"))
        && let Some(ndk_ver) = RE_NDK_VER
            .as_ref()
            .and_then(|re| re.captures(&gradle))
            .and_then(|c| c.get(1))
            .map(|m| m.as_str())
    {
        for (rel, content) in [
            (".github/workflows/ci.yml", ci_text),
            (".github/workflows/release.yml", rel_text),
            ("README.md", readme_text),
        ] {
            if let Some(txt) = content
                && !txt.contains(ndk_ver)
            {
                findings.push(Finding::error(
                    rel,
                    1,
                    "version-sync",
                    format!(
                        "{rel} does not match Android ndkVersion {ndk_ver} from build.gradle.kts."
                    ),
                    "Align Android NDK version across build.gradle.kts, workflows, and README.md.",
                ));
            }
        }
    }
}

fn check_single_version_source(
    repo_root: &Path,
    readme_text: Option<&str>,
    findings: &mut Vec<Finding>,
) {
    let Some(cargo_ver) = read_cargo_workspace_version(repo_root) else {
        return;
    };
    if let Some(iss_text) = read_string_opt(&repo_root.join("packaging/windows/bistre.iss"))
        && let Some(iss_ver) = RE_ISS_VER
            .as_ref()
            .and_then(|re| re.captures(&iss_text))
            .and_then(|c| c.get(1))
            .map(|m| m.as_str())
        && cargo_ver != iss_ver
    {
        findings.push(Finding::error("packaging/windows/bistre.iss", 1, "version-sync", format!("packaging/windows/bistre.iss MyAppVersion \"{iss_ver}\" != Cargo.toml \"{cargo_ver}\"."), "Run `just bump <version>` to keep installer version synced."));
    }
    check_linux_metainfo_version(repo_root, &cargo_ver, findings);
    let Some(pubspec) = read_string_opt(&repo_root.join("apps/bistre_app/pubspec.yaml")) else {
        return;
    };
    let Some(pub_ver) = RE_PUBSPEC_VER
        .as_ref()
        .and_then(|re| re.captures(&pubspec))
        .and_then(|c| c.get(1))
        .map(|m| m.as_str())
    else {
        findings.push(Finding::error(
            "apps/bistre_app/pubspec.yaml",
            1,
            "version-sync",
            "Could not parse the app version from Cargo.toml and apps/bistre_app/pubspec.yaml.",
            "Keep valid SemVer in Cargo.toml and pubspec.yaml.",
        ));
        return;
    };
    if cargo_ver != pub_ver {
        findings.push(Finding::error(
            "apps/bistre_app/pubspec.yaml",
            1,
            "version-sync",
            format!(
                "Cargo.toml version {cargo_ver} != apps/bistre_app/pubspec.yaml version {pub_ver}."
            ),
            "Run `just bump <version>` so Cargo.toml and pubspec.yaml match.",
        ));
    }
    check_win_rc_and_mcp_versions(repo_root, findings);
    if let Some(readme) = readme_text {
        check_readme_semver(readme, &cargo_ver, findings);
    }
}

fn check_linux_metainfo_version(repo_root: &Path, cargo_ver: &str, findings: &mut Vec<Finding>) {
    const REL: &str = "packaging/linux/dev.bistre.bistre_app.metainfo.xml";
    let Some(metainfo) = read_string_opt(&repo_root.join(REL)) else {
        return;
    };
    let metainfo_ver = RE_METAINFO_RELEASES
        .as_ref()
        .and_then(|re| re.captures(&metainfo))
        .and_then(|c| c.get(1))
        .and_then(|block| {
            RE_METAINFO_RELEASE_TAG
                .as_ref()
                .and_then(|re| re.captures(block.as_str()))
        })
        .and_then(|c| c.get(1))
        .and_then(|attrs| {
            RE_XML_VERSION_ATTR
                .as_ref()
                .and_then(|re| re.captures(attrs.as_str()))
        })
        .and_then(|c| c.get(1))
        .map(|m| m.as_str());
    let Some(ver) = metainfo_ver else {
        findings.push(Finding::error(
            REL,
            1,
            "version-sync",
            format!("Could not parse top <release version=\"...\"> entry in {REL}."),
            "Run `just bump <version>` or add a top `<release version=\"...\" date=\"YYYY-MM-DD\" />` inside `<releases>`.",
        ));
        return;
    };
    if cargo_ver != ver {
        findings.push(Finding::error(
            REL,
            1,
            "version-sync",
            format!("{REL} top <release> version \"{ver}\" != Cargo.toml \"{cargo_ver}\"."),
            "Run `just bump <version>` to keep Linux AppStream metainfo synced.",
        ));
    }
}

fn check_win_rc_and_mcp_versions(repo_root: &Path, findings: &mut Vec<Finding>) {
    if let Some(rc) = read_string_opt(&repo_root.join("apps/bistre_app/windows/runner/runner.rc")) {
        if !rc.contains("#define VERSION_AS_STRING FLUTTER_VERSION")
            || RE_RC_LITERAL.as_ref().is_some_and(|re| re.is_match(&rc))
        {
            findings.push(Finding::error(
                "apps/bistre_app/windows/runner/runner.rc",
                1,
                "version-sync",
                "runner.rc must take its version from FLUTTER_VERSION, with no literal copy.",
                "Keep runner.rc reading FLUTTER_VERSION.",
            ));
        }
        for bp in ["\"bistre_app\" \"", "dev.bistre"] {
            if rc.contains(bp) {
                findings.push(Finding::error("apps/bistre_app/windows/runner/runner.rc", 1, "version-sync", format!("runner.rc still contains generator boilerplate {bp}; use real Bistre product metadata."), "Replace Flutter template boilerplate in runner.rc."));
            }
        }
    }
    let mut saw_mcp = false;
    let mut uses_core = false;
    for rel in [
        "crates/bistre-core/src/mcp/client.rs",
        "crates/bistre-core/src/mcp/http_session.rs",
        "crates/bistre-core/src/mcp/mcp_era.rs",
        "crates/bistre-core/src/mcp/mcp_stdio.rs",
    ] {
        let Some(text) = read_string_opt(&repo_root.join(rel)) else {
            continue;
        };
        saw_mcp = true;
        let prod = text.split("#[cfg(test)]").next().unwrap_or(&text);
        let has_core = prod.contains("\"version\": crate::CORE_VERSION");
        uses_core |= has_core;
        if prod.contains("clientInfo") && !has_core {
            findings.push(Finding::error(
                rel,
                1,
                "version-sync",
                format!("{rel} MCP clientInfo.version must use crate::CORE_VERSION."),
                "Read version from `crate::CORE_VERSION`.",
            ));
        }
        if RE_MCP_VER_LIT.as_ref().is_some_and(|re| re.is_match(prod)) {
            findings.push(Finding::error(
                rel,
                1,
                "version-sync",
                format!("{rel} hardcodes a version literal."),
                "Use `crate::CORE_VERSION` instead of hardcoded version strings.",
            ));
        }
    }
    if saw_mcp && !uses_core {
        findings.push(Finding::error(
            "crates/bistre-core/src/mcp/client.rs",
            1,
            "version-sync",
            "MCP clientInfo.version must use crate::CORE_VERSION.",
            "Set MCP clientInfo.version to `crate::CORE_VERSION`.",
        ));
    }
}

fn check_readme_semver(readme: &str, cargo_ver: &str, findings: &mut Vec<Finding>) {
    let mut seen = BTreeSet::new();
    for (kind, opt_re) in [
        ("release URL", RE_README_RELEASE_URL.as_ref()),
        ("artifact filename", RE_README_ARTIFACT.as_ref()),
        ("version badge", RE_README_BADGE.as_ref()),
        ("version badge alt text", RE_README_ALT.as_ref()),
        ("platform policy header", RE_README_POLICY_HEADER.as_ref()),
        (
            "platform policy note",
            RE_README_POLICY_UNSUPPORTED.as_ref(),
        ),
    ] {
        let Some(re) = opt_re else { continue };
        for caps in re.captures_iter(readme) {
            if let Some(found) = caps.get(1).map(|m| m.as_str())
                && found != cargo_ver
                && seen.insert(format!("{kind}:{found}"))
            {
                findings.push(Finding::error(
                    "README.md",
                    1,
                    "version-sync",
                    format!("README.md {kind} references v{found} != Cargo.toml {cargo_ver}."),
                    "Run `just bump <version>` to synchronize README links, badges, and policy strings.",
                ));
            }
        }
    }
}

fn read_cargo_workspace_version(repo_root: &Path) -> Option<String> {
    let cargo = read_string_opt(&repo_root.join("Cargo.toml"))?;
    let pkg = RE_WORKSPACE_PKG
        .as_ref()?
        .captures(&cargo)?
        .get(1)?
        .as_str();
    Some(
        RE_TOML_VER
            .as_ref()?
            .captures(pkg)?
            .get(1)?
            .as_str()
            .to_owned(),
    )
}
