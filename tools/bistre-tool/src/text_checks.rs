//! Fast text safety checks (zero em-dash, banned approximation phrasing, hardcoded credentials) and FFI isolation.

use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

use crate::Finding;
use crate::asset_checks::clean_yaml_scalar;
use crate::io_util::{path_is_dir, path_is_file, read_string_opt, run_cmd};
use crate::version_surfaces::verify_all_version_surfaces;

static BANNED_PHRASING_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    let pat = concat!(
        "(?i)\\b",
        "good",
        "[\\s\\-\u{2010}\u{2011}\u{2012}\u{2013}\u{2014}\u{2015}]+",
        "enough",
        "\\b"
    );
    match Regex::new(pat) {
        Ok(re) => Some(re),
        Err(_) => None,
    }
});

const BINARY_EXTS: &[&str] = &[
    ".png", ".jpg", ".jpeg", ".webp", ".gif", ".ico", ".icns", ".ttf", ".otf", ".woff", ".woff2",
    ".zip", ".apk", ".so", ".dll", ".exe", ".bin", ".pdf", ".wav", ".mp3", ".mp4", ".ogg", ".flac",
];

const SELF_FILES: &[&str] = &[
    "tools/bistre-tool/src/hardcode_checks.rs",
    "tools/bistre-tool/src/slop_checks.rs",
    "tools/bistre-tool/src/text_checks.rs",
    "tools/bistre-tool/src/tests.rs",
];

const FORBIDDEN_FFI_DEPS: &[&str] = &[
    "base64",
    "bistre-core",
    "bistre-storage",
    "rusqlite",
    "reqwest",
    "tiktoken",
    "rustls",
];

fn is_scannable_text(rel: &str) -> bool {
    if SELF_FILES.contains(&rel)
        || rel.starts_with("tools/bistre-tool/src/tests/")
        || Path::new(rel)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("lock"))
        || rel.contains("/fixtures/")
        || rel.ends_with("verification-metadata.xml")
    {
        return false;
    }
    !BINARY_EXTS
        .iter()
        .any(|ext| rel.to_ascii_lowercase().ends_with(ext))
}

const AUDITED_ESCAPED_EM_DASH_FILES: &[&str] =
    &["apps/bistre_app/lib/features/chat/timeline/activity_timeline_helpers.dart"];

fn has_forbidden_escaped_em_dash(rel: &str, line: &str) -> bool {
    if AUDITED_ESCAPED_EM_DASH_FILES.contains(&rel) {
        return false;
    }
    let ext = Path::new(rel).extension();
    let is_l10n_json =
        rel.starts_with("l10n/catalog/") && ext.is_some_and(|e| e.eq_ignore_ascii_case("json"));
    let is_dart_prod = rel.starts_with("apps/bistre_app/lib/")
        && ext.is_some_and(|e| e.eq_ignore_ascii_case("dart"));
    let is_rust_prod = rel.starts_with("crates/")
        && ext.is_some_and(|e| e.eq_ignore_ascii_case("rs"))
        && !rel.contains("/tests/")
        && !rel.ends_with("_tests.rs");
    if !(is_l10n_json || is_dart_prod || is_rust_prod) {
        return false;
    }
    let lower = line.to_ascii_lowercase();
    let dart_or_json_escape = ["\\u", "2014"].concat();
    let rust_escape = ["\\u{", "2014}"].concat();
    (is_l10n_json || is_dart_prod) && lower.contains(&dart_or_json_escape)
        || (is_dart_prod || is_rust_prod) && lower.contains(&rust_escape)
}

/// Scans a single file's UTF-8 content for em dashes (`U+2014`), banned vague
/// approximation phrasing, and hardcoded secrets.
pub fn scan_text_file(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if !is_scannable_text(rel) {
        return;
    }
    scan_banned_phrasing(rel, text, findings);
    scan_forbidden_pretty_json(rel, text, findings);
    crate::host_guards::scan_working_set_purge(rel, text, findings);
    crate::hardcode_checks::scan_hardcode_and_motion_guards(rel, text, findings);
    crate::slop_checks::scan_slop_file(rel, text, findings);
    crate::doc_checks::scan_minimal_markdown(rel, text, findings);
    crate::doc_checks::scan_technical_writing(rel, text, findings);
    crate::doc_checks::scan_temporal_labels(rel, text, findings);
    crate::doc_checks::scan_duplicate_mp4_ffmpeg_spec(rel, text, findings);
    crate::doc_checks::scan_retired_dart_refs(rel, text, findings);
    let cred_prefixes: [(String, usize); 5] = [
        (["sk-", "proj-"].concat(), 20),
        (["sk-", "ant-"].concat(), 20),
        (["AI", "zaSy"].concat(), 33),
        (["gh", "p_"].concat(), 36),
        (["github", "_pat_"].concat(), 22),
    ];
    let pk_begin = "-----BEGIN ";
    let pk_end = "PRIVATE KEY-----";

    for (idx, line) in text.lines().enumerate() {
        let line_no = idx + 1;
        if line.contains('\u{2014}') || has_forbidden_escaped_em_dash(rel, line) {
            findings.push(Finding::error(
                rel,
                line_no,
                "no-em-dash",
                "Forbidden em dash (U+2014) found; use a hyphen, colon, or parentheses instead.",
                "Replace U+2014 with plain ASCII punctuation (see `SOUL.md` punctuation rule and `CONTRIBUTING.md`).",
            ));
        }
        if line.contains(pk_begin) && line.contains(pk_end) {
            findings.push(Finding::error(
                rel,
                line_no,
                "secret-leak",
                "Possible PEM private key header committed to repository.",
                "Remove private keys from tracked files (see `docs/ARCHITECTURE.md` Secret vault).",
            ));
        }
        for (prefix, min_tail) in &cred_prefixes {
            if let Some(pos) = line.find(prefix.as_str()) {
                let tail_start = pos + prefix.len();
                let tail_len = line.get(tail_start..).map_or(0, |s| {
                    s.bytes()
                        .take_while(|b| b.is_ascii_alphanumeric() || *b == b'_' || *b == b'-')
                        .count()
                });
                if tail_len >= *min_tail {
                    findings.push(Finding::error(
                        rel,
                        line_no,
                        "secret-leak",
                        format!("Possible hardcoded credential matching `{prefix}...`."),
                        "Remove secrets and load them from the OS vault or environment (see `docs/ARCHITECTURE.md` Secret vault).",
                    ));
                }
            }
        }
    }
}

fn scan_forbidden_pretty_json(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let is_prod_crate_rs = rel.starts_with("crates/")
        && rel.contains("/src/")
        && Path::new(rel)
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("rs"))
        && !rel.contains("/tests/")
        && !rel.ends_with("_tests.rs");
    if !is_prod_crate_rs {
        return;
    }
    let to_str_pretty = ["to_string_", "pretty"].concat();
    let to_vec_pretty = ["to_vec_", "pretty"].concat();
    for (idx, line) in crate::checks::strip_inline_cfg_test(text)
        .lines()
        .enumerate()
    {
        let trimmed = line.trim_start();
        if trimmed.starts_with("//") {
            continue;
        }
        if line.contains(&to_str_pretty) || line.contains(&to_vec_pretty) {
            findings.push(Finding::error(
                rel,
                idx + 1,
                "no-pretty-json",
                "Forbidden `serde_json::to_*_pretty` call in production crate source.",
                "Use compact `serde_json::to_string`/`to_vec` for internal paths or `bistre_protocol::indent_compact_json` for human-readable exports.",
            ));
        }
    }
}

fn scan_banned_phrasing(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if !crate::doc_checks::is_scoped_doc(rel) {
        return;
    }
    let Some(re) = BANNED_PHRASING_RE.as_ref() else {
        return;
    };
    for m in re.find_iter(text) {
        let line_no = text.get(..m.start()).map_or(1, |prefix| {
            prefix.bytes().filter(|&b| b == b'\n').count() + 1
        });
        findings.push(Finding::error(
            rel,
            line_no,
            "no-buzzword-phrasing",
            "Forbidden vague approximation phrasing found.",
            "Replace with concrete engineering language naming exact ground-truth metrics or sources (see `SOUL.md`).",
        ));
    }
}

/// Verifies `Cargo.toml` `[workspace.package] version` matches all versioned surfaces
/// (`pubspec.yaml`, `bistre.iss`, Linux `AppStream` `metainfo.xml`, and `README.md`).
pub fn check_version_sync(repo_root: &Path, findings: &mut Vec<Finding>) {
    verify_all_version_surfaces(repo_root, findings);
}

/// Verifies `crates/bistre-ffi/rust-toolchain.toml` matches root `rust-toolchain.toml`.
pub fn check_rust_toolchain_sync(repo_root: &Path, findings: &mut Vec<Finding>) {
    const ROOT_REL: &str = "rust-toolchain.toml";
    const FFI_REL: &str = "crates/bistre-ffi/rust-toolchain.toml";

    let Some(root_toml) = read_string_opt(&repo_root.join(ROOT_REL)) else {
        findings.push(Finding::error(
            ROOT_REL,
            1,
            "rust-toolchain-sync",
            "Missing root rust-toolchain.toml.",
            "Restore root `rust-toolchain.toml`.",
        ));
        return;
    };
    let Some(ffi_toml) = read_string_opt(&repo_root.join(FFI_REL)) else {
        findings.push(Finding::error(
            FFI_REL,
            1,
            "rust-toolchain-sync",
            "Missing `crates/bistre-ffi/rust-toolchain.toml`.",
            "Copy root `rust-toolchain.toml` to `crates/bistre-ffi/rust-toolchain.toml` (see `CONTRIBUTING.md`).",
        ));
        return;
    };
    if root_toml.replace("\r\n", "\n") != ffi_toml.replace("\r\n", "\n") {
        findings.push(Finding::error(
            FFI_REL,
            1,
            "rust-toolchain-sync",
            "`crates/bistre-ffi/rust-toolchain.toml` drifted from root `rust-toolchain.toml`.",
            "Copy root `rust-toolchain.toml` to `crates/bistre-ffi/rust-toolchain.toml` so `native_toolchain_rust` uses the same pinned toolchain and components (see `CONTRIBUTING.md`).",
        ));
    }
}

pub use crate::doc_checks::{check_doc_links, check_doc_refs};

const ANALYSIS_OPTIONS_FILES: &[&str] = &[
    "analysis_options.yaml",
    "apps/bistre_app/analysis_options.yaml",
];

fn is_glob_pattern(entry: &str) -> bool {
    entry.contains('*') || entry.contains('?') || entry.contains('[')
}

/// Verifies that every concrete (non-glob) `analyzer.exclude` entry in
/// `analysis_options.yaml` (and `apps/bistre_app/analysis_options.yaml` if present)
/// exists on disk relative to that file's directory.
pub fn check_analysis_options_excludes(repo_root: &Path, findings: &mut Vec<Finding>) {
    for &rel in ANALYSIS_OPTIONS_FILES {
        let full_yaml = repo_root.join(rel);
        let Some(text) = read_string_opt(&full_yaml) else {
            continue;
        };
        let base_dir = full_yaml.parent().unwrap_or(repo_root);
        for (line_no, entry) in parse_analyzer_exclude_entries(&text) {
            if is_glob_pattern(&entry) {
                continue;
            }
            let target = base_dir.join(&entry);
            if !path_is_file(&target) && !path_is_dir(&target) {
                findings.push(Finding::error(
                    rel,
                    line_no,
                    "analysis-options-stale-exclude",
                    format!("Concrete `analyzer.exclude` path `{entry}` does not exist on disk."),
                    format!(
                        "Remove the stale `{entry}` entry from `{rel}` or restore the missing path."
                    ),
                ));
            }
        }
    }
}

fn parse_inline_yaml_list(raw: &str, line_no: usize, entries: &mut Vec<(usize, String)>) {
    let Some(inner) = raw.strip_prefix('[') else {
        return;
    };
    let body = inner.split(']').next().unwrap_or(inner);
    for item in body.split(',') {
        let cleaned = clean_yaml_scalar(item);
        if !cleaned.is_empty() {
            entries.push((line_no, cleaned));
        }
    }
}

pub(crate) fn parse_analyzer_exclude_entries(text: &str) -> Vec<(usize, String)> {
    let mut entries = Vec::new();
    let mut in_analyzer = false;
    let mut exclude_indent: Option<usize> = None;

    for (idx, raw_line) in text.lines().enumerate() {
        let trimmed = raw_line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let indent = raw_line.len() - raw_line.trim_start().len();
        if indent == 0 {
            let key = trimmed.split('#').next().unwrap_or("").trim();
            in_analyzer = key == "analyzer:";
            exclude_indent = None;
            continue;
        }
        if !in_analyzer {
            continue;
        }
        if let Some(ei) = exclude_indent {
            if indent < ei || (indent == ei && !trimmed.starts_with('-')) {
                exclude_indent = None;
            } else if let Some(rest) = trimmed.strip_prefix('-')
                && (rest.is_empty() || rest.starts_with(char::is_whitespace))
            {
                let cleaned = clean_yaml_scalar(rest);
                if !cleaned.is_empty() {
                    entries.push((idx + 1, cleaned));
                }
                continue;
            }
        }
        if let Some(after) = trimmed.strip_prefix("exclude:") {
            let after_trimmed = after.trim();
            if after_trimmed.starts_with('[') {
                parse_inline_yaml_list(after_trimmed, idx + 1, &mut entries);
            } else if after_trimmed.is_empty() || after_trimmed.starts_with('#') {
                exclude_indent = Some(indent);
            }
        }
    }
    entries
}

/// Verifies desktop `bistre-ffi` (default IPC-only features) does not pull in heavy core crates,
/// Android `bistre-ffi --no-default-features --features in-process-engine` excludes desktop-only
/// crates (`minisign-verify`, `regex-lite`, `tokio/{process,net,io-util}`), and `bistre-daemon`
/// excludes `regex-lite` from its production dependency graph.
pub fn check_ffi_isolation(repo_root: &Path) -> Result<(), String> {
    let out = run_cmd(
        "cargo",
        &["tree", "--locked", "-p", "bistre-ffi"],
        repo_root,
    )?;
    if !out.status.success() {
        return Err(format!(
            "cargo tree -p bistre-ffi failed: {}",
            String::from_utf8_lossy(&out.stderr)
        ));
    }
    let tree = String::from_utf8_lossy(&out.stdout);
    let mut leaked = Vec::new();
    for dep in FORBIDDEN_FFI_DEPS {
        let needle = format!("{dep} v");
        if tree.contains(&needle) {
            leaked.push(*dep);
        }
    }
    if !leaked.is_empty() {
        return Err(format!(
            "desktop bistre-ffi (default features) leaked forbidden dependencies: {}",
            leaked.join(", ")
        ));
    }

    let android_out = run_cmd(
        "cargo",
        &[
            "tree",
            "--locked",
            "-p",
            "bistre-ffi",
            "--target",
            "aarch64-linux-android",
            "--no-default-features",
            "--features",
            "in-process-engine",
            "-e",
            "normal",
            "-f",
            "{p} [{f}]",
        ],
        repo_root,
    )?;
    if !android_out.status.success() {
        return Err(format!(
            "cargo tree -p bistre-ffi (in-process-engine) failed: {}",
            String::from_utf8_lossy(&android_out.stderr)
        ));
    }
    let android_tree = String::from_utf8_lossy(&android_out.stdout);
    let mut android_leaked = Vec::new();
    for dep in [
        "minisign-verify",
        "mio",
        "socket2",
        "cap-std",
        "cap-primitives",
        "rustix",
        "fs-set-times",
        "regex-lite",
    ] {
        let needle = format!("{dep} v");
        if android_tree.contains(&needle) {
            android_leaked.push(dep);
        }
    }
    for (feat, label) in [
        ("process", "tokio/process"),
        ("net", "tokio/net"),
        ("io-util", "tokio/io-util"),
    ] {
        let tokio_has_feat = android_tree.lines().any(|line| {
            if let Some((_, rest)) = line.split_once("tokio v")
                && let Some((_, feats)) = rest.split_once('[')
            {
                let feat_list = feats.split(']').next().unwrap_or(feats);
                return feat_list.split(',').any(|f| f.trim() == feat);
            }
            false
        });
        if tokio_has_feat {
            android_leaked.push(label);
        }
    }
    if !android_leaked.is_empty() {
        return Err(format!(
            "android bistre-ffi (in-process-engine) leaked desktop-only dependencies: {}",
            android_leaked.join(", ")
        ));
    }

    let daemon_out = run_cmd(
        "cargo",
        &["tree", "--locked", "-p", "bistre-daemon", "-e", "normal"],
        repo_root,
    )?;
    if !daemon_out.status.success() {
        return Err(format!(
            "cargo tree -p bistre-daemon failed: {}",
            String::from_utf8_lossy(&daemon_out.stderr)
        ));
    }
    if String::from_utf8_lossy(&daemon_out.stdout).contains("regex-lite v") {
        return Err(
            "bistre-daemon production dependency graph leaked forbidden dependency: regex-lite"
                .to_owned(),
        );
    }
    Ok(())
}
