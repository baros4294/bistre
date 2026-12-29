use std::path::{Path, PathBuf};

use crate::io_util::{self, read_string_opt};
use crate::shard_checks::{
    SHARDS_GITIGNORE_PATTERN, check_flutter_test_shards, derive_shard_import_alias,
};
use crate::shard_gen::generate_flutter_shards;

fn scratch_dir(prefix: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/{prefix}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ))
}

#[test]
fn derive_shard_import_alias_normalizes_paths_and_keywords() {
    assert_eq!(
        derive_shard_import_alias("../audio_voice_ui_alignment_test.dart").as_deref(),
        Some("audio_voice_ui_alignment_test")
    );
    assert_eq!(
        derive_shard_import_alias("../chat/chat_compaction_directives_test.dart").as_deref(),
        Some("chat_chat_compaction_directives_test")
    );
    assert_eq!(
        derive_shard_import_alias(r"..\nested\sub-dir\foo.bar_test.dart").as_deref(),
        Some("nested_sub_dir_foo_bar_test")
    );
    assert_eq!(
        derive_shard_import_alias("../123_numeric_test.dart").as_deref(),
        Some("suite_123_numeric_test")
    );
    assert_eq!(
        derive_shard_import_alias("../switch.dart").as_deref(),
        Some("suite_switch")
    );
    assert_eq!(
        derive_shard_import_alias("package:flutter/material.dart"),
        None
    );
}

#[test]
fn generate_flutter_shards_discovers_partitions_and_cleans_stale_shards() -> Result<(), String> {
    let root = scratch_dir("bistre-shard-gen");
    let test_root = root.join("apps/bistre_app/test");
    io_util::write_string(
        &root.join(".gitignore"),
        &format!("{SHARDS_GITIGNORE_PATTERN}\n"),
    )?;
    io_util::write_string(&test_root.join("alpha_test.dart"), "void main() {}\n")?;
    io_util::write_string(&test_root.join("chat/beta_test.dart"), "void main() {}\n")?;
    io_util::write_string(
        &test_root.join("design/gamma_test.dart"),
        "void main() {}\n",
    )?;
    io_util::write_string(&test_root.join("shell/delta_test.dart"), "void main() {}\n")?;
    io_util::write_string(
        &test_root.join("shell/epsilon_test.dart"),
        "void main() {}\n",
    )?;
    io_util::write_string(&test_root.join("gallery_test.dart"), "void main() {}\n")?;
    io_util::write_string(
        &test_root.join("ffi_roundtrip_test.dart"),
        "void main() {}\n",
    )?;
    io_util::write_string(
        &test_root.join("shards/shard_9_test.dart"),
        "// stale shard\n",
    )?;

    let written = generate_flutter_shards(&root, 2)?;
    assert_eq!(
        written,
        vec![
            "apps/bistre_app/test/shards/shard_1_test.dart",
            "apps/bistre_app/test/shards/shard_2_test.dart",
        ]
    );
    assert!(!io_util::path_is_file(
        &test_root.join("shards/shard_9_test.dart")
    ));

    let s1 = read_string_opt(&test_root.join("shards/shard_1_test.dart"))
        .ok_or_else(|| "missing shard_1_test.dart".to_owned())?;
    let s2 = read_string_opt(&test_root.join("shards/shard_2_test.dart"))
        .ok_or_else(|| "missing shard_2_test.dart".to_owned())?;

    assert!(s1.contains("import '../alpha_test.dart' as alpha_test;"));
    assert!(s1.contains("import '../design/gamma_test.dart' as design_gamma_test;"));
    assert!(s1.contains("import '../shell/epsilon_test.dart' as shell_epsilon_test;"));
    assert!(s2.contains("import '../chat/beta_test.dart' as chat_beta_test;"));
    assert!(s2.contains("import '../shell/delta_test.dart' as shell_delta_test;"));
    assert!(!s1.contains("gallery_test") && !s2.contains("gallery_test"));
    assert!(!s1.contains("ffi_roundtrip_test") && !s2.contains("ffi_roundtrip_test"));

    let mut findings = Vec::new();
    check_flutter_test_shards(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);
    assert!(
        findings.is_empty(),
        "expected zero findings, got: {findings:?}"
    );
    Ok(())
}

#[test]
fn check_flutter_test_shards_flags_missing_gitignore_and_bad_on_disk_aliases() -> Result<(), String>
{
    let root = scratch_dir("bistre-shard-hygiene");
    let test_root = root.join("apps/bistre_app/test");
    io_util::write_string(&root.join(".gitignore"), "/target/\n")?;
    io_util::write_string(&test_root.join("chat/a_test.dart"), "void main() {}\n")?;
    io_util::write_string(&test_root.join("chat/b_test.dart"), "void main() {}\n")?;
    io_util::write_string(
        &test_root.join("shards/shard_1_test.dart"),
        concat!(
            "import '../chat/a_test.dart' as s01;\n",
            "import '../chat/b_test.dart' as s01;\n",
            "import 'shard_harness.dart';\n",
        ),
    )?;

    let mut findings = Vec::new();
    check_flutter_test_shards(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        findings
            .iter()
            .any(|f| f.rule == "flutter-test-shard-gitignore"),
        "expected gitignore finding, got: {findings:?}"
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "flutter-test-shard-duplicate-alias"),
        "expected duplicate alias finding, got: {findings:?}"
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "flutter-test-shard-import-alias"),
        "expected deterministic alias finding, got: {findings:?}"
    );
    Ok(())
}

#[test]
fn check_flutter_test_shards_flags_tracked_generated_shard_in_git() -> Result<(), String> {
    let root = scratch_dir("bistre-shard-git-tracked");
    let test_root = root.join("apps/bistre_app/test");
    io_util::write_string(
        &root.join(".gitignore"),
        &format!("{SHARDS_GITIGNORE_PATTERN}\n"),
    )?;
    io_util::write_string(&test_root.join("chat/a_test.dart"), "void main() {}\n")?;
    io_util::write_string(
        &test_root.join("shards/shard_1_test.dart"),
        "import '../chat/a_test.dart' as chat_a_test;\nimport 'shard_harness.dart';\n",
    )?;

    let init = io_util::run_cmd("git", &["init", "-q"], &root)?;
    assert!(init.status.success(), "git init failed");
    let add = io_util::run_cmd(
        "git",
        &["add", "-f", "apps/bistre_app/test/shards/shard_1_test.dart"],
        &root,
    )?;
    assert!(add.status.success(), "git add failed");

    let mut findings = Vec::new();
    check_flutter_test_shards(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        findings.iter().any(|f| {
            f.rule == "flutter-test-shard-tracked"
                && f.file == "apps/bistre_app/test/shards/shard_1_test.dart"
        }),
        "expected tracked shard finding, got: {findings:?}"
    );
    Ok(())
}

#[test]
fn generate_flutter_shards_rejects_zero_shards() {
    let root = scratch_dir("bistre-shard-zero");
    let err = generate_flutter_shards(&root, 0).err();
    assert!(err.is_some_and(|m| m.contains(">= 1")));
}
