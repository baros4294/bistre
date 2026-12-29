//! Negative and positive AST unit tests proving all Rust guard bypasses hard-fail.

use std::collections::BTreeMap;

use crate::{Finding, lint_source_map};

fn lint_one(path: &str, src: &str) -> Vec<Finding> {
    let mut map = BTreeMap::new();
    map.insert(path.to_owned(), src.to_owned());
    lint_source_map(&map)
}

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
fn catches_non_cfg_test_module_named_tests_rs_misclassification_bypass() {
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
fn catches_broad_allow_cfg_attr_and_ffi_lib_bypass() {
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
fn catches_regex_new_outside_lazylock_and_allows_inside_lazylock() {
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
fn catches_literal_store_true_in_prod_macro_and_strings() {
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
fn text_checks_catches_em_dash_and_secret_leaks() {
    let em = '\u{2014}';
    let fake_key = format!(
        "const KEY = \"{}{}\";",
        ["sk-", "proj-"].concat(),
        "a".repeat(24)
    );
    let src = format!("// Note {em} avoid em dash\n{fake_key}\n");
    let mut findings = Vec::new();
    crate::text_checks::scan_text_file("crates/bistre-core/src/sample.rs", &src, &mut findings);
    assert!(
        findings.iter().any(|f| f.rule == "no-em-dash"),
        "expected no-em-dash finding: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| f.rule == "secret-leak"),
        "expected secret-leak finding: {findings:?}"
    );
}

#[test]
fn rust_toolchain_sync_passes_when_files_match() -> Result<(), String> {
    let dir = crate::io_util::create_scratch_dir("bistre_toolchain_sync_ok")?;
    let root_toml = "[toolchain]\nchannel = \"1.100.0\"\ncomponents = [\"rustfmt\", \"clippy\", \"rust-src\"]\n";
    let ffi_toml_crlf = root_toml.replace('\n', "\r\n");
    crate::io_util::write_string(&dir.join("rust-toolchain.toml"), root_toml)?;
    crate::io_util::write_string(
        &dir.join("crates/bistre-ffi/rust-toolchain.toml"),
        &ffi_toml_crlf,
    )?;

    let mut findings = Vec::new();
    crate::text_checks::check_rust_toolchain_sync(&dir, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&dir);

    assert!(findings.is_empty(), "unexpected findings: {findings:?}");
    Ok(())
}

#[test]
fn rust_toolchain_sync_catches_drift_and_missing_files() -> Result<(), String> {
    let dir = crate::io_util::create_scratch_dir("bistre_toolchain_sync_drift")?;
    let root_toml = "[toolchain]\nchannel = \"1.100.0\"\ncomponents = [\"rustfmt\", \"clippy\", \"rust-src\"]\n";
    let drifted_toml =
        "[toolchain]\nchannel = \"1.100.0\"\ncomponents = [\"rustfmt\", \"clippy\"]\n";
    crate::io_util::write_string(&dir.join("rust-toolchain.toml"), root_toml)?;
    crate::io_util::write_string(
        &dir.join("crates/bistre-ffi/rust-toolchain.toml"),
        drifted_toml,
    )?;

    let mut drift_findings = Vec::new();
    crate::text_checks::check_rust_toolchain_sync(&dir, &mut drift_findings);
    assert_eq!(drift_findings.len(), 1, "got: {drift_findings:?}");
    let first = drift_findings.first().ok_or("missing drift finding")?;
    assert_eq!(first.rule, "rust-toolchain-sync");
    assert_eq!(first.file, "crates/bistre-ffi/rust-toolchain.toml");
    assert!(first.message.contains("drifted"));

    let _rm = std::fs::remove_file(dir.join("crates/bistre-ffi/rust-toolchain.toml"));
    let mut missing_ffi_findings = Vec::new();
    crate::text_checks::check_rust_toolchain_sync(&dir, &mut missing_ffi_findings);
    assert_eq!(
        missing_ffi_findings.len(),
        1,
        "got: {missing_ffi_findings:?}"
    );
    let missing_ffi = missing_ffi_findings.first().ok_or("missing ffi finding")?;
    assert_eq!(missing_ffi.rule, "rust-toolchain-sync");
    assert_eq!(missing_ffi.file, "crates/bistre-ffi/rust-toolchain.toml");

    let _rm_root = std::fs::remove_file(dir.join("rust-toolchain.toml"));
    let mut missing_root_findings = Vec::new();
    crate::text_checks::check_rust_toolchain_sync(&dir, &mut missing_root_findings);
    let _cleanup = std::fs::remove_dir_all(&dir);
    assert_eq!(
        missing_root_findings.len(),
        1,
        "got: {missing_root_findings:?}"
    );
    let missing_root = missing_root_findings
        .first()
        .ok_or("missing root finding")?;
    assert_eq!(missing_root.rule, "rust-toolchain-sync");
    assert_eq!(missing_root.file, "rust-toolchain.toml");
    Ok(())
}

fn build_test_elf(p_align: u64, p_offset: u64, p_vaddr: u64) -> Vec<u8> {
    fn put(buf: &mut [u8], off: usize, src: &[u8]) {
        if let Some(dst) = buf.get_mut(off..off + src.len()) {
            dst.copy_from_slice(src);
        }
    }
    let mut buf = vec![0u8; 64 + 56];
    put(&mut buf, 0, &[0x7f, b'E', b'L', b'F', 2, 1]);
    put(&mut buf, 0x20, &64u64.to_le_bytes()); // e_phoff
    put(&mut buf, 0x36, &56u16.to_le_bytes()); // e_phentsize
    put(&mut buf, 0x38, &1u16.to_le_bytes()); // e_phnum
    put(&mut buf, 64, &1u32.to_le_bytes()); // PT_LOAD
    put(&mut buf, 64 + 0x08, &p_offset.to_le_bytes());
    put(&mut buf, 64 + 0x10, &p_vaddr.to_le_bytes());
    put(&mut buf, 64 + 0x30, &p_align.to_le_bytes());
    buf
}

fn write_test_bytes(path: &std::path::Path, bytes: &[u8]) -> Result<(), String> {
    use std::io::Write as _;
    let mut file = std::fs::File::create(path)
        .map_err(|err| format!("failed to create {}: {err}", path.display()))?;
    file.write_all(bytes)
        .map_err(|err| format!("failed to write {}: {err}", path.display()))
}

fn build_test_zip(entries: &[(&str, &[u8], bool)], zip64: bool) -> Result<Vec<u8>, String> {
    use flate2::write::DeflateEncoder;
    use flate2::{Compression, Crc};
    use std::io::Write as _;

    struct Meta<'a> {
        name: &'a [u8],
        method: u16,
        crc32: u32,
        comp_size: u64,
        uncomp_size: u64,
        lfh_off: u64,
    }

    let mut out = Vec::new();
    let mut metas = Vec::new();
    for &(name, data, deflate) in entries {
        let mut crc = Crc::new();
        crc.update(data);
        let crc32 = crc.sum();
        let (method, payload) = if deflate {
            let mut enc = DeflateEncoder::new(Vec::new(), Compression::default());
            enc.write_all(data)
                .map_err(|err| format!("deflate write failed: {err}"))?;
            (
                8_u16,
                enc.finish()
                    .map_err(|err| format!("deflate finish failed: {err}"))?,
            )
        } else {
            (0_u16, data.to_vec())
        };
        let lfh_off = u64::try_from(out.len()).map_err(|err| err.to_string())?;
        let name_bytes = name.as_bytes();
        let name_len = u16::try_from(name_bytes.len()).map_err(|err| err.to_string())?;
        let comp_u32 = u32::try_from(payload.len()).map_err(|err| err.to_string())?;
        let uncomp_u32 = u32::try_from(data.len()).map_err(|err| err.to_string())?;
        out.extend_from_slice(&0x0403_4b50_u32.to_le_bytes());
        out.extend_from_slice(&20_u16.to_le_bytes());
        out.extend_from_slice(&0_u16.to_le_bytes());
        out.extend_from_slice(&method.to_le_bytes());
        out.extend_from_slice(&0_u32.to_le_bytes());
        out.extend_from_slice(&crc32.to_le_bytes());
        out.extend_from_slice(&comp_u32.to_le_bytes());
        out.extend_from_slice(&uncomp_u32.to_le_bytes());
        out.extend_from_slice(&name_len.to_le_bytes());
        out.extend_from_slice(&0_u16.to_le_bytes());
        out.extend_from_slice(name_bytes);
        out.extend_from_slice(&payload);
        metas.push(Meta {
            name: name_bytes,
            method,
            crc32,
            comp_size: u64::from(comp_u32),
            uncomp_size: u64::from(uncomp_u32),
            lfh_off,
        });
    }

    let cd_start = u64::try_from(out.len()).map_err(|err| err.to_string())?;
    for m in &metas {
        let name_len = u16::try_from(m.name.len()).map_err(|err| err.to_string())?;
        let mut extra = Vec::new();
        let (comp32, uncomp32, off32) = if zip64 {
            extra.extend_from_slice(&0x0001_u16.to_le_bytes());
            extra.extend_from_slice(&24_u16.to_le_bytes());
            extra.extend_from_slice(&m.uncomp_size.to_le_bytes());
            extra.extend_from_slice(&m.comp_size.to_le_bytes());
            extra.extend_from_slice(&m.lfh_off.to_le_bytes());
            (u32::MAX, u32::MAX, u32::MAX)
        } else {
            (
                u32::try_from(m.comp_size).map_err(|err| err.to_string())?,
                u32::try_from(m.uncomp_size).map_err(|err| err.to_string())?,
                u32::try_from(m.lfh_off).map_err(|err| err.to_string())?,
            )
        };
        let extra_len = u16::try_from(extra.len()).map_err(|err| err.to_string())?;
        out.extend_from_slice(&0x0201_4b50_u32.to_le_bytes());
        out.extend_from_slice(&45_u16.to_le_bytes());
        out.extend_from_slice(&45_u16.to_le_bytes());
        out.extend_from_slice(&0_u16.to_le_bytes());
        out.extend_from_slice(&m.method.to_le_bytes());
        out.extend_from_slice(&0_u32.to_le_bytes());
        out.extend_from_slice(&m.crc32.to_le_bytes());
        out.extend_from_slice(&comp32.to_le_bytes());
        out.extend_from_slice(&uncomp32.to_le_bytes());
        out.extend_from_slice(&name_len.to_le_bytes());
        out.extend_from_slice(&extra_len.to_le_bytes());
        out.extend_from_slice(&0_u16.to_le_bytes());
        out.extend_from_slice(&0_u16.to_le_bytes());
        out.extend_from_slice(&0_u16.to_le_bytes());
        out.extend_from_slice(&0_u32.to_le_bytes());
        out.extend_from_slice(&off32.to_le_bytes());
        out.extend_from_slice(m.name);
        out.extend_from_slice(&extra);
    }

    let cd_end = u64::try_from(out.len()).map_err(|err| err.to_string())?;
    let cd_size = cd_end.saturating_sub(cd_start);
    let count_u64 = u64::try_from(metas.len()).map_err(|err| err.to_string())?;
    if zip64 {
        let z64_off = cd_end;
        out.extend_from_slice(&0x0606_4b50_u32.to_le_bytes());
        out.extend_from_slice(&44_u64.to_le_bytes());
        out.extend_from_slice(&45_u16.to_le_bytes());
        out.extend_from_slice(&45_u16.to_le_bytes());
        out.extend_from_slice(&0_u32.to_le_bytes());
        out.extend_from_slice(&0_u32.to_le_bytes());
        out.extend_from_slice(&count_u64.to_le_bytes());
        out.extend_from_slice(&count_u64.to_le_bytes());
        out.extend_from_slice(&cd_size.to_le_bytes());
        out.extend_from_slice(&cd_start.to_le_bytes());
        out.extend_from_slice(&0x0706_4b50_u32.to_le_bytes());
        out.extend_from_slice(&0_u32.to_le_bytes());
        out.extend_from_slice(&z64_off.to_le_bytes());
        out.extend_from_slice(&1_u32.to_le_bytes());
        out.extend_from_slice(&0x0605_4b50_u32.to_le_bytes());
        out.extend_from_slice(&0_u32.to_le_bytes());
        out.extend_from_slice(&u16::MAX.to_le_bytes());
        out.extend_from_slice(&u16::MAX.to_le_bytes());
        out.extend_from_slice(&u32::MAX.to_le_bytes());
        out.extend_from_slice(&u32::MAX.to_le_bytes());
        out.extend_from_slice(&0_u16.to_le_bytes());
    } else {
        let count16 = u16::try_from(metas.len()).map_err(|err| err.to_string())?;
        let cd_size32 = u32::try_from(cd_size).map_err(|err| err.to_string())?;
        let cd_off32 = u32::try_from(cd_start).map_err(|err| err.to_string())?;
        out.extend_from_slice(&0x0605_4b50_u32.to_le_bytes());
        out.extend_from_slice(&0_u32.to_le_bytes());
        out.extend_from_slice(&count16.to_le_bytes());
        out.extend_from_slice(&count16.to_le_bytes());
        out.extend_from_slice(&cd_size32.to_le_bytes());
        out.extend_from_slice(&cd_off32.to_le_bytes());
        out.extend_from_slice(&0_u16.to_le_bytes());
    }
    Ok(out)
}

#[test]
fn elf_verify_accepts_16k_aligned_and_rejects_4k() {
    let ok = crate::elf::verify_elf_bytes("ok.so", &build_test_elf(0x4000, 0x4000, 0x8000));
    assert!(ok.is_valid(), "expected 16 KiB ELF to pass: {ok:?}");

    let bad_align = crate::elf::verify_elf_bytes("bad.so", &build_test_elf(0x1000, 0x1000, 0x1000));
    assert!(!bad_align.is_valid(), "expected 4 KiB ELF to fail");

    let bad_cong = crate::elf::verify_elf_bytes("cong.so", &build_test_elf(0x4000, 0x1000, 0x2000));
    assert!(!bad_cong.is_valid(), "expected incongruent ELF to fail");
}

#[test]
fn elf_verify_apk_reads_stored_and_deflated_entries() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_apk_elf_test")?;
    let apk = root.join("sample.apk");
    let ok_elf = build_test_elf(0x4000, 0x4000, 0x8000);
    let bad_elf = build_test_elf(0x1000, 0x1000, 0x1000);
    let bytes = build_test_zip(
        &[
            ("classes.dex", b"dex\n035\0", true),
            ("lib/armeabi-v7a/libignored.so", &bad_elf, false),
            ("lib/arm64-v8a/libstored.so", &ok_elf, false),
            ("lib/arm64-v8a/libdeflated.so", &ok_elf, true),
            ("lib/arm64-v8a/libbad.so", &bad_elf, false),
        ],
        false,
    )?;
    write_test_bytes(&apk, &bytes)?;

    let results = crate::elf::verify_elf_path(&apk);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(results.len(), 3, "unexpected results: {results:?}");
    assert!(
        results
            .iter()
            .any(|r| r.name == "lib/arm64-v8a/libstored.so" && r.is_valid())
    );
    assert!(
        results
            .iter()
            .any(|r| r.name == "lib/arm64-v8a/libdeflated.so" && r.is_valid())
    );
    assert!(
        results
            .iter()
            .any(|r| r.name == "lib/arm64-v8a/libbad.so" && !r.is_valid())
    );
    Ok(())
}

#[test]
fn elf_verify_apk_rejects_missing_so_and_corrupt_archives() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_apk_corrupt_test")?;

    let empty_apk = root.join("no_so.apk");
    let no_so_bytes = build_test_zip(&[("AndroidManifest.xml", b"manifest", true)], false)?;
    write_test_bytes(&empty_apk, &no_so_bytes)?;
    let no_so = crate::elf::verify_elf_path(&empty_apk);
    assert_eq!(no_so.len(), 1);
    assert_eq!(
        no_so.first().and_then(|r| r.error.as_deref()),
        Some("no lib/arm64-v8a/*.so")
    );

    let bad_zip = root.join("corrupt.zip");
    write_test_bytes(&bad_zip, b"not a zip archive at all")?;
    let corrupt = crate::elf::verify_elf_path(&bad_zip);
    assert_eq!(corrupt.len(), 1);
    assert!(
        corrupt
            .first()
            .and_then(|r| r.error.as_deref())
            .is_some_and(|e| e.starts_with("invalid APK/ZIP:"))
    );

    let bad_crc_apk = root.join("bad_crc.apk");
    let ok_elf = build_test_elf(0x4000, 0x4000, 0x8000);
    let mut bad_crc_bytes = build_test_zip(&[("lib/arm64-v8a/libcrc.so", &ok_elf, false)], false)?;
    if let Some(pos) = bad_crc_bytes
        .windows(4)
        .position(|w| w == [0x7f, b'E', b'L', b'F'])
        && let Some(byte) = bad_crc_bytes.get_mut(pos)
    {
        *byte ^= 0xff;
    }
    write_test_bytes(&bad_crc_apk, &bad_crc_bytes)?;
    let crc_res = crate::elf::verify_elf_path(&bad_crc_apk);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(crc_res.len(), 1);
    assert!(
        crc_res
            .first()
            .and_then(|r| r.error.as_deref())
            .is_some_and(|e| e.starts_with("failed to decompress entry:"))
    );
    Ok(())
}

#[test]
fn elf_verify_apk_supports_zip64_headers() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_apk_zip64_test")?;
    let apk = root.join("zip64.apk");
    let ok_elf = build_test_elf(0x4000, 0x4000, 0x8000);
    let bytes = build_test_zip(&[("lib/arm64-v8a/libzip64.so", &ok_elf, true)], true)?;
    write_test_bytes(&apk, &bytes)?;

    let results = crate::elf::verify_elf_path(&apk);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(results.len(), 1, "unexpected ZIP64 results: {results:?}");
    assert!(
        results
            .first()
            .is_some_and(|r| r.name == "lib/arm64-v8a/libzip64.so" && r.is_valid())
    );
    Ok(())
}

#[test]
fn version_parse_and_bump() -> Result<(), String> {
    let v = crate::version::parse_app_version(
        "[workspace.package]\nversion = \"2.1.0\"\n",
        "name: bistre_app\nversion: 2.1.0+42\n",
    )?;
    assert_eq!(v.to_string(), "2.1.0+42");
    assert_eq!(v.bumped("patch")?.to_string(), "2.1.1+43");
    assert_eq!(v.bumped("minor")?.to_string(), "2.2.0+43");
    assert_eq!(v.bumped("major")?.to_string(), "3.0.0+43");
    Ok(())
}

#[test]
fn i18n_helpers_parse_placeholders_and_dart_idents() {
    assert_eq!(
        crate::i18n::key_to_dart_ident("app.size.bytes"),
        "appSizeBytes"
    );
    assert!(crate::i18n::has_balanced_icu_braces(
        "{count, plural, one {# item} other {# items}}"
    ));
    assert!(!crate::i18n::has_balanced_icu_braces("Broken {brace"));
    let ph = crate::i18n::extract_icu_placeholders(
        "{count, plural, one {{name} item} other {{name} items}}",
    );
    assert!(ph.contains("count") && ph.contains("name") && ph.len() == 2);
}

#[test]
fn i18n_unused_key_checks_direct_dynamic_and_dead_keys() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_i18n_unused_test")?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/lib/demo.dart"),
        "final a = L10nKey.appTitle;\nfinal b = 'chat.literal_key';\n",
    )?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/lib/l10n/l10n_keys.g.dart"),
        "enum L10nKey { deadOnlyInGenerated('dead.only_in_generated') }\n",
    )?;
    crate::io_util::write_string(
        &root.join("crates/bistre-protocol/src/lib.rs"),
        concat!(
            "#[cfg(test)]\nmod tests;\n",
            "const PROD_KEY: &str = \"diag.ok\";\n",
            "#[cfg(test)]\nmod inline_tests {\n",
            "    const TEST_ONLY: &str = \"dead.only_in_rust_test\";\n",
            "}\n",
        ),
    )?;

    let en_keys: std::collections::BTreeSet<&str> = [
        "app.title",
        "chat.literal_key",
        "diag.ok",
        "dyn.prefix.item",
        "dead.only_in_generated",
        "dead.only_in_rust_test",
        "dead.unreferenced",
    ]
    .into_iter()
    .collect();

    let mut findings = Vec::new();
    crate::i18n::check_unused_keys_with_prefixes(
        &root,
        &en_keys,
        &[("dyn.prefix.", "apps/bistre_app/lib/demo.dart")],
        &mut findings,
    );
    let _cleanup = std::fs::remove_dir_all(&root);

    let rules: Vec<&str> = findings.iter().map(|f| f.rule.as_str()).collect();
    assert_eq!(
        rules,
        vec!["i18n-unused-key", "i18n-unused-key", "i18n-unused-key"]
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("`dead.only_in_generated`"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("`dead.only_in_rust_test`"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("`dead.unreferenced`"))
    );
    assert!(!findings.iter().any(|f| f.message.contains("`app.title`")));
    assert!(
        !findings
            .iter()
            .any(|f| f.message.contains("`chat.literal_key`"))
    );
    assert!(!findings.iter().any(|f| f.message.contains("`diag.ok`")));
    assert!(
        !findings
            .iter()
            .any(|f| f.message.contains("`dyn.prefix.item`"))
    );
    Ok(())
}

#[test]
fn i18n_callsite_placeholders_catches_mismatches_and_allows_valid_calls() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_i18n_callsite_test")?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/lib/sample.dart"),
        concat!(
            "void demo(dynamic l10n, dynamic tr, int shown, int? attempt) {\n",
            "  // Valid calls\n",
            "  l10n.t(L10nKey.appTitle);\n",
            "  l10n.t(L10nKey.settingsDefaultModelsAutoCompactValue, {'percent': shown});\n",
            "  l10n.t(\n",
            "    L10nKey.composerPromptsBodyHint,\n",
            "    const {\n",
            "      'topic': 'code',\n",
            "      'style': 'brief',\n",
            "    },\n",
            "  );\n",
            "  tr(\n",
            "    attempt == null ? L10nKey.chatBackoffNotice : L10nKey.chatBackoffNoticeAttempt,\n",
            "    {'duration': '2s', 'attempt': ?attempt},\n",
            "  );\n",
            "  helper('x', L10nKey.toastImageTooLarge, const {'maxMb': 10});\n",
            "  showToast(\n",
            "    L10nKey.toastProviderConnectionOk,\n",
            "    args: <String, Object?>{'durationMs': 42, 'count': 3},\n",
            "  );\n",
            "  // Mismatches\n",
            "  l10n.t(L10nKey.settingsDefaultModelsAutoCompactValue, {'pct': shown});\n",
            "  l10n.t(L10nKey.settingsDefaultModelsAutoCompactValue);\n",
            "  l10n.t(L10nKey.composerPromptsBodyHint, {'topic': 'code'});\n",
            "  l10n.t(L10nKey.settingsDefaultModelsAutoCompactValue, {'percent': shown, 'extra': 1});\n",
            "  l10n.t(L10nKey.appTitle, const {'unused': 1});\n",
            "  l10n.t(L10nKey.appTitle, const {});\n",
            "  helper('y', L10nKey.toastImageTooLarge, {'wrongKey': 10});\n",
            "}\n",
        ),
    )?;

    let ph = |items: &[&str]| -> std::collections::BTreeSet<String> {
        items.iter().map(|s| (*s).to_owned()).collect()
    };
    let mut en_placeholders = BTreeMap::new();
    en_placeholders.insert("app.title", ph(&[]));
    en_placeholders.insert(
        "settings.default_models.auto_compact_value",
        ph(&["percent"]),
    );
    en_placeholders.insert("composer.prompts.body_hint", ph(&["topic", "style"]));
    en_placeholders.insert("chat.backoff.notice", ph(&["duration"]));
    en_placeholders.insert("chat.backoff.notice_attempt", ph(&["duration", "attempt"]));
    en_placeholders.insert("toast.image_too_large", ph(&["maxMb"]));
    en_placeholders.insert("toast.provider.connection_ok", ph(&["duration", "count"]));

    let mut findings = Vec::new();
    crate::i18n::check_callsite_placeholders(&root, &en_placeholders, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        findings
            .iter()
            .all(|f| f.rule == "i18n-callsite-placeholders")
    );
    // Line 22: misspelled 'pct' vs 'percent' (missing + unknown)
    assert!(
        findings
            .iter()
            .any(|f| f.line == 22 && f.message.contains("missing placeholder(s) [\"percent\"]"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.line == 22 && f.message.contains("unknown/extra placeholder(s) [\"pct\"]"))
    );
    // Line 23: omitted placeholder map
    assert!(
        findings
            .iter()
            .any(|f| f.line == 23 && f.message.contains("omits required placeholder(s)"))
    );
    // Line 24: partial map missing 'style'
    assert!(
        findings
            .iter()
            .any(|f| f.line == 24 && f.message.contains("missing placeholder(s) [\"style\"]"))
    );
    // Line 25: extra placeholder 'extra'
    assert!(findings.iter().any(|f| {
        f.line == 25
            && f.message
                .contains("unknown/extra placeholder(s) [\"extra\"]")
    }));
    // Lines 26-27: zero-placeholder key with map
    assert!(
        findings
            .iter()
            .any(|f| f.line == 26 && f.message.contains("zero-placeholder key"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.line == 27 && f.message.contains("zero-placeholder key"))
    );
    // Line 28: helper call with wrong placeholder key
    assert!(
        findings
            .iter()
            .any(|f| f.line == 28 && f.message.contains("missing placeholder(s) [\"maxMb\"]"))
    );
    assert!(findings.iter().any(|f| {
        f.line == 28
            && f.message
                .contains("unknown/extra placeholder(s) [\"wrongKey\"]")
    }));
    // Zero false positives on valid lines 1..=20
    assert!(findings.iter().all(|f| f.line >= 22));
    Ok(())
}

#[test]
fn doc_links_catches_broken_and_allows_valid_external_anchor_and_fenced() -> Result<(), String> {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/bistre-doc-links-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ));
    std::fs::create_dir_all(root.join("docs/sub")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("EXISTING.md"), "# Exists\n")?;
    crate::io_util::write_string(
        &root.join("README.md"),
        concat!(
            "[ok](EXISTING.md)\n",
            "[frag](EXISTING.md#section)\n",
            "[query](EXISTING.md?raw=1)\n",
            "[dir](docs/sub/)\n",
            "[ext1](https://example.com/a)\n",
            "[ext2](http://example.com/b)\n",
            "[mail](mailto:test@example.com)\n",
            "[anchor](#local-heading)\n",
            "```md\n",
            "[ignored-in-fence](MISSING_FENCED.md)\n",
            "```\n",
            "[broken](MISSING_ROOT.md)\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("docs/GUIDE.md"),
        "[parent](../EXISTING.md)\n[missing-doc](NO_SUCH.md#top)\n",
    )?;

    let mut findings = Vec::new();
    crate::text_checks::check_doc_links(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 2, "expected 2 findings, got: {findings:?}");
    assert!(
        findings
            .iter()
            .any(|f| f.file == "README.md" && f.line == 12 && f.rule == "doc-link"),
        "expected broken link finding in README.md:12, got: {findings:?}"
    );
    assert!(
        findings
            .iter()
            .any(|f| f.file == "docs/GUIDE.md" && f.line == 2 && f.rule == "doc-link"),
        "expected broken link finding in docs/GUIDE.md:2, got: {findings:?}"
    );
    Ok(())
}

#[test]
fn doc_links_checks_html_src_and_href_relative_paths() -> Result<(), String> {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/bistre-doc-html-links-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ));
    std::fs::create_dir_all(root.join("assets")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("assets/logo.png"), "png")?;
    crate::io_util::write_string(&root.join("LICENSE"), "MIT\n")?;
    crate::io_util::write_string(
        &root.join("README.md"),
        concat!(
            "<img src=\"assets/logo.png\" alt=\"ok\" />\n",
            "<a href=\"LICENSE\"><img src=\"https://example.com/badge.svg\" /></a>\n",
            "<a href='LICENSE#top'>single</a> <a href=\"http://example.com\">http</a>\n",
            "<a href=\"mailto:a@b.com\">mail</a> <a href=\"#anchor\">anchor</a>\n",
            "`<img src=\"assets/ignored-inline-code.png\" />`\n",
            "```html\n",
            "<img src=\"assets/ignored-fenced.png\" />\n",
            "<a href=\"MISSING_FENCED.md\">skip</a>\n",
            "```\n",
            "<img src=\"assets/missing.png\" alt=\"broken\" />\n",
            "<a href=\"MISSING_DOC.md#sec\">broken</a>\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::text_checks::check_doc_links(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 2, "expected 2 findings, got: {findings:?}");
    assert!(
        findings.iter().any(|f| {
            f.file == "README.md"
                && f.line == 10
                && f.rule == "doc-link"
                && f.message.contains("assets/missing.png")
        }),
        "expected broken img src finding in README.md:10, got: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == "README.md"
                && f.line == 11
                && f.rule == "doc-link"
                && f.message.contains("MISSING_DOC.md#sec")
        }),
        "expected broken a href finding in README.md:11, got: {findings:?}"
    );
    Ok(())
}

#[test]
fn perf_parses_probe_kv_and_median() {
    use crate::perf::{median_u64, parse_probe_kv};

    let kv =
        parse_probe_kv("[BISTRE_PERF] first_frame_ms=285 rss_bytes=88080384\nchat_ready_ms=340\n");
    assert_eq!(kv.get("first_frame_ms").map(String::as_str), Some("285"));
    assert_eq!(kv.get("rss_bytes").map(String::as_str), Some("88080384"));
    assert_eq!(kv.get("chat_ready_ms").map(String::as_str), Some("340"));

    assert_eq!(median_u64(&[]), None);
    assert_eq!(median_u64(&[42]), Some(42));
    assert_eq!(median_u64(&[510, 290, 340]), Some(340));
    assert_eq!(median_u64(&[100, 400, 200, 300]), Some(250));
}

#[test]
fn perf_parses_linux_proc_status_and_windows_cim_json() {
    use crate::perf::{parse_linux_proc_status, parse_windows_cim_memory_json};

    let status = "\
Name:\tbistre_app
VmRSS:\t   92160 kB
RssAnon:\t   40960 kB
RssFile:\t   49152 kB
RssShmem:\t   2048 kB
Threads:\t18
";
    let linux_mem = parse_linux_proc_status(status);
    assert!(linux_mem.is_some());
    if let Some(m) = linux_mem {
        assert_eq!(m.working_set_bytes, 92_160 * 1024);
        assert_eq!(m.private_bytes, Some(40_960 * 1024));
        assert_eq!(m.rss_anon_bytes, Some(40_960 * 1024));
        assert_eq!(m.rss_file_bytes, Some(49_152 * 1024));
        assert_eq!(m.rss_shmem_bytes, Some(2_048 * 1024));
        assert_eq!(m.thread_count, Some(18));
    }

    let win_json = r#"{"WorkingSetSize":73400320,"PrivatePageCount":31457280,"ThreadCount":14}"#;
    let win_mem = parse_windows_cim_memory_json(win_json);
    assert!(win_mem.is_some());
    if let Some(m) = win_mem {
        assert_eq!(m.working_set_bytes, 73_400_320);
        assert_eq!(m.private_bytes, Some(31_457_280));
        assert_eq!(m.thread_count, Some(14));
    }
}

#[test]
fn perf_evaluates_thresholds_and_vm_service_memory() -> Result<(), String> {
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::thread;

    use crate::perf::{
        DART_VM_IDLE_HEAP_BUDGET_MIB, DART_VM_IDLE_HEAP_HARD_FAIL_MIB, MetricStatus,
        evaluate_metric, parse_vm_service_uri, query_dart_vm_memory,
    };

    let ok = evaluate_metric(
        "dart_vm_idle_heap_mib",
        "profile",
        30,
        "MiB",
        Some(DART_VM_IDLE_HEAP_BUDGET_MIB),
        Some(DART_VM_IDLE_HEAP_HARD_FAIL_MIB),
    );
    assert_eq!(ok.status, MetricStatus::Ok);

    let over = evaluate_metric(
        "dart_vm_idle_heap_mib",
        "profile",
        31,
        "MiB",
        Some(DART_VM_IDLE_HEAP_BUDGET_MIB),
        Some(DART_VM_IDLE_HEAP_HARD_FAIL_MIB),
    );
    assert_eq!(over.status, MetricStatus::Over);

    let fail = evaluate_metric(
        "dart_vm_idle_heap_mib",
        "profile",
        41,
        "MiB",
        Some(DART_VM_IDLE_HEAP_BUDGET_MIB),
        Some(DART_VM_IDLE_HEAP_HARD_FAIL_MIB),
    );
    assert_eq!(fail.status, MetricStatus::Fail);

    let line = "The Dart VM service is listening on http://127.0.0.1:41234/abc123=/";
    assert_eq!(
        parse_vm_service_uri(line).as_deref(),
        Some("http://127.0.0.1:41234/abc123=/")
    );

    // Local mock RFC 6455 WebSocket server verifying getVM + getMemoryUsage round-trip.
    let listener = TcpListener::bind("127.0.0.1:0").map_err(|e| e.to_string())?;
    let port = listener.local_addr().map_err(|e| e.to_string())?.port();
    let server = thread::spawn(move || -> Result<(), String> {
        let (mut sock, _) = listener.accept().map_err(|e| e.to_string())?;
        let mut req = Vec::new();
        let mut b = [0_u8; 1];
        while !req.ends_with(b"\r\n\r\n") {
            sock.read_exact(&mut b).map_err(|e| e.to_string())?;
            req.push(b[0]);
        }
        sock.write_all(
            b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
        )
        .map_err(|e| e.to_string())?;

        // Read masked client frame and reply with unmasked server text frame.
        let read_client_frame = |s: &mut std::net::TcpStream| -> Result<String, String> {
            let mut hdr = [0_u8; 2];
            s.read_exact(&mut hdr).map_err(|e| e.to_string())?;
            let len_code = hdr[1] & 0x7f;
            let len: usize = if len_code < 126 {
                usize::from(len_code)
            } else {
                let mut ext = [0_u8; 2];
                s.read_exact(&mut ext).map_err(|e| e.to_string())?;
                usize::from(u16::from_be_bytes(ext))
            };
            let mut mask = [0_u8; 4];
            s.read_exact(&mut mask).map_err(|e| e.to_string())?;
            let mut buf = vec![0_u8; len];
            s.read_exact(&mut buf).map_err(|e| e.to_string())?;
            for (i, byte) in buf.iter_mut().enumerate() {
                if let Some(&m) = mask.get(i % 4) {
                    *byte ^= m;
                }
            }
            String::from_utf8(buf).map_err(|e| e.to_string())
        };
        let send_server_frame = |s: &mut std::net::TcpStream, body: &str| -> Result<(), String> {
            let bytes = body.as_bytes();
            let mut frame = Vec::with_capacity(bytes.len() + 4);
            frame.push(0x81);
            if bytes.len() < 126 {
                frame.push(u8::try_from(bytes.len()).map_err(|e| e.to_string())?);
            } else {
                frame.push(126);
                let l16 = u16::try_from(bytes.len()).map_err(|e| e.to_string())?;
                frame.extend_from_slice(&l16.to_be_bytes());
            }
            frame.extend_from_slice(bytes);
            s.write_all(&frame).map_err(|e| e.to_string())
        };

        let first = read_client_frame(&mut sock)?;
        assert!(first.contains("getVM"), "unexpected first rpc: {first}");
        send_server_frame(
            &mut sock,
            r#"{"jsonrpc":"2.0","id":"1","result":{"isolates":[{"id":"isolates/1","name":"main"}]}}"#,
        )?;
        let second = read_client_frame(&mut sock)?;
        assert!(
            second.contains("getMemoryUsage") && second.contains("isolates/1"),
            "unexpected second rpc: {second}"
        );
        send_server_frame(
            &mut sock,
            r#"{"jsonrpc":"2.0","id":"2","result":{"heapUsage":12582912,"heapCapacity":20971520,"externalUsage":5242880}}"#,
        )?;
        Ok(())
    });

    let uri = format!("http://127.0.0.1:{port}/tok=/");
    let mem = query_dart_vm_memory(&uri)?;
    let _ = server.join();
    assert_eq!(mem.heap_usage_bytes, 12_582_912);
    assert_eq!(mem.heap_capacity_bytes, 20_971_520);
    assert_eq!(mem.external_usage_bytes, 5_242_880);
    assert_eq!(mem.owned_bytes(), 26_214_400);
    Ok(())
}

#[test]
fn size_check_enforces_budgets_and_fails_on_oversized_artifacts() -> Result<(), String> {
    use crate::size_check::{
        DESKTOP_APP_SO_BUDGET_BYTES, DESKTOP_APP_SO_HARD_FAIL_BYTES, DESKTOP_DAEMON_BUDGET_BYTES,
        DESKTOP_DAEMON_HARD_FAIL_BYTES, DESKTOP_FFI_BUDGET_BYTES, DESKTOP_FFI_HARD_FAIL_BYTES,
        SizeStatus, TargetPlatform, desktop_budgets, evaluate_size, run_size_check,
    };

    assert_eq!(DESKTOP_DAEMON_BUDGET_BYTES, 6_144 * 1024);
    assert_eq!(DESKTOP_DAEMON_HARD_FAIL_BYTES, 6_656 * 1024);
    assert_eq!(DESKTOP_FFI_BUDGET_BYTES, 2_048 * 1024);
    assert_eq!(DESKTOP_FFI_HARD_FAIL_BYTES, 2_560 * 1024);
    assert_eq!(DESKTOP_APP_SO_BUDGET_BYTES, 8_192 * 1024);
    assert_eq!(DESKTOP_APP_SO_HARD_FAIL_BYTES, 8_704 * 1024);

    let linux_budgets = desktop_budgets(TargetPlatform::Linux);
    let daemon_budget = linux_budgets
        .first()
        .ok_or_else(|| "missing daemon budget".to_owned())?;
    assert_eq!(
        evaluate_size(daemon_budget, DESKTOP_DAEMON_BUDGET_BYTES).status,
        SizeStatus::Ok
    );
    assert_eq!(
        evaluate_size(daemon_budget, DESKTOP_DAEMON_BUDGET_BYTES + 1).status,
        SizeStatus::Over
    );
    assert_eq!(
        evaluate_size(daemon_budget, DESKTOP_DAEMON_HARD_FAIL_BYTES + 1).status,
        SizeStatus::Fail
    );

    let root = crate::io_util::create_scratch_dir("bistre_tool_size_test")?;
    crate::io_util::write_string(&root.join("target/release/bistre-daemon"), "ok-daemon")?;
    crate::io_util::write_string(&root.join("target/release/libbistre_ffi.so"), "ok-ffi")?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/build/linux/x64/release/bundle/lib/libapp.so"),
        "ok-app-so",
    )?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/build/linux/x64/release/bundle/bistre_app"),
        "ok-bundle",
    )?;
    let report = run_size_check(&root, TargetPlatform::Linux)?;
    let _ = std::fs::remove_dir_all(&root);
    assert_eq!(report.failures, 0);
    assert_eq!(report.measurements.len(), 4);
    assert!(
        report
            .measurements
            .iter()
            .all(|m| m.status == SizeStatus::Ok && m.top_files.is_empty())
    );
    Ok(())
}

#[test]
fn size_check_formats_top_files_breakdown_on_bundle_failure() -> Result<(), String> {
    use crate::size_check::{
        DESKTOP_BUNDLE_BUDGET_BYTES, DESKTOP_BUNDLE_HARD_FAIL_BYTES, FileSizeEntry,
        SizeMeasurement, SizeReport, SizeStatus, TargetPlatform, format_size_report,
        top_directory_files,
    };

    assert_eq!(DESKTOP_BUNDLE_BUDGET_BYTES, 33 * 1024 * 1024);
    assert_eq!(DESKTOP_BUNDLE_HARD_FAIL_BYTES, 38 * 1024 * 1024);

    let root = crate::io_util::create_scratch_dir("bistre_tool_top_files_test")?;
    crate::io_util::write_string(&root.join("data/app.so"), &"a".repeat(4096))?;
    crate::io_util::write_string(&root.join("flutter_windows.dll"), &"b".repeat(8192))?;
    crate::io_util::write_string(&root.join("bistre_app.exe"), &"c".repeat(1024))?;
    crate::io_util::write_string(&root.join("data/tiny.txt"), "x")?;
    let top = top_directory_files(&root, 2)?;
    let _ = std::fs::remove_dir_all(&root);

    assert_eq!(
        top,
        vec![
            FileSizeEntry {
                path: "flutter_windows.dll".to_owned(),
                bytes: 8192,
            },
            FileSizeEntry {
                path: "data/app.so".to_owned(),
                bytes: 4096,
            },
        ]
    );

    let report = SizeReport {
        platform: TargetPlatform::Windows,
        measurements: vec![SizeMeasurement {
            name: "release_bundle_windows".to_owned(),
            path: "apps/bistre_app/build/windows/x64/runner/Release".to_owned(),
            bytes: DESKTOP_BUNDLE_HARD_FAIL_BYTES + 1024,
            budget_bytes: DESKTOP_BUNDLE_BUDGET_BYTES,
            hard_fail_bytes: DESKTOP_BUNDLE_HARD_FAIL_BYTES,
            status: SizeStatus::Fail,
            top_files: top,
        }],
        failures: 1,
    };
    let formatted = format_size_report(&report);
    assert!(formatted.contains("top 2 files in apps/bistre_app/build/windows/x64/runner/Release:"));
    assert!(formatted.contains("flutter_windows.dll"));
    assert!(formatted.contains("data/app.so"));
    assert!(formatted.contains("size-check: FAIL (1 budget violation(s))"));
    Ok(())
}

#[test]
fn size_check_emits_top_files_on_over_budget_and_omits_on_ok() -> Result<(), String> {
    use crate::size_check::{
        DESKTOP_BUNDLE_BUDGET_BYTES, FileSizeEntry, SizeStatus, TargetPlatform, format_size_report,
        run_size_check,
    };

    let root = crate::io_util::create_scratch_dir("bistre_tool_over_budget_test")?;
    crate::io_util::write_string(&root.join("target/release/bistre-daemon"), "ok-daemon")?;
    crate::io_util::write_string(&root.join("target/release/libbistre_ffi.so"), "ok-ffi")?;

    let bundle_dir = root.join("apps/bistre_app/build/linux/x64/release/bundle");
    let libapp_path = bundle_dir.join("lib/libapp.so");
    crate::io_util::write_string(&libapp_path, "ok-app-so")?;
    let engine_path = bundle_dir.join("lib/libflutter_linux_gtk.so");
    crate::io_util::write_string(&engine_path, "")?;
    std::fs::OpenOptions::new()
        .write(true)
        .open(&engine_path)
        .and_then(|file| file.set_len(DESKTOP_BUNDLE_BUDGET_BYTES))
        .map_err(|err| format!("failed to size libflutter_linux_gtk.so: {err}"))?;
    let runner_path = bundle_dir.join("bistre_app");
    crate::io_util::write_string(&runner_path, "")?;
    std::fs::OpenOptions::new()
        .write(true)
        .open(&runner_path)
        .and_then(|file| file.set_len(4096))
        .map_err(|err| format!("failed to size bistre_app: {err}"))?;

    let over_report = run_size_check(&root, TargetPlatform::Linux)?;
    let bundle = over_report
        .measurements
        .iter()
        .find(|m| m.name == "release_bundle_linux")
        .ok_or_else(|| "missing release_bundle_linux measurement".to_owned())?;
    assert_eq!(over_report.failures, 0);
    assert_eq!(bundle.status, SizeStatus::Over);
    assert_eq!(
        bundle.top_files,
        vec![
            FileSizeEntry {
                path: "lib/libflutter_linux_gtk.so".to_owned(),
                bytes: DESKTOP_BUNDLE_BUDGET_BYTES,
            },
            FileSizeEntry {
                path: "bistre_app".to_owned(),
                bytes: 4096,
            },
            FileSizeEntry {
                path: "lib/libapp.so".to_owned(),
                bytes: 9,
            },
        ]
    );
    let over_formatted = format_size_report(&over_report);
    assert!(over_formatted.contains("OVER release_bundle_linux"));
    assert!(
        over_formatted.contains("top 3 files in apps/bistre_app/build/linux/x64/release/bundle:")
    );
    assert!(over_formatted.contains("lib/libflutter_linux_gtk.so"));
    assert!(over_formatted.contains("bistre_app"));
    assert!(over_formatted.contains("size-check: PASS"));

    std::fs::OpenOptions::new()
        .write(true)
        .open(&engine_path)
        .and_then(|file| file.set_len(1024))
        .map_err(|err| format!("failed to shrink libflutter_linux_gtk.so: {err}"))?;
    let ok_report = run_size_check(&root, TargetPlatform::Linux)?;
    std::fs::remove_dir_all(&root).map_err(|err| format!("failed to clean scratch dir: {err}"))?;

    let ok_bundle = ok_report
        .measurements
        .iter()
        .find(|m| m.name == "release_bundle_linux")
        .ok_or_else(|| "missing release_bundle_linux measurement".to_owned())?;
    assert_eq!(ok_bundle.status, SizeStatus::Ok);
    assert_eq!(ok_bundle.top_files, Vec::<FileSizeEntry>::new());
    let ok_formatted = format_size_report(&ok_report);
    assert!(!ok_formatted.contains("top "));
    assert!(ok_formatted.contains("size-check: PASS"));
    Ok(())
}

#[test]
fn rejects_pretty_json_in_production_crates_and_allows_tests() {
    let mut findings = Vec::new();
    let bad_prod = "fn encode(v: &u32) -> String {\n    serde_json::to_string_pretty(v).unwrap_or_default()\n}\n";
    crate::text_checks::scan_text_file("crates/bistre-core/src/sample.rs", bad_prod, &mut findings);
    assert!(
        findings.iter().any(|f| f.rule == "no-pretty-json"),
        "expected no-pretty-json finding in production crate source"
    );

    let mut test_findings = Vec::new();
    let in_cfg_test = "fn ok() {}\n#[cfg(test)]\nmod tests {\n    fn t() { let _ = serde_json::to_vec_pretty(&1); }\n}\n";
    crate::text_checks::scan_text_file(
        "crates/bistre-core/src/sample.rs",
        in_cfg_test,
        &mut test_findings,
    );
    assert!(
        test_findings.iter().all(|f| f.rule != "no-pretty-json"),
        "expected #[cfg(test)] block to be allowed"
    );
}

#[test]
fn rejects_literal_choice_outside_language_autonyms() {
    let bad_extra = r#"
fn default_models_section() {
    let _c = literal_choice("adaptive", "Adaptive");
}
"#;
    let findings_extra = lint_one(
        "crates/bistre-protocol/src/settings_ui/project_extra.rs",
        bad_extra,
    );
    assert!(
        findings_extra
            .iter()
            .any(|f| f.rule == "rust-literal-choice-outside-language"),
        "expected rust-literal-choice-outside-language in project_extra.rs, got: {findings_extra:?}"
    );

    let bad_other_fn = r#"
fn other_section() {
    let _c = literal_choice("low", "Low");
}
"#;
    let findings_other = lint_one(
        "crates/bistre-protocol/src/settings_ui/project.rs",
        bad_other_fn,
    );
    assert!(
        findings_other
            .iter()
            .any(|f| f.rule == "rust-literal-choice-outside-language"),
        "expected rust-literal-choice-outside-language in other_section, got: {findings_other:?}"
    );

    let good_lang = r#"
pub(super) fn literal_choice(value: &str, literal: &str) -> (&str, &str) {
    (value, literal)
}

fn general_language_section() {
    let _en = literal_choice("en", "English");
    let _vi = literal_choice("vi", "Tiếng Việt");
    let _ar = literal_choice("ar", "العربية");
}
"#;
    let findings_good = lint_one(
        "crates/bistre-protocol/src/settings_ui/project.rs",
        good_lang,
    );
    assert!(
        findings_good.is_empty(),
        "expected language autonyms to be allowed, got: {findings_good:?}"
    );
}

#[test]
fn doc_links_checks_agents_md_and_changelog_md() -> Result<(), String> {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/bistre-agents-links-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ));
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("docs/OK.md"), "# Ok\n")?;
    crate::io_util::write_string(&root.join("justfile"), "check:\n    echo ok\n")?;
    crate::io_util::write_string(
        &root.join("AGENTS.md"),
        "[ok](docs/OK.md)\n[broken](docs/GONE.md)\n",
    )?;
    crate::io_util::write_string(
        &root.join("CHANGELOG.md"),
        "[ok](docs/OK.md)\n[broken](docs/specs/00-architecture.md)\nHistorical `just removed-recipe` and `tools/bistre_guard/**`.\n",
    )?;

    let mut link_findings = Vec::new();
    crate::doc_checks::check_doc_links(&root, &mut link_findings);
    let mut ref_findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut ref_findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(
        link_findings.len(),
        2,
        "expected 2 findings, got: {link_findings:?}"
    );
    assert!(
        link_findings.iter().any(|f| {
            f.file == "AGENTS.md"
                && f.line == 2
                && f.rule == "doc-link"
                && f.message.contains("docs/GONE.md")
        }),
        "expected broken link finding in AGENTS.md:2, got: {link_findings:?}"
    );
    assert!(
        link_findings.iter().any(|f| {
            f.file == "CHANGELOG.md"
                && f.line == 2
                && f.rule == "doc-link"
                && f.message.contains("docs/specs/00-architecture.md")
        }),
        "expected broken link finding in CHANGELOG.md:2, got: {link_findings:?}"
    );
    assert!(
        ref_findings.is_empty(),
        "expected CHANGELOG.md historical refs to be skipped by check_doc_refs, got: {ref_findings:?}"
    );
    Ok(())
}

#[test]
fn doc_refs_catches_stale_just_recipes_and_allows_valid_ones() -> Result<(), String> {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/bistre-doc-just-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ));
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(
        &root.join("justfile"),
        concat!(
            "set shell := [\"bash\", \"-c\"]\n",
            "alias c := check\n",
            "check:\n",
            "    echo ok\n",
            "bump part:\n",
            "    echo {{part}}\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("AGENTS.md"),
        concat!(
            "Run `just check`, `just c`, `just bump minor`, `just --list`, `just <recipe>`.\n",
            "Install with `cargo install just`.\n",
            "Stale inline: `just codegen-frb` and `just policy-verify`.\n",
            "```bash\n",
            "# just ignored-comment\n",
            "just check\n",
            "just dead-code --strict\n",
            "```\n",
            "```text\n",
            "just ignored-in-text-fence\n",
            "```\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 3, "expected 3 findings, got: {findings:?}");
    assert!(
        findings.iter().any(|f| {
            f.file == "AGENTS.md"
                && f.line == 3
                && f.rule == "doc-just-recipe"
                && f.message.contains("codegen-frb")
        }),
        "expected codegen-frb finding, got: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == "AGENTS.md"
                && f.line == 3
                && f.rule == "doc-just-recipe"
                && f.message.contains("policy-verify")
        }),
        "expected policy-verify finding, got: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == "AGENTS.md"
                && f.line == 7
                && f.rule == "doc-just-recipe"
                && f.message.contains("dead-code")
        }),
        "expected dead-code finding in bash fence, got: {findings:?}"
    );
    Ok(())
}

#[test]
fn doc_refs_catches_deleted_repo_paths_and_handles_globs() -> Result<(), String> {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/bistre-doc-paths-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ));
    std::fs::create_dir_all(root.join("tools/bistre-tool")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/plan")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join("l10n/catalog")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("docs/GUIDE.md"), "# Guide\n")?;
    crate::io_util::write_string(
        &root.join("AGENTS.md"),
        concat!(
            "Valid: `tools/bistre-tool`, `.agents/skills/*/SKILL.md`, `l10n/catalog/<bcp47>.bistre-l10n.json`, `apps/bistre_app/build/`.\n",
            "Stale globs: `tools/bistre_guard/**` and `.guard/**`.\n",
            "Stale script: `python3 .github/scripts/mutants_manifest.py validate`.\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 3, "expected 3 findings, got: {findings:?}");
    assert!(
        findings.iter().any(|f| {
            f.file == "AGENTS.md"
                && f.line == 2
                && f.rule == "doc-path"
                && f.message.contains("tools/bistre_guard/**")
        }),
        "expected tools/bistre_guard/** finding, got: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == "AGENTS.md"
                && f.line == 2
                && f.rule == "doc-path"
                && f.message.contains(".guard/**")
        }),
        "expected .guard/** finding, got: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == "AGENTS.md"
                && f.line == 3
                && f.rule == "doc-path"
                && f.message.contains(".github/scripts/mutants_manifest.py")
        }),
        "expected mutants_manifest.py finding, got: {findings:?}"
    );
    Ok(())
}

#[test]
fn flutter_test_shards_accepts_registered_and_excluded_files_and_catches_unregistered()
-> Result<(), String> {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/bistre-flutter-shards-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ));
    let test_root = root.join("apps/bistre_app/test");

    crate::io_util::write_string(
        &test_root.join("shards/shard_1_test.dart"),
        concat!(
            "import '../chat/registered_test.dart' as chat_registered_test;\n",
            "import '../nested/bar_foo_test.dart' as nested_bar_foo_test;\n",
            "const shard1Suites = [\n",
            "  ShardSuite('chat/registered_test.dart', chat_registered_test.main),\n",
            "  ShardSuite('nested/bar_foo_test.dart', nested_bar_foo_test.main),\n",
            "];\n",
        ),
    )?;
    crate::io_util::write_string(
        &test_root.join("chat/registered_test.dart"),
        "void main() {}\n",
    )?;
    crate::io_util::write_string(
        &test_root.join("nested/bar_foo_test.dart"),
        "void main() {}\n",
    )?;
    // Excluded suites should never trigger findings.
    crate::io_util::write_string(&test_root.join("gallery_test.dart"), "void main() {}\n")?;
    crate::io_util::write_string(
        &test_root.join("ffi_roundtrip_test.dart"),
        "void main() {}\n",
    )?;
    // Unregistered suites (including one whose name is a suffix of a registered suite) must fail.
    crate::io_util::write_string(
        &test_root.join("chat/unregistered_test.dart"),
        "void main() {}\n",
    )?;
    crate::io_util::write_string(&test_root.join("foo_test.dart"), "void main() {}\n")?;

    let mut findings = Vec::new();
    crate::check_flutter_test_shards(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 2, "expected 2 findings, got: {findings:?}");
    assert!(
        findings.iter().any(|f| {
            f.file == "apps/bistre_app/test/chat/unregistered_test.dart"
                && f.rule == "flutter-test-shard-registration"
                && f.fix_hint.contains("apps/bistre_app/test/shards/")
        }),
        "expected unregistered chat test finding, got: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == "apps/bistre_app/test/foo_test.dart"
                && f.rule == "flutter-test-shard-registration"
        }),
        "expected foo_test.dart not to match bar_foo_test.dart, got: {findings:?}"
    );
    Ok(())
}

#[test]
fn flutter_test_shards_normalizes_windows_separators() {
    let shards = vec![
        "import '../chat/registered_test.dart' as s01;\nShardSuite('chat/registered_test.dart', s01.main);\n"
            .to_owned(),
    ];
    assert!(crate::is_registered_in_shards(
        r"chat\registered_test.dart",
        &shards
    ));
    assert!(!crate::is_registered_in_shards(
        r"chat\missing_test.dart",
        &shards
    ));
}

#[test]
fn flutter_test_shards_rejects_duplicate_import_aliases() -> Result<(), String> {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "target/tmp_shard_duplicate_alias_{}",
        std::process::id()
    ));
    let _cleanup_prev = std::fs::remove_dir_all(&root);
    let test_root = root.join("apps/bistre_app/test");

    crate::io_util::write_string(
        &test_root.join("shards/shard_1_test.dart"),
        concat!(
            "import '../a_test.dart' as s01;\n",
            "import 'shard_harness.dart';\n",
        ),
    )?;
    crate::io_util::write_string(
        &test_root.join("shards/shard_2_test.dart"),
        concat!(
            "// import '../commented_test.dart' as s47;\n",
            "import '../b_test.dart' as s01;\n",
            "import '../audio_voice_ui_alignment_test.dart' as s47;\n",
            "import \"../settings_studio_alignment_test.dart\" as s47;\n",
            "import '../multiline_test.dart'\n",
            "    deferred as s01;\n",
        ),
    )?;
    for rel in [
        "a_test.dart",
        "b_test.dart",
        "audio_voice_ui_alignment_test.dart",
        "settings_studio_alignment_test.dart",
        "multiline_test.dart",
    ] {
        crate::io_util::write_string(&test_root.join(rel), "void main() {}\n")?;
    }

    let mut findings = Vec::new();
    crate::check_flutter_test_shards(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 2, "expected 2 findings, got: {findings:?}");
    assert!(
        findings.iter().any(|f| {
            f.file == "apps/bistre_app/test/shards/shard_2_test.dart"
                && f.line == 4
                && f.rule == "flutter-test-shard-duplicate-alias"
                && f.message.contains("`s47`")
                && f.message.contains("line 3")
        }),
        "expected duplicate s47 finding on line 4, got: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == "apps/bistre_app/test/shards/shard_2_test.dart"
                && f.line == 5
                && f.rule == "flutter-test-shard-duplicate-alias"
                && f.message.contains("`s01`")
                && f.message.contains("line 2")
        }),
        "expected duplicate s01 finding on line 5, got: {findings:?}"
    );
    Ok(())
}

#[test]
fn doc_checks_guard_soul_and_skill_markdown_files() -> Result<(), String> {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/bistre-doc-skills-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ));
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/zeta")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/alpha")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/empty")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("justfile"), "check:\n    echo ok\n")?;
    crate::io_util::write_string(&root.join("docs/OK.md"), "# Ok\n")?;
    crate::io_util::write_string(
        &root.join("SOUL.md"),
        "[ok](docs/OK.md)\n[broken](docs/MISSING.md)\n",
    )?;
    crate::io_util::write_string(
        &root.join(".agents/skills/zeta/SKILL.md"),
        "Run `just check` and `just ui-gallery`.\n",
    )?;
    crate::io_util::write_string(
        &root.join(".agents/skills/alpha/SKILL.md"),
        "See `docs/OK.md` and `tools/bistre_guard/**`.\n[broken](../../../docs/NO_SUCH.md)\n",
    )?;

    let collected = crate::doc_checks::collect_doc_files(&root);
    let mut link_findings = Vec::new();
    crate::doc_checks::check_doc_links(&root, &mut link_findings);
    let mut ref_findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut ref_findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    let alpha_pos = collected
        .iter()
        .position(|p| p == ".agents/skills/alpha/SKILL.md");
    let zeta_pos = collected
        .iter()
        .position(|p| p == ".agents/skills/zeta/SKILL.md");
    assert!(
        collected.iter().any(|p| p == "SOUL.md"),
        "expected SOUL.md in collect_doc_files, got: {collected:?}"
    );
    assert!(
        matches!((alpha_pos, zeta_pos), (Some(a), Some(z)) if a < z),
        "expected sorted skill files in collect_doc_files, got: {collected:?}"
    );
    assert_eq!(
        link_findings.len(),
        2,
        "expected 2 broken link findings, got: {link_findings:?}"
    );
    assert!(
        link_findings.iter().any(|f| {
            f.file == "SOUL.md"
                && f.line == 2
                && f.rule == "doc-link"
                && f.message.contains("docs/MISSING.md")
        }),
        "expected SOUL.md broken link finding, got: {link_findings:?}"
    );
    assert!(
        link_findings.iter().any(|f| {
            f.file == ".agents/skills/alpha/SKILL.md"
                && f.line == 2
                && f.rule == "doc-link"
                && f.message.contains("docs/NO_SUCH.md")
        }),
        "expected alpha SKILL.md broken link finding, got: {link_findings:?}"
    );
    assert_eq!(
        ref_findings.len(),
        2,
        "expected 2 doc ref findings, got: {ref_findings:?}"
    );
    assert!(
        ref_findings.iter().any(|f| {
            f.file == ".agents/skills/zeta/SKILL.md"
                && f.line == 1
                && f.rule == "doc-just-recipe"
                && f.message.contains("ui-gallery")
        }),
        "expected zeta SKILL.md doc-just-recipe finding, got: {ref_findings:?}"
    );
    assert!(
        ref_findings.iter().any(|f| {
            f.file == ".agents/skills/alpha/SKILL.md"
                && f.line == 1
                && f.rule == "doc-path"
                && f.message.contains("tools/bistre_guard/**")
        }),
        "expected alpha SKILL.md doc-path finding, got: {ref_findings:?}"
    );
    Ok(())
}

#[test]
fn flutter_assets_guard_accepts_clean_layout_and_rejects_orphans_unknown_dirs_and_missing_pubspec()
-> Result<(), String> {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/bistre-flutter-assets-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos())
    ));
    let app = root.join("apps/bistre_app");

    crate::io_util::write_string(
        &app.join("pubspec.yaml"),
        concat!(
            "name: bistre_app\n",
            "flutter:\n",
            "  assets:\n",
            "    - assets/icons/bistre_icon.vec\n",
            "    - assets/icons/ui/\n",
            "    - assets/icons/labs/\n",
            "  fonts:\n",
            "    - family: Inter\n",
        ),
    )?;
    crate::io_util::write_string(
        &app.join("lib/design/primitives/bistre_icons.dart"),
        concat!(
            "enum BistreUiIcon {\n",
            "  send('send'),\n",
            "  close('close');\n",
            "}\n",
            "class LabIconCatalog {\n",
            "  static final List<LabIconEntry> all = List<LabIconEntry>.unmodifiable(\n",
            "    '*openai:OpenAI,claude:Claude'\n",
            "        .split(','),\n",
            "  );\n",
            "}\n",
        ),
    )?;
    crate::io_util::write_string(
        &app.join("lib/features/sidebar/folio_sidebar.dart"),
        "const p = 'assets/icons/bistre_icon.vec';\nconst i = [BistreUiIcon.send, BistreUiIcon.close];\n",
    )?;
    crate::io_util::write_string(&app.join("assets/icons/bistre_icon.vec"), "vec")?;
    crate::io_util::write_string(&app.join("assets/icons/bistre-icon.svg"), "<svg/>")?;
    crate::io_util::write_string(&app.join("assets/icons/ui/send.vec"), "vec")?;
    crate::io_util::write_string(&app.join("assets/icons/ui/close.vec"), "vec")?;
    crate::io_util::write_string(&app.join("assets/icons/labs/openai.vec"), "vec")?;
    crate::io_util::write_string(&app.join("assets/icons/labs/claude.vec"), "vec")?;

    let mut clean_findings = Vec::new();
    crate::asset_checks::check_flutter_assets(&root, &mut clean_findings);
    assert!(
        clean_findings.is_empty(),
        "expected zero findings for clean layout, got: {clean_findings:?}"
    );

    // Introduce orphaned .vec files, an unknown subdirectory, and missing pubspec entries.
    crate::io_util::write_string(&app.join("assets/icons/stray.vec"), "vec")?;
    crate::io_util::write_string(&app.join("assets/icons/ui/unused_ui.vec"), "vec")?;
    crate::io_util::write_string(&app.join("assets/icons/labs/unused_lab.vec"), "vec")?;
    crate::io_util::write_string(&app.join("assets/icons/assistants/owl.vec"), "vec")?;
    crate::io_util::write_string(
        &app.join("pubspec.yaml"),
        concat!(
            "name: bistre_app\n",
            "flutter:\n",
            "  assets:\n",
            "    - assets/icons/bistre_icon.vec\n",
            "    - assets/icons/ui/\n",
            "    - assets/icons/labs/\n",
            "    - assets/icons/missing_dir/\n",
            "    - assets/fonts/missing_font.ttf\n",
        ),
    )?;

    let mut dirty_findings = Vec::new();
    crate::asset_checks::check_flutter_assets(&root, &mut dirty_findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(
        dirty_findings.len(),
        6,
        "expected 6 findings, got: {dirty_findings:?}"
    );
    assert!(dirty_findings.iter().any(|f| {
        f.rule == "flutter-asset-missing"
            && f.line == 7
            && f.message.contains("assets/icons/missing_dir/")
    }));
    assert!(dirty_findings.iter().any(|f| {
        f.rule == "flutter-asset-missing"
            && f.line == 8
            && f.message.contains("assets/fonts/missing_font.ttf")
    }));
    assert!(dirty_findings.iter().any(|f| {
        f.rule == "flutter-icon-asset" && f.file == "apps/bistre_app/assets/icons/stray.vec"
    }));
    assert!(dirty_findings.iter().any(|f| {
        f.rule == "flutter-icon-asset" && f.file == "apps/bistre_app/assets/icons/ui/unused_ui.vec"
    }));
    assert!(dirty_findings.iter().any(|f| {
        f.rule == "flutter-icon-asset"
            && f.file == "apps/bistre_app/assets/icons/labs/unused_lab.vec"
    }));
    assert!(dirty_findings.iter().any(|f| {
        f.rule == "flutter-icon-asset" && f.file == "apps/bistre_app/assets/icons/assistants"
    }));
    Ok(())
}

#[test]
fn flutter_icon_unused_guard_checks_prod_dart_and_rust_settings_ui() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_unused_icon_test")?;
    let app = root.join("apps/bistre_app");
    let rust_ui = root.join("crates/bistre-protocol/src/settings_ui");
    for rel in [
        "lib/design/primitives",
        "lib/features/shell",
        "test",
        "assets/icons/ui",
        "assets/icons/labs",
    ] {
        std::fs::create_dir_all(app.join(rel)).map_err(|e| e.to_string())?;
    }
    std::fs::create_dir_all(&rust_ui).map_err(|e| e.to_string())?;

    crate::io_util::write_string(
        &app.join("lib/design/primitives/bistre_icons.dart"),
        concat!(
            "enum BistreUiIcon {\n",
            "  pin('pin'),\n",
            "  pinFilled('pin_filled'),\n",
            "  sun('sun'),\n",
            "  helperUsed('helper_used'),\n",
            "  testOnly('test_only'),\n",
            "  commentOnly('comment_only');\n",
            "  bool get mirrorsInRtl => this == pin;\n",
            "}\n",
            "const w = BistreUiIcon.helperUsed;\n",
            "class LabIconCatalog {\n",
            "  static final List<LabIconEntry> all = List<LabIconEntry>.unmodifiable(\n",
            "    '*openai:OpenAI'.split(','),\n",
            "  );\n",
            "}\n",
        ),
    )?;
    for stem in [
        "pin",
        "pin_filled",
        "sun",
        "helper_used",
        "test_only",
        "comment_only",
    ] {
        crate::io_util::write_string(&app.join(format!("assets/icons/ui/{stem}.vec")), "vec")?;
    }
    crate::io_util::write_string(&app.join("assets/icons/labs/openai.vec"), "vec")?;
    crate::io_util::write_string(
        &app.join("lib/features/shell/screen.dart"),
        "const a = BistreUiIcon.pinFilled;\n// BistreUiIcon.commentOnly\n",
    )?;
    crate::io_util::write_string(
        &app.join("test/icons_test.dart"),
        "const t = BistreUiIcon.testOnly;\n",
    )?;
    crate::io_util::write_string(&rust_ui.join("project.rs"), "let _ = Some(\"sun\");\n")?;
    crate::io_util::write_string(
        &rust_ui.join("schema_tests.rs"),
        "let _ = Some(\"test_only\");\n",
    )?;

    let mut findings = Vec::new();
    crate::asset_checks::check_flutter_assets(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    let unused: Vec<&str> = findings
        .iter()
        .filter(|f| f.rule == "flutter-icon-unused")
        .map(|f| f.message.as_str())
        .collect();
    assert_eq!(
        unused.len(),
        3,
        "expected 3 unused icons, got: {findings:?}"
    );
    assert!(unused.iter().any(|m| m.contains("BistreUiIcon.pin ")));
    assert!(unused.iter().any(|m| m.contains("BistreUiIcon.testOnly ")));
    assert!(
        unused
            .iter()
            .any(|m| m.contains("BistreUiIcon.commentOnly "))
    );
    Ok(())
}

#[test]
fn doc_checks_guard_notices_and_security_md() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_notices_security_test")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("docs/UI_DESIGN.md"), "# UI Design\n")?;
    crate::io_util::write_string(
        &root.join("THIRD_PARTY_NOTICES.md"),
        concat!(
            "Valid: `docs/UI_DESIGN.md` and [ui](docs/UI_DESIGN.md).\n",
            "Broken path: `docs/DESIGN.md`.\n",
            "Broken link: [old](docs/OLD_NOTICES.md).\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("SECURITY.md"),
        concat!(
            "Valid: `docs/UI_DESIGN.md` and [ui](docs/UI_DESIGN.md).\n",
            "Broken path: `crates/bistre-missing/src/lib.rs`.\n",
            "Broken link: [policy](docs/MISSING_POLICY.md).\n",
        ),
    )?;

    let collected = crate::doc_checks::collect_doc_files(&root);
    let mut link_findings = Vec::new();
    crate::doc_checks::check_doc_links(&root, &mut link_findings);
    let mut ref_findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut ref_findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        collected.iter().any(|p| p == "THIRD_PARTY_NOTICES.md"),
        "expected THIRD_PARTY_NOTICES.md in collect_doc_files, got: {collected:?}"
    );
    assert!(
        collected.iter().any(|p| p == "SECURITY.md"),
        "expected SECURITY.md in collect_doc_files, got: {collected:?}"
    );
    assert_eq!(
        link_findings.len(),
        2,
        "expected 2 broken link findings, got: {link_findings:?}"
    );
    assert!(
        link_findings.iter().any(|f| {
            f.file == "THIRD_PARTY_NOTICES.md"
                && f.line == 3
                && f.rule == "doc-link"
                && f.message.contains("docs/OLD_NOTICES.md")
        }),
        "expected THIRD_PARTY_NOTICES.md doc-link finding, got: {link_findings:?}"
    );
    assert!(
        link_findings.iter().any(|f| {
            f.file == "SECURITY.md"
                && f.line == 3
                && f.rule == "doc-link"
                && f.message.contains("docs/MISSING_POLICY.md")
        }),
        "expected SECURITY.md doc-link finding, got: {link_findings:?}"
    );
    assert_eq!(
        ref_findings.len(),
        2,
        "expected 2 doc-path findings, got: {ref_findings:?}"
    );
    assert!(
        ref_findings.iter().any(|f| {
            f.file == "THIRD_PARTY_NOTICES.md"
                && f.line == 2
                && f.rule == "doc-path"
                && f.message.contains("docs/DESIGN.md")
        }),
        "expected THIRD_PARTY_NOTICES.md doc-path finding, got: {ref_findings:?}"
    );
    assert!(
        ref_findings.iter().any(|f| {
            f.file == "SECURITY.md"
                && f.line == 2
                && f.rule == "doc-path"
                && f.message.contains("crates/bistre-missing/src/lib.rs")
        }),
        "expected SECURITY.md doc-path finding, got: {ref_findings:?}"
    );
    Ok(())
}

#[test]
fn doc_checks_flag_deleted_spec_and_adr_citations() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_stale_spec_ref_test")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(
        &root.join("SECURITY.md"),
        concat!(
            "Clean prose: canonical Schema v1, specification 2, address-10, docs/ARCHITECTURE.md.\n",
            "Containment shim (Spec 04 / ADR-0010).\n",
            "Legacy path in prose: see docs/specs/04-security.md for details.\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("docs/ARCHITECTURE.md"),
        concat!(
            "# Architecture\n",
            "```text\n",
            "See spec 12 and adr-0003 under docs/specs.\n",
            "```\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    let stale: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "doc-stale-spec-ref")
        .collect();
    assert_eq!(
        stale.len(),
        6,
        "expected 6 doc-stale-spec-ref findings, got: {stale:?}"
    );
    assert!(
        stale
            .iter()
            .any(|f| { f.file == "SECURITY.md" && f.line == 2 && f.message.contains("Spec 04") })
    );
    assert!(
        stale
            .iter()
            .any(|f| { f.file == "SECURITY.md" && f.line == 2 && f.message.contains("ADR-0010") })
    );
    assert!(
        stale.iter().any(|f| {
            f.file == "SECURITY.md" && f.line == 3 && f.message.contains("docs/specs")
        })
    );
    assert!(stale.iter().any(|f| {
        f.file == "docs/ARCHITECTURE.md" && f.line == 3 && f.message.contains("spec 12")
    }));
    assert!(stale.iter().any(|f| {
        f.file == "docs/ARCHITECTURE.md" && f.line == 3 && f.message.contains("adr-0003")
    }));
    assert!(stale.iter().any(|f| {
        f.file == "docs/ARCHITECTURE.md" && f.line == 3 && f.message.contains("docs/specs")
    }));
    assert!(
        !stale.iter().any(|f| f.file == "SECURITY.md" && f.line == 1),
        "expected clean prose line to produce no stale spec findings, got: {stale:?}"
    );
    Ok(())
}

#[test]
fn orphaned_rust_file_check_accepts_reachable_and_flags_unreferenced_files() -> Result<(), String> {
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
    crate::orphan_checks::check_orphaned_rust_files(&root, &mut clean);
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
    crate::orphan_checks::check_orphaned_rust_files(&root, &mut dirty);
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
fn text_checks_scans_bridge_dart_files_for_em_dash_and_secrets() {
    let em = '\u{2014}';
    let fake_key = format!(
        "const token = '{}{}';",
        ["sk-", "proj-"].concat(),
        "b".repeat(24)
    );
    let src = format!("// Bridge comment {em} forbidden\n{fake_key}\n");
    let mut findings = Vec::new();
    crate::text_checks::scan_text_file("apps/bistre_app/lib/bridge/api.dart", &src, &mut findings);
    assert!(
        findings
            .iter()
            .any(|f| f.file == "apps/bistre_app/lib/bridge/api.dart" && f.rule == "no-em-dash"),
        "expected no-em-dash finding in bridge/api.dart, got: {findings:?}"
    );
    assert!(
        findings
            .iter()
            .any(|f| f.file == "apps/bistre_app/lib/bridge/api.dart" && f.rule == "secret-leak"),
        "expected secret-leak finding in bridge/api.dart, got: {findings:?}"
    );
}

#[test]
fn analysis_options_guard_catches_stale_concrete_excludes_and_allows_globs_and_existing()
-> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_analysis_options_exclude_test")?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/lib/l10n/l10n_keys.g.dart"),
        "// generated\n",
    )?;
    std::fs::create_dir_all(root.join("apps/bistre_app/generated_dir"))
        .map_err(|e| e.to_string())?;
    crate::io_util::write_string(
        &root.join("analysis_options.yaml"),
        concat!(
            "analyzer:\n",
            "  exclude:\n",
            "    - apps/bistre_app/lib/l10n/l10n_keys.g.dart\n",
            "    - apps/bistre_app/lib/bridge/frb_generated.dart\n",
            "    - \"**/build/**\"\n",
            "    - 'apps/bistre_app/lib/gen_?.dart'\n",
            "    - apps/bistre_app/lib/[a-z].dart\n",
            "linter:\n",
            "  rules:\n",
            "    - prefer_single_quotes\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/analysis_options.yaml"),
        concat!(
            "analyzer:\n",
            "  exclude:\n",
            "    - build/**\n",
            "    - lib/l10n/l10n_keys.g.dart\n",
            "    - generated_dir\n",
            "    - lib/bridge/missing_generated.dart # stale comment\n",
            "include: ../../analysis_options.yaml\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::text_checks::check_analysis_options_excludes(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 2, "expected 2 findings, got: {findings:?}");
    assert!(
        findings.iter().any(|f| {
            f.file == "analysis_options.yaml"
                && f.line == 4
                && f.rule == "analysis-options-stale-exclude"
                && f.message
                    .contains("apps/bistre_app/lib/bridge/frb_generated.dart")
        }),
        "expected stale root exclude finding, got: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == "apps/bistre_app/analysis_options.yaml"
                && f.line == 6
                && f.rule == "analysis-options-stale-exclude"
                && f.message.contains("lib/bridge/missing_generated.dart")
        }),
        "expected stale app exclude finding, got: {findings:?}"
    );
    Ok(())
}

#[test]
fn dead_settings_field_guard_flags_unused_and_allows_prod_rust_or_dart_refs() -> Result<(), String>
{
    assert_eq!(crate::settings_checks::snake_to_camel("theme"), "theme");
    assert_eq!(
        crate::settings_checks::snake_to_camel("wallet_daily_ceiling_micros"),
        "walletDailyCeilingMicros"
    );

    let root = crate::io_util::create_scratch_dir("bistre_dead_settings_guard_test")?;
    crate::io_util::write_string(
        &root.join("crates/bistre-protocol/src/settings.rs"),
        concat!(
            "pub struct AppSettings {\n",
            "    pub rust_only_field: String,\n",
            "    pub dart_only_field: bool,\n",
            "    pub dead_legacy_field: String,\n",
            "}\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("crates/bistre-core/src/lib.rs"),
        concat!(
            "pub fn use_setting(s: &AppSettings) -> &str {\n",
            "    // dead_legacy_field in comment must not count\n",
            "    &s.rust_only_field\n",
            "}\n",
            "#[cfg(test)]\n",
            "mod tests {\n",
            "    fn test_only(s: &AppSettings) { let _ = &s.dead_legacy_field; }\n",
            "}\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("crates/bistre-protocol/src/schema_tests.rs"),
        "fn t(s: &AppSettings) { let _ = &s.dead_legacy_field; }\n",
    )?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/lib/bridge/engine_settings_record.dart"),
        "class EngineSettings { final String deadLegacyField; final bool dartOnlyField; }\n",
    )?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/lib/ui/prefs.dart"),
        "// deadLegacyField in comment must not count\nfinal x = settings.dartOnlyField;\n",
    )?;

    let mut findings = Vec::new();
    crate::settings_checks::check_dead_app_settings_fields(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 1, "expected 1 finding, got: {findings:?}");
    let hit = findings
        .first()
        .ok_or_else(|| "missing expected finding".to_owned())?;
    assert_eq!(hit.file, "crates/bistre-protocol/src/settings.rs");
    assert_eq!(hit.line, 4);
    assert_eq!(hit.rule, "dead-settings-field");
    assert!(hit.message.contains("`dead_legacy_field`"));
    assert!(hit.message.contains("`deadLegacyField`"));
    assert!(
        hit.fix_hint.contains("AGENTS.md"),
        "expected dead-settings-field hint to reference AGENTS.md: {hit:?}"
    );
    Ok(())
}

#[test]
fn perf_parses_chat_ready_markers_and_emits_private_memory_metrics() -> Result<(), String> {
    use crate::perf::{MetricStatus, ProcessMemory, evaluate_release_metrics, parse_perf_markers};
    use crate::size_check::TargetPlatform;

    let log = "[BISTRE_PERF] first_frame_ms=112 rss_bytes=62914560\n\
               [BISTRE_PERF] chat_ready_ms=245 threads=300\n";
    let markers = parse_perf_markers(log);
    assert_eq!(markers.first_frame_ms, Some(112));
    assert_eq!(markers.chat_ready_ms, Some(245));
    assert_eq!(markers.threads, Some(300));

    let app_mem = ProcessMemory {
        working_set_bytes: 90 * 1024 * 1024,
        private_bytes: Some(44 * 1024 * 1024),
        thread_count: Some(16),
        ..ProcessMemory::default()
    };
    let daemon_mem = ProcessMemory {
        working_set_bytes: 18 * 1024 * 1024,
        private_bytes: Some(10 * 1024 * 1024),
        thread_count: Some(6),
        ..ProcessMemory::default()
    };
    let metrics = evaluate_release_metrics(
        TargetPlatform::Linux,
        &[18, 16, 17],
        &[28, 24, 26],
        Some(app_mem),
        Some(daemon_mem),
    )?;
    let by_name = |name: &str| {
        metrics
            .iter()
            .find(|m| m.name == name)
            .ok_or_else(|| format!("missing metric {name}"))
    };
    assert_eq!(by_name("desktop_first_frame_ms")?.value, 17);
    assert_eq!(by_name("desktop_first_frame_ms")?.budget, Some(30));
    assert_eq!(by_name("desktop_first_frame_ms")?.hard_fail, Some(60));
    assert_eq!(by_name("desktop_chat_ready_ms")?.value, 26);
    assert_eq!(by_name("desktop_chat_ready_ms")?.budget, Some(30));
    assert_eq!(by_name("desktop_chat_ready_ms")?.hard_fail, Some(180));
    assert_eq!(by_name("desktop_idle_rss_mib")?.value, 90);
    assert_eq!(by_name("desktop_idle_rss_mib")?.hard_fail, None);
    assert_eq!(by_name("desktop_idle_private_mib")?.value, 44);
    assert_eq!(by_name("desktop_idle_private_mib")?.budget, Some(75));
    assert_eq!(by_name("desktop_idle_private_mib")?.hard_fail, Some(110));
    assert_eq!(by_name("daemon_idle_rss_mib")?.value, 18);
    assert_eq!(by_name("daemon_idle_private_mib")?.value, 10);
    assert!(metrics.iter().all(|m| m.status == MetricStatus::Ok));

    let over_boot = evaluate_release_metrics(
        TargetPlatform::Linux,
        &[31],
        &[180],
        Some(app_mem),
        Some(daemon_mem),
    )?;
    assert_eq!(
        over_boot
            .iter()
            .find(|m| m.name == "desktop_chat_ready_ms")
            .ok_or_else(|| "missing desktop_chat_ready_ms".to_owned())?
            .status,
        MetricStatus::Over
    );

    let fail_boot = evaluate_release_metrics(
        TargetPlatform::Linux,
        &[61],
        &[181],
        Some(app_mem),
        Some(daemon_mem),
    )?;
    assert_eq!(
        fail_boot
            .iter()
            .find(|m| m.name == "desktop_first_frame_ms")
            .ok_or_else(|| "missing desktop_first_frame_ms".to_owned())?
            .status,
        MetricStatus::Fail
    );
    assert_eq!(
        fail_boot
            .iter()
            .find(|m| m.name == "desktop_chat_ready_ms")
            .ok_or_else(|| "missing desktop_chat_ready_ms".to_owned())?
            .status,
        MetricStatus::Fail
    );

    let over_priv = ProcessMemory {
        working_set_bytes: 40 * 1024 * 1024,
        private_bytes: Some(130 * 1024 * 1024),
        thread_count: Some(12),
        ..ProcessMemory::default()
    };
    let win_metrics = evaluate_release_metrics(
        TargetPlatform::Windows,
        &[18],
        &[25],
        Some(over_priv),
        Some(daemon_mem),
    )?;
    let win_rss = win_metrics
        .iter()
        .find(|m| m.name == "desktop_idle_rss_mib")
        .ok_or_else(|| "missing desktop_idle_rss_mib".to_owned())?;
    assert_eq!(win_rss.budget, Some(120));
    assert_eq!(win_rss.hard_fail, Some(160));
    let win_priv = win_metrics
        .iter()
        .find(|m| m.name == "desktop_idle_private_mib")
        .ok_or_else(|| "missing desktop_idle_private_mib".to_owned())?;
    assert_eq!(win_priv.budget, Some(75));
    assert_eq!(win_priv.hard_fail, Some(110));
    assert_eq!(win_priv.status, MetricStatus::Fail);
    Ok(())
}

#[test]
fn perf_parses_linux_smaps_rollup_breakdown() -> Result<(), String> {
    use crate::perf::{parse_linux_proc_memory, parse_linux_smaps_rollup};

    let status = "\
Name:\tbistre_app
VmRSS:\t  175104 kB
RssAnon:\t   86016 kB
RssFile:\t   87040 kB
RssShmem:\t   2048 kB
Threads:\t18
";
    let smaps = "\
555555554000-7ffffffff000 ---p 00000000 00:00 0 [rollup]
Rss:              175104 kB
Pss:              112640 kB
Pss_Dirty:         81920 kB
Shared_Clean:      84992 kB
Private_Clean:      4096 kB
Private_Dirty:     81920 kB
";
    let rollup =
        parse_linux_smaps_rollup(smaps).ok_or_else(|| "expected valid smaps_rollup".to_owned())?;
    assert_eq!(rollup.pss_bytes, 112_640 * 1024);
    assert_eq!(rollup.private_clean_bytes, 4_096 * 1024);
    assert_eq!(rollup.private_dirty_bytes, 81_920 * 1024);
    assert_eq!(rollup.private_bytes(), 86_016 * 1024);
    assert_eq!(parse_linux_smaps_rollup("Pss: 100 kB\n"), None);

    let combined = parse_linux_proc_memory(status, Some(smaps))
        .ok_or_else(|| "expected combined linux memory".to_owned())?;
    assert_eq!(combined.working_set_bytes, 175_104 * 1024);
    assert_eq!(combined.private_bytes, Some(86_016 * 1024));
    assert_eq!(combined.rss_anon_bytes, Some(86_016 * 1024));
    assert_eq!(combined.rss_file_bytes, Some(87_040 * 1024));
    assert_eq!(combined.rss_shmem_bytes, Some(2_048 * 1024));
    assert_eq!(combined.pss_bytes, Some(112_640 * 1024));
    assert_eq!(combined.private_clean_bytes, Some(4_096 * 1024));
    assert_eq!(combined.private_dirty_bytes, Some(81_920 * 1024));

    let fallback = parse_linux_proc_memory(status, None)
        .ok_or_else(|| "expected RssAnon fallback".to_owned())?;
    assert_eq!(fallback.private_bytes, Some(86_016 * 1024));
    assert_eq!(fallback.pss_bytes, None);
    Ok(())
}

#[test]
fn perf_gates_linux_private_memory_strictly() -> Result<(), String> {
    use crate::perf::{
        LINUX_IDLE_PRIVATE_HARD_FAIL_MIB, MetricStatus, ProcessMemory, evaluate_release_metrics,
    };
    use crate::size_check::TargetPlatform;

    let mib = 1024 * 1024;
    let app_ok = ProcessMemory {
        working_set_bytes: 171 * mib,
        private_bytes: Some(44 * mib),
        thread_count: Some(16),
        rss_anon_bytes: Some(44 * mib),
        rss_file_bytes: Some(85 * mib),
        rss_shmem_bytes: Some(2 * mib),
        pss_bytes: Some(110 * mib),
        private_clean_bytes: Some(4 * mib),
        private_dirty_bytes: Some(40 * mib),
    };
    let daemon_mem = ProcessMemory {
        working_set_bytes: 14 * mib,
        private_bytes: Some(4 * mib),
        thread_count: Some(6),
        ..ProcessMemory::default()
    };

    let metrics = evaluate_release_metrics(
        TargetPlatform::Linux,
        &[100],
        &[63],
        Some(app_ok),
        Some(daemon_mem),
    )?;
    let find_metric = |name: &str| {
        metrics
            .iter()
            .find(|m| m.name == name)
            .ok_or_else(|| format!("missing metric {name}"))
    };
    assert_eq!(find_metric("desktop_idle_rss_mib")?.value, 171);
    assert_eq!(
        find_metric("desktop_idle_rss_mib")?.status,
        MetricStatus::Ok
    );
    assert_eq!(find_metric("desktop_idle_rss_mib")?.budget, None);
    assert_eq!(find_metric("desktop_idle_rss_mib")?.hard_fail, None);
    assert_eq!(find_metric("desktop_idle_private_mib")?.value, 44);
    assert_eq!(
        find_metric("desktop_idle_private_mib")?.status,
        MetricStatus::Ok
    );
    assert_eq!(find_metric("desktop_idle_rss_anon_mib")?.value, 44);
    assert_eq!(find_metric("desktop_idle_rss_file_mib")?.value, 85);
    assert_eq!(find_metric("desktop_idle_rss_shmem_mib")?.value, 2);
    assert_eq!(find_metric("desktop_idle_pss_mib")?.value, 110);
    assert_eq!(find_metric("desktop_idle_private_dirty_mib")?.value, 40);
    assert_eq!(find_metric("desktop_idle_private_clean_mib")?.value, 4);

    let app_leak = ProcessMemory {
        working_set_bytes: 210 * mib,
        private_bytes: Some((LINUX_IDLE_PRIVATE_HARD_FAIL_MIB + 1) * mib),
        ..app_ok
    };
    let fail_metrics = evaluate_release_metrics(
        TargetPlatform::Linux,
        &[100],
        &[63],
        Some(app_leak),
        Some(daemon_mem),
    )?;
    let priv_metric = fail_metrics
        .iter()
        .find(|m| m.name == "desktop_idle_private_mib")
        .ok_or_else(|| "missing desktop_idle_private_mib".to_owned())?;
    assert_eq!(priv_metric.status, MetricStatus::Fail);
    Ok(())
}

#[test]
fn perf_hard_fails_when_daemon_memory_or_chat_ready_is_missing() {
    use crate::perf::{
        IsolateMemory, ProcessMemory, evaluate_profile_metrics, evaluate_release_metrics,
    };
    use crate::size_check::TargetPlatform;

    let app_mem = ProcessMemory {
        working_set_bytes: 64 * 1024 * 1024,
        private_bytes: Some(40 * 1024 * 1024),
        thread_count: Some(12),
        ..ProcessMemory::default()
    };
    let daemon_mem = ProcessMemory {
        working_set_bytes: 16 * 1024 * 1024,
        private_bytes: Some(9 * 1024 * 1024),
        thread_count: Some(4),
        ..ProcessMemory::default()
    };

    let missing_chat_ready = evaluate_release_metrics(
        TargetPlatform::Linux,
        &[100],
        &[],
        Some(app_mem),
        Some(daemon_mem),
    );
    assert!(missing_chat_ready.is_err());

    let missing_daemon =
        evaluate_release_metrics(TargetPlatform::Linux, &[100], &[200], Some(app_mem), None);
    assert!(missing_daemon.is_err());

    let missing_priv = evaluate_release_metrics(
        TargetPlatform::Windows,
        &[100],
        &[200],
        Some(ProcessMemory {
            working_set_bytes: 64 * 1024 * 1024,
            private_bytes: None,
            thread_count: Some(12),
            ..ProcessMemory::default()
        }),
        Some(daemon_mem),
    );
    assert!(missing_priv.is_err());

    let iso = IsolateMemory {
        heap_usage_bytes: 10 * 1024 * 1024,
        heap_capacity_bytes: 20 * 1024 * 1024,
        external_usage_bytes: 4 * 1024 * 1024,
    };
    assert!(evaluate_profile_metrics(None, Some(daemon_mem), iso).is_err());
    assert!(evaluate_profile_metrics(Some(210), None, iso).is_err());
    assert!(evaluate_profile_metrics(Some(210), Some(daemon_mem), iso).is_ok());
}

#[test]
fn perf_headless_linux_env_isolates_llvmpipe_without_affecting_gpu_hosts() -> Result<(), String> {
    use std::fs;

    use crate::io_util::create_scratch_dir;
    use crate::perf::{build_desktop_app_env, linux_has_drm_render_node};
    use crate::size_check::TargetPlatform;

    let root = create_scratch_dir("perf_drm_test")?;
    let missing = root.join("no_dri");
    assert!(!linux_has_drm_render_node(&missing));

    let card_only = root.join("dri_card_only");
    fs::create_dir_all(&card_only).map_err(|e| e.to_string())?;
    let _card_file = fs::File::create(card_only.join("card0")).map_err(|e| e.to_string())?;
    assert!(!linux_has_drm_render_node(&card_only));

    let with_render = root.join("dri_gpu");
    fs::create_dir_all(&with_render).map_err(|e| e.to_string())?;
    let _render_file =
        fs::File::create(with_render.join("renderD128")).map_err(|e| e.to_string())?;
    assert!(linux_has_drm_render_node(&with_render));

    let headless = build_desktop_app_env(TargetPlatform::Linux, "/d", "/p", false, None, None);
    assert!(
        headless
            .iter()
            .any(|(k, v)| *k == "GALLIUM_NOOP" && v == "1")
    );

    let gpu_linux = build_desktop_app_env(TargetPlatform::Linux, "/d", "/p", true, None, None);
    assert!(!gpu_linux.iter().any(|(k, _)| *k == "GALLIUM_NOOP"));

    let explicit_noop =
        build_desktop_app_env(TargetPlatform::Linux, "/d", "/p", false, Some("0"), None);
    assert!(!explicit_noop.iter().any(|(k, _)| *k == "GALLIUM_NOOP"));

    let explicit_impeller =
        build_desktop_app_env(TargetPlatform::Linux, "/d", "/p", false, None, Some("on"));
    assert!(!explicit_impeller.iter().any(|(k, _)| *k == "GALLIUM_NOOP"));

    let windows =
        build_desktop_app_env(TargetPlatform::Windows, "C:\\d", "C:\\p", false, None, None);
    assert!(!windows.iter().any(|(k, _)| *k == "GALLIUM_NOOP"));

    fs::remove_dir_all(&root).map_err(|e| e.to_string())?;
    Ok(())
}

#[test]
fn perf_parses_and_logs_linux_smaps_rollup_breakdown_when_rss_exceeds_budget() {
    use crate::perf::{
        LinuxRssBreakdown, MetricStatus, PerfReport, ProcessMemory, collect_release_diagnostics,
        evaluate_release_metrics, format_linux_rss_breakdown, format_perf_report,
        parse_linux_proc_memory,
    };
    use crate::size_check::TargetPlatform;

    let status = "VmRSS:\t  175104 kB\nRssAnon:\t   86016 kB\nRssFile:\t   85504 kB\nRssShmem:\t    3584 kB\n";
    let smaps_rollup = "\
Rss:              175104 kB
Pss:              122880 kB
Private_Clean:      4096 kB
Private_Dirty:     81920 kB
";
    let mem = parse_linux_proc_memory(status, Some(smaps_rollup));
    assert!(mem.is_some());
    let Some(parsed_mem) = mem else {
        return;
    };
    let breakdown = LinuxRssBreakdown::from_process_memory(parsed_mem);
    assert!(breakdown.is_some());
    let Some(b) = breakdown else {
        return;
    };
    assert_eq!(b.rss_anon_bytes, Some(86_016 * 1024));
    assert_eq!(b.rss_file_bytes, Some(85_504 * 1024));
    assert_eq!(b.rss_shmem_bytes, Some(3_584 * 1024));
    assert_eq!(b.pss_bytes, Some(122_880 * 1024));

    let formatted = format_linux_rss_breakdown(&b);
    assert!(formatted.contains("RssAnon=84MiB"));
    assert!(formatted.contains("RssFile=83MiB"));
    assert!(formatted.contains("RssShmem=3MiB"));
    assert!(formatted.contains("Pss=120MiB"));

    assert!(LinuxRssBreakdown::from_process_memory(ProcessMemory::default()).is_none());

    let daemon_mem = ProcessMemory {
        working_set_bytes: 12 * 1024 * 1024,
        private_bytes: Some(4 * 1024 * 1024),
        thread_count: Some(4),
        ..ProcessMemory::default()
    };
    let ok_app = ProcessMemory {
        working_set_bytes: 76 * 1024 * 1024,
        private_bytes: Some(41 * 1024 * 1024),
        thread_count: Some(12),
        ..ProcessMemory::default()
    };
    let ok_metrics = evaluate_release_metrics(
        TargetPlatform::Linux,
        &[2],
        &[150],
        Some(ok_app),
        Some(daemon_mem),
    );
    assert!(ok_metrics.is_ok());
    if let Ok(metrics) = ok_metrics {
        assert_eq!(
            collect_release_diagnostics(&metrics, Some(b)),
            Vec::<String>::new()
        );
    }

    let over_app = ProcessMemory {
        working_set_bytes: 210 * 1024 * 1024,
        private_bytes: Some(171 * 1024 * 1024),
        thread_count: Some(18),
        ..ProcessMemory::default()
    };
    let over_metrics = evaluate_release_metrics(
        TargetPlatform::Linux,
        &[2],
        &[150],
        Some(over_app),
        Some(daemon_mem),
    );
    assert!(over_metrics.is_ok());
    if let Ok(metrics) = over_metrics {
        let diagnostics = collect_release_diagnostics(&metrics, Some(b));
        assert_eq!(diagnostics.len(), 1);
        let failures = metrics
            .iter()
            .filter(|m| m.status == MetricStatus::Fail)
            .count();
        let report = PerfReport {
            platform: TargetPlatform::Linux,
            metrics,
            failures,
            diagnostics,
        };
        let rendered = format_perf_report(&report);
        assert!(rendered.contains("DIAG desktop_idle_rss_mib smaps_rollup breakdown:"));
        assert!(rendered.contains("RssAnon=84MiB RssFile=83MiB RssShmem=3MiB Pss=120MiB"));
    }
}

#[test]
fn text_checks_bans_vague_approximation_phrasing_and_em_dashes_in_docs() {
    let spaced = ["good", " ", "enough"].concat();
    let hyphenated = ["Good", "-", "Enough"].concat();
    let upper_hyphen = ["GOOD", "-", "ENOUGH"].concat();
    let unicode_hyphen = ["good", "\u{2011}", "enough"].concat();
    let wrapped = ["good", "\n", "enough"].concat();
    let em = '\u{2014}';

    let doc = format!(
        "Clean prose: dark enough, goodness enough, good and exact enough.\n\
         Reject {spaced} heuristics.\n\
         Avoid {hyphenated} defaults and {upper_hyphen} fallbacks.\n\
         No {unicode_hyphen} shortcuts.\n\
         Avoid {wrapped} across lines.\n\
         Never use em dashes {em} in docs.\n"
    );

    for path in [
        "README.md",
        "CONTRIBUTING.md",
        "SOUL.md",
        "AGENTS.md",
        "docs/ARCHITECTURE.md",
        ".agents/skills/plan/SKILL.md",
        ".github/PULL_REQUEST_TEMPLATE.md",
        ".github/PULL_REQUEST_TEMPLATE/feature.md",
    ] {
        let mut findings = Vec::new();
        crate::text_checks::scan_text_file(path, &doc, &mut findings);
        let phrase_lines: Vec<usize> = findings
            .iter()
            .filter(|f| f.rule == "no-buzzword-phrasing")
            .map(|f| f.line)
            .collect();
        assert_eq!(
            phrase_lines,
            vec![2, 3, 3, 4, 5],
            "unexpected no-buzzword-phrasing lines in {path}: {findings:?}"
        );
        assert!(
            findings
                .iter()
                .all(|f| f.rule != "no-buzzword-phrasing" || f.fix_hint.contains("SOUL.md")),
            "expected no-buzzword-phrasing fix hint to point to SOUL.md: {findings:?}"
        );
        assert!(
            findings
                .iter()
                .any(|f| f.rule == "no-em-dash" && f.line == 7 && f.fix_hint.contains("SOUL.md")),
            "expected no-em-dash on line 7 with SOUL.md pointer in {path}: {findings:?}"
        );
    }

    for out_of_scope in [
        "crates/bistre-core/src/lib.rs",
        "apps/bistre_app/lib/main.dart",
    ] {
        let mut findings = Vec::new();
        crate::text_checks::scan_text_file(out_of_scope, &doc, &mut findings);
        assert!(
            !findings.iter().any(|f| f.rule == "no-buzzword-phrasing"),
            "out-of-scope file {out_of_scope} must not trigger no-buzzword-phrasing: {findings:?}"
        );
        assert!(
            findings.iter().any(|f| f.rule == "no-em-dash"),
            "out-of-scope file {out_of_scope} should still check em dashes: {findings:?}"
        );
    }

    let mut self_findings = Vec::new();
    crate::text_checks::scan_text_file(
        "tools/bistre-tool/src/text_checks.rs",
        &doc,
        &mut self_findings,
    );
    crate::text_checks::scan_text_file("tools/bistre-tool/src/tests.rs", &doc, &mut self_findings);
    assert!(
        self_findings.is_empty(),
        "self files must not self-trigger: {self_findings:?}"
    );
}

#[test]
fn doc_checks_flag_retired_legacy_refs_and_agents_md_budget() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_stale_legacy_ref_test")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/plan")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("justfile"), "check:\n    echo ok\n")?;
    crate::io_util::write_string(
        &root.join("docs/UI_DESIGN.md"),
        concat!(
            "# UI\n",
            "Living Folio replaces message bubbles with a direct dart:ffi bridge.\n",
            "Retired: FRB, flutter_rust_bridge, layout_mode.\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join(".agents/skills/plan/SKILL.md"),
        "Run bistre-lint-ast and `just guard` before merge.\n",
    )?;
    let oversized_agents = format!("# AGENTS.md\n{}\n", "a".repeat(7100));
    crate::io_util::write_string(&root.join("AGENTS.md"), &oversized_agents)?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    let stale: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "doc-stale-ref")
        .collect();
    assert_eq!(
        stale.len(),
        4,
        "expected 4 high-signal doc-stale-ref findings, got: {stale:?}"
    );
    assert!(
        !stale
            .iter()
            .any(|f| f.file == "docs/UI_DESIGN.md" && f.line == 2),
        "explanatory prose must not trigger doc-stale-ref: {stale:?}"
    );
    assert!(
        stale
            .iter()
            .any(|f| f.message.contains("FRB") && f.fix_hint.contains("docs/ARCHITECTURE.md"))
    );
    assert!(
        stale
            .iter()
            .any(|f| f.message.contains("layout_mode") && f.fix_hint.contains("docs/UI_DESIGN.md"))
    );
    assert!(stale.iter().any(|f| {
        f.file == ".agents/skills/plan/SKILL.md"
            && f.message.contains("bistre-lint-ast")
            && f.fix_hint.contains("docs/CI_AND_RELEASE.md")
    }));
    assert!(findings.iter().any(|f| {
        f.file == ".agents/skills/plan/SKILL.md"
            && f.rule == "doc-just-recipe"
            && f.message.contains("just guard")
            && f.fix_hint.contains("docs/CI_AND_RELEASE.md")
    }));
    assert!(findings.iter().any(|f| {
        f.file == "AGENTS.md" && f.rule == "agents-md-budget" && f.fix_hint.contains("docs/*.md")
    }));
    Ok(())
}

#[test]
fn doc_checks_flag_retired_deleted_dependency_refs() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_deleted_dep_ref_test")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("justfile"), "check:\n    echo ok\n")?;
    crate::io_util::write_string(
        &root.join("docs/PROVIDERS_AND_AGENT.md"),
        concat!(
            "# Providers\n",
            "Built-in pure-Rust unified diff formatter and direct tracing log init.\n",
            "Retired deps: imara-diff, imara_diff, tracing-subscriber, tracing_subscriber.\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    let stale: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "doc-stale-ref")
        .collect();
    assert_eq!(
        stale.len(),
        4,
        "expected 4 retired deleted-dependency findings, got: {stale:?}"
    );
    assert!(
        !stale
            .iter()
            .any(|f| f.file == "docs/PROVIDERS_AND_AGENT.md" && f.line == 2),
        "clean prose must not trigger doc-stale-ref: {stale:?}"
    );
    assert!(stale.iter().any(|f| {
        f.message.contains("imara-diff") && f.fix_hint.contains("docs/PROVIDERS_AND_AGENT.md")
    }));
    assert!(stale.iter().any(|f| {
        f.message.contains("imara_diff") && f.fix_hint.contains("docs/PROVIDERS_AND_AGENT.md")
    }));
    assert!(stale.iter().any(|f| {
        f.message.contains("tracing-subscriber") && f.fix_hint.contains("docs/ARCHITECTURE.md")
    }));
    assert!(stale.iter().any(|f| {
        f.message.contains("tracing_subscriber") && f.fix_hint.contains("docs/ARCHITECTURE.md")
    }));
    Ok(())
}

#[test]
fn doc_checks_flag_retired_markdown_fallback_and_wire_stream_refs() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_retired_fallback_wire_test")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("justfile"), "check:\n    echo ok\n")?;
    crate::io_util::write_string(
        &root.join("docs/ARCHITECTURE.md"),
        concat!(
            "# Architecture\n",
            "Streaming Markdown projection uses Rust StreamFrameProjector via StreamingMarkdownTracker.\n",
            "Retired: DartStreamFallback, streaming_markdown_fallback, stripMarkdownSnippet, wire_stream_blocks, wire_stream_gemini.\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    let stale: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "doc-stale-ref")
        .collect();
    assert_eq!(
        stale.len(),
        5,
        "expected 5 retired markdown-fallback / snippet / wire-stream findings, got: {stale:?}"
    );
    assert!(
        !stale
            .iter()
            .any(|f| f.file == "docs/ARCHITECTURE.md" && f.line == 2),
        "clean prose must not trigger doc-stale-ref: {stale:?}"
    );
    assert!(stale.iter().any(|f| {
        f.message.contains("DartStreamFallback") && f.fix_hint.contains("docs/ARCHITECTURE.md")
    }));
    assert!(stale.iter().any(|f| {
        f.message.contains("streaming_markdown_fallback")
            && f.fix_hint.contains("docs/ARCHITECTURE.md")
    }));
    assert!(stale.iter().any(|f| {
        f.message.contains("stripMarkdownSnippet") && f.fix_hint.contains("strip_markdown_snippet")
    }));
    assert!(stale.iter().any(|f| {
        f.message.contains("wire_stream_blocks")
            && f.fix_hint.contains("docs/PROVIDERS_AND_AGENT.md")
    }));
    assert!(stale.iter().any(|f| {
        f.message.contains("wire_stream_gemini")
            && f.fix_hint.contains("docs/PROVIDERS_AND_AGENT.md")
    }));

    let mut dart_findings = Vec::new();
    crate::text_checks::scan_text_file(
        "apps/bistre_app/lib/features/shell/chrome/global_search_hit_card.dart",
        "String stripMarkdownSnippet(String raw) => raw;\n",
        &mut dart_findings,
    );
    assert!(
        dart_findings.iter().any(|f| {
            f.rule == "dart-retired-ref"
                && f.message.contains("stripMarkdownSnippet")
                && f.fix_hint.contains("strip_markdown_snippet")
        }),
        "expected dart-retired-ref for stripMarkdownSnippet, got: {dart_findings:?}"
    );
    Ok(())
}

#[test]
fn workflow_doc_sync_flags_non_pr_jobs_in_pull_request_sections() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_workflow_doc_sync_test")?;
    std::fs::create_dir_all(root.join(".github/workflows")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;

    crate::io_util::write_string(
        &root.join(".github/workflows/ci.yml"),
        concat!(
            "name: CI\n",
            "on:\n",
            "  push:\n",
            "    branches: [\"main\"]\n",
            "  pull_request:\n",
            "    branches: [\"main\"]\n",
            "  schedule:\n",
            "    - cron: \"0 4 * * *\"\n",
            "jobs:\n",
            "  guard-and-lint:\n",
            "    name: Guard & Static Analysis\n",
            "  workflow-security:\n",
            "    name: Workflow & CI Script Checks\n",
            "    if: needs.plan.outputs.security == 'true' || github.ref == 'refs/heads/main'\n",
            "  packaging-validate:\n",
            "    name: Packaging Validation\n",
            "    if: needs.plan.outputs.packaging == 'true' && github.event_name != 'pull_request'\n",
            "  flutter-desktop:\n",
            "    name: Desktop Release & Perf\n",
            "    if: needs.plan.outputs.desktop == 'true' && (github.event_name == 'schedule' || github.event_name == 'merge_group')\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join(".github/workflows/codeql.yml"),
        concat!(
            "name: CodeQL\n",
            "on:\n",
            "  push:\n",
            "    branches: [\"main\"]\n",
            "  schedule:\n",
            "    - cron: \"0 3 * * 1\"\n",
            "jobs:\n",
            "  analyze:\n",
            "    name: CodeQL\n",
        ),
    )?;

    // Negative case: main-only and nightly-only jobs listed under Pull requests.
    crate::io_util::write_string(
        &root.join("docs/CI_AND_RELEASE.md"),
        concat!(
            "# CI\n\n",
            "## CI Tiers\n\n",
            "1. **Pull requests (fast Linux gates)**: `guard-and-lint`, `workflow-security`, `packaging-validate`, `flutter-desktop`, CodeQL, and Mutation Testing.\n",
            "2. **Push to `main`**: `ci.yml` adds `packaging-validate` and `codeql.yml` runs CodeQL.\n",
            "3. **Nightly schedule**: adds `flutter-desktop` and Mutation Testing.\n",
        ),
    )?;

    let mut bad_findings = Vec::new();
    crate::workflow_checks::check_workflow_doc_sync(&root, &mut bad_findings);

    let rules: Vec<&str> = bad_findings.iter().map(|f| f.rule.as_str()).collect();
    assert!(
        rules.iter().all(|&r| r == "workflow-doc-sync"),
        "unexpected rules: {bad_findings:?}"
    );
    assert!(
        bad_findings.iter().all(|f| f.line == 5),
        "only the Pull requests line should fail, got: {bad_findings:?}"
    );
    for expected in [
        "packaging-validate",
        "flutter-desktop",
        "codeql",
        "mutation testing",
    ] {
        assert!(
            bad_findings
                .iter()
                .any(|f| f.message.to_ascii_lowercase().contains(expected)),
            "expected workflow-doc-sync finding for `{expected}`, got: {bad_findings:?}"
        );
    }

    // Positive case: PR tier lists only PR jobs; main/nightly tiers list non-PR jobs.
    crate::io_util::write_string(
        &root.join("docs/CI_AND_RELEASE.md"),
        concat!(
            "# CI\n\n",
            "## CI Tiers\n\n",
            "1. **Pull requests (fast Linux gates)**: `guard-and-lint` and `workflow-security`.\n",
            "2. **Push to `main`**: `ci.yml` adds `packaging-validate` and `codeql.yml` runs CodeQL.\n",
            "3. **Nightly schedule**: adds `flutter-desktop` and Mutation Testing.\n",
        ),
    )?;

    let mut ok_findings = Vec::new();
    crate::workflow_checks::check_workflow_doc_sync(&root, &mut ok_findings);
    let _cleanup = std::fs::remove_dir_all(&root);
    assert!(
        ok_findings.is_empty(),
        "expected clean docs/CI_AND_RELEASE.md to pass workflow-doc-sync, got: {ok_findings:?}"
    );
    assert!(!crate::workflow_checks::expr_allows_pull_request(
        "${{ github.event_name == 'push' }}"
    ));
    assert!(!crate::workflow_checks::expr_allows_pull_request(
        "'refs/heads/main' == github.ref"
    ));
    assert!(!crate::workflow_checks::expr_allows_pull_request(
        "!(github.event_name == 'pull_request')"
    ));
    assert!(!crate::workflow_checks::expr_allows_pull_request(
        "github.event_name == 'schedule'"
    ));
    assert!(crate::workflow_checks::expr_allows_pull_request(
        "${{ github.event_name == 'pull_request' || github.event_name == 'push' }}"
    ));
    Ok(())
}

#[test]
fn workflow_doc_sync_flags_undocumented_workflows() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_workflow_doc_sync_missing_test")?;
    std::fs::create_dir_all(root.join(".github/workflows")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;

    crate::io_util::write_string(
        &root.join(".github/workflows/ci.yml"),
        "name: CI\non:\n  pull_request:\njobs:\n  lint:\n    name: Lint\n",
    )?;
    crate::io_util::write_string(
        &root.join(".github/workflows/publish-demo-assets.yml"),
        "name: Publish Demo Assets\non:\n  workflow_dispatch:\njobs:\n  publish:\n    name: Publish Demo Assets\n",
    )?;

    // Negative case: publish-demo-assets.yml missing and my-ci.yml must not satisfy ci.yml.
    crate::io_util::write_string(
        &root.join("docs/CI_AND_RELEASE.md"),
        "# CI\n\n## CI Tiers\n\n1. Automation: `my-ci.yml` only.\n",
    )?;
    let mut bad_findings = Vec::new();
    crate::workflow_checks::check_workflow_doc_sync(&root, &mut bad_findings);
    assert_eq!(bad_findings.len(), 2, "got: {bad_findings:?}");
    assert!(bad_findings.iter().all(|f| f.rule == "workflow-doc-sync"));
    assert!(bad_findings.iter().any(|f| f.message.contains("ci.yml")));
    assert!(
        bad_findings
            .iter()
            .any(|f| f.message.contains("publish-demo-assets.yml"))
    );

    // Positive case: both workflows documented in docs/CI_AND_RELEASE.md.
    crate::io_util::write_string(
        &root.join("docs/CI_AND_RELEASE.md"),
        "# CI\n\n## CI Tiers\n\n1. Automation: `.github/workflows/ci.yml` and `publish-demo-assets.yml`.\n",
    )?;
    let mut ok_findings = Vec::new();
    crate::workflow_checks::check_workflow_doc_sync(&root, &mut ok_findings);
    let _cleanup = std::fs::remove_dir_all(&root);
    assert!(
        ok_findings.is_empty(),
        "expected documented workflows to pass, got: {ok_findings:?}"
    );
    Ok(())
}

#[test]
fn settings_ui_parity_requires_explicit_classification_on_every_field() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_settings_ui_parity_test")?;
    crate::io_util::write_string(
        &root.join("crates/bistre-protocol/src/settings.rs"),
        concat!(
            "pub struct AppSettings {\n",
            "    #[setting(ui_key = \"appearance.theme\")]\n",
            "    pub theme: String,\n",
            "    #[setting(internal = \"Window geometry persisted automatically\")]\n",
            "    pub window_bounds_json: String,\n",
            "    pub unannotated_field: bool,\n",
            "    #[setting(ui_key = \"\")]\n",
            "    pub empty_ui_key: String,\n",
            "    #[setting(ui_key = \"a.b\", internal = \"conflict\")]\n",
            "    pub both_classified: bool,\n",
            "}\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::settings_checks::check_settings_ui_parity(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 3, "expected 3 findings, got: {findings:?}");
    assert!(findings.iter().all(|f| f.rule == "settings-ui-parity"));
    assert!(findings.iter().all(|f| f.fix_hint.contains("AGENTS.md")));
    for bad in ["unannotated_field", "empty_ui_key", "both_classified"] {
        assert!(
            findings.iter().any(|f| f.message.contains(bad)),
            "expected finding for `{bad}`, got: {findings:?}"
        );
    }
    assert!(
        !findings
            .iter()
            .any(|f| f.message.contains("theme") || f.message.contains("window_bounds_json"))
    );
    Ok(())
}

#[test]
fn perf_matches_windows_daemon_cim_json() {
    use crate::perf::{ProcessMemory, normalize_windows_match_path, parse_windows_daemon_cim_json};

    assert_eq!(
        normalize_windows_match_path(r"\\?\C:\Users\runneradmin\AppData\Local\Temp\bistre\data\"),
        "c:/users/runneradmin/appdata/local/temp/bistre/data"
    );
    assert_eq!(
        normalize_windows_match_path(r"\\?\UNC\server\share\bistre\data"),
        "//server/share/bistre/data"
    );

    let cim_array = r#"[
        {
            "ProcessId": 1001,
            "CommandLine": "\"C:\\bistre\\bistre-daemon.exe\" --active-scoped --data-dir C:\\Users\\runneradmin\\AppData\\Local\\Temp\\other\\data",
            "WorkingSetSize": 99000000,
            "PrivatePageCount": 55000000,
            "ThreadCount": 9
        },
        {
            "ProcessId": 2002,
            "CommandLine": "\"C:\\bistre\\bistre-daemon.exe\" --active-scoped --data-dir \"\\\\?\\C:\\Users\\runneradmin\\AppData\\Local\\Temp\\bistre_perf_rel_[1]\\data\"",
            "WorkingSetSize": 18874368,
            "PrivatePageCount": 10485760,
            "ThreadCount": 6
        }
    ]"#;
    let matched = parse_windows_daemon_cim_json(
        cim_array,
        &[
            r"C:\Users\runneradmin\AppData\Local\Temp\bistre_perf_rel_[1]\data",
            r"C:\Users\RUNNER~1\AppData\Local\Temp\bistre_perf_rel_[1]\data",
        ],
    );
    assert_eq!(
        matched,
        Some(ProcessMemory {
            working_set_bytes: 18_874_368,
            private_bytes: Some(10_485_760),
            thread_count: Some(6),
            ..ProcessMemory::default()
        })
    );

    let single_obj = r#"{
        "ProcessId": 3003,
        "CommandLine": "C:\\bistre\\bistre-daemon.exe --active-scoped --data-dir C:\\Users\\runneradmin\\Temp\\run0\\data",
        "WorkingSetSize": 16777216,
        "PageFileUsage": 8192,
        "ThreadCount": 5
    }"#;
    assert_eq!(
        parse_windows_daemon_cim_json(single_obj, &[r"C:\Users\runneradmin\Temp\run0\data"]),
        Some(ProcessMemory {
            working_set_bytes: 16_777_216,
            private_bytes: Some(8_192 * 1024),
            thread_count: Some(5),
            ..ProcessMemory::default()
        })
    );
    assert_eq!(
        parse_windows_daemon_cim_json(single_obj, &[r"C:\Users\RUNNER~1\Temp\run0\data"]),
        None
    );
    assert_eq!(
        parse_windows_daemon_cim_json("", &[r"C:\Users\runneradmin\Temp\run0\data"]),
        None
    );
}

#[test]
fn perf_windows_cim_prefers_resident_private_working_set_over_commit() -> Result<(), String> {
    use crate::perf::{
        MetricStatus, ProcessMemory, evaluate_release_metrics, parse_windows_cim_memory_json,
        parse_windows_daemon_cim_json,
    };
    use crate::size_check::TargetPlatform;

    // Headless windows-2025 after post-boot working-set trim: 2 MiB resident WS,
    // 1 MiB resident private WS, 161 MiB virtual commit charge (PrivatePageCount).
    let trimmed_app_json = r#"{
        "WorkingSetSize": 2097152,
        "WorkingSetPrivate": 1048576,
        "PrivatePageCount": 168820736,
        "PageFileUsage": 164864,
        "ThreadCount": 14
    }"#;
    let app_mem = parse_windows_cim_memory_json(trimmed_app_json)
        .ok_or_else(|| "expected Windows app memory parse".to_owned())?;
    assert_eq!(
        app_mem,
        ProcessMemory {
            working_set_bytes: 2 * 1024 * 1024,
            private_bytes: Some(1024 * 1024),
            thread_count: Some(14),
            ..ProcessMemory::default()
        }
    );

    let daemon_json = r#"{
        "ProcessId": 4004,
        "CommandLine": "C:\\bistre\\bistre-daemon.exe --active-scoped --data-dir C:\\Temp\\run0\\data",
        "WorkingSetSize": 12582912,
        "WorkingSetPrivate": 6291456,
        "PrivatePageCount": 25165824,
        "ThreadCount": 5
    }"#;
    let daemon_mem = parse_windows_daemon_cim_json(daemon_json, &[r"C:\Temp\run0\data"])
        .ok_or_else(|| "expected Windows daemon memory parse".to_owned())?;
    assert_eq!(daemon_mem.private_bytes, Some(6 * 1024 * 1024));

    let ok_metrics = evaluate_release_metrics(
        TargetPlatform::Windows,
        &[18],
        &[24],
        Some(app_mem),
        Some(daemon_mem),
    )?;
    assert!(ok_metrics.iter().all(|m| m.status == MetricStatus::Ok));

    // When WorkingSetPrivate is null, fallback still reads PrivatePageCount.
    let null_ws_priv = r#"{
        "WorkingSetSize": 41943040,
        "WorkingSetPrivate": null,
        "PrivatePageCount": 31457280,
        "ThreadCount": 10
    }"#;
    let fallback_mem = parse_windows_cim_memory_json(null_ws_priv)
        .ok_or_else(|| "expected fallback parse".to_owned())?;
    assert_eq!(fallback_mem.private_bytes, Some(30 * 1024 * 1024));

    // Resident private working set over 110 MiB hard-fail still fails.
    let bloated_json = r#"{
        "WorkingSet": 146800640,
        "WorkingSetPrivate": 136314880,
        "PrivatePageCount": 168820736,
        "ThreadCount": 18
    }"#;
    let bloated_mem = parse_windows_cim_memory_json(bloated_json)
        .ok_or_else(|| "expected bloated parse".to_owned())?;
    let fail_metrics = evaluate_release_metrics(
        TargetPlatform::Windows,
        &[80],
        &[90],
        Some(bloated_mem),
        Some(daemon_mem),
    )?;
    let priv_metric = fail_metrics
        .iter()
        .find(|m| m.name == "desktop_idle_private_mib")
        .ok_or_else(|| "missing desktop_idle_private_mib".to_owned())?;
    assert_eq!(priv_metric.value, 130);
    assert_eq!(priv_metric.status, MetricStatus::Fail);
    Ok(())
}

#[test]
fn perf_reads_daemon_pid_canonical_scratch() -> Result<(), String> {
    use crate::perf::parse_daemon_pid_file;

    let root = crate::io_util::create_scratch_dir("bistre_perf_pid_test")?;
    let canon =
        std::fs::canonicalize(&root).map_err(|err| format!("canonicalize failed: {err}"))?;
    let expected = crate::io_util::strip_windows_verbatim_str(&canon.to_string_lossy());
    assert_eq!(root.to_string_lossy(), expected);

    let pid_file = root.join("daemon.pid");
    assert_eq!(parse_daemon_pid_file(&pid_file), None);

    crate::io_util::write_string(&pid_file, "4242\n")?;
    assert_eq!(parse_daemon_pid_file(&pid_file), Some(4242));

    crate::io_util::write_string(&pid_file, "0\n")?;
    assert_eq!(parse_daemon_pid_file(&pid_file), None);

    crate::io_util::write_string(&pid_file, "not-a-pid")?;
    assert_eq!(parse_daemon_pid_file(&pid_file), None);

    let _cleanup = std::fs::remove_dir_all(&root);
    Ok(())
}

#[test]
fn catches_ffi_calls_inside_debug_assert_macros_and_allows_safe_assertions() {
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
fn minimal_markdown_flags_all_forbidden_constructs_on_scoped_docs() {
    let em = '\u{2014}';
    let bad_doc = format!(
        concat!(
            "# Title\n",
            "Bold with **stars** here.\n",
            "Bold with __underscores__ here.\n",
            "Italic with *stars* here.\n",
            "Italic with _underscores_ here.\n",
            "| Col A | Col B |\n",
            "|---|---|\n",
            "> A blockquote line.\n",
            "#### Level 4 Heading\n",
            "##### Level 5 Heading\n",
            "Em dash {em} forbidden.\n",
            "Bold wrapping **`code`** here.\n",
        ),
        em = em
    );

    for rel in [
        "AGENTS.md",
        "CONTRIBUTING.md",
        "README.md",
        "SOUL.md",
        "docs/ARCHITECTURE.md",
        "docs/UI_DESIGN.md",
    ] {
        let mut findings = Vec::new();
        crate::text_checks::scan_text_file(rel, &bad_doc, &mut findings);
        let md_lines: Vec<usize> = findings
            .iter()
            .filter(|f| f.rule == "doc-minimal-markdown")
            .map(|f| f.line)
            .collect();
        assert_eq!(
            md_lines,
            vec![2, 3, 4, 5, 6, 7, 8, 9, 10, 12],
            "expected all forbidden markdown lines in {rel}, got: {findings:?}"
        );
        assert!(
            findings
                .iter()
                .any(|f| f.rule == "no-em-dash" && f.line == 11),
            "expected no-em-dash on line 11 in {rel}, got: {findings:?}"
        );
    }

    let out_of_scope = "CHANGELOG.md";
    let mut findings = Vec::new();
    crate::text_checks::scan_text_file(out_of_scope, &bad_doc, &mut findings);
    assert!(
        !findings.iter().any(|f| f.rule == "doc-minimal-markdown"),
        "out-of-scope doc {out_of_scope} must not trigger doc-minimal-markdown: {findings:?}"
    );
}

#[test]
fn minimal_markdown_allows_valid_docs_inline_code_and_fences() {
    let valid_doc = concat!(
        "# Top Heading\n",
        "## Section Heading\n",
        "### Subsection Heading\n",
        "\n",
        "Plain paragraph with `snake_case_ident`, `*const u8`, `*mut c_void`, `a | b`, and `> quote`.\n",
        "Double backticks ``**bold** and _italic_`` stay ignored.\n",
        "Comparison >= 4.5:1 and intraword foo_bar_baz are allowed.\n",
        "\n",
        "- Dash bullet with `docs/*.md` and `cargo clippy`.\n",
        "* Star bullet with 2 * 3 = 6 and `*ptr`.\n",
        "  * Nested star bullet with `my_var_name`.\n",
        "1. Numbered item with `bistre_app`.\n",
        "\n",
        "```markdown\n",
        "#### Heading inside fence\n",
        "**bold** and *italic* and _italic_ and __bold__\n",
        "| Col A | Col B |\n",
        "> Blockquote inside fence\n",
        "```\n",
        "\n",
        "~~~\n",
        "**bold inside tilde fence**\n",
        "~~~\n",
    );

    for rel in [
        "AGENTS.md",
        "CONTRIBUTING.md",
        "README.md",
        "SOUL.md",
        "docs/CI_AND_RELEASE.md",
    ] {
        let mut findings = Vec::new();
        crate::text_checks::scan_text_file(rel, valid_doc, &mut findings);
        assert!(
            findings.is_empty(),
            "expected valid minimal markdown in {rel} to pass, got: {findings:?}"
        );
    }
}

#[test]
fn dead_c_abi_export_flags_unreferenced_safe_and_unsafe_exports() -> Result<(), String> {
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
    crate::orphan_checks::check_dead_c_abi_exports(&dir, &mut findings);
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
    crate::orphan_checks::check_dead_c_abi_exports(&dir, &mut findings);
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
    crate::orphan_checks::check_dead_c_abi_exports(&dir, &mut findings);
    let _ = std::fs::remove_dir_all(&dir);

    assert_eq!(findings.len(), 1, "unexpected findings: {findings:?}");
    let first = findings.first().ok_or("missing expected finding")?;
    assert_eq!(first.rule, "dead-c-abi-export");
    assert_eq!(first.file, "crates/bistre-ffi/src/c_abi/runtime.rs");
    assert!(first.message.contains("bistre_dead_in_submodule"));
    Ok(())
}

fn count_prod_sloc(src: &str) -> usize {
    let mut in_block_comment = false;
    let mut count = 0;
    for line in src.lines() {
        let trimmed = line.trim();
        if in_block_comment {
            if let Some(idx) = trimmed.find("*/") {
                in_block_comment = false;
                let rest = trimmed.get(idx + 2..).unwrap_or("").trim();
                if !rest.is_empty() && !rest.starts_with("//") {
                    count += 1;
                }
            }
            continue;
        }
        if trimmed.is_empty() || trimmed.starts_with("//") {
            continue;
        }
        if trimmed.starts_with("/*") {
            if !trimmed.contains("*/") {
                in_block_comment = true;
            }
            continue;
        }
        count += 1;
    }
    count
}

#[test]
fn bistre_tool_prod_files_stay_within_sloc_budget() -> Result<(), String> {
    const MAX_PROD_SLOC: usize = 450;
    const MIN_PROD_SLOC: usize = 30;

    let src_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut checked = std::collections::BTreeSet::new();
    for path in crate::io_util::collect_files(&src_root) {
        if path
            .extension()
            .is_none_or(|ext| !ext.eq_ignore_ascii_case("rs"))
        {
            continue;
        }
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if name == "tests.rs" || name.ends_with("_tests.rs") {
            continue;
        }
        let rel = path
            .strip_prefix(&src_root)
            .map_err(|err| format!("failed to strip prefix {}: {err}", path.display()))?
            .to_string_lossy()
            .replace('\\', "/");
        let src = std::fs::read_to_string(&path)
            .map_err(|err| format!("failed to read {}: {err}", path.display()))?;
        let sloc = count_prod_sloc(&src);
        assert!(
            sloc <= MAX_PROD_SLOC,
            "tools/bistre-tool/src/{rel} has {sloc} prod SLOC (budget <= {MAX_PROD_SLOC})"
        );
        if name != "mod.rs" {
            assert!(
                sloc >= MIN_PROD_SLOC,
                "tools/bistre-tool/src/{rel} has {sloc} prod SLOC (no <{MIN_PROD_SLOC}-SLOC splinters)"
            );
        }
        checked.insert(rel);
    }

    assert!(
        checked.len() >= 25,
        "expected at least 25 production files under tools/bistre-tool/src/, found {}",
        checked.len()
    );
    for required in [
        "doc_checks/mod.rs",
        "doc_checks/links.rs",
        "doc_checks/refs.rs",
        "doc_checks/minimal_markdown.rs",
        "doc_checks/parity.rs",
    ] {
        assert!(
            checked.contains(required),
            "expected {required} to be checked by SLOC guard"
        );
    }
    Ok(())
}

#[test]
fn doc_mandate_parity_flags_missing_mandates_and_passes_complete_docs() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_mandate_parity_test")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/demo")).map_err(|e| e.to_string())?;

    let complete = concat!(
        "# Complete Doc\n",
        "Direct architectural replacement mandate: reject timid incremental patches, replace weak layers from scratch, beat ground-truth baselines, and never relax stretch targets.\n",
        "Maximizing User Experience grounded in objective human visual psychology (OKLCH, APCA/WCAG, Gestalt, Fitts).\n",
        "Original local-first design: analyze user friction directly; never clone competitor UI; design original local-first workflows.\n",
        "Preserve Bistre dark brown soot-and-sepia pigment palette and reserve red strictly for critical or destructive actions.\n",
        "UI/UX Design Specification: APCA Lc floors, 720 dp prose rail, FontFeature.tabularFigures(), <= 1.5 dp alignment, and test/ui_guards/.\n",
        "Smooth motion and scrolling: critically damped vsync transitions and smooth scrolling via BistreScrollBehavior.\n",
        "KISS anti-hardcode: only OpenRouter, OpenAI, Anthropic, and Google built in; forbid extra provider presets and canned prompt templates.\n",
        "Minimalist code and empirical code architecture: Ousterhout deep modules, shallow nesting via early returns, zero atoms of confusion, locality of behavior, pure-core / effectful-shell.\n",
        "Rust: parse, don't validate, typestate, closed enums, cache-friendly zero-copy layouts. Flutter: const widgets, exhaustive sealed switch, RepaintBoundary.\n",
        "Show-don't-tell UI/UX: communicate visually and strip redundant prose.\n",
        "Unlimited-item scaling: use vertical lists or fuzzy-searchable dropdowns instead of horizontal chip rows.\n",
        "UI verification: 60 fps MP4 walkthroughs (16 ms VSYNC steps), static PNG screenshots, and Linux gallery goldens.\n",
        "Strict technical writing: minimal markdown, zero U+2014 em dashes, and zero buzzwords.\n",
        "Ban colorized left-border blockquote and callout styles; use rounded-rectangle containers with uniform 1px hairline borders.\n",
    );
    crate::io_util::write_string(&root.join("SOUL.md"), complete)?;
    crate::io_util::write_string(
        &root.join("AGENTS.md"),
        "# AGENTS.md\nReplace weak layers from scratch without rejecting timid patches; show-don't-tell; unlimited vertical fuzzy dropdowns over horizontal chips.\n",
    )?;
    crate::io_util::write_string(
        &root.join("docs/UI_DESIGN.md"),
        "# UI\nDirect architectural replacement from scratch rejecting timid tweaks against baselines; unlimited vertical fuzzy lists over horizontal chips.\n",
    )?;
    crate::io_util::write_string(
        &root.join(".agents/skills/demo/SKILL.md"),
        "---\nname: demo\n---\n# Demo\nDirect architectural replacement from scratch rejecting timid tweaks against baselines, show-don't-tell, and unlimited vertical dropdowns over horizontal chips without search.\n",
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_mandate_parity(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        !findings.iter().any(|f| f.file == "SOUL.md"),
        "complete SOUL.md must pass parity: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| f.file == "AGENTS.md"
            && f.rule == "doc-mandate-parity"
            && f.message.contains("direct architectural replacement")),
        "expected missing direct architectural replacement mandate in AGENTS.md: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| f.file == "docs/UI_DESIGN.md"
            && f.rule == "doc-mandate-parity"
            && f.message.contains("show-don't-tell")),
        "expected missing show-don't-tell finding in docs/UI_DESIGN.md: {findings:?}"
    );
    assert!(
        findings
            .iter()
            .any(|f| f.file == ".agents/skills/demo/SKILL.md"
                && f.rule == "doc-mandate-parity"
                && f.message.contains("unlimited-item")),
        "expected missing fuzzy search finding in skill: {findings:?}"
    );
    Ok(())
}

#[test]
fn agents_md_budget_enforces_60_lines_and_10_invariants() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_agents_budget_test")?;
    crate::io_util::write_string(&root.join("justfile"), "check:\n    echo ok\n")?;

    let mut eleven_invariants = String::from("# AGENTS.md\n\n## Core Invariants\n\n");
    for i in 1..=11 {
        use std::fmt::Write as _;
        writeln!(eleven_invariants, "{i}. Invariant {i}.").map_err(|e| e.to_string())?;
    }
    crate::io_util::write_string(&root.join("AGENTS.md"), &eleven_invariants)?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
    assert!(
        findings.iter().any(|f| {
            f.file == "AGENTS.md"
                && f.rule == "agents-md-budget"
                && f.message.contains("11 invariants")
        }),
        "expected 11 invariants to fail agents-md-budget: {findings:?}"
    );

    let sixty_one_lines = "# AGENTS.md\n".repeat(61);
    crate::io_util::write_string(&root.join("AGENTS.md"), &sixty_one_lines)?;
    findings.clear();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);
    assert!(
        findings.iter().any(|f| {
            f.file == "AGENTS.md" && f.rule == "agents-md-budget" && f.message.contains("61 lines")
        }),
        "expected 61 lines to fail agents-md-budget: {findings:?}"
    );
    Ok(())
}

#[test]
fn minimal_markdown_covers_skills_and_skips_yaml_frontmatter() {
    let skill_doc = concat!(
        "---\n",
        "name: demo_skill\n",
        "description: Handles _frontmatter_ and **yaml** safely\n",
        "---\n",
        "# Skill\n",
        "Valid paragraph with `inline_code` and `~~ignored~~`.\n",
        "Forbidden **bold** in skill body.\n",
        "#### Forbidden level 4 heading.\n",
        "---\n",
        "Forbidden ~~strikethrough~~ text.\n",
    );
    let mut findings = Vec::new();
    crate::text_checks::scan_text_file(".agents/skills/demo/SKILL.md", skill_doc, &mut findings);
    let md_lines: Vec<usize> = findings
        .iter()
        .filter(|f| f.rule == "doc-minimal-markdown")
        .map(|f| f.line)
        .collect();
    assert_eq!(
        md_lines,
        vec![7, 8, 9, 10],
        "expected YAML frontmatter skipped and bold/h4/hr/strikethrough flagged: {findings:?}"
    );
}

#[test]
fn no_em_dash_flags_escaped_u2014_in_l10n_dart_rust_and_literal_in_skills() {
    let escaped_json = ["{ \"msg\": \"Hello ", "\\u", "2014 world\" }\n"].concat();
    let mut findings = Vec::new();
    crate::text_checks::scan_text_file(
        "l10n/catalog/en.bistre-l10n.json",
        &escaped_json,
        &mut findings,
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "no-em-dash" && f.line == 1),
        "expected escaped U+2014 in l10n catalog to fail no-em-dash: {findings:?}"
    );

    let escaped_dart = ["const s = 'Hello ", "\\u", "2014 world';\n"].concat();
    findings.clear();
    crate::text_checks::scan_text_file(
        "apps/bistre_app/lib/features/chat/sample.dart",
        &escaped_dart,
        &mut findings,
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "no-em-dash" && f.line == 1),
        "expected escaped U+2014 in Dart UI file to fail no-em-dash: {findings:?}"
    );

    findings.clear();
    crate::text_checks::scan_text_file(
        "apps/bistre_app/lib/features/chat/timeline/activity_timeline_helpers.dart",
        &escaped_dart,
        &mut findings,
    );
    assert!(
        findings.is_empty(),
        "expected audited regex sanitizer file to allow escaped U+2014: {findings:?}"
    );

    let escaped_rust = ["const S: &str = \"Hello ", "\\u{", "2014} world\";\n"].concat();
    findings.clear();
    crate::text_checks::scan_text_file(
        "crates/bistre-protocol/src/sample.rs",
        &escaped_rust,
        &mut findings,
    );
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "no-em-dash" && f.line == 1),
        "expected escaped U+2014 in Rust prod file to fail no-em-dash: {findings:?}"
    );

    let skill_em = format!("# Skill\nBad {} dash.\n", '\u{2014}');
    findings.clear();
    crate::text_checks::scan_text_file(".agents/skills/plan/SKILL.md", &skill_em, &mut findings);
    assert!(
        findings
            .iter()
            .any(|f| f.rule == "no-em-dash" && f.line == 2),
        "expected literal U+2014 in skill to fail no-em-dash: {findings:?}"
    );
}

#[test]
fn catches_reintroduced_off_worker_in_place_and_unguarded_block_in_place() {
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
fn allows_audited_block_in_place_bridges_tests_and_unrelated_in_place_names() {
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
fn release_prepare_infers_bump_from_conventional_commits() {
    use crate::version::{ReleaseBump, infer_release_bump};

    let maintenance = vec![
        "chore(deps): bump serde".to_owned(),
        "docs: clarify setup".to_owned(),
        "ci: tighten workflow cache".to_owned(),
        "test(core): add deterministic proof".to_owned(),
    ];
    assert_eq!(infer_release_bump(&maintenance), None);

    let patch_only = vec![
        "chore: tidy".to_owned(),
        "perf(core): cache tool schemas".to_owned(),
        "refactor(protocol): simplify codec".to_owned(),
        "fix(ui): clamp popover".to_owned(),
    ];
    assert_eq!(infer_release_bump(&patch_only), Some(ReleaseBump::Patch));

    let with_feat = vec![
        "fix(core): race guard".to_owned(),
        "feat(ui): add release train status".to_owned(),
        "docs: update guide".to_owned(),
    ];
    assert_eq!(infer_release_bump(&with_feat), Some(ReleaseBump::Minor));
}

#[test]
fn release_prepare_renders_and_prepends_changelog_without_em_dash() {
    use crate::version::{prepend_changelog_section, render_changelog_section};

    let em = char::from_u32(0x2014).unwrap_or('-');
    let subjects = vec![
        format!("feat(ui): polish composer {em} fast path (#772)"),
        "fix(core): eliminate auto-resume race (#790)".to_owned(),
        "perf(dag): zero-clone branch fold (#785)".to_owned(),
        "refactor(core): split dispatch (#780)".to_owned(),
        "chore(guards): tighten checks (#793)".to_owned(),
    ];
    let section = render_changelog_section("v2.9.0", &subjects);
    assert!(section.starts_with("## v2.9.0\n"));
    assert!(section.contains("### Added\n\n- polish composer - fast path (#772)"));
    assert!(section.contains("### Fixed\n\n- eliminate auto-resume race (#790)"));
    assert!(
        section
            .contains("### Internal\n\n- zero-clone branch fold (#785)\n- split dispatch (#780)")
    );
    assert!(!section.contains("tighten checks"));
    assert!(!section.contains(em));

    let existing = "# Changelog\n\nIntro line.\n\n## v2.8.0\n\n### Added\n\n- Old item\n";
    let updated = prepend_changelog_section(existing, "v2.9.0", &section);
    assert!(updated.contains("## v2.9.0"));
    assert!(updated.contains("## v2.8.0"));
    assert!(updated.find("## v2.9.0") < updated.find("## v2.8.0"));

    // Re-running with the same tag replaces the section idempotently.
    let replaced = prepend_changelog_section(&updated, "v2.9.0", &section);
    assert_eq!(replaced, updated);
    assert_eq!(replaced.matches("## v2.9.0").count(), 1);
}

#[test]
fn release_prepare_infers_major_bump_from_breaking_commits() {
    use crate::version::{ReleaseBump, infer_release_bump};

    assert_eq!(ReleaseBump::Major.as_str(), "major");
    assert_eq!(ReleaseBump::parse("major"), Ok(ReleaseBump::Major));
    assert_eq!(ReleaseBump::parse("minor"), Ok(ReleaseBump::Minor));
    assert_eq!(ReleaseBump::parse("patch"), Ok(ReleaseBump::Patch));
    assert!(ReleaseBump::parse("auto").is_err());

    let bang_feat = vec!["feat!: drop legacy protocol".to_owned()];
    assert_eq!(infer_release_bump(&bang_feat), Some(ReleaseBump::Major));

    let bang_scoped_fix = vec![
        "feat(ui): add palette".to_owned(),
        "fix(api)!: tighten response framing".to_owned(),
    ];
    assert_eq!(
        infer_release_bump(&bang_scoped_fix),
        Some(ReleaseBump::Major)
    );

    let footer_breaking = vec![
        "fix(core): race guard".to_owned(),
        "feat(core): new rpc\n\nBREAKING CHANGE: removes v1 endpoint".to_owned(),
    ];
    assert_eq!(
        infer_release_bump(&footer_breaking),
        Some(ReleaseBump::Major)
    );

    let hyphen_footer =
        vec!["chore(config): migrate\n\nBREAKING-CHANGE: renames config key".to_owned()];
    assert_eq!(infer_release_bump(&hyphen_footer), Some(ReleaseBump::Major));

    let feat_then_fix = vec![
        "feat(ui): add sidebar".to_owned(),
        "fix(ui): clamp tooltip".to_owned(),
    ];
    assert_eq!(infer_release_bump(&feat_then_fix), Some(ReleaseBump::Minor));
}

#[test]
fn release_prepare_renders_breaking_changes_before_added_without_em_dash() {
    use crate::version::render_changelog_section;

    let em = char::from_u32(0x2014).unwrap_or('-');
    let commits = vec![
        format!("feat!: drop legacy rpc {em} v1 (#801)"),
        "fix(api)!: tighten auth header (#802)".to_owned(),
        "refactor(core): rewrite bus\n\nBREAKING CHANGE: removes v1 events".to_owned(),
        "feat(ui): add dark theme (#803)".to_owned(),
        "fix(ui): clamp menu (#804)".to_owned(),
    ];
    let section = render_changelog_section("v3.0.0", &commits);
    assert!(section.starts_with("## v3.0.0\n"));
    assert!(section.contains(
        "### Breaking Changes\n\n- drop legacy rpc - v1 (#801)\n- tighten auth header (#802)\n- rewrite bus"
    ));
    assert!(section.contains("### Added\n\n- add dark theme (#803)"));
    assert!(section.contains("### Fixed\n\n- clamp menu (#804)"));
    assert!(section.find("### Breaking Changes") < section.find("### Added"));
    assert!(!section.contains(em));
}

#[test]
fn release_prepare_supports_bump_and_version_overrides_and_mutual_exclusion() -> Result<(), String>
{
    use crate::io_util::{create_scratch_dir, run_cmd};
    use crate::version::{ReleaseBump, ReleasePrepareOptions, prepare_release};

    let root = create_scratch_dir("bistre_release_prepare_overrides")?;
    let git = |args: &[&str]| -> Result<(), String> {
        let out = run_cmd("git", args, &root)?;
        if out.status.success() {
            Ok(())
        } else {
            Err(format!(
                "git {:?} failed: {}",
                args,
                String::from_utf8_lossy(&out.stderr)
            ))
        }
    };

    git(&["init"])?;
    git(&["config", "user.name", "Test User"])?;
    git(&["config", "user.email", "test@example.com"])?;
    write_version_sync_fixture(&root, "2.8.0")?;
    git(&["add", "."])?;
    git(&["commit", "-m", "chore: initial 2.8.0"])?;
    git(&["tag", "v2.8.0"])?;
    crate::io_util::write_string(&root.join("README.md"), "updated\n")?;
    git(&["add", "README.md"])?;
    git(&["commit", "-m", "feat(ui): add release train view"])?;

    let bump_major = prepare_release(
        &root,
        &ReleasePrepareOptions {
            dry_run: true,
            to_ref: None,
            bump_override: Some(ReleaseBump::Major),
            version_override: None,
        },
    )?;
    assert!(bump_major.needs_release);
    assert_eq!(bump_major.next_semver.as_deref(), Some("3.0.0"));
    assert_eq!(bump_major.bump, Some(ReleaseBump::Major));

    let explicit_ver = prepare_release(
        &root,
        &ReleasePrepareOptions {
            dry_run: true,
            to_ref: None,
            bump_override: None,
            version_override: Some("3.0.0".to_owned()),
        },
    )?;
    assert!(explicit_ver.needs_release);
    assert_eq!(explicit_ver.next_semver.as_deref(), Some("3.0.0"));
    assert_eq!(explicit_ver.bump, Some(ReleaseBump::Major));

    let both_err = prepare_release(
        &root,
        &ReleasePrepareOptions {
            dry_run: true,
            to_ref: None,
            bump_override: Some(ReleaseBump::Major),
            version_override: Some("3.0.0".to_owned()),
        },
    );
    assert!(both_err.is_err());

    let equal_ver_err = prepare_release(
        &root,
        &ReleasePrepareOptions {
            dry_run: true,
            to_ref: None,
            bump_override: None,
            version_override: Some("2.8.0".to_owned()),
        },
    );
    assert!(equal_ver_err.is_err());

    let keyword_ver_err = prepare_release(
        &root,
        &ReleasePrepareOptions {
            dry_run: true,
            to_ref: None,
            bump_override: None,
            version_override: Some("major".to_owned()),
        },
    );
    assert!(keyword_ver_err.is_err());

    // When Cargo.toml already exceeds latest tag, default stays needs_release=false,
    // while an explicit higher --version still prepares a release.
    write_version_sync_fixture(&root, "2.9.0")?;
    let already_ahead = prepare_release(
        &root,
        &ReleasePrepareOptions {
            dry_run: true,
            to_ref: None,
            bump_override: None,
            version_override: None,
        },
    )?;
    assert!(!already_ahead.needs_release);

    let ahead_with_override = prepare_release(
        &root,
        &ReleasePrepareOptions {
            dry_run: true,
            to_ref: None,
            bump_override: None,
            version_override: Some("3.0.0".to_owned()),
        },
    )?;
    let _cleanup = std::fs::remove_dir_all(&root);
    assert!(ahead_with_override.needs_release);
    assert_eq!(ahead_with_override.next_semver.as_deref(), Some("3.0.0"));
    Ok(())
}

fn write_version_sync_fixture(root: &std::path::Path, version: &str) -> Result<(), String> {
    crate::io_util::write_string(
        &root.join("Cargo.toml"),
        &format!("[workspace.package]\nversion = \"{version}\"\nedition = \"2024\"\n"),
    )?;
    crate::io_util::write_string(
        &root.join("Cargo.lock"),
        &format!(
            "[[package]]\nname = \"bistre-core\"\nversion = \"{version}\"\n\n[[package]]\nname = \"serde\"\nversion = \"1.0.210\"\n"
        ),
    )?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/pubspec.yaml"),
        &format!("name: bistre_app\nversion: {version}+32\n"),
    )?;
    crate::io_util::write_string(
        &root.join("packaging/windows/bistre.iss"),
        &format!("#ifndef MyAppVersion\r\n  #define MyAppVersion \"{version}\"\r\n#endif\r\n"),
    )?;
    crate::io_util::write_string(
        &root.join("packaging/linux/dev.bistre.bistre_app.metainfo.xml"),
        &format!(
            concat!(
                "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n",
                "<component type=\"desktop-application\">\n",
                "  <releases>\n",
                "    <release version=\"{version}\" date=\"2026-12-24\" />\n",
                "    <release version=\"2.7.0\" date=\"2026-12-21\" />\n",
                "  </releases>\n",
                "</component>\n",
            ),
            version = version,
        ),
    )?;
    crate::io_util::write_string(
        &root.join("README.md"),
        &format!(
            concat!(
                "<a href=\"https://github.com/baros4294/bistre/releases/download/v{v}/bistre-v{v}-linux-x64.AppImage\">Linux</a>\n",
                "<a href=\"https://github.com/baros4294/bistre/releases/download/v{v}/sha256sums-linux-x64.txt\">SHA-256</a>\n",
                "<a href=\"CHANGELOG.md\">v{v} Changelog</a>\n",
                "**Platform ABI policy (v{v}):** Supported. **macOS and iOS are unsupported in v{v}.**\n",
                "- Rust 1.100.0 and Flutter 3.50.1\n",
            ),
            v = version,
        ),
    )?;
    Ok(())
}

#[test]
fn version_bump_updates_all_surfaces_atomically_and_is_idempotent() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_version_atomic_bump")?;
    write_version_sync_fixture(&root, "2.8.0")?;

    let current = crate::version::read_app_version(&root)?;
    let next = current.bumped("minor")?;
    crate::version::write_app_version_with_date(&root, &next, "2026-12-27")?;

    let mut findings = Vec::new();
    crate::text_checks::check_version_sync(&root, &mut findings);
    assert!(
        findings.is_empty(),
        "expected clean sync after bump: {findings:?}"
    );

    let lock = crate::io_util::read_string_opt(&root.join("Cargo.lock")).unwrap_or_default();
    assert!(lock.contains("name = \"bistre-core\"\nversion = \"2.9.0\""));
    assert!(lock.contains("name = \"serde\"\nversion = \"1.0.210\""));

    let iss = crate::io_util::read_string_opt(&root.join("packaging/windows/bistre.iss"))
        .unwrap_or_default();
    assert!(iss.contains("#define MyAppVersion \"2.9.0\"\r\n"));

    let xml = crate::io_util::read_string_opt(
        &root.join("packaging/linux/dev.bistre.bistre_app.metainfo.xml"),
    )
    .unwrap_or_default();
    let expected_xml = concat!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n",
        "<component type=\"desktop-application\">\n",
        "  <releases>\n",
        "    <release version=\"2.9.0\" date=\"2026-12-27\" />\n",
        "    <release version=\"2.8.0\" date=\"2026-12-24\" />\n",
        "    <release version=\"2.7.0\" date=\"2026-12-21\" />\n",
        "  </releases>\n",
        "</component>\n",
    );
    assert_eq!(xml, expected_xml);

    let readme = crate::io_util::read_string_opt(&root.join("README.md")).unwrap_or_default();
    assert!(readme.contains("releases/download/v2.9.0/bistre-v2.9.0-linux-x64.AppImage"));
    assert!(readme.contains("releases/download/v2.9.0/sha256sums-linux-x64.txt"));
    assert!(readme.contains("<a href=\"CHANGELOG.md\">v2.9.0 Changelog</a>"));
    assert!(readme.contains("Platform ABI policy (v2.9.0):"));
    assert!(readme.contains("macOS and iOS are unsupported in v2.9.0."));
    assert!(readme.contains("Rust 1.100.0 and Flutter 3.50.1"));

    // Re-running with the same version and date must be a byte-for-byte no-op.
    crate::version::write_app_version_with_date(&root, &next, "2026-12-27")?;
    let xml_after = crate::io_util::read_string_opt(
        &root.join("packaging/linux/dev.bistre.bistre_app.metainfo.xml"),
    )
    .unwrap_or_default();
    let readme_after = crate::io_util::read_string_opt(&root.join("README.md")).unwrap_or_default();
    let _cleanup = std::fs::remove_dir_all(&root);
    assert_eq!(xml_after, expected_xml);
    assert_eq!(readme_after, readme);
    Ok(())
}

#[test]
fn version_sync_catches_drift_in_iss_metainfo_and_readme() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_version_sync_drift")?;
    write_version_sync_fixture(&root, "2.9.0")?;

    crate::io_util::write_string(
        &root.join("packaging/windows/bistre.iss"),
        "#ifndef MyAppVersion\r\n  #define MyAppVersion \"2.8.0\"\r\n#endif\r\n",
    )?;
    crate::io_util::write_string(
        &root.join("packaging/linux/dev.bistre.bistre_app.metainfo.xml"),
        concat!(
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n",
            "<component type=\"desktop-application\">\n",
            "  <releases>\n",
            "    <release version=\"2.8.0\" date=\"2026-12-24\" />\n",
            "  </releases>\n",
            "</component>\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("README.md"),
        concat!(
            "<a href=\"https://github.com/baros4294/bistre/releases/download/v2.8.0/bistre-v2.8.0-linux-x64.AppImage\">Linux</a>\n",
            "<a href=\"https://github.com/baros4294/bistre/releases/download/v2.9.0/sha256sums-linux-x64.txt\">SHA-256</a>\n",
            "<a href=\"CHANGELOG.md\">v2.8.0 Changelog</a>\n",
            "**Platform ABI policy (v2.8.0):** Supported. **macOS and iOS are unsupported in v2.8.0.**\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::text_checks::check_version_sync(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        findings
            .iter()
            .any(|f| f.rule == "version-sync" && f.file == "packaging/windows/bistre.iss"),
        "expected bistre.iss mismatch: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.rule == "version-sync"
                && f.file == "packaging/linux/dev.bistre.bistre_app.metainfo.xml"
        }),
        "expected metainfo.xml mismatch: {findings:?}"
    );
    let readme_hits: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "version-sync" && f.file == "README.md")
        .collect();
    assert!(
        readme_hits
            .iter()
            .any(|f| f.message.contains("release download tag URL")),
        "expected README download tag mismatch: {readme_hits:?}"
    );
    assert!(
        readme_hits
            .iter()
            .any(|f| f.message.contains("release download asset filename")),
        "expected README download asset mismatch: {readme_hits:?}"
    );
    assert!(
        readme_hits
            .iter()
            .any(|f| f.message.contains("header changelog version link")),
        "expected README header changelog version mismatch: {readme_hits:?}"
    );
    assert!(
        readme_hits
            .iter()
            .any(|f| f.message.contains("Platform ABI policy heading")),
        "expected README ABI policy heading mismatch: {readme_hits:?}"
    );
    assert!(
        readme_hits
            .iter()
            .any(|f| f.message.contains("Platform ABI policy unsupported notice")),
        "expected README ABI policy unsupported mismatch: {readme_hits:?}"
    );
    Ok(())
}

#[test]
fn slop_checks_catches_decorative_emoji_marketing_and_filler_while_allowing_technical_terms() {
    use crate::slop_checks::{scan_l10n_message, scan_slop_file};

    let mut emoji_bad = Vec::new();
    scan_l10n_message(
        "l10n/catalog/en.bistre-l10n.json",
        "welcome.title",
        "Launch \u{1F680}",
        &mut emoji_bad,
    );
    assert!(emoji_bad.iter().any(|f| f.rule == "no-decorative-emoji"));

    let mut filler_bad = Vec::new();
    scan_l10n_message(
        "l10n/catalog/en.bistre-l10n.json",
        "settings.hint",
        "Click here to open settings. This lets you change themes.",
        &mut filler_bad,
    );
    assert!(
        filler_bad
            .iter()
            .any(|f| f.rule == "no-instructional-filler")
    );

    let mut mkt_bad = Vec::new();
    scan_slop_file(
        "docs/EXAMPLE.md",
        "Supercharge your workflow with seamless AI-powered next-gen tools.\n",
        &mut mkt_bad,
    );
    assert!(mkt_bad.iter().any(|f| f.rule == "no-ai-marketing-slop"));

    let mut clean = Vec::new();
    scan_slop_file(
        "apps/bistre_app/lib/features/vault.dart",
        "final tone = FolioTone.elevated;\nfinal status = 'Unlock vault';\n",
        &mut clean,
    );
    scan_l10n_message(
        "l10n/catalog/en.bistre-l10n.json",
        "vault.hint",
        "API keys stay encrypted in your OS keystore.",
        &mut clean,
    );
    assert!(clean.is_empty(), "unexpected findings: {clean:?}");
}

#[test]
fn slop_checks_catches_narration_comments_parrot_docstrings_and_compat_shims() {
    use crate::slop_checks::scan_slop_file;

    let mut narr_bad = Vec::new();
    scan_slop_file(
        "crates/bistre-core/src/example.rs",
        "// Step 1: Parse the input.\n// Here we open the socket.\n// Helper function to format ids.\n",
        &mut narr_bad,
    );
    assert_eq!(
        narr_bad
            .iter()
            .filter(|f| f.rule == "no-llm-narration-comment")
            .count(),
        3
    );

    let mut parrot_bad = Vec::new();
    scan_slop_file(
        "crates/bistre-core/src/cfg.rs",
        "/// Creates a new Config.\npub fn new() -> Config { Config }\n/// Gets the user name.\npub fn get_user_name(&self) -> &str { \"\" }\n",
        &mut parrot_bad,
    );
    assert_eq!(
        parrot_bad
            .iter()
            .filter(|f| f.rule == "no-parrot-docstring")
            .count(),
        2
    );

    let mut dart_parrot = Vec::new();
    scan_slop_file(
        "apps/bistre_app/lib/theme.dart",
        "/// Gets the active theme.\nTheme getActiveTheme() => Theme();\n",
        &mut dart_parrot,
    );
    assert_eq!(
        dart_parrot
            .iter()
            .filter(|f| f.rule == "no-parrot-docstring")
            .count(),
        1
    );

    let mut compat_bad = Vec::new();
    scan_slop_file(
        "crates/bistre-protocol/src/old.rs",
        concat!(
            "#[deprecated(note = \"use v2\")]\n",
            "pub fn old_fn() {}\n",
            "// Kept for compatibility with v1.\n",
            "// Single-shot unary path (backward-compatible with older clients).\n",
            "/// Preserves backwards-compatibility with v0 payloads.\n",
        ),
        &mut compat_bad,
    );
    assert_eq!(
        compat_bad
            .iter()
            .filter(|f| f.rule == "no-dead-compat-shim")
            .count(),
        4
    );

    let mut good = Vec::new();
    scan_slop_file(
        "crates/bistre-core/src/cfg.rs",
        "// Hold WriterLock only around wipe so Secret Service stalls cannot block daemon.lock.\n/// Opens an isolated in-memory store with WAL enabled for tests.\npub fn new() -> Config { Config }\n",
        &mut good,
    );
    assert!(good.is_empty(), "unexpected findings: {good:?}");
}

#[test]
fn catches_unbounded_fs_reads_in_prod_and_allows_bounded_or_tests() {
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
fn catches_hot_path_json_dom_in_context_and_attachment_storage() {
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
fn catches_hot_path_json_dom_in_wire_decoders_and_mcp_transports() {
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
        "crates/bistre-core/src/providers/wire_decode_anthropic.rs",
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
fn catches_hot_path_json_dom_in_cache_media_steering_and_search_modules() {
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
        "crates/bistre-core/src/mcp/mcp_tasks.rs",
        "crates/bistre-core/src/mcp/sanitize.rs",
        "crates/bistre-core/src/daemon/host_rpc.rs",
        "crates/bistre-core/src/tools/tool_call_ids.rs",
        "crates/bistre-core/src/context/context_prune.rs",
        "crates/bistre-protocol/src/run_machine/stream_stitch.rs",
        "crates/bistre-protocol/src/export_format/mod.rs",
        "crates/bistre-protocol/src/export.rs",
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
fn strip_inline_cfg_test_preserves_early_decls_and_slices_inline_mod_blocks() {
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
fn slop_checks_scans_after_early_cfg_test_and_skips_inline_test_mod() {
    let src = concat!(
        "#[cfg(test)]\n",                                // 1
        "mod tests;\n",                                  // 2
        "#[cfg(all(test, unix))]\n",                     // 3
        "use std::fs;\n",                                // 4
        "// Here we narrate the obvious\n",              // 5
        "#[deprecated]\n",                               // 6
        "/// Gets the name.\n",                          // 7
        "pub fn get_name() -> &'static str { \"x\" }\n", // 8
        "#[cfg(test)]\n",                                // 9
        "#[expect(unused)]\n",                           // 10
        "mod inline_tests {\n",                          // 11
        "    // Here we test things\n",                  // 12
        "    #[deprecated]\n",                           // 13
        "    /// Gets the value.\n",                     // 14
        "    fn get_value() {}\n",                       // 15
        "}\n",                                           // 16
    );
    let mut findings = Vec::new();
    crate::slop_checks::scan_slop_file("crates/bistre-core/src/sample.rs", src, &mut findings);

    let narration: Vec<usize> = findings
        .iter()
        .filter(|f| f.rule == "no-llm-narration-comment")
        .map(|f| f.line)
        .collect();
    let compat: Vec<usize> = findings
        .iter()
        .filter(|f| f.rule == "no-dead-compat-shim")
        .map(|f| f.line)
        .collect();
    let parrot: Vec<usize> = findings
        .iter()
        .filter(|f| f.rule == "no-parrot-docstring")
        .map(|f| f.line)
        .collect();
    assert_eq!(narration, vec![5], "got: {findings:?}");
    assert_eq!(compat, vec![6], "got: {findings:?}");
    assert_eq!(parrot, vec![7], "got: {findings:?}");
}

#[test]
fn text_checks_pretty_json_scans_after_early_cfg_test_and_skips_inline_test_mod() {
    let src = concat!(
        "#[cfg(test)]\n",                                            // 1
        "mod tests;\n",                                              // 2
        "#[cfg(all(test, unix))]\n",                                 // 3
        "fn helper() {}\n",                                          // 4
        "pub fn encode(v: &u32) -> String {\n",                      // 5
        "    serde_json::to_string_pretty(v).unwrap_or_default()\n", // 6
        "}\n",                                                       // 7
        "#[cfg(all(test, unix))]\n",                                 // 8
        "mod inline_tests {\n",                                      // 9
        "    fn t() { let _ = serde_json::to_vec_pretty(&1); }\n",   // 10
        "}\n",                                                       // 11
    );
    let mut findings = Vec::new();
    crate::text_checks::scan_text_file("crates/bistre-core/src/sample.rs", src, &mut findings);
    let pretty_lines: Vec<usize> = findings
        .iter()
        .filter(|f| f.rule == "no-pretty-json")
        .map(|f| f.line)
        .collect();
    assert_eq!(pretty_lines, vec![6], "got: {findings:?}");
}

#[test]
fn icon_refs_scans_after_early_cfg_test_and_skips_inline_test_mod() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_icon_refs_cfg_test")?;
    let app = root.join("apps/bistre_app");
    let rust_ui = root.join("crates/bistre-protocol/src/settings_ui");
    for rel in [
        "lib/design/primitives",
        "assets/icons/ui",
        "assets/icons/labs",
    ] {
        std::fs::create_dir_all(app.join(rel)).map_err(|e| e.to_string())?;
    }
    std::fs::create_dir_all(&rust_ui).map_err(|e| e.to_string())?;

    crate::io_util::write_string(
        &app.join("lib/design/primitives/bistre_icons.dart"),
        concat!(
            "enum BistreUiIcon {\n",
            "  sun('sun'),\n",
            "  testOnly('test_only');\n",
            "}\n",
        ),
    )?;
    for stem in ["sun", "test_only"] {
        crate::io_util::write_string(&app.join(format!("assets/icons/ui/{stem}.vec")), "vec")?;
    }
    crate::io_util::write_string(
        &rust_ui.join("project.rs"),
        concat!(
            "#[cfg(test)]\nmod tests;\n",
            "pub const ICON: &str = \"sun\";\n",
            "#[cfg(test)]\nmod inline_tests {\n",
            "    const TEST_ICON: &str = \"test_only\";\n",
            "}\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::asset_checks::check_flutter_assets(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    let unused: Vec<&str> = findings
        .iter()
        .filter(|f| f.rule == "flutter-icon-unused")
        .map(|f| f.message.as_str())
        .collect();
    assert_eq!(unused.len(), 1, "expected 1 unused icon, got: {findings:?}");
    assert!(
        unused
            .first()
            .is_some_and(|m| m.contains("BistreUiIcon.testOnly")),
        "expected only testOnly to be unused, got: {unused:?}"
    );
    Ok(())
}

#[test]
fn doc_checks_flag_retired_workflows_and_removed_max_bytes_in_docs_and_workflows()
-> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_retired_wf_cli_test")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".github/workflows")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("justfile"), "check:\n    echo ok\n")?;
    crate::io_util::write_string(
        &root.join("AGENTS.md"),
        "# AGENTS.md\nUse `-crf 1` with no 10 MiB cap.\nStale flag: `--max-bytes 0`.\n",
    )?;
    crate::io_util::write_string(
        &root.join("docs/CI_AND_RELEASE.md"),
        "# CI\nShared with `release.yml`.\nRetired: `mutants.yml` and `nightly-fuzz.yml`.\n",
    )?;
    crate::io_util::write_string(
        &root.join(".github/workflows/ci.yml"),
        concat!(
            "name: CI\n",
            "  cache-key: v4 # shared with release.yml\n",
            "  stale-key: v4 # shared with mutants.yml, nightly-fuzz.yml, and release.yml\n",
            "  run: python3 tools/assemble_demo_mp4.py --max-bytes 0\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    let stale: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "doc-stale-ref")
        .collect();
    assert_eq!(stale.len(), 6, "expected 6 stale findings, got: {stale:?}");
    assert!(
        stale
            .iter()
            .any(|f| { f.file == "AGENTS.md" && f.line == 3 && f.message.contains("--max-bytes") })
    );
    assert!(stale.iter().any(|f| {
        f.file == "docs/CI_AND_RELEASE.md" && f.line == 3 && f.message.contains("mutants.yml")
    }));
    assert!(stale.iter().any(|f| {
        f.file == "docs/CI_AND_RELEASE.md" && f.line == 3 && f.message.contains("nightly-fuzz.yml")
    }));
    assert!(stale.iter().any(|f| {
        f.file == ".github/workflows/ci.yml" && f.line == 3 && f.message.contains("mutants.yml")
    }));
    assert!(stale.iter().any(|f| {
        f.file == ".github/workflows/ci.yml"
            && f.line == 3
            && f.message.contains("nightly-fuzz.yml")
    }));
    assert!(stale.iter().any(|f| {
        f.file == ".github/workflows/ci.yml" && f.line == 4 && f.message.contains("--max-bytes")
    }));
    assert!(
        !stale
            .iter()
            .any(|f| f.file == ".github/workflows/ci.yml" && f.line == 2),
        "clean workflow line must not trigger doc-stale-ref: {stale:?}"
    );
    Ok(())
}

#[test]
fn doc_checks_validate_assemble_demo_mp4_cli_flags() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_demo_mp4_cli_flags_test")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join("tools")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(&root.join("justfile"), "check:\n    echo ok\n")?;
    crate::io_util::write_string(
        &root.join("tools/assemble_demo_mp4.py"),
        concat!(
            "def parse_args():\n",
            "    parser.add_argument('--all', action='store_true')\n",
            "    parser.add_argument(\n",
            "        \"--preset\",\n",
            "        help=\"Run preset (ignores --fake-in-help).\",\n",
            "    )\n",
            "    parser.add_argument('--audit-only', type=str)\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("AGENTS.md"),
        concat!(
            "# AGENTS.md\n",
            "Run `tools/assemble_demo_mp4.py --all` or `tools/assemble_demo_mp4.py` (`--preset desktop`).\n",
            "Bad inline: `tools/assemble_demo_mp4.py --bogus-flag 1`.\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("docs/CI_AND_RELEASE.md"),
        concat!(
            "# CI\n",
            "Build via `cargo build --locked` then `tools/assemble_demo_mp4.py --all` and `tools/assemble_demo_mp4.py` (supporting `--preset desktop`, `--audit-only <file.mp4>`).\n",
            "Bad paren: `tools/assemble_demo_mp4.py` (`--ghost-opt 1` / `--fake-in-help`).\n",
            "```sh\n",
            "python3 tools/assemble_demo_mp4.py --preset desktop --bad-fence-flag\n",
            "```\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    let cli_findings: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "doc-cli-flag")
        .collect();
    assert_eq!(
        cli_findings.len(),
        4,
        "expected 4 doc-cli-flag findings, got: {cli_findings:?}"
    );
    assert!(
        cli_findings.iter().any(|f| {
            f.file == "AGENTS.md" && f.line == 3 && f.message.contains("--bogus-flag")
        })
    );
    assert!(cli_findings.iter().any(|f| {
        f.file == "docs/CI_AND_RELEASE.md" && f.line == 3 && f.message.contains("--ghost-opt")
    }));
    assert!(cli_findings.iter().any(|f| {
        f.file == "docs/CI_AND_RELEASE.md" && f.line == 3 && f.message.contains("--fake-in-help")
    }));
    assert!(cli_findings.iter().any(|f| {
        f.file == "docs/CI_AND_RELEASE.md" && f.line == 5 && f.message.contains("--bad-fence-flag")
    }));
    assert!(
        !cli_findings.iter().any(|f| f.line == 2),
        "valid flags and unrelated cargo --locked must not trigger doc-cli-flag: {cli_findings:?}"
    );
    Ok(())
}

#[test]
fn unified_doc_scope_flags_root_doc_and_template_marketing_slop() {
    let hype = "Supercharge your workflow with seamless AI-powered tooling.\n";
    for path in [
        "README.md",
        "CONTRIBUTING.md",
        "AGENTS.md",
        "SOUL.md",
        "docs/ARCHITECTURE.md",
        ".agents/skills/plan/SKILL.md",
        ".github/PULL_REQUEST_TEMPLATE.md",
    ] {
        let mut findings = Vec::new();
        crate::text_checks::scan_text_file(path, hype, &mut findings);
        assert!(
            findings.iter().any(|f| f.rule == "no-ai-marketing-slop"),
            "expected no-ai-marketing-slop in {path}, got: {findings:?}"
        );
    }

    let mut non_doc = Vec::new();
    crate::text_checks::scan_text_file("CHANGELOG.md", hype, &mut non_doc);
    assert!(
        !non_doc.iter().any(|f| f.rule == "no-ai-marketing-slop"),
        "CHANGELOG.md should not be in scoped doc marketing guard: {non_doc:?}"
    );
}

#[test]
fn temporal_label_guard_flags_docs_and_exempts_technical_terms_and_code() {
    let bad_doc = concat!(
        "AudioWaveformScrubber and VoiceAcousticWaveform with phase-timestamp telemetry.\n",
        "Wave 67 flattened settings and Phase 2 updated the drawer.\n",
        "Sprint 14 shipped telemetry.\n",
    );
    for path in [
        "README.md",
        "docs/UI_DESIGN.md",
        "AGENTS.md",
        ".agents/skills/plan/SKILL.md",
        ".github/PULL_REQUEST_TEMPLATE.md",
    ] {
        let mut findings = Vec::new();
        crate::text_checks::scan_text_file(path, bad_doc, &mut findings);
        let temporal: Vec<(usize, &str)> = findings
            .iter()
            .filter(|f| f.rule == "doc-temporal-label")
            .map(|f| (f.line, f.message.as_str()))
            .collect();
        assert_eq!(
            temporal.len(),
            3,
            "expected 3 doc-temporal-label findings in {path}, got: {temporal:?}"
        );
        assert!(
            !temporal.iter().any(|(line, _)| *line == 1),
            "technical waveform/phase terms on line 1 must not trigger: {temporal:?}"
        );
    }

    let mut code_findings = Vec::new();
    crate::text_checks::scan_text_file(
        "crates/bistre-core/src/lib.rs",
        bad_doc,
        &mut code_findings,
    );
    assert!(
        !code_findings.iter().any(|f| f.rule == "doc-temporal-label"),
        "code files must not trigger doc-temporal-label: {code_findings:?}"
    );
}

#[test]
fn doc_checks_validate_bistre_tool_subcommands_against_live_cli() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_tool_subcmd_test")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(
        &root.join("docs/CI_AND_RELEASE.md"),
        concat!(
            "# CI\n",
            "Run `bistre-tool check --with-fmt` and `./target/release/bistre-tool ffi-isolation`.\n",
            "Stale: `bistre-tool bogus-cmd`.\n",
            "```bash\n",
            "./target/release/bistre-tool ghost-check\n",
            "bistre-tool --help\n",
            "```\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_refs(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    let sub_findings: Vec<&Finding> = findings
        .iter()
        .filter(|f| f.rule == "doc-bistre-tool-subcommand")
        .collect();
    assert_eq!(
        sub_findings.len(),
        2,
        "expected 2 doc-bistre-tool-subcommand findings, got: {sub_findings:?}"
    );
    assert!(
        sub_findings
            .iter()
            .any(|f| f.line == 3 && f.message.contains("bogus-cmd"))
    );
    assert!(
        sub_findings
            .iter()
            .any(|f| f.line == 5 && f.message.contains("ghost-check"))
    );

    let main_rs = include_str!("main.rs");
    for &sub in crate::CLI_SUBCOMMANDS {
        let needle = format!("\"{sub}\"");
        assert!(
            main_rs.contains(&needle),
            "CLI_SUBCOMMANDS entry `{sub}` missing from main.rs"
        );
    }
    Ok(())
}

#[test]
fn readme_toolchain_parity_flags_mismatched_rust_flutter_and_ndk() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_readme_toolchain_parity")?;
    std::fs::create_dir_all(root.join(".github/workflows")).map_err(|e| e.to_string())?;
    crate::io_util::write_string(
        &root.join("rust-toolchain.toml"),
        "[toolchain]\nchannel = \"1.100.0\"\n",
    )?;
    crate::io_util::write_string(
        &root.join(".github/workflows/ci.yml"),
        concat!(
            "env:\n",
            "  RUST_VERSION: \"1.100.0\"\n",
            "  FLUTTER_VERSION: \"3.50.1\"\n",
            "  ANDROID_NDK_VERSION: \"30.0.16248370\"\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("README.md"),
        "Prerequisites: Rust `1.100.0`, Flutter `3.50.1`, Android NDK `30.0.16248370`.\n",
    )?;

    let mut clean = Vec::new();
    crate::version_surfaces::check_readme_toolchain_parity(&root, &mut clean);
    assert!(clean.is_empty(), "expected clean parity, got: {clean:?}");

    crate::io_util::write_string(
        &root.join("README.md"),
        "Prerequisites: Rust `1.99.0`, Flutter `3.49.0`, Android NDK `29.0.0`.\n",
    )?;
    let mut drifted = Vec::new();
    crate::version_surfaces::check_readme_toolchain_parity(&root, &mut drifted);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(
        drifted.len(),
        3,
        "expected 3 readme-toolchain-sync findings, got: {drifted:?}"
    );
    assert!(drifted.iter().all(|f| f.rule == "readme-toolchain-sync"));
    assert!(drifted.iter().any(|f| f.message.contains("Rust")));
    assert!(drifted.iter().any(|f| f.message.contains("Flutter")));
    assert!(drifted.iter().any(|f| f.message.contains("Android NDK")));
    Ok(())
}

#[test]
fn mp4_ffmpeg_spec_duplication_is_blocked_outside_canonical_ui_design_section() {
    let ffmpeg_line = "Encode with `-c:v libx264 -profile:v high -level:v 4.2 -pix_fmt yuv420p -color_range pc -movflags +faststart`.\n";

    let canonical_doc = format!(
        "# UI Design\n\n## Motion\nSee MP4 Walkthrough Verification.\n\n## MP4 Walkthrough Verification\n- {ffmpeg_line}"
    );
    let mut ok = Vec::new();
    crate::text_checks::scan_text_file("docs/UI_DESIGN.md", &canonical_doc, &mut ok);
    assert!(
        !ok.iter().any(|f| f.rule == "doc-duplicate-mp4-spec"),
        "canonical MP4 section must be allowed: {ok:?}"
    );

    let wrong_section = format!("# UI Design\n\n## Chat Layout\n- {ffmpeg_line}");
    let mut ui_dup = Vec::new();
    crate::text_checks::scan_text_file("docs/UI_DESIGN.md", &wrong_section, &mut ui_dup);
    assert!(
        ui_dup.iter().any(|f| f.rule == "doc-duplicate-mp4-spec"),
        "ffmpeg block outside canonical section in UI_DESIGN.md must fail: {ui_dup:?}"
    );

    for other in [
        "AGENTS.md",
        "CONTRIBUTING.md",
        "docs/CI_AND_RELEASE.md",
        ".github/PULL_REQUEST_TEMPLATE.md",
        ".agents/skills/plan/SKILL.md",
    ] {
        let mut findings = Vec::new();
        crate::text_checks::scan_text_file(other, ffmpeg_line, &mut findings);
        assert!(
            findings.iter().any(|f| f.rule == "doc-duplicate-mp4-spec"),
            "duplicated ffmpeg block in {other} must fail: {findings:?}"
        );
    }
}

#[test]
fn doc_mandate_parity_enforces_psychology_and_bistre_pigment_critical_red() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_psych_pigment_parity")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/fullstack-architect"))
        .map_err(|e| e.to_string())?;

    let base = concat!(
        "Direct architectural replacement from scratch rejecting timid tweaks against ground-truth baselines and never relax stretch targets.\n",
        "Show-don't-tell UI/UX: communicate visually.\n",
        "Unlimited-item scaling: vertical fuzzy dropdowns over horizontal chips.\n",
    );
    let anti_me_too = "Analyze user friction directly; never clone competitor UI; design original local-first workflows.\n";
    let ui_verify = "UI verification: 60 fps MP4 walkthroughs at 16 ms VSYNC steps with PNG screenshots and Linux gallery goldens.\n";
    let tech_writing =
        "Strict technical writing: minimal markdown, zero U+2014 em dashes, and zero buzzwords.\n";
    let blockquote_ban = "Ban colorized left-border blockquote and callout styles; use rounded-rectangle containers with uniform 1px hairline borders.\n";
    let full = format!(
        "{base}{anti_me_too}{ui_verify}{tech_writing}{blockquote_ban}Maximizing User Experience grounded in objective human psychology (OKLCH, APCA/WCAG, Gestalt, Fitts).\nPreserve Bistre dark brown soot-and-sepia pigment palette; reserve red strictly for critical or destructive actions.\nUI/UX Design Specification: APCA Lc floors, 720 dp prose rail, FontFeature.tabularFigures(), <= 1.5 dp alignment, and test/ui_guards/.\nSmooth motion and scrolling: critically damped vsync transitions and smooth scrolling via BistreScrollBehavior.\nKISS anti-hardcode: only OpenRouter, OpenAI, Anthropic, and Google built in; forbid extra provider presets and canned prompt templates.\nMinimalist code: Ousterhout deep modules, shallow nesting via early returns, zero atoms of confusion, locality of behavior, pure-core / effectful-shell.\nRust: parse, don't validate, typestate, closed enums, cache-friendly zero-copy layouts. Flutter: const widgets, exhaustive sealed switch, RepaintBoundary.\n"
    );

    crate::io_util::write_string(&root.join("SOUL.md"), &full)?;
    crate::io_util::write_string(
        &root.join("docs/UI_DESIGN.md"),
        &format!(
            "{base}Preserve Bistre dark brown soot-and-sepia pigment palette; reserve red strictly for critical or destructive actions.\n"
        ),
    )?;
    crate::io_util::write_string(
        &root.join(".agents/skills/fullstack-architect/SKILL.md"),
        &format!(
            "---\nname: fullstack-architect\n---\n{base}{anti_me_too}Maximizing User Experience grounded in objective human psychology (OKLCH, APCA).\n"
        ),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_mandate_parity(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        !findings.iter().any(|f| f.file == "SOUL.md"),
        "complete SOUL.md must pass parity: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| f.file == "docs/UI_DESIGN.md"
            && f.rule == "doc-mandate-parity"
            && f.message.contains("maximizing User Experience")),
        "missing maximizing User Experience/psychology in UI_DESIGN.md must fail: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| f.file == "docs/UI_DESIGN.md"
            && f.rule == "doc-mandate-parity"
            && f.message.contains("original local-first")),
        "missing original local-first design mandate in UI_DESIGN.md must fail: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == ".agents/skills/fullstack-architect/SKILL.md"
                && f.rule == "doc-mandate-parity"
                && f.message.contains("critical-only red")
        }),
        "missing pigment/critical-only red in fullstack-architect skill must fail: {findings:?}"
    );
    Ok(())
}

#[test]
fn bistre_palette_critical_red_allows_canonical_palettes_and_rejects_aggressive_red_tokens()
-> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_palette_critical_red_test")?;
    std::fs::create_dir_all(root.join("docs/tokens")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join("apps/bistre_app/lib/design/theme"))
        .map_err(|e| e.to_string())?;

    let clean_json = r##"{
      "schema_version": 1,
      "presets": {
        "day": {
          "bg_canvas": "#FAF8F5",
          "accent_wax": "#8E291A",
          "accent_brass": "#75480E",
          "status_err": "#DC2626"
        }
      }
    }"##;
    let clean_dart = concat!(
        "const t = BistreThemeData(\n",
        "  accentWax: Color(0xFF8E291A),\n",
        "  accentBrass: Color(0xFF75480E),\n",
        "  statusErr: Color(0xFFDC2626),\n",
        ");\n",
        "final a = BistreAccentOption._p('wax', 'FF8E291A,FF75480E,FFE87F6D,FFECB86E');\n",
        "final p = _p('sepia', false, 'FFEFE2CA,FFE4D3B5,FFFBF4E7,FF21160F,FF4E3929,FF5C4635,FF7D2D1B,FFFFFDF8,FF6A420E,FF1F5134,FF704108,FFDC2626,30523D2B,FF75604A,3DA87028,1421160F,5221160F,FFCBB795,FFE6D7BC');\n",
    );
    crate::io_util::write_string(&root.join("docs/tokens/sepia_palettes.json"), clean_json)?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/lib/design/theme/bistre_theme.dart"),
        clean_dart,
    )?;

    let mut clean = Vec::new();
    crate::color_checks::check_bistre_palette_colors(&root, &mut clean);
    assert!(
        clean.is_empty(),
        "canonical archival wax and exempt statusErr must pass: {clean:?}"
    );

    let bad_json = r##"{
      "schema_version": 1,
      "presets": {
        "day": {
          "accent_wax": "#EF4444",
          "status_err": "#DC2626"
        }
      }
    }"##;
    let bad_dart = concat!(
        "const t = BistreThemeData(\n",
        "  accentWax: Color(0xFFEF4444),\n",
        "  statusErr: Color(0xFFDC2626),\n",
        ");\n",
        "final a = BistreAccentOption._p('crimson', 'FFDC2626,FF75480E,FFE5965A,FFECB86E');\n",
        "final p = _p('bad_preset', false, 'FFEFE2CA,FFE4D3B5,FFFBF4E7,FF21160F,FF4E3929,FF5C4635,FFFF2D2D,FFFFFDF8,FF6A420E,FF1F5134,FF704108,FFDC2626,30523D2B,FF75604A,3DA87028,1421160F,5221160F,FFCBB795,FFE6D7BC');\n",
    );
    crate::io_util::write_string(&root.join("docs/tokens/sepia_palettes.json"), bad_json)?;
    crate::io_util::write_string(
        &root.join("apps/bistre_app/lib/design/theme/bistre_theme.dart"),
        bad_dart,
    )?;

    let mut bad = Vec::new();
    crate::color_checks::check_bistre_palette_colors(&root, &mut bad);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(
        bad.len(),
        4,
        "expected 4 aggressive-red findings (1 JSON + 3 Dart), got: {bad:?}"
    );
    assert!(bad.iter().all(|f| f.rule == "bistre-palette-critical-red"));
    assert!(bad.iter().any(|f| f.message.contains("day.accent_wax")));
    assert!(bad.iter().any(|f| f.message.contains("token `accentWax`")));
    assert!(
        bad.iter()
            .any(|f| f.message.contains("Accent preset `crimson`"))
    );
    assert!(
        bad.iter()
            .any(|f| f.message.contains("Theme preset `bad_preset`"))
    );
    Ok(())
}

#[test]
fn showcase_asset_freshness_verifies_publish_workflow_and_doc_references() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_showcase_freshness_test")?;
    std::fs::create_dir_all(root.join(".github/workflows")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;

    let good_wf = concat!(
        "name: Publish Demo Assets\n",
        "on:\n",
        "  push:\n",
        "    branches: [\"main\"]\n",
        "    paths:\n",
        "      - \"apps/bistre_app/lib/**\"\n",
        "jobs:\n",
        "  publish:\n",
        "    steps:\n",
        "      - run: flutter test test/demo_capture.dart\n",
        "      - run: python3 tools/assemble_demo_mp4.py --all\n",
        "      - run: echo bistre-demo-desktop.png bistre-demo-mobile.png bistre-demo-60fps.mp4 bistre-demo-mobile-60fps.mp4 refs/heads/assets\n",
    );
    crate::io_util::write_string(
        &root.join(".github/workflows/publish-demo-assets.yml"),
        good_wf,
    )?;
    crate::io_util::write_string(
        &root.join("docs/UI_DESIGN.md"),
        "Refreshed on main by `.github/workflows/publish-demo-assets.yml`.\n",
    )?;
    crate::io_util::write_string(
        &root.join("docs/CI_AND_RELEASE.md"),
        "Automation: `publish-demo-assets.yml` refreshes showcase assets.\n",
    )?;
    crate::io_util::write_string(
        &root.join("CONTRIBUTING.md"),
        "Showcase assets refresh via `.github/workflows/publish-demo-assets.yml`.\n",
    )?;

    let mut clean = Vec::new();
    crate::workflow_checks::check_showcase_asset_freshness(&root, &mut clean);
    assert!(
        clean.is_empty(),
        "expected wired showcase workflow and docs to pass, got: {clean:?}"
    );

    crate::io_util::write_string(
        &root.join(".github/workflows/publish-demo-assets.yml"),
        "name: Publish Demo Assets\non:\n  workflow_dispatch:\n",
    )?;
    crate::io_util::write_string(&root.join("docs/UI_DESIGN.md"), "# UI Design\nNo ref.\n")?;
    let mut bad = Vec::new();
    crate::workflow_checks::check_showcase_asset_freshness(&root, &mut bad);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        bad.iter().any(|f| {
            f.rule == "showcase-asset-freshness"
                && f.file == ".github/workflows/publish-demo-assets.yml"
                && f.message.contains("`push` trigger")
        }),
        "expected missing push trigger finding: {bad:?}"
    );
    assert!(
        bad.iter().any(|f| {
            f.rule == "showcase-asset-freshness"
                && f.file == "docs/UI_DESIGN.md"
                && f.message.contains("publish-demo-assets.yml")
        }),
        "expected missing doc reference finding: {bad:?}"
    );
    Ok(())
}

#[test]
fn doc_mandate_parity_enforces_empirical_code_architecture_and_rust_flutter_philosophy()
-> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_code_arch_parity")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/debug")).map_err(|e| e.to_string())?;

    let base = concat!(
        "Direct architectural replacement from scratch rejecting timid tweaks against ground-truth baselines; never relax stretch targets.\n",
        "Show-don't-tell UI/UX: communicate visually.\n",
        "Unlimited-item scaling: vertical fuzzy dropdowns over horizontal chips.\n",
    );
    let empirical = concat!(
        "Minimalist code: Ousterhout deep modules, shallow control-flow nesting via early returns, ",
        "zero atoms of confusion, locality of behavior, pure-core / effectful-shell.\n",
    );
    let rust_flutter = concat!(
        "Rust: parse, don't validate, typestate, closed enums, cache-friendly zero-copy.\n",
        "Flutter: const widgets, exhaustive sealed switch, RepaintBoundary.\n",
    );

    crate::io_util::write_string(
        &root.join("docs/ARCHITECTURE.md"),
        &format!("{base}{empirical}{rust_flutter}"),
    )?;
    crate::io_util::write_string(&root.join("docs/PROVIDERS_AND_AGENT.md"), base)?;
    crate::io_util::write_string(
        &root.join(".agents/skills/debug/SKILL.md"),
        &format!("---\nname: debug\n---\n{base}{empirical}"),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_mandate_parity(&root, &mut findings);
    assert!(
        !findings.iter().any(|f| f.file == "docs/ARCHITECTURE.md"),
        "complete ARCHITECTURE.md must pass parity: {findings:?}"
    );
    assert!(
        !findings
            .iter()
            .any(|f| f.file == ".agents/skills/debug/SKILL.md"),
        "debug skill with empirical code architecture must pass parity: {findings:?}"
    );
    assert!(
        findings
            .iter()
            .any(|f| f.file == "docs/PROVIDERS_AND_AGENT.md"
                && f.rule == "doc-mandate-parity"
                && f.message.contains("empirical code-architecture")),
        "missing empirical code architecture in PROVIDERS_AND_AGENT.md must fail: {findings:?}"
    );

    // Strip Rust/Flutter philosophy from ARCHITECTURE.md and confirm failure.
    crate::io_util::write_string(
        &root.join("docs/ARCHITECTURE.md"),
        &format!("{base}{empirical}"),
    )?;
    let mut missing_lang = Vec::new();
    crate::doc_checks::check_doc_mandate_parity(&root, &mut missing_lang);
    let _cleanup = std::fs::remove_dir_all(&root);
    assert!(
        missing_lang.iter().any(|f| f.file == "docs/ARCHITECTURE.md"
            && f.rule == "doc-mandate-parity"
            && f.message.contains("Rust")
            && f.message.contains("Flutter/Dart")),
        "missing Rust/Flutter engineering philosophy in ARCHITECTURE.md must fail: {missing_lang:?}"
    );
    Ok(())
}

#[test]
fn rust_prod_unwrap_expect_flags_production_calls_and_allows_safe_code_and_tests() {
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
fn doc_technical_writing_flags_buzzwords_and_allows_code_and_soul_filename() {
    let bad_doc = concat!(
        "# Title\n",
        "Build a masterpiece with breakthrough speed.\n",
        "Ship a world-class and extraordinary step-change.\n",
        "Keep crisp timeless magic and delightful polish.\n",
        "Avoid AI-slop, thin glass, carpet layouts, and pigment soul.\n",
    );

    for rel in [
        "SOUL.md",
        "AGENTS.md",
        "README.md",
        "CONTRIBUTING.md",
        "docs/UI_DESIGN.md",
        ".agents/skills/plan/SKILL.md",
    ] {
        let mut findings = Vec::new();
        crate::text_checks::scan_text_file(rel, bad_doc, &mut findings);
        let tw_lines: Vec<usize> = findings
            .iter()
            .filter(|f| f.rule == "doc-technical-writing")
            .map(|f| f.line)
            .collect();
        assert_eq!(
            tw_lines,
            vec![2, 2, 3, 3, 3, 4, 4, 4, 4, 4, 5, 5, 5, 5],
            "expected all 14 banned terms flagged by doc-technical-writing in {rel}, got: {findings:?}"
        );
    }

    let valid_doc = concat!(
        "---\n",
        "name: demo\n",
        "description: Frontmatter skips masterpiece and soul.\n",
        "---\n",
        "# Clean Technical Spec\n",
        "Follow `SOUL.md` and SOUL.md filename references without buzzwords.\n",
        "Inline code like `bistre_forbid_ai_slop_chrome` and `masterpiece` stays allowed.\n",
        "```text\n",
        "Fenced code blocks allow masterpiece, world-class, and thin glass.\n",
        "```\n",
    );

    for rel in [
        "SOUL.md",
        "AGENTS.md",
        "README.md",
        "CONTRIBUTING.md",
        "docs/ARCHITECTURE.md",
        ".agents/skills/plan/SKILL.md",
    ] {
        let mut findings = Vec::new();
        crate::text_checks::scan_text_file(rel, valid_doc, &mut findings);
        assert!(
            !findings.iter().any(|f| f.rule == "doc-technical-writing"),
            "clean technical doc {rel} must not trigger doc-technical-writing: {findings:?}"
        );
    }
}

#[test]
fn doc_mandate_parity_enforces_stretch_targets_ui_verification_and_technical_writing()
-> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_7point_parity")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/verify-test")).map_err(|e| e.to_string())?;

    let common = concat!(
        "Show-don't-tell UI/UX: communicate visually.\n",
        "Unlimited-item scaling: vertical fuzzy dropdowns over horizontal chips.\n",
        "Maximizing User Experience grounded in objective human psychology (OKLCH, APCA/WCAG, Gestalt, Fitts).\n",
        "Analyze user friction directly; never clone competitor UI; design original local-first workflows.\n",
        "Preserve Bistre dark brown soot-and-sepia pigment palette; reserve red strictly for critical or destructive actions.\n",
        "UI/UX Design Specification: APCA Lc floors, 720 dp prose rail, FontFeature.tabularFigures(), <= 1.5 dp alignment, and test/ui_guards/.\n",
        "Smooth motion and scrolling: critically damped vsync transitions and smooth scrolling via BistreScrollBehavior.\n",
        "KISS anti-hardcode: only OpenRouter, OpenAI, Anthropic, and Google built in; forbid extra provider presets and canned prompt templates.\n",
        "Minimalist code: Ousterhout deep modules, shallow nesting via early returns, zero atoms of confusion, locality of behavior, pure-core / effectful-shell.\n",
    );

    // Complete verify-test skill passes.
    crate::io_util::write_string(
        &root.join(".agents/skills/verify-test/SKILL.md"),
        &format!(
            "---\nname: verify-test\n---\nDirect architectural replacement from scratch rejecting timid tweaks against ground-truth baselines; never relax stretch targets.\n{common}60 fps MP4 walkthroughs (16 ms VSYNC steps), static PNG screenshots, and Linux gallery goldens.\nStrict technical writing: minimal markdown, zero U+2014 em dashes, zero buzzwords.\n"
        ),
    )?;
    // Missing stretch-target ban, UI verification, and technical writing in CI_AND_RELEASE.md fails all 3.
    crate::io_util::write_string(
        &root.join("docs/CI_AND_RELEASE.md"),
        &format!(
            "Direct architectural replacement from scratch rejecting timid tweaks against ground-truth baselines.\n{common}"
        ),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_mandate_parity(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        !findings
            .iter()
            .any(|f| f.file == ".agents/skills/verify-test/SKILL.md"),
        "complete verify-test SKILL.md must pass parity: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| f.file == "docs/CI_AND_RELEASE.md"
            && f.rule == "doc-mandate-parity"
            && f.message.contains("stretch targets")),
        "missing stretch-target ban must fail parity: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| f.file == "docs/CI_AND_RELEASE.md"
            && f.rule == "doc-mandate-parity"
            && f.message.contains("UI verification")),
        "missing UI verification mandate must fail parity: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| f.file == "docs/CI_AND_RELEASE.md"
            && f.rule == "doc-mandate-parity"
            && f.message.contains("strict technical writing")),
        "missing strict technical writing mandate must fail parity: {findings:?}"
    );
    Ok(())
}

#[test]
fn doc_technical_writing_blocks_me_too_parity_editorial_polish_and_allows_code_identifiers() {
    let bad_cases = [
        ("# Me-Too Title\n", "me-too"),
        ("## Me Too Parity Heading\n", "me too"),
        ("Avoid me-too parity in product specs.\n", "me-too"),
        ("Avoid me-too parity in product specs.\n", "parity"),
        (
            "Ship a breakthrough editorial layout with polish.\n",
            "breakthrough",
        ),
        (
            "Ship a breakthrough editorial layout with polish.\n",
            "editorial",
        ),
        (
            "Ship a breakthrough editorial layout with polish.\n",
            "polish",
        ),
        (
            "Elevate craftsmanship and delight with seamless magic.\n",
            "elevate",
        ),
        (
            "Elevate craftsmanship and delight with seamless magic.\n",
            "craftsmanship",
        ),
        (
            "Elevate craftsmanship and delight with seamless magic.\n",
            "delight",
        ),
        (
            "Elevate craftsmanship and delight with seamless magic.\n",
            "seamless",
        ),
        (
            "Bespoke soulful world-class cutting-edge next-gen game-changer.\n",
            "soulful",
        ),
        (
            "Bespoke soulful world-class cutting-edge next-gen game-changer.\n",
            "cutting-edge",
        ),
        (
            "Bespoke soulful world-class cutting-edge next-gen game-changer.\n",
            "next-gen",
        ),
        (
            "Bespoke soulful world-class cutting-edge next-gen game-changer.\n",
            "game-changer",
        ),
        (
            "Paradigm synergy holistic leverage empower unlock revolutionize.\n",
            "paradigm",
        ),
        (
            "Paradigm synergy holistic leverage empower unlock revolutionize.\n",
            "synergy",
        ),
        (
            "Paradigm synergy holistic leverage empower unlock revolutionize.\n",
            "holistic",
        ),
        (
            "Paradigm synergy holistic leverage empower unlock revolutionize.\n",
            "leverage",
        ),
        (
            "Paradigm synergy holistic leverage empower unlock revolutionize.\n",
            "empower",
        ),
        (
            "Paradigm synergy holistic leverage empower unlock revolutionize.\n",
            "unlock",
        ),
        (
            "Paradigm synergy holistic leverage empower unlock revolutionize.\n",
            "revolutionize",
        ),
        (
            "Supercharge turbocharge skyrocket unleash north star tapestry symphony beacon.\n",
            "supercharge",
        ),
        (
            "Supercharge turbocharge skyrocket unleash north star tapestry symphony beacon.\n",
            "turbocharge",
        ),
        (
            "Supercharge turbocharge skyrocket unleash north star tapestry symphony beacon.\n",
            "skyrocket",
        ),
        (
            "Supercharge turbocharge skyrocket unleash north star tapestry symphony beacon.\n",
            "unleash",
        ),
        (
            "Supercharge turbocharge skyrocket unleash north star tapestry symphony beacon.\n",
            "north star",
        ),
        (
            "Supercharge turbocharge skyrocket unleash north star tapestry symphony beacon.\n",
            "tapestry",
        ),
        (
            "Supercharge turbocharge skyrocket unleash north star tapestry symphony beacon.\n",
            "symphony",
        ),
        (
            "Supercharge turbocharge skyrocket unleash north star tapestry symphony beacon.\n",
            "beacon",
        ),
    ];

    for (doc, term) in bad_cases {
        let mut findings = Vec::new();
        crate::text_checks::scan_text_file("docs/UI_DESIGN.md", doc, &mut findings);
        assert!(
            findings.iter().any(|f| {
                f.rule == "doc-technical-writing"
                    && f.message
                        .to_ascii_lowercase()
                        .contains(&format!("`{term}`"))
            }),
            "expected `{term}` in {doc:?} to fail doc-technical-writing, got: {findings:?}"
        );
    }

    let valid_doc = concat!(
        "# Surface Elevation and Rule Alignment\n",
        "Check `doc-mandate-parity`, `settings-ui-parity`, `EditorialCitationBadge`, and `SettingsEditorialGrid`.\n",
        "Keep elevated surfaces and elevation steps aligned with 1:1 coverage checks.\n",
    );
    let mut clean = Vec::new();
    crate::text_checks::scan_text_file("docs/UI_DESIGN.md", valid_doc, &mut clean);
    assert!(
        !clean.iter().any(|f| f.rule == "doc-technical-writing"),
        "inline code identifiers and technical elevation terms must not false-positive: {clean:?}"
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
fn allows_serialize_only_and_cfg_test_serde_tagged_or_untagged() {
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
fn slop_checks_catches_soul_buzzwords_in_prod_rust_and_dart_comments_and_ui_strings() {
    use crate::slop_checks::scan_slop_file;

    let rust_src = concat!(
        "//! Breakthrough engine module.\n",
        "/// Bespoke parser with craftsmanship.\n",
        "// Me-too fallback with editorial polish.\n",
        "/* Soulful world-class framing */\n",
        "pub fn run() { /* cutting-edge next-gen game-changer */ }\n",
        "pub fn mood() {} // elevate delight seamless\n",
    );
    let mut rust_findings = Vec::new();
    scan_slop_file(
        "crates/bistre-protocol/src/sample.rs",
        rust_src,
        &mut rust_findings,
    );
    let rust_lines: Vec<usize> = rust_findings
        .iter()
        .filter(|f| f.rule == "no-buzzword-comment")
        .map(|f| f.line)
        .collect();
    assert_eq!(
        rust_lines,
        vec![1, 2, 3, 4, 5, 6],
        "findings: {rust_findings:?}"
    );
    assert!(
        rust_findings
            .iter()
            .filter(|f| f.rule == "no-buzzword-comment")
            .all(|f| f.fix_hint.contains("SOUL.md")),
        "expected SOUL.md pointer: {rust_findings:?}"
    );

    let dart_src = concat!(
        "/// Editorial header bar.\n",
        "// Bespoke icon tint.\n",
        "const labelA = 'World-class editor';\n",
        "const labelB = \"Seamless polish for users\";\n",
        "/* Cutting-edge layout */\n",
    );
    let mut dart_findings = Vec::new();
    scan_slop_file(
        "apps/bistre_app/lib/sample.dart",
        dart_src,
        &mut dart_findings,
    );
    let dart_lines: Vec<usize> = dart_findings
        .iter()
        .filter(|f| f.rule == "no-buzzword-comment")
        .map(|f| f.line)
        .collect();
    assert_eq!(
        dart_lines,
        vec![1, 2, 3, 4, 5],
        "findings: {dart_findings:?}"
    );
}

#[test]
fn slop_checks_allows_binary_terms_tests_and_technical_identifiers_for_buzzword_guard() {
    use crate::slop_checks::scan_slop_file;

    let rust_ok = concat!(
        "/// Validates MAGIC header, magic bytes, and even parity bit.\n",
        "pub const MAGIC: [u8; 4] = *b\"BSTR\";\n",
        "pub const URL: &str = \"https://example.com/editorial/bespoke\";\n",
        "pub const QUOTE: char = '\"';\n",
        "#[cfg(test)]\n",
        "mod tests {\n",
        "    // Editorial bespoke breakthrough test comment.\n",
        "}\n",
    );
    let mut rust_clean = Vec::new();
    scan_slop_file(
        "crates/bistre-protocol/src/frame.rs",
        rust_ok,
        &mut rust_clean,
    );
    scan_slop_file(
        "crates/bistre-protocol/tests/frame_test.rs",
        "// Editorial bespoke test file.\n",
        &mut rust_clean,
    );
    assert!(
        !rust_clean.iter().any(|f| f.rule == "no-buzzword-comment"),
        "legitimate binary comments, URLs, and tests must not trigger: {rust_clean:?}"
    );

    let dart_ok = concat!(
        "/// Renders a 1 px hairline border with elevated surface tone.\n",
        "final tone = FolioTone.elevated;\n",
        "final density = FolioEmptyStateDensity.editorial;\n",
        "const label = 'API keys stay encrypted in your OS keystore.';\n",
    );
    let mut dart_clean = Vec::new();
    scan_slop_file("apps/bistre_app/lib/sample.dart", dart_ok, &mut dart_clean);
    assert!(
        !dart_clean.iter().any(|f| f.rule == "no-buzzword-comment"),
        "technical Dart identifiers and clean comments must not trigger: {dart_clean:?}"
    );
}

#[test]
fn async_rpc_macro_guard_flags_direct_storage_and_vault_calls_and_allows_offloaded()
-> Result<(), String> {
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
fn protocol_silent_parse_guard_rejects_infallible_parse_and_allows_try_parse() -> Result<(), String>
{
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
fn doc_mandate_parity_enforces_ui_design_spec_anchors() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_ui_spec_parity")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/fullstack-architect"))
        .map_err(|e| e.to_string())?;

    let common = concat!(
        "Direct architectural replacement from scratch rejecting timid tweaks against ground-truth baselines; never relax stretch targets.\n",
        "Show-don't-tell UI/UX: communicate visually.\n",
        "Unlimited-item scaling: vertical fuzzy dropdowns over horizontal chips.\n",
        "Maximizing User Experience grounded in objective human psychology (OKLCH, APCA/WCAG, Gestalt, Fitts).\n",
        "Analyze user friction directly; never clone competitor UI; design original local-first workflows.\n",
        "Preserve Bistre dark brown soot-and-sepia pigment palette; reserve red strictly for critical or destructive actions.\n",
        "Minimalist code: Ousterhout deep modules, shallow nesting via early returns, zero atoms of confusion, locality of behavior, pure-core / effectful-shell.\n",
        "Rust: parse, don't validate, typestate, closed enums, cache-friendly zero-copy. Flutter: const widgets, exhaustive sealed switch, RepaintBoundary.\n",
        "60 fps MP4 walkthroughs (16 ms VSYNC steps), static PNG screenshots, and Linux gallery goldens.\n",
        "Strict technical writing: minimal markdown, zero U+2014 em dashes, zero buzzwords.\n",
    );
    let ui_spec = concat!(
        "UI/UX Design Specification: APCA Lc floors, 720 dp prose rail, FontFeature.tabularFigures(), <= 1.5 dp alignment, and test/ui_guards/.\n",
        "Smooth motion and scrolling: critically damped vsync transitions and smooth scrolling via BistreScrollBehavior.\n",
        "KISS anti-hardcode: only OpenRouter, OpenAI, Anthropic, and Google built in; forbid extra provider presets and canned prompt templates.\n",
        "Ban colorized left-border blockquote and callout styles; use rounded-rectangle containers with uniform 1px hairline borders.\n",
    );

    crate::io_util::write_string(
        &root.join("docs/UI_DESIGN.md"),
        &format!("{common}{ui_spec}"),
    )?;
    crate::io_util::write_string(
        &root.join(".agents/skills/fullstack-architect/SKILL.md"),
        &format!("---\nname: fullstack-architect\n---\n{common}"),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_mandate_parity(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        !findings.iter().any(|f| f.file == "docs/UI_DESIGN.md"),
        "complete UI_DESIGN.md must pass parity: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == ".agents/skills/fullstack-architect/SKILL.md"
                && f.rule == "doc-mandate-parity"
                && f.message.contains("UI/UX Design Specification")
        }),
        "missing UI/UX Design Specification anchors must fail parity: {findings:?}"
    );
    Ok(())
}

#[test]
fn slop_check_bans_colorized_left_border_blockquote_styles() {
    let bad_src = r"
Widget badQuote(dynamic theme, bool hc) {
  return ClipRRect(
    borderRadius: BistreRadius.card,
    child: Column(children: [
      DecoratedBox(
        decoration: BoxDecoration(
          border: Border(left: BorderSide(color: theme.borderHairline, width: 3)),
        ),
      ),
      DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.zero,
          border: BorderDirectional(
            start: BorderSide(color: theme.accentBrass.withValues(alpha: 0.7)),
          ),
        ),
      ),
      ClipRRect(
        borderRadius: BorderRadius.zero,
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: BorderDirectional(
              start: BorderSide(color: theme.statusWarn, width: hc ? 3 : 1.5),
            ),
          ),
        ),
      ),
    ]),
  );
}
";
    let mut bad_findings = Vec::new();
    crate::slop_checks::scan_slop_file(
        "apps/bistre_app/lib/features/chat/bad_quote.dart",
        bad_src,
        &mut bad_findings,
    );
    let hits: Vec<_> = bad_findings
        .iter()
        .filter(|f| f.rule == "no-colorized-blockquote-border")
        .collect();
    assert_eq!(
        hits.len(),
        3,
        "expected 3 standalone blockquote border hits: {hits:?}"
    );

    let good_src = r"
Widget goodCallout(dynamic theme) {
  return Column(children: [
    DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BistreRadius.card,
        border: Border.all(color: theme.borderHairline),
      ),
    ),
    DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BistreRadius.card,
        border: Border(left: BorderSide(color: theme.accentBrass, width: 3)),
      ),
    ),
    ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: BorderDirectional(
            start: BorderSide(color: theme.statusWarn, width: 3),
          ),
        ),
      ),
    ),
    Container(
      decoration: BoxDecoration(
        borderRadius: BistreRadius.card,
        color: theme.bgSurface,
      ),
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(left: BorderSide(color: theme.accentWax, width: 2.5)),
        ),
      ),
    ),
    DecoratedBox(
      decoration: BoxDecoration(
        border: BorderDirectional(start: BorderSide(color: theme.borderHairline)),
      ),
    ),
  ]);
}
";
    let mut good_findings = Vec::new();
    crate::slop_checks::scan_slop_file(
        "apps/bistre_app/lib/features/chat/good_callout.dart",
        good_src,
        &mut good_findings,
    );
    assert!(
        good_findings
            .iter()
            .all(|f| f.rule != "no-colorized-blockquote-border"),
        "rounded-rectangle paired colorized blockquotes and neutral hairlines must pass: {good_findings:?}"
    );
}

#[test]
fn doc_mandate_parity_enforces_smooth_motion_scroll_and_four_provider_kiss() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_doc_motion_kiss_parity")?;
    std::fs::create_dir_all(root.join("docs")).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(root.join(".agents/skills/plan")).map_err(|e| e.to_string())?;

    let common = concat!(
        "Direct architectural replacement from scratch rejecting timid tweaks against ground-truth baselines; never relax stretch targets.\n",
        "Show-don't-tell UI/UX: communicate visually.\n",
        "Unlimited-item scaling: vertical fuzzy dropdowns over horizontal chips.\n",
        "Maximizing User Experience grounded in objective human psychology (OKLCH, APCA/WCAG, Gestalt, Fitts).\n",
        "Analyze user friction directly; never clone competitor UI; design original local-first workflows.\n",
        "Preserve Bistre dark brown soot-and-sepia pigment palette; reserve red strictly for critical or destructive actions.\n",
        "UI/UX Design Specification: APCA Lc floors, 720 dp prose rail, FontFeature.tabularFigures(), <= 1.5 dp alignment, and test/ui_guards/.\n",
        "Minimalist code: Ousterhout deep modules, shallow nesting via early returns, zero atoms of confusion, locality of behavior, pure-core / effectful-shell.\n",
        "60 fps MP4 walkthroughs (16 ms VSYNC steps), static PNG screenshots, and Linux gallery goldens.\n",
        "Ban colorized left-border blockquote and callout styles; use rounded-rectangle containers with uniform 1px hairline borders.\n",
    );

    crate::io_util::write_string(
        &root.join("docs/UI_DESIGN.md"),
        &format!(
            "{common}Smooth critically damped vsync transitions and smooth scrolling via BistreScrollBehavior.\nOnly OpenRouter, OpenAI, Anthropic, and Google built in; forbid extra provider presets and canned prompt templates.\n"
        ),
    )?;
    crate::io_util::write_string(
        &root.join(".agents/skills/plan/SKILL.md"),
        &format!("---\nname: plan\n---\n{common}"),
    )?;

    let mut findings = Vec::new();
    crate::doc_checks::check_doc_mandate_parity(&root, &mut findings);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        !findings.iter().any(|f| f.file == "docs/UI_DESIGN.md"),
        "complete UI_DESIGN.md must pass parity: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == ".agents/skills/plan/SKILL.md"
                && f.rule == "doc-mandate-parity"
                && f.message.contains("smooth critically damped")
        }),
        "missing smooth motion/scroll mandate must fail parity: {findings:?}"
    );
    assert!(
        findings.iter().any(|f| {
            f.file == ".agents/skills/plan/SKILL.md"
                && f.rule == "doc-mandate-parity"
                && f.message.contains("4-provider")
        }),
        "missing 4-provider KISS anti-hardcode mandate must fail parity: {findings:?}"
    );
    Ok(())
}

#[test]
fn hardcode_and_motion_guards_flag_extra_presets_canned_templates_and_instant_routes() {
    let bad_rust = concat!(
        "const EXTRA: &str = \"https://api.deepseek.com/v1\";\n",
        "const STARTER_PROMPTS: &[&str] = &[\"Write code\"];\n",
        "const USER_FIELD: &str = \"title_prompt_template\";\n",
        "#[cfg(test)]\n",
        "mod tests {\n",
        "    const TEST_URL: &str = \"http://127.0.0.1:11434/v1\";\n",
        "}\n",
    );
    let mut rust_findings = Vec::new();
    crate::hardcode_checks::scan_hardcode_and_motion_guards(
        "crates/bistre-core/src/example.rs",
        bad_rust,
        &mut rust_findings,
    );
    assert_eq!(
        rust_findings.len(),
        2,
        "unexpected rust findings: {rust_findings:?}"
    );
    assert!(
        rust_findings
            .iter()
            .any(|f| f.rule == "no-extra-provider-presets")
    );
    assert!(
        rust_findings
            .iter()
            .any(|f| f.rule == "no-canned-prompt-templates")
    );

    let bad_dart = concat!(
        "const url = 'https://api.groq.com/openai/v1';\n",
        "const starterTemplates = <String>['Hello'];\n",
        "final route = PageRouteBuilder(transitionDuration: Duration.zero);\n",
        "final physics = const BouncingScrollPhysics();\n",
    );
    let mut dart_findings = Vec::new();
    crate::hardcode_checks::scan_hardcode_and_motion_guards(
        "apps/bistre_app/lib/features/settings/bad_example.dart",
        bad_dart,
        &mut dart_findings,
    );
    assert_eq!(
        dart_findings.len(),
        4,
        "unexpected dart findings: {dart_findings:?}"
    );

    let good_rust = concat!(
        "const BUILTIN: &[&str] = &[\n",
        "    \"https://openrouter.ai/api/v1\",\n",
        "    \"https://api.openai.com/v1\",\n",
        "    \"https://api.anthropic.com/v1\",\n",
        "    \"https://generativelanguage.googleapis.com/v1beta\",\n",
        "];\n",
        "pub struct Settings { pub title_prompt_template: String }\n",
    );
    let mut clean_findings = Vec::new();
    crate::hardcode_checks::scan_hardcode_and_motion_guards(
        "crates/bistre-core/src/clean.rs",
        good_rust,
        &mut clean_findings,
    );
    assert!(
        clean_findings.is_empty(),
        "4 built-in providers and title_prompt_template must pass: {clean_findings:?}"
    );

    // Pre-migration preset allowlist remains green until 4-provider KISS cleanup;
    // motion allowlist is removed and bistre_root_app_shell.dart is strictly enforced.
    let mut allowlisted = Vec::new();
    crate::hardcode_checks::scan_hardcode_and_motion_guards(
        "crates/bistre-protocol/src/presets.rs",
        "const LEGACY: &str = \"https://api.deepseek.com/v1\";\n",
        &mut allowlisted,
    );
    assert!(
        allowlisted.is_empty(),
        "preset baseline allowlisted files must pass: {allowlisted:?}"
    );

    let mut root_shell_findings = Vec::new();
    crate::hardcode_checks::scan_hardcode_and_motion_guards(
        "apps/bistre_app/lib/app/bistre_root_app_shell.dart",
        "final r = PageRouteBuilder(transitionDuration: BistreMotion.instant);\n",
        &mut root_shell_findings,
    );
    assert!(
        root_shell_findings
            .iter()
            .any(|f| f.rule == "no-instant-transition-bypass"),
        "bistre_root_app_shell.dart must not bypass no-instant-transition-bypass: {root_shell_findings:?}"
    );

    let mut workbench_findings = Vec::new();
    crate::hardcode_checks::scan_hardcode_and_motion_guards(
        "apps/bistre_app/lib/features/assistants/system_prompt_workbench.dart",
        "const starterTemplates = <String>['Hello'];\n",
        &mut workbench_findings,
    );
    assert!(
        workbench_findings
            .iter()
            .any(|f| f.rule == "no-canned-prompt-templates"),
        "system_prompt_workbench.dart must not bypass no-canned-prompt-templates: {workbench_findings:?}"
    );
}

#[test]
fn working_set_purge_guard_flags_prod_rust_and_desktop_runners_and_allows_tests() {
    let bad_rust = concat!(
        "fn trim() { unsafe { SetProcessWorkingSetSize(h, usize::MAX, usize::MAX); } }\n",
        "fn trim_ex() { unsafe { SetProcessWorkingSetSizeEx(h, 0, 0, 0); } }\n",
        "#[cfg(test)]\n",
        "mod tests {\n",
        "    fn ok_in_test() { let _ = EmptyWorkingSet(0); }\n",
        "}\n",
    );
    let mut rust_findings = Vec::new();
    crate::host_guards::scan_working_set_purge(
        "crates/bistre-ffi/src/lib.rs",
        bad_rust,
        &mut rust_findings,
    );
    assert_eq!(rust_findings.len(), 2, "unexpected: {rust_findings:?}");
    assert!(
        rust_findings
            .iter()
            .all(|f| f.rule == "no-working-set-purge")
    );

    let mut win_findings = Vec::new();
    crate::host_guards::scan_working_set_purge(
        "apps/bistre_app/windows/runner/flutter_window.cpp",
        "// EmptyWorkingSet is banned\nEmptyWorkingSet(GetCurrentProcess());\n",
        &mut win_findings,
    );
    assert_eq!(win_findings.len(), 1, "unexpected: {win_findings:?}");
    assert_eq!(win_findings.first().map(|f| f.line), Some(2));

    let mut linux_findings = Vec::new();
    crate::host_guards::scan_working_set_purge(
        "apps/bistre_app/linux/runner/my_application.cc",
        "fl_engine_notify_low_memory_warning(engine);\n",
        &mut linux_findings,
    );
    assert_eq!(linux_findings.len(), 1, "unexpected: {linux_findings:?}");

    let mut clean_findings = Vec::new();
    crate::host_guards::scan_working_set_purge(
        "crates/bistre-ffi/src/lib_tests.rs",
        "fn test_fn() { SetProcessWorkingSetSize(0, 0, 0); }\n",
        &mut clean_findings,
    );
    crate::host_guards::scan_working_set_purge(
        "apps/bistre_app/windows/runner/host_audio_test.cpp",
        "EmptyWorkingSet(GetCurrentProcess());\n",
        &mut clean_findings,
    );
    crate::host_guards::scan_working_set_purge(
        "apps/bistre_app/linux/runner/my_application.cc",
        "malloc_trim(0);\n",
        &mut clean_findings,
    );
    assert!(
        clean_findings.is_empty(),
        "expected clean pass: {clean_findings:?}"
    );
}

#[test]
fn host_channel_method_parity_detects_missing_handlers_and_accepts_clean_parity()
-> Result<(), String> {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
        "../../target/bistre-channel-parity-test-{}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    let dart_dir = dir.join("apps/bistre_app/lib/platform");
    let win_dir = dir.join("apps/bistre_app/windows/runner");
    let linux_dir = dir.join("apps/bistre_app/linux/runner");
    let kt_dir = dir.join("apps/bistre_app/android/app/src/main/kotlin/dev/bistre/bistre_app");
    std::fs::create_dir_all(&dart_dir).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(&win_dir).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(&linux_dir).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(&kt_dir).map_err(|e| e.to_string())?;

    crate::io_util::write_string(
        &dart_dir.join("host_bridge.dart"),
        concat!(
            "const ch = MethodChannel('bistre/desktop_host');\n",
            "Future<void> f() async {\n",
            "  await invokeBool('trimHostMemory');\n",
            "  await invokeBool('setTrayEnabled');\n",
            "  await invokeBool('installUpdate');\n",
            "  await invokeBool('missingEverywhere');\n",
            "}\n",
        ),
    )?;
    crate::io_util::write_string(
        &dart_dir.join("vault_key_host.dart"),
        concat!(
            "Future<void> v() async {\n",
            "  const channel = MethodChannel('dev.bistre.app/vault_key');\n",
            "  await channel.invokeMethod<bool>('obtainDataKey');\n",
            "  await channel.invokeMethod<bool>('missingVaultOp');\n",
            "}\n",
        ),
    )?;
    crate::io_util::write_string(
        &win_dir.join("flutter_window.cpp"),
        "if (method == \"trimHostMemory\") {}\nif (method == \"setTrayEnabled\") {}\n",
    )?;
    crate::io_util::write_string(
        &linux_dir.join("my_application.cc"),
        "if (g_strcmp0(method, \"trimHostMemory\") == 0) {}\n",
    )?;
    crate::io_util::write_string(
        &kt_dir.join("MainActivity.kt"),
        concat!(
            "private const val HOST_CHANNEL = \"bistre/desktop_host\"\n",
            "private const val VAULT_CHANNEL = \"dev.bistre.app/vault_key\"\n",
            "fun reg(m: BinaryMessenger) {\n",
            "  regCh(MethodChannel(m, HOST_CHANNEL)) { call, result ->\n",
            "    when (call.method) {\n",
            "      \"trimHostMemory\" -> result.success(true)\n",
            "      \"installUpdate\" -> result.success(true)\n",
            "      else -> result.notImplemented()\n",
            "    }\n",
            "  }\n",
            "  regCh(MethodChannel(m, VAULT_CHANNEL)) { call, result ->\n",
            "    when (call.method) {\n",
            "      \"obtainDataKey\" -> result.success(null)\n",
            "      else -> result.notImplemented()\n",
            "    }\n",
            "  }\n",
            "}\n",
        ),
    )?;

    let mut findings = Vec::new();
    crate::host_guards::check_host_channel_method_parity(&dir, &mut findings);
    assert_eq!(
        findings.len(),
        4,
        "expected 3 desktop_host + 1 vault_key missing: {findings:?}"
    );
    assert!(
        findings
            .iter()
            .all(|f| f.rule == "host-channel-method-parity")
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("missingEverywhere") && f.message.contains("Windows"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("missingEverywhere") && f.message.contains("Linux"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("missingEverywhere") && f.message.contains("Android"))
    );
    assert!(
        findings
            .iter()
            .any(|f| f.message.contains("missingVaultOp") && f.message.contains("Android"))
    );

    crate::io_util::write_string(
        &dart_dir.join("host_bridge.dart"),
        "Future<void> f() async { await invokeBool('trimHostMemory'); await invokeBool('setTrayEnabled'); await invokeBool('installUpdate'); }\n",
    )?;
    crate::io_util::write_string(
        &dart_dir.join("vault_key_host.dart"),
        "Future<void> v() async { const c = MethodChannel('dev.bistre.app/vault_key'); await c.invokeMethod<bool>('obtainDataKey'); }\n",
    )?;
    let mut clean = Vec::new();
    crate::host_guards::check_host_channel_method_parity(&dir, &mut clean);
    assert!(clean.is_empty(), "expected clean parity: {clean:?}");

    let _ = std::fs::remove_dir_all(&dir);
    Ok(())
}

#[test]
fn bistre_lints_registry_sync_passes_on_current_repo_and_catches_drift() -> Result<(), String> {
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut repo_findings = Vec::new();
    crate::lints_registry_checks::check_bistre_lints_registry_sync(&repo_root, &mut repo_findings);
    assert!(
        repo_findings.is_empty(),
        "expected current repo bistre_lints registry to match analysis_options.yaml: {repo_findings:?}"
    );

    let root = crate::io_util::create_scratch_dir("bistre_lints_registry_sync")?;
    crate::io_util::write_string(
        &root.join("tools/bistre_lints/lib/main.dart"),
        concat!(
            "void register(PluginRegistry registry) {\n",
            "  registry.registerLintRule(AlphaRule());\n",
            "  registry.registerLintRule(BetaRule());\n",
            "  registry.registerLintRule(GammaRule());\n",
            "}\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("tools/bistre_lints/lib/src/rules.dart"),
        concat!(
            "class AlphaRule extends AnalysisRule {\n",
            "  static const LintCode code = LintCode('bistre_alpha', 'msg');\n",
            "}\n",
            "class BetaRule extends AnalysisRule {\n",
            "  static const LintCode code = LintCode(name: 'bistre_beta', 'msg');\n",
            "}\n",
            "class GammaRule extends AnalysisRule {\n",
            "  static const LintCode code = LintCode('bistre_gamma', 'msg');\n",
            "}\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join("analysis_options.yaml"),
        concat!(
            "plugins:\n",
            "  bistre_lints:\n",
            "    path: tools/bistre_lints\n",
            "    diagnostics:\n",
            "      bistre_alpha: true\n",
            "      bistre_beta: false\n",
            "      bistre_stale_unknown: true\n",
        ),
    )?;

    let mut bad = Vec::new();
    crate::lints_registry_checks::check_bistre_lints_registry_sync(&root, &mut bad);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(bad.len(), 3, "expected missing + false + stale: {bad:?}");
    assert!(bad.iter().all(|f| f.rule == "bistre-lints-registry-sync"));
    assert!(
        bad.iter()
            .any(|f| f.message.contains("bistre_gamma") && f.message.contains("missing"))
    );
    assert!(
        bad.iter()
            .any(|f| f.message.contains("bistre_beta") && f.message.contains("false"))
    );
    assert!(
        bad.iter()
            .any(|f| f.message.contains("bistre_stale_unknown") && f.message.contains("unknown"))
    );
    Ok(())
}

#[test]
fn no_scheduled_auto_release_passes_on_current_repo_and_rejects_schedule_block()
-> Result<(), String> {
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut repo_findings = Vec::new();
    crate::workflow_checks::check_no_scheduled_auto_release(&repo_root, &mut repo_findings);
    assert!(
        repo_findings.is_empty(),
        "expected current repo release workflows to pass: {repo_findings:?}"
    );

    let root = crate::io_util::create_scratch_dir("bistre_no_scheduled_release")?;
    crate::io_util::write_string(
        &root.join(".github/workflows/release.yml"),
        "name: Release\n# no cron schedule\non:\n  workflow_dispatch:\n",
    )?;
    crate::io_util::write_string(
        &root.join(".github/workflows/release-train.yml"),
        concat!(
            "name: Release Train\n",
            "on:\n",
            "  workflow_dispatch:\n",
            "  schedule:\n",
            "    - cron: '0 2 * * *'\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join(".github/workflows/release-tag.yml"),
        "name: Release Tag\non: [workflow_dispatch, schedule]\n",
    )?;

    let mut bad = Vec::new();
    crate::workflow_checks::check_no_scheduled_auto_release(&root, &mut bad);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert!(
        bad.iter().all(|f| f.rule == "no-scheduled-auto-release"
            && f.fix_hint.contains("docs/CI_AND_RELEASE.md")),
        "expected actionable docs/CI_AND_RELEASE.md error: {bad:?}"
    );
    assert!(
        !bad.iter()
            .any(|f| f.file == ".github/workflows/release.yml"),
        "comment-only schedule mention must not trigger: {bad:?}"
    );
    assert!(
        bad.iter()
            .any(|f| f.file == ".github/workflows/release-train.yml")
    );
    assert!(
        bad.iter()
            .any(|f| f.file == ".github/workflows/release-tag.yml")
    );
    Ok(())
}

#[test]
fn desktop_self_test_gate_sync_passes_on_current_repo_and_catches_missing_gates()
-> Result<(), String> {
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut repo_findings = Vec::new();
    crate::workflow_checks::check_desktop_self_test_gate_sync(&repo_root, &mut repo_findings);
    assert!(
        repo_findings.is_empty(),
        "expected current repo desktop --self-test gates to pass: {repo_findings:?}"
    );

    let root = crate::io_util::create_scratch_dir("bistre_desktop_self_test_sync")?;
    crate::io_util::write_string(
        &root.join(".github/workflows/ci.yml"),
        concat!(
            "name: CI\n",
            "jobs:\n",
            "  flutter-desktop:\n",
            "    steps:\n",
            "      - run: |\n",
            "          # xvfb-run -a ./bistre_app --self-test\n",
            "          echo skipped\n",
        ),
    )?;
    crate::io_util::write_string(
        &root.join(".github/workflows/release.yml"),
        concat!(
            "name: Release\n",
            "jobs:\n",
            "  packaging-smoke-linux:\n",
            "    steps:\n",
            "      - run: echo no smoke\n",
            "  packaging-smoke-windows:\n",
            "    steps:\n",
            "      - run: Start-Process $exe -ArgumentList '--self-test'\n",
        ),
    )?;

    let mut bad = Vec::new();
    crate::workflow_checks::check_desktop_self_test_gate_sync(&root, &mut bad);
    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(
        bad.len(),
        3,
        "expected missing Linux CI, Windows CI, and Linux release self-test gates: {bad:?}"
    );
    assert!(bad.iter().all(|f| f.rule == "desktop-self-test-gate-sync"
        && f.fix_hint.contains("docs/CI_AND_RELEASE.md")));
    assert!(
        bad.iter()
            .any(|f| f.file == ".github/workflows/ci.yml" && f.message.contains("Linux"))
    );
    assert!(
        bad.iter()
            .any(|f| f.file == ".github/workflows/ci.yml" && f.message.contains("Windows"))
    );
    assert!(bad.iter().any(|f| f.file == ".github/workflows/release.yml"
        && f.message.contains("packaging-smoke-linux")));
    Ok(())
}

#[test]
fn perf_budget_doc_sync_passes_on_current_repo() {
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut findings = Vec::new();
    crate::doc_checks::check_perf_budget_doc_sync(&repo_root, &mut findings);
    assert!(
        findings.is_empty(),
        "expected current repo docs/CI_AND_RELEASE.md to match perf/report.rs budgets: {findings:?}"
    );
}

#[test]
fn perf_budget_doc_sync_catches_stale_numbers_in_mutated_copy() -> Result<(), String> {
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let original = std::fs::read_to_string(repo_root.join("docs/CI_AND_RELEASE.md"))
        .map_err(|err| format!("failed to read docs/CI_AND_RELEASE.md: {err}"))?;

    let stale_all = original
        .replacen(
            "`30 ms` budget reporting `OVER`, `60 ms` hard-fail",
            "`45 ms` budget reporting `OVER`, `90 ms` hard-fail",
            1,
        )
        .replacen(
            "`30 ms` budget reporting `OVER`, `180 ms` hard-fail",
            "`50 ms` budget reporting `OVER`, `220 ms` hard-fail",
            1,
        )
        .replacen("fallback at `75/110 MiB`", "fallback at `80/120 MiB`", 1)
        .replacen(
            "`desktop_idle_rss_mib` at `120/160 MiB`",
            "`desktop_idle_rss_mib` at `130/170 MiB`",
            1,
        )
        .replacen(
            "`desktop_idle_private_mib` at `75/110 MiB`",
            "`desktop_idle_private_mib` at `85/125 MiB`",
            1,
        );

    let root = crate::io_util::create_scratch_dir("bistre_perf_budget_doc_sync")?;
    crate::io_util::write_string(&root.join("docs/CI_AND_RELEASE.md"), &stale_all)?;

    let mut bad = Vec::new();
    crate::doc_checks::check_perf_budget_doc_sync(&root, &mut bad);
    assert_eq!(
        bad.len(),
        5,
        "expected findings for all 5 mutated desktop perf metrics: {bad:?}"
    );
    assert!(
        bad.iter()
            .all(|f| f.rule == "perf-budget-doc-sync" && f.file == "docs/CI_AND_RELEASE.md")
    );
    assert!(
        bad.iter()
            .any(|f| f.message.contains("desktop_first_frame_ms"))
    );
    assert!(
        bad.iter()
            .any(|f| f.message.contains("desktop_chat_ready_ms"))
    );
    assert!(
        bad.iter()
            .any(|f| f.message.contains("Linux `desktop_idle_private_mib`"))
    );
    assert!(
        bad.iter()
            .any(|f| f.message.contains("Windows `desktop_idle_rss_mib`"))
    );
    assert!(
        bad.iter()
            .any(|f| f.message.contains("Windows `desktop_idle_private_mib`"))
    );

    // Mutate only Linux idle private MiB while Windows keeps the matching 75/110 MiB.
    let stale_linux_only =
        original.replacen("fallback at `75/110 MiB`", "fallback at `95/140 MiB`", 1);
    crate::io_util::write_string(&root.join("docs/CI_AND_RELEASE.md"), &stale_linux_only)?;
    let mut linux_only_findings = Vec::new();
    crate::doc_checks::check_perf_budget_doc_sync(&root, &mut linux_only_findings);

    let _cleanup = std::fs::remove_dir_all(&root);

    assert_eq!(
        linux_only_findings.len(),
        1,
        "expected isolated Linux idle private drift finding: {linux_only_findings:?}"
    );
    assert!(
        linux_only_findings
            .first()
            .is_some_and(|f| f.message.contains("Linux `desktop_idle_private_mib`"))
    );
    Ok(())
}
