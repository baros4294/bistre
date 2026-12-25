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
        findings.iter().any(|f| f.message.contains("cfg_attr")),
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
    let findings = lint_one("crates/bistre-ffi/src/c_abi.rs", src);
    assert!(findings.is_empty(), "unexpected findings: {findings:?}");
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
fn elf_verify_accepts_16k_aligned_and_rejects_4k() {
    fn put(buf: &mut [u8], off: usize, src: &[u8]) {
        if let Some(dst) = buf.get_mut(off..off + src.len()) {
            dst.copy_from_slice(src);
        }
    }
    fn build_elf(p_align: u64, p_offset: u64, p_vaddr: u64) -> Vec<u8> {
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

    let ok = crate::elf::verify_elf_bytes("ok.so", &build_elf(0x4000, 0x4000, 0x8000));
    assert!(ok.is_valid(), "expected 16 KiB ELF to pass: {ok:?}");

    let bad_align = crate::elf::verify_elf_bytes("bad.so", &build_elf(0x1000, 0x1000, 0x1000));
    assert!(!bad_align.is_valid(), "expected 4 KiB ELF to fail");

    let bad_cong = crate::elf::verify_elf_bytes("cong.so", &build_elf(0x4000, 0x1000, 0x2000));
    assert!(!bad_cong.is_valid(), "expected incongruent ELF to fail");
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
            "import '../chat/registered_test.dart' as s01;\n",
            "import '../nested/bar_foo_test.dart' as s02;\n",
            "const shard1Suites = [\n",
            "  ShardSuite('chat/registered_test.dart', s01.main),\n",
            "  ShardSuite('nested/bar_foo_test.dart', s02.main),\n",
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
