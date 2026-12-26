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

/// Releases non-essential SQLite page-cache memory (when `in-process-engine` is linked)
/// and returns freed native heap pages back to the OS via Android Bionic Scudo `mallopt`
/// or glibc Linux `malloc_trim(0)`. No-op on other platforms.
pub(crate) fn reclaim_allocator_memory() {
    #[cfg(feature = "in-process-engine")]
    {
        #[expect(
            unsafe_code,
            reason = "sqlite3_release_memory is a thread-safe SQLite C API linked via bundled rusqlite in in-process-engine builds."
        )]
        unsafe extern "C" {
            fn sqlite3_release_memory(bytes: core::ffi::c_int) -> core::ffi::c_int;
        }
        #[expect(
            unsafe_code,
            reason = "sqlite3_release_memory(i32::MAX) is a thread-safe SQLite C API that frees non-essential cached pages."
        )]
        // SAFETY: `sqlite3_release_memory` takes a signed byte count and is safe to call from any thread.
        unsafe {
            let _released = sqlite3_release_memory(core::ffi::c_int::MAX);
        }
    }
    #[cfg(target_os = "android")]
    {
        const M_DECAY_TIME: core::ffi::c_int = -100;
        const M_PURGE: core::ffi::c_int = -101;
        #[expect(
            unsafe_code,
            reason = "Standard Android Bionic libc mallopt(M_DECAY_TIME/M_PURGE) returns freed native heap pages to the OS."
        )]
        unsafe extern "C" {
            fn mallopt(param: core::ffi::c_int, value: core::ffi::c_int) -> core::ffi::c_int;
        }
        #[expect(
            unsafe_code,
            reason = "mallopt with documented Android Bionic M_DECAY_TIME and M_PURGE constants is thread-safe and returns 0/1 without side effects on unsupported APIs."
        )]
        // SAFETY: `mallopt` is a thread-safe Bionic libc function taking integer option codes.
        unsafe {
            let _decay_rc = mallopt(M_DECAY_TIME, 1);
            let _purge_rc = mallopt(M_PURGE, 0);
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

/// Initializes `rustls-platform-verifier` with the Android application context and class loader.
/// Must be called from `MainActivity` before the first HTTPS request on Android.
#[cfg(target_os = "android")]
#[expect(
    unsafe_code,
    reason = "JNI entrypoint exported for Android MainActivity to initialize rustls-platform-verifier."
)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_bistre_bistre_1app_MainActivity_nativeInitTlsVerifier<'caller>(
    mut unowned_env: jni::EnvUnowned<'caller>,
    _class: jni::objects::JClass<'caller>,
    context: jni::objects::JObject<'caller>,
) -> jni::sys::jboolean {
    if let Ok(ok) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        unowned_env
            .with_env(|env| -> jni::errors::Result<bool> {
                rustls_platform_verifier::android::init_with_env(env, context)?;
                Ok(true)
            })
            .resolve::<jni::errors::LogErrorAndDefault>()
    })) {
        ok
    } else {
        tracing::error!("panic caught at Android JNI TLS verifier boundary");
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
pub extern "system" fn Java_dev_bistre_bistre_1app_BistreAgentService_nativeFlushWalCheckpoint<
    'caller,
>(
    _unowned_env: jni::EnvUnowned<'caller>,
    _class: jni::objects::JClass<'caller>,
    timeout_ms: jni::sys::jlong,
) -> jni::sys::jboolean {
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
pub extern "system" fn Java_dev_bistre_bistre_1app_BistreAgentService_nativeCancelActiveRuns<
    'caller,
>(
    _unowned_env: jni::EnvUnowned<'caller>,
    _class: jni::objects::JClass<'caller>,
    timeout_ms: jni::sys::jlong,
) -> jni::sys::jint {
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
pub extern "system" fn Java_dev_bistre_bistre_1app_SafWorkspaceMirror_nativeIsForbiddenSecretPath<
    'caller,
>(
    mut unowned_env: jni::EnvUnowned<'caller>,
    _class: jni::objects::JClass<'caller>,
    path: jni::objects::JString<'caller>,
) -> jni::sys::jboolean {
    if let Ok(forbidden) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let allowed = unowned_env
            .with_env(|env| -> jni::errors::Result<bool> {
                let raw = path.try_to_string(env)?;
                Ok(!android_hooks::is_forbidden_secret_path_ffi(&raw))
            })
            .resolve::<jni::errors::LogErrorAndDefault>();
        !allowed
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
}
