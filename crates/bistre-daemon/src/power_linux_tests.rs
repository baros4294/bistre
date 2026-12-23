use super::*;

#[test]
fn maps_logind_prepare_for_sleep_booleans_to_power_events() {
    assert_eq!(map_prepare_for_sleep(true), SystemPowerEvent::WillSuspend);
    assert_eq!(map_prepare_for_sleep(false), SystemPowerEvent::DidResume);
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn pre_cancelled_sleep_watcher_exits_immediately() -> Result<(), Box<dyn std::error::Error>> {
    let coordinator = PowerCoordinator::new(Arc::new(bistre_core::power::NoopPowerGuardBackend));
    let (stop_tx, stop_rx) = watch::channel(true);
    let task = spawn_linux_sleep_watcher(coordinator, stop_rx);
    tokio::time::timeout(Duration::from_millis(200), task).await??;
    assert!(*stop_tx.borrow());
    Ok(())
}

#[test]
fn ac_power_reports_online_when_any_mains_node_is_online() {
    assert!(any_mains_online(["0\n", "1\n"]));
    assert!(any_mains_online(["1", "0"]));
    assert!(any_mains_online(["0", " 1 \n"]));
    assert!(!any_mains_online(["0", "0"]));
    assert!(!any_mains_online(["0\n", ""]));
    assert!(any_mains_online(Vec::<&str>::new()));
}

#[cfg(target_os = "linux")]
#[test]
fn linux_power_guard_degrades_on_logind_error_and_drops_fd_on_release()
-> Result<(), Box<dyn std::error::Error>> {
    let degraded =
        LinuxPowerGuard::with_inhibit(|_| Err(BistreError::new(DiagnosticKey::PowerGuardDegraded)));
    let err = degraded
        .acquire(PowerLeasePolicy::default(), "active run")
        .err()
        .ok_or("expected PowerGuardDegraded")?;
    assert_eq!(err.key, DiagnosticKey::PowerGuardDegraded);
    assert!(!degraded.acquire(
        PowerLeasePolicy {
            keep_awake_while_running: false,
            windows_keep_awake_on_battery: false,
        },
        "disabled",
    )?);

    let guard = LinuxPowerGuard::with_inhibit(|_| {
        let (a, _b) = std::os::unix::net::UnixStream::pair()
            .map_err(|_| BistreError::new(DiagnosticKey::PowerGuardDegraded))?;
        Ok(OwnedFd::from(std::os::fd::OwnedFd::from(a)))
    });
    assert!(guard.acquire(PowerLeasePolicy::default(), "active run")?);
    assert!(lock_or_recover(&guard.holder, "holder").is_some());
    guard.release();
    assert!(lock_or_recover(&guard.holder, "holder").is_none());
    Ok(())
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn linux_power_guard_sync_acquire_does_not_panic_in_current_thread_runtime() {
    let guard = LinuxPowerGuard::new();
    let outcome = guard.acquire(PowerLeasePolicy::default(), "runtime check");
    assert!(
        outcome.is_ok()
            || matches!(
                outcome,
                Err(ref err) if err.key == DiagnosticKey::PowerGuardDegraded
            )
    );
    guard.release();
}

#[cfg(target_os = "linux")]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn linux_power_guard_sync_acquire_does_not_panic_in_multi_thread_runtime() {
    let guard = LinuxPowerGuard::new();
    let outcome = guard.acquire(PowerLeasePolicy::default(), "runtime check");
    assert!(
        outcome.is_ok()
            || matches!(
                outcome,
                Err(ref err) if err.key == DiagnosticKey::PowerGuardDegraded
            )
    );
    guard.release();
}
