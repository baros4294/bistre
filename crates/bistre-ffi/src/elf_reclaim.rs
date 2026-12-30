//! Android ELF read-only segment page advisor (`dl_iterate_phdr` + `madvise(MADV_DONTNEED)`).
//!
//! Pure segment-filtering and interior page-alignment helpers are compiled on host tests as well
//! as Android; the `unsafe` FFI shell is isolated to `#[cfg(target_os = "android")]`.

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

/// Advises the Android kernel to drop clean file-backed read-only pages belonging to
/// `libbistre_ffi.so` and `libapp.so` so idle `.apk mmap` PSS shrinks without mutating state.
#[cfg(target_os = "android")]
pub(crate) fn advise_readonly_elf_segments() {
    #[expect(
        unsafe_code,
        reason = "POSIX sysconf(_SC_PAGESIZE) is a thread-safe libc query returning the host page size."
    )]
    // SAFETY: `sysconf(_SC_PAGESIZE)` takes a constant selector and has no pointer preconditions.
    let raw_page_size = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
    let Ok(page_size) = usize::try_from(raw_page_size) else {
        return;
    };
    if page_size == 0 || !page_size.is_power_of_two() {
        return;
    }

    let mut page_size_arg = page_size;
    let data_ptr = (&raw mut page_size_arg).cast::<libc::c_void>();
    #[expect(
        unsafe_code,
        reason = "Bionic dl_iterate_phdr enumerates loaded ELF shared objects with a C callback."
    )]
    // SAFETY: `advise_phdr_callback` only reads `dl_phdr_info` fields provided by Bionic and
    // dereferences `data_ptr`, which points to the live stack-local `page_size_arg` for the
    // duration of `dl_iterate_phdr`.
    unsafe {
        let _rc = libc::dl_iterate_phdr(Some(advise_phdr_callback), data_ptr);
    }
}

#[cfg(target_os = "android")]
#[expect(
    unsafe_code,
    reason = "dl_iterate_phdr C callback reads Bionic dl_phdr_info and calls madvise(MADV_DONTNEED) on interior read-only ELF spans."
)]
unsafe extern "C" fn advise_phdr_callback(
    info: *mut libc::dl_phdr_info,
    _size: libc::size_t,
    data: *mut libc::c_void,
) -> libc::c_int {
    if info.is_null() || data.is_null() {
        return 0;
    }
    // SAFETY: `data` points to `page_size_arg: usize` on the caller stack for the call duration.
    let page_size = unsafe { *data.cast::<usize>() };
    // SAFETY: `info` is a non-null pointer supplied by Bionic `dl_iterate_phdr`.
    let info_ref = unsafe { &*info };
    if info_ref.dlpi_name.is_null() || info_ref.dlpi_phdr.is_null() || info_ref.dlpi_phnum == 0 {
        return 0;
    }
    // SAFETY: `dlpi_name` is a NUL-terminated C string owned by the dynamic linker for this call.
    let Ok(name) = unsafe { core::ffi::CStr::from_ptr(info_ref.dlpi_name) }.to_str() else {
        return 0;
    };
    if !is_target_library_name(name) {
        return 0;
    }

    // SAFETY: `dlpi_phdr` points to `dlpi_phnum` contiguous `ElfW(Phdr)` entries for this object.
    let phdrs = unsafe {
        core::slice::from_raw_parts(info_ref.dlpi_phdr, usize::from(info_ref.dlpi_phnum))
    };
    let Ok(base) = usize::try_from(info_ref.dlpi_addr) else {
        return 0;
    };

    for phdr in phdrs {
        if !is_clean_readonly_load_segment(phdr.p_type, phdr.p_flags) {
            continue;
        }
        let Ok(vaddr) = usize::try_from(phdr.p_vaddr) else {
            continue;
        };
        let Ok(file_backed_len) = usize::try_from(phdr.p_filesz.min(phdr.p_memsz)) else {
            continue;
        };
        let Some(seg_start) = base.checked_add(vaddr) else {
            continue;
        };
        let Some((addr, len)) = interior_page_aligned_range(seg_start, file_backed_len, page_size)
        else {
            continue;
        };
        let ptr = core::ptr::with_exposed_provenance_mut::<libc::c_void>(addr);
        // SAFETY: `(ptr, len)` is strictly interior and page-aligned within a clean, file-backed,
        // read-only (`PF_R` without `PF_W`) `PT_LOAD` segment of `libbistre_ffi.so` or `libapp.so`.
        // `MADV_DONTNEED` on clean file-backed mappings only drops resident page-cache mappings
        // and faults pages back transparently on next access.
        unsafe {
            let _madvise_rc = libc::madvise(ptr, len, libc::MADV_DONTNEED);
        }
    }
    0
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
