//! Type-erased Tokio task spawning helpers for `bistre-ipc-client` (`AGENTS.md`).
//!
//! Keeps `bistre-ipc-client` (and desktop `libbistre_ffi.so`) independent of `bistre-core`
//! while using the exact same erased future and blocking-closure types so LLVM compiles a
//! single `tokio::runtime::task::raw::poll` harness across crates.

use std::any::Any;
use std::fmt;
use std::future::Future;
use std::marker::PhantomData;
use std::pin::Pin;
use std::task::{Context, Poll};

/// Heap-boxed type-erased future returning `()`.
pub type BoxUnitFuture = Pin<Box<dyn Future<Output = ()> + Send>>;

/// Heap-boxed type-erased future returning a boxed `Any` payload.
pub type BoxAnyFuture = Pin<Box<dyn Future<Output = Box<dyn Any + Send>> + Send>>;

/// Heap-boxed type-erased blocking closure returning a boxed `Any` payload.
pub type ErasedBlockingJob = Box<dyn FnOnce() -> Box<dyn Any + Send> + Send>;

/// Error returned when awaiting an [`ErasedJoinHandle`] fails.
#[derive(Debug)]
pub enum ErasedJoinError {
    /// Underlying Tokio join failure (task panicked or was aborted).
    Join(tokio::task::JoinError),
    /// Type downcast failed (unreachable under normal usage).
    Downcast,
}

impl fmt::Display for ErasedJoinError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Join(err) => fmt::Display::fmt(err, f),
            Self::Downcast => f.write_str("erased task output downcast failed"),
        }
    }
}

impl std::error::Error for ErasedJoinError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Join(err) => Some(err),
            Self::Downcast => None,
        }
    }
}

/// Typed handle over a single type-erased Tokio `JoinHandle<Box<dyn Any + Send>>`.
pub struct ErasedJoinHandle<T> {
    inner: tokio::task::JoinHandle<Box<dyn Any + Send>>,
    _marker: PhantomData<fn() -> T>,
}

impl<T> fmt::Debug for ErasedJoinHandle<T> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ErasedJoinHandle")
            .field("finished", &self.inner.is_finished())
            .finish_non_exhaustive()
    }
}

impl<T> ErasedJoinHandle<T> {
    /// Aborts the underlying Tokio task.
    pub fn abort(&self) {
        self.inner.abort();
    }
}

impl<T: Send + 'static> Future for ErasedJoinHandle<T> {
    type Output = Result<T, ErasedJoinError>;

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        match poll_erased_join(&mut self.inner, cx) {
            Poll::Pending => Poll::Pending,
            Poll::Ready(Ok(boxed)) => match boxed.downcast::<T>() {
                Ok(val) => Poll::Ready(Ok(*val)),
                Err(_) => Poll::Ready(Err(ErasedJoinError::Downcast)),
            },
            Poll::Ready(Err(err)) => Poll::Ready(Err(ErasedJoinError::Join(err))),
        }
    }
}

/// Spawns an async `()` task on the current Tokio runtime via the shared erased harness.
pub fn spawn_erased<F>(fut: F) -> tokio::task::JoinHandle<()>
where
    F: Future<Output = ()> + Send + 'static,
{
    spawn_boxed(Box::pin(fut))
}

/// Spawns an async task returning `T` on the current Tokio runtime via the shared erased harness.
pub fn spawn_erased_value<T, F>(fut: F) -> ErasedJoinHandle<T>
where
    T: Send + 'static,
    F: Future<Output = T> + Send + 'static,
{
    let boxed: BoxAnyFuture = Box::pin(async move { Box::new(fut.await) as Box<dyn Any + Send> });
    ErasedJoinHandle {
        inner: spawn_any_boxed(boxed),
        _marker: PhantomData,
    }
}

/// Runs a blocking closure on the current Tokio blocking pool via the shared erased harness.
pub fn spawn_blocking_erased<T, F>(f: F) -> ErasedJoinHandle<T>
where
    T: Send + 'static,
    F: FnOnce() -> T + Send + 'static,
{
    let job: ErasedBlockingJob = Box::new(move || Box::new(f()) as Box<dyn Any + Send>);
    ErasedJoinHandle {
        inner: spawn_blocking_raw(job),
        _marker: PhantomData,
    }
}

/// Spawns a pre-boxed async `()` future on `handle` via the shared erased harness.
#[inline(never)]
#[expect(
    clippy::disallowed_methods,
    reason = "Centralized type-erased Tokio handle spawn boundary for bistre-ipc-client and bistre-ffi."
)]
pub fn spawn_on_boxed(
    handle: &tokio::runtime::Handle,
    fut: BoxUnitFuture,
) -> tokio::task::JoinHandle<()> {
    handle.spawn(fut)
}

#[inline(never)]
#[expect(
    clippy::disallowed_methods,
    reason = "Centralized type-erased Tokio async task spawn boundary for bistre-ipc-client."
)]
fn spawn_boxed(fut: BoxUnitFuture) -> tokio::task::JoinHandle<()> {
    tokio::spawn(fut)
}

#[inline(never)]
#[expect(
    clippy::disallowed_methods,
    reason = "Centralized type-erased Tokio async value-returning task spawn boundary for bistre-ipc-client."
)]
fn spawn_any_boxed(fut: BoxAnyFuture) -> tokio::task::JoinHandle<Box<dyn Any + Send>> {
    tokio::spawn(fut)
}

#[inline(never)]
#[expect(
    clippy::disallowed_methods,
    reason = "Centralized type-erased Tokio blocking task spawn boundary for bistre-ipc-client."
)]
fn spawn_blocking_raw(job: ErasedBlockingJob) -> tokio::task::JoinHandle<Box<dyn Any + Send>> {
    tokio::task::spawn_blocking(job)
}

#[inline(never)]
fn poll_erased_join(
    handle: &mut tokio::task::JoinHandle<Box<dyn Any + Send>>,
    cx: &mut Context<'_>,
) -> Poll<Result<Box<dyn Any + Send>, tokio::task::JoinError>> {
    Pin::new(handle).poll(cx)
}
