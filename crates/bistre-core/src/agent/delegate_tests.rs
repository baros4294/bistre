use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::Duration;

use super::*;

#[test]
fn tasks_are_bounded() -> BistreResult<()> {
    assert!(parse_tasks(&json!({ "tasks": [] })).is_err());
    assert!(parse_tasks(&json!({ "tasks": ["a", "b", "c", "d"] })).is_err());
    assert!(parse_tasks(&json!({ "tasks": ["  "] })).is_err());
    let tasks = parse_tasks(&json!({ "tasks": [" find the parser ", "list docs"] }))?;
    assert_eq!(tasks, ["find the parser", "list docs"]);
    Ok(())
}

#[tokio::test]
async fn writer_semaphore_caps_concurrency_and_preserves_order() -> BistreResult<()> {
    for writer_cap in [1_usize, 2] {
        let sem = Arc::new(tokio::sync::Semaphore::new(writer_cap));
        let cancel = Arc::new(AtomicBool::new(false));
        let active = Arc::new(AtomicUsize::new(0));
        let peak = Arc::new(AtomicUsize::new(0));

        let futs = (0_usize..5).map(|idx| {
            let sem_c = Arc::clone(&sem);
            let cancel_c = Arc::clone(&cancel);
            let active_c = Arc::clone(&active);
            let peak_c = Arc::clone(&peak);
            async move {
                let _permit = acquire_writer_permit(Some(sem_c), &cancel_c).await?;
                let cur = active_c.fetch_add(1, Ordering::SeqCst) + 1;
                peak_c.fetch_max(cur, Ordering::SeqCst);
                let delay_ms = u64::try_from((5 - idx) * 10).unwrap_or(10);
                tokio::time::sleep(Duration::from_millis(delay_ms)).await;
                active_c.fetch_sub(1, Ordering::SeqCst);
                Ok::<usize, BistreError>(idx)
            }
        });

        let results: Vec<usize> = join_in_order(futs)
            .await
            .into_iter()
            .collect::<BistreResult<Vec<_>>>()?;
        assert_eq!(results, vec![0, 1, 2, 3, 4]);
        assert!(peak.load(Ordering::SeqCst) <= writer_cap);
        assert_eq!(active.load(Ordering::SeqCst), 0);
    }
    Ok(())
}

#[tokio::test]
async fn writer_permit_aborts_immediately_when_cancelled() -> BistreResult<()> {
    let sem = Arc::new(tokio::sync::Semaphore::new(1));
    let cancel = Arc::new(AtomicBool::new(false));
    let held = Arc::clone(&sem)
        .acquire_owned()
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "sem"))?;
    let started_work = Arc::new(AtomicBool::new(false));
    let started_c = Arc::clone(&started_work);
    let cancel_c = Arc::clone(&cancel);
    let sem_c = Arc::clone(&sem);

    let waiter = tokio::spawn(async move {
        let _permit = acquire_writer_permit(Some(sem_c), &cancel_c).await?;
        started_c.store(true, Ordering::SeqCst);
        Ok::<(), BistreError>(())
    });

    tokio::task::yield_now().await;
    cancel.store(true, Ordering::SeqCst);
    drop(held);

    let outcome = waiter
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "join"))?;
    assert!(outcome.is_err());
    assert!(!started_work.load(Ordering::SeqCst));
    Ok(())
}
