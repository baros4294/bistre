//! Bounded Tokio runtime configuration for `bistre-ffi`.
//!
//! Sizes the embedded Tokio runtime to 1 worker / 2 blocking threads on both
//! IPC-only desktop builds and Android in-process builds to minimize idle threads
//! and resident stack/allocator memory with no throughput loss.

use std::sync::LazyLock;
use std::time::Duration;

/// Returns `(worker_threads, max_blocking_threads)` for the embedded Tokio runtime.
const fn runtime_thread_limits(is_android: bool, in_process_engine: bool) -> (usize, usize) {
    if is_android {
        (1, 2)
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
/// - Android: 512 KiB (lean mobile thread stacks to cut idle Stack/PSS overhead).
/// - IPC-only desktop: 512 KiB (framing + JSON only, no in-process SQLite).
const fn runtime_thread_stack_size(is_android: bool, in_process_engine: bool) -> Option<usize> {
    if is_android || !in_process_engine {
        Some(512 * 1024)
    } else {
        None
    }
}

const RUNTIME_LIMITS: (usize, usize) = runtime_thread_limits(
    cfg!(target_os = "android"),
    cfg!(feature = "in-process-engine"),
);
#[cfg(feature = "in-process-engine")]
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

pub(crate) struct FfiRuntime {
    #[cfg(feature = "in-process-engine")]
    runtime: tokio::runtime::Runtime,
    #[cfg(not(feature = "in-process-engine"))]
    handle: tokio::runtime::Handle,
}

impl FfiRuntime {
    pub(crate) fn spawn<F>(&self, fut: F) -> tokio::task::JoinHandle<F::Output>
    where
        F: Future + Send + 'static,
        F::Output: Send + 'static,
    {
        #[cfg(feature = "in-process-engine")]
        {
            self.runtime.spawn(fut)
        }
        #[cfg(not(feature = "in-process-engine"))]
        {
            self.handle.spawn(fut)
        }
    }
}

#[cfg(feature = "in-process-engine")]
fn build_tokio_runtime() -> Result<FfiRuntime, std::io::Error> {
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
    builder.build().map(|runtime| FfiRuntime { runtime })
}

#[cfg(not(feature = "in-process-engine"))]
fn build_tokio_runtime() -> Result<FfiRuntime, std::io::Error> {
    let (tx, rx) =
        std::sync::mpsc::sync_channel::<Result<tokio::runtime::Handle, std::io::Error>>(1);
    let mut thread_builder = std::thread::Builder::new().name("bistre-rt".to_owned());
    if let Some(stack_bytes) = THREAD_STACK_SIZE {
        thread_builder = thread_builder.stack_size(stack_bytes);
    }
    thread_builder.spawn(move || {
        let mut builder = tokio::runtime::Builder::new_current_thread();
        builder
            .max_blocking_threads(MAX_BLOCKING_THREADS)
            .thread_keep_alive(BLOCKING_KEEP_ALIVE)
            .thread_name("bistre-rt-blk")
            .enable_all();
        if let Some(stack_bytes) = THREAD_STACK_SIZE {
            builder.thread_stack_size(stack_bytes);
        }
        match builder.build() {
            Ok(rt) => {
                if tx.send(Ok(rt.handle().clone())).is_err() {
                    return;
                }
                rt.block_on(std::future::pending::<()>());
            }
            Err(err) => {
                if tx.send(Err(err)).is_err() {
                    tracing::error!("bistre-rt init receiver dropped before reporting error");
                }
            }
        }
    })?;
    let handle = rx
        .recv()
        .map_err(|_| std::io::Error::other("bistre-rt worker exited before startup"))??;
    Ok(FfiRuntime { handle })
}

/// Shared bounded Tokio runtime backing all async C-ABI calls from Dart.
pub(crate) static TOKIO_RUNTIME: LazyLock<Result<FfiRuntime, String>> =
    LazyLock::new(|| build_tokio_runtime().map_err(|err| err.to_string()));

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use super::*;

    #[test]
    fn runtime_thread_limits_match_target_matrix() {
        assert_eq!(runtime_thread_limits(false, false), (1, 2));
        assert_eq!(runtime_thread_limits(false, true), (4, 16));
        assert_eq!(runtime_thread_limits(true, true), (1, 2));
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
        assert_eq!(runtime_thread_stack_size(true, true), Some(512 * 1024));
        assert_eq!(runtime_thread_stack_size(false, true), None);
    }

    #[cfg(feature = "in-process-engine")]
    #[test]
    fn android_lean_runtime_handles_async_and_blocking_tasks()
    -> Result<(), Box<dyn std::error::Error>> {
        let (workers, max_blocking) = runtime_thread_limits(true, true);
        let stack_bytes = runtime_thread_stack_size(true, true)
            .ok_or("android runtime must configure explicit stack size")?;
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(workers)
            .max_blocking_threads(max_blocking)
            .thread_keep_alive(runtime_blocking_keep_alive(true, true))
            .thread_stack_size(stack_bytes)
            .enable_all()
            .build()?;
        let val = rt.block_on(async {
            tokio::task::spawn_blocking(|| 20_u32 + 22)
                .await
                .unwrap_or(0)
        });
        assert_eq!(val, 42);
        Ok(())
    }

    #[test]
    fn ffi_runtime_spawns_async_and_blocking_tasks() -> Result<(), Box<dyn std::error::Error>> {
        let rt = TOKIO_RUNTIME
            .as_ref()
            .map_err(|err| format!("runtime init failed: {err}"))?;
        let (tx, rx) = std::sync::mpsc::sync_channel::<u32>(1);
        rt.spawn(async move {
            let val = tokio::task::spawn_blocking(|| 41_u32 + 1)
                .await
                .unwrap_or(0);
            if tx.send(val).is_err() {
                tracing::debug!("test receiver dropped");
            }
        });
        assert_eq!(rx.recv_timeout(Duration::from_secs(5))?, 42);
        Ok(())
    }
}
