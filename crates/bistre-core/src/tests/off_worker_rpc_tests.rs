//! Verifies that blocking storage, settings, background-task, and request-inspection RPCs
//! offload work via `off_worker` helpers without starving Tokio async workers.

use std::future::Future;
use std::io::Write as _;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, mpsc};
use std::task::{Context, Poll, Waker};
use std::time::{Duration, Instant};

use bistre_protocol::{
    BistreResult, DiagnosticKey, NodeRole, ProviderDialect, ThreadMode, ToolRiskTier,
    lock_or_recover,
};
use serde_json::json;

use crate::tests::test_support::TEST_CHAT_MODEL;
use crate::{InProcessEngine, VaultKey};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn open_test_engine(dir: &std::path::Path) -> BistreResult<Arc<InProcessEngine>> {
    InProcessEngine::open(dir, Some(VaultKey::generate()?))
}

/// Proves `fut` dispatches onto Tokio's blocking pool by occupying the sole blocking thread of
/// a `current_thread` runtime and asserting the first poll returns `Poll::Pending` until the
/// async side releases the blocking pool.
pub(crate) fn assert_runs_on_blocking_pool<T, Fut>(
    make_fut: impl FnOnce() -> Fut,
) -> Result<T, Box<dyn std::error::Error>>
where
    Fut: Future<Output = T>,
{
    assert_runs_on_blocking_pool_with_check(make_fut, || Ok(()))
}

fn assert_runs_on_blocking_pool_with_check<T, Fut>(
    make_fut: impl FnOnce() -> Fut,
    while_blocked: impl FnOnce() -> TestResult,
) -> Result<T, Box<dyn std::error::Error>>
where
    Fut: Future<Output = T>,
{
    let rt = tokio::runtime::Builder::new_current_thread()
        .max_blocking_threads(1)
        .enable_all()
        .build()?;
    rt.block_on(async move {
        let (started_tx, started_rx) = mpsc::channel::<()>();
        let (release_tx, release_rx) = mpsc::channel::<()>();
        let blocker = tokio::task::spawn_blocking(move || {
            assert!(started_tx.send(()).is_ok(), "blocker must signal start");
            assert!(
                release_rx.recv_timeout(Duration::from_secs(5)).is_ok(),
                "async side must release blocking pool"
            );
        });
        started_rx.recv_timeout(Duration::from_secs(5))?;

        let mut fut = Box::pin(make_fut());
        let waker = Waker::noop();
        let mut cx = Context::from_waker(waker);
        let first_poll = Pin::as_mut(&mut fut).poll(&mut cx);
        let check_res = while_blocked();
        release_tx.send(())?;
        blocker.await?;
        check_res?;

        assert!(
            matches!(first_poll, Poll::Pending),
            "RPC completed inline on the async worker instead of offloading to the blocking pool"
        );
        Ok(fut.await)
    })
}

#[test]
fn storage_settings_and_bg_task_rpcs_offload_to_blocking_pool() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = open_test_engine(dir.path())?;
    let root = cap_std::fs::Dir::open_ambient_dir(dir.path(), cap_std::ambient_authority())?;
    root.create_dir_all("attachments")?;
    root.write("attachments/sample.txt", b"hello")?;

    let exported = assert_runs_on_blocking_pool(|| engine.export_settings_json())??;
    let parsed: serde_json::Value = serde_json::from_str(&exported)?;
    assert!(parsed.is_object());

    let imported_threads = assert_runs_on_blocking_pool(|| {
        engine.import_threads_json(
            r#"{"format_version":2,"exported_at_ms":1,"threads":[]}"#.to_owned(),
        )
    })??;
    assert_eq!(imported_threads, 0);

    let imported_settings =
        assert_runs_on_blocking_pool(|| engine.import_settings_json(exported.clone(), true))??;
    assert_ne!(imported_settings.locale, "");

    let reset = assert_runs_on_blocking_pool(|| engine.reset_user_settings())??;
    assert_ne!(reset.locale, "");

    let listed = assert_runs_on_blocking_pool(|| engine.list_storage_files())??;
    assert!(
        listed
            .iter()
            .any(|e| e.rel_path == "attachments/sample.txt")
    );

    let deleted = assert_runs_on_blocking_pool(|| {
        engine.delete_storage_file("attachments/sample.txt".to_owned())
    })??;
    assert!(deleted);

    let stale = std::time::SystemTime::now() - Duration::from_mins(11);
    root.write("attachments/orphan.txt", b"orphan-bytes")?;
    std::fs::File::options()
        .write(true)
        .open(dir.path().join("attachments/orphan.txt"))?
        .set_modified(stale)?;
    let freed = assert_runs_on_blocking_pool(|| engine.clean_unused_storage_files())??;
    assert!(freed >= 12);

    let bg_out = assert_runs_on_blocking_pool(|| {
        engine.get_background_task_output("nonexistent-task".to_owned())
    })??;
    assert!(bg_out.is_none());
    Ok(())
}

#[tokio::test(flavor = "current_thread")]
async fn settings_import_and_reset_revoke_approvals_only_on_success() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = open_test_engine(dir.path())?;
    let args = json!({"path": "README.md"});

    {
        let mut mem = lock_or_recover(&engine.thread_auto_approvals, "test_grant");
        assert!(mem.grant("t1", "read_file", &args, ToolRiskTier::Tier0ReadOnly, None));
    }

    // Invalid JSON must fail without revoking existing approvals.
    let err = engine
        .import_settings_json("{not valid json".to_owned(), false)
        .await
        .err()
        .ok_or("invalid settings json must fail")?;
    assert_eq!(err.key, DiagnosticKey::InvalidInput);
    assert!(
        lock_or_recover(&engine.thread_auto_approvals, "test_check").is_granted(
            "t1",
            "read_file",
            &args,
            None
        ),
        "failed import_settings_json must not revoke approvals"
    );

    // Valid import must revoke approvals after persisting.
    let exported = engine.export_settings_json().await?;
    let _imported = engine.import_settings_json(exported, true).await?;
    assert!(
        !lock_or_recover(&engine.thread_auto_approvals, "test_check").is_granted(
            "t1",
            "read_file",
            &args,
            None
        ),
        "successful import_settings_json must revoke approvals"
    );

    // Re-grant and confirm reset_user_settings revokes approvals.
    {
        let mut mem = lock_or_recover(&engine.thread_auto_approvals, "test_regrant");
        assert!(mem.grant("t1", "read_file", &args, ToolRiskTier::Tier0ReadOnly, None));
    }
    let _reset = engine.reset_user_settings().await?;
    assert!(
        !lock_or_recover(&engine.thread_auto_approvals, "test_check").is_granted(
            "t1",
            "read_file",
            &args,
            None
        ),
        "successful reset_user_settings must revoke approvals"
    );
    Ok(())
}

fn percentile_ms(samples_us: &[u128], pct: usize) -> f64 {
    if samples_us.is_empty() {
        return 0.0;
    }
    let mut sorted = samples_us.to_vec();
    sorted.sort_unstable();
    let idx = sorted.len().saturating_sub(1).saturating_mul(pct) / 100;
    let val = sorted.get(idx).copied().unwrap_or(0);
    f64::from(u32::try_from(val).unwrap_or(u32::MAX)) / 1000.0
}

async fn measure_async_timer_lag<F, Fut>(
    label: &str,
    workload: F,
) -> Result<(f64, Duration), Box<dyn std::error::Error>>
where
    F: FnOnce() -> Fut,
    Fut: Future<Output = TestResult>,
{
    let done = Arc::new(AtomicBool::new(false));
    let done_ticker = Arc::clone(&done);
    let ticker = tokio::spawn(async move {
        let mut lags_us = Vec::new();
        let interval = Duration::from_millis(2);
        while !done_ticker.load(Ordering::Relaxed) {
            let t0 = Instant::now();
            tokio::time::sleep(interval).await;
            let elapsed = t0.elapsed();
            let lag = elapsed.saturating_sub(interval);
            lags_us.push(lag.as_micros());
        }
        lags_us
    });

    let t_start = Instant::now();
    workload().await?;
    let total = t_start.elapsed();
    done.store(true, Ordering::Relaxed);
    let lags_us = ticker.await?;
    let p50 = percentile_ms(&lags_us, 50);
    let p95 = percentile_ms(&lags_us, 95);
    let max_ms = percentile_ms(&lags_us, 100);
    let mut out = std::io::stdout().lock();
    if writeln!(
        out,
        "[OFF_WORKER_BENCH] {label}: wall={:.1}ms p50_lag={p50:.2}ms p95_lag={p95:.2}ms max_lag={max_ms:.2}ms (ticks={})",
        total.as_secs_f64() * 1000.0,
        lags_us.len()
    )
    .is_err()
    {
        tracing::debug!("bench stdout closed");
    }
    Ok((max_ms, total))
}

async fn seed_inspect_engine(
    dir: &std::path::Path,
) -> Result<(Arc<InProcessEngine>, String), Box<dyn std::error::Error>> {
    let engine = open_test_engine(dir)?;
    let prov = engine
        .create_provider(
            "BenchLocal".to_owned(),
            ProviderDialect::CustomOpenAi,
            "http://127.0.0.1:9/v1".to_owned(),
            TEST_CHAT_MODEL.to_owned(),
            "openai".to_owned(),
            String::new(),
            Some("test-key".to_owned()),
        )
        .await?;
    let thread = engine
        .create_thread(None, "InspectBench".to_owned(), ThreadMode::Act, None, None)
        .await?;
    engine
        .update_thread(
            thread.id.clone(),
            bistre_protocol::ThreadPatch {
                provider_id_override: Some(Some(prov.id)),
                model_id_override: Some(Some(TEST_CHAT_MODEL.to_owned())),
                ..bistre_protocol::ThreadPatch::default()
            },
        )
        .await?;
    engine.storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "Inspect seed".to_owned(),
        None,
    )?;
    Ok((engine, thread.id))
}

#[test]
fn two_worker_runtime_avoids_stalls_during_storage_gc_and_request_inspect() -> TestResult {
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()?;
    rt.block_on(async {
        // Part A: clean_unused_storage_files across two concurrent calls on a 2-worker runtime.
        let gc_dir_one = tempfile::tempdir()?;
        let gc_dir_two = tempfile::tempdir()?;
        let gc_eng_one = open_test_engine(gc_dir_one.path())?;
        let gc_eng_two = open_test_engine(gc_dir_two.path())?;
        let stale = std::time::SystemTime::now() - Duration::from_mins(11);
        for dir in [gc_dir_one.path(), gc_dir_two.path()] {
            let root = cap_std::fs::Dir::open_ambient_dir(dir, cap_std::ambient_authority())?;
            root.create_dir_all("attachments")?;
            for i in 0..2_500_u32 {
                let rel = format!("attachments/orphan_{i:04}.tmp");
                root.write(&rel, b"junk-data")?;
                std::fs::File::options()
                    .write(true)
                    .open(dir.join(rel))?
                    .set_modified(stale)?;
            }
        }
        let (gc_max_lag_ms, gc_wall) = measure_async_timer_lag("clean_unused_storage_files", || async {
            let first = tokio::spawn({
                let e = Arc::clone(&gc_eng_one);
                async move { e.clean_unused_storage_files().await }
            });
            let second = tokio::spawn({
                let e = Arc::clone(&gc_eng_two);
                async move { e.clean_unused_storage_files().await }
            });
            let (r1, r2) = tokio::join!(first, second);
            assert!(r1?? > 0);
            assert!(r2?? > 0);
            Ok(())
        })
        .await?;

        // Part B: inspect_next_request with a large draft on a 2-worker runtime.
        let inspect_dir_one = tempfile::tempdir()?;
        let inspect_dir_two = tempfile::tempdir()?;
        let (inspect_eng_one, inspect_tid_one) = seed_inspect_engine(inspect_dir_one.path()).await?;
        let (inspect_eng_two, inspect_tid_two) = seed_inspect_engine(inspect_dir_two.path()).await?;
        let big_draft = "Draft line with \"quotes\" & escaping.\n".repeat(100_000);
        let (inspect_max_lag_ms, inspect_wall) =
            measure_async_timer_lag("inspect_next_request", || async {
                let mut handles = Vec::new();
                for (eng, tid) in [
                    (Arc::clone(&inspect_eng_one), inspect_tid_one.clone()),
                    (Arc::clone(&inspect_eng_two), inspect_tid_two.clone()),
                    (Arc::clone(&inspect_eng_one), inspect_tid_one.clone()),
                    (Arc::clone(&inspect_eng_two), inspect_tid_two.clone()),
                ] {
                    let draft = big_draft.clone();
                    handles.push(tokio::spawn(async move {
                        eng.inspect_next_request(tid, draft).await
                    }));
                }
                for h in handles {
                    assert_ne!(h.await??.body_json, "");
                }
                Ok(())
            })
            .await?;

        let gc_wall_ms = gc_wall.as_secs_f64() * 1000.0;
        let inspect_wall_ms = inspect_wall.as_secs_f64() * 1000.0;
        assert!(
            gc_max_lag_ms < (gc_wall_ms * 0.5).max(40.0),
            "clean_unused_storage_files stalled async workers: max_lag={gc_max_lag_ms:.2}ms wall={gc_wall_ms:.1}ms"
        );
        assert!(
            inspect_max_lag_ms < (inspect_wall_ms * 0.5).max(40.0),
            "inspect_next_request stalled async workers: max_lag={inspect_max_lag_ms:.2}ms wall={inspect_wall_ms:.1}ms"
        );
        Ok(())
    })
}

static LIVE_ATTACHMENT_QUERY_COUNTS: std::sync::LazyLock<
    std::sync::Mutex<std::collections::HashMap<std::path::PathBuf, usize>>,
> = std::sync::LazyLock::new(|| std::sync::Mutex::new(std::collections::HashMap::new()));

pub(crate) fn record_live_attachment_query(db_path: &std::path::Path) {
    let mut counts = lock_or_recover(&LIVE_ATTACHMENT_QUERY_COUNTS, "live_att_query_counts");
    *counts.entry(db_path.to_path_buf()).or_insert(0) += 1;
}

fn live_attachment_query_count(db_path: &std::path::Path) -> usize {
    lock_or_recover(&LIVE_ATTACHMENT_QUERY_COUNTS, "live_att_query_counts")
        .get(db_path)
        .copied()
        .unwrap_or(0)
}

struct SeededBatchAttachments {
    delete_ids: Vec<String>,
    shared_fb: std::path::PathBuf,
    unique_dirs: Vec<std::path::PathBuf>,
}

fn seed_batch_delete_attachments(
    engine: &InProcessEngine,
    dir: &std::path::Path,
    shared_hex: &str,
    unique_hexes: &[&str],
) -> Result<SeededBatchAttachments, Box<dyn std::error::Error>> {
    let add_att = |tid: &str, hex: &str| {
        engine.storage.append_node(
            tid.to_owned(),
            None,
            NodeRole::User,
            "attachment".to_owned(),
            Some(format!(
                r#"{{"attachments":[{{"id":"a","name":"f.pdf","mime_type":"application/pdf","size_bytes":10,"blake3_hex":"{hex}","blob_rel_path":"attachments/{hex}.pdf","extracted_text":null,"inline_text":false}}]}}"#
            )),
        )
    };
    let att_dir = dir.join("attachments");
    let make_fb =
        |hex: &str, body: &[u8]| -> Result<std::path::PathBuf, Box<dyn std::error::Error>> {
            let fb = att_dir.join(format!("fallback_{hex}"));
            std::fs::create_dir_all(&fb)?;
            bistre_protocol::atomic_write_bytes(&fb.join("page1.png"), body)?;
            Ok(fb)
        };

    let keep = engine
        .storage
        .create_thread(None, "KeepShared", ThreadMode::Act, None, None)?;
    add_att(&keep.id, shared_hex)?;
    let shared_fb = make_fb(shared_hex, b"shared")?;

    let mut delete_ids = Vec::with_capacity(unique_hexes.len());
    let mut unique_dirs = Vec::with_capacity(unique_hexes.len());
    for (idx, hex) in unique_hexes.iter().enumerate() {
        let t = engine.storage.create_thread(
            None,
            &format!("BatchDel {idx}"),
            ThreadMode::Act,
            None,
            None,
        )?;
        add_att(&t.id, hex)?;
        add_att(&t.id, shared_hex)?;
        unique_dirs.push(make_fb(hex, b"unique")?);
        delete_ids.push(t.id);
    }
    Ok(SeededBatchAttachments {
        delete_ids,
        shared_fb,
        unique_dirs,
    })
}

#[test]
fn delete_threads_batch_offloads_to_blocking_pool_and_queries_live_attachments_once() -> TestResult
{
    let dir = tempfile::tempdir()?;
    let engine = open_test_engine(dir.path())?;
    let unique_hexes = ["1111222233334444", "5555666677778888", "9999aaaabbbbcccc"];
    let SeededBatchAttachments {
        delete_ids,
        shared_fb,
        unique_dirs,
    } = seed_batch_delete_attachments(&engine, dir.path(), "a1b2c3d4e5f60718", &unique_hexes)?;

    let before_queries = live_attachment_query_count(engine.storage.db_path());
    let first_id = delete_ids.first().ok_or("missing first delete id")?.clone();
    let deleted = assert_runs_on_blocking_pool_with_check(
        || engine.delete_threads_batch(delete_ids),
        || {
            assert!(
                engine.storage.get_thread(&first_id)?.is_some(),
                "storage deletion must not run inline on the async worker"
            );
            Ok(())
        },
    )??;

    assert_eq!(deleted, 3);
    assert!(engine.storage.get_thread(&first_id)?.is_none());
    assert!(std::fs::metadata(&shared_fb).is_ok());
    for fb in &unique_dirs {
        assert!(matches!(
            std::fs::metadata(fb),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound
        ));
    }
    let after_queries = live_attachment_query_count(engine.storage.db_path());
    assert_eq!(
        after_queries.saturating_sub(before_queries),
        1,
        "multi-thread batch must query live attachment references at most once"
    );
    Ok(())
}

#[test]
fn replay_ring_miss_uses_blocking_pool() -> TestResult {
    let dir = tempfile::tempdir()?;
    {
        let seeded = open_test_engine(dir.path())?;
        for i in 0..5_u32 {
            seeded.storage.append_engine_event_log(
                None,
                &bistre_protocol::EngineEvent::DiagnosticRaised {
                    key: DiagnosticKey::ProviderStreamInterrupted,
                    detail_code: Some(format!("persisted_{i}")),
                },
            )?;
        }
    }
    // Reopen so the in-memory replay ring is empty while SQLite has persisted rows.
    let engine = open_test_engine(dir.path())?;
    let replayed = assert_runs_on_blocking_pool(|| engine.replay_events_after(0, 200))??;
    assert_eq!(replayed.len(), 5);
    assert_eq!(replayed.first().map(|r| r.cursor), Some(1));
    assert_eq!(replayed.last().map(|r| r.cursor), Some(5));
    Ok(())
}

#[test]
fn two_worker_ring_miss_avoids_stalls() -> TestResult {
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()?;
    rt.block_on(async {
        let dir_one = tempfile::tempdir()?;
        let dir_two = tempfile::tempdir()?;
        for dir in [dir_one.path(), dir_two.path()] {
            let seeded = open_test_engine(dir)?;
            for i in 0..400_u32 {
                seeded.storage.append_engine_event_log(
                    None,
                    &bistre_protocol::EngineEvent::DiagnosticRaised {
                        key: DiagnosticKey::ProviderStreamInterrupted,
                        detail_code: Some(format!("miss_{i}")),
                    },
                )?;
            }
        }
        let eng_one = open_test_engine(dir_one.path())?;
        let eng_two = open_test_engine(dir_two.path())?;

        let (max_lag_ms, wall) =
            measure_async_timer_lag("replay_events_after_ring_miss", || async {
                let mut handles = Vec::new();
                for eng in [
                    Arc::clone(&eng_one),
                    Arc::clone(&eng_two),
                    Arc::clone(&eng_one),
                    Arc::clone(&eng_two),
                ] {
                    handles.push(tokio::spawn(async move {
                        for _ in 0..25_u32 {
                            let records = eng.replay_events_after(0, 400).await?;
                            assert_eq!(records.len(), 400);
                        }
                        Ok::<(), bistre_protocol::BistreError>(())
                    }));
                }
                for h in handles {
                    h.await??;
                }
                Ok(())
            })
            .await?;

        let wall_ms = wall.as_secs_f64() * 1000.0;
        assert!(
            max_lag_ms < (wall_ms * 0.5).max(40.0),
            "ring-miss replay_events_after stalled async workers: max_lag={max_lag_ms:.2}ms wall={wall_ms:.1}ms"
        );
        Ok(())
    })
}

#[tokio::test(flavor = "current_thread")]
async fn settings_import_origin_change_deletes_stale_mcp_bearer_token() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = open_test_engine(dir.path())?;
    let mut srv = crate::mcp::McpServerConfig {
        id: "s1".to_owned(),
        name: "Server One".to_owned(),
        transport: "http".to_owned(),
        command: String::new(),
        args: Vec::new(),
        url: "https://a.example/mcp".to_owned(),
        enabled: true,
        env: std::collections::BTreeMap::new(),
        env_secret_keys: Vec::new(),
        auth_mode: "bearer".to_owned(),
    };
    engine
        .set_kv_meta(
            "agent.mcp_servers".to_owned(),
            serde_json::to_string(&vec![srv.clone()])?,
        )
        .await?;
    let token_key = crate::mcp::bearer_vault_key("s1");
    engine.vault.put(&token_key, b"bearer-secret-for-a")?;
    assert!(engine.vault.contains(&token_key)?);

    let exported = engine.export_settings_json().await?;
    let mut bundle: serde_json::Value = serde_json::from_str(&exported)?;
    srv.url = "https://b.example/mcp".to_owned();
    let agent_obj = bundle
        .get_mut("agent")
        .and_then(serde_json::Value::as_object_mut)
        .ok_or("missing agent object in exported settings")?;
    agent_obj.insert("mcp_servers".to_owned(), serde_json::to_value(vec![srv])?);

    let _imported = engine
        .import_settings_json(serde_json::to_string(&bundle)?, true)
        .await?;
    assert!(
        !engine.vault.contains(&token_key)?,
        "changing MCP server origin on import must delete stale vault bearer token"
    );
    Ok(())
}
