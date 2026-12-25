//! Unit tests for extended native spec-parity checks: Spec 11 runtime budgets & CI routing,
//! cross-doc Android FGS tokens, Spec 09 i18n widgets & catalog counts, `CONTRIBUTING.md`
//! mutation targets, `justfile` Flutter shards, and `Cargo.toml` profile/budget comments.

use std::fs;
use std::path::{Path, PathBuf};

use crate::guard::fs_util::atomic_write_bytes;
use crate::guard::gates::doc_indexes::check_doc_paths_and_indexes;
use crate::guard::gates::spec_parity::check_spec_parity;

fn make_tmp_dir(tag: &str) -> Result<PathBuf, String> {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../target/bistre_guard_spec_parity_ext_tmp")
        .join(format!("{tag}_{}", std::process::id()));
    if fs::remove_dir_all(&dir).is_err() {
        // Scratch directory may not exist yet.
    }
    fs::create_dir_all(&dir).map_err(|e| format!("create_dir_all failed: {e}"))?;
    Ok(dir)
}

fn rm_dir(dir: &Path) {
    if fs::remove_dir_all(dir).is_err() {
        // Best-effort cleanup.
    }
}

fn seed_extended_fixture(root: &Path) -> Result<Vec<String>, String> {
    seed_extended_sources(root)?;
    seed_extended_docs(root)
}

fn seed_extended_sources(root: &Path) -> Result<(), String> {
    atomic_write_bytes(
        &root.join("crates/bistre-daemon/src/ipc_server.rs"),
        b"const MAX_IPC_CONNECTIONS: usize = 64;\n",
    )?;
    atomic_write_bytes(
        &root.join("apps/bistre_app/lib/main.dart"),
        b"  PaintingBinding.instance.imageCache..maximumSizeBytes = 8 << 20;\n",
    )?;
    atomic_write_bytes(
        &root.join("apps/bistre_app/lib/features/shell/controller/folio_controller_boot.dart"),
        b"  PaintingBinding.instance.imageCache..maximumSizeBytes = 4 << 20;\n",
    )?;
    atomic_write_bytes(
        &root.join("apps/bistre_app/lib/platform/host_memory.dart"),
        concat!(
            "const int kGpuResourceCacheNormalBytes = 16 * 1024 * 1024;\n",
            "const int kGpuResourceCacheLowMemoryBytes = 12 * 1024 * 1024;\n",
        )
        .as_bytes(),
    )?;
    atomic_write_bytes(
        &root.join("apps/bistre_app/android/app/src/main/AndroidManifest.xml"),
        concat!(
            "<manifest><application>\n",
            "<service android:name=\".BistreAgentService\" android:exported=\"false\" ",
            "android:foregroundServiceType=\"dataSync|microphone|mediaPlayback|shortService\" />\n",
            "</application></manifest>\n",
        )
        .as_bytes(),
    )?;
    atomic_write_bytes(
        &root.join("tools/bistre_guard/scripts/ci_planner.py"),
        concat!(
            "GITHUB_SCRIPT_JOBS: Dict[str, Set[str]] = {\n",
            "    \".github/scripts/install-actionlint.sh\": {\"guard-and-lint\"},\n",
            "}\n",
            "extra_jobs.update(GITHUB_SCRIPT_JOBS.get(f, ALL_JOBS))\n",
        )
        .as_bytes(),
    )?;
    atomic_write_bytes(
        &root.join("tools/bistre_lints/lib/src/forbid_hardcoded_ui_strings.dart"),
        concat!(
            "static const Set<String> positionalTextTargets = <String>{'Text', 'InkText'};\n",
            "static const Map<String, Set<String>> namedStringArgs = <String, Set<String>>{\n",
            "  'TextSpan': <String>{'text'},\n",
            "  'HoverHint': <String>{'message'},\n",
            "};\n",
        )
        .as_bytes(),
    )?;
    for loc in ["en", "vi", "ar"] {
        atomic_write_bytes(
            &root.join(format!("l10n/catalog/{loc}.bistre-l10n.json")),
            br#"{"locale":"en","entries":{"a":{"message":"A"},"b":{"message":"B"}}}"#,
        )?;
    }
    atomic_write_bytes(
        &root.join(".github/workflows/mutants.yml"),
        concat!(
            "on:\n",
            "  pull_request:\n",
            "    paths:\n",
            "      - \"crates/bistre-storage/**\"\n",
            "      - \"crates/bistre-core/src/providers/sse.rs\"\n",
            "jobs:\n",
            "  cargo-mutants-windows:\n",
            "    runs-on: windows-2025\n",
        )
        .as_bytes(),
    )?;
    atomic_write_bytes(
        &root.join("apps/bistre_app/test/shards/shard_1_test.dart"),
        b"const a = [ShardSuite('a_test.dart', m), ShardSuite('b_test.dart', m)];\n",
    )?;
    atomic_write_bytes(
        &root.join("apps/bistre_app/test/shards/shard_2_test.dart"),
        b"const b = [ShardSuite('c_test.dart', m)];\n",
    )
}

fn seed_extended_docs(root: &Path) -> Result<Vec<String>, String> {
    atomic_write_bytes(
        &root.join("docs/specs/11-performance-and-budgets.md"),
        concat!(
            "- `PaintingBinding.instance.imageCache` caps at 8 MiB (4 MiB in low-memory mode).\n",
            "- Android `BistreAgentService` (`dataSync|microphone|mediaPlayback|shortService`) serves at most 64 concurrent IPC connections.\n",
            "- caps the Skia GPU resource cache at 12 MiB (16 MiB on normal hosts, via `SystemChannels.skia`).\n",
            "| `target/` (all Cargo profiles) | ≤ 4.0 GiB | `just disk` |\n",
            "- Plan Affected Jobs routes mapped `.github/scripts/*` via `GITHUB_SCRIPT_JOBS`.\n",
        )
        .as_bytes(),
    )?;
    atomic_write_bytes(
        &root.join("docs/specs/09-i18n-and-ai-translation.md"),
        concat!(
            "- `bistre_forbid_hardcoded_ui_strings` checks `Text`, `InkText`, `TextSpan`, `HoverHint`.\n",
            "- exact key parity (`2` keys each).\n",
        )
        .as_bytes(),
    )?;
    atomic_write_bytes(
        &root.join("docs/adr/adr-0012-android-fgs-run-scoped.md"),
        b"- `BistreAgentService` (`dataSync|microphone|mediaPlayback|shortService`).\n",
    )?;
    atomic_write_bytes(
        &root.join("docs/adr/adr-0013-sleep-immunity-and-active-scoped-daemon.md"),
        b"- Android: `BistreAgentService` (`dataSync|microphone|mediaPlayback|shortService`).\n",
    )?;
    atomic_write_bytes(
        &root.join("CONTRIBUTING.md"),
        concat!(
            "### Local Mutation Testing\n",
            "Covers `crates/bistre-storage`, `crates/bistre-core/src/providers/sse.rs`, and `cargo-mutants-windows`.\n",
        )
        .as_bytes(),
    )?;
    atomic_write_bytes(
        &root.join("justfile"),
        b"# Run all 3 non-gallery Flutter test suites across 4 parallel shards\n",
    )?;
    atomic_write_bytes(
        &root.join("Cargo.toml"),
        concat!(
            "# Keeps `target/` within the 4.0 GiB budget.\n",
            "# Desktop uses `[profile.release-daemon]` (`panic = \"abort\"`, `opt-level = \"z\"`).\n",
            "[profile.release-daemon]\n",
            "opt-level = \"z\"\n",
        )
        .as_bytes(),
    )?;
    Ok(vec![
        "docs/specs/09-i18n-and-ai-translation.md".to_owned(),
        "docs/specs/11-performance-and-budgets.md".to_owned(),
        "docs/adr/adr-0012-android-fgs-run-scoped.md".to_owned(),
        "docs/adr/adr-0013-sleep-immunity-and-active-scoped-daemon.md".to_owned(),
    ])
}

#[test]
fn extended_parity_passes_on_synchronized_fixture() -> Result<(), String> {
    let tmp = make_tmp_dir("ok")?;
    let files = seed_extended_fixture(&tmp)?;
    let mut findings = Vec::new();
    check_spec_parity(&tmp, &files, &mut findings);
    assert!(
        findings.is_empty(),
        "expected zero findings on synced extended fixture, got: {findings:?}"
    );
    rm_dir(&tmp);
    Ok(())
}

#[test]
fn extended_parity_flags_spec11_runtime_and_ci_routing_drift() -> Result<(), String> {
    let tmp = make_tmp_dir("spec11_drift")?;
    let files = seed_extended_fixture(&tmp)?;
    atomic_write_bytes(
        &tmp.join("docs/specs/11-performance-and-budgets.md"),
        concat!(
            "- `PaintingBinding.instance.imageCache` caps at 16 MiB (8 MiB in low-memory mode).\n",
            "- Android `BistreAgentService` (`specialUse`) serves at most 16 concurrent IPC connections.\n",
            "- caps the Skia GPU resource cache at 32 MiB (48 MiB on normal hosts, via `SystemChannels.skia`).\n",
            "| `target/` (all Cargo profiles) | ≤ 4.0 GiB | `just disk` |\n",
            "- Plan Affected Jobs: any `.github/` change runs everything.\n",
        )
        .as_bytes(),
    )?;

    let mut findings = Vec::new();
    check_spec_parity(&tmp, &files, &mut findings);
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("MAX_IPC_CONNECTIONS"))
    );
    assert!(findings.iter().any(|f| f.message.contains("imageCache")));
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("Skia GPU cache"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("GITHUB_SCRIPT_JOBS"))
    );
    assert!(findings.iter().any(|f| f.message.contains("specialUse")));

    rm_dir(&tmp);
    Ok(())
}

#[test]
fn extended_parity_flags_spec09_adr_fgs_contributing_justfile_and_cargo_drift() -> Result<(), String>
{
    let tmp = make_tmp_dir("other_drift")?;
    let files = seed_extended_fixture(&tmp)?;
    atomic_write_bytes(
        &tmp.join("docs/specs/09-i18n-and-ai-translation.md"),
        concat!(
            "- `bistre_forbid_hardcoded_ui_strings` checks `Text`, `InkText`, `TextSpan`.\n",
            "- exact key parity (`1,620` keys each).\n",
        )
        .as_bytes(),
    )?;
    atomic_write_bytes(
        &tmp.join("docs/adr/adr-0012-android-fgs-run-scoped.md"),
        b"- `BistreAgentService` (`FOREGROUND_SERVICE_SPECIAL_USE`).\n",
    )?;
    atomic_write_bytes(
        &tmp.join("CONTRIBUTING.md"),
        b"### Local Mutation Testing\nCovers `crates/bistre-storage`.\n",
    )?;
    atomic_write_bytes(
        &tmp.join("justfile"),
        b"# Run all 33 non-gallery Flutter test suites across 4 parallel shards\n",
    )?;
    atomic_write_bytes(
        &tmp.join("Cargo.toml"),
        concat!(
            "# Keeps `target/` within the 5.0 GiB budget.\n",
            "# Desktop uses `[profile.release-daemon]` (`panic = \"abort\"`, `opt-level = \"s\"`).\n",
            "[profile.release-daemon]\n",
            "opt-level = \"z\"\n",
        )
        .as_bytes(),
    )?;

    let mut findings = Vec::new();
    check_spec_parity(&tmp, &files, &mut findings);
    assert!(findings.iter().any(|f| f.message.contains("HoverHint")));
    assert!(findings.iter().any(|f| f.message.contains("1,620")));
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("FOREGROUND_SERVICE_SPECIAL_USE"))
    );
    assert!(findings.iter().any(|f| f.message.contains("sse.rs")));
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("cargo-mutants-windows"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.file == "justfile" && f.message.contains("33"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.file == "Cargo.toml" && f.message.contains("5.0"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.file == "Cargo.toml" && f.message.contains("opt-level"))
    );

    rm_dir(&tmp);
    Ok(())
}

#[test]
fn doc_indexes_verifies_bare_dart_and_rs_filenames_in_specs_and_adrs() -> Result<(), String> {
    let tmp = make_tmp_dir("bare_filenames")?;
    atomic_write_bytes(
        &tmp.join("AGENTS.md"),
        b"# AGENTS.md\nUpdate documentation in the same change.\n00-architecture ADR-0001 ADR-0002\n",
    )?;
    atomic_write_bytes(
        &tmp.join("docs/specs/00-architecture.md"),
        concat!(
            "# Spec 00\n## 6. Implementation Status\n",
            "- Live files `live_widget.dart` and `live_core.rs` pass.\n",
            "- Dead files `deleted_test.dart` and `missing_mod.rs` fail.\n",
            "- Symbolic `*.dart` and `foo_*.rs` are skipped.\n",
            "```dart\n// fenced `ignored_in_fence.dart` is skipped\n```\n",
        )
        .as_bytes(),
    )?;
    atomic_write_bytes(
        &tmp.join("docs/adr/adr-0001-active.md"),
        concat!(
            "# ADR-0001\n- Status: Accepted\n## Context\n## Decision\n",
            "## Rejected Alternatives\n## Consequences & Verification\n",
            "- Cites `stale_adr_file.dart`.\n",
        )
        .as_bytes(),
    )?;
    atomic_write_bytes(
        &tmp.join("docs/adr/adr-0002-old.md"),
        concat!(
            "# ADR-0002\n- Status: Superseded by ADR-0001\n## Context\n## Decision\n",
            "## Rejected Alternatives\n## Consequences & Verification\n",
            "- Historical `removed_story.rs` is skipped.\n",
        )
        .as_bytes(),
    )?;
    let files = vec![
        "AGENTS.md".to_owned(),
        "apps/bistre_app/lib/live_widget.dart".to_owned(),
        "crates/bistre-core/src/live_core.rs".to_owned(),
        "docs/specs/00-architecture.md".to_owned(),
        "docs/adr/adr-0001-active.md".to_owned(),
        "docs/adr/adr-0002-old.md".to_owned(),
    ];
    let mut findings = Vec::new();
    check_doc_paths_and_indexes(&tmp, &files, &mut findings);
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "doc-path" && f.message.contains("deleted_test.dart"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "doc-path" && f.message.contains("missing_mod.rs"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "doc-path" && f.message.contains("stale_adr_file.dart"))
    );
    assert!(
        !findings
            .iter()
            .any(|f| f.message.contains("live_widget.dart"))
    );
    assert!(!findings.iter().any(|f| f.message.contains("live_core.rs")));
    assert!(
        !findings
            .iter()
            .any(|f| f.message.contains("ignored_in_fence.dart"))
    );
    assert!(
        !findings
            .iter()
            .any(|f| f.message.contains("removed_story.rs"))
    );

    rm_dir(&tmp);
    Ok(())
}

#[test]
fn extended_parity_supports_mutants_target_manifest_mode() -> Result<(), String> {
    let tmp = make_tmp_dir("mutants_manifest")?;
    let files = seed_extended_fixture(&tmp)?;
    atomic_write_bytes(
        &tmp.join(".github/mutants-targets.txt"),
        b"# targets\ncrates/bistre-storage/src/lib.rs\ncrates/bistre-core/src/providers/sse.rs\n",
    )?;
    atomic_write_bytes(
        &tmp.join(".github/workflows/mutants.yml"),
        concat!(
            "on:\n",
            "  pull_request:\n",
            "    paths:\n",
            "      - \".github/mutants-targets.txt\"\n",
            "      - \".github/workflows/mutants.yml\"\n",
            "      - \"crates/bistre-storage/src/lib.rs\"\n",
            "      - \"crates/bistre-core/src/providers/sse.rs\"\n",
            "jobs:\n",
            "  cargo-mutants-windows:\n",
            "    runs-on: windows-2025\n",
        )
        .as_bytes(),
    )?;
    atomic_write_bytes(
        &tmp.join("CONTRIBUTING.md"),
        concat!(
            "### Local Mutation Testing\n",
            "Uses `.github/mutants-targets.txt` and `cargo-mutants-windows`.\n",
        )
        .as_bytes(),
    )?;

    let mut findings = Vec::new();
    check_spec_parity(&tmp, &files, &mut findings);
    assert!(
        findings.is_empty(),
        "expected zero findings in manifest mode, got: {findings:?}"
    );

    atomic_write_bytes(
        &tmp.join("CONTRIBUTING.md"),
        b"### Local Mutation Testing\nUses `cargo-mutants-windows`.\n",
    )?;
    atomic_write_bytes(
        &tmp.join(".github/mutants-targets.txt"),
        b"crates/bistre-storage/src/lib.rs\ncrates/bistre-core/src/providers/missing.rs\n",
    )?;
    let mut drift_findings = Vec::new();
    check_spec_parity(&tmp, &files, &mut drift_findings);
    assert!(
        drift_findings
            .iter()
            .any(|f| f.file == "CONTRIBUTING.md" && f.message.contains("mutants-targets.txt"))
    );
    assert!(
        drift_findings
            .iter()
            .any(|f| f.file == ".github/workflows/mutants.yml" && f.message.contains("missing.rs"))
    );

    rm_dir(&tmp);
    Ok(())
}

#[test]
fn schema_version_pr_lint_count_parity() -> Result<(), String> {
    let tmp = make_tmp_dir("schema_pr_lint_parity")?;
    atomic_write_bytes(
        &tmp.join("crates/bistre-storage/src/lib.rs"),
        b"pub const CURRENT_SCHEMA_VERSION: u32 = 24;\n",
    )?;
    atomic_write_bytes(
        &tmp.join("docs/specs/01-canonical-history-and-storage.md"),
        b"# Spec 01\n## 18. Schema v24 (`CURRENT_SCHEMA_VERSION = 24`)\n",
    )?;
    atomic_write_bytes(
        &tmp.join("README.md"),
        b"crates/bistre-storage Single-writer SQLite WAL actor, Expand-Contract migrations (v24)\n",
    )?;
    atomic_write_bytes(
        &tmp.join(".github/PULL_REQUEST_TEMPLATE.md"),
        b"- [ ] all 2 `bistre_lints` rules pass\n",
    )?;
    atomic_write_bytes(
        &tmp.join("tools/bistre_lints/lib/src/rule_one.dart"),
        b"const code = LintCode(name: 'bistre_rule_one');\n",
    )?;
    atomic_write_bytes(
        &tmp.join("tools/bistre_lints/lib/src/rule_two.dart"),
        b"const code = LintCode(name: 'bistre_rule_two');\n",
    )?;
    atomic_write_bytes(
        &tmp.join("tools/bistre_lints/lib/src/ast_helpers.dart"),
        b"// helper without rule definition\n",
    )?;
    let files = vec![
        "tools/bistre_lints/lib/src/rule_one.dart".to_owned(),
        "tools/bistre_lints/lib/src/rule_two.dart".to_owned(),
        "tools/bistre_lints/lib/src/ast_helpers.dart".to_owned(),
    ];

    let mut pass_findings = Vec::new();
    check_spec_parity(&tmp, &files, &mut pass_findings);
    assert!(
        pass_findings.is_empty(),
        "expected clean schema/lint parity, got: {pass_findings:?}"
    );

    atomic_write_bytes(
        &tmp.join("docs/specs/01-canonical-history-and-storage.md"),
        b"# Spec 01\n## 17. Schema v23 (`CURRENT_SCHEMA_VERSION = 23`)\n",
    )?;
    atomic_write_bytes(
        &tmp.join("README.md"),
        b"crates/bistre-storage Single-writer SQLite WAL actor, Expand-Contract migrations (v23)\n",
    )?;
    atomic_write_bytes(
        &tmp.join(".github/PULL_REQUEST_TEMPLATE.md"),
        b"- [ ] all 1 `bistre_lints` rules pass\n",
    )?;

    let mut fail_findings = Vec::new();
    check_spec_parity(&tmp, &files, &mut fail_findings);
    assert!(
        fail_findings
            .iter()
            .any(|f| f.file == "docs/specs/01-canonical-history-and-storage.md")
    );
    assert!(fail_findings.iter().any(|f| f.file == "README.md"));
    assert!(
        fail_findings
            .iter()
            .any(|f| f.file == ".github/PULL_REQUEST_TEMPLATE.md")
    );

    rm_dir(&tmp);
    Ok(())
}
