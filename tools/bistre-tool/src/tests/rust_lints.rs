//! Rust AST safety lint, async blocking, JSON DOM, and orphan/FFI export tests.

use std::collections::BTreeMap;

use crate::{Finding, lint_source_map};

use super::lint_one;

#[test]
fn catches_prod_code_after_first_cfg_test_block_truncation_bypass() {
    let src = r#"
#[cfg(test)]
mod early_tests {
    fn ok_in_test() {
        let _ = 1;
    }
}

pub fn sneaky_prod_after_test() {
    const M: &str = "gpt-4.1";
    let x = storage.load_settings().ok();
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
fn catches_non_cfg_test_module_named_tests_rs_misclassification() {
    let mut map = BTreeMap::new();
    map.insert(
        "crates/bistre-core/src/lib.rs".to_owned(),
        "#[path = \"fake_tests.rs\"]\nmod fake_tests;\n".to_owned(),
    );
    map.insert(
        "crates/bistre-core/src/fake_tests.rs".to_owned(),
        "pub fn prod_in_fake_tests() { let _x = storage.load_settings().ok(); }\n".to_owned(),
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
fn skips_genuine_cfg_test_external_module() {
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
fn catches_broad_allow_cfg_attr_ffi_lib_bypass() {
    let src = r#"
#[allow(clippy::all)]
fn a() {}

#[allow(clippy::pedantic)]
fn b() {}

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
fn allows_audited_expect_unsafe_in_bistre_ffi_c_abi() {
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
fn catches_regex_new_outside_lazylock_allows_inside_lazylock() {
    let bad = r#"
pub fn parse(s: &str) -> bool {
    regex::Regex::new(r"[a-z]+").is_ok()
}
"#;
    let findings = lint_one("crates/bistre-core/src/r.rs", bad);
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "rust-regex-outside-lazylock"),
        "{findings:?}"
    );

    let good = r#"
use std::sync::LazyLock;
fn compile_re(p: &str) -> Option<Regex> { Regex::new(p).ok() }
static RE: LazyLock<Option<Regex>> = LazyLock::new(|| compile_re(r"[a-z]+"));
"#;
    let ok_findings = lint_one("crates/bistre-core/src/r_ok.rs", good);
    assert!(
        !ok_findings
            .iter()
            .any(|f| f.rule == "rust-regex-outside-lazylock"),
        "{ok_findings:?}"
    );
}

#[test]
fn catches_derive_debug_on_secret_bearing_structs() {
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
fn catches_without_rowid_on_text_blob_tables() {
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

    let good = r#"
const SQL: &str = "CREATE TABLE ids (a INTEGER, b INTEGER, PRIMARY KEY (a, b)) WITHOUT ROWID;";
"#;
    let ok = lint_one("crates/bistre-storage/src/m_ok.rs", good);
    assert!(ok.is_empty(), "{ok:?}");
}

#[test]
fn catches_literal_store_true_in_prod_macro_strings() {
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
fn catches_file_name_in_shell_allowlist() {
    let bad = r#"
fn check_tool(tool: &str, exe_raw: &str) -> bool {
    match tool {
        "shell" => {
            let exe = std::path::Path::new(exe_raw).file_name();
            exe.is_some()
        }
        _ => false,
    }
}
"#;
    let findings = lint_one("crates/bistre-core/src/approvals.rs", bad);
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "rust-shell-allowlist-filename"),
        "{findings:?}"
    );
}

#[test]
fn orphaned_rust_file_check_accepts_reachable_flags_unreferenced() -> Result<(), String> {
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
fn catches_ffi_calls_inside_debug_assert_macros_allows_safe() {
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
fn dead_c_abi_export_flags_unreferenced_safe_unsafe_exports() -> Result<(), String> {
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
    crate::io_util::write_string(&dir.join("crates/bistre-ffi/src/c_abi.rs"), c_abi_src)?;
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
fn dead_c_abi_export_passes_when_all_exports_are_bound() -> Result<(), String> {
    let dir = crate::io_util::create_scratch_dir("bistre_live_c_abi_test")?;
    crate::io_util::write_string(
        &dir.join("crates/bistre-ffi/src/c_abi.rs"),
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
fn dead_c_abi_export_scans_c_abi_submodule_directory() -> Result<(), String> {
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
fn missing_c_abi_export_flags_unknown_lookup_calls_across_part() -> Result<(), String> {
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
fn dead_c_abi_export_accepts_exports_bound_in_sibling_api_part_file() -> Result<(), String> {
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
fn missing_c_abi_export_ignores_commented_out_lookups() -> Result<(), String> {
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
fn missing_c_abi_export_flags_helper_calls_static_const_symbols() -> Result<(), String> {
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
fn missing_c_abi_export_ignores_library_filenames_prose_comments() -> Result<(), String> {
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
fn catches_reintroduced_off_worker_place_unguarded_block_place() {
    let bad_calls = "
use crate::off_worker::in_place;
use tokio::task::block_in_place as sneak;

pub fn bad() {
    crate::off_worker::in_place(|| 1);
    in_place(|| 2);
    tokio::task::block_in_place(|| 3);
    sneak(|| 4);
}
";
    let findings = lint_one("crates/bistre-core/src/engine/agent/mod.rs", bad_calls);
    let blocking_hits: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "rust-async-blocking")
        .collect();
    assert!(
        blocking_hits.len() >= 5,
        "expected findings for in_place import/calls and block_in_place import/call, got: {findings:?}"
    );

    let redef = "pub(crate) fn in_place<T>(f: impl FnOnce() -> T) -> T { f() }\n";
    let redef_findings = lint_one("crates/bistre-core/src/daemon/off_worker.rs", redef);
    assert!(
        redef_findings
            .iter()
            .any(|f| f.rule == "rust-async-blocking"),
        "expected redefining off_worker::in_place to fail, got: {redef_findings:?}"
    );
}

#[test]
fn allows_audited_block_place_bridges_tests_unrelated_place_names() {
    let audited = "pub fn bridge() { tokio::task::block_in_place(|| {}); }\n";
    for path in crate::AUDITED_BLOCK_IN_PLACE_FILES {
        let findings = lint_one(path, audited);
        assert!(
            findings.is_empty(),
            "expected audited file {path} to allow block_in_place, got: {findings:?}"
        );
    }

    let ok_names_and_test = "
fn trim_in_place(s: &mut String) { s.clear(); }
pub fn ok() { let mut s = String::new(); trim_in_place(&mut s); }

#[cfg(test)]
mod tests {
    fn test_only() { tokio::task::block_in_place(|| {}); }
}
";
    let findings = lint_one("crates/bistre-core/src/example.rs", ok_names_and_test);
    assert!(
        findings.is_empty(),
        "expected unrelated *_in_place and #[cfg(test)] to pass, got: {findings:?}"
    );
}

#[test]
fn catches_unbounded_fs_reads_in_prod_allows_bounded_or_tests() {
    let bad = r"
use std::fs::{read as raw_read, read_to_string};

pub fn load_files(p: &std::path::Path) {
    let _a = std::fs::read(p);
    let _b = std::fs::read_to_string(p);
    let _c = fs::read(p);
    let _d = fs::read_to_string(p);
    let _e = tokio::fs::read(p);
    let _f = raw_read(p);
}
";
    let findings = lint_one("crates/bistre-core/src/loader.rs", bad);
    let hits: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "no-unbounded-fs-read")
        .collect();
    assert_eq!(hits.len(), 7, "expected 2 use + 5 call hits, got: {hits:?}");

    let good = r#"
use std::io::Read as _;

pub fn load_bounded(p: &std::path::Path) -> std::io::Result<String> {
    let _raw = bistre_protocol::read_bounded_bytes(p, 1024)?;
    let _file = std::fs::File::open(p)?.take(64);
    bistre_protocol::read_bounded_to_string(p, 1024)
}

#[cfg(test)]
mod tests {
    #[test]
    fn test_reads_are_allowed() {
        let _a = std::fs::read("fixture.bin");
        let _b = std::fs::read_to_string("fixture.txt");
    }
}
"#;
    let ok = lint_one("crates/bistre-core/src/bounded.rs", good);
    assert!(
        !ok.iter().any(|f| f.rule == "no-unbounded-fs-read"),
        "unexpected no-unbounded-fs-read findings: {ok:?}"
    );
}

#[test]
fn catches_hot_path_json_dom_in_context_attachment_storage() {
    let bad = r"
use serde_json::Value;

pub fn parse_all(raw: &str, bytes: &[u8]) {
    let _a = serde_json::from_str::<Value>(raw);
    let _b = serde_json::from_slice::<serde_json::Value>(bytes);
    let _c: Value = serde_json::from_str(raw).unwrap_or_default();
    let _d: Result<serde_json::Value, _> = serde_json::from_slice(bytes);
}
";
    for path in [
        "crates/bistre-core/src/context/history_recall.rs",
        "crates/bistre-core/src/context/turn_context/cache_metrics.rs",
        "crates/bistre-core/src/media/attachment_storage.rs",
        "crates/bistre-protocol/src/stage_handoff.rs",
        "crates/bistre-protocol/src/hybrid_search.rs",
    ] {
        let findings = lint_one(path, bad);
        let hits: Vec<&Finding> = findings
            .iter()
            .filter(|f| f.rule == "no-hot-path-json-dom")
            .collect();
        assert_eq!(hits.len(), 4, "{path}: expected 4 hits, got: {hits:?}");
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
    for path in [
        "crates/bistre-core/src/context/history_recall.rs",
        "crates/bistre-core/src/media/attachment_storage.rs",
        "crates/bistre-protocol/src/stage_handoff.rs",
        "crates/bistre-protocol/src/hybrid_search.rs",
    ] {
        let ok = lint_one(path, good);
        assert!(
            !ok.iter().any(|f| f.rule == "no-hot-path-json-dom"),
            "{path}: unexpected findings: {ok:?}"
        );
    }

    let unguarded = lint_one("crates/bistre-core/src/other.rs", bad);
    assert!(
        !unguarded.iter().any(|f| f.rule == "no-hot-path-json-dom"),
        "expected unguarded path to be skipped, got: {unguarded:?}"
    );
}

#[test]
fn catches_hot_path_json_dom_in_wire_decoders_mcp_transports() {
    let bad = r"
use serde_json::{Map, Value};

pub fn parse_dom(raw: &str) {
    let _a = serde_json::from_str::<Value>(raw);
    let _b = serde_json::from_str::<Map<String, Value>>(raw);
    let _c: Value = serde_json::from_str(raw).unwrap_or_default();
}
";
    for path in [
        "crates/bistre-core/src/providers/wire_decode_gemini/partial_args.rs",
        "crates/bistre-core/src/providers/wire_decode_gemini/classic.rs",
        "crates/bistre-core/src/providers/wire_decode_openai/mod.rs",
        "crates/bistre-core/src/providers/wire_decode_openai/chat.rs",
        "crates/bistre-core/src/providers/wire_decode_openai/outputs.rs",
        "crates/bistre-core/src/providers/wire_decode_anthropic/mod.rs",
        "crates/bistre-core/src/providers/wire_decode_anthropic/blocks.rs",
        "crates/bistre-core/src/providers/wire_decode_anthropic/wire.rs",
        "crates/bistre-core/src/mcp/mcp_listen.rs",
        "crates/bistre-core/src/mcp/http_transport.rs",
        "crates/bistre-core/src/mcp/stdio_io.rs",
    ] {
        let findings = lint_one(path, bad);
        let hits: Vec<&Finding> = findings
            .iter()
            .filter(|f| f.rule == "no-hot-path-json-dom")
            .collect();
        assert_eq!(hits.len(), 3, "{path}: expected 3 hits, got: {hits:?}");
    }
}

#[test]
fn catches_hot_path_json_dom_in_cache_media_steering_search_modules() {
    let bad = r"
use serde_json::Value;

pub fn parse_dom(raw: &str, bytes: &[u8]) {
    let _a = serde_json::from_str::<Value>(raw);
    let _b = serde_json::from_slice::<serde_json::Value>(bytes);
    let _c: Value = serde_json::from_str(raw).unwrap_or_default();
}
";
    for path in [
        "crates/bistre-core/src/providers/capability_cache.rs",
        "crates/bistre-core/src/media/attachment_cache.rs",
        "crates/bistre-core/src/media/attachment_multipart.rs",
        "crates/bistre-core/src/media/stt_billing/resolution.rs",
        "crates/bistre-core/src/steering.rs",
        "crates/bistre-core/src/tools/web_search.rs",
        "crates/bistre-core/src/tools/shell_progress.rs",
        "crates/bistre-core/src/engine/durability.rs",
        "crates/bistre-core/src/ota/ota_manifest.rs",
        "crates/bistre-core/src/agent/agent_context/mod.rs",
        "crates/bistre-core/src/agent/goal/checks.rs",
        "crates/bistre-core/src/agent/tool_batch/parent.rs",
        "crates/bistre-core/src/agent/tool_batch/parent_commit.rs",
        "crates/bistre-core/src/catalog/registry_parse.rs",
        "crates/bistre-core/src/catalog/registry_parse_lenient.rs",
        "crates/bistre-core/src/mcp/mcp_listen_wire.rs",
        "crates/bistre-core/src/mcp/stdio_framing.rs",
        "crates/bistre-core/src/mcp/mcp_tasks.rs",
        "crates/bistre-core/src/mcp/sanitize.rs",
        "crates/bistre-core/src/mcp/sanitize_output.rs",
        "crates/bistre-core/src/daemon/host_rpc.rs",
        "crates/bistre-core/src/daemon/local_ipc_decode.rs",
        "crates/bistre-core/src/daemon/daemon_handshake.rs",
        "crates/bistre-core/src/tools/tool_call_ids.rs",
        "crates/bistre-core/src/context/context_prune.rs",
        "crates/bistre-protocol/src/stage_handoff/parse.rs",
        "crates/bistre-protocol/src/run_machine/stream_stitch.rs",
        "crates/bistre-protocol/src/export_format/mod.rs",
        "crates/bistre-protocol/src/export.rs",
        "crates/bistre-protocol/src/export/import.rs",
        "crates/bistre-protocol/src/settings_ui/mutation_extra.rs",
        "crates/bistre-protocol/src/events/stream_cursor.rs",
    ] {
        let findings = lint_one(path, bad);
        let hits: Vec<&Finding> = findings
            .iter()
            .filter(|f| f.rule == "no-hot-path-json-dom")
            .collect();
        assert_eq!(hits.len(), 3, "{path}: expected 3 hits, got: {hits:?}");
    }
}

#[test]
fn guarded_hot_path_files_cover_sibling_submodules_without_stem() {
    let bad = r"
use serde_json::Value;

pub fn parse_dom(raw: &str, bytes: &[u8]) {
    let _a = serde_json::from_str::<Value>(raw);
    let _b = serde_json::from_slice::<serde_json::Value>(bytes);
    let _c: Value = serde_json::from_str(raw).unwrap_or_default();
}
";
    for path in [
        "crates/bistre-core/src/tools/web_search/parse.rs",
        "crates/bistre-protocol/src/stage_handoff/parse.rs",
        "crates/bistre-protocol/src/export/import.rs",
        "crates/bistre-core/src/ota/ota_manifest/parse.rs",
    ] {
        let findings = lint_one(path, bad);
        let hits: Vec<&Finding> = findings
            .iter()
            .filter(|f| f.rule == "no-hot-path-json-dom")
            .collect();
        assert_eq!(hits.len(), 3, "{path}: expected 3 hits, got: {hits:?}");
    }

    for unguarded_path in [
        "crates/bistre-core/src/tools/web_search_extra.rs",
        "crates/bistre-core/src/steering_extra.rs",
    ] {
        let findings = lint_one(unguarded_path, bad);
        assert!(
            !findings.iter().any(|f| f.rule == "no-hot-path-json-dom"),
            "{unguarded_path}: expected stem-prefix sibling not to match, got: {findings:?}"
        );
    }
}

#[test]
fn strip_inline_cfg_test_preserves_early_decls_slices_inline_mod() {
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
fn rust_prod_unwrap_expect_flags_production_calls_allows_safe() {
    let mut bad_sources = BTreeMap::new();
    bad_sources.insert(
        "crates/bistre-core/src/sample.rs".to_owned(),
        concat!(
            "pub fn bad_parse(v: Option<u32>, r: Result<u32, &'static str>) -> u32 {\n",
            "    let a = v.unwrap();\n",
            "    let b = r.expect(\"boom\");\n",
            "    a + b\n",
            "}\n",
        )
        .to_owned(),
    );
    let bad = lint_source_map(&bad_sources);
    let unwrap_hits: Vec<&Finding> = bad
        .iter()
        .filter(|f| f.rule == "rust-prod-unwrap-expect")
        .collect();
    assert_eq!(
        unwrap_hits.len(),
        2,
        "expected 2 rust-prod-unwrap-expect findings, got: {bad:?}"
    );
    assert_eq!(unwrap_hits.first().map(|f| f.line), Some(2));
    assert_eq!(unwrap_hits.get(1).map(|f| f.line), Some(3));

    let mut good_sources = BTreeMap::new();
    good_sources.insert(
        "crates/bistre-core/src/sample.rs".to_owned(),
        concat!(
            "pub fn safe_parse(v: Option<u32>, r: Result<u32, &'static str>) -> Result<u32, &'static str> {\n",
            "    let a = v.ok_or(\"missing\")?;\n",
            "    let b = r?;\n",
            "    Ok(a + b)\n",
            "}\n",
            "#[cfg(test)]\n",
            "mod tests {\n",
            "    #[test]\n",
            "    fn test_only_unwrap() {\n",
            "        assert_eq!(Some(1_u32).unwrap(), 1);\n",
            "        assert_eq!(Ok::<u32, ()>(2).expect(\"ok\"), 2);\n",
            "    }\n",
            "}\n",
        )
        .to_owned(),
    );
    let good = lint_source_map(&good_sources);
    assert!(
        !good.iter().any(|f| f.rule == "rust-prod-unwrap-expect"),
        "safe production code and #[cfg(test)] unwraps must not fail: {good:?}"
    );
}

#[test]
fn catches_serde_content_buffering_deserialize_derives() {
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
fn allows_serialize_only_cfg_test_serde_tagged_or_untagged() {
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
fn catches_serde_flatten_on_serialize_only_derives() {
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
fn async_rpc_macro_guard_flags_direct_storage_vault_calls_allows() -> Result<(), String> {
    let bad_src = concat!(
        "impl InProcessEngine {\n",
        "    async_methods! {\n",
        "        self.bad_read() -> i64 => self.storage.latest_event_cursor();\n",
        "        self.bad_vault(k: Key) -> VaultState => self.vault.unlock(k);\n",
        "        self.good_ring(c: i64) -> Option<Vec<i64>> => Ok(self.storage.try_replay_live_events_from_ring(c));\n",
        "        self.good_offload() -> i64 => crate::off_worker::off_worker(&self.storage, |s| s.latest_event_cursor()).await;\n",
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
fn protocol_silent_parse_guard_rejects_infallible_parse_allows() -> Result<(), String> {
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
