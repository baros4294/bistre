use std::path::PathBuf;

fn temp_test_dir(tag: &str) -> PathBuf {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/bistre-{tag}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ));
    let _cleanup_prev = std::fs::remove_dir_all(&root);
    root
}

#[test]
fn derive_shard_import_alias_normalizes_paths_and_keywords() {
    assert_eq!(
        crate::derive_shard_import_alias("../audio_voice_ui_alignment_test.dart").as_deref(),
        Some("audio_voice_ui_alignment_test")
    );
    assert_eq!(
        crate::derive_shard_import_alias("../chat/chat_compaction_directives_test.dart").as_deref(),
        Some("chat_chat_compaction_directives_test")
    );
    assert_eq!(
        crate::derive_shard_import_alias(r"..\nested\sub-dir\foo.bar_test.dart").as_deref(),
        Some("nested_sub_dir_foo_bar_test")
    );
    assert_eq!(
        crate::derive_shard_import_alias("../123_numeric_test.dart").as_deref(),
        Some("suite_123_numeric_test")
    );
    assert_eq!(
        crate::derive_shard_import_alias("../switch.dart").as_deref(),
        Some("suite_switch")
    );
    assert_eq!(
        crate::derive_shard_import_alias("package:flutter/material.dart"),
        None
    );
}

#[test]
fn flutter_test_shards_accepts_deterministic_aliases() -> Result<(), String> {
    let root = temp_test_dir("shard-alias-ok");
    let test_root = root.join("apps/bistre_app/test");

    crate::io_util::write_string(
        &test_root.join("shards/shard_1_test.dart"),
        concat!(
            "import '../audio_voice_ui_alignment_test.dart' as audio_voice_ui_alignment_test;\n",
            "import '../chat/chat_runs_approvals_test.dart'\n",
            "    as chat_chat_runs_approvals_test;\n",
            "import 'shard_harness.dart';\n",
        ),
    )?;
    for rel in [
        "audio_voice_ui_alignment_test.dart",
        "chat/chat_runs_approvals_test.dart",
    ] {
        crate::io_util::write_string(&test_root.join(rel), "void main() {}\n")?;
    }

    let mut findings = Vec::new();
    crate::check_flutter_test_shards(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        findings.is_empty(),
        "expected zero findings, got: {findings:?}"
    );
    Ok(())
}

#[test]
fn flutter_test_shards_rejects_sequential_and_mismatched_aliases() -> Result<(), String> {
    let root = temp_test_dir("shard-alias-mismatch");
    let test_root = root.join("apps/bistre_app/test");

    crate::io_util::write_string(
        &test_root.join("shards/shard_1_test.dart"),
        concat!(
            "// import '../commented_test.dart' as s99;\n",
            "import '../audio_voice_ui_alignment_test.dart' as s01;\n",
            "import '../chat/chat_runs_approvals_test.dart'\n",
            "    as wrong_alias;\n",
            "import 'shard_harness.dart';\n",
        ),
    )?;
    for rel in [
        "audio_voice_ui_alignment_test.dart",
        "chat/chat_runs_approvals_test.dart",
    ] {
        crate::io_util::write_string(&test_root.join(rel), "void main() {}\n")?;
    }

    let mut findings = Vec::new();
    crate::check_flutter_test_shards(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 2, "expected 2 findings, got: {findings:?}");
    assert!(
        findings.iter().any(|f| {
            f.file == "apps/bistre_app/test/shards/shard_1_test.dart"
                && f.line == 2
                && f.rule == "flutter-test-shard-import-alias"
                && f.message.contains("`s01`")
                && f.message.contains("`audio_voice_ui_alignment_test`")
        }),
        "expected sequential alias finding on line 2, got: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == "apps/bistre_app/test/shards/shard_1_test.dart"
                && f.line == 3
                && f.rule == "flutter-test-shard-import-alias"
                && f.message.contains("`wrong_alias`")
                && f.message.contains("`chat_chat_runs_approvals_test`")
        }),
        "expected mismatched alias finding on line 3, got: {findings:?}"
    );
    Ok(())
}

#[test]
fn flutter_test_shards_rejects_duplicate_import_aliases() -> Result<(), String> {
    let root = temp_test_dir("shard-alias-dup");
    let test_root = root.join("apps/bistre_app/test");

    crate::io_util::write_string(
        &test_root.join("shards/shard_1_test.dart"),
        concat!(
            "import '../a_test.dart' as a_test;\n",
            "import 'shard_harness.dart';\n",
        ),
    )?;
    crate::io_util::write_string(
        &test_root.join("shards/shard_2_test.dart"),
        concat!(
            "// import '../commented_test.dart' as audio_voice_ui_alignment_test;\n",
            "import '../a_test.dart' as a_test;\n",
            "import '../audio_voice_ui_alignment_test.dart' as audio_voice_ui_alignment_test;\n",
            "import \"../settings_studio_alignment_test.dart\" as audio_voice_ui_alignment_test;\n",
            "import '../multiline_test.dart'\n",
            "    deferred as a_test;\n",
        ),
    )?;
    for rel in [
        "a_test.dart",
        "audio_voice_ui_alignment_test.dart",
        "settings_studio_alignment_test.dart",
        "multiline_test.dart",
    ] {
        crate::io_util::write_string(&test_root.join(rel), "void main() {}\n")?;
    }

    let mut findings = Vec::new();
    crate::check_flutter_test_shards(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    let dup_findings: Vec<_> = findings
        .iter()
        .filter(|f| f.rule == "flutter-test-shard-duplicate-alias")
        .collect();
    assert_eq!(
        dup_findings.len(),
        2,
        "expected 2 duplicate alias findings, got: {findings:?}"
    );
    assert!(
        dup_findings.iter().any(|f| {
            f.file == "apps/bistre_app/test/shards/shard_2_test.dart"
                && f.line == 4
                && f.message.contains("`audio_voice_ui_alignment_test`")
                && f.message.contains("line 3")
        }),
        "expected duplicate finding on line 4, got: {dup_findings:?}"
    );
    assert!(
        dup_findings.iter().any(|f| {
            f.file == "apps/bistre_app/test/shards/shard_2_test.dart"
                && f.line == 5
                && f.message.contains("`a_test`")
                && f.message.contains("line 2")
        }),
        "expected duplicate finding on line 5, got: {dup_findings:?}"
    );

    let alias_findings: Vec<_> = findings
        .iter()
        .filter(|f| f.rule == "flutter-test-shard-import-alias")
        .collect();
    assert_eq!(
        alias_findings.len(),
        2,
        "expected 2 mismatched alias findings alongside duplicates, got: {findings:?}"
    );
    Ok(())
}
