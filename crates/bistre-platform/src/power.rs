//! Safe OS power, sleep-inhibition, and connectivity guard abstractions (`crates/bistre-core`).
//!
//! Invariants:
//! - `#![deny(unsafe_code)]` holds strictly inside `bistre-core`; platform Win32 / Linux / Android
//!   inhibitors plug into the `PowerGuardBackend` trait from `bistre-daemon` or platform shims.
//! - Sleep inhibition leases are strictly run-scoped (`active_runs > 0` acquires, `0` releases).

use bistre_protocol::lock_or_recover;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Duration, Instant};

use bistre_protocol::{BistreResult, PowerGuardStatus, SystemPowerEvent};
use tokio::sync::{Notify, broadcast};

static SYSTEM_WAKE_NOTIFY: LazyLock<Arc<Notify>> = LazyLock::new(|| Arc::new(Notify::new()));
static SYSTEM_WAKE_EPOCH: AtomicU64 = AtomicU64::new(0);

/// Returns the shared wake `Notify` signaled on OS resume, network restoration, or scheduler wake.
pub fn system_wake_notify() -> Arc<Notify> {
    Arc::clone(&SYSTEM_WAKE_NOTIFY)
}

/// Monotonic wake counter incremented on every [`notify_system_wake`] call so loops never lose
/// a wake notification sent while running due work.
pub fn system_wake_epoch() -> u64 {
    SYSTEM_WAKE_EPOCH.load(Ordering::Acquire)
}

/// Immediately wakes any waiting scheduler loop (call on job upsert/delete and OS resume).
pub fn notify_system_wake() {
    SYSTEM_WAKE_EPOCH.fetch_add(1, Ordering::AcqRel);
    system_wake_notify().notify_waiters();
}

const POWER_EVENT_CAP: usize = 64;
/// Minimum delay before re-attempting a failed OS sleep inhibitor (no idle polling: retries ride on
/// the next lease, policy update, or run step).
pub const POWER_RETRY_BACKOFF: Duration = Duration::from_secs(5);

/// Configuration applied when acquiring a run-scoped OS sleep inhibitor lease.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PowerLeasePolicy {
    pub keep_awake_while_running: bool,
    /// Opt-in Windows Modern Standby (S0ix) battery override (`PowerRequestDisplayRequired`).
    pub windows_keep_awake_on_battery: bool,
}

impl Default for PowerLeasePolicy {
    fn default() -> Self {
        Self {
            keep_awake_while_running: true,
            windows_keep_awake_on_battery: false,
        }
    }
}

/// Platform-specific backend implementing OS sleep/idle inhibition (Win32 / Linux logind / Android FGS).
pub trait PowerGuardBackend: Send + Sync + std::fmt::Debug {
    /// Human-readable platform identifier (`windows`, `linux`, `android`, `noop`).
    fn platform_name(&self) -> &'static str;

    /// Acquires or updates the OS sleep/execution inhibitor for active agent runs.
    fn acquire(&self, policy: PowerLeasePolicy, reason: &str) -> BistreResult<bool>;

    /// Releases the OS sleep/execution inhibitor once `active_runs` returns to `0`.
    fn release(&self);

    /// Queries whether the host is currently on AC power (`true` if unknown/desktop).
    fn is_on_ac_power(&self) -> bool {
        true
    }
}

/// Safe fallback backend used in tests and embedded builds before platform hooks register.
#[derive(Debug, Default)]
pub struct NoopPowerGuardBackend;

impl PowerGuardBackend for NoopPowerGuardBackend {
    fn platform_name(&self) -> &'static str {
        std::env::consts::OS
    }

    fn acquire(&self, policy: PowerLeasePolicy, _reason: &str) -> BistreResult<bool> {
        Ok(policy.keep_awake_while_running)
    }

    fn release(&self) {}
}

/// Mutable lease state serialized under one lock so acquire, release, and policy updates
/// never race on backend handle transitions.
#[derive(Debug, Default)]
struct PowerLeaseState {
    active_leases: u32,
    keep_awake_active: bool,
    battery_override_active: bool,
    reason: String,
    policy: PowerLeasePolicy,
    /// Set when the backend failed to inhibit sleep; cleared on the next successful acquire.
    last_failure: Option<Instant>,
}

/// Reference-counted run-scoped coordinator managing OS sleep leases and power events.
#[derive(Debug)]
pub struct PowerCoordinator {
    backend: Arc<dyn PowerGuardBackend>,
    state: Mutex<PowerLeaseState>,
    daemon_connected: AtomicBool,
    on_ac_power: AtomicBool,
    android_fgs_active: AtomicBool,
    android_battery_unrestricted: AtomicBool,
    events_tx: broadcast::Sender<SystemPowerEvent>,
}

impl PowerCoordinator {
    pub fn new(backend: Arc<dyn PowerGuardBackend>) -> Arc<Self> {
        let on_ac = backend.is_on_ac_power();
        let (events_tx, _) = broadcast::channel(POWER_EVENT_CAP);
        Arc::new(Self {
            backend,
            state: Mutex::new(PowerLeaseState::default()),
            daemon_connected: AtomicBool::new(false),
            on_ac_power: AtomicBool::new(on_ac),
            android_fgs_active: AtomicBool::new(false),
            android_battery_unrestricted: AtomicBool::new(false),
            events_tx,
        })
    }

    /// Calls the backend under `state` and records success/failure for the retry backoff.
    fn try_acquire_locked(&self, state: &mut PowerLeaseState) {
        let acquired = match self.backend.acquire(state.policy, &state.reason) {
            Ok(ok) => ok,
            Err(err) => {
                tracing::debug!(key = err.key.as_key(), "power guard acquire failed");
                false
            }
        };
        state.keep_awake_active = acquired;
        state.battery_override_active = acquired && state.policy.windows_keep_awake_on_battery;
        state.last_failure = if acquired { None } else { Some(Instant::now()) };
    }

    fn release_locked(&self, state: &mut PowerLeaseState, clear_reason: bool) {
        self.backend.release();
        state.keep_awake_active = false;
        state.battery_override_active = false;
        state.last_failure = None;
        if clear_reason {
            state.reason.clear();
        }
    }

    /// Re-attempts a failed inhibitor once [`POWER_RETRY_BACKOFF`] has elapsed. Event-driven:
    /// called from run steps, never from a timer. Returns `true` when a retry was attempted.
    fn retry_if_due_locked(&self, state: &mut PowerLeaseState) -> bool {
        let due = state
            .last_failure
            .is_some_and(|at| at.elapsed() >= POWER_RETRY_BACKOFF);
        if !due || state.active_leases == 0 || !state.policy.keep_awake_while_running {
            return false;
        }
        self.try_acquire_locked(state);
        true
    }

    /// Updates active sleep-guard preferences and re-applies immediately if runs are in flight.
    pub fn update_policy(&self, next: PowerLeasePolicy) -> PowerGuardStatus {
        let mut state = lock_or_recover(&self.state, "power_state");
        state.policy = next;
        if state.active_leases > 0 {
            if next.keep_awake_while_running {
                self.try_acquire_locked(&mut state);
            } else {
                self.release_locked(&mut state, false);
            }
        }
        self.status_from_locked(&state)
    }

    /// Acquires a run-scoped sleep lease. Drops release automatically when the final run ends.
    pub fn acquire_run_lease(self: &Arc<Self>, reason: impl Into<String>) -> PowerRunLease {
        self.add_lease(&reason.into());
        PowerRunLease {
            coordinator: Arc::clone(self),
        }
    }

    /// Gives back one run's keep-awake while the run waits for the user: an
    /// approval can wait for hours, and the machine may sleep meanwhile. Dropping the pause
    /// takes the lease again only if a lease was actually paused.
    pub fn pause_for_user(self: &Arc<Self>) -> PowerUserPause {
        let reason = self.release_one();
        PowerUserPause {
            coordinator: Arc::clone(self),
            reason,
        }
    }

    fn add_lease(&self, reason_str: &str) {
        let mut state = lock_or_recover(&self.state, "power_state");
        let prev = state.active_leases;
        state.active_leases = state.active_leases.saturating_add(1);
        state.reason.clear();
        state.reason.push_str(reason_str);
        if prev == 0 {
            if state.policy.keep_awake_while_running {
                self.try_acquire_locked(&mut state);
            }
        } else {
            let _retried = self.retry_if_due_locked(&mut state);
        }
    }

    fn release_one(&self) -> Option<String> {
        let mut state = lock_or_recover(&self.state, "power_state");
        if state.active_leases == 0 {
            return None;
        }
        let prev_reason = state.reason.clone();
        state.active_leases -= 1;
        if state.active_leases == 0 {
            self.release_locked(&mut state, true);
        }
        Some(prev_reason)
    }

    /// Records whether desktop IPC is currently backed by persistent `bistre-daemon`.
    pub fn set_daemon_connected(&self, connected: bool) {
        self.daemon_connected.store(connected, Ordering::SeqCst);
    }

    /// Records live Android `specialUse` FGS and unrestricted battery exemption state from Kotlin.
    pub fn set_android_power_state(&self, fgs_active: bool, battery_unrestricted: bool) {
        self.android_fgs_active.store(fgs_active, Ordering::SeqCst);
        self.android_battery_unrestricted
            .store(battery_unrestricted, Ordering::SeqCst);
    }

    /// Whether `event` invalidates pre-sleep TCP/HTTP2 keepalive pools and wakes cron timers.
    #[must_use]
    pub const fn invalidates_idle_connections(event: SystemPowerEvent) -> bool {
        matches!(
            event,
            SystemPowerEvent::DidResume | SystemPowerEvent::NetworkRestored
        )
    }

    /// Updates local coordinator state for an observed OS power event without broadcasting.
    /// On OS wake or network restoration, evicts idle HTTP keepalive pools (`D5-4`) and
    /// immediately wakes the cron scheduler (`D4-7`).
    pub fn record_system_event(&self, event: SystemPowerEvent) {
        if let SystemPowerEvent::PowerSourceChanged { on_ac } = event {
            self.on_ac_power.store(on_ac, Ordering::SeqCst);
        }
        if Self::invalidates_idle_connections(event) {
            let _pool_gen = crate::http_clients::evict_idle_http_pools();
            notify_system_wake();
        }
    }

    /// Publishes an OS suspend/resume/network/timeout event from a platform watcher to subscribers.
    pub fn notify_system_event(&self, event: SystemPowerEvent) {
        self.record_system_event(event);
        if self.events_tx.send(event).is_err() {
            tracing::trace!("power event had no subscribers");
        }
    }

    /// Subscribes to OS power & connectivity transitions.
    pub fn subscribe(&self) -> broadcast::Receiver<SystemPowerEvent> {
        self.events_tx.subscribe()
    }

    fn status_from_locked(&self, state: &PowerLeaseState) -> PowerGuardStatus {
        PowerGuardStatus {
            platform: self.backend.platform_name().to_owned(),
            keep_awake_active: state.keep_awake_active,
            battery_override_active: state.battery_override_active,
            daemon_connected: self.daemon_connected.load(Ordering::SeqCst),
            on_ac_power: self.on_ac_power.load(Ordering::SeqCst),
            sleep_prevented_reason: state.reason.clone(),
            android_fgs_active: self.android_fgs_active.load(Ordering::SeqCst),
            android_battery_unrestricted: self.android_battery_unrestricted.load(Ordering::SeqCst),
            active_run_count: state.active_leases,
        }
    }

    /// Returns a live status snapshot for UI telemetry-free indicators.
    pub fn status(&self) -> PowerGuardStatus {
        let state = lock_or_recover(&self.state, "power_state");
        self.status_from_locked(&state)
    }
}

/// RAII lease releasing OS sleep inhibition automatically when an agent run finishes or drops.
#[derive(Debug)]
pub struct PowerRunLease {
    coordinator: Arc<PowerCoordinator>,
}

impl Drop for PowerRunLease {
    fn drop(&mut self) {
        let _released = self.coordinator.release_one();
    }
}

/// RAII pause of one run lease while the run waits for the user; drop resumes the lease.
#[derive(Debug)]
pub struct PowerUserPause {
    coordinator: Arc<PowerCoordinator>,
    reason: Option<String>,
}

impl Drop for PowerUserPause {
    fn drop(&mut self) {
        if let Some(reason) = self.reason.take() {
            self.coordinator.add_lease(&reason);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicU32 as Counter;

    #[derive(Debug, Default)]
    struct FlakyBackend {
        attempts: Counter,
        fail_first: u32,
    }

    impl PowerGuardBackend for FlakyBackend {
        fn platform_name(&self) -> &'static str {
            "test"
        }

        fn acquire(&self, _policy: PowerLeasePolicy, _reason: &str) -> BistreResult<bool> {
            let n = self.attempts.fetch_add(1, Ordering::SeqCst);
            Ok(n >= self.fail_first)
        }

        fn release(&self) {}
    }

    #[test]
    fn failed_inhibitor_reports_unavailable_retries_only_after_backoff() {
        let backend = Arc::new(FlakyBackend {
            attempts: Counter::new(0),
            fail_first: 1,
        });
        let coord = PowerCoordinator::new(backend.clone());
        let lease = coord.acquire_run_lease("run");
        assert!(!coord.status().keep_awake_active);
        assert!(
            lock_or_recover(&coord.state, "power_state")
                .last_failure
                .is_some()
        );
        {
            let mut st = lock_or_recover(&coord.state, "power_state");
            assert!(
                !coord.retry_if_due_locked(&mut st),
                "must wait for the 5 s backoff"
            );
        }
        assert_eq!(backend.attempts.load(Ordering::SeqCst), 1);

        {
            let mut st = lock_or_recover(&coord.state, "power_state");
            st.last_failure = Instant::now().checked_sub(POWER_RETRY_BACKOFF);
            assert!(coord.retry_if_due_locked(&mut st));
        }
        assert!(
            lock_or_recover(&coord.state, "power_state")
                .last_failure
                .is_none()
        );
        assert!(coord.status().keep_awake_active);
        drop(lease);
        assert!(!coord.status().keep_awake_active);
    }

    #[tokio::test]
    async fn did_resume_evicts_http_pools_wakes_cron_scheduler() {
        let coord = PowerCoordinator::new(Arc::new(NoopPowerGuardBackend));
        let wake = system_wake_notify();
        let notified = wake.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();

        let gen_before = crate::http_clients::http_pool_generation();
        assert!(!PowerCoordinator::invalidates_idle_connections(
            SystemPowerEvent::WillSuspend
        ));
        assert!(!PowerCoordinator::invalidates_idle_connections(
            SystemPowerEvent::AppResumed
        ));
        assert!(PowerCoordinator::invalidates_idle_connections(
            SystemPowerEvent::DidResume
        ));
        assert!(PowerCoordinator::invalidates_idle_connections(
            SystemPowerEvent::NetworkRestored
        ));

        coord.record_system_event(SystemPowerEvent::DidResume);
        assert!(crate::http_clients::http_pool_generation() > gen_before);
        assert!(
            tokio::time::timeout(Duration::from_secs(1), notified)
                .await
                .is_ok()
        );
    }

    #[test]
    fn pause_without_active_lease_does_not_leak_policy_toggles_cleanly() {
        let coord = PowerCoordinator::new(Arc::new(NoopPowerGuardBackend));
        let idle_pause = coord.pause_for_user();
        drop(idle_pause);
        assert_eq!(coord.status().active_run_count, 0);
        assert!(!coord.status().keep_awake_active);

        let lease1 = coord.acquire_run_lease("run-1");
        let lease2 = coord.acquire_run_lease("run-2");
        assert_eq!(coord.status().active_run_count, 2);
        assert!(coord.status().keep_awake_active);

        let pause = coord.pause_for_user();
        assert_eq!(coord.status().active_run_count, 1);
        drop(pause);
        assert_eq!(coord.status().active_run_count, 2);

        let off = coord.update_policy(PowerLeasePolicy {
            keep_awake_while_running: false,
            windows_keep_awake_on_battery: false,
        });
        assert!(!off.keep_awake_active);
        assert_eq!(off.active_run_count, 2);

        let on = coord.update_policy(PowerLeasePolicy {
            keep_awake_while_running: true,
            windows_keep_awake_on_battery: true,
        });
        assert!(on.keep_awake_active);
        assert!(on.battery_override_active);

        drop(lease1);
        drop(lease2);
        assert_eq!(coord.status().active_run_count, 0);
        assert!(!coord.status().keep_awake_active);
    }
}
