//! Thin direct C-ABI FFI layer for `dart:ffi` (ADR-0002, ADR-0003).
//!
//! Strictly limited to DTO mapping, runtime bootstrap, and 16ms delta-coalescing event forwarding.
//! ZERO business logic, prompt assembly, SQL queries, or retry loops belong here.

#[cfg(all(
    not(any(windows, target_os = "linux")),
    not(feature = "in-process-engine")
))]
compile_error!(
    "bistre-ffi requires `--features in-process-engine` on non-desktop targets (Android/mobile)"
);

#[cfg(feature = "in-process-engine")]
pub mod android_hooks;
pub mod api;
pub mod c_abi;
#[cfg(any(target_os = "android", test))]
mod elf_reclaim;
mod state;

/// Returns freed native heap pages back to the OS via Android Bionic Scudo `mallopt`,
/// glibc Linux `malloc_trim(0)`, or Win32 `HeapCompact`.
pub(crate) fn reclaim_allocator_memory() {
    #[cfg(windows)]
    {
        #[expect(
            unsafe_code,
            reason = "Standard kernel32 HeapCompact releases free heap blocks back to Windows without evicting active working-set pages."
        )]
        unsafe extern "system" {
            fn GetProcessHeap() -> *mut core::ffi::c_void;
            fn HeapCompact(hheap: *mut core::ffi::c_void, dwflags: u32) -> usize;
        }
        #[expect(
            unsafe_code,
            reason = "GetProcessHeap returns a valid process heap handle and HeapCompact is a thread-safe trim call."
        )]
        // SAFETY: `GetProcessHeap` returns a valid process-scoped Win32 handle;
        // `HeapCompact` is a thread-safe OS heap compaction call.
        unsafe {
            let heap = GetProcessHeap();
            if !heap.is_null() {
                let _compacted = HeapCompact(heap, 0);
            }
        }
    }
    #[cfg(target_os = "android")]
    {
        const M_DECAY_TIME: core::ffi::c_int = -100;
        const M_PURGE: core::ffi::c_int = -101;
        const M_PURGE_ALL: core::ffi::c_int = -104;
        #[expect(
            unsafe_code,
            reason = "Standard Android Bionic libc mallopt(M_DECAY_TIME/M_PURGE/M_PURGE_ALL) returns freed native heap pages to the OS."
        )]
        unsafe extern "C" {
            fn mallopt(param: core::ffi::c_int, value: core::ffi::c_int) -> core::ffi::c_int;
        }
        advise_readonly_elf_segments();
        #[expect(
            unsafe_code,
            reason = "mallopt with documented Android Bionic M_DECAY_TIME, M_PURGE, and M_PURGE_ALL constants is thread-safe and returns 0/1 without side effects on unsupported APIs."
        )]
        // SAFETY: `mallopt` is a thread-safe Bionic libc function taking integer option codes.
        unsafe {
            let _decay_rc = mallopt(M_DECAY_TIME, 1);
            let _purge_rc = mallopt(M_PURGE, 0);
            let _purge_all_rc = mallopt(M_PURGE_ALL, 0);
        }
    }
    #[cfg(all(target_os = "linux", target_env = "gnu"))]
    {
        #[expect(
            unsafe_code,
            reason = "Standard glibc malloc_trim(0) returns freed native heap pages back to Linux."
        )]
        unsafe extern "C" {
            fn malloc_trim(pad: usize) -> core::ffi::c_int;
        }
        #[expect(
            unsafe_code,
            reason = "malloc_trim(0) is a thread-safe glibc function that releases free heap pages to the OS."
        )]
        // SAFETY: `malloc_trim(0)` takes a byte padding count and is safe to call from any thread.
        unsafe {
            let _trimmed = malloc_trim(0);
        }
    }
}

/// Advises the Android kernel to drop clean file-backed read-only pages belonging to
/// `libbistre_ffi.so` and `libapp.so` so idle `.apk mmap` PSS shrinks without mutating state.
#[cfg(target_os = "android")]
fn advise_readonly_elf_segments() {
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
    let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if info.is_null() || data.is_null() {
            return;
        }
        // SAFETY: `data` points to `page_size_arg: usize` on the caller stack for the call duration.
        let page_size = unsafe { *data.cast::<usize>() };
        // SAFETY: `info` is a non-null pointer supplied by Bionic `dl_iterate_phdr`.
        let info_ref = unsafe { &*info };
        if info_ref.dlpi_name.is_null() || info_ref.dlpi_phdr.is_null() || info_ref.dlpi_phnum == 0
        {
            return;
        }
        // SAFETY: `dlpi_name` is a NUL-terminated C string owned by the dynamic linker for this call.
        let Ok(name) = unsafe { core::ffi::CStr::from_ptr(info_ref.dlpi_name) }.to_str() else {
            return;
        };
        if !elf_reclaim::is_target_library_name(name) {
            return;
        }

        // SAFETY: `dlpi_phdr` points to `dlpi_phnum` contiguous `ElfW(Phdr)` entries for this object.
        let phdrs = unsafe {
            core::slice::from_raw_parts(info_ref.dlpi_phdr, usize::from(info_ref.dlpi_phnum))
        };
        let Ok(base) = usize::try_from(info_ref.dlpi_addr) else {
            return;
        };

        for phdr in phdrs {
            if !elf_reclaim::is_clean_readonly_load_segment(phdr.p_type, phdr.p_flags) {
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
            let Some((addr, len)) =
                elf_reclaim::interior_page_aligned_range(seg_start, file_backed_len, page_size)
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
    }));
    if outcome.is_err() {
        tracing::error!("panic caught inside Android ELF madvise dl_iterate_phdr callback");
    }
    0
}

/// Registers only the Android `JavaVM` when `libbistre_ffi.so` is loaded; `AndroidHttpBridge`
/// is resolved lazily inside `bistre-core` on the first HTTP request.
///
/// # Safety
/// Must only be invoked by the Android ART runtime during `System.loadLibrary` with a valid `vm_ptr`.
#[cfg(all(target_os = "android", feature = "in-process-engine"))]
#[expect(
    unsafe_code,
    reason = "JNI_OnLoad entrypoint required by Android JVM to capture JavaVM for lazy HTTP bridge lookup."
)]
#[unsafe(no_mangle)]
pub unsafe extern "system" fn JNI_OnLoad(
    vm_ptr: *mut jni_sys::JavaVM,
    _reserved: *mut core::ffi::c_void,
) -> jni_sys::jint {
    let ok = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        bistre_platform::http_clients::register_android_jvm(vm_ptr)
    }));
    if let Ok(true) = ok {
        jni_sys::JNI_VERSION_1_6
    } else {
        tracing::error!("failed to capture Android JavaVM in JNI_OnLoad");
        jni_sys::JNI_ERR
    }
}

/// Registers the Android application `ClassLoader` so Rust worker threads can lazily resolve
/// `AndroidHttpBridge` on the first HTTP request.
#[cfg(all(target_os = "android", feature = "in-process-engine"))]
#[expect(
    unsafe_code,
    reason = "JNI entrypoint exported for Android MainActivity lazy ClassLoader registration."
)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_bistre_bistre_1app_MainActivity_nativeRegisterClassLoader(
    env: *mut jni_sys::JNIEnv,
    _class: jni_sys::jclass,
    class_loader: jni_sys::jobject,
) -> jni_sys::jboolean {
    if let Ok(registered) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        bistre_platform::http_clients::register_android_class_loader(env, class_loader)
    })) {
        registered
    } else {
        tracing::error!("panic caught at Android JNI ClassLoader registration boundary");
        false
    }
}

/// Flushes active runs to `sleep_paused` and checkpoints the SQLite WAL within `timeout_ms` when
/// Android invokes `BistreAgentService.onTimeout`, bypassing Flutter's async `MethodChannel`.
#[cfg(all(target_os = "android", feature = "in-process-engine"))]
#[expect(
    unsafe_code,
    reason = "JNI entrypoint exported for Android BistreAgentService onTimeout WAL flush."
)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_bistre_bistre_1app_BistreAgentService_nativeFlushWalCheckpoint(
    _env: *mut jni_sys::JNIEnv,
    _class: jni_sys::jclass,
    timeout_ms: jni_sys::jlong,
) -> jni_sys::jboolean {
    if let Ok(flushed) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let bounded = u64::try_from(timeout_ms).unwrap_or(0);
        android_hooks::flush_wal_checkpoint_bounded(bounded)
    })) {
        flushed
    } else {
        tracing::error!("panic caught at Android JNI WAL checkpoint flush boundary");
        false
    }
}

/// Cancels all active in-process runs directly from `BistreAgentService` when the user taps Stop
/// on the foreground notification, returning the number of runs signalled.
#[cfg(all(target_os = "android", feature = "in-process-engine"))]
#[expect(
    unsafe_code,
    reason = "JNI entrypoint exported for Android BistreAgentService Stop action cancellation."
)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_bistre_bistre_1app_BistreAgentService_nativeCancelActiveRuns(
    _env: *mut jni_sys::JNIEnv,
    _class: jni_sys::jclass,
    timeout_ms: jni_sys::jlong,
) -> jni_sys::jint {
    if let Ok(cancelled) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let bounded = u64::try_from(timeout_ms).unwrap_or(0);
        let count = android_hooks::cancel_active_runs_bounded(bounded);
        i32::try_from(count).unwrap_or(i32::MAX)
    })) {
        cancelled
    } else {
        tracing::error!("panic caught at Android JNI active-run cancel boundary");
        0
    }
}

/// Shares `bistre-core`'s canonical secret-path and traversal filter with Android SAF mirroring
/// and Termux workspace staging; fails closed (`true`) on decode or panic errors.
#[cfg(all(target_os = "android", feature = "in-process-engine"))]
#[expect(
    unsafe_code,
    reason = "JNI entrypoint exported for Android SafWorkspaceMirror secret-path filtering."
)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_bistre_bistre_1app_SafWorkspaceMirror_nativeIsForbiddenSecretPath(
    env: *mut jni_sys::JNIEnv,
    _class: jni_sys::jclass,
    path: jni_sys::jstring,
) -> jni_sys::jboolean {
    if let Ok(forbidden) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let Some(raw) = bistre_platform::http_clients::android_jstring_to_string(env, path) else {
            return true;
        };
        android_hooks::is_forbidden_secret_path_ffi(&raw)
    })) {
        forbidden
    } else {
        tracing::error!("panic caught at Android JNI secret-path boundary; failing closed");
        true
    }
}

#[cfg(test)]
#[path = "../build_linker.rs"]
mod build_linker;

#[cfg(test)]
mod build_linker_tests {
    use super::build_linker;

    #[test]
    fn detects_mold_in_encoded_rustflags() {
        assert!(build_linker::uses_mold_linker(
            Some("--remap-path-prefix=/work=/bistre\x1f-C\x1flink-arg=-fuse-ld=mold"),
            None,
            None,
        ));
        assert!(build_linker::uses_mold_linker(
            Some("-Clink-arg=-fuse-ld=/usr/bin/mold"),
            None,
            None,
        ));
        assert!(build_linker::uses_mold_linker(
            Some("-C\x1flinker=/usr/local/bin/ld.mold"),
            None,
            None,
        ));
        assert!(!build_linker::uses_mold_linker(
            Some("--remap-path-prefix=/home/mold/repo=/bistre\x1f-C\x1flink-arg=-fuse-ld=lld"),
            None,
            None,
        ));
        assert!(!build_linker::uses_mold_linker(None, None, None));
    }

    #[test]
    fn detects_mold_in_rustflags_target_linker() {
        assert_eq!(
            build_linker::target_linker_env_var("x86_64-unknown-linux-gnu"),
            "CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER"
        );
        assert!(build_linker::uses_mold_linker(
            None,
            Some("-C link-arg=-fuse-ld=mold -C force-unwind-tables=no"),
            None,
        ));
        assert!(!build_linker::uses_mold_linker(
            None,
            Some("-C link-arg=-fuse-ld=lld"),
            Some("clang"),
        ));
        assert!(build_linker::uses_mold_linker(
            None,
            None,
            Some("/usr/bin/mold"),
        ));
    }

    #[test]
    fn selects_safe_discard_script_modern_lld_android_skips_legacy() {
        assert_eq!(
            build_linker::parse_lld_major_version("LLD 10.0.0 (compatible with GNU linkers)"),
            Some(10),
        );
        assert_eq!(
            build_linker::parse_lld_major_version(
                "Ubuntu LLD 18.1.3 (compatible with GNU linkers)"
            ),
            Some(18),
        );
        assert_eq!(
            build_linker::detect_linker_kind_with_probe(
                Some("--remap-path-prefix=/work=/bistre\x1f-C\x1flink-arg=-fuse-ld=lld"),
                None,
                Some("clang"),
                false,
                |_| Some(10),
            ),
            build_linker::LinkerKind::LldLegacy,
        );
        assert_eq!(
            build_linker::detect_linker_kind_with_probe(
                Some("--remap-path-prefix=/work=/bistre\x1f-C\x1flink-arg=-fuse-ld=lld"),
                None,
                Some("clang"),
                false,
                |_| Some(18),
            ),
            build_linker::LinkerKind::Lld,
        );
        assert_eq!(
            build_linker::detect_linker_kind(
                None,
                Some("-C link-arg=-fuse-ld=lld-10"),
                None,
                false,
            ),
            build_linker::LinkerKind::LldLegacy,
        );
        assert_eq!(
            build_linker::detect_linker_kind(None, None, Some("/usr/bin/ld.lld-18"), false,),
            build_linker::LinkerKind::Lld,
        );
        assert_eq!(
            build_linker::detect_linker_kind(None, None, None, true),
            build_linker::LinkerKind::Lld,
        );
        assert_eq!(
            build_linker::detect_linker_kind(None, None, Some("clang"), false),
            build_linker::LinkerKind::Other,
        );

        let lld_script = build_linker::discard_eh_frame_script(build_linker::LinkerKind::Lld);
        assert!(lld_script.is_some_and(|s| s.contains("/DISCARD/") && s.contains("*(.eh_frame)")));
        assert!(lld_script.is_some_and(|s| s.contains("INSERT AFTER .text;")));

        let gnu_script = build_linker::discard_eh_frame_script(build_linker::LinkerKind::Other);
        assert!(gnu_script.is_some_and(|s| s.contains("INSERT AFTER .text;")));

        assert_eq!(
            build_linker::discard_eh_frame_script(build_linker::LinkerKind::LldLegacy),
            None,
        );
        assert_eq!(
            build_linker::discard_eh_frame_script(build_linker::LinkerKind::Mold),
            None,
        );
    }
}
