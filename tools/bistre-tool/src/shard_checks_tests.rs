use super::*;

fn make_temp_repo(prefix: &str) -> Result<std::path::PathBuf, String> {
    io_util::create_scratch_dir(prefix)
}

#[test]
fn dart_import_alias_handles_paths_digits_and_keywords() {
    assert_eq!(
        dart_import_alias("chat/chat_runs_approvals_test.dart"),
        "chat_chat_runs_approvals_test"
    );
    assert_eq!(
        dart_import_alias(r"chat\nested\foo-bar_test.dart"),
        "chat_nested_foo_bar_test"
    );
    assert_eq!(dart_import_alias("123_test.dart"), "suite_123_test");
    assert_eq!(dart_import_alias("class.dart"), "suite_class");
    assert_eq!(dart_import_alias("default.dart"), "suite_default");
}

#[test]
fn assign_unique_aliases_disambiguates_sanitization_collisions() {
    let bucket = vec!["a/b_test.dart".to_owned(), "a_b_test.dart".to_owned()];
    let assigned = assign_unique_aliases(&bucket);
    assert_eq!(
        assigned,
        vec![
            ("a/b_test.dart".to_owned(), "a_b_test".to_owned()),
            ("a_b_test.dart".to_owned(), "a_b_test_2".to_owned()),
        ]
    );
}

#[test]
fn generate_flutter_shards_is_deterministic_idempotent_and_cleans_stale_files() -> Result<(), String>
{
    let root = make_temp_repo("bistre_shard_gen")?;
    let test_root = root.join("apps/bistre_app/test");

    for rel in [
        "a_test.dart",
        "chat/b_test.dart",
        "design/c_test.dart",
        "shell/d_test.dart",
        "settings/e_test.dart",
        "gallery_test.dart",
        "ffi_roundtrip_test.dart",
    ] {
        io_util::write_string(&test_root.join(rel), "void main() {}\n")?;
    }
    io_util::write_string(
        &test_root.join("shards/shard_harness.dart"),
        "void runShard(List<Object> suites) {}\n",
    )?;
    io_util::write_string(
        &test_root.join("shards/shard_9_test.dart"),
        "// stale shard\n",
    )?;

    let first = generate_flutter_shards(&root, 2)?;
    assert_eq!(first.shard_count, 2);
    assert_eq!(first.total_suites, 5);
    assert_eq!(first.written.len(), 2);
    assert_eq!(
        first.removed,
        vec!["apps/bistre_app/test/shards/shard_9_test.dart".to_owned()]
    );
    assert!(io_util::path_is_file(
        &test_root.join("shards/shard_harness.dart")
    ));

    let shard1 = read_string_opt(&test_root.join("shards/shard_1_test.dart"))
        .ok_or_else(|| "missing shard_1_test.dart".to_owned())?;
    assert!(shard1.contains("// GENERATED CODE - DO NOT MODIFY BY HAND"));
    assert!(shard1.contains("import '../a_test.dart' as a_test;"));
    assert!(!shard1.contains("gallery_test.dart"));
    assert!(!shard1.contains("ffi_roundtrip_test.dart"));

    let second = generate_flutter_shards(&root, 2)?;
    assert_eq!(
        second.written,
        Vec::<String>::new(),
        "expected idempotent rewrite"
    );
    assert_eq!(second.removed, Vec::<String>::new());

    let _cleanup = std::fs::remove_dir_all(&root);
    Ok(())
}

#[test]
fn discover_includes_standalone_suites_and_skips_imported_suites() -> Result<(), String> {
    let root = make_temp_repo("bistre_shard_suites")?;
    let test_root = root.join("apps/bistre_app/test");

    io_util::write_string(
        &test_root.join("design/standalone_suite.dart"),
        "void main() {}\n",
    )?;
    io_util::write_string(
        &test_root.join("design/imported_suite.dart"),
        "void main() {}\n",
    )?;
    io_util::write_string(
        &test_root.join("design/consumer_test.dart"),
        "import 'imported_suite.dart' as s;\nvoid main() => s.main();\n",
    )?;

    let suites = discover_flutter_test_suites(&test_root);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(
        suites,
        vec![
            "design/consumer_test.dart".to_owned(),
            "design/standalone_suite.dart".to_owned(),
        ]
    );
    Ok(())
}

#[test]
fn check_flutter_test_shards_catches_missing_gitignore_and_wiring() -> Result<(), String> {
    let root = make_temp_repo("bistre_shard_hygiene")?;
    let test_root = root.join("apps/bistre_app/test");
    io_util::write_string(&test_root.join("a_test.dart"), "void main() {}\n")?;
    io_util::write_string(&root.join(".gitignore"), "**/build/\n")?;
    io_util::write_string(&root.join("justfile"), "test-flutter:\n    echo hi\n")?;
    io_util::write_string(
        &root.join(".github/workflows/ci.yml"),
        "jobs:\n  flutter-test:\n    runs-on: ubuntu-24.04\n  flutter-goldens:\n    runs-on: ubuntu-24.04\n",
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
    assert_eq!(
        findings
            .iter()
            .filter(|f| f.rule == "flutter-test-shard-wiring")
            .count(),
        2,
        "expected 2 wiring findings (justfile + ci.yml), got: {findings:?}"
    );
    Ok(())
}
