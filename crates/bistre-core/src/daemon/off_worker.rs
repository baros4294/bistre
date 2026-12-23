//! Storage calls whose cost grows with the user's data (export, backup, full-text search, a long
//! chat's history) run on Tokio's blocking pool, so a reply streaming on the same async worker
//! never stalls behind them (AGENTS §7: no blocking I/O on async threads). Sub-millisecond
//! lookups stay inline; moving them would cost more than it saves.

use std::sync::Arc;

use crate::tool_spill::err_internal;
use bistre_protocol::BistreResult;
use bistre_storage::StorageHandle;

/// Runs `f` against `storage` on the blocking pool and returns its result.
pub(crate) async fn off_worker<T, F>(storage: &Arc<StorageHandle>, f: F) -> BistreResult<T>
where
    T: Send + 'static,
    F: FnOnce(&StorageHandle) -> BistreResult<T> + Send + 'static,
{
    let storage = Arc::clone(storage);
    blocking(move || f(&storage)).await
}

/// Runs blocking work that borrows its caller's data (a request build that reads attachment
/// files) where it is called, after handing this worker's other tasks to another thread on a
/// multi-thread runtime, so a reply streaming on the same worker never waits behind it. A
/// single-thread runtime (unit tests) runs it inline.
pub(crate) fn in_place<T>(f: impl FnOnce() -> T) -> T {
    match tokio::runtime::Handle::try_current() {
        Ok(handle) if handle.runtime_flavor() == tokio::runtime::RuntimeFlavor::MultiThread => {
            tokio::task::block_in_place(f)
        }
        _ => f(),
    }
}

/// Runs blocking work (file walks, file reads and writes) on the blocking pool.
pub(crate) async fn blocking<T, F>(f: F) -> BistreResult<T>
where
    T: Send + 'static,
    F: FnOnce() -> BistreResult<T> + Send + 'static,
{
    tokio::task::spawn_blocking(f)
        .await
        .map_err(|err| err_internal(format!("blocking_task:{err}")))?
}

#[cfg(test)]
mod tests {
    use super::*;
    use bistre_protocol::{BistreError, DiagnosticKey};
    use std::sync::mpsc;
    use std::time::Duration;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    #[tokio::test(flavor = "current_thread")]
    async fn long_storage_calls_leave_the_async_worker_free() -> TestResult {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
        // The storage job waits for a signal that only the async side can send. Run inline on
        // the single worker, it would block that worker until the timeout and fail.
        let (tx, rx) = mpsc::channel::<()>();
        let job = off_worker(&storage, move |_| {
            rx.recv_timeout(Duration::from_secs(5))
                .map_err(|_| BistreError::new(DiagnosticKey::InternalError))
        });
        let signal = async move {
            tokio::task::yield_now().await;
            tx.send(())
        };
        let (job, sent) = tokio::join!(job, signal);
        sent?;
        job?;
        Ok(())
    }
}
