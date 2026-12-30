//! Android 15+ 16 KiB ELF64 `PT_LOAD` alignment and congruence verification.

use std::fs::{self, File};
use std::path::{Path, PathBuf};

use crate::apk_zip;
use crate::io_util::{path_is_dir, path_is_file};

/// Minimum Android 15+ page alignment for every ELF `PT_LOAD` segment (16 KiB).
pub const REQUIRED_LOAD_ALIGNMENT: u64 = 0x4000;

/// Result of verifying one ELF64 shared object's `PT_LOAD` alignment and congruence.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ElfAlignmentResult {
    pub name: String,
    pub load_alignments: Vec<u64>,
    pub error: Option<String>,
}

impl ElfAlignmentResult {
    #[must_use]
    pub fn is_valid(&self) -> bool {
        self.error.is_none()
            && !self.load_alignments.is_empty()
            && self
                .load_alignments
                .iter()
                .all(|&a| a.is_power_of_two() && a >= REQUIRED_LOAD_ALIGNMENT)
    }

    #[must_use]
    pub fn describe(&self) -> String {
        if let Some(err) = &self.error {
            return format!("FAIL {}: {err}", self.name);
        }
        if self.load_alignments.is_empty() {
            return format!("FAIL {}: zero PT_LOAD segments", self.name);
        }
        let hex: Vec<String> = self
            .load_alignments
            .iter()
            .map(|a| format!("0x{a:x}"))
            .collect();
        let status = if self.is_valid() { "OK  " } else { "FAIL" };
        format!(
            "{status} {}: PT_LOAD p_align [{}]",
            self.name,
            hex.join(", ")
        )
    }
}

fn read_u16_le(bytes: &[u8], off: usize) -> Option<u16> {
    let slice = bytes.get(off..off.checked_add(2)?)?;
    match <[u8; 2]>::try_from(slice) {
        Ok(arr) => Some(u16::from_le_bytes(arr)),
        Err(_) => None,
    }
}

fn read_u32_le(bytes: &[u8], off: usize) -> Option<u32> {
    let slice = bytes.get(off..off.checked_add(4)?)?;
    match <[u8; 4]>::try_from(slice) {
        Ok(arr) => Some(u32::from_le_bytes(arr)),
        Err(_) => None,
    }
}

fn read_u64_le(bytes: &[u8], off: usize) -> Option<u64> {
    let slice = bytes.get(off..off.checked_add(8)?)?;
    match <[u8; 8]>::try_from(slice) {
        Ok(arr) => Some(u64::from_le_bytes(arr)),
        Err(_) => None,
    }
}

/// Parses a little-endian ELF64 image and verifies every `PT_LOAD` segment has:
/// - power-of-2 `p_align >= 0x4000` (16 KiB), and
/// - `p_offset % p_align == p_vaddr % p_align` plus `p_offset % 0x4000 == p_vaddr % 0x4000`.
#[must_use]
pub fn verify_elf_bytes(name: &str, bytes: &[u8]) -> ElfAlignmentResult {
    let fail = |msg: String, aligns: Vec<u64>| ElfAlignmentResult {
        name: name.to_owned(),
        load_alignments: aligns,
        error: Some(msg),
    };
    if bytes.get(..4) != Some(&[0x7f, b'E', b'L', b'F']) || bytes.len() < 64 {
        return fail("not an ELF file".into(), Vec::new());
    }
    if bytes.get(4) != Some(&2) {
        return fail("not ELF64 (EI_CLASS)".into(), Vec::new());
    }
    if bytes.get(5) != Some(&1) {
        return fail("not little-endian".into(), Vec::new());
    }
    let (Some(phoff_u64), Some(phentsize_u16), Some(phnum_u16)) = (
        read_u64_le(bytes, 0x20),
        read_u16_le(bytes, 0x36),
        read_u16_le(bytes, 0x38),
    ) else {
        return fail("truncated ELF header".into(), Vec::new());
    };
    let phentsize = usize::from(phentsize_u16);
    if phentsize < 0x38 {
        return fail("invalid e_phentsize".into(), Vec::new());
    }
    let Ok(phoff) = usize::try_from(phoff_u64) else {
        return fail("invalid e_phoff".into(), Vec::new());
    };
    if phoff > bytes.len() {
        return fail("invalid e_phoff".into(), Vec::new());
    }

    let mut aligns = Vec::new();
    for i in 0..usize::from(phnum_u16) {
        let Some(off) = i.checked_mul(phentsize).and_then(|d| phoff.checked_add(d)) else {
            return fail("truncated program headers".into(), aligns);
        };
        if off.checked_add(0x38).is_none_or(|end| end > bytes.len()) {
            return fail("truncated program headers".into(), aligns);
        }
        if read_u32_le(bytes, off) == Some(1) {
            let (Some(p_offset), Some(p_vaddr), Some(p_align)) = (
                read_u64_le(bytes, off + 0x08),
                read_u64_le(bytes, off + 0x10),
                read_u64_le(bytes, off + 0x30),
            ) else {
                return fail("truncated program headers".into(), aligns);
            };
            aligns.push(p_align);
            if !p_align.is_power_of_two() {
                return fail(
                    format!("PT_LOAD #{i} has non-power-of-2 p_align 0x{p_align:x}"),
                    aligns,
                );
            }
            if p_align < REQUIRED_LOAD_ALIGNMENT {
                return fail(
                    format!("PT_LOAD #{i} p_align 0x{p_align:x} < 0x4000"),
                    aligns,
                );
            }
            if (p_offset % p_align) != (p_vaddr % p_align)
                || (p_offset % REQUIRED_LOAD_ALIGNMENT) != (p_vaddr % REQUIRED_LOAD_ALIGNMENT)
            {
                return fail(
                    format!(
                        "PT_LOAD #{i} p_offset (0x{p_offset:x}) and p_vaddr (0x{p_vaddr:x}) are not congruent mod 0x{p_align:x}"
                    ),
                    aligns,
                );
            }
        }
    }
    ElfAlignmentResult {
        name: name.to_owned(),
        load_alignments: aligns,
        error: None,
    }
}

fn collect_so_files(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path_is_dir(&path) {
            collect_so_files(&path, out);
        } else if path
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("so"))
        {
            out.push(path);
        }
    }
}

/// Verifies a `.so`, a directory of `.so` files, or every `lib/arm64-v8a/*.so` inside an APK/ZIP.
#[must_use]
pub fn verify_elf_path(path: &Path) -> Vec<ElfAlignmentResult> {
    let display = path.display().to_string();
    if path_is_dir(path) {
        let mut files = Vec::new();
        collect_so_files(path, &mut files);
        files.sort();
        return files
            .into_iter()
            .map(|f| {
                let name = f.display().to_string();
                match fs::read(&f) {
                    Ok(bytes) => verify_elf_bytes(&name, &bytes),
                    Err(err) => ElfAlignmentResult {
                        name,
                        load_alignments: Vec::new(),
                        error: Some(format!("read failed: {err}")),
                    },
                }
            })
            .collect();
    }
    if !path_is_file(path) {
        return vec![ElfAlignmentResult {
            name: display,
            load_alignments: Vec::new(),
            error: Some("path not found".into()),
        }];
    }
    if path
        .extension()
        .is_some_and(|e| e.eq_ignore_ascii_case("apk") || e.eq_ignore_ascii_case("zip"))
    {
        return verify_apk_archive(path, &display);
    }
    match fs::read(path) {
        Ok(bytes) => vec![verify_elf_bytes(&display, &bytes)],
        Err(err) => vec![ElfAlignmentResult {
            name: display,
            load_alignments: Vec::new(),
            error: Some(format!("read failed: {err}")),
        }],
    }
}

pub(crate) fn verify_apk_elf_entries(
    file: &mut File,
    file_len: u64,
    entries: &[apk_zip::ZipEntry],
) -> Vec<ElfAlignmentResult> {
    let mut results = Vec::new();
    for entry in entries {
        if !entry.name.starts_with("lib/arm64-v8a/")
            || !Path::new(&entry.name)
                .extension()
                .is_some_and(|ext| ext.eq_ignore_ascii_case("so"))
        {
            continue;
        }
        match apk_zip::read_entry(file, file_len, entry) {
            Ok(buf) => results.push(verify_elf_bytes(&entry.name, &buf)),
            Err(err) => results.push(ElfAlignmentResult {
                name: entry.name.clone(),
                load_alignments: Vec::new(),
                error: Some(format!("failed to decompress entry: {err}")),
            }),
        }
    }
    results
}

fn verify_apk_archive(path: &Path, display: &str) -> Vec<ElfAlignmentResult> {
    let mut file = match File::open(path) {
        Ok(f) => f,
        Err(err) => {
            return vec![ElfAlignmentResult {
                name: display.to_owned(),
                load_alignments: Vec::new(),
                error: Some(format!("failed to open APK/ZIP: {err}")),
            }];
        }
    };
    let (file_len, entries) = match apk_zip::read_entries(&mut file) {
        Ok(parsed) => parsed,
        Err(err) => {
            return vec![ElfAlignmentResult {
                name: display.to_owned(),
                load_alignments: Vec::new(),
                error: Some(format!("invalid APK/ZIP: {err}")),
            }];
        }
    };
    let mut results = verify_apk_elf_entries(&mut file, file_len, &entries);
    if results.is_empty() {
        results.push(ElfAlignmentResult {
            name: display.to_owned(),
            load_alignments: Vec::new(),
            error: Some("no lib/arm64-v8a/*.so".into()),
        });
    }
    results
}
