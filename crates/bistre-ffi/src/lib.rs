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
mod state;

/// Returns freed native heap pages back to the OS via Android Bionic Scudo `mallopt`,
/// glibc Linux `malloc_trim(0)`, or Win32 `HeapCompact` + `SetProcessWorkingSetSize`.
pub(crate) fn reclaim_allocator_memory() {
    #[cfg(windows)]
    {
        #[expect(
            unsafe_code,
            reason = "Standard kernel32 HeapCompact and SetProcessWorkingSetSize(-1, -1) release free heap and working-set pages to Windows."
        )]
        unsafe extern "system" {
            fn GetProcessHeap() -> *mut core::ffi::c_void;
            fn HeapCompact(hheap: *mut core::ffi::c_void, dwflags: u32) -> usize;
            fn GetCurrentProcess() -> *mut core::ffi::c_void;
            fn SetProcessWorkingSetSize(
                hprocess: *mut core::ffi::c_void,
                dwminimumworkingsetsize: usize,
                dwmaximumworkingsetsize: usize,
            ) -> i32;
        }
        #[expect(
            unsafe_code,
            reason = "GetProcessHeap/GetCurrentProcess return valid process handles and HeapCompact/SetProcessWorkingSetSize(-1, -1) are thread-safe trim calls."
        )]
        // SAFETY: `GetProcessHeap` and `GetCurrentProcess` return valid process-scoped Win32 handles;
        // `HeapCompact` and `SetProcessWorkingSetSize` with `(SIZE_T)-1` are thread-safe OS trim calls.
        unsafe {
            let heap = GetProcessHeap();
            if !heap.is_null() {
                let _compacted = HeapCompact(heap, 0);
            }
            let _trimmed = SetProcessWorkingSetSize(GetCurrentProcess(), usize::MAX, usize::MAX);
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
        bistre_core::register_android_jvm(vm_ptr)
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
        bistre_core::register_android_class_loader(env, class_loader)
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
        let Some(raw) = bistre_core::android_jstring_to_string(env, path) else {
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
    fn detects_mold_in_rustflags_and_target_linker() {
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
    fn selects_safe_discard_script_for_modern_lld_android_and_skips_legacy_lld10() {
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
