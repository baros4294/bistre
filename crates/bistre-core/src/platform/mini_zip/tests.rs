//! Unit and security regression tests for `mini_zip`.

use std::io::{self, Cursor, Write};
use std::path::PathBuf;

use super::*;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn build_single_zip(name: &str, data: &[u8], deflate: bool) -> io::Result<Vec<u8>> {
    let mut buf = Vec::new();
    let mut zw = MiniZipWriter::new(Cursor::new(&mut buf));
    zw.start_file(name, deflate)?;
    zw.write_all(data)?;
    zw.finish()?;
    Ok(buf)
}

fn patch_first_cdh(
    buf: &mut [u8],
    crc32: Option<u32>,
    comp_size: Option<u32>,
    uncomp_size: Option<u32>,
) -> Result<(), &'static str> {
    let sig = SIG_CDH.to_le_bytes();
    let off = buf.windows(4).position(|w| w == sig).ok_or("cdh_missing")?;
    if let Some(v) = crc32 {
        write_u32_le(buf, off + 16, v);
    }
    if let Some(v) = comp_size {
        write_u32_le(buf, off + 20, v);
    }
    if let Some(v) = uncomp_size {
        write_u32_le(buf, off + 24, v);
    }
    Ok(())
}

#[test]
fn roundtrips_stored_and_deflated_entries_and_checks_crc() -> TestResult {
    let mut buf = Vec::new();
    {
        let mut zw = MiniZipWriter::new(Cursor::new(&mut buf));
        zw.start_file("a.txt", false)?;
        zw.write_all(b"hello stored")?;
        zw.start_file("dir/b.txt", true)?;
        zw.write_all(b"hello deflated repeated repeated repeated")?;
        zw.finish()?;
    }
    let mut ar = MiniZipArchive::new(Cursor::new(&buf))?;
    assert_eq!(ar.len(), 2);
    assert_eq!(ar.read_by_name_bounded("a.txt", 64)?, b"hello stored");
    assert_eq!(
        ar.read_by_name_bounded("dir/b.txt", 128)?,
        b"hello deflated repeated repeated repeated"
    );
    let pos = buf
        .windows(12)
        .position(|w| w == b"hello stored")
        .ok_or("stored payload missing")?;
    if let Some(b) = buf.get_mut(pos) {
        *b ^= 0xff;
    }
    let mut bad = MiniZipArchive::new(Cursor::new(&buf))?;
    assert!(bad.read_by_name_bounded("a.txt", 64).is_err());
    Ok(())
}

#[test]
fn enclosed_name_rejects_traversal_control_bytes_and_absolute_paths() {
    let mk = |name: &str| ZipEntryMeta {
        name: name.to_owned(),
        method: 0,
        crc32: 0,
        comp_size: 0,
        uncomp_size: 0,
        local_header_offset: 0,
        is_symlink: false,
    };
    assert_eq!(
        mk("attachments/a.png").enclosed_name(),
        Some(PathBuf::from("attachments/a.png"))
    );
    for bad in [
        "../escape",
        "dir/../../escape",
        "dir\\..\\escape",
        "/etc/passwd",
        "\\windows\\system32",
        "C:\\win\\file",
        "a\0b",
        "a\nb.txt",
        "a\rb.txt",
        "",
        ".",
    ] {
        assert!(
            mk(bad).enclosed_name().is_none(),
            "{bad:?} must be rejected"
        );
    }
}

#[test]
fn rejects_stored_size_mismatch_and_truncated_stored_entry() -> TestResult {
    let base = build_single_zip("a.txt", b"hello stored world", false)?;

    let mut bad_comp = base.clone();
    patch_first_cdh(&mut bad_comp, None, Some(17), None)?;
    let mut ar = MiniZipArchive::new(Cursor::new(&bad_comp))?;
    assert!(ar.read_by_name_bounded("a.txt", 64).is_err());
    assert!(ar.read_by_name_bounded("a.txt", 5).is_err());

    let mut truncated = base;
    patch_first_cdh(&mut truncated, None, Some(512), Some(512))?;
    let mut ar_trunc = MiniZipArchive::new(Cursor::new(&truncated))?;
    assert!(ar_trunc.read_by_name_bounded("a.txt", 1024).is_err());
    let avail = truncated.len().saturating_sub(35);
    assert!(ar_trunc.read_by_name_bounded("a.txt", avail).is_err());
    Ok(())
}

#[test]
fn enforces_crc32_at_exact_max_bytes_for_stored_and_deflated() -> TestResult {
    let s_payload = b"exact-len-12";
    let d_payload = b"deflated-exact-length-payload!";
    let mut s_zip = build_single_zip("s.txt", s_payload, false)?;
    let mut d_zip = build_single_zip("d.txt", d_payload, true)?;

    let mut s_ar = MiniZipArchive::new(Cursor::new(&s_zip))?;
    assert_eq!(
        s_ar.read_by_name_bounded("s.txt", s_payload.len())?,
        s_payload
    );
    let mut d_ar = MiniZipArchive::new(Cursor::new(&d_zip))?;
    assert_eq!(
        d_ar.read_by_name_bounded("d.txt", d_payload.len())?,
        d_payload
    );

    let s_crc = s_ar.entry_meta(0).ok_or("missing s")?.crc32;
    let d_crc = d_ar.entry_meta(0).ok_or("missing d")?.crc32;
    patch_first_cdh(&mut s_zip, Some(s_crc ^ 1), None, None)?;
    patch_first_cdh(&mut d_zip, Some(d_crc ^ 1), None, None)?;

    let mut s_bad = MiniZipArchive::new(Cursor::new(&s_zip))?;
    assert!(
        s_bad
            .read_by_name_bounded("s.txt", s_payload.len())
            .is_err()
    );
    let mut d_bad = MiniZipArchive::new(Cursor::new(&d_zip))?;
    assert!(
        d_bad
            .read_by_name_bounded("d.txt", d_payload.len())
            .is_err()
    );
    Ok(())
}

#[test]
fn rejects_deflated_size_mismatch_and_stream_exceeding_uncomp_size() -> TestResult {
    let payload = b"deflated payload of 32 bytes!!!!";
    let base = build_single_zip("d.txt", payload, true)?;

    let mut declared_larger = base.clone();
    patch_first_cdh(&mut declared_larger, None, None, Some(64))?;
    let mut ar_larger = MiniZipArchive::new(Cursor::new(&declared_larger))?;
    assert!(ar_larger.read_by_name_bounded("d.txt", 128).is_err());
    assert!(
        ar_larger
            .read_by_name_bounded("d.txt", payload.len())
            .is_err()
    );

    let mut declared_smaller = base.clone();
    patch_first_cdh(&mut declared_smaller, None, None, Some(16))?;
    let mut ar_smaller = MiniZipArchive::new(Cursor::new(&declared_smaller))?;
    assert!(ar_smaller.read_by_name_bounded("d.txt", 16).is_err());
    assert!(ar_smaller.read_by_name_bounded("d.txt", 20).is_err());
    assert!(ar_smaller.read_by_name_bounded("d.txt", 64).is_err());

    let mut trunc_comp = base;
    patch_first_cdh(&mut trunc_comp, None, Some(2), None)?;
    let mut ar_trunc = MiniZipArchive::new(Cursor::new(&trunc_comp))?;
    assert!(ar_trunc.read_by_name_bounded("d.txt", 64).is_err());
    Ok(())
}

#[test]
fn allows_valid_capped_prefix_reads_and_edge_cases() -> TestResult {
    let s_payload = b"0123456789abcdef";
    let d_payload = b"repeated prefix test repeated prefix test";
    let mut s_zip = build_single_zip("s.txt", s_payload, false)?;
    let d_zip = build_single_zip("d.txt", d_payload, true)?;

    let mut s_ar = MiniZipArchive::new(Cursor::new(&s_zip))?;
    assert_eq!(s_ar.read_by_name_bounded("s.txt", 8)?, b"01234567");
    assert_eq!(s_ar.read_by_name_bounded("s.txt", 0)?, b"");
    assert_eq!(s_ar.read_by_name_bounded("s.txt", usize::MAX)?, s_payload);

    let mut d_ar = MiniZipArchive::new(Cursor::new(&d_zip))?;
    assert_eq!(d_ar.read_by_name_bounded("d.txt", 10)?, b"repeated p");
    assert_eq!(d_ar.read_by_name_bounded("d.txt", 0)?, b"");
    assert_eq!(d_ar.read_by_name_bounded("d.txt", usize::MAX)?, d_payload);

    let s_crc = s_ar.entry_meta(0).ok_or("missing s")?.crc32;
    patch_first_cdh(&mut s_zip, Some(s_crc ^ 1), None, None)?;
    let mut s_bad = MiniZipArchive::new(Cursor::new(&s_zip))?;
    assert!(s_bad.read_by_name_bounded("s.txt", usize::MAX).is_err());

    let mut empty_stored = build_single_zip("e.txt", b"", false)?;
    let empty_deflated = build_single_zip("ed.txt", b"", true)?;
    let mut empty_stored_ar = MiniZipArchive::new(Cursor::new(&empty_stored))?;
    assert_eq!(empty_stored_ar.read_by_name_bounded("e.txt", 0)?, b"");
    assert_eq!(empty_stored_ar.read_by_name_bounded("e.txt", 16)?, b"");
    let mut empty_deflated_ar = MiniZipArchive::new(Cursor::new(&empty_deflated))?;
    assert_eq!(empty_deflated_ar.read_by_name_bounded("ed.txt", 0)?, b"");
    assert_eq!(empty_deflated_ar.read_by_name_bounded("ed.txt", 16)?, b"");

    patch_first_cdh(&mut empty_stored, Some(1), None, None)?;
    let mut empty_stored_bad = MiniZipArchive::new(Cursor::new(&empty_stored))?;
    assert!(empty_stored_bad.read_by_name_bounded("e.txt", 0).is_err());
    Ok(())
}

#[test]
fn rejects_zip_bomb_ratio_and_oversized_cd_without_oom() -> TestResult {
    // 2 MiB of zeros compresses to ~2 KiB (~1000:1 ratio) -> must trigger ratio guard.
    let bomb_payload = vec![0_u8; 2 * 1024 * 1024];
    let bomb_zip = build_single_zip("bomb.bin", &bomb_payload, true)?;
    let mut ar = MiniZipArchive::new(Cursor::new(&bomb_zip))?;
    let err = ar
        .read_by_name_bounded("bomb.bin", 4 * 1024 * 1024)
        .err()
        .ok_or("zip bomb must be rejected")?;
    assert_eq!(err.to_string(), "zip_decompression_ratio_exceeded");

    // Tiny archive claiming a 60 MiB Central Directory must fail before allocating.
    let mut fake_eocd = [0_u8; 22];
    write_u32_le(&mut fake_eocd, 0, SIG_EOCD);
    write_u16_le(&mut fake_eocd, 10, 1);
    write_u32_le(&mut fake_eocd, 12, 60 * 1024 * 1024);
    write_u32_le(&mut fake_eocd, 16, 0);
    assert!(MiniZipArchive::new(Cursor::new(&fake_eocd)).is_err());

    // Encrypted flag in LFH must fail closed.
    let mut enc_zip = build_single_zip("secret.txt", b"payload", false)?;
    write_u16_le(&mut enc_zip, 6, 0x0001);
    let mut enc_ar = MiniZipArchive::new(Cursor::new(&enc_zip))?;
    let enc_err = enc_ar
        .read_by_name_bounded("secret.txt", 64)
        .err()
        .ok_or("encrypted entry must be rejected")?;
    assert_eq!(enc_err.to_string(), "zip_encrypted_unsupported");
    Ok(())
}
