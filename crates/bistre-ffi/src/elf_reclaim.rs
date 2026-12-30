//! Pure Android ELF read-only segment filtering and interior page-alignment helpers.
//!
//! Used by the audited `dl_iterate_phdr` + `madvise(MADV_DONTNEED)` shell in `lib.rs` on Android
//! and unit-tested on host builds.

const ELF_PT_LOAD: u32 = 1;
const ELF_PF_W: u32 = 2;
const ELF_PF_R: u32 = 4;

/// Returns `true` when `path` refers to `libbistre_ffi.so` or `libapp.so`,
/// including uncompressed APK-backed paths (`base.apk!/lib/<abi>/libapp.so`).
pub(crate) fn is_target_library_name(path: &str) -> bool {
    path.rsplit(['/', '!'])
        .next()
        .is_some_and(|name| matches!(name, "libbistre_ffi.so" | "libapp.so"))
}

/// Returns `true` only for clean read-only `PT_LOAD` segments (`PF_R` set, `PF_W` clear).
pub(crate) const fn is_clean_readonly_load_segment(p_type: u32, p_flags: u32) -> bool {
    p_type == ELF_PT_LOAD && (p_flags & ELF_PF_R) != 0 && (p_flags & ELF_PF_W) == 0
}

/// Computes the strictly interior page-aligned `(start, len)` span inside `[start, start + len)`.
///
/// Partial leading and trailing pages are excluded so adjacent writable or unrelated segments
/// sharing a page boundary are never advised. Returns `None` when `page_size` is invalid,
/// arithmetic overflows, or no full page lies strictly inside the segment.
pub(crate) const fn interior_page_aligned_range(
    start: usize,
    len: usize,
    page_size: usize,
) -> Option<(usize, usize)> {
    if page_size == 0 || !page_size.is_power_of_two() || len == 0 {
        return None;
    }
    let Some(end) = start.checked_add(len) else {
        return None;
    };
    let mask = page_size - 1;
    let Some(rounded_start) = start.checked_add(mask) else {
        return None;
    };
    let aligned_start = rounded_start & !mask;
    let aligned_end = end & !mask;
    if aligned_end <= aligned_start {
        return None;
    }
    Some((aligned_start, aligned_end - aligned_start))
}

#[cfg(test)]
mod tests {
    use super::{
        ELF_PF_R, ELF_PF_W, ELF_PT_LOAD, interior_page_aligned_range,
        is_clean_readonly_load_segment, is_target_library_name,
    };

    const ELF_PF_X: u32 = 1;
    const ELF_PT_DYNAMIC: u32 = 2;
    const ELF_PT_GNU_RELRO: u32 = 0x6474_e552;

    #[test]
    fn filters_only_clean_readonly_pt_load_segments() {
        assert!(is_clean_readonly_load_segment(ELF_PT_LOAD, ELF_PF_R));
        assert!(is_clean_readonly_load_segment(
            ELF_PT_LOAD,
            ELF_PF_R | ELF_PF_X
        ));
        assert!(!is_clean_readonly_load_segment(
            ELF_PT_LOAD,
            ELF_PF_R | ELF_PF_W
        ));
        assert!(!is_clean_readonly_load_segment(
            ELF_PT_LOAD,
            ELF_PF_R | ELF_PF_W | ELF_PF_X
        ));
        assert!(!is_clean_readonly_load_segment(ELF_PT_LOAD, ELF_PF_W));
        assert!(!is_clean_readonly_load_segment(ELF_PT_LOAD, ELF_PF_X));
        assert!(!is_clean_readonly_load_segment(ELF_PT_DYNAMIC, ELF_PF_R));
        assert!(!is_clean_readonly_load_segment(ELF_PT_GNU_RELRO, ELF_PF_R));
    }

    #[test]
    fn matches_target_libraries_across_filesystem_and_apk_paths() {
        assert!(is_target_library_name("libbistre_ffi.so"));
        assert!(is_target_library_name("libapp.so"));
        assert!(is_target_library_name(
            "/data/app/~~abc/dev.bistre.bistre_app-1/lib/x86_64/libbistre_ffi.so"
        ));
        assert!(is_target_library_name(
            "/data/app/~~abc/dev.bistre.bistre_app-1/base.apk!/lib/x86_64/libbistre_ffi.so"
        ));
        assert!(is_target_library_name(
            "/data/app/~~abc/dev.bistre.bistre_app-1/base.apk!/lib/arm64-v8a/libapp.so"
        ));
        assert!(is_target_library_name("base.apk!libapp.so"));

        assert!(!is_target_library_name(""));
        assert!(!is_target_library_name("/system/lib64/libc.so"));
        assert!(!is_target_library_name(
            "/data/app/~~abc/dev.bistre.bistre_app-1/base.apk!/lib/x86_64/libflutter.so"
        ));
        assert!(!is_target_library_name("mylibapp.so"));
        assert!(!is_target_library_name("libapp.so.bak"));
        assert!(!is_target_library_name("libbistre_ffi_extra.so"));
    }

    #[test]
    fn aligns_interior_ranges_for_4kib_and_16kib_pages() {
        // 4 KiB exact alignment.
        assert_eq!(
            interior_page_aligned_range(0x10_000, 0x3_000, 4096),
            Some((0x10_000, 0x3_000))
        );
        // 4 KiB unaligned start and end exclude both boundary pages.
        assert_eq!(
            interior_page_aligned_range(0x10_100, 0x2_e00, 4096),
            Some((0x11_000, 0x1_000))
        );
        // 4 KiB segment with no full interior page returns None.
        assert_eq!(interior_page_aligned_range(0x10_100, 0x1_000, 4096), None);

        // 16 KiB exact alignment.
        assert_eq!(
            interior_page_aligned_range(0x40_000, 0xc_000, 16384),
            Some((0x40_000, 0xc_000))
        );
        // 16 KiB unaligned start and end exclude both boundary pages.
        assert_eq!(
            interior_page_aligned_range(0x40_100, 0x8_000, 16384),
            Some((0x44_000, 0x4_000))
        );
        // 16 KiB segment smaller than one interior page returns None.
        assert_eq!(interior_page_aligned_range(0x40_100, 0x4_000, 16384), None);

        // Invalid page sizes, empty lengths, and overflow fail closed to None.
        assert_eq!(interior_page_aligned_range(0x10_000, 0, 4096), None);
        assert_eq!(interior_page_aligned_range(0x10_000, 0x4_000, 0), None);
        assert_eq!(interior_page_aligned_range(0x10_000, 0x4_000, 3000), None);
        assert_eq!(interior_page_aligned_range(usize::MAX - 16, 64, 4096), None);
    }
}
