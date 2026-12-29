//! Declarative version propagation and verification across all versioned repository surfaces.

mod verify;
mod write;

use std::sync::LazyLock;
use std::time::{SystemTime, UNIX_EPOCH};

use regex_lite::Regex;

use crate::Finding;

pub(crate) use verify::{check_readme_toolchain_parity, verify_all_version_surfaces};
pub(crate) use write::write_all_version_surfaces;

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
