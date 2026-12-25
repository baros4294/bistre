//! Unit tests for workspace-level static gates: markdown links/anchors, file naming,
//! doc budgets, CI workflow security, version sync, manifests, encoding/secrets,
//! ratchets, and ICU placeholder validation.

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::fs;
use std::path::{Path, PathBuf};

use serde_json::json;

use crate::guard::fs_util::atomic_write_bytes;
use crate::guard::gates::doc_indexes::check_doc_paths_and_indexes;
use crate::guard::gates::doc_links::{
    check_doc_budgets, check_file_names, check_markdown_links_and_anchors, heading_slug,
    markdown_anchors,
};
use crate::guard::gates::i18n_catalog::EntryRef;
use crate::guard::gates::i18n_icu::{validate_icu_placeholders, validate_plain_words};
use crate::guard::gates::manifest_gates::{
    check_renderer_security_and_handoffs, check_workspace_manifest_hygiene,
};
use crate::guard::gates::test_pyramid::{
    check_flutter_pyramid_and_shards, is_flutter_shard_entrypoint,
};
use crate::guard::gates::workflow_gates::check_workflow_security;
use crate::guard::policy_lock::{
    PolicyLockData, check_generated_file_headers, compiled_numeric_ratchets,
    parse_policy_lock_bytes,
};
use crate::guard::ratchets::{FileRatchetMetrics, check_monotonic_ratchets};
use crate::workspace_scan::scan_single_file_bytes;
use crate::workspace_text_rules::TextPatterns;

fn make_tmp_dir(tag: &str) -> Result<PathBuf, String> {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../target/bistre_guard_ws_tmp")
        .join(format!("{tag}_{}", std::process::id()));
    if fs::remove_dir_all(&dir).is_err() {
        // Directory may not exist yet.
    }
    fs::create_dir_all(&dir).map_err(|e| format!("create_dir_all failed: {e}"))?;
    Ok(dir)
}

fn rm_dir(dir: &Path) {
    if fs::remove_dir_all(dir).is_err() {
        // Best-effort cleanup for test scratch dir.
    }
}

#[test]
fn heading_slug_and_markdown_links_enforce_github_anchors() -> Result<(), String> {
    assert_eq!(heading_slug("Hello, World!"), "hello-world");
    assert_eq!(
        heading_slug("Section 2.1: API & CLI"),
        "section-21-api--cli"
    );
    assert_eq!(heading_slug("`code` + **bold**"), "code--bold");

    let md = "# Intro\n\n## Details\n\n## Details\n";
    let anchors = markdown_anchors(md);
    assert!(anchors.contains("intro"));
    assert!(anchors.contains("details"));
    assert!(anchors.contains("details-1"));

    let tmp = make_tmp_dir("md_links")?;
    atomic_write_bytes(
        &tmp.join("docs/guide.md"),
        b"# Guide\n\nSee [valid](#guide), [bad anchor](#missing-sec), and [dead file](nope.md).\n",
    )?;
    let files = vec!["docs/guide.md".to_owned()];
    let mut findings = Vec::new();
    check_markdown_links_and_anchors(&tmp, &files, &mut findings);

    assert_eq!(findings.len(), 2);
    assert!(findings.iter().any(|f| f.message.contains("missing-sec")));
    assert!(findings.iter().any(|f| f.message.contains("nope.md")));

    rm_dir(&tmp);
    Ok(())
}

#[test]
fn file_names_and_doc_budgets_enforce_naming_and_structural_caps() -> Result<(), String> {
    let files = vec![
        "README.md".to_owned(),
        "AGENTS.md".to_owned(),
        "crates/bistre-core/src/BadCamel.rs".to_owned(),
        "docs/GoodName.md".to_owned(),
        "crates/bistre-core/src/good_name.rs".to_owned(),
    ];
    let mut name_findings = Vec::new();
    check_file_names(&files, &mut name_findings);
    assert_eq!(name_findings.len(), 2);
    assert!(name_findings.iter().any(|f| f.file.contains("BadCamel.rs")));
    assert!(name_findings.iter().any(|f| f.file.contains("GoodName.md")));

    let tmp = make_tmp_dir("doc_budgets")?;
    let mut big_agents = String::from("# AGENTS.md\n");
    for i in 1..=12 {
        writeln!(&mut big_agents, "{i}. Invariant line {i}").map_err(|e| e.to_string())?;
    }
    for i in 0..75 {
        writeln!(&mut big_agents, "extra line {i}").map_err(|e| e.to_string())?;
    }
    atomic_write_bytes(&tmp.join("AGENTS.md"), big_agents.as_bytes())?;
    atomic_write_bytes(
        &tmp.join("docs/specs/01-sample.md"),
        b"# Sample\nNo sections.\n",
    )?;
    let doc_files = vec!["AGENTS.md".to_owned(), "docs/specs/01-sample.md".to_owned()];
    let mut doc_findings = Vec::new();
    check_doc_budgets(&tmp, &doc_files, None, &mut doc_findings);
    assert!(doc_findings.iter().any(|f| f.file == "AGENTS.md"));
    assert!(
        doc_findings
            .iter()
            .any(|f| f.file == "docs/specs/01-sample.md")
    );

    rm_dir(&tmp);
    Ok(())
}

#[test]
fn workflow_security_catches_unpinned_actions_write_all_interpolation_and_pr_target()
-> Result<(), String> {
    let tmp = make_tmp_dir("wf_sec")?;
    let bad_wf = concat!(
        "name: Bad\n",
        "on: [pull_request_target]\n",
        "permissions: write-all\n",
        "jobs:\n",
        "  build:\n",
        "    runs-on: ubuntu-24.04\n",
        "    container:\n",
        "      image: ubuntu:latest\n",
        "    steps:\n",
        "      - uses: actions/checkout@v4\n",
        "        with:\n",
        "          ref: ${{ github.event.pull_request.head.sha }}\n",
        "      - run: echo ${{ github.event.pull_request.title }}\n",
    );
    atomic_write_bytes(&tmp.join(".github/workflows/bad.yml"), bad_wf.as_bytes())?;
    let mut findings = Vec::new();
    check_workflow_security(&tmp, &mut findings);

    assert!(
        findings
            .iter()
            .any(|f| f.rule == "ci-security" && f.message.contains("concurrency"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("write-all") || f.message.contains("write"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("actions/checkout@v4"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("pull_request_target") || f.message.contains("head"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("ubuntu:latest") || f.message.contains("digest"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("interpolates GitHub expression"))
    );
    assert!(findings.iter().any(|f| f.file.contains("dependabot.yml")));

    rm_dir(&tmp);
    Ok(())
}

#[test]
fn workflow_security_accepts_pinned_minimal_workflow_with_dependabot() -> Result<(), String> {
    let tmp = make_tmp_dir("wf_ok")?;
    let good_wf = concat!(
        "name: Good\n",
        "on: [pull_request]\n",
        "permissions: {}\n",
        "concurrency:\n",
        "  group: ci-${{ github.ref }}\n",
        "  cancel-in-progress: true\n",
        "jobs:\n",
        "  check:\n",
        "    runs-on: ubuntu-24.04\n",
        "    timeout-minutes: 5\n",
        "    permissions:\n",
        "      contents: read # checkout repo\n",
        "    steps:\n",
        "      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7\n",
        "        with:\n",
        "          persist-credentials: false\n",
        "      - run: echo ok\n",
    );
    let dependabot = concat!(
        "version: 2\n",
        "updates:\n",
        "  - package-ecosystem: github-actions\n",
        "    directory: /\n",
        "    cooldown:\n",
        "      default-days: 7\n",
        "    schedule:\n",
        "      interval: weekly\n",
        "  - package-ecosystem: cargo\n",
        "    directory: /\n",
        "    schedule:\n",
        "      interval: weekly\n",
        "  - package-ecosystem: pub\n",
        "    directory: /apps/bistre_app\n",
        "    schedule:\n",
        "      interval: weekly\n",
    );
    atomic_write_bytes(&tmp.join(".github/workflows/good.yml"), good_wf.as_bytes())?;
    atomic_write_bytes(&tmp.join(".github/dependabot.yml"), dependabot.as_bytes())?;
    let mut findings = Vec::new();
    check_workflow_security(&tmp, &mut findings);
    assert_eq!(
        findings.len(),
        0,
        "expected clean workflow, got: {findings:?}"
    );

    rm_dir(&tmp);
    Ok(())
}

#[test]
fn manifest_and_renderer_gates_check_lints_pubspec_tts_purgedata_and_impeller() -> Result<(), String>
{
    let tmp = make_tmp_dir("manifest_gates")?;
    atomic_write_bytes(
        &tmp.join("crates/bistre-demo/Cargo.toml"),
        b"[package]\nname = \"bistre-demo\"\nversion = \"0.1.0\"\n",
    )?;
    atomic_write_bytes(
        &tmp.join("apps/bistre_app/pubspec.yaml"),
        b"name: bistre_app\ndependencies:\n  dio: ^5.0.0\n",
    )?;
    atomic_write_bytes(
        &tmp.join("apps/bistre_app/android/app/src/main/AndroidManifest.xml"),
        b"<manifest><application /></manifest>\n",
    )?;
    atomic_write_bytes(
        &tmp.join("packaging/windows/bistre.iss"),
        b"[Setup]\nAppName=Bistre\n",
    )?;
    atomic_write_bytes(
        &tmp.join("apps/bistre_app/windows/runner/main.cpp"),
        b"// missing impeller flags\n",
    )?;

    let mut manifest_hits = Vec::new();
    check_workspace_manifest_hygiene(&tmp, &mut manifest_hits);
    assert!(manifest_hits.iter().any(|f| f.rule == "rust-lints"));
    assert!(
        manifest_hits
            .iter()
            .any(|f| f.rule == "flutter-hygiene" && f.message.contains("dio"))
    );

    let mut renderer_hits = Vec::new();
    let files = vec![
        "apps/bistre_app/android/app/src/main/AndroidManifest.xml".to_owned(),
        "packaging/windows/bistre.iss".to_owned(),
    ];
    check_renderer_security_and_handoffs(&tmp, &files, &mut renderer_hits);
    assert!(
        renderer_hits
            .iter()
            .any(|f| f.rule == "manifest-handoff" && f.file.contains("AndroidManifest.xml"))
    );
    assert!(
        renderer_hits
            .iter()
            .any(|f| f.rule == "manifest-handoff" && f.file.contains("bistre.iss"))
    );
    assert!(
        renderer_hits
            .iter()
            .any(|f| f.rule == "renderer" && f.file.contains("main.cpp"))
    );

    rm_dir(&tmp);
    Ok(())
}

#[test]
fn workspace_scanner_detects_bom_crlf_non_ascii_ps1_secrets_and_filler() {
    let patterns = TextPatterns::new();

    let bom_rs = [b"\xEF\xBB\xBF".as_slice(), b"pub fn a() {}\n"].concat();
    let mut bom_hits = Vec::new();
    scan_single_file_bytes(
        "crates/bistre-core/src/a.rs",
        Some(&bom_rs),
        bom_rs.len(),
        &patterns,
        &mut bom_hits,
    );
    assert!(bom_hits.iter().any(|f| f.rule == "encoding"));

    let crlf_rs = b"pub fn a() {}\r\n";
    let mut crlf_hits = Vec::new();
    scan_single_file_bytes(
        "crates/bistre-core/src/b.rs",
        Some(crlf_rs),
        crlf_rs.len(),
        &patterns,
        &mut crlf_hits,
    );
    assert!(crlf_hits.iter().any(|f| f.rule == "eol-hygiene"));

    let non_ascii_ps1 = "Write-Host \"caf\u{00E9}\"\r\n".as_bytes();
    let mut ps1_hits = Vec::new();
    scan_single_file_bytes(
        "scripts/build.ps1",
        Some(non_ascii_ps1),
        non_ascii_ps1.len(),
        &patterns,
        &mut ps1_hits,
    );
    assert!(ps1_hits.iter().any(|f| f.rule == "encoding"));

    let lf_rc = b"1 VERSIONINFO\n";
    let mut rc_hits = Vec::new();
    scan_single_file_bytes(
        "apps/bistre_app/windows/runner/Runner.rc",
        Some(lf_rc),
        lf_rc.len(),
        &patterns,
        &mut rc_hits,
    );
    assert!(rc_hits.iter().any(|f| f.rule == "eol-hygiene"));

    let mut key_hits = Vec::new();
    scan_single_file_bytes(
        "secrets/prod.pem",
        Some(b"dummy"),
        5,
        &patterns,
        &mut key_hits,
    );
    assert!(key_hits.iter().any(|f| f.rule == "secrets"));

    let filler_str = [
        "This architecture is ro",
        "bust and seam",
        "less \u{1F680}.\n",
    ]
    .concat();
    let filler_doc = filler_str.as_bytes();
    let mut filler_hits = Vec::new();
    scan_single_file_bytes(
        "docs/overview.md",
        Some(filler_doc),
        filler_doc.len(),
        &patterns,
        &mut filler_hits,
    );
    assert!(filler_hits.iter().any(|f| f.rule == "writing"));

    // Fixture files are exempt from filler/emoji writing checks.
    let mut fixture_hits = Vec::new();
    scan_single_file_bytes(
        "apps/bistre_app/test/fixtures/sample.md",
        Some(filler_doc),
        filler_doc.len(),
        &patterns,
        &mut fixture_hits,
    );
    assert!(!fixture_hits.iter().any(|f| f.rule == "writing"));
}

#[test]
fn generated_headers_and_ratchets_reject_disguises_dir_overflow_and_root_md() -> Result<(), String>
{
    let tmp = make_tmp_dir("gen_ratchet")?;
    atomic_write_bytes(
        &tmp.join("apps/bistre_app/lib/l10n/l10n_keys.g.dart"),
        b"// forged file without generated marker\nclass Fake {}\n",
    )?;
    let gen_files = vec!["apps/bistre_app/lib/l10n/l10n_keys.g.dart".to_owned()];
    let mut gen_hits = Vec::new();
    check_generated_file_headers(&tmp, &gen_files, &mut gen_hits);
    assert_ne!(gen_hits.len(), 0);

    let mut dir_files = vec!["UNLISTED_NOTES.md".to_owned()];
    let mut metrics = BTreeMap::new();
    for i in 0..27 {
        let rel = format!("crates/bistre-core/src/crowd/f{i}.rs");
        dir_files.push(rel.clone());
        metrics.insert(
            rel,
            FileRatchetMetrics {
                sha256: None,
                sloc: Some(40),
                prod_sloc: Some(40),
                is_barrel: false,
            },
        );
    }
    let big_rel = "crates/bistre-core/src/oversized.rs".to_owned();
    dir_files.push(big_rel.clone());
    metrics.insert(
        big_rel,
        FileRatchetMetrics {
            sha256: None,
            sloc: Some(500),
            prod_sloc: Some(500),
            is_barrel: false,
        },
    );
    let lock = PolicyLockData {
        ratchets: compiled_numeric_ratchets()
            .into_iter()
            .map(|(k, v)| (k.to_owned(), v))
            .collect(),
        ..PolicyLockData::default()
    };
    let mut ratchet_hits = Vec::new();
    let mut infos = Vec::new();
    check_monotonic_ratchets(
        &dir_files,
        Some(&lock),
        &metrics,
        &mut ratchet_hits,
        &mut infos,
    );
    assert!(
        ratchet_hits
            .iter()
            .any(|f| f.rule == "ratchet-dir-files" && f.message.contains("files"))
    );
    assert!(
        ratchet_hits
            .iter()
            .any(|f| f.rule == "ratchet-file-lines" && f.file.contains("oversized.rs"))
    );
    assert!(ratchet_hits.iter().any(|f| f.file == "UNLISTED_NOTES.md"));

    rm_dir(&tmp);
    Ok(())
}

#[test]
fn i18n_icu_validates_placeholders_braces_and_plain_words() -> Result<(), String> {
    let ctx = EntryRef {
        rel: "l10n/catalog/fr.json",
        locale: "fr",
        key: "greeting",
    };
    let master = json!({
        "message": "Hello {name}",
        "placeholders": { "name": { "type": "String" } }
    });
    let good = json!({
        "message": "Bonjour {name}",
        "placeholders": { "name": { "type": "String" } }
    });
    let bad = json!({
        "message": "Bonjour {missing_var}",
        "placeholders": { "unused_var": { "type": "String" } }
    });
    let (Some(master_obj), Some(good_obj), Some(bad_obj)) =
        (master.as_object(), good.as_object(), bad.as_object())
    else {
        return Err("expected JSON objects".to_owned());
    };

    let mut ok_hits = Vec::new();
    validate_icu_placeholders(&ctx, "Bonjour {name}", master_obj, good_obj, &mut ok_hits);
    assert_eq!(ok_hits.len(), 0);

    let mut bad_hits = Vec::new();
    validate_icu_placeholders(
        &ctx,
        "Bonjour {missing_var}",
        master_obj,
        bad_obj,
        &mut bad_hits,
    );
    assert!(bad_hits.iter().any(|f| f.message.contains("missing_var")));
    assert!(bad_hits.iter().any(|f| f.message.contains("unused_var")));

    let mut brace_hits = Vec::new();
    validate_icu_placeholders(
        &ctx,
        "Unclosed {name",
        master_obj,
        good_obj,
        &mut brace_hits,
    );
    assert_ne!(brace_hits.len(), 0);

    let en_ctx = EntryRef {
        rel: "l10n/catalog/en.json",
        locale: "en",
        key: "status",
    };
    let mut plain_hits = Vec::new();
    validate_plain_words(&en_ctx, "Now auto-retrying request", &mut plain_hits);
    assert_eq!(plain_hits.len(), 1);
    assert_eq!(plain_hits.first().map(|f| f.rule.as_str()), Some("i18n"));
    assert!(
        plain_hits
            .first()
            .is_some_and(|f| f.message.contains("auto-retrying"))
    );

    let mut plain_ok = Vec::new();
    validate_plain_words(&en_ctx, "Trying again now", &mut plain_ok);
    assert_eq!(plain_ok.len(), 0);
    Ok(())
}

#[test]
fn test_pyramid_enforces_shard_entrypoints_duplicates_and_orphans() -> Result<(), String> {
    assert!(is_flutter_shard_entrypoint(
        "apps/bistre_app/test/shards/shard_1_test.dart"
    ));
    assert!(is_flutter_shard_entrypoint(
        "apps/bistre_app/test/shards/shard_4_test.dart"
    ));
    assert!(!is_flutter_shard_entrypoint(
        "apps/bistre_app/test/chat_test.dart"
    ));

    let tmp = make_tmp_dir("shards")?;
    atomic_write_bytes(
        &tmp.join("apps/bistre_app/test/shards/shard_1_test.dart"),
        b"import '../alpha_test.dart' as a;\nimport '../alpha_test.dart' as b;\nvoid main() {}\n",
    )?;
    for n in 2..=4 {
        atomic_write_bytes(
            &tmp.join(format!("apps/bistre_app/test/shards/shard_{n}_test.dart")),
            b"void main() {}\n",
        )?;
    }
    atomic_write_bytes(
        &tmp.join("apps/bistre_app/test/alpha_test.dart"),
        b"void main() {}\n",
    )?;
    atomic_write_bytes(
        &tmp.join("apps/bistre_app/test/orphan_test.dart"),
        b"void main() {}\n",
    )?;
    let files = vec![
        "apps/bistre_app/test/shards/shard_1_test.dart".to_owned(),
        "apps/bistre_app/test/shards/shard_2_test.dart".to_owned(),
        "apps/bistre_app/test/shards/shard_3_test.dart".to_owned(),
        "apps/bistre_app/test/shards/shard_4_test.dart".to_owned(),
        "apps/bistre_app/test/alpha_test.dart".to_owned(),
        "apps/bistre_app/test/orphan_test.dart".to_owned(),
    ];
    let mut findings = Vec::new();
    check_flutter_pyramid_and_shards(&tmp, &files, &mut findings);
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("orphan_test.dart"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("alpha_test.dart"))
    );

    rm_dir(&tmp);
    Ok(())
}

#[test]
fn manifest_deps_budget_linux_renderer_and_policy_lock_parser_enforce_limits() -> Result<(), String>
{
    let tmp = make_tmp_dir("deps_renderer")?;
    let mut bloated_lock = String::new();
    for i in 0..760 {
        writeln!(
            &mut bloated_lock,
            "[[package]]\nname = \"crate_{i}\"\nversion = \"1.0.0\""
        )
        .map_err(|e| e.to_string())?;
    }
    atomic_write_bytes(&tmp.join("Cargo.lock"), bloated_lock.as_bytes())?;
    atomic_write_bytes(
        &tmp.join("apps/bistre_app/linux/runner/my_application.cc"),
        b"// missing impeller flag\n",
    )?;
    atomic_write_bytes(
        &tmp.join("apps/bistre_app/lib/design/ink_primitives.dart"),
        b"class ExtraWidget extends StatelessWidget {}\n",
    )?;

    let mut manifest_hits = Vec::new();
    check_workspace_manifest_hygiene(&tmp, &mut manifest_hits);
    assert!(manifest_hits.iter().any(|f| f.rule == "deps-budget"));
    assert!(manifest_hits.iter().any(|f| f.rule == "ui-budget"));

    let mut renderer_hits = Vec::new();
    check_renderer_security_and_handoffs(&tmp, &[], &mut renderer_hits);
    assert!(
        renderer_hits
            .iter()
            .any(|f| f.rule == "renderer" && f.file.contains("my_application.cc"))
    );

    assert!(parse_policy_lock_bytes(b"{not json").is_none());
    let valid_json = br#"{
      "schema_version": 1,
      "files": { "justfile": "abc123" },
      "ratchets": { "max_file_lines": 450 },
      "file_lines_allowlist": { "a.rs": 460 },
      "splinter_file_allowlist": [],
      "dir_file_count_allowlist": {},
      "subsystem_sloc_ratchets": {},
      "legacy_hygiene_allowlist": {},
      "pre_2b_ast_allowlist": {},
      "clippy_complexity_baseline": { "bistre-core": 2 }
    }"#;
    let Some(parsed) = parse_policy_lock_bytes(valid_json) else {
        return Err("expected valid lock JSON".to_owned());
    };
    assert_eq!(
        parsed.files.get("justfile").map(String::as_str),
        Some("abc123")
    );
    assert_eq!(parsed.ratchets.get("max_file_lines"), Some(&450));
    assert_eq!(parsed.file_lines_allowlist.get("a.rs"), Some(&460));
    assert_eq!(
        parsed.clippy_complexity_baseline.get("bistre-core"),
        Some(&2)
    );

    rm_dir(&tmp);
    Ok(())
}

#[test]
fn doc_indexes_catches_missing_spec_or_adr_entries_in_agents_md() -> Result<(), String> {
    let tmp = make_tmp_dir("doc_indexes")?;
    atomic_write_bytes(&tmp.join("AGENTS.md"), b"# AGENTS.md\nNo specs listed.\n")?;
    atomic_write_bytes(
        &tmp.join("docs/specs/00-architecture.md"),
        b"# Architecture\n",
    )?;
    atomic_write_bytes(&tmp.join("docs/adr/ADR-0001-sample.md"), b"# ADR-0001\n")?;
    let mut findings = Vec::new();
    check_doc_paths_and_indexes(&tmp, &[], &mut findings);
    assert_ne!(findings.len(), 0);
    assert!(findings.iter().any(|f| {
        f.file == "AGENTS.md"
            || f.message.contains("00-architecture")
            || f.message.contains("ADR-0001")
    }));

    rm_dir(&tmp);
    Ok(())
}

#[test]
fn doc_paths_recipes_ui_spec_gate() -> Result<(), String> {
    let tmp = make_tmp_dir("doc_paths_recipes_ui_spec")?;
    atomic_write_bytes(
        &tmp.join("AGENTS.md"),
        b"# AGENTS\nUpdate documentation in the same change.\n- `08-sepia-book-ui`\n",
    )?;
    atomic_write_bytes(&tmp.join("justfile"), b"check-fast:\n    echo ok\n")?;
    atomic_write_bytes(
        &tmp.join("apps/bistre_app/lib/live_widget.dart"),
        b"// ok\n",
    )?;
    atomic_write_bytes(
        &tmp.join("docs/specs/08-sepia-book-ui.md"),
        b"# UI\n## 1. Rules\nUses `live_widget.dart`, `tools/list`, and `just check-fast`.\n",
    )?;
    atomic_write_bytes(
        &tmp.join("docs/STACK.md"),
        b"# Stack\nNot just for us; run `just check-fast`.\n",
    )?;
    let files = vec![
        "AGENTS.md".to_owned(),
        "justfile".to_owned(),
        "apps/bistre_app/lib/live_widget.dart".to_owned(),
        "docs/specs/08-sepia-book-ui.md".to_owned(),
        "docs/STACK.md".to_owned(),
    ];
    let mut pass_findings = Vec::new();
    check_doc_paths_and_indexes(&tmp, &files, &mut pass_findings);
    assert!(
        pass_findings.is_empty(),
        "expected clean doc index check, got: {pass_findings:?}"
    );

    atomic_write_bytes(
        &tmp.join("docs/specs/08-sepia-book-ui.md"),
        b"# UI\n## 1. Rules\nStale `gone_widget.dart`, `crates/bistre-core/src/missing.rs`, and `just bogus-cmd`.\n",
    )?;
    let mut fail_findings = Vec::new();
    check_doc_paths_and_indexes(&tmp, &files, &mut fail_findings);
    assert!(
        fail_findings
            .iter()
            .any(|f| f.rule == "doc-path" && f.message.contains("gone_widget.dart"))
    );
    assert!(
        fail_findings
            .iter()
            .any(|f| f.rule == "doc-path" && f.message.contains("missing.rs"))
    );
    assert!(
        fail_findings
            .iter()
            .any(|f| f.rule == "just-parity" && f.message.contains("just bogus-cmd"))
    );

    rm_dir(&tmp);
    Ok(())
}

#[test]
fn doc_audit_ids_relative_links_gate() -> Result<(), String> {
    let tmp = make_tmp_dir("doc_audit_ids_links")?;
    atomic_write_bytes(
        &tmp.join("CONTRIBUTING.md"),
        b"# Contributing\nClean invariant.\n",
    )?;
    atomic_write_bytes(&tmp.join("CHANGELOG.md"), b"# Changelog\nFixed A-105.\n")?;
    atomic_write_bytes(
        &tmp.join("docs/adr/adr-0001-old.md"),
        b"# ADR-0001\n- Status: Superseded\nLegacy A-099.\n",
    )?;
    atomic_write_bytes(
        &tmp.join(".agents/skills/demo/SKILL.md"),
        b"---\nname: demo\ndescription: test\n---\nSee [contrib](../../../CONTRIBUTING.md).\n",
    )?;
    let files = vec![
        "CONTRIBUTING.md".to_owned(),
        "CHANGELOG.md".to_owned(),
        "docs/adr/adr-0001-old.md".to_owned(),
        ".agents/skills/demo/SKILL.md".to_owned(),
    ];
    let mut budget_pass = Vec::new();
    check_doc_budgets(&tmp, &files, None, &mut budget_pass);
    assert!(
        budget_pass.is_empty(),
        "expected clean doc budgets, got: {budget_pass:?}"
    );
    let mut link_pass = Vec::new();
    check_markdown_links_and_anchors(&tmp, &files, &mut link_pass);
    assert!(
        link_pass.is_empty(),
        "expected clean relative links, got: {link_pass:?}"
    );

    atomic_write_bytes(
        &tmp.join("CONTRIBUTING.md"),
        b"# Contributing\nFix (`A-105`).\n",
    )?;
    atomic_write_bytes(
        &tmp.join(".agents/skills/demo/SKILL.md"),
        b"---\nname: demo\ndescription: test\n---\nSee [missing](nope.md).\n",
    )?;
    let mut budget_fail = Vec::new();
    check_doc_budgets(&tmp, &files, None, &mut budget_fail);
    assert!(
        budget_fail
            .iter()
            .any(|f| f.rule == "doc-hygiene" && f.message.contains("A-105"))
    );
    let mut link_fail = Vec::new();
    check_markdown_links_and_anchors(&tmp, &files, &mut link_fail);
    assert!(
        link_fail
            .iter()
            .any(|f| f.rule == "doc-link" && f.file.ends_with("SKILL.md"))
    );

    rm_dir(&tmp);
    Ok(())
}
