//! Hygiene guards for generated Flutter test shards.

use std::collections::BTreeSet;
use std::path::Path;

use crate::Finding;
use crate::io_util::{self, read_string_opt};

use super::{
    DEFAULT_FLUTTER_SHARDS, discover_flutter_test_suites, is_generated_shard_repo_rel,
    plan_flutter_shards,
};

const SHARDS_GITIGNORE_ENTRY: &str = "apps/bistre_app/test/shards/shard_*_test.dart";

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
                "Fix `plan_flutter_shards` in `tools/bistre-tool/src/shard_checks/mod.rs`.",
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
                "Fix shard partitioning in `tools/bistre-tool/src/shard_checks/mod.rs`.",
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
