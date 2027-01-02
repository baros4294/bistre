//! ELF 16 KiB / APK ZIP64 verification, version sync, and release-prepare tests.

use crate::Finding;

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

struct ZipEntryMeta<'a> {
    name: &'a [u8],
    method: u16,
    crc32: u32,
    comp_size: u64,
    uncomp_size: u64,
    lfh_off: u64,
}

fn append_zip_lfh<'a>(
    out: &mut Vec<u8>,
    name: &'a [u8],
    data: &[u8],
    deflate: bool,
) -> Result<ZipEntryMeta<'a>, String> {
    use flate2::write::DeflateEncoder;
    use flate2::{Compression, Crc};
    use std::io::Write as _;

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
    let name_len = u16::try_from(name.len()).map_err(|err| err.to_string())?;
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
    out.extend_from_slice(name);
    out.extend_from_slice(&payload);
    Ok(ZipEntryMeta {
        name,
        method,
        crc32,
        comp_size: u64::from(comp_u32),
        uncomp_size: u64::from(uncomp_u32),
        lfh_off,
    })
}

fn append_zip_eocd(
    out: &mut Vec<u8>,
    cd_start: u64,
    count: usize,
    zip64: bool,
) -> Result<(), String> {
    let cd_end = u64::try_from(out.len()).map_err(|err| err.to_string())?;
    let cd_size = cd_end.saturating_sub(cd_start);
    if zip64 {
        let count_u64 = u64::try_from(count).map_err(|err| err.to_string())?;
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
        out.extend_from_slice(&cd_end.to_le_bytes());
        out.extend_from_slice(&1_u32.to_le_bytes());
        out.extend_from_slice(&0x0605_4b50_u32.to_le_bytes());
        out.extend_from_slice(&0_u32.to_le_bytes());
        out.extend_from_slice(&u16::MAX.to_le_bytes());
        out.extend_from_slice(&u16::MAX.to_le_bytes());
        out.extend_from_slice(&u32::MAX.to_le_bytes());
        out.extend_from_slice(&u32::MAX.to_le_bytes());
        out.extend_from_slice(&0_u16.to_le_bytes());
    } else {
        let count16 = u16::try_from(count).map_err(|err| err.to_string())?;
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
    Ok(())
}

fn build_test_zip(entries: &[(&str, &[u8], bool)], zip64: bool) -> Result<Vec<u8>, String> {
    let mut out = Vec::new();
    let mut metas = Vec::new();
    for &(name, data, deflate) in entries {
        metas.push(append_zip_lfh(&mut out, name.as_bytes(), data, deflate)?);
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
    append_zip_eocd(&mut out, cd_start, metas.len(), zip64)?;
    Ok(out)
}

#[test]
fn elf_verify_accepts_16k_aligned_rejects_4k() {
    let ok = crate::elf::verify_elf_bytes("ok.so", &build_test_elf(0x4000, 0x4000, 0x8000));
    assert!(ok.is_valid(), "expected 16 KiB ELF to pass: {ok:?}");

    let bad_align = crate::elf::verify_elf_bytes("bad.so", &build_test_elf(0x1000, 0x1000, 0x1000));
    assert!(!bad_align.is_valid(), "expected 4 KiB ELF to fail");

    let bad_cong = crate::elf::verify_elf_bytes("cong.so", &build_test_elf(0x4000, 0x1000, 0x2000));
    assert!(!bad_cong.is_valid(), "expected incongruent ELF to fail");
}

#[test]
fn elf_verify_apk_reads_stored_deflated_entries() -> Result<(), String> {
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
fn elf_verify_apk_rejects_missing_so_corrupt_archives() -> Result<(), String> {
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
fn verify_apk_archive_accepts_valid_rejects_oversized_unstripped() -> Result<(), String> {
    let dir = crate::io_util::create_scratch_dir("bistre_verify_apk_merged")?;
    let good_elf = build_test_elf(0x4000, 0x4000, 0x4000);
    let bad_elf = build_test_elf(0x1000, 0x4000, 0x4000);

    let ok_apk = dir.join("ok.apk");
    write_test_bytes(
        &ok_apk,
        &build_test_zip(
            &[
                ("lib/arm64-v8a/libbistre_ffi.so", &good_elf, false),
                ("lib/arm64-v8a/libapp.so", &good_elf, false),
                ("assets/flutter_assets/FontManifest.json", b"[]", false),
            ],
            false,
        )?,
    )?;
    let ok_report = crate::verify_apk::verify_apk_archive_only(&ok_apk)?;
    assert_eq!(ok_report.failures(), 0, "errors: {:?}", ok_report.errors);

    let bad_apk = dir.join("bad.apk");
    write_test_bytes(
        &bad_apk,
        &build_test_zip(
            &[
                ("lib/arm64-v8a/libbistre_ffi.so", &bad_elf, false),
                ("lib/arm64-v8a/libapp.so", &good_elf, false),
                ("assets/flutter_assets/NOTICES.Z", b"notice", false),
                (
                    "assets/flutter_assets/shaders/ink_sparkle.frag",
                    b"shader",
                    false,
                ),
            ],
            false,
        )?,
    )?;
    let bad_report = crate::verify_apk::verify_apk_archive_only(&bad_apk)?;
    assert!(bad_report.errors.iter().any(|e| e.contains("NOTICES.Z")));
    assert!(
        bad_report
            .errors
            .iter()
            .any(|e| e.contains("ink_sparkle.frag"))
    );
    assert!(
        bad_report
            .errors
            .iter()
            .any(|e| e.contains("ELF 16 KiB alignment check failed"))
    );

    let big_apk = dir.join("oversized.apk");
    let mut big_ffi = good_elf.clone();
    big_ffi.resize(4 * 1024 * 1024 + 1, 0);
    let mut oversized_app_so = good_elf;
    oversized_app_so.resize(7_548_928 + 1, 0);
    let padding = vec![0_u8; 15 * 1024 * 1024];
    write_test_bytes(
        &big_apk,
        &build_test_zip(
            &[
                ("lib/arm64-v8a/libbistre_ffi.so", &big_ffi, false),
                ("lib/arm64-v8a/libapp.so", &oversized_app_so, false),
                ("classes.dex", &padding, false),
            ],
            false,
        )?,
    )?;
    let big_report = crate::verify_apk::verify_apk_archive_only(&big_apk)?;
    let ci_fast_report = crate::verify_apk::verify_apk_archive_only_with_mode(&big_apk, true)?;
    let _cleanup = std::fs::remove_dir_all(&dir);
    assert!(big_report.errors.iter().any(|e| e.contains("25.0 MiB")));
    assert!(big_report.errors.iter().any(|e| e.contains("4.0 MiB")));
    assert!(big_report.errors.iter().any(|e| e.contains("7.2 MiB")));
    assert!(!ci_fast_report.errors.iter().any(|e| e.contains("25.0 MiB")));
    assert!(!ci_fast_report.errors.iter().any(|e| e.contains("4.0 MiB")));
    assert!(ci_fast_report.errors.iter().any(|e| e.contains("7.2 MiB")));
    Ok(())
}

#[test]
fn version_parse_bump() -> Result<(), String> {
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
fn release_prepare_renders_prepends_changelog_without_em_dash() {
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
fn release_prepare_renders_breaking_changes_before_added_without() {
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

fn init_release_test_repo(prefix: &str) -> Result<std::path::PathBuf, String> {
    use crate::io_util::{create_scratch_dir, run_cmd};
    let root = create_scratch_dir(prefix)?;
    for args in [
        &["init"][..],
        &["config", "user.name", "Test User"][..],
        &["config", "user.email", "test@example.com"][..],
    ] {
        let out = run_cmd("git", args, &root)?;
        if !out.status.success() {
            return Err(format!("git {args:?} failed"));
        }
    }
    write_version_sync_fixture(&root, "2.8.0")?;
    for args in [
        &["add", "."][..],
        &["commit", "-m", "chore: initial 2.8.0"][..],
        &["tag", "v2.8.0"][..],
    ] {
        let out = run_cmd("git", args, &root)?;
        if !out.status.success() {
            return Err(format!("git {args:?} failed"));
        }
    }
    crate::io_util::write_string(&root.join("README.md"), "updated\n")?;
    for args in [
        &["add", "README.md"][..],
        &["commit", "-m", "feat(ui): add release train view"][..],
    ] {
        let out = run_cmd("git", args, &root)?;
        if !out.status.success() {
            return Err(format!("git {args:?} failed"));
        }
    }
    Ok(root)
}

#[test]
fn release_prepare_supports_bump_version_overrides_mutual_exclusion() -> Result<(), String> {
    use crate::version::{ReleaseBump, ReleasePrepareOptions, prepare_release};

    let root = init_release_test_repo("bistre_release_prepare_overrides")?;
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

    assert!(
        prepare_release(
            &root,
            &ReleasePrepareOptions {
                dry_run: true,
                to_ref: None,
                bump_override: Some(ReleaseBump::Major),
                version_override: Some("3.0.0".to_owned()),
            },
        )
        .is_err()
    );
    assert!(
        prepare_release(
            &root,
            &ReleasePrepareOptions {
                dry_run: true,
                to_ref: None,
                bump_override: None,
                version_override: Some("2.8.0".to_owned()),
            },
        )
        .is_err()
    );
    assert!(
        prepare_release(
            &root,
            &ReleasePrepareOptions {
                dry_run: true,
                to_ref: None,
                bump_override: None,
                version_override: Some("major".to_owned()),
            },
        )
        .is_err()
    );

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
    let ahead_override = prepare_release(
        &root,
        &ReleasePrepareOptions {
            dry_run: true,
            to_ref: None,
            bump_override: None,
            version_override: Some("3.0.0".to_owned()),
        },
    )?;
    let _cleanup = std::fs::remove_dir_all(&root);
    assert!(ahead_override.needs_release);
    assert_eq!(ahead_override.next_semver.as_deref(), Some("3.0.0"));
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
fn version_bump_updates_all_surfaces_atomically_is_idempotent() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_version_atomic_bump")?;
    write_version_sync_fixture(&root, "2.8.0")?;

    let current = crate::version::read_app_version(&root)?;
    let next = current.bumped("minor")?;
    crate::version::write_app_version_with_date(&root, &next, "2026-12-27")?;

    let mut findings = Vec::new();
    crate::text_checks::check_version_sync(&crate::WorkspaceIndex::from_dir(&root), &mut findings);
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
fn version_sync_catches_drift_in_iss_metainfo_readme() -> Result<(), String> {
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
    crate::text_checks::check_version_sync(&crate::WorkspaceIndex::from_dir(&root), &mut findings);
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
