use super::*;
use crate::client::{daemon_ipc_endpoint, data_dir_instance_key};

type TestResult = Result<(), Box<dyn std::error::Error>>;

/// Tokio's 1 ms timer wheel rounds sleeps up by at most one tick to never wake early.
const WHEEL_SLACK: Duration = Duration::from_millis(1);

fn assert_within_wheel_tick(actual: Duration, expected: Duration, label: &str) {
    assert!(
        actual >= expected && actual <= expected + WHEEL_SLACK,
        "{label}: expected {expected:?}..={:?}, got {actual:?}",
        expected + WHEEL_SLACK
    );
}

#[test]
fn single_instance_lock_isolates_dirs() -> TestResult {
    let dir_a = tempfile::tempdir()?;
    let dir_b = tempfile::tempdir()?;
    assert_ne!(
        data_dir_instance_key(dir_a.path()),
        data_dir_instance_key(dir_b.path())
    );
    assert_ne!(
        daemon_ipc_endpoint(dir_a.path()),
        daemon_ipc_endpoint(dir_b.path())
    );

    let lock_a = WriterLock::try_acquire(dir_a.path())?;
    assert!(lock_a.is_some(), "first acquisition on dir_a succeeds");
    let lock_b = WriterLock::try_acquire(dir_b.path())?;
    assert!(
        lock_b.is_some(),
        "distinct dir_b coexists without colliding"
    );

    let sub = dir_a.path().join("sub");
    std::fs::create_dir_all(&sub)?;
    let alias_a = sub.join("..");
    assert_eq!(
        data_dir_instance_key(&alias_a),
        data_dir_instance_key(dir_a.path())
    );
    assert!(
        WriterLock::try_acquire(&alias_a)?.is_none(),
        "duplicate lock via non-canonical alias of dir_a must be blocked"
    );
    drop(lock_a);
    drop(lock_b);
    assert!(
        WriterLock::try_acquire(dir_a.path())?.is_some(),
        "releasing lock_a allows re-acquisition"
    );
    Ok(())
}

#[tokio::test]
async fn startup_lock_try_acquire_and_timeout_handle_contention() -> TestResult {
    let dir = tempfile::tempdir()?;
    let held = StartupLock::try_acquire(dir.path())?;
    assert!(held.is_some(), "initial StartupLock::try_acquire succeeds");
    assert!(
        StartupLock::try_acquire(dir.path())?.is_none(),
        "contended StartupLock::try_acquire returns None"
    );

    let Err(err) = StartupLock::acquire_async_with_timeout(
        dir.path().to_path_buf(),
        Duration::from_millis(25),
    )
    .await
    else {
        return Err("contended acquire_async_with_timeout must fail closed".into());
    };
    assert_eq!(err.key, DiagnosticKey::StorageBusy);
    assert_eq!(err.detail_code.as_deref(), Some("startup_lock_timeout"));

    drop(held);
    let recovered = StartupLock::acquire_async_with_timeout(
        dir.path().to_path_buf(),
        Duration::from_millis(25),
    )
    .await?;
    drop(recovered);
    Ok(())
}

#[test]
fn lock_files_reject_directory_at_lock_path() -> TestResult {
    let dir = tempfile::tempdir()?;
    std::fs::create_dir(dir.path().join("daemon.lock"))?;
    std::fs::create_dir(dir.path().join("daemon.start.lock"))?;

    let Err(writer_err) = WriterLock::try_acquire(dir.path()) else {
        return Err("directory at daemon.lock must fail closed".into());
    };
    assert_eq!(writer_err.detail_code.as_deref(), Some("lock_path_unsafe"));

    let Err(startup_err) = StartupLock::try_acquire(dir.path()) else {
        return Err("directory at daemon.start.lock must fail closed".into());
    };
    assert_eq!(startup_err.detail_code.as_deref(), Some("lock_path_unsafe"));
    Ok(())
}

#[cfg(unix)]
#[test]
fn lock_files_reject_symlink_and_blocked_endpoint_fails_closed() -> TestResult {
    use std::os::unix::fs::symlink;

    let dir = tempfile::tempdir()?;
    let target = dir.path().join("target.txt");
    drop(std::fs::File::create(&target)?);
    symlink(&target, dir.path().join("daemon.lock"))?;

    let Err(err) = WriterLock::try_acquire(dir.path()) else {
        return Err("symlink at daemon.lock must fail closed".into());
    };
    assert_eq!(err.detail_code.as_deref(), Some("lock_path_unsafe"));

    assert!(!is_unix_endpoint_blocked_sync(
        &dir.path().join("missing.sock")
    ));
    assert!(is_unix_endpoint_blocked_sync(&target));
    assert!(is_unix_endpoint_blocked_sync(&target.join("nested.sock")));
    Ok(())
}

#[tokio::test]
async fn poll_until_some_doubles_caps_and_clamps_to_deadline() {
    tokio::time::pause();
    let start = tokio::time::Instant::now();
    let mut probe_times = Vec::new();

    let result: Option<u32> =
        poll_until_some(PollBackoff::FAST, Duration::from_millis(150), || {
            probe_times.push(start.elapsed());
            async { None }
        })
        .await;

    assert_eq!(result, None);
    assert_within_wheel_tick(start.elapsed(), Duration::from_millis(150), "total elapsed");
    assert_eq!(probe_times.len(), 7);
    assert_eq!(probe_times.first().copied(), Some(Duration::ZERO));

    let gaps: Vec<Duration> = probe_times
        .windows(2)
        .filter_map(|w| Some(w.get(1)?.saturating_sub(*w.first()?)))
        .collect();
    let expected_full_steps = [
        Duration::from_millis(5),
        Duration::from_millis(10),
        Duration::from_millis(20),
        Duration::from_millis(40),
        Duration::from_millis(50),
    ];
    for (gap, expected) in gaps.iter().zip(expected_full_steps) {
        assert_within_wheel_tick(*gap, expected, "backoff step");
    }
    let final_gap = gaps.last().copied().unwrap_or(Duration::MAX);
    assert!(
        final_gap < Duration::from_millis(30),
        "final sleep must be clamped to remaining budget, got {final_gap:?}"
    );
}

#[tokio::test]
async fn poll_until_some_runs_final_probe_at_clamped_deadline() {
    tokio::time::pause();
    let start = tokio::time::Instant::now();
    let mut attempts = 0_u32;

    let result = poll_until_some(PollBackoff::FAST, Duration::from_millis(12), || {
        attempts += 1;
        let elapsed = start.elapsed();
        async move { (elapsed >= Duration::from_millis(12)).then_some(elapsed) }
    })
    .await;

    assert_eq!(attempts, 3);
    assert!(result.is_some(), "final probe at deadline must execute");
    if let Some(matched_at) = result {
        assert_within_wheel_tick(matched_at, Duration::from_millis(12), "final probe time");
    }
    assert_within_wheel_tick(start.elapsed(), Duration::from_millis(12), "total elapsed");
}

#[tokio::test]
async fn poll_until_some_zero_limit_probes_once_without_sleeping() {
    tokio::time::pause();
    let start = tokio::time::Instant::now();
    let mut attempts = 0_u32;

    let result: Option<u32> = poll_until_some(PollBackoff::SHUTDOWN, Duration::ZERO, || {
        attempts += 1;
        async { None }
    })
    .await;

    assert_eq!(result, None);
    assert_eq!(attempts, 1);
    assert_eq!(start.elapsed(), Duration::ZERO);
}

#[tokio::test]
async fn wait_until_respects_want_and_exact_deadline() {
    tokio::time::pause();
    let start = tokio::time::Instant::now();
    let mut calls = 0_u32;

    let matched = wait_until(
        Duration::from_millis(20),
        || {
            calls += 1;
            let ready = calls >= 3;
            async move { !ready }
        },
        false,
    )
    .await;

    assert!(matched);
    assert_eq!(calls, 3);
    assert!(
        start.elapsed() >= Duration::from_millis(15)
            && start.elapsed() <= Duration::from_millis(17),
        "expected 5 ms + 10 ms backoff, got {:?}",
        start.elapsed()
    );

    let miss_start = tokio::time::Instant::now();
    let timed_out = wait_until(Duration::from_millis(12), || async { false }, true).await;
    assert!(!timed_out);
    assert_within_wheel_tick(
        miss_start.elapsed(),
        Duration::from_millis(12),
        "wait_until timeout",
    );
}

#[tokio::test]
async fn wait_for_daemon_stop_waits_for_writer_lock_release_and_respects_limit() -> TestResult {
    tokio::time::pause();
    let dir = tempfile::tempdir()?;
    let endpoint = daemon_ipc_endpoint(dir.path());

    assert!(
        wait_for_daemon_stop(
            &endpoint,
            None,
            PollBackoff::FAST,
            Duration::from_millis(50)
        )
        .await,
        "absent daemon with no data_dir stops immediately"
    );

    let lock = WriterLock::try_acquire(dir.path())?;
    assert!(lock.is_some(), "test must acquire writer lock");

    let hold_start = tokio::time::Instant::now();
    let stopped_while_held = wait_for_daemon_stop(
        &endpoint,
        Some(dir.path()),
        PollBackoff::SHUTDOWN,
        Duration::from_millis(60),
    )
    .await;
    assert!(
        !stopped_while_held,
        "held writer lock must block stop completion"
    );
    assert_within_wheel_tick(
        hold_start.elapsed(),
        Duration::from_millis(60),
        "wait_for_daemon_stop clamped deadline",
    );

    let release_start = tokio::time::Instant::now();
    let releaser = crate::task_spawn::spawn_erased(async move {
        tokio::time::sleep(Duration::from_millis(30)).await;
        drop(lock);
    });
    let stopped_after_release = wait_for_daemon_stop(
        &endpoint,
        Some(dir.path()),
        PollBackoff::FAST,
        Duration::from_millis(100),
    )
    .await;
    releaser.await?;

    assert!(stopped_after_release);
    assert!(
        release_start.elapsed() >= Duration::from_millis(30)
            && release_start.elapsed() <= Duration::from_millis(45),
        "expected stop shortly after 30 ms lock release, got {:?}",
        release_start.elapsed()
    );
    Ok(())
}
