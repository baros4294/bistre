//! Flutter test shard hygiene and deterministic import alias checks.

use std::collections::BTreeMap;
use std::path::Path;

use crate::io_util::{self, read_string_opt};
use crate::shard_gen::{
    DEFAULT_FLUTTER_SHARD_COUNT, SHARDS_REL_DIR, build_flutter_shard_sources,
    is_generated_shard_filename,
};
use crate::{Finding, normalize_posix_rel};

const SHARDS_GITIGNORE_PATTERN: &str = "apps/bistre_app/test/shards/shard_*_test.dart";

/// Verifies Flutter test shard hygiene:
/// 1. No generated `apps/bistre_app/test/shards/shard_*_test.dart` files are tracked in git.
/// 2. `.gitignore` ignores `apps/bistre_app/test/shards/shard_*_test.dart`.
/// 3. The generator produces valid, duplicate-free deterministic shard outputs for
///    `apps/bistre_app/test/`, and any generated shard files present on disk have unique
///    deterministic filename-derived aliases.
pub fn check_flutter_test_shards(repo_root: &Path, findings: &mut Vec<Finding>) {
    let test_root = repo_root.join("apps/bistre_app/test");
    if !io_util::path_is_dir(&test_root) {
        return;
    }

    check_no_tracked_shard_files(repo_root, findings);
    check_gitignore_ignores_shards(repo_root, findings);

    match build_flutter_shard_sources(&test_root, DEFAULT_FLUTTER_SHARD_COUNT) {
        Ok(generated) => {
            for (shard_name, src) in &generated {
                check_flutter_shard_aliases(shard_name, src, findings);
            }
        }
        Err(err) => {
            findings.push(Finding::error(
                SHARDS_REL_DIR,
                1,
                "flutter-test-shard-generator",
                format!("Failed to generate deterministic Flutter test shards: {err}"),
                "Ensure every `*_test.dart` under `apps/bistre_app/test/` maps to a unique deterministic Dart import alias.",
            ));
        }
    }

    for (shard_name, src) in read_flutter_shard_files(&test_root.join("shards")) {
        check_flutter_shard_aliases(&shard_name, &src, findings);
    }
}

fn check_no_tracked_shard_files(repo_root: &Path, findings: &mut Vec<Finding>) {
    let git_entry = repo_root.join(".git");
    if !io_util::path_is_dir(&git_entry) && !io_util::path_is_file(&git_entry) {
        return;
    }
    let Ok(output) = io_util::run_cmd("git", &["ls-files", "--", SHARDS_REL_DIR], repo_root) else {
        return;
    };
    if !output.status.success() {
        return;
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    for line in stdout.lines() {
        let rel = normalize_posix_rel(line.trim());
        let Some(name) = Path::new(&rel).file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if is_generated_shard_filename(name) {
            findings.push(Finding::error(
                &rel,
                1,
                "flutter-test-shard-tracked",
                format!("Generated Flutter test shard `{rel}` must not be tracked in git."),
                format!(
                    "Remove `{rel}` from git (`git rm {rel}`) and generate shards dynamically via `bistre-tool generate-flutter-shards`."
                ),
            ));
        }
    }
}

fn check_gitignore_ignores_shards(repo_root: &Path, findings: &mut Vec<Finding>) {
    let ignored = read_string_opt(&repo_root.join(".gitignore")).is_some_and(|content| {
        content.lines().any(|raw| {
            let trimmed = raw.trim();
            !trimmed.starts_with('#')
                && (trimmed == SHARDS_GITIGNORE_PATTERN
                    || trimmed == format!("/{SHARDS_GITIGNORE_PATTERN}"))
        })
    });
    if !ignored {
        findings.push(Finding::error(
            ".gitignore",
            1,
            "flutter-test-shard-gitignore",
            format!(
                ".gitignore must ignore generated Flutter test shards (`{SHARDS_GITIGNORE_PATTERN}`)."
            ),
            format!("Add `{SHARDS_GITIGNORE_PATTERN}` to `.gitignore`."),
        ));
    }
}

fn read_flutter_shard_files(shards_dir: &Path) -> Vec<(String, String)> {
    let Ok(entries) = std::fs::read_dir(shards_dir) else {
        return Vec::new();
    };
    let mut sources = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if is_generated_shard_filename(name)
            && let Some(text) = read_string_opt(&path)
        {
            sources.push((name.to_owned(), text.replace('\\', "/")));
        }
    }
    sources.sort_by(|a, b| a.0.cmp(&b.0));
    sources
}

fn check_flutter_shard_aliases(shard_name: &str, src: &str, findings: &mut Vec<Finding>) {
    let mut seen: BTreeMap<String, usize> = BTreeMap::new();
    let mut stmt = String::new();
    let mut stmt_start_line = 0usize;
    let repo_rel = format!("{SHARDS_REL_DIR}/{shard_name}");

    for (idx, raw_line) in src.lines().enumerate() {
        let code = strip_dart_line_comment(raw_line).trim();
        if code.is_empty() {
            continue;
        }
        if stmt.is_empty() {
            if !starts_with_dart_import(code) {
                continue;
            }
            stmt_start_line = idx + 1;
        } else {
            stmt.push(' ');
        }
        stmt.push_str(code);

        let Some((directive, _)) = stmt.split_once(';') else {
            continue;
        };
        let directive = directive.to_owned();
        stmt.clear();
        let Some((uri, alias)) = extract_dart_import(&directive) else {
            continue;
        };
        if let Some(&first_line) = seen.get(alias) {
            findings.push(Finding::error(
                &repo_rel,
                stmt_start_line,
                "flutter-test-shard-duplicate-alias",
                format!(
                    "Duplicate Flutter test shard import alias `{alias}` (first defined on line {first_line})."
                ),
                format!(
                    "Regenerate `{repo_rel}` via `bistre-tool generate-flutter-shards` so every import alias is unique."
                ),
            ));
        } else {
            seen.insert(alias.to_owned(), stmt_start_line);
        }

        if let Some(expected) = derive_shard_import_alias(uri)
            && alias != expected
        {
            findings.push(Finding::error(
                &repo_rel,
                stmt_start_line,
                "flutter-test-shard-import-alias",
                format!(
                    "Flutter test shard import alias `{alias}` for `{uri}` must be deterministic alias `{expected}`."
                ),
                format!(
                    "Regenerate `{repo_rel}` via `bistre-tool generate-flutter-shards` so `{uri}` uses `{expected}`."
                ),
            ));
        }
    }
}

fn strip_dart_line_comment(line: &str) -> &str {
    let bytes = line.as_bytes();
    let mut quote: Option<u8> = None;
    let mut i = 0;
    while let Some(&b) = bytes.get(i) {
        if let Some(q) = quote {
            if b == b'\\' {
                i += 2;
                continue;
            }
            if b == q {
                quote = None;
            }
        } else if b == b'\'' || b == b'"' {
            quote = Some(b);
        } else if b == b'/' && bytes.get(i + 1) == Some(&b'/') {
            return line.get(..i).unwrap_or(line);
        }
        i += 1;
    }
    line
}

fn starts_with_dart_import(code: &str) -> bool {
    code.strip_prefix("import").is_some_and(|rest| {
        rest.starts_with(|c: char| c.is_ascii_whitespace() || c == '\'' || c == '"')
    })
}

fn extract_dart_import(stmt: &str) -> Option<(&str, &str)> {
    let rest = stmt.trim_start().strip_prefix("import")?.trim_start();
    let (quote, after_open) = if let Some(after) = rest.strip_prefix('\'') {
        (b'\'', after)
    } else {
        let after = rest.strip_prefix('"')?;
        (b'"', after)
    };
    let mut close_idx = None;
    let mut escaped = false;
    for (idx, b) in after_open.bytes().enumerate() {
        if escaped {
            escaped = false;
            continue;
        }
        if b == b'\\' {
            escaped = true;
            continue;
        }
        if b == quote {
            close_idx = Some(idx);
            break;
        }
    }
    let close = close_idx?;
    let uri = after_open.get(..close)?;
    let after_uri = after_open.get(close + 1..)?;
    let mut tokens = after_uri.split_whitespace();
    while let Some(tok) = tokens.next() {
        if tok == "as" {
            let alias = tokens.next()?.trim_end_matches(';');
            return is_dart_identifier(alias).then_some((uri, alias));
        }
    }
    None
}

/// Derives the deterministic `snake_case` Dart import alias for a relative `.dart` suite URI
/// inside `apps/bistre_app/test/shards/shard_*_test.dart`.
pub(crate) fn derive_shard_import_alias(uri: &str) -> Option<String> {
    if uri.contains(':') {
        return None;
    }
    let normalized = uri.replace('\\', "/");
    let mut rel = normalized.as_str();
    loop {
        if let Some(rest) = rel.strip_prefix("../") {
            rel = rest;
        } else if let Some(rest) = rel.strip_prefix("./") {
            rel = rest;
        } else {
            break;
        }
    }
    let stem = rel.strip_suffix(".dart")?;
    let mut ident = String::with_capacity(stem.len());
    let mut prev_underscore = true;
    for ch in stem.chars() {
        if ch.is_ascii_alphanumeric() {
            ident.push(ch.to_ascii_lowercase());
            prev_underscore = false;
        } else if !prev_underscore {
            ident.push('_');
            prev_underscore = true;
        }
    }
    while ident.ends_with('_') {
        ident.pop();
    }
    if ident.is_empty() {
        return None;
    }
    if ident.as_bytes().first().is_some_and(u8::is_ascii_digit) || is_dart_reserved_word(&ident) {
        ident.insert_str(0, "suite_");
    }
    Some(ident)
}

fn is_dart_reserved_word(ident: &str) -> bool {
    matches!(
        ident,
        "assert"
            | "break"
            | "case"
            | "catch"
            | "class"
            | "const"
            | "continue"
            | "default"
            | "do"
            | "else"
            | "enum"
            | "extends"
            | "false"
            | "final"
            | "finally"
            | "for"
            | "if"
            | "in"
            | "is"
            | "new"
            | "null"
            | "rethrow"
            | "return"
            | "super"
            | "switch"
            | "this"
            | "throw"
            | "true"
            | "try"
            | "var"
            | "void"
            | "while"
            | "with"
    )
}

fn is_dart_identifier(s: &str) -> bool {
    let mut chars = s.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    (first.is_ascii_alphabetic() || first == '_' || first == '$')
        && chars.all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '$')
}

#[cfg(test)]
pub(crate) fn is_registered_in_shards(test_rel: &str, shard_sources: &[String]) -> bool {
    let normalized = normalize_posix_rel(test_rel);
    let patterns = [
        format!("'{normalized}'"),
        format!("\"{normalized}\""),
        format!("'../{normalized}'"),
        format!("\"../{normalized}\""),
    ];
    shard_sources
        .iter()
        .any(|src| patterns.iter().any(|pat| src.contains(pat.as_str())))
}

#[cfg(test)]
#[path = "shard_checks_tests.rs"]
mod tests;
