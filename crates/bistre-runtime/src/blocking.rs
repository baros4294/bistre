//! Off-worker blocking pool helper with abort-on-drop cancellation.

use std::any::Any;
use std::future::Future;
use std::marker::PhantomData;
use std::pin::Pin;
use std::task::{Context, Poll};

use bistre_protocol::{BistreError, BistreResult};

use crate::errors::err_internal;
use crate::task_spawn::{ErasedBlockingJob, spawn_blocking_raw};

type ErasedValue = Box<dyn Any + Send>;

struct AbortOnDropHandle(tokio::task::JoinHandle<ErasedValue>);

impl Drop for AbortOnDropHandle {
    #[inline(never)]
    fn drop(&mut self) {
        self.0.abort();
    }
}

/// Future returned by [`blocking`], avoiding per-closure async state machines.
/// Dropping the future aborts the underlying handle so queued blocking jobs that have not started
/// yet do not run orphaned work after caller cancellation.
pub struct OffWorkerFuture<T> {
    inner: AbortOnDropHandle,
    _marker: PhantomData<fn() -> T>,
}

impl<T> std::fmt::Debug for OffWorkerFuture<T> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("OffWorkerFuture")
            .field("finished", &self.inner.0.is_finished())
            .finish_non_exhaustive()
    }
}

impl<T> OffWorkerFuture<T> {
    /// Wraps a raw blocking join handle returning a boxed `BistreResult<T>`.
    pub fn from_raw(handle: tokio::task::JoinHandle<Box<dyn Any + Send>>) -> Self {
        Self {
            inner: AbortOnDropHandle(handle),
            _marker: PhantomData,
        }
    }
}

impl<T: Send + 'static> Future for OffWorkerFuture<T> {
    type Output = BistreResult<T>;

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        match poll_erased_join(&mut self.inner.0, cx) {
            Poll::Pending => Poll::Pending,
            Poll::Ready(res) => Poll::Ready(downcast_result(res)),
        }
    }
}

/// Runs blocking work (file walks, file reads and writes) on the Tokio blocking pool.
pub fn blocking<T, F>(f: F) -> OffWorkerFuture<T>
where
    T: Send + 'static,
    F: FnOnce() -> BistreResult<T> + Send + 'static,
{
    let job: ErasedBlockingJob = Box::new(move || Box::new(f()) as ErasedValue);
    OffWorkerFuture::from_raw(spawn_blocking_raw(job))
}

#[inline(never)]
fn poll_erased_join(
    handle: &mut tokio::task::JoinHandle<ErasedValue>,
    cx: &mut Context<'_>,
) -> Poll<BistreResult<ErasedValue>> {
    match Pin::new(handle).poll(cx) {
        Poll::Pending => Poll::Pending,
        Poll::Ready(Ok(val)) => Poll::Ready(Ok(val)),
        Poll::Ready(Err(err)) => Poll::Ready(Err(map_blocking_join_err(&err))),
    }
}

fn downcast_result<T: Send + 'static>(raw: BistreResult<ErasedValue>) -> BistreResult<T> {
    match raw?.downcast::<BistreResult<T>>() {
        Ok(result) => *result,
        Err(_) => Err(blocking_downcast_err()),
    }
}

#[cold]
#[inline(never)]
fn map_blocking_join_err(err: &tokio::task::JoinError) -> BistreError {
    err_internal(format!("blocking_task:{err}"))
}

#[cold]
#[inline(never)]
fn blocking_downcast_err() -> BistreError {
    err_internal("blocking_task:downcast")
}
