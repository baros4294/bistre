//! Flutter test shard registration and duplicate import alias guards.

use std::collections::BTreeMap;
use std::path::Path;

use crate::io_util::{self, read_string_opt};
use crate::{Finding, normalize_posix_rel};

/// Verifies every Flutter `*_test.dart` file under `apps/bistre_app/test/` (outside `shards/`,
/// `gallery_test.dart`, and `ffi_roundtrip_test.dart`) is registered in at least one
/// `apps/bistre_app/test/shards/shard_*_test.dart` file, and rejects duplicate
/// `import ... as <alias>;` prefixes within any shard file.
pub fn check_flutter_test_shards(repo_root: &Path, findings: &mut Vec<Finding>) {
    let test_root = repo_root.join("apps/bistre_app/test");
    if !io_util::path_is_dir(&test_root) {
        return;
    }

    let mut test_files = Vec::new();
    collect_flutter_test_files(&test_root, &test_root, &mut test_files);
    test_files.sort();

    let shard_files = read_flutter_shard_files(&test_root.join("shards"));
    for (shard_name, src) in &shard_files {
        check_flutter_shard_duplicate_aliases(shard_name, src, findings);
    }
    let shard_sources: Vec<String> = shard_files.into_iter().map(|(_, src)| src).collect();

    for rel in test_files {
        if is_excluded_flutter_test(&rel) {
            continue;
        }
        if !is_registered_in_shards(&rel, &shard_sources) {
            let repo_rel = format!("apps/bistre_app/test/{rel}");
            findings.push(Finding::error(
                &repo_rel,
                1,
                "flutter-test-shard-registration",
                format!(
                    "Flutter test file `{repo_rel}` is not registered in any shard under `apps/bistre_app/test/shards/`."
                ),
                "Import this suite and add a ShardSuite entry in one of `apps/bistre_app/test/shards/shard_*_test.dart`.",
            ));
        }
    }
}

fn collect_flutter_test_files(root: &Path, dir: &Path, out: &mut Vec<String>) {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if entry.file_type().is_ok_and(|t| t.is_dir()) {
            collect_flutter_test_files(root, &path, out);
            continue;
        }
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if !name.ends_with("_test.dart") {
            continue;
        }
        if let Ok(rel) = path.strip_prefix(root) {
            out.push(normalize_posix_rel(&rel.to_string_lossy()));
        }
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
        if name.starts_with("shard_")
            && name.ends_with("_test.dart")
            && let Some(text) = read_string_opt(&path)
        {
            sources.push((name.to_owned(), text.replace('\\', "/")));
        }
    }
    sources.sort_by(|a, b| a.0.cmp(&b.0));
    sources
}

fn check_flutter_shard_duplicate_aliases(shard_name: &str, src: &str, findings: &mut Vec<Finding>) {
    let mut seen: BTreeMap<String, usize> = BTreeMap::new();
    let mut stmt = String::new();
    let mut stmt_start_line = 0usize;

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
        let Some(alias) = extract_dart_import_alias(&directive) else {
            continue;
        };
        if let Some(&first_line) = seen.get(alias) {
            let repo_rel = format!("apps/bistre_app/test/shards/{shard_name}");
            findings.push(Finding::error(
                &repo_rel,
                stmt_start_line,
                "flutter-test-shard-duplicate-alias",
                format!(
                    "Duplicate Flutter test shard import alias `{alias}` (first defined on line {first_line})."
                ),
                format!(
                    "Rename the duplicate `as {alias}` import alias and its ShardSuite reference in `{repo_rel}` to a unique alias."
                ),
            ));
        } else {
            seen.insert(alias.to_owned(), stmt_start_line);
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

fn extract_dart_import_alias(stmt: &str) -> Option<&str> {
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
    let after_uri = after_open.get(close_idx? + 1..)?;
    let mut tokens = after_uri.split_whitespace();
    while let Some(tok) = tokens.next() {
        if tok == "as" {
            let alias = tokens.next()?.trim_end_matches(';');
            return is_dart_identifier(alias).then_some(alias);
        }
    }
    None
}

fn is_dart_identifier(s: &str) -> bool {
    let mut chars = s.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    (first.is_ascii_alphabetic() || first == '_' || first == '$')
        && chars.all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '$')
}

fn is_excluded_flutter_test(test_rel: &str) -> bool {
    test_rel.starts_with("shards/")
        || test_rel == "gallery_test.dart"
        || test_rel == "ffi_roundtrip_test.dart"
}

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
