//! Seeded deterministic ZIP archive hardening tests for skill imports (`D2-08`, `A-132`).

use std::io::Write as _;

use bistre_core::skill_archive::{
    MAX_SKILL_BYTES, MAX_SKILL_ZIP_ENTRIES, parse_skill_zip, validate_skill_slug,
};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn make_zip(entries: &[(&str, &[u8], Option<u32>)]) -> Result<Vec<u8>, Box<dyn std::error::Error>> {
    let mut writer = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
    for (name, data, unix_mode) in entries {
        let mut opts = zip::write::SimpleFileOptions::default()
            .compression_method(zip::CompressionMethod::Deflated);
        if let Some(mode) = unix_mode {
            if (mode & 0o170_000) == 0o120_000 {
                let target = String::from_utf8_lossy(data);
                writer.add_symlink(*name, target.as_ref(), opts)?;
                continue;
            }
            opts = opts.unix_permissions(*mode);
        }
        writer.start_file(*name, opts)?;
        writer.write_all(data)?;
    }
    Ok(writer.finish()?.into_inner())
}

#[test]
fn entry_count_bomb_is_rejected_before_extraction() -> TestResult {
    let mut owned: Vec<(String, Vec<u8>)> = Vec::with_capacity(MAX_SKILL_ZIP_ENTRIES + 4);
    owned.push((
        "s/SKILL.md".to_owned(),
        b"---\nname: ok\n---\nbody".to_vec(),
    ));
    for i in 0..=(MAX_SKILL_ZIP_ENTRIES + 2) {
        owned.push((format!("s/f_{i}.txt"), b"x".to_vec()));
    }
    let refs: Vec<(&str, &[u8], Option<u32>)> = owned
        .iter()
        .map(|(n, b)| (n.as_str(), b.as_slice(), None))
        .collect();
    let zip_bytes = make_zip(&refs)?;
    let err = parse_skill_zip(&zip_bytes, None).err();
    assert_eq!(
        err.and_then(|e| e.detail_code).as_deref(),
        Some("skill_too_large")
    );
    Ok(())
}

#[test]
fn total_uncompressed_size_bomb_is_rejected_via_streaming_cap() -> TestResult {
    let payload_len = usize::try_from(MAX_SKILL_BYTES).unwrap_or(8 * 1024 * 1024) + 4096;
    let zeros = vec![b'A'; payload_len];
    let zip_bytes = make_zip(&[
        ("s/SKILL.md", b"---\nname: bomb\n---\nbody", None),
        ("s/big.txt", &zeros, None),
    ])?;
    assert!(
        zip_bytes.len() < 64 * 1024,
        "deflated payload should be compact"
    );
    let err = parse_skill_zip(&zip_bytes, None).err();
    assert_eq!(
        err.and_then(|e| e.detail_code).as_deref(),
        Some("skill_too_large")
    );
    Ok(())
}

#[test]
fn zip_slip_symlinks_secrets_and_reserved_device_slugs_are_rejected() -> TestResult {
    for bad_path in [
        "../escape.txt",
        "s/../../escape.txt",
        "/etc/passwd",
        r"s\..\escape.txt",
        "C:/Windows/win.ini",
        "s/con.txt",
        "s/NUL",
        "s/com1.md",
        "s/lpt9.txt",
        "s/.env",
        "s/.git/hooks/pre-commit",
        "s/.aws/credentials",
    ] {
        let zip_bytes = make_zip(&[
            ("s/SKILL.md", b"---\nname: ok\n---\nbody", None),
            (bad_path, b"payload", None),
        ])?;
        assert!(
            parse_skill_zip(&zip_bytes, None).is_err(),
            "accepted {bad_path}"
        );
    }

    let symlink_zip = make_zip(&[
        ("s/SKILL.md", b"---\nname: ok\n---\nbody", None),
        ("s/link.md", b"/etc/passwd", Some(0o120_777)),
    ])?;
    assert_eq!(
        parse_skill_zip(&symlink_zip, None)
            .err()
            .and_then(|e| e.detail_code)
            .as_deref(),
        Some("skill_zip_symlink_blocked")
    );

    for reserved in ["con", "PRN", "aux", "NUL", "com1", "COM9", "lpt1", "LPT9"] {
        assert!(validate_skill_slug(reserved).is_err(), "allowed {reserved}");
    }
    assert_eq!(validate_skill_slug("Code Review")?.as_str(), "code-review");
    Ok(())
}

proptest::proptest! {
    #![proptest_config(proptest::test_runner::Config {
        cases: 32,
        rng_seed: proptest::test_runner::RngSeed::Fixed(0x5111_219A),
        failure_persistence: None,
        ..proptest::test_runner::Config::default()
    })]

    #[test]
    fn fuzzed_unsafe_zip_paths_and_reserved_slugs_fail_closed(
        kind in 0_u8..=5,
        suffix in "[a-z0-9_]{1,12}",
        digit in 1_u8..=9,
    ) {
        let bad_entry = match kind {
            0 => format!("../{suffix}.txt"),
            1 => format!("s/../../{suffix}.txt"),
            2 => format!("/{suffix}.txt"),
            3 => format!("s\\{suffix}.txt"),
            4 => format!("s/COM{digit}.{suffix}"),
            _ => format!("s/.env.{suffix}"),
        };
        let Ok(zip_bytes) = make_zip(&[
            ("s/SKILL.md", b"---\nname: ok\n---\nbody", None),
            (&bad_entry, b"data", None),
        ]) else {
            return Err(proptest::test_runner::TestCaseError::fail("zip build failed"));
        };
        proptest::prop_assert!(parse_skill_zip(&zip_bytes, None).is_err());
        let com_slug = format!("COM{digit}");
        let lpt_slug = format!("LPT{digit}");
        proptest::prop_assert!(validate_skill_slug(&com_slug).is_err());
        proptest::prop_assert!(validate_skill_slug(&lpt_slug).is_err());
    }
}
