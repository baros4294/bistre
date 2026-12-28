//! Unit tests for `bistre-tool verify-apk`.

use std::io::Write as _;
use std::path::{Path, PathBuf};

use flate2::Crc;

use super::*;
use crate::io_util::create_scratch_dir;

fn write_at(buf: &mut [u8], off: usize, bytes: &[u8]) {
    if let Some(dst) = buf.get_mut(off..off.saturating_add(bytes.len())) {
        dst.copy_from_slice(bytes);
    }
}

fn make_elf64(p_align: u64) -> Vec<u8> {
    let mut buf = vec![0_u8; 64 + 56];
    write_at(&mut buf, 0, &[0x7f, b'E', b'L', b'F', 2, 1]);
    write_at(&mut buf, 0x20, &64_u64.to_le_bytes()); // e_phoff
    write_at(&mut buf, 0x36, &56_u16.to_le_bytes()); // e_phentsize
    write_at(&mut buf, 0x38, &1_u16.to_le_bytes()); // e_phnum
    // PT_LOAD program header at offset 64
    write_at(&mut buf, 64, &1_u32.to_le_bytes()); // p_type = PT_LOAD
    write_at(&mut buf, 64 + 0x08, &0x4000_u64.to_le_bytes()); // p_offset
    write_at(&mut buf, 64 + 0x10, &0x4000_u64.to_le_bytes()); // p_vaddr
    write_at(&mut buf, 64 + 0x30, &p_align.to_le_bytes()); // p_align
    buf
}

fn write_stored_zip(path: &Path, entries: &[(&str, &[u8])]) -> Result<(), String> {
    let mut out = Vec::new();
    let mut cd = Vec::new();

    for &(name, data) in entries {
        let local_off = u32::try_from(out.len()).map_err(|_| "zip offset overflow".to_owned())?;
        let name_bytes = name.as_bytes();
        let name_len =
            u16::try_from(name_bytes.len()).map_err(|_| "zip name overflow".to_owned())?;
        let data_len = u32::try_from(data.len()).map_err(|_| "zip size overflow".to_owned())?;
        let mut crc = Crc::new();
        crc.update(data);
        let crc32 = crc.sum();

        // Local file header
        out.extend_from_slice(&0x0403_4b50_u32.to_le_bytes());
        out.extend_from_slice(&20_u16.to_le_bytes());
        out.extend_from_slice(&0_u16.to_le_bytes());
        out.extend_from_slice(&0_u16.to_le_bytes()); // method = Stored
        out.extend_from_slice(&0_u16.to_le_bytes());
        out.extend_from_slice(&0_u16.to_le_bytes());
        out.extend_from_slice(&crc32.to_le_bytes());
        out.extend_from_slice(&data_len.to_le_bytes());
        out.extend_from_slice(&data_len.to_le_bytes());
        out.extend_from_slice(&name_len.to_le_bytes());
        out.extend_from_slice(&0_u16.to_le_bytes());
        out.extend_from_slice(name_bytes);
        out.extend_from_slice(data);

        // Central directory header
        cd.extend_from_slice(&0x0201_4b50_u32.to_le_bytes());
        cd.extend_from_slice(&20_u16.to_le_bytes());
        cd.extend_from_slice(&20_u16.to_le_bytes());
        cd.extend_from_slice(&0_u16.to_le_bytes());
        cd.extend_from_slice(&0_u16.to_le_bytes());
        cd.extend_from_slice(&0_u16.to_le_bytes());
        cd.extend_from_slice(&0_u16.to_le_bytes());
        cd.extend_from_slice(&crc32.to_le_bytes());
        cd.extend_from_slice(&data_len.to_le_bytes());
        cd.extend_from_slice(&data_len.to_le_bytes());
        cd.extend_from_slice(&name_len.to_le_bytes());
        cd.extend_from_slice(&0_u16.to_le_bytes());
        cd.extend_from_slice(&0_u16.to_le_bytes());
        cd.extend_from_slice(&0_u16.to_le_bytes());
        cd.extend_from_slice(&0_u16.to_le_bytes());
        cd.extend_from_slice(&0_u32.to_le_bytes());
        cd.extend_from_slice(&local_off.to_le_bytes());
        cd.extend_from_slice(name_bytes);
    }

    let cd_off = u32::try_from(out.len()).map_err(|_| "cd offset overflow".to_owned())?;
    let cd_size = u32::try_from(cd.len()).map_err(|_| "cd size overflow".to_owned())?;
    let count = u16::try_from(entries.len()).map_err(|_| "entry count overflow".to_owned())?;
    out.extend_from_slice(&cd);

    // EOCD
    out.extend_from_slice(&0x0605_4b50_u32.to_le_bytes());
    out.extend_from_slice(&0_u16.to_le_bytes());
    out.extend_from_slice(&0_u16.to_le_bytes());
    out.extend_from_slice(&count.to_le_bytes());
    out.extend_from_slice(&count.to_le_bytes());
    out.extend_from_slice(&cd_size.to_le_bytes());
    out.extend_from_slice(&cd_off.to_le_bytes());
    out.extend_from_slice(&0_u16.to_le_bytes());

    let mut file = File::create(path).map_err(|e| format!("create zip failed: {e}"))?;
    file.write_all(&out)
        .map_err(|e| format!("write zip failed: {e}"))?;
    Ok(())
}

fn write_valid_apk(dir: &Path) -> Result<PathBuf, String> {
    let apk = dir.join("app-release.apk");
    let good_elf = make_elf64(0x4000);
    write_stored_zip(
        &apk,
        &[
            ("lib/arm64-v8a/libbistre_ffi.so", &good_elf),
            ("lib/arm64-v8a/libapp.so", &good_elf),
            ("assets/flutter_assets/FontManifest.json", b"[]"),
        ],
    )?;
    Ok(apk)
}

#[test]
fn verify_apk_archive_passes_for_valid_apk() -> Result<(), String> {
    let dir = create_scratch_dir("bistre_verify_apk_ok")?;
    let apk = write_valid_apk(&dir)?;
    let report = verify_apk_archive_only(&apk)?;
    let _ = std::fs::remove_dir_all(&dir);
    assert_eq!(
        report.failures(),
        0,
        "unexpected errors: {:?}",
        report.errors
    );
    assert!(report.lines.iter().any(|l| l.contains("libbistre_ffi.so")));
    assert!(report.lines.iter().any(|l| l.contains("libapp.so")));
    Ok(())
}

#[test]
fn verify_apk_rejects_oversized_apk_and_oversized_so() -> Result<(), String> {
    let dir = create_scratch_dir("bistre_verify_apk_oversized")?;
    let apk = dir.join("oversized.apk");
    let good_elf = make_elf64(0x4000);
    let mut big_ffi = good_elf.clone();
    big_ffi.resize(4 * 1024 * 1024 + 1, 0);
    let mut big_app = good_elf;
    big_app.resize(7_548_928 + 1, 0);
    let padding = vec![0_u8; 15 * 1024 * 1024];

    write_stored_zip(
        &apk,
        &[
            ("lib/arm64-v8a/libbistre_ffi.so", &big_ffi),
            ("lib/arm64-v8a/libapp.so", &big_app),
            ("classes.dex", &padding),
        ],
    )?;
    let report = verify_apk_archive_only(&apk)?;
    let _ = std::fs::remove_dir_all(&dir);
    assert!(report.errors.iter().any(|e| e.contains("25.0 MiB")));
    assert!(report.errors.iter().any(|e| e.contains("4.0 MiB")));
    assert!(report.errors.iter().any(|e| e.contains("7.2 MiB")));
    Ok(())
}

#[test]
fn verify_apk_rejects_unstripped_flutter_assets_and_bad_elf_alignment() -> Result<(), String> {
    let dir = create_scratch_dir("bistre_verify_apk_bad_assets")?;
    let apk = dir.join("bad.apk");
    let bad_elf = make_elf64(0x1000);
    let good_elf = make_elf64(0x4000);

    write_stored_zip(
        &apk,
        &[
            ("lib/arm64-v8a/libbistre_ffi.so", &bad_elf),
            ("lib/arm64-v8a/libapp.so", &good_elf),
            ("assets/flutter_assets/NOTICES.Z", b"notice"),
            ("assets/flutter_assets/shaders/ink_sparkle.frag", b"shader"),
        ],
    )?;
    let report = verify_apk_archive_only(&apk)?;
    let _ = std::fs::remove_dir_all(&dir);
    assert!(report.errors.iter().any(|e| e.contains("NOTICES.Z")));
    assert!(report.errors.iter().any(|e| e.contains("ink_sparkle.frag")));
    assert!(
        report
            .errors
            .iter()
            .any(|e| e.contains("ELF 16 KiB alignment check failed"))
    );
    Ok(())
}

#[cfg(unix)]
#[test]
fn verify_apk_runs_zipalign_and_aapt2_checks() -> Result<(), String> {
    use std::os::unix::fs::PermissionsExt as _;

    let dir = create_scratch_dir("bistre_verify_apk_tools")?;
    let apk = write_valid_apk(&dir)?;
    let zipalign_ok = dir.join("zipalign-ok");
    let aapt2_ok = dir.join("aapt2-ok");
    let aapt2_missing = dir.join("aapt2-missing");

    crate::io_util::write_string(&zipalign_ok, "#!/bin/sh\nexit 0\n")?;
    crate::io_util::write_string(
        &aapt2_ok,
        "#!/bin/sh\necho 'uses-permission: name=android.permission.REQUEST_INSTALL_PACKAGES'\n",
    )?;
    crate::io_util::write_string(
        &aapt2_missing,
        "#!/bin/sh\necho 'uses-permission: name=android.permission.INTERNET'\n",
    )?;
    for p in [&zipalign_ok, &aapt2_ok, &aapt2_missing] {
        std::fs::set_permissions(p, std::fs::Permissions::from_mode(0o755))
            .map_err(|e| format!("chmod failed: {e}"))?;
    }

    let ok_report = verify_apk(
        &apk,
        &VerifyApkOptions {
            zipalign_bin: Some(zipalign_ok.clone()),
            aapt2_bin: Some(aapt2_ok),
        },
    )?;
    assert_eq!(
        ok_report.failures(),
        0,
        "unexpected errors: {:?}",
        ok_report.errors
    );

    let fail_report = verify_apk(
        &apk,
        &VerifyApkOptions {
            zipalign_bin: Some(zipalign_ok),
            aapt2_bin: Some(aapt2_missing),
        },
    )?;
    let _ = std::fs::remove_dir_all(&dir);
    assert!(
        fail_report
            .errors
            .iter()
            .any(|e| e.contains("REQUEST_INSTALL_PACKAGES"))
    );
    Ok(())
}
