//! Bounded Tokio runtime configuration for `bistre-ffi`.
//!
//! Sizes the embedded Tokio runtime to 1 worker / 2 blocking threads on IPC-only
//! desktop builds (and 2 workers / 4 blocking on Android) to minimize idle threads
//! and resident memory with no throughput loss.

use std::sync::LazyLock;
use std::time::Duration;

/// Returns `(worker_threads, max_blocking_threads)` for the embedded Tokio runtime.
const fn runtime_thread_limits(is_android: bool, in_process_engine: bool) -> (usize, usize) {
    if is_android {
        (2, 4)
    } else if in_process_engine {
        (4, 16)
    } else {
        (1, 2)
    }
}

/// Idle keep-alive before Tokio reclaims unused blocking-pool threads.
const fn runtime_blocking_keep_alive(is_android: bool, in_process_engine: bool) -> Duration {
    if is_android || !in_process_engine {
        Duration::from_secs(2)
    } else {
        Duration::from_secs(10)
    }
}

/// Optional worker/blocking thread stack cap tuned per target:
/// - Android: 1 MiB (matching Bionic default instead of Rust's 2 MiB default).
/// - IPC-only desktop: 512 KiB (framing + JSON only, no in-process SQLite).
const fn runtime_thread_stack_size(is_android: bool, in_process_engine: bool) -> Option<usize> {
    if is_android {
        Some(1024 * 1024)
    } else if !in_process_engine {
        Some(512 * 1024)
    } else {
        None
    }
}

const RUNTIME_LIMITS: (usize, usize) = runtime_thread_limits(
    cfg!(target_os = "android"),
    cfg!(feature = "in-process-engine"),
);
const TOKIO_WORKERS: usize = RUNTIME_LIMITS.0;
const MAX_BLOCKING_THREADS: usize = RUNTIME_LIMITS.1;
const BLOCKING_KEEP_ALIVE: Duration = runtime_blocking_keep_alive(
    cfg!(target_os = "android"),
    cfg!(feature = "in-process-engine"),
);
const THREAD_STACK_SIZE: Option<usize> = runtime_thread_stack_size(
    cfg!(target_os = "android"),
    cfg!(feature = "in-process-engine"),
);

fn build_tokio_runtime() -> Result<tokio::runtime::Runtime, std::io::Error> {
    let mut builder = tokio::runtime::Builder::new_multi_thread();
    builder
        .worker_threads(TOKIO_WORKERS)
        .max_blocking_threads(MAX_BLOCKING_THREADS)
        .thread_keep_alive(BLOCKING_KEEP_ALIVE)
        .thread_name("bistre-rt")
        .enable_all();
    if let Some(stack_bytes) = THREAD_STACK_SIZE {
        builder.thread_stack_size(stack_bytes);
    }
    builder.build()
}

/// Shared bounded Tokio runtime backing all async C-ABI calls from Dart.
pub(crate) static TOKIO_RUNTIME: LazyLock<Result<tokio::runtime::Runtime, String>> =
    LazyLock::new(|| build_tokio_runtime().map_err(|err| err.to_string()));

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use super::*;

    #[test]
    fn runtime_thread_limits_match_target_matrix() {
        assert_eq!(runtime_thread_limits(false, false), (1, 2));
        assert_eq!(runtime_thread_limits(false, true), (4, 16));
        assert_eq!(runtime_thread_limits(true, true), (2, 4));
        assert_eq!(
            runtime_blocking_keep_alive(false, false),
            Duration::from_secs(2)
        );
        assert_eq!(
            runtime_blocking_keep_alive(true, true),
            Duration::from_secs(2)
        );
        assert_eq!(
            runtime_blocking_keep_alive(false, true),
            Duration::from_secs(10)
        );
        assert_eq!(runtime_thread_stack_size(false, false), Some(512 * 1024));
        assert_eq!(runtime_thread_stack_size(true, true), Some(1024 * 1024));
        assert_eq!(runtime_thread_stack_size(false, true), None);
    }
}
