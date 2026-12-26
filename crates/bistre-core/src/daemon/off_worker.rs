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

type ErasedBlockingJob = Box<dyn FnOnce() -> Box<dyn Any + Send> + Send>;

/// Future returned by [`off_worker`] and [`blocking`], avoiding per-closure async state machines.
pub(crate) struct OffWorkerFuture<T> {
    inner: tokio::task::JoinHandle<Box<dyn Any + Send>>,
    _marker: PhantomData<fn() -> T>,
}

impl<T: Send + 'static> Future for OffWorkerFuture<T> {
    type Output = BistreResult<T>;

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        match poll_erased_join(&mut self.inner, cx) {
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
    let storage = Arc::clone(storage);
    blocking(move || f(&storage))
}

/// Runs blocking work (file walks, file reads and writes) on the blocking pool.
pub(crate) fn blocking<T, F>(f: F) -> OffWorkerFuture<T>
where
    T: Send + 'static,
    F: FnOnce() -> BistreResult<T> + Send + 'static,
{
    let job: ErasedBlockingJob = Box::new(move || Box::new(f()) as Box<dyn Any + Send>);
    OffWorkerFuture {
        inner: spawn_blocking_erased(job),
        _marker: PhantomData,
    }
}

#[inline(never)]
fn spawn_blocking_erased(f: ErasedBlockingJob) -> tokio::task::JoinHandle<Box<dyn Any + Send>> {
    tokio::task::spawn_blocking(f)
}

#[inline(never)]
fn poll_erased_join(
    handle: &mut tokio::task::JoinHandle<Box<dyn Any + Send>>,
    cx: &mut Context<'_>,
) -> Poll<BistreResult<Box<dyn Any + Send>>> {
    match Pin::new(handle).poll(cx) {
        Poll::Pending => Poll::Pending,
        Poll::Ready(Ok(val)) => Poll::Ready(Ok(val)),
        Poll::Ready(Err(err)) => Poll::Ready(Err(map_blocking_join_err(&err))),
    }
}

fn downcast_result<T: Send + 'static>(raw: BistreResult<Box<dyn Any + Send>>) -> BistreResult<T> {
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

    fn spawn_yield_ticker(
        done: Arc<std::sync::atomic::AtomicBool>,
    ) -> (
        Arc<std::sync::atomic::AtomicUsize>,
        tokio::task::JoinHandle<()>,
    ) {
        let ticks = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let t_ticks = Arc::clone(&ticks);
        let handle = tokio::spawn(async move {
            while !done.load(std::sync::atomic::Ordering::Relaxed) {
                tokio::task::yield_now().await;
                t_ticks.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            }
        });
        (ticks, handle)
    }

    #[tokio::test(flavor = "current_thread")]
    async fn offloaded_rpcs_keep_worker_responsive() -> TestResult {
        use bistre_protocol::{NodeRole, SystemPowerEvent, ThreadMode};
        use std::sync::atomic::{AtomicBool, Ordering};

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

        let done = Arc::new(AtomicBool::new(false));
        let (ticks, ticker) = spawn_yield_ticker(Arc::clone(&done));
        let (threads, usage, breakdown, stats, runs, steps, memories, crons, window, power) = tokio::join!(
            engine.list_threads(None),
            engine.wallet_usage_by_purpose(0),
            engine.wallet_spend_breakdown(0),
            engine.storage_stats(),
            engine.list_agent_runs(None, false, 20),
            engine.list_run_steps("nonexistent-run".to_owned()),
            engine.list_memory_entries(None),
            engine.list_cron_jobs(),
            engine.list_nodes_window(thread.id.clone(), None, 50),
            engine.notify_power_event(SystemPowerEvent::DidResume),
        );
        let (threads, usage, breakdown, stats) = (threads?, usage?, breakdown?, stats?);
        let (runs, steps, memories, crons, window, power) =
            (runs?, steps?, memories?, crons?, window?, power?);
        engine.delete_thread(thread.id.clone()).await?;
        done.store(true, Ordering::Relaxed);
        ticker.await?;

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
        assert!(ticks.load(Ordering::Relaxed) >= 1);
        engine.shutdown().await?;
        Ok(())
    }

    #[tokio::test(flavor = "current_thread")]
    async fn offloaded_prompt_rpcs_keep_worker_responsive() -> TestResult {
        use bistre_protocol::{PromptLibraryCommand as Cmd, PromptScope, PromptTemplateRecord};
        use std::sync::atomic::{AtomicBool, Ordering};

        let dir = tempfile::tempdir()?;
        let engine = crate::InProcessEngine::open(dir.path(), None)?;
        let done = Arc::new(AtomicBool::new(false));
        let (ticks, ticker) = spawn_yield_ticker(Arc::clone(&done));
        let prompt = PromptTemplateRecord {
            id: String::new(),
            title: "Worker check".to_owned(),
            body: "Body".to_owned(),
            tags: Vec::new(),
            scope: PromptScope::User,
            is_builtin: false,
            is_hidden: false,
            usage_count: 0,
            created_at_ms: 0,
            updated_at_ms: 0,
        };
        let (prompts, cmd) = tokio::join!(
            engine.list_prompt_templates(Some(PromptScope::User), true),
            engine.prompt_library_command(Cmd::Save { prompt }),
        );
        let (prompts, cmd) = (prompts?, cmd?);
        done.store(true, Ordering::Relaxed);
        ticker.await?;

        let bistre_protocol::PromptLibraryResult::Saved { prompt: saved } = cmd else {
            return Err("expected Saved prompt library result".into());
        };
        assert_eq!(saved.title, "Worker check");
        assert!(
            prompts.is_empty() || prompts == [saved],
            "concurrent list must observe either pre-save or post-save state, got {prompts:?}"
        );
        assert!(ticks.load(Ordering::Relaxed) >= 1);
        engine.shutdown().await?;
        Ok(())
    }

    #[tokio::test(flavor = "current_thread")]
    async fn workspace_hooks_rpcs_keep_current_thread_worker_responsive() -> TestResult {
        use std::io::Write as _;
        use std::sync::atomic::{AtomicBool, Ordering};

        let dir = tempfile::tempdir()?;
        let workspace = tempfile::tempdir()?;
        let bistre_dir = workspace.path().join(".bistre");
        std::fs::create_dir_all(&bistre_dir)?;
        let hooks_json = r#"[{"event":"pre_tool_use","command":"echo ok"}]"#;
        std::fs::File::create(bistre_dir.join("hooks.json"))?.write_all(hooks_json.as_bytes())?;
        let root_str = workspace.path().to_string_lossy().into_owned();

        let engine = crate::InProcessEngine::open(dir.path(), None)?;

        let done = Arc::new(AtomicBool::new(false));
        let (ticks, ticker) = spawn_yield_ticker(Arc::clone(&done));
        let status = engine
            .workspace_hooks_status(root_str.clone())
            .await?
            .ok_or("expected workspace hooks status")?;
        done.store(true, Ordering::Relaxed);
        ticker.await?;
        assert!(!status.approved);
        assert!(ticks.load(Ordering::Relaxed) >= 1);

        let done2 = Arc::new(AtomicBool::new(false));
        let (ticks2, ticker2) = spawn_yield_ticker(Arc::clone(&done2));
        engine
            .approve_workspace_hooks(root_str.clone(), status.digest.clone())
            .await?;
        done2.store(true, Ordering::Relaxed);
        ticker2.await?;
        assert!(ticks2.load(Ordering::Relaxed) >= 1);

        let after = engine
            .workspace_hooks_status(root_str)
            .await?
            .ok_or("expected approved workspace hooks status")?;
        assert!(after.approved);
        engine.shutdown().await?;
        Ok(())
    }

    #[tokio::test(flavor = "current_thread")]
    async fn inspect_and_exact_token_count_keep_current_thread_worker_responsive() -> TestResult {
        use bistre_protocol::{NodeRole, ProviderDialect, ThreadMode};
        use std::io::Write as _;
        use std::sync::atomic::{AtomicBool, Ordering};

        let dir = tempfile::tempdir()?;
        let workspace = tempfile::tempdir()?;
        std::fs::File::create(workspace.path().join("AGENTS.md"))?
            .write_all(b"# Workspace Rules\nKeep async workers responsive.\n")?;

        let engine = crate::InProcessEngine::open(dir.path(), Some(crate::VaultKey::generate()?))?;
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

        let done = Arc::new(AtomicBool::new(false));
        let (ticks, ticker) = spawn_yield_ticker(Arc::clone(&done));
        let inspected = engine
            .inspect_next_request(thread.id.clone(), "preview draft".to_owned())
            .await?;
        done.store(true, Ordering::Relaxed);
        ticker.await?;
        assert_eq!(inspected.model, "test-chat-model");
        assert!(
            inspected
                .body_json
                .contains("Keep async workers responsive.")
        );
        assert!(ticks.load(Ordering::Relaxed) >= 1);

        let done2 = Arc::new(AtomicBool::new(false));
        let (ticks2, ticker2) = spawn_yield_ticker(Arc::clone(&done2));
        let exact = engine
            .count_exact_tokens_for_branch(&thread.id, &node.id, "preview draft")
            .await;
        done2.store(true, Ordering::Relaxed);
        ticker2.await?;
        assert!(exact.is_none());
        assert!(ticks2.load(Ordering::Relaxed) >= 1);

        engine.shutdown().await?;
        Ok(())
    }
}
