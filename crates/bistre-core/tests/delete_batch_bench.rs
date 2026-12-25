//! Release microbenchmark measuring `InProcessEngine::delete_thread`,
//! `InProcessEngine::delete_threads_batch`, and concurrent reader latency during batch deletes.
//!
//! Run in release mode:
//! `cargo test --release -p bistre-core --test delete_batch_bench -- --nocapture`

use std::io::Write as _;
use std::sync::mpsc::{self, RecvTimeoutError};
use std::time::{Duration, Instant};

use bistre_core::{InProcessEngine, VaultKey};
use bistre_protocol::{NodeRole, ThreadMode};
use bistre_storage::{ImportedNodeInput, ImportedThreadInput};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn report_ms(name: &str, samples_us: &mut [u128]) {
    samples_us.sort_unstable();
    let pct = |p: usize| -> f64 {
        let idx = samples_us.len().saturating_sub(1).saturating_mul(p) / 100;
        f64::from(u32::try_from(samples_us.get(idx).copied().unwrap_or(0)).unwrap_or(u32::MAX))
            / 1000.0
    };
    let mut out = std::io::stdout().lock();
    if writeln!(
        out,
        "[DELETE_BENCH] {name}: p50={:.3}ms p95={:.3}ms max={:.3}ms (n={})",
        pct(50),
        pct(95),
        pct(100),
        samples_us.len()
    )
    .is_err()
    {
        tracing::debug!("delete_batch_bench stdout closed");
    }
}

fn seed_thread(idx: usize) -> ImportedThreadInput {
    let mut prev = None;
    let nodes = (0..40_usize)
        .map(|i| {
            let oid = format!("s{idx}-n-{i:04}");
            let role = if i % 2 == 0 { NodeRole::User } else { NodeRole::Assistant };
            let node = ImportedNodeInput {
                old_id: oid.clone(),
                parent_old_id: prev.clone(),
                role,
                content: format!("Turn {i}: rust sqlite wal_checkpoint sepia folio 日本語インデックス needle_{i}."),
                provider_meta_json: None,
            };
            prev = Some(oid);
            node
        })
        .collect();
    ImportedThreadInput {
        title: format!("Seed {idx}"),
        mode: ThreadMode::Act,
        topic: "general".to_owned(),
        is_pinned: false,
        active_head_old_id: prev,
        nodes,
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "benchmark; run explicitly with --ignored"]
async fn bench_engine_delete_reader_latency() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(VaultKey::generate()?))?;
    engine
        .storage()
        .import_threads_atomic((0..10_usize).map(seed_thread).collect())?;
    let src_tid = engine
        .storage()
        .list_threads(None)?
        .first()
        .ok_or("missing seeded thread")?
        .id
        .clone();
    let src_leaf = engine
        .storage()
        .list_nodes(&src_tid)?
        .last()
        .ok_or("missing seeded leaf")?
        .id
        .clone();

    let n_single = if cfg!(debug_assertions) { 3 } else { 15 };
    let mut single_us = Vec::with_capacity(n_single);
    for _ in 0..n_single {
        let forked = engine.storage().fork_thread(&src_tid, &src_leaf, &[])?;
        let t0 = Instant::now();
        engine.delete_thread(forked.id).await?;
        single_us.push(t0.elapsed().as_micros());
    }
    report_ms("engine_delete_thread_40", &mut single_us);

    let (stop_tx, stop_rx) = mpsc::channel::<()>();
    let reader_storage = engine.storage();
    let reader_thread = std::thread::spawn(move || -> Vec<u128> {
        let mut read_us = Vec::new();
        loop {
            let t0 = Instant::now();
            if reader_storage.list_threads(None).is_ok() {
                read_us.push(t0.elapsed().as_micros());
            }
            if !matches!(
                stop_rx.recv_timeout(Duration::from_millis(1)),
                Err(RecvTimeoutError::Timeout)
            ) {
                break;
            }
        }
        read_us
    });

    let n_batch = if cfg!(debug_assertions) { 2 } else { 10 };
    let mut batch_us = Vec::with_capacity(n_batch);
    for _ in 0..n_batch {
        let mut ids = Vec::with_capacity(5);
        for _ in 0..5 {
            ids.push(engine.storage().fork_thread(&src_tid, &src_leaf, &[])?.id);
        }
        let t0 = Instant::now();
        let deleted = engine.delete_threads_batch(ids).await?;
        batch_us.push(t0.elapsed().as_micros());
        assert_eq!(deleted, 5);
    }

    drop(stop_tx);
    let mut read_us = reader_thread.join().map_err(|_| "reader thread panicked")?;
    report_ms("engine_delete_threads_batch_5x40", &mut batch_us);
    report_ms("concurrent_reader_list_threads", &mut read_us);
    assert_eq!(single_us.len(), n_single);
    assert_eq!(batch_us.len(), n_batch);
    assert_ne!(read_us.len(), 0);
    Ok(())
}
