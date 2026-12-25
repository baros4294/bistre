//! Fast text safety checks (zero em-dash, hardcoded credentials) and FFI isolation.

use std::path::Path;

use crate::Finding;
use crate::io_util::{read_string_opt, run_cmd};
use crate::version::parse_app_version;

const BINARY_EXTS: &[&str] = &[
    ".png", ".jpg", ".jpeg", ".webp", ".gif", ".ico", ".icns", ".ttf", ".otf", ".woff", ".woff2",
    ".zip", ".apk", ".so", ".dll", ".exe", ".bin", ".pdf", ".wav", ".mp3", ".ogg", ".flac",
];

const SELF_FILES: &[&str] = &[
    "tools/bistre-tool/src/text_checks.rs",
    "tools/bistre-tool/src/tests.rs",
];

const FORBIDDEN_FFI_DEPS: &[&str] = &[
    "bistre-core",
    "bistre-storage",
    "rusqlite",
    "reqwest",
    "tiktoken",
    "rustls",
];

fn is_scannable_text(rel: &str) -> bool {
    if SELF_FILES.contains(&rel)
        || Path::new(rel)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("lock"))
        || rel.contains("/fixtures/")
        || rel.ends_with("verification-metadata.xml")
        || rel.starts_with("apps/bistre_app/lib/bridge/")
    {
        return false;
    }
    !BINARY_EXTS
        .iter()
        .any(|ext| rel.to_ascii_lowercase().ends_with(ext))
}

/// Scans a single file's UTF-8 content for em dashes (`U+2014`) and hardcoded secrets.
pub fn scan_text_file(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if !is_scannable_text(rel) {
        return;
    }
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
        if line.contains('\u{2014}') {
            findings.push(Finding::error(
                rel,
                line_no,
                "no-em-dash",
                "Forbidden em dash (U+2014) found; use a hyphen, colon, or parentheses instead.",
                "Replace U+2014 with plain ASCII punctuation.",
            ));
        }
        if line.contains(pk_begin) && line.contains(pk_end) {
            findings.push(Finding::error(
                rel,
                line_no,
                "secret-leak",
                "Possible PEM private key header committed to repository.",
                "Remove private keys from tracked files.",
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
                        "Remove secrets and load them from the OS vault or environment.",
                    ));
                }
            }
        }
    }
}

/// Verifies `Cargo.toml` `[workspace.package] version` matches `apps/bistre_app/pubspec.yaml`.
pub fn check_version_sync(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(cargo_toml) = read_string_opt(&repo_root.join("Cargo.toml")) else {
        findings.push(Finding::error(
            "Cargo.toml",
            1,
            "version-sync",
            "Missing root Cargo.toml.",
            "Restore Cargo.toml.",
        ));
        return;
    };
    let Some(pubspec) = read_string_opt(&repo_root.join("apps/bistre_app/pubspec.yaml")) else {
        findings.push(Finding::error(
            "apps/bistre_app/pubspec.yaml",
            1,
            "version-sync",
            "Missing apps/bistre_app/pubspec.yaml.",
            "Restore apps/bistre_app/pubspec.yaml.",
        ));
        return;
    };
    if let Err(msg) = parse_app_version(&cargo_toml, &pubspec) {
        findings.push(Finding::error(
            "Cargo.toml",
            1,
            "version-sync",
            msg,
            "Sync Cargo.toml and apps/bistre_app/pubspec.yaml via `just bump`.",
        ));
    }
}

/// Verifies relative markdown links in `README.md`, `CONTRIBUTING.md`, and `docs/*.md`.
pub fn check_doc_links(repo_root: &Path, findings: &mut Vec<Finding>) {
    let mut files = vec!["README.md".to_owned(), "CONTRIBUTING.md".to_owned()];
    if let Ok(entries) = std::fs::read_dir(repo_root.join("docs")) {
        let mut docs: Vec<String> = entries
            .flatten()
            .filter(|e| {
                e.path()
                    .extension()
                    .is_some_and(|x| x.eq_ignore_ascii_case("md"))
            })
            .filter_map(|e| match e.file_name().into_string() {
                Ok(n) => Some(format!("docs/{n}")),
                Err(_) => None,
            })
            .collect();
        docs.sort();
        files.extend(docs);
    }
    for rel in files {
        let full = repo_root.join(&rel);
        let Some(text) = read_string_opt(&full) else {
            continue;
        };
        let base = full.parent().unwrap_or(repo_root);
        let mut in_fence = false;
        for (idx, line) in text.lines().enumerate() {
            if line.trim_start().starts_with("```") {
                in_fence = !in_fence;
            } else if !in_fence {
                let mut rest = line;
                while let Some((before, after)) = rest.split_once("](") {
                    let Some((raw, tail)) = after.split_once(')') else {
                        break;
                    };
                    rest = tail;
                    let target = raw
                        .split_whitespace()
                        .next()
                        .unwrap_or("")
                        .trim_matches(['<', '>']);
                    let ext = ["#", "http://", "https://", "mailto:"]
                        .iter()
                        .any(|p| target.starts_with(p));
                    let path_part = target.split(['#', '?']).next().unwrap_or("");
                    if before.contains('[')
                        && !ext
                        && !path_part.is_empty()
                        && std::fs::metadata(base.join(path_part)).is_err()
                    {
                        findings.push(Finding::error(
                            &rel,
                            idx + 1,
                            "doc-link",
                            format!("Broken relative link `{target}`."),
                            "Update or remove the broken relative link.",
                        ));
                    }
                }
            }
        }
    }
}

/// Verifies desktop `bistre-ffi` (default IPC-only features) does not pull in heavy core crates.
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
    Ok(())
}

/// Verifies every Flutter `*_test.dart` file under `apps/bistre_app/test/` (excluding
/// `shards/`, `gallery_test.dart`, and `ffi_roundtrip_test.dart`) is registered in at
/// least one `apps/bistre_app/test/shards/shard_*_test.dart` entrypoint.
pub fn check_flutter_test_shards(repo_root: &Path, findings: &mut Vec<Finding>) {
    let test_root = repo_root.join("apps/bistre_app/test");
    if std::fs::read_dir(&test_root).is_err() {
        return;
    }

    let mut test_files = Vec::new();
    collect_dart_test_files(&test_root, &test_root, &mut test_files);
    test_files.sort();

    let mut registered = std::collections::BTreeSet::new();
    let shards_dir = test_root.join("shards");
    if let Ok(entries) = std::fs::read_dir(&shards_dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            if !name.starts_with("shard_") || !name.ends_with("_test.dart") {
                continue;
            }
            if let Some(content) = read_string_opt(&path) {
                extract_registered_shard_paths(&content, &mut registered);
            }
        }
    }

    for rel in test_files {
        if rel.starts_with("shards/")
            || rel == "gallery_test.dart"
            || rel == "ffi_roundtrip_test.dart"
        {
            continue;
        }
        if !registered.contains(&rel) {
            findings.push(Finding::error(
                &format!("apps/bistre_app/test/{rel}"),
                1,
                "flutter-test-shard-coverage",
                format!(
                    "Flutter test file `apps/bistre_app/test/{rel}` is not registered in any shard under apps/bistre_app/test/shards/"
                ),
                "Import and add a ShardSuite entry for this test file in one of apps/bistre_app/test/shards/shard_*_test.dart.",
            ));
        }
    }
}

fn collect_dart_test_files(root: &Path, dir: &Path, out: &mut Vec<String>) {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if entry.file_type().is_ok_and(|ft| ft.is_dir()) {
            collect_dart_test_files(root, &path, out);
            continue;
        }
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if !name.ends_with("_test.dart") {
            continue;
        }
        if let Ok(rel) = path.strip_prefix(root) {
            let normalized = rel.to_string_lossy().replace('\\', "/");
            out.push(normalized);
        }
    }
}

fn extract_registered_shard_paths(
    content: &str,
    registered: &mut std::collections::BTreeSet<String>,
) {
    for quote in ['\'', '"'] {
        let mut rest = content;
        while let Some((_, after_start)) = rest.split_once(quote) {
            let Some((candidate, after_end)) = after_start.split_once(quote) else {
                break;
            };
            if candidate.ends_with("_test.dart") {
                let normalized = candidate.replace('\\', "/");
                let trimmed = normalized.strip_prefix("../").unwrap_or(&normalized);
                registered.insert(trimmed.to_owned());
            }
            rest = after_end;
        }
    }
}
