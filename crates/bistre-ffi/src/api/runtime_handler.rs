//! Bounded Tokio runtime and FRB handler configuration (`Spec 11`).
//!
//! FRB's default `SimpleAsyncRuntime` calls `tokio::runtime::Runtime::new()`, which spawns one
//! worker thread per logical CPU core, and `SimpleThreadPool::default()` spawns another
//! `num_cpus` permanently idle OS threads for `wrap_normal` bindings even though every generated
//! binding in `frb_generated.rs` uses `wrap_sync` or `wrap_async`. Using an on-demand
//! `BaseThreadPool` eliminates idle FFI pool threads on every platform, while sizing the Tokio
//! runtime to 1 worker / 2 blocking threads on IPC-only desktop builds (and 2 workers / 4
//! blocking on Android) minimizes idle threads and resident memory with no throughput loss.

use std::panic::AssertUnwindSafe;
use std::sync::LazyLock;
use std::time::Duration;

use flutter_rust_bridge::DefaultHandler;
use flutter_rust_bridge::for_generated::BaseThreadPool;
use flutter_rust_bridge::handler::{NoOpErrorListener, SimpleExecutor};
use flutter_rust_bridge::rust_async::SimpleAsyncRuntime;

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
/// Android and IPC-only desktop builds use 2 s so boot/hydration blocking threads
/// exit before idle memory settles.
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
/// Worker threads for the embedded Tokio runtime.
const TOKIO_WORKERS: usize = RUNTIME_LIMITS.0;
/// Maximum blocking-pool threads for `off_worker` file and backup work.
const MAX_BLOCKING_THREADS: usize = RUNTIME_LIMITS.1;
/// Idle timeout for blocking-pool threads so boot bursts exit before 10 s idle.
const BLOCKING_KEEP_ALIVE: Duration = runtime_blocking_keep_alive(
    cfg!(target_os = "android"),
    cfg!(feature = "in-process-engine"),
);
/// Optional worker/blocking stack size cap for Android and IPC-only desktop builds.
const THREAD_STACK_SIZE: Option<usize> = runtime_thread_stack_size(
    cfg!(target_os = "android"),
    cfg!(feature = "in-process-engine"),
);

/// Zero-thread fallback pool for FRB `wrap_normal` calls.
///
/// Spawns zero OS threads at startup; if a future `wrap_normal` binding is added, each job runs
/// on an on-demand OS thread.
#[derive(Debug, Default, Clone, Copy)]
pub struct OnDemandThreadPool;

impl BaseThreadPool for OnDemandThreadPool {
    fn execute<F>(&self, job: F)
    where
        F: FnOnce() + Send + 'static,
    {
        if let Err(err) = std::thread::Builder::new()
            .name("bistre-frb-normal".to_owned())
            .spawn(job)
        {
            tracing::error!(error = %err, "failed to spawn on-demand FRB worker thread");
        }
    }
}

fn build_async_runtime() -> SimpleAsyncRuntime {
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
    builder.build().map_or_else(
        |_| SimpleAsyncRuntime::default(),
        |rt| SimpleAsyncRuntime(AssertUnwindSafe(rt)),
    )
}

/// Custom `flutter_rust_bridge` handler picked up automatically by `just codegen-frb`.
pub static FLUTTER_RUST_BRIDGE_HANDLER: LazyLock<DefaultHandler<OnDemandThreadPool>> =
    LazyLock::new(|| {
        DefaultHandler::new(
            SimpleExecutor::new(NoOpErrorListener, OnDemandThreadPool, build_async_runtime()),
            NoOpErrorListener,
        )
    });

#[cfg(test)]
mod tests {
    use std::sync::mpsc;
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
            runtime_blocking_keep_alive(false, true),
            Duration::from_secs(10)
        );
        assert_eq!(
            runtime_blocking_keep_alive(true, true),
            Duration::from_secs(2)
        );
        assert_eq!(runtime_thread_stack_size(false, false), Some(512 * 1024));
        assert_eq!(runtime_thread_stack_size(false, true), None);
        assert_eq!(runtime_thread_stack_size(true, true), Some(1024 * 1024));
        crate::purge_android_allocator_caches();
        if cfg!(target_os = "android") {
            assert_eq!((TOKIO_WORKERS, MAX_BLOCKING_THREADS), (2, 4));
            assert_eq!(BLOCKING_KEEP_ALIVE, Duration::from_secs(2));
            assert_eq!(THREAD_STACK_SIZE, Some(1024 * 1024));
        } else if cfg!(feature = "in-process-engine") {
            assert_eq!((TOKIO_WORKERS, MAX_BLOCKING_THREADS), (4, 16));
        } else {
            assert_eq!((TOKIO_WORKERS, MAX_BLOCKING_THREADS), (1, 2));
            assert_eq!(BLOCKING_KEEP_ALIVE, Duration::from_secs(2));
            assert_eq!(THREAD_STACK_SIZE, Some(512 * 1024));
        }
    }

    #[test]
    fn on_demand_pool_runs_job() -> Result<(), Box<dyn std::error::Error>> {
        let caller = std::thread::current().id();
        let (tx, rx) = mpsc::channel();
        OnDemandThreadPool.execute(move || {
            let worker = std::thread::current().id();
            if let Err(err) = tx.send(worker) {
                tracing::error!(error = %err, "failed to deliver test result");
            }
        });
        let worker = rx.recv_timeout(Duration::from_secs(2))?;
        assert_ne!(worker, caller);
        Ok(())
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn handler_init_bounds_tokio_workers() -> Result<(), Box<dyn std::error::Error>> {
        let _handler = LazyLock::force(&FLUTTER_RUST_BRIDGE_HANDLER);
        let mut bistre_rt_threads = 0usize;
        let mut frb_normal_threads = 0usize;
        for entry in std::fs::read_dir("/proc/self/task")? {
            let comm_path = entry?.path().join("comm");
            if let Ok(comm) = std::fs::read_to_string(comm_path) {
                let name = comm.trim();
                if name == "bistre-rt" {
                    bistre_rt_threads += 1;
                } else if name == "bistre-frb-normal" {
                    frb_normal_threads += 1;
                }
            }
        }
        assert!(
            bistre_rt_threads <= TOKIO_WORKERS,
            "expected at most {TOKIO_WORKERS} bistre-rt threads, found {bistre_rt_threads}"
        );
        assert_eq!(frb_normal_threads, 0);
        Ok(())
    }
}
