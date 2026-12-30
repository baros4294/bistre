//! Verifies static file-path allowlists in `bistre-tool` and `tools/bistre_lints/lib/src/*.dart`.

use std::collections::BTreeSet;
use std::path::Path;

use crate::io_util::{self, read_string_opt};
use crate::workspace::WorkspaceIndex;
use crate::{
    AUDITED_BLOCK_IN_PLACE_FILES, AUDITED_UNSAFE_FILES, Finding, async_blocking, json_dom_checks,
    normalize_posix_rel, text_checks,
};

/// Verifies every static file-path and directory-prefix entry in `bistre-tool`'s own guard
/// allowlists and `tools/bistre_lints/lib/src/*.dart` allowlists exists under `repo_root`.
pub fn check_stale_guard_allowlists(repo_root: &Path, findings: &mut Vec<Finding>) {
    check_static_allowlists(repo_root, findings);
    check_dart_lint_allowlists(repo_root, findings);
}

/// Cached variant reusing [`WorkspaceIndex`] to avoid re-reading `tools/bistre_lints/lib/src/`.
pub(crate) fn check_stale_guard_allowlists_with_index(
    idx: &WorkspaceIndex,
    findings: &mut Vec<Finding>,
) {
    check_static_allowlists(&idx.repo_root, findings);
    for (rel, text) in &idx.files {
        if rel.starts_with("tools/bistre_lints/lib/src/")
            && Path::new(rel)
                .extension()
                .is_some_and(|ext| ext.eq_ignore_ascii_case("dart"))
        {
            check_dart_lint_file_allowlists(&idx.repo_root, rel, text, findings);
        }
    }
}

fn check_static_allowlists(repo_root: &Path, findings: &mut Vec<Finding>) {
    check_allowlist_paths(
        repo_root,
        "tools/bistre-tool/src/lib.rs",
        "AUDITED_UNSAFE_FILES",
        AUDITED_UNSAFE_FILES.iter().copied(),
        findings,
    );
    check_allowlist_paths(
        repo_root,
        "tools/bistre-tool/src/async_blocking/mod.rs",
        "AUDITED_BLOCK_IN_PLACE_FILES",
        AUDITED_BLOCK_IN_PLACE_FILES.iter().copied(),
        findings,
    );
    check_allowlist_paths(
        repo_root,
        "tools/bistre-tool/src/async_blocking/boundary_checks.rs",
        "AUDITED_PROTOCOL_PARSE_TYPES",
        async_blocking::AUDITED_PROTOCOL_PARSE_TYPES
            .iter()
            .map(|&(path, _)| path),
        findings,
    );
    check_allowlist_paths(
        repo_root,
        "tools/bistre-tool/src/text_checks/mod.rs",
        "SELF_FILES",
        text_checks::SELF_FILES.iter().copied(),
        findings,
    );
    check_allowlist_paths(
        repo_root,
        "tools/bistre-tool/src/text_checks/mod.rs",
        "AUDITED_ESCAPED_EM_DASH_FILES",
        text_checks::AUDITED_ESCAPED_EM_DASH_FILES.iter().copied(),
        findings,
    );
    check_allowlist_paths(
        repo_root,
        "tools/bistre-tool/src/async_blocking/boundary_checks.rs",
        "PRESETS_BASELINE_ALLOWLIST",
        async_blocking::PRESETS_BASELINE_ALLOWLIST.iter().copied(),
        findings,
    );
    check_allowlist_dirs(
        repo_root,
        "tools/bistre-tool/src/json_dom_checks.rs",
        "GUARDED_HOT_PATH_PREFIXES",
        json_dom_checks::GUARDED_HOT_PATH_PREFIXES.iter().copied(),
        findings,
    );
    check_allowlist_paths(
        repo_root,
        "tools/bistre-tool/src/json_dom_checks.rs",
        "GUARDED_HOT_PATH_FILES",
        json_dom_checks::GUARDED_HOT_PATH_FILES.iter().copied(),
        findings,
    );
}

fn check_dart_lint_file_allowlists(
    repo_root: &Path,
    owner_file: &str,
    text: &str,
    findings: &mut Vec<Finding>,
) {
    let mut seen = BTreeSet::new();
    for (line_num, rel) in extract_dart_app_file_paths(text) {
        if !seen.insert(rel.clone()) {
            continue;
        }
        if !io_util::path_is_file(&repo_root.join(&rel)) {
            findings.push(Finding::error(
                owner_file,
                line_num,
                "stale-guard-allowlist",
                format!("Dart lint file `{owner_file}` references missing file `{rel}`."),
                format!(
                    "Remove the stale `{rel}` path from `{owner_file}` or update it to the new path."
                ),
            ));
        }
    }
}

pub(crate) fn check_allowlist_dirs<'a>(
    repo_root: &Path,
    owner_file: &str,
    list_name: &str,
    dirs: impl IntoIterator<Item = &'a str>,
    findings: &mut Vec<Finding>,
) {
    let mut seen = BTreeSet::new();
    for rel in dirs {
        if !seen.insert(rel) {
            continue;
        }
        if !io_util::path_is_dir(&repo_root.join(rel)) {
            findings.push(Finding::error(
                owner_file,
                1,
                "stale-guard-allowlist",
                format!("Allowlist `{list_name}` references missing directory `{rel}`."),
                format!(
                    "Remove the stale `{rel}` entry from `{list_name}` in `{owner_file}` or update it to the new directory."
                ),
            ));
        }
    }
}

pub(crate) fn check_allowlist_paths<'a>(
    repo_root: &Path,
    owner_file: &str,
    list_name: &str,
    paths: impl IntoIterator<Item = &'a str>,
    findings: &mut Vec<Finding>,
) {
    let mut seen = BTreeSet::new();
    for rel in paths {
        if !seen.insert(rel) {
            continue;
        }
        if !io_util::path_is_file(&repo_root.join(rel)) {
            findings.push(Finding::error(
                owner_file,
                1,
                "stale-guard-allowlist",
                format!("Allowlist `{list_name}` references missing file `{rel}`."),
                format!(
                    "Remove the stale `{rel}` entry from `{list_name}` in `{owner_file}` or update it to the new path."
                ),
            ));
        }
    }
}

pub(crate) fn check_dart_lint_allowlists(repo_root: &Path, findings: &mut Vec<Finding>) {
    let lints_src_dir = repo_root.join("tools/bistre_lints/lib/src");
    if !io_util::path_is_dir(&lints_src_dir) {
        return;
    }
    let mut dart_files: Vec<_> = io_util::collect_files(&lints_src_dir)
        .into_iter()
        .filter(|path| {
            path.extension()
                .is_some_and(|ext| ext.eq_ignore_ascii_case("dart"))
        })
        .collect();
    dart_files.sort();

    for path in dart_files {
        let Some(text) = read_string_opt(&path) else {
            continue;
        };
        let owner_file = match path.strip_prefix(repo_root) {
            Ok(stripped) => normalize_posix_rel(&stripped.to_string_lossy()),
            Err(_) => normalize_posix_rel(&path.to_string_lossy()),
        };
        let mut seen = BTreeSet::new();
        for (line_num, rel) in extract_dart_app_file_paths(&text) {
            if !seen.insert(rel.clone()) {
                continue;
            }
            if !io_util::path_is_file(&repo_root.join(&rel)) {
                findings.push(Finding::error(
                    &owner_file,
                    line_num,
                    "stale-guard-allowlist",
                    format!("Dart lint file `{owner_file}` references missing file `{rel}`."),
                    format!(
                        "Remove the stale `{rel}` path from `{owner_file}` or update it to the new path."
                    ),
                ));
            }
        }
    }
}

fn extract_dart_app_file_paths(text: &str) -> Vec<(usize, String)> {
    let mut out = Vec::new();
    let mut in_block_comment = false;

    for (idx, line) in text.lines().enumerate() {
        let bytes = line.as_bytes();
        let mut i = 0;
        while let Some(&b) = bytes.get(i) {
            if in_block_comment {
                if b == b'*' && bytes.get(i + 1) == Some(&b'/') {
                    in_block_comment = false;
                    i += 2;
                } else {
                    i += 1;
                }
                continue;
            }
            if b == b'/' && bytes.get(i + 1) == Some(&b'/') {
                break;
            }
            if b == b'/' && bytes.get(i + 1) == Some(&b'*') {
                in_block_comment = true;
                i += 2;
                continue;
            }
            if b == b'\'' || b == b'"' {
                let quote = b;
                let start = i + 1;
                i = start;
                while let Some(&ch) = bytes.get(i) {
                    if ch == b'\\' && i + 1 < bytes.len() {
                        i += 2;
                        continue;
                    }
                    if ch == quote {
                        if let Some(lit) = line.get(start..i).and_then(parse_dart_app_file_literal)
                        {
                            out.push((idx + 1, lit.to_owned()));
                        }
                        i += 1;
                        break;
                    }
                    i += 1;
                }
                continue;
            }
            i += 1;
        }
    }

    out
}

fn parse_dart_app_file_literal(literal: &str) -> Option<&str> {
    let candidate = literal.strip_prefix('/').unwrap_or(literal);
    if !candidate.starts_with("apps/bistre_app/")
        || !Path::new(candidate)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("dart"))
    {
        return None;
    }
    if candidate.len() <= "apps/bistre_app/.dart".len()
        || candidate
            .bytes()
            .any(|b| b.is_ascii_whitespace() || matches!(b, b'*' | b'$' | b'{' | b'}'))
    {
        return None;
    }
    Some(candidate)
}
