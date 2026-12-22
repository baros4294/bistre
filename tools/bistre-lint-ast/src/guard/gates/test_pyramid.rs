//! Workspace-level Flutter test pyramid caps, gallery-to-golden PNG bijection, and 4-shard coverage.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::Path;

use crate::Finding;
use crate::guard::fs_util::{has_ext_ci, lazy_re, read_string_opt};
use crate::guard::policy_lock::{
    FLUTTER_TEST_FILES_BASE_BUDGET, FLUTTER_TEST_FILES_PER_FEATURE, MAX_FAKE_GATEWAY_BYTES,
    MAX_FLUTTER_SUPPORT_FILES, MAX_GOLDEN_BASELINES,
};

const FLUTTER_SHARDS: &[&str] = &[
    "apps/bistre_app/test/shards/shard_1_test.dart",
    "apps/bistre_app/test/shards/shard_2_test.dart",
    "apps/bistre_app/test/shards/shard_3_test.dart",
    "apps/bistre_app/test/shards/shard_4_test.dart",
];
const SHARD_EXCLUDED_SUITES: &[&str] = &["apps/bistre_app/test/gallery_test.dart"];
const ALL_TESTS_RUNNER_REL: &str = "apps/bistre_app/test/all_tests_runner.dart";

lazy_re!(
    RE_SHARD_ENTRY,
    r#"ShardSuite\s*\(\s*['"]([^'"]+_test\.dart)['"]\s*,([^)]*)\)"#
);
lazy_re!(
    RE_FFI_TAG,
    r#"tags\s*:\s*(?:const\s+)?(?:<String>\s*)?\[[^\]]*['"]ffi['"][^\]]*\]"#
);
lazy_re!(
    RE_SHOOT_PNG,
    r"\b[A-Za-z_][A-Za-z0-9_]*\.shoot\(\s*'([a-z0-9_-]+)'"
);
lazy_re!(RE_MATRIX_PNG, r"'(matrix-[a-z0-9_-]+)'");
lazy_re!(RE_SHEET_PNG, r"'(sheet-[a-z0-9_-]+)(?:\.png)?'");

pub(crate) fn is_flutter_shard_entrypoint(rel: &str) -> bool {
    rel.starts_with("apps/bistre_app/test/shards/") && rel.ends_with("_test.dart")
}

/// Checks Flutter test pyramid caps, golden bijection, and 4-shard coverage across the workspace.
pub(crate) fn check_flutter_pyramid_and_shards(
    repo_root: &Path,
    files: &[String],
    findings: &mut Vec<Finding>,
) {
    let flutter_tests = files
        .iter()
        .filter(|rel| {
            rel.starts_with("apps/bistre_app/test/")
                && rel.ends_with("_test.dart")
                && !is_flutter_shard_entrypoint(rel)
        })
        .count();
    let feature_dirs: BTreeSet<&str> = files
        .iter()
        .filter_map(|rel| rel.strip_prefix("apps/bistre_app/lib/features/"))
        .filter_map(|rest| rest.split('/').next())
        .filter(|seg| !seg.is_empty())
        .collect();
    let max_flutter_tests =
        FLUTTER_TEST_FILES_BASE_BUDGET + feature_dirs.len() * FLUTTER_TEST_FILES_PER_FEATURE;
    if flutter_tests > max_flutter_tests {
        findings.push(Finding::error(
            "apps/bistre_app/test",
            1,
            "test-hygiene",
            format!(
                "apps/bistre_app/test has {flutter_tests} `*_test.dart` files (> {max_flutter_tests} feature-proportional cap for {} features).",
                feature_dirs.len()
            ),
            "Consolidate related Flutter tests into existing domain suites.",
        ));
    }
    let support_files = files
        .iter()
        .filter(|rel| rel.starts_with("apps/bistre_app/test/support/") && has_ext_ci(rel, "dart"))
        .count();
    if support_files > MAX_FLUTTER_SUPPORT_FILES {
        findings.push(Finding::error(
            "apps/bistre_app/test/support",
            1,
            "test-hygiene",
            format!("apps/bistre_app/test/support has {support_files} files (> {MAX_FLUTTER_SUPPORT_FILES} cap)."),
            "Keep Flutter test support utilities minimal and cohesive.",
        ));
    }
    for rel in files {
        if rel.starts_with("apps/bistre_app/test/") && rel.contains("fake_engine_gateway") {
            findings.push(Finding::error(
                rel,
                1,
                "test-gateway",
                "legacy `fake_engine_gateway` is retired; use `RecordingStubGateway`.",
                "Migrate to `RecordingStubGateway`.",
            ));
        }
    }
    let stub_rel = "apps/bistre_app/test/support/recording_stub_gateway.dart";
    if let Ok(meta) = fs::metadata(repo_root.join(stub_rel)) {
        let len = usize::try_from(meta.len()).unwrap_or(usize::MAX);
        if len > MAX_FAKE_GATEWAY_BYTES {
            findings.push(Finding::error(
                stub_rel,
                1,
                "test-gateway",
                format!("is {len} bytes (> {MAX_FAKE_GATEWAY_BYTES} cap)."),
                "Keep RecordingStubGateway compact (<= 12 KB).",
            ));
        }
    }
    check_goldens_bijection(repo_root, files, findings);
    check_flutter_shards_coverage(repo_root, files, findings);
}

fn check_goldens_bijection(repo_root: &Path, files: &[String], findings: &mut Vec<Finding>) {
    let golden_pngs: BTreeSet<String> = files
        .iter()
        .filter(|rel| {
            rel.starts_with("apps/bistre_app/test/goldens/linux/") && has_ext_ci(rel, "png")
        })
        .filter_map(|rel| rel.rsplit('/').next().map(str::to_owned))
        .collect();
    if golden_pngs.len() > MAX_GOLDEN_BASELINES {
        findings.push(Finding::error(
            "apps/bistre_app/test/goldens/linux",
            1,
            "test-hygiene",
            format!("apps/bistre_app/test/goldens/linux has {} PNG baselines (> {MAX_GOLDEN_BASELINES} cap).", golden_pngs.len()),
            "Keep golden PNG baselines within the 96-file cap.",
        ));
    }
    let Some(gallery_text) =
        read_string_opt(&repo_root.join("apps/bistre_app/test/gallery_test.dart"))
    else {
        return;
    };
    if golden_pngs.is_empty() {
        return;
    }
    let rendered = extract_rendered_gallery_pngs(repo_root, files, &gallery_text);
    if rendered.is_empty() {
        return;
    }
    let orphans: Vec<&str> = golden_pngs
        .difference(&rendered)
        .map(String::as_str)
        .collect();
    let missing: Vec<&str> = rendered
        .difference(&golden_pngs)
        .map(String::as_str)
        .collect();
    if !orphans.is_empty() {
        let sample: Vec<&str> = orphans.iter().take(5).copied().collect();
        findings.push(Finding::error(
            "apps/bistre_app/test/goldens/linux",
            1,
            "test-hygiene",
            format!(
                "has {} orphan golden PNG(s): {}.",
                orphans.len(),
                sample.join(", ")
            ),
            "Delete unused golden PNG baselines or wire them in gallery_test.dart.",
        ));
    }
    if !missing.is_empty() {
        let sample: Vec<&str> = missing.iter().take(5).copied().collect();
        findings.push(Finding::error(
            "apps/bistre_app/test/gallery_test.dart",
            1,
            "test-hygiene",
            format!(
                "renders {} scene(s) missing committed PNG baseline(s): {}.",
                missing.len(),
                sample.join(", ")
            ),
            "Regenerate Linux golden baselines for all gallery scenes.",
        ));
    }
}

fn extract_rendered_gallery_pngs(
    repo_root: &Path,
    files: &[String],
    gallery_text: &str,
) -> BTreeSet<String> {
    let mut registry_sources = vec![gallery_text.to_owned()];
    for rel in files {
        if rel.starts_with("apps/bistre_app/test/gallery_")
            && has_ext_ci(rel, "dart")
            && rel != "apps/bistre_app/test/gallery_test.dart"
            && let Some(text) = read_string_opt(&repo_root.join(rel))
        {
            registry_sources.push(text);
        }
    }
    let helper_text = format!(
        "{}\n{}",
        read_string_opt(&repo_root.join("apps/bistre_app/test/support/gallery_scenes.dart"))
            .unwrap_or_default(),
        read_string_opt(&repo_root.join("apps/bistre_app/test/support/gallery_harness.dart"))
            .unwrap_or_default(),
    );
    let mut rendered = BTreeSet::new();
    for re in [RE_SHOOT_PNG.as_ref(), RE_MATRIX_PNG.as_ref()]
        .into_iter()
        .flatten()
    {
        for source in &registry_sources {
            for caps in re.captures_iter(source) {
                if let Some(m) = caps.get(1) {
                    rendered.insert(format!("{}.png", m.as_str()));
                }
            }
        }
    }
    if let Some(re) = RE_SHEET_PNG.as_ref() {
        for source in registry_sources
            .iter()
            .map(String::as_str)
            .chain(std::iter::once(helper_text.as_str()))
        {
            for caps in re.captures_iter(source) {
                if let Some(m) = caps.get(1) {
                    rendered.insert(format!("{}.png", m.as_str()));
                }
            }
        }
    }
    rendered
}

fn check_flutter_shards_coverage(repo_root: &Path, files: &[String], findings: &mut Vec<Finding>) {
    const PREFIX: &str = "apps/bistre_app/test/";
    if !files
        .iter()
        .any(|rel| rel == ALL_TESTS_RUNNER_REL || rel.starts_with("apps/bistre_app/test/shards/"))
    {
        return;
    }
    let tracked: BTreeSet<&str> = files.iter().map(String::as_str).collect();
    let mut first_shard: BTreeMap<String, &str> = BTreeMap::new();
    for &shard_rel in FLUTTER_SHARDS {
        scan_one_shard(repo_root, shard_rel, &tracked, &mut first_shard, findings);
    }
    for rel in files {
        if !rel.starts_with(PREFIX)
            || !rel.ends_with("_test.dart")
            || SHARD_EXCLUDED_SUITES.contains(&rel.as_str())
            || is_flutter_shard_entrypoint(rel)
        {
            continue;
        }
        let suite_rel = rel.get(PREFIX.len()..).unwrap_or("");
        if !first_shard.contains_key(suite_rel) {
            findings.push(Finding::error(
                "apps/bistre_app/test/shards",
                1,
                "test-shard-coverage",
                format!("does not register `{suite_rel}` in any shard_{{1..4}}_test.dart."),
                "Add the new test suite to one of shard_1..4_test.dart.",
            ));
        }
    }
}

fn scan_one_shard(
    repo_root: &Path,
    shard_rel: &'static str,
    tracked: &BTreeSet<&str>,
    first_shard: &mut BTreeMap<String, &'static str>,
    findings: &mut Vec<Finding>,
) {
    const PREFIX: &str = "apps/bistre_app/test/";
    let text = tracked
        .contains(shard_rel)
        .then(|| read_string_opt(&repo_root.join(shard_rel)))
        .flatten();
    let Some(text) = text.filter(|s| !s.trim().is_empty()) else {
        findings.push(Finding::error(
            shard_rel,
            1,
            "test-shard-coverage",
            "missing or empty required Flutter test shard entrypoint.",
            "Maintain all 4 Flutter test shards under apps/bistre_app/test/shards/.",
        ));
        return;
    };
    let Some(re) = RE_SHARD_ENTRY.as_ref() else {
        return;
    };
    let caps_list: Vec<regex::Captures<'_>> = re.captures_iter(&text).collect();
    if caps_list.is_empty() {
        findings.push(Finding::error(
            shard_rel,
            1,
            "test-shard-coverage",
            "registers 0 suites; distribute non-gallery suites across all 4 shards.",
            "Register domain test suites in every shard.",
        ));
        return;
    }
    for caps in caps_list {
        let suite_rel = caps.get(1).map_or("", |m| m.as_str());
        let rest = caps.get(2).map_or("", |m| m.as_str());
        let full_rel = format!("{PREFIX}{suite_rel}");
        if let Some(&prev) = first_shard.get(suite_rel) {
            findings.push(Finding::error(
                shard_rel,
                1,
                "test-shard-coverage",
                format!("registers duplicate suite `{suite_rel}` (already in {prev})."),
                "Keep each Flutter suite registered in exactly one shard.",
            ));
        } else {
            first_shard.insert(suite_rel.to_owned(), shard_rel);
        }
        if !tracked.contains(full_rel.as_str())
            || SHARD_EXCLUDED_SUITES.contains(&full_rel.as_str())
            || is_flutter_shard_entrypoint(&full_rel)
        {
            findings.push(Finding::error(shard_rel, 1, "test-shard-coverage", format!("registers nonexistent or excluded suite `{suite_rel}`; prune stale shard entry."), "Remove stale or excluded suite entries from test shards."));
        }
        if suite_rel == "ffi_roundtrip_test.dart"
            && !RE_FFI_TAG.as_ref().is_some_and(|r| r.is_match(rest))
        {
            findings.push(Finding::error(
                shard_rel,
                1,
                "test-shard-coverage",
                "registers `ffi_roundtrip_test.dart` without required `tags: <String>['ffi']`.",
                "Tag `ffi_roundtrip_test.dart` with `'ffi'` in its ShardSuite entry.",
            ));
        }
    }
}
