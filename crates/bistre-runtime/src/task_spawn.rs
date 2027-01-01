//! Type-erased Tokio task spawning helpers (`AGENTS.md`).
//!
//! Direct generic calls to `tokio::spawn`, `tokio::task::spawn_blocking`,
//! `Handle::spawn`, `Runtime::spawn`, and `JoinSet::spawn` monomorphize a full
//! `tokio::runtime::task::raw::poll` harness and `CoreStage` drop glue per
//! concrete future or closure type. Routing every spawn through the
//! `#[inline(never)]` erased boundaries here collapses all async, blocking, and
//! `JoinSet` tasks onto a tiny fixed set of compiled harnesses.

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

/// Error returned when awaiting an [`ErasedJoinHandle`] or [`ErasedJoinSet`] task fails.
#[derive(Debug)]
pub enum ErasedJoinError {
    /// Underlying Tokio join failure (task panicked or was aborted).
    Join(tokio::task::JoinError),
    /// Type downcast failed (unreachable under normal usage).
    Downcast,
}

impl ErasedJoinError {
    /// Returns `true` if the task was cancelled/aborted before completion.
    pub fn is_cancelled(&self) -> bool {
        matches!(self, Self::Join(err) if err.is_cancelled())
    }

    /// Returns `true` if the task terminated due to a panic.
    pub fn is_panic(&self) -> bool {
        matches!(self, Self::Join(err) if err.is_panic())
    }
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

impl From<tokio::task::JoinError> for ErasedJoinError {
    fn from(err: tokio::task::JoinError) -> Self {
        Self::Join(err)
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

    /// Returns `true` if the underlying Tokio task has finished.
    pub fn is_finished(&self) -> bool {
        self.inner.is_finished()
    }

    /// Returns an [`tokio::task::AbortHandle`] for cancelling the task remotely.
    pub fn abort_handle(&self) -> tokio::task::AbortHandle {
        self.inner.abort_handle()
    }
}

impl<T: Send + 'static> Future for ErasedJoinHandle<T> {
    type Output = Result<T, ErasedJoinError>;

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        match poll_erased_join(&mut self.inner, cx) {
            Poll::Pending => Poll::Pending,
            Poll::Ready(res) => Poll::Ready(downcast_any(res)),
        }
    }
}

/// Type-erased wrapper around [`tokio::task::JoinSet`] sharing a single compiled task harness.
pub struct ErasedJoinSet<T> {
    inner: tokio::task::JoinSet<Box<dyn Any + Send>>,
    _marker: PhantomData<fn() -> T>,
}

impl<T> Default for ErasedJoinSet<T> {
    fn default() -> Self {
        Self::new()
    }
}

impl<T> fmt::Debug for ErasedJoinSet<T> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ErasedJoinSet")
            .field("len", &self.inner.len())
            .finish_non_exhaustive()
    }
}

impl<T> ErasedJoinSet<T> {
    /// Creates an empty `ErasedJoinSet`.
    pub fn new() -> Self {
        Self {
            inner: tokio::task::JoinSet::new(),
            _marker: PhantomData,
        }
    }

    /// Returns the number of tracked tasks currently in the set.
    pub fn len(&self) -> usize {
        self.inner.len()
    }

    /// Returns `true` if there are no tracked tasks in the set.
    pub fn is_empty(&self) -> bool {
        self.inner.is_empty()
    }

    /// Aborts all tasks currently tracked by the set.
    pub fn abort_all(&mut self) {
        self.inner.abort_all();
    }

    /// Aborts all tasks and awaits their completion.
    pub async fn shutdown(&mut self) {
        self.inner.shutdown().await;
    }
}

/// Drains `set` up to `timeout`, aborting and briefly awaiting stragglers on expiry.
pub async fn drain_join_set(
    set: &mut ErasedJoinSet<()>,
    timeout: std::time::Duration,
    label: &'static str,
) -> bool {
    if set.is_empty() {
        return true;
    }
    let drain = async {
        while let Some(res) = set.join_next().await {
            if let Err(err) = res
                && err.is_panic()
            {
                tracing::warn!(%err, "{label} task panicked during drain");
            }
        }
    };
    if tokio::time::timeout(timeout, drain).await.is_ok() {
        return true;
    }
    tracing::warn!(
        remaining = set.len(),
        "{label} did not stop in time; aborting"
    );
    if tokio::time::timeout(std::time::Duration::from_millis(100), set.shutdown())
        .await
        .is_err()
    {
        tracing::debug!("aborted {label} did not yield promptly");
    }
    false
}

impl<T: Send + 'static> ErasedJoinSet<T> {
    /// Spawns `fut` onto the set through the centralized type-erased boundary.
    pub fn spawn<F>(&mut self, fut: F) -> tokio::task::AbortHandle
    where
        F: Future<Output = T> + Send + 'static,
    {
        let boxed: BoxAnyFuture =
            Box::pin(async move { Box::new(fut.await) as Box<dyn Any + Send> });
        join_set_spawn_boxed(&mut self.inner, boxed)
    }

    /// Waits until one of the tasks in the set completes and returns its typed output.
    pub async fn join_next(&mut self) -> Option<Result<T, ErasedJoinError>> {
        self.inner.join_next().await.map(downcast_any)
    }

    /// Polls for an already-completed task without blocking.
    pub fn try_join_next(&mut self) -> Option<Result<T, ErasedJoinError>> {
        self.inner.try_join_next().map(downcast_any)
    }
}

/// Spawns an async `()` task on the current Tokio runtime via the shared erased harness.
pub fn spawn_erased<F>(fut: F) -> tokio::task::JoinHandle<()>
where
    F: Future<Output = ()> + Send + 'static,
{
    spawn_boxed(Box::pin(fut))
}

/// Spawns an async `()` task on `handle` via the shared erased harness.
pub fn spawn_on_erased<F>(handle: &tokio::runtime::Handle, fut: F) -> tokio::task::JoinHandle<()>
where
    F: Future<Output = ()> + Send + 'static,
{
    spawn_on_boxed(handle, Box::pin(fut))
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

/// Spawns an async task returning `T` on `handle` via the shared erased harness.
pub fn spawn_on_erased_value<T, F>(handle: &tokio::runtime::Handle, fut: F) -> ErasedJoinHandle<T>
where
    T: Send + 'static,
    F: Future<Output = T> + Send + 'static,
{
    let boxed: BoxAnyFuture = Box::pin(async move { Box::new(fut.await) as Box<dyn Any + Send> });
    ErasedJoinHandle {
        inner: spawn_on_any_boxed(handle, boxed),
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

/// Runs a blocking closure on `handle`'s blocking pool via the shared erased harness.
pub fn spawn_blocking_on_erased<T, F>(handle: &tokio::runtime::Handle, f: F) -> ErasedJoinHandle<T>
where
    T: Send + 'static,
    F: FnOnce() -> T + Send + 'static,
{
    let job: ErasedBlockingJob = Box::new(move || Box::new(f()) as Box<dyn Any + Send>);
    ErasedJoinHandle {
        inner: spawn_blocking_on_raw(handle, job),
        _marker: PhantomData,
    }
}

#[inline(never)]
#[expect(
    clippy::disallowed_methods,
    reason = "Centralized type-erased Tokio async task spawn boundary."
)]
fn spawn_boxed(fut: BoxUnitFuture) -> tokio::task::JoinHandle<()> {
    tokio::spawn(fut)
}

/// Spawns a pre-boxed async `()` future on `handle` via the shared erased harness.
#[inline(never)]
#[expect(
    clippy::disallowed_methods,
    reason = "Centralized type-erased Tokio Handle async task spawn boundary."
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
    reason = "Centralized type-erased Tokio async value-returning task spawn boundary."
)]
fn spawn_any_boxed(fut: BoxAnyFuture) -> tokio::task::JoinHandle<Box<dyn Any + Send>> {
    tokio::spawn(fut)
}

#[inline(never)]
#[expect(
    clippy::disallowed_methods,
    reason = "Centralized type-erased Tokio Handle async value-returning task spawn boundary."
)]
fn spawn_on_any_boxed(
    handle: &tokio::runtime::Handle,
    fut: BoxAnyFuture,
) -> tokio::task::JoinHandle<Box<dyn Any + Send>> {
    handle.spawn(fut)
}

#[inline(never)]
#[expect(
    clippy::disallowed_methods,
    reason = "Centralized type-erased Tokio blocking task spawn boundary."
)]
pub fn spawn_blocking_raw(job: ErasedBlockingJob) -> tokio::task::JoinHandle<Box<dyn Any + Send>> {
    tokio::task::spawn_blocking(job)
}

#[inline(never)]
#[expect(
    clippy::disallowed_methods,
    reason = "Centralized type-erased Tokio Handle blocking task spawn boundary."
)]
fn spawn_blocking_on_raw(
    handle: &tokio::runtime::Handle,
    job: ErasedBlockingJob,
) -> tokio::task::JoinHandle<Box<dyn Any + Send>> {
    handle.spawn_blocking(job)
}

#[inline(never)]
#[expect(
    clippy::disallowed_methods,
    reason = "Centralized type-erased Tokio JoinSet task spawn boundary."
)]
fn join_set_spawn_boxed(
    set: &mut tokio::task::JoinSet<Box<dyn Any + Send>>,
    fut: BoxAnyFuture,
) -> tokio::task::AbortHandle {
    set.spawn(fut)
}

#[inline(never)]
fn poll_erased_join(
    handle: &mut tokio::task::JoinHandle<Box<dyn Any + Send>>,
    cx: &mut Context<'_>,
) -> Poll<Result<Box<dyn Any + Send>, tokio::task::JoinError>> {
    Pin::new(handle).poll(cx)
}

fn downcast_any<T: Send + 'static>(
    raw: Result<Box<dyn Any + Send>, tokio::task::JoinError>,
) -> Result<T, ErasedJoinError> {
    match raw {
        Ok(boxed) => match boxed.downcast::<T>() {
            Ok(val) => Ok(*val),
            Err(_) => Err(ErasedJoinError::Downcast),
        },
        Err(err) => Err(ErasedJoinError::Join(err)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    #[tokio::test(flavor = "current_thread")]
    async fn erased_async_blocking_helpers_preserve_values_abort() -> TestResult {
        let handle = tokio::runtime::Handle::current();
        let unit = spawn_erased(async {});
        unit.await?;
        let on_unit = spawn_on_erased(&handle, async {});
        on_unit.await?;

        let val = spawn_erased_value(async { 21_u32 * 2 }).await?;
        assert_eq!(val, 42);
        let on_val = spawn_on_erased_value(&handle, async { "ok".to_owned() }).await?;
        assert_eq!(on_val, "ok");

        let blk = spawn_blocking_erased(|| 19_u32 + 23).await?;
        assert_eq!(blk, 42);
        let on_blk = spawn_blocking_on_erased(&handle, || 7_u32 * 6).await?;
        assert_eq!(on_blk, 42);

        let pending = spawn_erased_value(std::future::pending::<u32>());
        pending.abort();
        let err = pending
            .await
            .err()
            .ok_or("aborted erased handle must fail")?;
        assert!(err.is_cancelled());
        Ok(())
    }

    #[tokio::test(flavor = "current_thread")]
    async fn erased_join_set_collects_values_aborts_pending() -> TestResult {
        let mut set = ErasedJoinSet::<u32>::new();
        assert!(set.is_empty());
        set.spawn(async { 10 });
        set.spawn(async { 32 });
        assert_eq!(set.len(), 2);

        let mut total = 0_u32;
        while let Some(res) = set.join_next().await {
            total += res?;
        }
        assert_eq!(total, 42);
        assert!(set.is_empty());

        set.spawn(std::future::pending::<u32>());
        set.abort_all();
        let aborted = set
            .join_next()
            .await
            .ok_or("aborted JoinSet task must yield an error")?;
        let err = aborted.err().ok_or("expected cancelled JoinError")?;
        assert!(err.is_cancelled());
        Ok(())
    }

    #[tokio::test(flavor = "current_thread")]
    async fn panic_erased_tasks_join_set_reported_without_poisoning_siblings() -> TestResult {
        let async_panic = spawn_erased_value::<u32, _>(async {
            std::panic::resume_unwind(Box::new("async task panic"));
        });
        let err = async_panic
            .await
            .err()
            .ok_or("panicking async task must return Err")?;
        assert!(err.is_panic());
        assert!(!err.is_cancelled());

        let blk_panic = spawn_blocking_erased::<u32, _>(|| {
            std::panic::resume_unwind(Box::new("blocking task panic"));
        });
        let blk_err = blk_panic
            .await
            .err()
            .ok_or("panicking blocking task must return Err")?;
        assert!(blk_err.is_panic());

        let mut set = ErasedJoinSet::<u32>::new();
        set.spawn(async {
            std::panic::resume_unwind(Box::new("join_set task panic"));
        });
        set.spawn(async { 99 });

        let mut saw_panic = false;
        let mut saw_value = None;
        while let Some(res) = set.join_next().await {
            match res {
                Ok(val) => saw_value = Some(val),
                Err(join_err) => {
                    assert!(join_err.is_panic());
                    saw_panic = true;
                }
            }
        }
        assert!(saw_panic);
        assert_eq!(saw_value, Some(99));
        Ok(())
    }

    #[tokio::test(flavor = "current_thread")]
    async fn dropping_join_set_drain_timeout_abort_orphaned_tasks() -> TestResult {
        use std::sync::Arc;
        use std::sync::atomic::{AtomicBool, Ordering};
        use std::time::Duration;

        struct DropFlag(Arc<AtomicBool>);
        impl Drop for DropFlag {
            fn drop(&mut self) {
                self.0.store(true, Ordering::SeqCst);
            }
        }

        // 1. Dropping ErasedJoinSet aborts pending tasks and runs their drop guards.
        let dropped_on_drop = Arc::new(AtomicBool::new(false));
        {
            let mut set = ErasedJoinSet::<()>::new();
            let flag = Arc::clone(&dropped_on_drop);
            set.spawn(async move {
                let _guard = DropFlag(flag);
                std::future::pending::<()>().await;
            });
            tokio::task::yield_now().await;
            assert!(!dropped_on_drop.load(Ordering::SeqCst));
        }
        tokio::task::yield_now().await;
        assert!(dropped_on_drop.load(Ordering::SeqCst));

        // 2. drain_join_set returns true on clean/empty sets and false + aborts stragglers on timeout.
        let mut drain_set = ErasedJoinSet::<()>::new();
        assert!(drain_join_set(&mut drain_set, Duration::from_millis(50), "empty").await);

        let dropped_on_timeout = Arc::new(AtomicBool::new(false));
        let flag2 = Arc::clone(&dropped_on_timeout);
        drain_set.spawn(async move {
            let _guard = DropFlag(flag2);
            std::future::pending::<()>().await;
        });
        tokio::task::yield_now().await;
        let clean = drain_join_set(&mut drain_set, Duration::from_millis(20), "straggler").await;
        assert!(!clean);
        assert!(drain_set.is_empty());
        assert!(dropped_on_timeout.load(Ordering::SeqCst));
        Ok(())
    }
}
