use std::sync::Arc;
use std::sync::atomic::{AtomicIsize, Ordering};

use super::*;

#[derive(Debug, Default)]
struct MockState {
    created: Vec<String>,
    set_calls: Vec<(isize, i32)>,
    clear_calls: Vec<(isize, i32)>,
    closed: Vec<isize>,
}

#[derive(Debug)]
struct MockPowerOps {
    next_handle: AtomicIsize,
    fail_create: bool,
    fail_sys: bool,
    fail_exec: bool,
    ac_status: Option<u8>,
    state: Arc<Mutex<MockState>>,
}

impl MockPowerOps {
    fn new() -> (Self, Arc<Mutex<MockState>>) {
        let state = Arc::new(Mutex::new(MockState::default()));
        (
            Self {
                next_handle: AtomicIsize::new(100),
                fail_create: false,
                fail_sys: false,
                fail_exec: false,
                ac_status: Some(1),
                state: Arc::clone(&state),
            },
            state,
        )
    }
}

impl Win32PowerOps for MockPowerOps {
    fn create_request(&self, reason: &str) -> Option<isize> {
        lock_or_recover(&self.state, "mock")
            .created
            .push(reason.to_owned());
        if self.fail_create {
            None
        } else {
            Some(self.next_handle.fetch_add(1, Ordering::SeqCst))
        }
    }

    fn set_request(&self, handle: isize, kind: i32, active: bool) -> bool {
        let mut st = lock_or_recover(&self.state, "mock");
        if !active {
            st.clear_calls.push((handle, kind));
            return true;
        }
        st.set_calls.push((handle, kind));
        match kind {
            REQ_SYSTEM => !self.fail_sys,
            REQ_EXECUTION => !self.fail_exec,
            _ => true,
        }
    }

    fn close_handle(&self, handle: isize) {
        lock_or_recover(&self.state, "mock").closed.push(handle);
    }

    fn ac_line_status(&self) -> Option<u8> {
        self.ac_status
    }
}

fn policy(keep_awake_while_running: bool, windows_keep_awake_on_battery: bool) -> PowerLeasePolicy {
    PowerLeasePolicy {
        keep_awake_while_running,
        windows_keep_awake_on_battery,
    }
}

#[test]
fn acquire_disabled_policy_is_noop() -> BistreResult<()> {
    let (ops, state) = MockPowerOps::new();
    let guard = Win32PowerGuardCore::with_ops(ops);
    assert_eq!(guard.platform_name(), "windows");
    assert!(!guard.acquire(policy(false, false), "idle")?);
    assert_eq!(lock_or_recover(&state, "mock").created.len(), 0);
    Ok(())
}

#[test]
fn acquire_and_release_manage_handles_and_display_override() -> BistreResult<()> {
    let (ops, state) = MockPowerOps::new();
    let guard = Win32PowerGuardCore::with_ops(ops);
    assert!(guard.acquire(policy(true, false), "run-1")?);
    // Re-acquiring with battery display override releases handle 100 and opens handle 101.
    assert!(guard.acquire(policy(true, true), "run-2")?);
    drop(guard);

    let st = lock_or_recover(&state, "mock");
    assert_eq!(st.created, vec!["run-1", "run-2"]);
    assert_eq!(st.closed, vec![100, 101]);
    assert!(st.set_calls.contains(&(101, REQ_DISPLAY)));
    assert!(!st.clear_calls.contains(&(100, REQ_DISPLAY)));
    assert!(st.clear_calls.contains(&(101, REQ_DISPLAY)));
    Ok(())
}

#[test]
fn acquire_degrades_on_create_or_total_set_failure() {
    let (mut ops, _) = MockPowerOps::new();
    ops.fail_create = true;
    let guard = Win32PowerGuardCore::with_ops(ops);
    assert!(matches!(
        guard.acquire(policy(true, false), "fail-create"),
        Err(err) if err.key == DiagnosticKey::PowerGuardDegraded
    ));

    let (mut ops2, state2) = MockPowerOps::new();
    ops2.fail_sys = true;
    ops2.fail_exec = true;
    let guard2 = Win32PowerGuardCore::with_ops(ops2);
    assert!(matches!(
        guard2.acquire(policy(true, false), "fail-set"),
        Err(err) if err.key == DiagnosticKey::PowerGuardDegraded
    ));
    assert_eq!(lock_or_recover(&state2, "mock").closed, vec![100]);
}

#[test]
fn ac_status_suspend_events_and_endsession_drain_behave_deterministically() {
    for (status, expected) in [
        (Some(0), false),
        (Some(1), true),
        (Some(255), true),
        (None, true),
    ] {
        let (mut ops, _) = MockPowerOps::new();
        ops.ac_status = status;
        let guard = Win32PowerGuardCore::with_ops(ops);
        assert_eq!(guard.is_on_ac_power(), expected);
    }

    assert_eq!(
        classify_suspend_event(WIN32_PBT_APMSUSPEND),
        Some(SystemPowerEvent::WillSuspend)
    );
    assert_eq!(
        classify_suspend_event(WIN32_PBT_APMRESUMEAUTOMATIC),
        Some(SystemPowerEvent::DidResume)
    );
    assert_eq!(
        classify_suspend_event(WIN32_PBT_APMRESUMESUSPEND),
        Some(SystemPowerEvent::DidResume)
    );
    assert_eq!(classify_suspend_event(0x9999), None);

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let (urgent_tx, urgent_rx) = watch::channel(None);
    let (drain_tx, drain_rx) = mpsc::channel();
    assert!(drain_tx.send(()).is_ok());
    let budget = crate::ShutdownBudget::with_total(
        std::time::Duration::from_millis(50),
        std::time::Duration::from_millis(25),
    );
    assert!(handle_endsession_signal(
        &shutdown_tx,
        &urgent_tx,
        &drain_rx,
        budget
    ));
    assert!(*shutdown_rx.borrow());
    assert!(urgent_rx.borrow().is_some());
}
