//! Unit tests for native `--pre-commit`, `--policy-rehash`, and static-gate rules
//! consolidated into `bistre-lint-ast`.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};

use crate::guard::fs_util::{atomic_write_bytes, run_cli_command, sha256_hex};
use crate::guard::gates::code_gates::{
    check_audit_id_comments, check_error_silencing_file, check_process_spawn_and_mmap_file,
    check_rust_ffi_and_sqlite_file,
};
use crate::guard::gates::doc_links::check_doc_budgets;
use crate::guard::gates::manifest_gates::check_renderer_security_and_handoffs;
use crate::guard::gates::test_hygiene::scan_test_hygiene_file;
use crate::guard::gates::test_pyramid::check_flutter_pyramid_and_shards;
use crate::guard::gates::test_retry_gates::check_test_retries_tautologies_and_shortcuts_file;
use crate::guard::policy_lock::{
    POLICY_LOCK_REL_PATH, PolicyLockData, check_generated_file_headers, compiled_numeric_ratchets,
    load_policy_lock, run_sloc_report,
};
use crate::guard::policy_rehash::{build_policy_lock_payload, run_policy_rehash_with};
use crate::guard::pre_commit::{
    list_staged_deleted_files, run_pre_commit_on_staged, run_pre_commit_on_staged_with_deletions,
};
use crate::guard::ratchets::{
    FileRatchetMetrics, check_monotonic_ratchets, compute_file_sloc_fields,
};
use crate::guard::sloc::count_executable_sloc;
use crate::guard::source_scanner::strip_rust_cfg_test_blocks;
use crate::workspace_scan::scan_single_file_bytes;
use crate::workspace_text_rules::TextPatterns;

fn make_tmp_dir(tag: &str) -> Result<PathBuf, String> {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../target/bistre_guard_reg_tmp")
        .join(format!("{tag}_{}", std::process::id()));
    if fs::remove_dir_all(&dir).is_err() {
        // Directory may not exist yet.
    }
    fs::create_dir_all(&dir).map_err(|e| format!("create_dir_all failed: {e}"))?;
    Ok(dir)
}

fn rm_dir(dir: &Path) {
    if fs::remove_dir_all(dir).is_err() {
        // Best-effort cleanup.
    }
}

fn git_ok(dir: &Path, args: &[&str]) -> Result<(), String> {
    let out = run_cli_command("git", args, dir)?;
    if !out.status.success() {
        return Err(format!(
            "git {:?} failed: {}",
            args,
            String::from_utf8_lossy(&out.stderr)
        ));
    }
    Ok(())
}

fn init_git_repo(dir: &Path) -> Result<(), String> {
    git_ok(dir, &["init", "-q"])?;
    git_ok(dir, &["config", "user.email", "test@bistre.local"])?;
    git_ok(dir, &["config", "user.name", "Bistre Test"])?;
    Ok(())
}

#[test]
fn pre_commit_validates_staged_blobs_and_ignores_dirty_worktree() -> Result<(), String> {
    let tmp = make_tmp_dir("pre_commit_ok_and_dirty")?;
    init_git_repo(&tmp)?;
    let just_bytes = b"default:\n\techo hi\n";
    let rs_src = "pub mod alpha;\npub use alpha::Item;\n";
    atomic_write_bytes(&tmp.join("justfile"), just_bytes)?;
    atomic_write_bytes(
        &tmp.join("crates/bistre-core/src/lib.rs"),
        rs_src.as_bytes(),
    )?;
    let payload = build_policy_lock_payload(
        &tmp,
        &[
            "justfile".to_owned(),
            "crates/bistre-core/src/lib.rs".to_owned(),
        ],
        None,
    )?;
    let lock_json = format!(
        "{}\n",
        serde_json::to_string_pretty(&payload).map_err(|e| e.to_string())?
    );
    atomic_write_bytes(&tmp.join(POLICY_LOCK_REL_PATH), lock_json.as_bytes())?;
    git_ok(&tmp, &["add", "."])?;
    git_ok(&tmp, &["commit", "-q", "-m", "init"])?;

    let updated = "pub mod alpha;\npub mod beta;\npub use alpha::Item;\n";
    atomic_write_bytes(
        &tmp.join("crates/bistre-core/src/lib.rs"),
        updated.as_bytes(),
    )?;
    git_ok(&tmp, &["add", "crates/bistre-core/src/lib.rs"])?;
    // Dirty working-tree file has bad formatting and error silencing, but staged blob is clean.
    atomic_write_bytes(
        &tmp.join("crates/bistre-core/src/lib.rs"),
        b"pub fn add(a:i32,b:i32)->i32{let _ = a;a+b}\n",
    )?;
    let findings = run_pre_commit_on_staged(&tmp, &["crates/bistre-core/src/lib.rs".to_owned()])?;
    assert!(
        findings.is_empty(),
        "dirty working tree must not fail clean staged blob: {findings:?}"
    );
    rm_dir(&tmp);
    Ok(())
}

#[test]
fn pre_commit_rejects_staged_policy_tamper_ratchet_hygiene_and_fmt() -> Result<(), String> {
    let tmp = make_tmp_dir("pre_commit_reject")?;
    init_git_repo(&tmp)?;
    atomic_write_bytes(&tmp.join("justfile"), b"default:\n\techo hi\n")?;
    let payload = build_policy_lock_payload(&tmp, &["justfile".to_owned()], None)?;
    let lock_json = format!(
        "{}\n",
        serde_json::to_string_pretty(&payload).map_err(|e| e.to_string())?
    );
    atomic_write_bytes(&tmp.join(POLICY_LOCK_REL_PATH), lock_json.as_bytes())?;
    git_ok(&tmp, &["add", "."])?;
    git_ok(&tmp, &["commit", "-q", "-m", "init"])?;

    // Stage: (1) tampered policy file, (2) unlisted root .md, (3) unformatted + BOM/marker .rs
    atomic_write_bytes(&tmp.join("justfile"), b"default:\n\techo tampered\n")?;
    atomic_write_bytes(&tmp.join("NOTES.md"), b"# Unlisted root doc\n")?;
    let bad_rs = "\u{feff}// TO\x44O: fix\r\npub fn bad(x:i32)->i32{x+1}\n";
    atomic_write_bytes(
        &tmp.join("crates/bistre-core/src/bad.rs"),
        bad_rs.as_bytes(),
    )?;
    git_ok(
        &tmp,
        &[
            "add",
            "justfile",
            "NOTES.md",
            "crates/bistre-core/src/bad.rs",
        ],
    )?;

    let staged = vec![
        "NOTES.md".to_owned(),
        "crates/bistre-core/src/bad.rs".to_owned(),
        "justfile".to_owned(),
    ];
    let findings = run_pre_commit_on_staged(&tmp, &staged)?;
    let rules: BTreeSet<&str> = findings.iter().map(|f| f.rule.as_str()).collect();
    assert!(rules.contains("policy-lock"), "{findings:?}");
    assert!(rules.contains("ratchet-root-md"), "{findings:?}");
    assert!(rules.contains("fmt"), "{findings:?}");
    assert!(
        rules.contains("encoding") || rules.contains("eol-hygiene"),
        "{findings:?}"
    );
    assert!(rules.contains("code-slop"), "{findings:?}");
    rm_dir(&tmp);
    Ok(())
}

#[test]
fn policy_rehash_runs_deterministically_and_prunes_allowlists() -> Result<(), String> {
    let tmp = make_tmp_dir("policy_rehash")?;
    atomic_write_bytes(&tmp.join("justfile"), b"default:\n\techo ok\n")?;
    atomic_write_bytes(
        &tmp.join("crates/bistre-core/src/small.rs"),
        b"pub fn ok() -> u32 {\n    1\n}\n",
    )?;
    let files = vec![
        "crates/bistre-core/src/small.rs".to_owned(),
        "justfile".to_owned(),
    ];
    let initial = r#"{
  "schema_version": 1,
  "ratchets": {},
  "splinter_file_allowlist": ["crates/bistre-core/src/deleted.rs"],
  "file_lines_allowlist": {"crates/bistre-core/src/small.rs": 500},
  "legacy_hygiene_allowlist": {"crates/bistre-core/src/small.rs::rust-regex-outside-lazylock": 2},
  "clippy_complexity_baseline": {"bistre-core": 3},
  "files": {
    "clippy.toml": "1111111111111111111111111111111111111111111111111111111111111111",
    "justfile": "0000000000000000000000000000000000000000000000000000000000000000"
  }
}
"#;
    atomic_write_bytes(&tmp.join(POLICY_LOCK_REL_PATH), initial.as_bytes())?;

    // Headless execution prints sorted changed paths, updates lockfile, prunes allowlists,
    // and preserves clippy complexity baselines.
    let mut out = Vec::new();
    assert_eq!(run_policy_rehash_with(&tmp, &files, &mut out)?, 0);
    let stdout = String::from_utf8_lossy(&out);
    assert!(stdout.contains("Policy lock update summary (2 changed file(s)):"));
    let deleted_pos = stdout.find("  - clippy.toml (deleted)");
    let justfile_pos = stdout.find("  - justfile");
    assert!(deleted_pos.is_some() && justfile_pos.is_some() && deleted_pos < justfile_pos);
    assert!(stdout.contains("UPDATED: .guard/policy.lock.json (1 locked files)."));
    let (updated, _) = load_policy_lock(&tmp);
    let lock = updated.ok_or_else(|| "expected written policy lock".to_owned())?;
    assert_eq!(
        lock.files.get("justfile").map(String::as_str),
        Some(sha256_hex(b"default:\n\techo ok\n").as_str())
    );
    assert!(lock.file_lines_allowlist.is_empty());
    assert!(lock.legacy_hygiene_allowlist.is_empty());
    assert!(lock.splinter_file_allowlist.is_empty());
    assert_eq!(lock.clippy_complexity_baseline.get("bistre-core"), Some(&3));

    // Re-running with no file changes is deterministic and reports zero changed files.
    let mut out2 = Vec::new();
    assert_eq!(run_policy_rehash_with(&tmp, &files, &mut out2)?, 0);
    assert!(String::from_utf8_lossy(&out2).contains("(0 changed file(s))"));
    rm_dir(&tmp);
    Ok(())
}

#[test]
fn policy_rehash_cli_accepts_yes_and_non_interactive_flags() -> Result<(), String> {
    let tmp = make_tmp_dir("policy_rehash_cli_yes")?;
    init_git_repo(&tmp)?;
    atomic_write_bytes(&tmp.join("justfile"), b"default:\n\techo yes-flag\n")?;
    git_ok(&tmp, &["add", "justfile"])?;
    let initial = r#"{
  "schema_version": 1,
  "ratchets": {},
  "files": {"justfile": "0000000000000000000000000000000000000000000000000000000000000000"}
}
"#;
    atomic_write_bytes(&tmp.join(POLICY_LOCK_REL_PATH), initial.as_bytes())?;
    let root_str = tmp.to_string_lossy().into_owned();
    for flag in ["--yes", "-y", "--non-interactive"] {
        let args = vec![
            "--policy-rehash".to_owned(),
            flag.to_owned(),
            "--root".to_owned(),
            root_str.clone(),
        ];
        assert_eq!(crate::guard::cli::run_guard_cli(&args)?, 0);
    }
    let (updated, _) = load_policy_lock(&tmp);
    let lock = updated.ok_or_else(|| "expected written policy lock".to_owned())?;
    assert_eq!(
        lock.files.get("justfile").map(String::as_str),
        Some(sha256_hex(b"default:\n\techo yes-flag\n").as_str())
    );
    rm_dir(&tmp);
    Ok(())
}

#[test]
fn code_gates_catch_process_spawn_mmap_silencing_and_sqlite_cast() {
    let mut findings = Vec::new();
    let mut prod_silencing = Vec::new();
    let rust_src = "\
pub fn bad() {
    let _c = std::process::Command::new(\"sh\");
    let _ = storage.save().unwrap_or(false);
    let _code = ErrorCode::DatabaseFull as i32;
    let _err = ffi::Error::new(ErrorCode::ReadOnly);
}
";
    check_process_spawn_and_mmap_file("crates/bistre-core/src/bad.rs", rust_src, &mut findings);
    check_process_spawn_and_mmap_file(
        "crates/bistre-core/Cargo.toml",
        "[dependencies]\nmemmap2 = \"0.9\"\n",
        &mut findings,
    );
    check_error_silencing_file(
        "crates/bistre-core/src/bad.rs",
        rust_src,
        rust_src,
        &mut findings,
        &mut prod_silencing,
    );
    findings.extend(prod_silencing);
    check_rust_ffi_and_sqlite_file(
        "crates/bistre-core/src/bad.rs",
        rust_src,
        rust_src,
        &mut findings,
    );

    let spawn_hit = findings.iter().find(|f| f.rule == "process-spawn");
    assert!(spawn_hit.is_some(), "{findings:?}");
    if let Some(hit) = spawn_hit {
        assert!(hit.fix_hint.contains("no_window_command"));
        assert!(hit.fix_hint.contains("spawn_contained"));
    }
    assert!(findings.iter().any(|f| f.rule == "mmap-ban"));
    assert!(findings.iter().any(|f| f.rule == "error-silencing"));
    assert_eq!(
        findings
            .iter()
            .filter(|f| f.rule == "rust-sqlite-errorcode-cast")
            .count(),
        2
    );
}

#[test]
fn encoding_secrets_and_generated_headers_reject_violations() -> Result<(), String> {
    let patterns = TextPatterns::new();
    let mut findings = Vec::new();
    scan_single_file_bytes(
        "crates/a/src/a.rs",
        Some(b"\xef\xbb\xbfpub fn a() {}\n"),
        17,
        &patterns,
        &mut findings,
    );
    scan_single_file_bytes(
        "crates/a/src/b.rs",
        Some(b"pub fn b() {}\r\n"),
        15,
        &patterns,
        &mut findings,
    );
    scan_single_file_bytes(
        "apps/bistre_app/windows/runner/Runner.rc",
        Some(b"1 ICON \"app.ico\"\n"),
        17,
        &patterns,
        &mut findings,
    );
    scan_single_file_bytes("secrets/prod.keystore", None, 128, &patterns, &mut findings);
    scan_single_file_bytes("bin/native.dll", None, 128, &patterns, &mut findings);
    assert!(findings.iter().any(|f| f.rule == "encoding"));
    assert!(findings.iter().any(|f| f.rule == "eol-hygiene"));
    assert!(findings.iter().any(|f| f.rule == "secrets"));
    assert!(findings.iter().any(|f| f.rule == "artifact"));

    let tmp = make_tmp_dir("gen_hdr")?;
    atomic_write_bytes(
        &tmp.join("apps/bistre_app/lib/bridge/api.dart"),
        b"// Hand-written disguised file\nvoid fake() {}\n",
    )?;
    let mut gen_findings = Vec::new();
    check_generated_file_headers(
        &tmp,
        &["apps/bistre_app/lib/bridge/api.dart".to_owned()],
        &mut gen_findings,
    );
    assert!(gen_findings.iter().any(|f| f.rule == "generated-integrity"));
    rm_dir(&tmp);
    Ok(())
}

#[test]
fn ratchets_enforce_splinter_floor_info_downgrade_and_sloc_report() -> Result<(), String> {
    let tmp = make_tmp_dir("ratchet_sloc")?;
    let small_rs = "pub fn helper() -> u32 {\n    42\n}\n";
    let barrel_rs = "pub mod alpha;\npub use alpha::Item;\n";
    atomic_write_bytes(
        &tmp.join("crates/demo/src/splinter.rs"),
        small_rs.as_bytes(),
    )?;
    atomic_write_bytes(&tmp.join("crates/demo/src/lib.rs"), barrel_rs.as_bytes())?;
    let files = vec![
        "crates/demo/src/lib.rs".to_owned(),
        "crates/demo/src/splinter.rs".to_owned(),
    ];
    let mut metrics = BTreeMap::new();
    for (rel, text) in [
        ("crates/demo/src/splinter.rs", small_rs),
        ("crates/demo/src/lib.rs", barrel_rs),
    ] {
        let (sloc, prod_sloc, is_barrel) = compute_file_sloc_fields(rel, text);
        metrics.insert(
            rel.to_owned(),
            FileRatchetMetrics {
                sha256: None,
                sloc: Some(sloc),
                prod_sloc,
                is_barrel,
            },
        );
    }
    let mut lock = PolicyLockData::default();
    for (k, v) in compiled_numeric_ratchets() {
        lock.ratchets.insert(k.to_owned(), v);
    }
    lock.file_lines_allowlist
        .insert("crates/demo/src/splinter.rs".to_owned(), 500);
    let mut findings = Vec::new();
    let mut infos = Vec::new();
    check_monotonic_ratchets(&files, Some(&lock), &metrics, &mut findings, &mut infos);
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "splinter-file" && f.file.ends_with("splinter.rs"))
    );
    assert!(!findings.iter().any(|f| f.file.ends_with("lib.rs")));
    assert!(infos.iter().any(|i| i.contains("shrank to")));

    let (lines, any_bad) = run_sloc_report(&tmp, &["crates/demo/src/splinter.rs".to_owned()]);
    assert!(!any_bad);
    assert!(
        lines
            .iter()
            .any(|l| l.starts_with("OK  ") && l.contains("headroom"))
    );
    rm_dir(&tmp);
    Ok(())
}

#[test]
fn doc_budgets_manifest_handoffs_and_test_shards_catch_violations() -> Result<(), String> {
    let tmp = make_tmp_dir("docs_shards")?;
    let oversized_agents = "Line\n".repeat(75);
    atomic_write_bytes(&tmp.join("AGENTS.md"), oversized_agents.as_bytes())?;
    atomic_write_bytes(
        &tmp.join("apps/bistre_app/android/app/src/main/AndroidManifest.xml"),
        b"<manifest><application /></manifest>\n",
    )?;
    atomic_write_bytes(
        &tmp.join("packaging/windows/bistre.iss"),
        b"[Setup]\nAppName=Bistre\n",
    )?;
    let files = vec![
        "AGENTS.md".to_owned(),
        "apps/bistre_app/android/app/src/main/AndroidManifest.xml".to_owned(),
        "packaging/windows/bistre.iss".to_owned(),
        "apps/bistre_app/test/shards/shard_1_test.dart".to_owned(),
        "apps/bistre_app/test/shards/shard_2_test.dart".to_owned(),
        "apps/bistre_app/test/shards/shard_3_test.dart".to_owned(),
        "apps/bistre_app/test/shards/shard_4_test.dart".to_owned(),
        "apps/bistre_app/test/ffi_roundtrip_test.dart".to_owned(),
        "apps/bistre_app/test/missing_test.dart".to_owned(),
    ];
    atomic_write_bytes(
        &tmp.join("apps/bistre_app/test/shards/shard_1_test.dart"),
        b"final s = [ShardSuite('ffi_roundtrip_test.dart', () {})];\n",
    )?;
    for idx in 2..=4 {
        atomic_write_bytes(
            &tmp.join(format!("apps/bistre_app/test/shards/shard_{idx}_test.dart")),
            b"final s = [ShardSuite('orphan_test.dart', () {})];\n",
        )?;
    }

    let mut findings = Vec::new();
    check_doc_budgets(&tmp, &files, None, &mut findings);
    check_renderer_security_and_handoffs(&tmp, &files, &mut findings);
    check_flutter_pyramid_and_shards(&tmp, &files, &mut findings);
    let mut raw = BTreeMap::new();
    let tautology = "void main() { test('bad', () { expect(1, 1); }, retry: 2); }\n";
    check_test_retries_tautologies_and_shortcuts_file(
        "apps/bistre_app/test/bad_test.dart",
        tautology,
        &mut findings,
    );
    scan_test_hygiene_file("apps/bistre_app/test/bad_test.dart", tautology, &mut raw);

    let rules: BTreeSet<&str> = findings.iter().map(|f| f.rule.as_str()).collect();
    assert!(rules.contains("doc-budget"), "{findings:?}");
    assert!(rules.contains("manifest-handoff"), "{findings:?}");
    assert!(rules.contains("test-shard-coverage"), "{findings:?}");
    assert!(rules.contains("test-retry"), "{findings:?}");
    assert!(rules.contains("vacuous-test"), "{findings:?}");
    rm_dir(&tmp);
    Ok(())
}

#[test]
fn subsystem_sloc_ratchets_exclude_test_modules_and_exempt_thin_barrels() {
    let barrel_src = "pub mod alpha;\npub mod beta;\npub use alpha::Item;\n";
    let (b_sloc, b_prod, b_is_barrel) =
        compute_file_sloc_fields("crates/bistre-core/src/lib.rs", barrel_src);
    assert_eq!(b_sloc, 0);
    assert_eq!(b_prod, Some(0));
    assert!(b_is_barrel);

    let mut prod_only = String::from("pub fn work() -> usize {\n    1\n}\n#[cfg(test)]\nmod t {\n");
    for _ in 0..40 {
        prod_only.push_str("    fn helper() { assert_eq!(1, 1); }\n");
    }
    prod_only.push_str("}\n");
    let (f_sloc, f_prod, f_is_barrel) =
        compute_file_sloc_fields("crates/bistre-core/src/work.rs", &prod_only);
    assert_eq!(f_prod, Some(3));
    assert!(f_sloc > 40);
    assert!(!f_is_barrel);

    let mut metrics = BTreeMap::new();
    metrics.insert(
        "crates/bistre-core/src/lib.rs".to_owned(),
        FileRatchetMetrics {
            sha256: None,
            sloc: Some(b_sloc),
            prod_sloc: b_prod,
            is_barrel: b_is_barrel,
        },
    );
    metrics.insert(
        "crates/bistre-core/src/work.rs".to_owned(),
        FileRatchetMetrics {
            sha256: None,
            sloc: Some(f_sloc),
            prod_sloc: f_prod,
            is_barrel: f_is_barrel,
        },
    );
    let mut subsystem_caps = BTreeMap::new();
    subsystem_caps.insert("crates/bistre-core".to_owned(), 10);
    let lock = PolicyLockData {
        ratchets: compiled_numeric_ratchets()
            .into_iter()
            .map(|(k, v)| (k.to_owned(), v))
            .collect(),
        subsystem_sloc_ratchets: subsystem_caps,
        ..PolicyLockData::default()
    };
    let files = vec![
        "crates/bistre-core/src/lib.rs".to_owned(),
        "crates/bistre-core/src/work.rs".to_owned(),
    ];
    let (mut ok_findings, mut ok_infos) = (Vec::new(), Vec::new());
    check_monotonic_ratchets(
        &files,
        Some(&lock),
        &metrics,
        &mut ok_findings,
        &mut ok_infos,
    );
    assert_eq!(
        ok_findings.len(),
        0,
        "expected barrel & test-excluded subsystem pass: {ok_findings:?}"
    );

    // Growing prod SLOC above subsystem cap must fail.
    let mut grown_lock = lock;
    grown_lock
        .subsystem_sloc_ratchets
        .insert("crates/bistre-core".to_owned(), 2);
    let (mut over_findings, mut over_infos) = (Vec::new(), Vec::new());
    check_monotonic_ratchets(
        &files,
        Some(&grown_lock),
        &metrics,
        &mut over_findings,
        &mut over_infos,
    );
    assert!(over_findings.iter().any(|f| f.file == "crates/bistre-core"));
}

#[test]
fn sloc_report_reports_ok_headroom_and_missing_file_failure() -> Result<(), String> {
    let tmp = make_tmp_dir("sloc_report_extra")?;
    let barrel_src = "pub mod alpha;\npub mod beta;\npub use alpha::Item;\n";
    atomic_write_bytes(
        &tmp.join("crates/bistre-core/src/lib.rs"),
        barrel_src.as_bytes(),
    )?;
    let (ok_lines, has_over) = run_sloc_report(&tmp, &["crates/bistre-core/src/lib.rs".to_owned()]);
    assert!(!has_over);
    assert!(ok_lines.iter().any(|l| l.contains("OK")));
    let (_missing_lines, missing_over) =
        run_sloc_report(&tmp, &["crates/bistre-core/src/missing.rs".to_owned()]);
    assert!(missing_over);
    rm_dir(&tmp);
    Ok(())
}

#[test]
fn sloc_counter_and_balanced_cfg_test_strip_handle_imports_comments_and_dummy_mods() {
    let rust_src = concat!(
        "// header comment\n",
        "use std::collections::{\n",
        "    BTreeMap,\n",
        "    BTreeSet,\n",
        "};\n",
        "\n",
        "#[cfg(test)]\n",
        "mod dummy {\n",
        "    fn ignored() {}\n",
        "}\n",
        "pub fn real_prod() -> usize {\n",
        "    42\n",
        "}\n",
    );
    let prod = strip_rust_cfg_test_blocks(rust_src);
    assert!(prod.contains("real_prod"));
    assert!(!prod.contains("fn ignored()"));
    assert_eq!(count_executable_sloc(&prod, true, false), 3);

    let dart_src = concat!(
        "// comment\n",
        "import 'dart:async';\n",
        "import 'package:flutter/widgets.dart';\n",
        "\n",
        "int add(int a, int b) {\n",
        "  return a + b;\n",
        "}\n",
    );
    assert_eq!(count_executable_sloc(dart_src, false, false), 3);
    assert_eq!(
        count_executable_sloc("/* block\ncomment */\n", false, false),
        0
    );
}

#[test]
fn pre_commit_rejects_staged_policy_deletions_and_allows_non_policy_deletions() -> Result<(), String>
{
    let tmp = make_tmp_dir("pre_commit_staged_deletions")?;
    init_git_repo(&tmp)?;
    atomic_write_bytes(&tmp.join("clippy.toml"), b"msrv = \"1.100.0\"\n")?;
    atomic_write_bytes(&tmp.join("justfile"), b"guard:\n")?;
    atomic_write_bytes(&tmp.join("docs/note.txt"), b"hello\n")?;
    let tracked = vec![
        "clippy.toml".to_owned(),
        "docs/note.txt".to_owned(),
        "justfile".to_owned(),
    ];
    let payload = build_policy_lock_payload(&tmp, &tracked, None)?;
    let lock_json = format!(
        "{}\n",
        serde_json::to_string_pretty(&payload).map_err(|e| e.to_string())?
    );
    atomic_write_bytes(&tmp.join(POLICY_LOCK_REL_PATH), lock_json.as_bytes())?;
    git_ok(&tmp, &["add", "."])?;
    git_ok(&tmp, &["commit", "-q", "-m", "init"])?;

    // Non-policy deletion passes.
    git_ok(&tmp, &["rm", "-q", "docs/note.txt"])?;
    let del_non = list_staged_deleted_files(&tmp)?;
    assert_eq!(del_non, vec!["docs/note.txt".to_owned()]);
    assert_eq!(
        run_pre_commit_on_staged_with_deletions(&tmp, &[], &del_non)?,
        Vec::new()
    );

    // Policy-covered file deletion fails closed.
    git_ok(&tmp, &["rm", "-q", "clippy.toml"])?;
    let del_pol = list_staged_deleted_files(&tmp)?;
    assert!(del_pol.contains(&"clippy.toml".to_owned()));
    let findings = run_pre_commit_on_staged_with_deletions(&tmp, &[], &del_pol)?;
    assert!(
        findings.iter().any(|f| f.rule == "policy-lock"),
        "{findings:?}"
    );

    // Moving a policy-covered file away fails closed.
    git_ok(&tmp, &["reset", "-q", "--hard", "HEAD"])?;
    git_ok(&tmp, &["mv", "clippy.toml", "docs/moved_clippy.toml"])?;
    let del_mv = list_staged_deleted_files(&tmp)?;
    assert_eq!(del_mv, vec!["clippy.toml".to_owned()]);
    let mv_findings = run_pre_commit_on_staged_with_deletions(
        &tmp,
        &["docs/moved_clippy.toml".to_owned()],
        &del_mv,
    )?;
    assert!(
        mv_findings.iter().any(|f| f.rule == "policy-lock"),
        "{mv_findings:?}"
    );

    // Deleting .guard/policy.lock.json fails closed.
    git_ok(&tmp, &["reset", "-q", "--hard", "HEAD"])?;
    git_ok(&tmp, &["rm", "-q", POLICY_LOCK_REL_PATH])?;
    let del_lock = list_staged_deleted_files(&tmp)?;
    assert_eq!(del_lock, vec![POLICY_LOCK_REL_PATH.to_owned()]);
    let lock_findings = run_pre_commit_on_staged_with_deletions(&tmp, &[], &del_lock)?;
    assert!(
        lock_findings.iter().any(|f| f.rule == "policy-lock"),
        "{lock_findings:?}"
    );

    rm_dir(&tmp);
    Ok(())
}

#[test]
fn audit_id_comment_gate_flags_comments_and_ignores_strings_and_docs() {
    let tag_a = ["A", "-123"].concat();
    let tag_r2 = ["R2", "-F12"].concat();
    let tag_evo = ["EVO", "-01"].concat();

    let rs_src = format!(
        "// Keep order ({tag_a}).\n\
         /// Doc note ({tag_r2}).\n\
         /* Block note\n\
          * with {tag_evo} inside.\n\
          */\n\
         let ok_str = \"{tag_a} // not a comment\";\n\
         // SHA-256 and UTF-8 and A-12 and A-1234 are fine.\n"
    );
    let mut findings = Vec::new();
    check_audit_id_comments(
        "crates/bistre-core/src/sample.rs",
        ".rs",
        "sample.rs",
        &rs_src,
        &mut findings,
    );
    let lines: Vec<usize> = findings.iter().map(|f| f.line).collect();
    assert_eq!(lines, vec![1, 2, 4]);
    assert!(findings.iter().all(|f| f.rule == "audit-id-comment"));

    let cmake_src = format!("# Restrict DLL lookup ({tag_a})\nset(X \"# {tag_a}\")\n");
    let mut cmake_findings = Vec::new();
    check_audit_id_comments(
        "apps/bistre_app/windows/runner/CMakeLists.txt",
        ".txt",
        "CMakeLists.txt",
        &cmake_src,
        &mut cmake_findings,
    );
    assert_eq!(cmake_findings.len(), 1);
    assert_eq!(cmake_findings.first().map(|f| f.line), Some(1));

    let mut doc_findings = Vec::new();
    check_audit_id_comments(
        "docs/STACK.md",
        ".md",
        "STACK.md",
        &rs_src,
        &mut doc_findings,
    );
    assert_eq!(doc_findings, Vec::new());
}
