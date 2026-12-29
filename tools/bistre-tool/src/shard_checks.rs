//! Deterministic Flutter test shard generator and hygiene guards.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::path::Path;

use crate::io_util::{self, read_string_opt};
use crate::{Finding, normalize_posix_rel};

/// Default number of balanced Flutter test shards.
pub const DEFAULT_FLUTTER_SHARDS: usize = 4;

const SHARDS_GITIGNORE_ENTRY: &str = "apps/bistre_app/test/shards/shard_*_test.dart";
const AHEM_FIRST_SUITE: &str = "settings/settings_agent_ota_test.dart";
const DART_FORMAT_MAX_LINE_LEN: usize = 80;

const DART_RESERVED_WORDS: &str = concat!(
    "abstract as assert async await base break case catch class const continue covariant ",
    "default deferred do dynamic else enum export extends extension external factory false ",
    "final finally for Function get hide if implements import in interface is late library ",
    "mixin new null of on operator part required rethrow return sealed set show static super ",
    "switch sync this throw true try type typedef var void when while with yield"
);

fn is_dart_reserved_word(word: &str) -> bool {
    DART_RESERVED_WORDS.split(' ').any(|w| w == word)
}

/// One planned generated Flutter test shard file.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct PlannedShard {
    pub(crate) rel_path: String,
    pub(crate) suites: Vec<(String, String)>,
    pub(crate) content: String,
}

/// Summary of a `bistre-tool generate-flutter-shards` invocation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GeneratedShardsReport {
    pub shard_count: usize,
    pub total_suites: usize,
    pub written: Vec<String>,
    pub removed: Vec<String>,
}

/// Plans deterministic, balanced Flutter test shards in memory without writing to disk.
pub(crate) fn plan_flutter_shards(
    repo_root: &Path,
    shard_count: usize,
) -> Result<Vec<PlannedShard>, String> {
    if shard_count == 0 {
        return Err("option `--shards` must be >= 1".to_owned());
    }
    let test_root = repo_root.join("apps/bistre_app/test");
    if !io_util::path_is_dir(&test_root) {
        return Err(format!(
            "missing Flutter test directory `{}`",
            test_root.display()
        ));
    }

    let discovered = discover_flutter_test_suites(&test_root);
    let mut buckets: Vec<Vec<String>> = vec![Vec::new(); shard_count];
    for (idx, rel) in discovered.into_iter().enumerate() {
        if let Some(bucket) = buckets.get_mut(idx % shard_count) {
            bucket.push(rel);
        }
    }

    let mut planned = Vec::with_capacity(shard_count);
    for (bucket_idx, mut bucket) in buckets.into_iter().enumerate() {
        prioritize_ahem_suite(&mut bucket);
        let shard_num = bucket_idx + 1;
        let rel_path = format!("apps/bistre_app/test/shards/shard_{shard_num}_test.dart");
        let suites = assign_unique_aliases(&bucket);
        let content = render_shard_dart(shard_num, &suites);
        planned.push(PlannedShard {
            rel_path,
            suites,
            content,
        });
    }
    Ok(planned)
}

/// Generates deterministic Flutter test shard files under `apps/bistre_app/test/shards/`.
///
/// Writes are idempotent (identical files are not rewritten) and stale generated shard
/// files beyond `shard_count` are removed while leaving `shard_harness.dart` untouched.
pub fn generate_flutter_shards(
    repo_root: &Path,
    shard_count: usize,
) -> Result<GeneratedShardsReport, String> {
    let planned = plan_flutter_shards(repo_root, shard_count)?;
    let total_suites = planned.iter().map(|s| s.suites.len()).sum();
    let mut written = Vec::new();
    let mut expected_names = BTreeSet::new();

    for shard in &planned {
        let full_path = repo_root.join(&shard.rel_path);
        if let Some(name) = full_path.file_name().and_then(|n| n.to_str()) {
            expected_names.insert(name.to_owned());
        }
        let unchanged = read_string_opt(&full_path).is_some_and(|cur| cur == shard.content);
        if !unchanged {
            io_util::write_string(&full_path, &shard.content)?;
            written.push(shard.rel_path.clone());
        }
    }

    let removed = remove_stale_shard_files(repo_root, &expected_names)?;
    Ok(GeneratedShardsReport {
        shard_count,
        total_suites,
        written,
        removed,
    })
}

/// Verifies Flutter test shard generator hygiene:
/// 1. No generated `apps/bistre_app/test/shards/shard_*_test.dart` files are tracked in git.
/// 2. `.gitignore` ignores `apps/bistre_app/test/shards/shard_*_test.dart`.
/// 3. In-memory shard generation covers 100% of discovered suites with zero duplicate aliases.
/// 4. `.github/workflows/ci.yml` and `justfile` invoke `generate-flutter-shards`.
pub fn check_flutter_test_shards(repo_root: &Path, findings: &mut Vec<Finding>) {
    let test_root = repo_root.join("apps/bistre_app/test");
    if !io_util::path_is_dir(&test_root) {
        return;
    }

    check_no_tracked_generated_shards(repo_root, findings);
    check_shards_gitignored(repo_root, findings);
    check_generator_consistency(repo_root, &test_root, findings);
    check_generator_wiring(repo_root, findings);
}

fn check_no_tracked_generated_shards(repo_root: &Path, findings: &mut Vec<Finding>) {
    let git_marker = repo_root.join(".git");
    if !io_util::path_is_dir(&git_marker) && !io_util::path_is_file(&git_marker) {
        return;
    }
    let Ok(tracked) = io_util::list_workspace_files(repo_root) else {
        return;
    };
    for rel in tracked {
        if is_generated_shard_repo_rel(&rel) {
            findings.push(Finding::error(
                &rel,
                1,
                "flutter-test-shard-tracked",
                format!(
                    "Generated Flutter test shard `{rel}` must not be tracked in git."
                ),
                "Remove it with `git rm` and generate shards via `bistre-tool generate-flutter-shards`.",
            ));
        }
    }
}

fn check_shards_gitignored(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(gitignore) = read_string_opt(&repo_root.join(".gitignore")) else {
        return;
    };
    let ignored = gitignore
        .lines()
        .map(str::trim)
        .any(|line| line == SHARDS_GITIGNORE_ENTRY);
    if !ignored {
        findings.push(Finding::error(
            ".gitignore",
            1,
            "flutter-test-shard-gitignore",
            format!("`.gitignore` is missing `{SHARDS_GITIGNORE_ENTRY}`."),
            format!("Add `{SHARDS_GITIGNORE_ENTRY}` to `.gitignore`."),
        ));
    }
}

fn check_generator_consistency(repo_root: &Path, test_root: &Path, findings: &mut Vec<Finding>) {
    let discovered = discover_flutter_test_suites(test_root);
    let planned = match plan_flutter_shards(repo_root, DEFAULT_FLUTTER_SHARDS) {
        Ok(shards) => shards,
        Err(err) => {
            findings.push(Finding::error(
                "apps/bistre_app/test/shards/shard_harness.dart",
                1,
                "flutter-test-shard-generator",
                format!("Flutter test shard generator failed: {err}"),
                "Fix `plan_flutter_shards` in `tools/bistre-tool/src/shard_checks.rs`.",
            ));
            return;
        }
    };

    let mut assigned = BTreeSet::new();
    for shard in &planned {
        let mut seen_aliases = BTreeSet::new();
        for (suite, alias) in &shard.suites {
            if !seen_aliases.insert(alias.as_str()) {
                findings.push(Finding::error(
                    &shard.rel_path,
                    1,
                    "flutter-test-shard-generator",
                    format!(
                        "Generated shard `{}` contains duplicate import alias `{alias}`.",
                        shard.rel_path
                    ),
                    "Ensure `assign_unique_aliases` produces collision-free Dart identifiers.",
                ));
            }
            if !assigned.insert(suite.as_str()) {
                findings.push(Finding::error(
                    &shard.rel_path,
                    1,
                    "flutter-test-shard-generator",
                    format!("Suite `{suite}` was assigned to more than one generated shard."),
                    "Ensure each discovered test suite is partitioned into exactly one shard.",
                ));
            }
        }
    }

    for suite in &discovered {
        if !assigned.contains(suite.as_str()) {
            let repo_rel = format!("apps/bistre_app/test/{suite}");
            findings.push(Finding::error(
                &repo_rel,
                1,
                "flutter-test-shard-generator",
                format!("Discovered Flutter test `{repo_rel}` was omitted from generated shards."),
                "Fix shard partitioning in `tools/bistre-tool/src/shard_checks.rs`.",
            ));
        }
    }
}

fn check_generator_wiring(repo_root: &Path, findings: &mut Vec<Finding>) {
    if let Some(justfile) = read_string_opt(&repo_root.join("justfile"))
        && !justfile.contains("generate-flutter-shards")
    {
        findings.push(Finding::error(
            "justfile",
            1,
            "flutter-test-shard-wiring",
            "`justfile` does not invoke `bistre-tool generate-flutter-shards`.",
            "Wire `bistre-tool generate-flutter-shards` into `justfile` before running Flutter test shards.",
        ));
    }

    if let Some(ci_yml) = read_string_opt(&repo_root.join(".github/workflows/ci.yml")) {
        let flutter_section = ci_yml.split_once("\n  flutter-test:\n").map(|(_, rest)| {
            rest.split_once("\n  flutter-goldens:\n")
                .map_or(rest, |(j, _)| j)
        });
        let wired = flutter_section.is_some_and(|job| job.contains("generate-flutter-shards"));
        if !wired {
            findings.push(Finding::error(
                ".github/workflows/ci.yml",
                1,
                "flutter-test-shard-wiring",
                "`flutter-test` job in `.github/workflows/ci.yml` does not invoke `generate-flutter-shards`.",
                "Run `./target/release/bistre-tool generate-flutter-shards` before `flutter test` in `flutter-test`.",
            ));
        }
    }
}

fn discover_flutter_test_suites(test_root: &Path) -> Vec<String> {
    let mut dart_files: Vec<String> = io_util::collect_files(test_root)
        .into_iter()
        .filter(|p| {
            p.extension()
                .is_some_and(|e| e.eq_ignore_ascii_case("dart"))
        })
        .filter_map(|p| match p.strip_prefix(test_root) {
            Ok(rel) => Some(normalize_posix_rel(&rel.to_string_lossy())),
            Err(_) => None,
        })
        .collect();
    dart_files.sort();

    let mut suites = Vec::new();
    let mut candidate_suite_files = Vec::new();
    let mut imported_basenames = BTreeSet::new();

    for rel in &dart_files {
        if rel.starts_with("shards/") {
            continue;
        }
        if rel.ends_with("_test.dart") {
            if !is_excluded_flutter_test(rel) {
                suites.push(rel.clone());
            }
        } else if rel.ends_with("_suite.dart") {
            candidate_suite_files.push(rel.clone());
        }

        if let Some(src) = read_string_opt(&test_root.join(rel)) {
            collect_imported_suite_basenames(&src, &mut imported_basenames);
        }
    }

    for rel in candidate_suite_files {
        let basename = Path::new(&rel)
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or(&rel);
        if imported_basenames.contains(basename) {
            continue;
        }
        if read_string_opt(&test_root.join(&rel)).is_some_and(|src| has_top_level_main(&src)) {
            suites.push(rel);
        }
    }

    suites.sort();
    suites
}

fn collect_imported_suite_basenames(src: &str, out: &mut BTreeSet<String>) {
    for raw_line in src.lines() {
        let trimmed = raw_line.trim_start();
        if !trimmed.starts_with("import ")
            && !trimmed.starts_with("import'")
            && !trimmed.starts_with("import\"")
        {
            continue;
        }
        let Some(uri) = extract_first_quoted_string(trimmed) else {
            continue;
        };
        if uri.ends_with("_suite.dart") {
            let basename = uri.rsplit('/').next().unwrap_or(uri);
            out.insert(basename.to_owned());
        }
    }
}

fn extract_first_quoted_string(line: &str) -> Option<&str> {
    for quote in ['\'', '"'] {
        if let Some((_, after)) = line.split_once(quote)
            && let Some((val, _)) = after.split_once(quote)
        {
            return Some(val);
        }
    }
    None
}

fn has_top_level_main(src: &str) -> bool {
    src.lines()
        .any(|line| line.starts_with("void main(") || line.starts_with("Future<void> main("))
}

fn is_excluded_flutter_test(test_rel: &str) -> bool {
    test_rel.starts_with("shards/")
        || test_rel == "gallery_test.dart"
        || test_rel == "ffi_roundtrip_test.dart"
}

fn is_generated_shard_repo_rel(rel: &str) -> bool {
    let normalized = normalize_posix_rel(rel);
    normalized
        .strip_prefix("apps/bistre_app/test/shards/")
        .is_some_and(is_generated_shard_filename)
}

fn is_generated_shard_filename(name: &str) -> bool {
    !name.contains('/') && name.starts_with("shard_") && name.ends_with("_test.dart")
}

fn prioritize_ahem_suite(bucket: &mut Vec<String>) {
    if let Some(pos) = bucket.iter().position(|rel| rel == AHEM_FIRST_SUITE)
        && pos > 0
    {
        let item = bucket.remove(pos);
        bucket.insert(0, item);
    }
}

fn assign_unique_aliases(bucket: &[String]) -> Vec<(String, String)> {
    let mut used = BTreeSet::new();
    let mut out = Vec::with_capacity(bucket.len());
    for rel in bucket {
        let base = dart_import_alias(rel);
        let alias = if used.insert(base.clone()) {
            base
        } else {
            let mut suffix = 2usize;
            loop {
                let candidate = format!("{base}_{suffix}");
                if used.insert(candidate.clone()) {
                    break candidate;
                }
                suffix += 1;
            }
        };
        out.push((rel.clone(), alias));
    }
    out
}

/// Derives a valid Dart import alias from a POSIX relative test path.
pub(crate) fn dart_import_alias(rel_posix: &str) -> String {
    let normalized = normalize_posix_rel(rel_posix);
    let stem = normalized.strip_suffix(".dart").unwrap_or(&normalized);
    let raw: String = stem
        .chars()
        .map(|ch| {
            if ch.is_ascii_alphanumeric() || ch == '_' {
                ch
            } else {
                '_'
            }
        })
        .collect();
    let needs_prefix = raw.is_empty()
        || raw.as_bytes().first().is_some_and(u8::is_ascii_digit)
        || is_dart_reserved_word(&raw);
    if needs_prefix {
        format!("suite_{raw}")
    } else {
        raw
    }
}

fn render_shard_dart(shard_num: usize, suites: &[(String, String)]) -> String {
    let mut out = String::from(
        "// GENERATED CODE - DO NOT MODIFY BY HAND\n\
         // Regenerate with `bistre-tool generate-flutter-shards`.\n\n",
    );
    let import_entries: BTreeMap<&str, &str> = suites
        .iter()
        .map(|(rel, alias)| (rel.as_str(), alias.as_str()))
        .collect();
    for (rel, alias) in import_entries {
        let single_line = format!("import '../{rel}' as {alias};");
        if single_line.len() <= DART_FORMAT_MAX_LINE_LEN {
            let _ = writeln!(out, "{single_line}");
        } else {
            let _ = writeln!(out, "import '../{rel}'\n    as {alias};");
        }
    }
    let _ = writeln!(
        out,
        "import 'shard_harness.dart';\n\n\
         /// Generated Flutter test shard {shard_num} ({} suites).\n\
         const List<ShardSuite> shard{shard_num}Suites = <ShardSuite>[",
        suites.len()
    );
    for (rel, alias) in suites {
        let single_line = format!("  ShardSuite('{rel}', {alias}.main),");
        if single_line.len() <= DART_FORMAT_MAX_LINE_LEN {
            let _ = writeln!(out, "{single_line}");
        } else {
            let _ = writeln!(out, "  ShardSuite(\n    '{rel}',\n    {alias}.main,\n  ),");
        }
    }
    let _ = writeln!(
        out,
        "];\n\nvoid main() => runShard(shard{shard_num}Suites);"
    );
    out
}

fn remove_stale_shard_files(
    repo_root: &Path,
    expected_names: &BTreeSet<String>,
) -> Result<Vec<String>, String> {
    let shards_dir = repo_root.join("apps/bistre_app/test/shards");
    if !io_util::path_is_dir(&shards_dir) {
        return Ok(Vec::new());
    }
    let entries = std::fs::read_dir(&shards_dir)
        .map_err(|err| format!("failed to read {}: {err}", shards_dir.display()))?;
    let mut removed = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if is_generated_shard_filename(name) && !expected_names.contains(name) {
            std::fs::remove_file(&path)
                .map_err(|err| format!("failed to remove stale shard {}: {err}", path.display()))?;
            removed.push(format!("apps/bistre_app/test/shards/{name}"));
        }
    }
    removed.sort();
    Ok(removed)
}

#[cfg(test)]
#[path = "shard_checks_tests.rs"]
mod tests;
