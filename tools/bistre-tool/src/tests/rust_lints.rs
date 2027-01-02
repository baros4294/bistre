//! Rust AST safety lint, async blocking, JSON DOM, and orphan/FFI export tests.

use std::collections::BTreeMap;

use crate::{Finding, lint_source_map};

use super::lint_one;

#[test]
fn hit_prod_code_first_cfg_test() {
    let src = r#"
#[cfg(test)]
mod early_tests {
    fn ok_in_test() {
        let _ = 1;
    }
}

pub fn sneaky_prod_after_test() {
    const M: &str = "gpt-4.1";
    let _x = storage.load_settings().unwrap_or_else(|_| Default::default());
}
"#;
    let findings = lint_one("crates/bistre-core/src/sneaky.rs", src);
    let rules: Vec<&str> = findings.iter().map(|f| f.rule.as_str()).collect();
    assert!(
        rules.contains(&"hardcoded-model"),
        "expected hardcoded-model after #[cfg(test)], got: {findings:?}"
    );
    assert!(
        rules.contains(&"error-silencing"),
        "expected error-silencing after #[cfg(test)], got: {findings:?}"
    );
}

#[test]
fn hit_non_cfg_test_module_named() {
    let mut map = BTreeMap::new();
    map.insert(
        "crates/bistre-core/src/lib.rs".to_owned(),
        "#[path = \"fake_tests.rs\"]\nmod fake_tests;\n".to_owned(),
    );
    map.insert(
        "crates/bistre-core/src/fake_tests.rs".to_owned(),
        "pub fn prod_in_fake_tests() { let _x = storage.load_settings().unwrap_or_else(|_| Default::default()); }\n".to_owned(),
    );
    let findings = lint_source_map(&map);
    assert!(
        findings.iter().any(
            |f| f.file == "crates/bistre-core/src/fake_tests.rs" && f.rule == "error-silencing"
        ),
        "expected fake_tests.rs without #[cfg(test)] to be linted as prod, got: {findings:?}"
    );
}

#[test]
fn skip_genuine_cfg_test_ext_module() {
    let mut map = BTreeMap::new();
    map.insert(
        "crates/bistre-core/src/lib.rs".to_owned(),
        "#[cfg(test)]\n#[path = \"real_tests.rs\"]\nmod real_tests;\n".to_owned(),
    );
    map.insert(
        "crates/bistre-core/src/real_tests.rs".to_owned(),
        "fn t() { const M: &str = \"gpt-4.1\"; }\n".to_owned(),
    );
    let findings = lint_source_map(&map);
    assert!(findings.is_empty(), "unexpected findings: {findings:?}");
}

#[test]
fn hit_broad_allow_cfg_attr_ffi_lib() {
    let src = r#"
#[allow(clippy::all)]
fn a() {}

#[allow(clippy::pedantic)]
fn b() {}

#[allow(clippy::perf)]
fn b_perf() {}

#[allow(clippy::nursery)]
fn b_nursery() {}

#[allow(clippy::disallowed_methods)]
fn c() {}

#[allow(warnings)]
fn d() {}

#[cfg_attr(not(test), allow(clippy::unwrap_used))]
fn e() {}

#[expect(clippy::not_unsafe_ptr_arg_deref, reason = "bypass attempt")]
pub extern "C" fn raw_ffi() {}
"#;
    let findings = lint_one("crates/bistre-ffi/src/lib.rs", src);
    assert!(
        findings.iter().any(|f| f.message.contains("clippy::all")),
        "{findings:?}"
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("clippy::pedantic")),
        "{findings:?}"
    );
    assert!(
        findings.iter().any(|f| f.message.contains("clippy::perf")),
        "{findings:?}"
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("clippy::nursery")),
        "{findings:?}"
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("clippy::disallowed_methods")),
        "{findings:?}"
    );
    assert!(
        findings.iter().any(|f| f.message.contains("warnings")),
        "{findings:?}"
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("cfg_attr") && f.fix_hint.contains("AGENTS.md")),
        "{findings:?}"
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "ffi-safety" && f.message.contains("not_unsafe_ptr_arg_deref")),
        "{findings:?}"
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "ffi-safety" && f.message.contains("catch_unwind")),
        "{findings:?}"
    );
}

#[test]
fn alw_audited_expect_unsafe_bistre() {
    let src = r#"
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_ping() -> i32 {
    std::panic::catch_unwind(|| 1).unwrap_or(0)
}
"#;
    for path in [
        "crates/bistre-ffi/src/c_abi/mod.rs",
        "crates/bistre-ffi/src/c_abi/runtime.rs",
        "crates/bistre-ffi/src/c_abi/projections.rs",
        "crates/bistre-ffi/src/c_abi/linux_host.rs",
        "crates/bistre-ffi/src/c_abi/audio.rs",
    ] {
        let findings = lint_one(path, src);
        assert!(
            findings.is_empty(),
            "{path}: unexpected findings: {findings:?}"
        );
    }
    let disallowed = lint_one("crates/bistre-ffi/src/api/mod.rs", src);
    assert!(
        disallowed.iter().any(|f| f.rule == "rust-lint-bypass"),
        "expected rust-lint-bypass outside c_abi allowlist, got: {disallowed:?}"
    );
}

#[test]
fn hit_derive_debug_secret_bearing() {
    let src = r"
#[derive(Debug, Clone)]
pub struct BadVault {
    pub api_key: String,
    pub password: String,
    pub auth_token: String,
    pub client_secret: String,
}

#[derive(Debug, Clone)]
pub struct SafeMetrics {
    pub input_tokens: u64,
    pub status_key: String,
    pub has_api_key: bool,
}
";
    let findings = lint_one("crates/bistre-core/src/s.rs", src);
    let secret_hits: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "rust-secret-derive-debug")
        .collect();
    assert_eq!(secret_hits.len(), 4, "got: {secret_hits:?}");
}

#[test]
fn catches_rowid_text_blob_tables() {
    let bad = r#"
const SQL: &str = "CREATE TABLE chunks (id TEXT PRIMARY KEY, payload BLOB NOT NULL) WITHOUT ROWID;";
"#;
    let findings = lint_one("crates/bistre-storage/src/m.rs", bad);
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "rust-sqlite-without-rowid"),
        "{findings:?}"
    );

    let bad_text_payload = r#"
const SQL: &str = "CREATE TABLE notes (id TEXT PRIMARY KEY, body TEXT NOT NULL) WITHOUT ROWID;";
"#;
    let payload_findings = lint_one("crates/bistre-storage/src/m_text.rs", bad_text_payload);
    assert!(
        payload_findings
            .iter()
            .any(|f| f.rule == "rust-sqlite-without-rowid"),
        "{payload_findings:?}"
    );

    let good = r#"
const SQL: &str = "CREATE TABLE ids (a INTEGER, b INTEGER, PRIMARY KEY (a, b)) WITHOUT ROWID;";
"#;
    let ok = lint_one("crates/bistre-storage/src/m_ok.rs", good);
    assert!(ok.is_empty(), "{ok:?}");

    let good_join = r#"
const SQL: &str = "CREATE TABLE dag_edges (thread_id TEXT NOT NULL, child_id TEXT NOT NULL, parent_id TEXT NOT NULL, ord INTEGER NOT NULL, PRIMARY KEY (thread_id, child_id, ord, parent_id)) WITHOUT ROWID;";
"#;
    let ok_join = lint_one("crates/bistre-storage/src/m_join.rs", good_join);
    assert!(ok_join.is_empty(), "{ok_join:?}");
}

#[test]
fn hit_literal_store_true_prod() {
    let bad = r#"
fn build_body() {
    let _b = json!({
        "model": "x",
        "store": true,
    });
}
"#;
    let findings = lint_one("crates/bistre-core/src/wire.rs", bad);
    assert!(
        findings.iter().any(|f| f.rule == "rust-literal-store-true"),
        "{findings:?}"
    );
}

#[test]
fn catches_file_name_shell_allow() {
    let bad = r"
fn check_tool(exe_raw: &str) -> bool {
    std::path::Path::new(exe_raw).file_name().is_some()
}
";
    let findings = lint_one(
        "crates/bistre-core/src/agent/shell_prefix_allowlist/approval_gate.rs",
        bad,
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "rust-shell-allowlist-filename"),
        "{findings:?}"
    );

    let unrelated = lint_one("crates/bistre-core/src/tools/path_util.rs", bad);
    assert!(
        !unrelated
            .iter()
            .any(|f| f.rule == "rust-shell-allowlist-filename"),
        "non-allowlist files must not trigger rust-shell-allowlist-filename: {unrelated:?}"
    );
}

#[test]
fn orph_rust_file_check_ok() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_orphan_rs_test")?;
    crate::io_util::write_string(
        &root.join("crates/demo/src/lib.rs"),
        concat!(
            "mod alpha;\n",
            "mod nested;\n",
            "#[cfg(test)]\n#[path = \"alpha_tests.rs\"]\nmod alpha_tests;\n",
            "include!(\"generated_part.rs\");\n",
        ),
    )?;
    crate::io_util::write_string(&root.join("crates/demo/src/alpha.rs"), "pub fn a() {}\n")?;
    crate::io_util::write_string(&root.join("crates/demo/src/alpha_tests.rs"), "fn t() {}\n")?;
    crate::io_util::write_string(
        &root.join("crates/demo/src/nested/mod.rs"),
        "pub mod leaf;\n",
    )?;
    crate::io_util::write_string(
        &root.join("crates/demo/src/nested/leaf.rs"),
        "pub fn l() {}\n",
    )?;
    crate::io_util::write_string(
        &root.join("crates/demo/src/generated_part.rs"),
        "pub const G: u32 = 1;\n",
    )?;
    crate::io_util::write_string(&root.join("crates/demo/src/bin/cli.rs"), "fn main() {}\n")?;
    crate::io_util::write_string(
        &root.join("tools/demo-tool/src/main.rs"),
        "mod helper;\nfn main() {}\n",
    )?;
    crate::io_util::write_string(
        &root.join("tools/demo-tool/src/helper.rs"),
        "pub fn h() {}\n",
    )?;

    let mut clean = Vec::new();
    crate::orphan_checks::check_orphaned_rust_files(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut clean,
    );
    assert!(clean.is_empty(), "expected zero findings, got: {clean:?}");

    crate::io_util::write_string(
        &root.join("crates/demo/src/orphan.rs"),
        "mod transitive_orphan;\n",
    )?;
    crate::io_util::write_string(
        &root.join("crates/demo/src/orphan/transitive_orphan.rs"),
        "pub fn dead() {}\n",
    )?;
    crate::io_util::write_string(
        &root.join("tools/demo-tool/src/dead_tests.rs"),
        "fn never_compiled() {}\n",
    )?;

    let mut dirty = Vec::new();
    crate::orphan_checks::check_orphaned_rust_files(
        &crate::WorkspaceIndex::from_dir(&root),
        &mut dirty,
    );
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(dirty.len(), 3, "expected 3 orphan findings, got: {dirty:?}");
    assert!(dirty.iter().all(|f| f.rule == "orphaned-rust-file"));
    assert!(
        dirty.iter().all(|f| f.fix_hint.contains("AGENTS.md")),
        "expected orphaned-rust-file hints to reference AGENTS.md: {dirty:?}"
    );
    assert!(dirty.iter().any(|f| f.file == "crates/demo/src/orphan.rs"));
    assert!(
        dirty
            .iter()
            .any(|f| f.file == "crates/demo/src/orphan/transitive_orphan.rs")
    );
    assert!(
        dirty
            .iter()
            .any(|f| f.file == "tools/demo-tool/src/dead_tests.rs")
    );
    Ok(())
}

#[test]
fn hit_ffi_calls_inside_debug() {
    let bad = r"
pub fn bad_unix(pid: i32) {
    let mut status = 0;
    debug_assert_eq!(libc::posix_spawnattr_setpgroup(core::ptr::null_mut(), 0), 0);
    debug_assert!(matches!(libc::waitpid(pid, &raw mut status, 0), r if r == pid));
    let _expr = if true {
        debug_assert_ne!(windows_sys::Win32::Foundation::CloseHandle(core::ptr::null_mut()), 0)
    } else {
        ()
    };
}
";
    let findings = lint_one("crates/bistre-crypto/src/containment.rs", bad);
    let hits: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "rust-debug-assert-ffi")
        .collect();
    assert_eq!(
        hits.len(),
        3,
        "expected 3 rust-debug-assert-ffi hits: {hits:?}"
    );

    let good = r#"
pub fn good_assertions(rc: i32, closed: i32) {
    debug_assert_eq!(rc, 0, "libc::posix_spawnattr_destroy failed");
    debug_assert_ne!(closed, 0, "windows_sys::Win32::Foundation::CloseHandle failed");
    debug_assert!(rc == 0);
}
"#;
    let ok = lint_one("crates/bistre-crypto/src/containment.rs", good);
    assert!(
        !ok.iter().any(|f| f.rule == "rust-debug-assert-ffi"),
        "unexpected findings for safe debug_asserts: {ok:?}"
    );
}

#[test]
fn dead_c_abi_exp_flags() -> Result<(), String> {
    let dir = crate::io_util::create_scratch_dir("bistre_dead_c_abi_test")?;
    let c_abi_src = r#"
pub extern "C" fn bistre_live_sync() -> u64 { 0 }
pub unsafe extern "C" fn bistre_live_unsafe(_p: *const u8) {}
pub extern "C" fn bistre_dead_sync() -> u64 { 0 }
pub unsafe extern "C" fn bistre_dead_unsafe(_p: *const u8) {}
fn bistre_private_helper() {}
pub extern "C" fn other_prefix_fn() {}
"#;
    let api_dart_src = r#"
final _a = _lib.lookupFunction('bistre_live_sync');
final _b = _lib.lookupFunction("bistre_live_unsafe");
"#;
    crate::io_util::write_string(&dir.join("crates/bistre-ffi/src/c_abi/mod.rs"), c_abi_src)?;
    crate::io_util::write_string(
        &dir.join("apps/bistre_app/lib/bridge/api.dart"),
        api_dart_src,
    )?;

    let mut findings = Vec::new();
    crate::orphan_checks::check_dead_c_abi_exports(
        &crate::WorkspaceIndex::from_dir(&dir),
        &mut findings,
    );
    let _ = std::fs::remove_dir_all(&dir);

    let rules: Vec<&str> = findings.iter().map(|f| f.rule.as_str()).collect();
    assert_eq!(rules, vec!["dead-c-abi-export", "dead-c-abi-export"]);
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("bistre_dead_sync"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("bistre_dead_unsafe"))
    );
    Ok(())
}

#[test]
fn dead_c_abi_exp_passes_exports() -> Result<(), String> {
    let dir = crate::io_util::create_scratch_dir("bistre_live_c_abi_test")?;
    crate::io_util::write_string(
        &dir.join("crates/bistre-ffi/src/c_abi/mod.rs"),
        r#"
pub extern "C" fn bistre_ok_one() {}
pub unsafe extern "C" fn bistre_ok_two() {}
"#,
    )?;
    crate::io_util::write_string(
        &dir.join("apps/bistre_app/lib/bridge/api.dart"),
        r#"
const a = 'bistre_ok_one';
const b = "bistre_ok_two";
"#,
    )?;

    let mut findings = Vec::new();
    crate::orphan_checks::check_dead_c_abi_exports(
        &crate::WorkspaceIndex::from_dir(&dir),
        &mut findings,
    );
    let _ = std::fs::remove_dir_all(&dir);

    assert!(findings.is_empty(), "unexpected findings: {findings:?}");
    Ok(())
}

#[test]
fn dead_c_abi_exp_scans_c_abi() -> Result<(), String> {
    let dir = crate::io_util::create_scratch_dir("bistre_dir_c_abi_test")?;
    crate::io_util::write_string(
        &dir.join("crates/bistre-ffi/src/c_abi/mod.rs"),
        r#"
pub extern "C" fn bistre_alloc_bytes() {}
"#,
    )?;
    crate::io_util::write_string(
        &dir.join("crates/bistre-ffi/src/c_abi/runtime.rs"),
        r#"
pub unsafe extern "C" fn bistre_live_rpc() {}
pub extern "C" fn bistre_dead_in_submodule() {}
"#,
    )?;
    crate::io_util::write_string(
        &dir.join("apps/bistre_app/lib/bridge/api.dart"),
        r#"
const a = 'bistre_alloc_bytes';
const b = "bistre_live_rpc";
"#,
    )?;

    let mut findings = Vec::new();
    crate::orphan_checks::check_dead_c_abi_exports(
        &crate::WorkspaceIndex::from_dir(&dir),
        &mut findings,
    );
    let _ = std::fs::remove_dir_all(&dir);

    assert_eq!(findings.len(), 1, "unexpected findings: {findings:?}");
    let first = findings.first().ok_or("missing expected finding")?;
    assert_eq!(first.rule, "dead-c-abi-export");
    assert_eq!(first.file, "crates/bistre-ffi/src/c_abi/runtime.rs");
    assert!(first.message.contains("bistre_dead_in_submodule"));
    Ok(())
}

#[test]
fn missing_c_abi_exp_flags_unknown() -> Result<(), String> {
    let dir = crate::io_util::create_scratch_dir("bistre_missing_c_abi_test")?;
    crate::io_util::write_string(
        &dir.join("crates/bistre-ffi/src/c_abi/mod.rs"),
        r#"
pub extern "C" fn bistre_alloc_bytes() {}
"#,
    )?;
    crate::io_util::write_string(
        &dir.join("apps/bistre_app/lib/bridge/api.dart"),
        r"
part 'api_audio.dart';
final _alloc = _lib.lookupFunction<_AllocNative, _AllocDart>('bistre_alloc_bytes');
final _missingMulti = _lib.lookupFunction<_VoidNative, _VoidDart>(
  'bistre_missing_multiline',
);
",
    )?;
    crate::io_util::write_string(
        &dir.join("apps/bistre_app/lib/bridge/api_audio.dart"),
        r#"
part of 'api.dart';
final _missingPart = _lib.lookup<NativeFunction<_VoidNative>>(
  "bistre_missing_in_part",
);
"#,
    )?;

    let mut findings = Vec::new();
    crate::orphan_checks::check_dead_c_abi_exports(
        &crate::WorkspaceIndex::from_dir(&dir),
        &mut findings,
    );
    let _ = std::fs::remove_dir_all(&dir);

    assert_eq!(
        findings.len(),
        2,
        "expected 2 missing findings: {findings:?}"
    );
    let first = findings.first().ok_or("missing first finding")?;
    assert_eq!(first.rule, "missing-c-abi-export");
    assert_eq!(first.file, "apps/bistre_app/lib/bridge/api.dart");
    assert_eq!(first.line, 5);
    assert!(first.message.contains("bistre_missing_multiline"));

    let second = findings.get(1).ok_or("missing second finding")?;
    assert_eq!(second.rule, "missing-c-abi-export");
    assert_eq!(second.file, "apps/bistre_app/lib/bridge/api_audio.dart");
    assert_eq!(second.line, 4);
    assert!(second.message.contains("bistre_missing_in_part"));
    Ok(())
}

#[test]
fn dead_c_abi_exp_ok_exports_bound() -> Result<(), String> {
    let dir = crate::io_util::create_scratch_dir("bistre_part_c_abi_test")?;
    crate::io_util::write_string(
        &dir.join("crates/bistre-ffi/src/c_abi/audio.rs"),
        r#"
pub extern "C" fn bistre_audio_probe() {}
pub unsafe extern "C" fn bistre_audio_stop_playback() {}
"#,
    )?;
    crate::io_util::write_string(
        &dir.join("apps/bistre_app/lib/bridge/api.dart"),
        "part 'api_audio.dart';\n",
    )?;
    crate::io_util::write_string(
        &dir.join("apps/bistre_app/lib/bridge/api_audio.dart"),
        r#"
part of 'api.dart';
final _probe = _lib.lookupFunction<_A0N, _A0D>('bistre_audio_probe');
final _stop = _lib.lookup<NativeFunction<_A0N>>("bistre_audio_stop_playback");
"#,
    )?;

    let mut findings = Vec::new();
    crate::orphan_checks::check_dead_c_abi_exports(
        &crate::WorkspaceIndex::from_dir(&dir),
        &mut findings,
    );
    let _ = std::fs::remove_dir_all(&dir);

    assert!(findings.is_empty(), "unexpected findings: {findings:?}");
    Ok(())
}

#[test]
fn missing_c_abi_exp_ign_commented() -> Result<(), String> {
    let dir = crate::io_util::create_scratch_dir("bistre_commented_c_abi_test")?;
    crate::io_util::write_string(
        &dir.join("crates/bistre-ffi/src/c_abi/mod.rs"),
        r#"
pub extern "C" fn bistre_live_fn() {}
"#,
    )?;
    crate::io_util::write_string(
        &dir.join("apps/bistre_app/lib/bridge/api.dart"),
        r#"
final _live = _lib.lookupFunction<_N, _D>('bistre_live_fn');
// final _old = _lib.lookupFunction<_N, _D>('bistre_removed_line_comment');
/*
final _oldBlock = _lib.lookup<NativeFunction<_N>>(
  "bistre_removed_block_comment",
);
*/
"#,
    )?;

    let mut findings = Vec::new();
    crate::orphan_checks::check_dead_c_abi_exports(
        &crate::WorkspaceIndex::from_dir(&dir),
        &mut findings,
    );
    let _ = std::fs::remove_dir_all(&dir);

    assert!(findings.is_empty(), "unexpected findings: {findings:?}");
    Ok(())
}

#[test]
fn missing_c_abi_exp_flags_helper() -> Result<(), String> {
    let dir = crate::io_util::create_scratch_dir("bistre_helper_const_c_abi_test")?;
    crate::io_util::write_string(
        &dir.join("crates/bistre-ffi/src/c_abi/runtime.rs"),
        r#"
pub extern "C" fn bistre_live_fn() {}
"#,
    )?;
    crate::io_util::write_string(
        &dir.join("apps/bistre_app/lib/bridge/api.dart"),
        r#"
static const String _symLive = 'bistre_live_fn';
static const String _symMissing = 'bistre_missing_const';
void callHelpers(List<int> bytes) {
  _async0('bistre_missing_helper');
  _syncBytes1("bistre_missing_sync", bytes);
}
"#,
    )?;

    let mut findings = Vec::new();
    crate::orphan_checks::check_dead_c_abi_exports(
        &crate::WorkspaceIndex::from_dir(&dir),
        &mut findings,
    );
    let _ = std::fs::remove_dir_all(&dir);

    assert_eq!(
        findings.len(),
        3,
        "expected 3 missing findings: {findings:?}"
    );
    let first = findings.first().ok_or("missing first finding")?;
    assert_eq!(first.rule, "missing-c-abi-export");
    assert_eq!(first.line, 3);
    assert!(first.message.contains("bistre_missing_const"));

    let second = findings.get(1).ok_or("missing second finding")?;
    assert_eq!(second.rule, "missing-c-abi-export");
    assert_eq!(second.line, 5);
    assert!(second.message.contains("bistre_missing_helper"));

    let third = findings.get(2).ok_or("missing third finding")?;
    assert_eq!(third.rule, "missing-c-abi-export");
    assert_eq!(third.line, 6);
    assert!(third.message.contains("bistre_missing_sync"));
    Ok(())
}

#[test]
fn missing_c_abi_exp_ign_library() -> Result<(), String> {
    let dir = crate::io_util::create_scratch_dir("bistre_non_symbol_c_abi_test")?;
    crate::io_util::write_string(
        &dir.join("crates/bistre-ffi/src/c_abi/audio.rs"),
        r#"
pub extern "C" fn bistre_audio_probe() {}
"#,
    )?;
    crate::io_util::write_string(
        &dir.join("apps/bistre_app/lib/bridge/api.dart"),
        r#"
const libWin = 'bistre_ffi.dll';
const libLinux = 'libbistre_ffi.so';
const errMsg = 'bistre_audio_probe failed';
const nestedQuote = 'failed calling "bistre_not_a_symbol" here';
// const removedLine = 'bistre_removed';
/* const removedBlock = "bistre_removed_block"; */
final probe = _async0('bistre_audio_probe');
"#,
    )?;

    let mut findings = Vec::new();
    crate::orphan_checks::check_dead_c_abi_exports(
        &crate::WorkspaceIndex::from_dir(&dir),
        &mut findings,
    );
    let _ = std::fs::remove_dir_all(&dir);

    assert!(findings.is_empty(), "unexpected findings: {findings:?}");
    Ok(())
}

#[test]
fn hot_path_json_dom_fails_closed() {
    let bad = r"
use serde_json::{Map, Value};

pub fn parse_all(raw: &str, bytes: &[u8]) {
    let _a = serde_json::from_str::<Value>(raw);
    let _b = serde_json::from_slice::<serde_json::Value>(bytes);
    let _c: Value = serde_json::from_str(raw).unwrap_or_default();
    let _d: Result<serde_json::Value, _> = serde_json::from_slice(bytes);
    let _e = serde_json::from_str::<Map<String, Value>>(raw);
}
";
    for new_prod_path in [
        "crates/bistre-core/src/brand_new_module.rs",
        "crates/bistre-protocol/src/brand_new_wire.rs",
        "crates/bistre-daemon/src/new_ipc.rs",
        "crates/bistre-core/src/context/history_recall.rs",
        "crates/bistre-core/src/providers/wire_decode_openai/chat.rs",
    ] {
        let findings = lint_one(new_prod_path, bad);
        let hits: Vec<&Finding> = findings
            .iter()
            .filter(|f| f.rule == "no-hot-path-json-dom")
            .collect();
        assert_eq!(
            hits.len(),
            5,
            "{new_prod_path}: expected fail-closed 5 hits, got: {hits:?}"
        );
    }

    for allowed_path in crate::json_dom_checks::ALLOWED_JSON_DOM_FILES {
        let findings = lint_one(allowed_path, bad);
        assert!(
            !findings.iter().any(|f| f.rule == "no-hot-path-json-dom"),
            "audited dynamic-JSON allowlist path {allowed_path} must pass: {findings:?}"
        );
    }

    let good = r#"
use serde::Deserialize;
use serde_json::value::RawValue;

#[derive(Deserialize)]
struct Meta {
    name: String,
}

pub fn parse_typed(raw: &str, bytes: &[u8]) {
    let _a = serde_json::from_str::<Meta>(raw);
    let _b = serde_json::from_slice::<Meta>(bytes);
    let _c = serde_json::from_str::<&RawValue>(raw);
}

#[cfg(test)]
mod tests {
    use serde_json::Value;
    #[test]
    fn dom_allowed_in_tests() {
        let _v = serde_json::from_str::<Value>("{}");
        let _b = serde_json::from_slice::<Value>(b"{}");
    }
}
"#;
    let ok = lint_one("crates/bistre-core/src/brand_new_module.rs", good);
    assert!(
        !ok.iter().any(|f| f.rule == "no-hot-path-json-dom"),
        "typed serde and #[cfg(test)] must pass: {ok:?}"
    );
}

#[test]
fn strip_inl_cfg_test_keeps_early() {
    let src = concat!(
        "#[cfg(test)]\nmod tests;\n",
        "#[cfg(test)]\nuse std::path::Path;\n",
        "#[cfg(all(test, unix))]\nfn unix_helper() {}\n",
        "#[cfg(all(not(test), unix))]\nmod prod_unix {\n    pub fn keep() {}\n}\n",
        "// #[cfg(test)] mod comment_fake {\n",
        "const LITERAL: &str = \"#[cfg(test)] mod string_fake {\";\n",
        "pub fn prod_after_early_cfg() {}\n",
        "#[cfg(test)]\n#[expect(unused)]\nmod inline_tests {\n",
        "    fn hidden() {}\n",
        "}\n",
    );
    let prod = crate::checks::strip_inline_cfg_test(src);
    assert!(prod.contains("pub fn prod_after_early_cfg() {}"));
    assert!(prod.contains("pub fn keep() {}"));
    assert!(prod.contains("const LITERAL"));
    assert!(!prod.contains("mod inline_tests"));
    assert!(!prod.contains("fn hidden()"));

    let all_test_inline = concat!(
        "pub fn before_all_test() {}\n",
        "#[cfg(all(test, unix))]\nmod unix_tests {\n    fn hidden_unix() {}\n}\n",
    );
    let sliced_unix = crate::checks::strip_inline_cfg_test(all_test_inline);
    assert!(sliced_unix.contains("pub fn before_all_test() {}"));
    assert!(!sliced_unix.contains("hidden_unix"));

    let all_test_reversed = concat!(
        "pub fn before_rev() {}\n",
        "#[cfg(all(unix, test))]\nmod rev_tests {\n    fn hidden_rev() {}\n}\n",
    );
    let sliced_rev = crate::checks::strip_inline_cfg_test(all_test_reversed);
    assert!(sliced_rev.contains("pub fn before_rev() {}"));
    assert!(!sliced_rev.contains("hidden_rev"));
}

#[test]
fn hit_serde_content_buffering() {
    let bad = r#"
#[derive(Deserialize)]
#[serde(untagged)]
enum BadUntagged {
    A(u64),
    B(String),
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "snake_case", tag = "kind")]
enum BadTagged {
    Alpha { x: u8 },
}

#[derive(Serialize, Deserialize)]
struct BadFlatten {
    #[serde(flatten)]
    extra: std::collections::BTreeMap<String, String>,
}
"#;
    for path in [
        "crates/bistre-core/src/sample.rs",
        "crates/bistre-daemon/src/sample.rs",
        "crates/bistre-ffi/src/sample.rs",
    ] {
        let findings = lint_one(path, bad);
        let buffering: Vec<&Finding> = findings
            .iter()
            .filter(|f| f.rule == "rust-serde-content-buffering")
            .collect();
        assert_eq!(
            buffering.len(),
            3,
            "expected 3 serde content-buffering findings for {path}, got: {findings:?}"
        );
    }
}

#[test]
fn alw_serialize_cfg_test_serde() {
    let ok = r#"
#[derive(Serialize)]
#[serde(untagged)]
enum OkSerializeUntagged {
    A(u64),
}

#[derive(Serialize)]
#[serde(tag = "type")]
enum OkSerializeTagged {
    A { x: u8 },
}

#[cfg(test)]
#[derive(Deserialize)]
#[serde(untagged)]
enum OkTestOnly {
    A(u64),
}
"#;
    let findings = lint_one("crates/bistre-core/src/sample.rs", ok);
    assert!(
        !findings
            .iter()
            .any(|f| f.rule == "rust-serde-content-buffering"),
        "Serialize-only and #[cfg(test)] types must not trigger rust-serde-content-buffering: {findings:?}"
    );
}

#[test]
fn hit_serde_flatten_serialize() {
    let bad = r"
#[derive(Serialize)]
struct BadSerializeFlatten<P> {
    #[serde(flatten)]
    params: P,
}

#[derive(serde::Serialize)]
struct BadQualifiedSerializeFlatten {
    #[serde(flatten)]
    extra: std::collections::BTreeMap<String, String>,
}
";
    for path in [
        "crates/bistre-core/src/sample.rs",
        "crates/bistre-daemon/src/sample.rs",
        "crates/bistre-ffi/src/sample.rs",
    ] {
        let findings = lint_one(path, bad);
        let hits: Vec<&Finding> = findings
            .iter()
            .filter(|f| f.rule == "rust-serde-content-buffering")
            .collect();
        assert_eq!(
            hits.len(),
            2,
            "expected 2 FlatMapSerializer findings for {path}, got: {findings:?}"
        );
        assert!(
            hits.iter().all(|f| f.message.contains("FlatMapSerializer")),
            "expected FlatMapSerializer diagnostic for {path}, got: {hits:?}"
        );
    }

    let ok_test_only = r"
#[cfg(test)]
#[derive(Serialize)]
struct OkTestSerializeFlatten<P> {
    #[serde(flatten)]
    params: P,
}
";
    let findings = lint_one("crates/bistre-core/src/sample.rs", ok_test_only);
    assert!(
        !findings
            .iter()
            .any(|f| f.rule == "rust-serde-content-buffering"),
        "#[cfg(test)] Serialize + flatten must not trigger guard: {findings:?}"
    );
}

#[test]
fn async_rpc_macro_guard_flags() -> Result<(), String> {
    let bad_src = concat!(
        "impl InProcessEngine {\n",
        "    async_methods! {\n",
        "        self.bad_read() -> i64 => self.storage.list_cron_jobs();\n",
        "        self.bad_vault(k: Key) -> VaultState => self.vault.unlock(k);\n",
        "        self.good_ring(c: i64) -> Option<Vec<i64>> => Ok(self.storage.try_replay_live_events_from_ring(c));\n",
        "        self.good_cursor() -> i64 => self.storage.latest_event_cursor();\n",
        "        self.good_offload() -> i64 => crate::off_worker::off_worker(&self.storage, |s| s.list_cron_jobs()).await;\n",
        "    }\n",
        "    rewind_impl! {\n",
        "        self.bad_rewind(id: String) -> String => self.storage.get_workspace_checkpoint(&id);\n",
        "        self.good_rewind(id: String) -> String => crate::off_worker::off_worker(&self.storage, move |s| s.get_workspace_checkpoint(&id)).await;\n",
        "    }\n",
        "}\n",
    );
    let ast = syn::parse_file(bad_src).map_err(|e| e.to_string())?;
    let mut findings = Vec::new();
    crate::visitor::lint_file(
        "crates/bistre-core/src/engine/agent/mod.rs",
        bad_src,
        &ast,
        false,
        &mut findings,
    );
    let direct_io: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "rust-async-rpc-direct-io")
        .collect();
    assert_eq!(direct_io.len(), 3, "expected 3 violations: {direct_io:?}");
    assert!(direct_io.iter().any(|f| f.message.contains("bad_read")));
    assert!(direct_io.iter().any(|f| f.message.contains("bad_vault")));
    assert!(direct_io.iter().any(|f| f.message.contains("bad_rewind")));
    Ok(())
}

#[test]
fn protocol_silent_parse_guard_rej() -> Result<(), String> {
    let src = concat!(
        "pub enum Demo { A, B }\n",
        "impl Demo {\n",
        "    pub fn parse(raw: &str) -> Self { match raw { \"a\" => Self::A, _ => Self::B } }\n",
        "    pub fn try_parse(raw: &str) -> Option<Self> { match raw { \"a\" => Some(Self::A), _ => None } }\n",
        "}\n",
    );
    let ast = syn::parse_file(src).map_err(|e| e.to_string())?;
    let mut findings = Vec::new();
    crate::visitor::lint_file(
        "crates/bistre-protocol/src/demo.rs",
        src,
        &ast,
        false,
        &mut findings,
    );
    let silent: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "rust-protocol-silent-parse")
        .collect();
    assert_eq!(silent.len(), 1, "expected 1 violation: {silent:?}");
    assert!(
        silent
            .first()
            .is_some_and(|f| f.message.contains("parse(&str) -> Self"))
    );
    Ok(())
}

#[test]
fn ffi_safety_rej_bare_extern_fake() -> Result<(), String> {
    let src = concat!(
        "#[no_mangle]\n",
        "pub extern fn bare_missing() -> i32 { 0 }\n",
        "#[no_mangle]\n",
        "pub extern \"C\" fn string_only() -> i32 { let _ = \"catch_unwind\"; 0 }\n",
        "#[no_mangle]\n",
        "pub extern \"C\" fn comment_only() -> i32 { /* catch_unwind() */ 0 }\n",
        "#[no_mangle]\n",
        "pub extern \"C\" fn nested_only() -> i32 {\n",
        "    fn unused_helper() { let _ = std::panic::catch_unwind(|| 0); }\n",
        "    0\n",
        "}\n",
        "#[no_mangle]\n",
        "pub extern \"C\" fn valid_c() -> i32 {\n",
        "    std::panic::catch_unwind(|| 1).unwrap_or(0)\n",
        "}\n",
        "#[no_mangle]\n",
        "pub extern fn valid_bare() -> i32 {\n",
        "    catch_unwind(|| 1).unwrap_or(0)\n",
        "}\n",
    );
    let ast = syn::parse_file(src).map_err(|e| e.to_string())?;
    let mut findings = Vec::new();
    crate::visitor::lint_file(
        "crates/bistre-ffi/src/api.rs",
        src,
        &ast,
        false,
        &mut findings,
    );
    let ffi: Vec<&Finding> = findings.iter().filter(|f| f.rule == "ffi-safety").collect();
    assert_eq!(ffi.len(), 4, "expected 4 ffi-safety findings: {ffi:?}");
    for expected in ["bare_missing", "string_only", "comment_only", "nested_only"] {
        assert!(
            ffi.iter().any(|f| f.message.contains(expected)),
            "expected ffi-safety finding for `{expected}`: {ffi:?}"
        );
    }
    for allowed in ["valid_c", "valid_bare"] {
        assert!(
            !ffi.iter().any(|f| f.message.contains(allowed)),
            "valid FFI export `{allowed}` must pass: {ffi:?}"
        );
    }
    Ok(())
}

#[test]
fn test_sig_guards_catch_zero() {
    let bad_rust = r"
#[cfg(test)]
mod tests {
    fn count_prod_sloc(s: &str) -> usize { s.lines().count() }
    struct MockStorage;
    impl StoragePort for MockStorage {}
    struct MockBackend;
    impl AudioBackend for MockBackend {}

    #[test]
    fn empty_smoke_test() {
        let _x = 1 + 1;
    }

    #[test]
    #[should_panic]
    fn expected_panic_test() {
        let _x = 1 + 1;
    }

    #[test]
    fn real_assertion_test() {
        assert_eq!(1 + 1, 2);
    }
}
";
    let findings = lint_one("crates/bistre-core/src/sample_tests.rs", bad_rust);
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "test-no-duplicate-source-scan"),
        "expected test-no-duplicate-source-scan: {findings:?}"
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "test-zero-assertions" && f.message.contains("empty_smoke_test")),
        "expected test-zero-assertions on empty_smoke_test: {findings:?}"
    );
    assert!(
        !findings
            .iter()
            .any(|f| f.rule == "test-zero-assertions" && f.message.contains("expected_panic_test")),
        "#[should_panic] must be exempt from test-zero-assertions: {findings:?}"
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "test-mock-allowlist" && f.message.contains("StoragePort")),
        "expected test-mock-allowlist on MockStorage: {findings:?}"
    );
    assert!(
        !findings
            .iter()
            .any(|f| f.rule == "test-mock-allowlist" && f.message.contains("AudioBackend")),
        "audited AudioBackend mock must pass allowlist: {findings:?}"
    );

    let mut dart_findings = Vec::new();
    crate::text_checks::scan_text_file(
        "apps/bistre_app/test/sample_widget_test.dart",
        "final model = 'gpt-4o';\nfinal ok = 'test-chat-model';\n",
        &mut dart_findings,
    );
    assert_eq!(
        dart_findings
            .iter()
            .filter(|f| f.rule == "hardcoded-model")
            .count(),
        1,
        "expected 1 hardcoded-model finding in Dart test: {dart_findings:?}"
    );
}
