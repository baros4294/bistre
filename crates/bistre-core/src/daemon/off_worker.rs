//! Storage calls whose cost grows with the user's data (export, backup, full-text search, a long
//! chat's history) run on Tokio's blocking pool, so a reply streaming on the same async worker
//! never stalls behind them (AGENTS §7: no blocking I/O on async threads). Sub-millisecond
//! lookups stay inline; moving them would cost more than it saves.

use std::any::Any;
use std::future::Future;
use std::marker::PhantomData;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};

use bistre_protocol::{BistreError, BistreResult};
use bistre_storage::StorageHandle;

use crate::task_spawn::{ErasedBlockingJob, spawn_blocking_raw};

type ErasedValue = Box<dyn Any + Send>;
type ErasedStorageJob = Box<dyn FnOnce(&StorageHandle) -> ErasedValue + Send>;

struct AbortOnDropHandle(tokio::task::JoinHandle<ErasedValue>);

impl Drop for AbortOnDropHandle {
    #[inline(never)]
    fn drop(&mut self) {
        self.0.abort();
    }
}

/// Future returned by [`off_worker`] and [`blocking`], avoiding per-closure async state machines.
/// Dropping the future aborts the underlying handle so queued blocking jobs that have not started
/// yet do not run orphaned work after caller cancellation.
pub(crate) struct OffWorkerFuture<T> {
    inner: AbortOnDropHandle,
    _marker: PhantomData<fn() -> T>,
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

/// Runs `f` against `storage` on the blocking pool and returns its result.
pub(crate) fn off_worker<T, F>(storage: &Arc<StorageHandle>, f: F) -> OffWorkerFuture<T>
where
    T: Send + 'static,
    F: FnOnce(&StorageHandle) -> BistreResult<T> + Send + 'static,
{
    let job: ErasedStorageJob = Box::new(move |s| Box::new(f(s)) as ErasedValue);
    OffWorkerFuture {
        inner: spawn_storage_job(storage, job),
        _marker: PhantomData,
    }
}

/// Runs blocking work (file walks, file reads and writes) on the blocking pool.
pub(crate) fn blocking<T, F>(f: F) -> OffWorkerFuture<T>
where
    T: Send + 'static,
    F: FnOnce() -> BistreResult<T> + Send + 'static,
{
    let job: ErasedBlockingJob = Box::new(move || Box::new(f()) as ErasedValue);
    OffWorkerFuture {
        inner: AbortOnDropHandle(spawn_blocking_raw(job)),
        _marker: PhantomData,
    }
}

#[inline(never)]
fn spawn_storage_job(storage: &Arc<StorageHandle>, job: ErasedStorageJob) -> AbortOnDropHandle {
    let storage = Arc::clone(storage);
    AbortOnDropHandle(spawn_blocking_raw(Box::new(move || job(&storage))))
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
    crate::tool_spill::err_internal(format!("blocking_task:{err}"))
}

#[cold]
#[inline(never)]
fn blocking_downcast_err() -> BistreError {
    crate::tool_spill::err_internal("blocking_task:downcast")
}

#[cfg(test)]
pub(crate) mod test_util {
    use std::future::Future;
    use std::pin::Pin;
    use std::sync::mpsc;
    use std::task::{Context, Poll, Waker};
    use std::time::Duration;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    /// Occupies the sole blocking-pool thread of a `max_blocking_threads(1)` Tokio runtime until
    /// [`Self::release`] is called.
    pub(crate) struct BlockingPoolGate {
        release_tx: mpsc::Sender<()>,
        blocker: crate::task_spawn::ErasedJoinHandle<()>,
    }

    impl BlockingPoolGate {
        pub(crate) fn acquire() -> Result<Self, Box<dyn std::error::Error>> {
            let (started_tx, started_rx) = mpsc::channel::<()>();
            let (release_tx, release_rx) = mpsc::channel::<()>();
            let blocker = crate::task_spawn::spawn_blocking_erased(move || {
                assert!(started_tx.send(()).is_ok(), "blocker must signal start");
                assert!(
                    release_rx.recv_timeout(Duration::from_secs(5)).is_ok(),
                    "async side must release blocking pool"
                );
            });
            started_rx.recv_timeout(Duration::from_secs(5))?;
            Ok(Self {
                release_tx,
                blocker,
            })
        }

        pub(crate) async fn release(self) -> TestResult {
            self.release_tx.send(())?;
            self.blocker.await?;
            Ok(())
        }
    }

    /// Runs `f` on a `current_thread` Tokio runtime with a single blocking-pool thread so tests
    /// with async fixture setup can call [`assert_future_runs_on_blocking_pool`] deterministically.
    pub(crate) fn run_with_single_blocking_thread<T, Fut>(
        f: impl FnOnce() -> Fut,
    ) -> Result<T, Box<dyn std::error::Error>>
    where
        Fut: Future<Output = Result<T, Box<dyn std::error::Error>>>,
    {
        let rt = tokio::runtime::Builder::new_current_thread()
            .max_blocking_threads(1)
            .enable_all()
            .build()?;
        rt.block_on(f())
    }

    /// Proves `fut` dispatches onto Tokio's blocking pool by occupying the sole blocking thread of
    /// a `max_blocking_threads(1)` runtime and asserting the first poll returns `Poll::Pending`
    /// until the async side releases the blocking pool.
    pub(crate) async fn assert_future_runs_on_blocking_pool<T, Fut>(
        fut: Fut,
    ) -> Result<T, Box<dyn std::error::Error>>
    where
        Fut: Future<Output = T>,
    {
        assert_future_runs_on_blocking_pool_with_check(fut, || Ok(())).await
    }

    /// Like [`assert_future_runs_on_blocking_pool`], while also running `while_blocked` after the
    /// first poll and before releasing the sole blocking-pool thread.
    pub(crate) async fn assert_future_runs_on_blocking_pool_with_check<T, Fut>(
        fut: Fut,
        while_blocked: impl FnOnce() -> TestResult,
    ) -> Result<T, Box<dyn std::error::Error>>
    where
        Fut: Future<Output = T>,
    {
        let gate = BlockingPoolGate::acquire()?;
        let mut fut = Box::pin(fut);
        let waker = Waker::noop();
        let mut cx = Context::from_waker(waker);
        let first_poll = Pin::as_mut(&mut fut).poll(&mut cx);
        let check_res = while_blocked();
        gate.release().await?;
        check_res?;

        assert!(
            matches!(first_poll, Poll::Pending),
            "future completed inline on the async worker instead of offloading to the blocking pool"
        );
        Ok(fut.await)
    }

    /// Synchronous wrapper around [`assert_future_runs_on_blocking_pool`] that creates a dedicated
    /// `current_thread` runtime with `max_blocking_threads(1)`.
    pub(crate) fn assert_runs_on_blocking_pool<T, Fut>(
        make_fut: impl FnOnce() -> Fut,
    ) -> Result<T, Box<dyn std::error::Error>>
    where
        Fut: Future<Output = T>,
    {
        assert_runs_on_blocking_pool_with_check(make_fut, || Ok(()))
    }

    /// Synchronous wrapper around [`assert_future_runs_on_blocking_pool_with_check`] that creates
    /// a dedicated `current_thread` runtime with `max_blocking_threads(1)`.
    pub(crate) fn assert_runs_on_blocking_pool_with_check<T, Fut>(
        make_fut: impl FnOnce() -> Fut,
        while_blocked: impl FnOnce() -> TestResult,
    ) -> Result<T, Box<dyn std::error::Error>>
    where
        Fut: Future<Output = T>,
    {
        run_with_single_blocking_thread(|| async move {
            assert_future_runs_on_blocking_pool_with_check(make_fut(), while_blocked).await
        })
    }
}

#[cfg(test)]
mod tests {
    use super::test_util::{assert_future_runs_on_blocking_pool, run_with_single_blocking_thread};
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

    #[test]
    fn offloaded_rpcs_keep_worker_responsive() -> TestResult {
        use bistre_protocol::{NodeRole, SystemPowerEvent, ThreadMode};

        run_with_single_blocking_thread(|| async {
            let dir = tempfile::tempdir()?;
            let engine = crate::InProcessEngine::open(dir.path(), None)?;
            let thread = engine
                .create_thread(None, "Concurrency".to_owned(), ThreadMode::Act, None, None)
                .await?;
            let _node = engine
                .append_node(
                    thread.id.clone(),
                    None,
                    NodeRole::User,
                    "hello".to_owned(),
                    None,
                )
                .await?;
            let blobs_dir = dir.path().join("tool_blobs");
            std::fs::create_dir_all(&blobs_dir)?;
            let blob_path = blobs_dir.join(format!(
                "{}call1.txt",
                crate::tool_spill::thread_blob_prefix(&thread.id)
            ));
            std::io::Write::write_all(&mut std::fs::File::create(&blob_path)?, b"spilled output")?;

            let threads = assert_future_runs_on_blocking_pool(engine.list_threads(None)).await??;
            let usage =
                assert_future_runs_on_blocking_pool(engine.wallet_usage_by_purpose(0)).await??;
            let breakdown =
                assert_future_runs_on_blocking_pool(engine.wallet_spend_breakdown(0)).await??;
            let stats = assert_future_runs_on_blocking_pool(engine.storage_stats()).await??;
            let runs = assert_future_runs_on_blocking_pool(engine.list_agent_runs(None, false, 20))
                .await??;
            let steps = assert_future_runs_on_blocking_pool(
                engine.list_run_steps("nonexistent-run".to_owned()),
            )
            .await??;
            let memories =
                assert_future_runs_on_blocking_pool(engine.list_memory_entries(None)).await??;
            let crons = assert_future_runs_on_blocking_pool(engine.list_cron_jobs()).await??;
            let window = assert_future_runs_on_blocking_pool(engine.list_nodes_window(
                thread.id.clone(),
                None,
                50,
            ))
            .await??;
            let power = assert_future_runs_on_blocking_pool(
                engine.notify_power_event(SystemPowerEvent::DidResume),
            )
            .await??;
            assert_future_runs_on_blocking_pool(engine.delete_thread(thread.id.clone())).await??;

            assert_eq!(
                (threads.len(), stats.thread_count, window.len(), power),
                (1, 1, 1, 0)
            );
            assert!(
                usage.is_empty()
                    && runs.is_empty()
                    && steps.is_empty()
                    && memories.is_empty()
                    && crons.is_empty()
            );
            assert_eq!(breakdown.total_cost, bistre_protocol::MoneyMicros(0));
            assert!(matches!(
                std::fs::metadata(&blob_path),
                Err(err) if err.kind() == std::io::ErrorKind::NotFound
            ));
            engine.shutdown().await?;
            Ok(())
        })
    }

    #[test]
    fn workspace_hooks_rpcs_keep_current_thread_worker_responsive() -> TestResult {
        use std::io::Write as _;

        run_with_single_blocking_thread(|| async {
            let dir = tempfile::tempdir()?;
            let workspace = tempfile::tempdir()?;
            let bistre_dir = workspace.path().join(".bistre");
            std::fs::create_dir_all(&bistre_dir)?;
            let hooks_json = r#"[{"event":"pre_tool_use","command":"echo ok"}]"#;
            std::fs::File::create(bistre_dir.join("hooks.json"))?
                .write_all(hooks_json.as_bytes())?;
            let root_str = workspace.path().to_string_lossy().into_owned();

            let engine = crate::InProcessEngine::open(dir.path(), None)?;

            let status = assert_future_runs_on_blocking_pool(
                engine.workspace_hooks_status(root_str.clone()),
            )
            .await??
            .ok_or("expected workspace hooks status")?;
            assert!(!status.approved);

            assert_future_runs_on_blocking_pool(
                engine.approve_workspace_hooks(root_str.clone(), status.digest.clone()),
            )
            .await??;

            let after =
                assert_future_runs_on_blocking_pool(engine.workspace_hooks_status(root_str))
                    .await??
                    .ok_or("expected approved workspace hooks status")?;
            assert!(after.approved);
            engine.shutdown().await?;
            Ok(())
        })
    }

    #[test]
    fn inspect_exact_token_count_keep_current_thread_worker_responsive() -> TestResult {
        use bistre_protocol::{NodeRole, ProviderDialect, ThreadMode};
        use std::io::Write as _;

        run_with_single_blocking_thread(|| async {
            let dir = tempfile::tempdir()?;
            let workspace = tempfile::tempdir()?;
            std::fs::File::create(workspace.path().join("AGENTS.md"))?
                .write_all(b"# Workspace Rules\nKeep async workers responsive.\n")?;

            let engine =
                crate::InProcessEngine::open(dir.path(), Some(crate::VaultKey::generate()?))?;
            let provider = engine
                .create_provider(
                    "Test OpenAI".to_owned(),
                    ProviderDialect::OpenAi,
                    "http://127.0.0.1:1/v1".to_owned(),
                    "test-chat-model".to_owned(),
                    "openai".to_owned(),
                    String::new(),
                    Some("test-key-value".to_owned()),
                )
                .await?;
            let thread = engine
                .create_thread(
                    None,
                    "Off-worker inspect".to_owned(),
                    ThreadMode::Act,
                    Some(provider.id.clone()),
                    Some("test-chat-model".to_owned()),
                )
                .await?;
            engine.storage().set_kv_meta(
                "agent.workspace_root".to_owned(),
                workspace.path().to_string_lossy().into_owned(),
            )?;
            let node = engine
                .append_node(
                    thread.id.clone(),
                    None,
                    NodeRole::User,
                    "Check responsiveness".to_owned(),
                    None,
                )
                .await?;

            let inspected = assert_future_runs_on_blocking_pool(
                engine.inspect_next_request(thread.id.clone(), "preview draft".to_owned()),
            )
            .await??;
            assert_eq!(inspected.model, "test-chat-model");
            assert!(
                inspected
                    .body_json
                    .contains("Keep async workers responsive.")
            );

            let exact = assert_future_runs_on_blocking_pool(engine.count_exact_tokens_for_branch(
                &thread.id,
                &node.id,
                "preview draft",
            ))
            .await?;
            assert!(exact.is_none());

            engine.shutdown().await?;
            Ok(())
        })
    }

    #[test]
    fn blocking_panic_maps_to_internal_error_drop_cancels_queued_job() -> TestResult {
        use std::sync::atomic::{AtomicBool, Ordering};

        run_with_single_blocking_thread(|| async {
            let panicked: BistreResult<()> = blocking(|| {
                std::panic::resume_unwind(Box::new("simulated blocking panic"));
            })
            .await;
            let err = panicked.err().ok_or("panicking blocking job must fail")?;
            assert_eq!(err.key, DiagnosticKey::InternalError);
            assert!(
                err.detail_code
                    .as_deref()
                    .is_some_and(|code| code.starts_with("blocking_task:"))
            );

            // Occupy the sole blocking thread, enqueue a second job, then drop its future before
            // the pool becomes free. The queued closure must never execute.
            let gate = test_util::BlockingPoolGate::acquire()?;
            let ran = Arc::new(AtomicBool::new(false));
            let ran_flag = Arc::clone(&ran);
            let queued = blocking(move || {
                ran_flag.store(true, Ordering::SeqCst);
                Ok(())
            });
            drop(queued);
            gate.release().await?;
            // Confirm the blocking pool is still healthy and flushed.
            let ok = blocking(|| Ok(7_u32)).await?;
            assert_eq!(ok, 7);
            assert!(!ran.load(Ordering::SeqCst));
            Ok(())
        })
    }
}
