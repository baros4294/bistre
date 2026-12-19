//! Linux `systemd-logind` sleep/idle inhibitor & `systemd --user` linger helper (`bistre-daemon`).
//!
//! 100% safe pure-Rust implementation (zero `unsafe` code): holds a run-scoped `systemd-inhibit`
//! lock for `"sleep:idle"` (`--mode=block`) strictly while `active_runs > 0`, and provides helpers
//! for generating a user-scoped `systemd --user` service unit and checking `loginctl enable-linger`.

#![cfg(target_os = "linux")]

use bistre_protocol::lock_or_recover;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use bistre_core::power::{PowerGuardBackend, PowerLeasePolicy};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

/// Minimum interval between background `/sys/class/power_supply` AC probes (`5 s`).
const AC_PROBE_TTL_MS: i64 = 5_000;

fn now_unix_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
}

/// Pure-safe Linux `systemd-logind` sleep & idle inhibitor.
#[derive(Debug)]
pub(crate) struct LinuxPowerGuard {
    holder: Mutex<Option<Child>>,
    ac_power: Arc<AtomicBool>,
    last_probe_ms: Arc<AtomicI64>,
    probing: Arc<AtomicBool>,
}

impl Default for LinuxPowerGuard {
    fn default() -> Self {
        Self {
            holder: Mutex::new(None),
            ac_power: Arc::new(AtomicBool::new(true)),
            last_probe_ms: Arc::new(AtomicI64::new(0)),
            probing: Arc::new(AtomicBool::new(false)),
        }
    }
}

impl LinuxPowerGuard {
    pub(crate) fn new() -> Arc<Self> {
        let guard = Arc::new(Self::default());
        guard.trigger_ac_probe();
        guard
    }

    fn trigger_ac_probe(&self) {
        let now = now_unix_ms();
        let last = self.last_probe_ms.load(Ordering::Acquire);
        if now.saturating_sub(last) < AC_PROBE_TTL_MS {
            return;
        }
        if self
            .probing
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .is_err()
        {
            return;
        }
        let ac = Arc::clone(&self.ac_power);
        let stamp = Arc::clone(&self.last_probe_ms);
        let probing = Arc::clone(&self.probing);
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            handle.spawn_blocking(move || {
                ac.store(probe_sysfs_ac_power(), Ordering::Release);
                stamp.store(now_unix_ms(), Ordering::Release);
                probing.store(false, Ordering::Release);
            });
        } else {
            ac.store(probe_sysfs_ac_power(), Ordering::Release);
            stamp.store(now_unix_ms(), Ordering::Release);
            probing.store(false, Ordering::Release);
        }
    }
}

impl Drop for LinuxPowerGuard {
    fn drop(&mut self) {
        self.release();
    }
}

impl PowerGuardBackend for LinuxPowerGuard {
    fn platform_name(&self) -> &'static str {
        "linux"
    }

    fn acquire(&self, policy: PowerLeasePolicy, reason: &str) -> BistreResult<bool> {
        self.release();
        if !policy.keep_awake_while_running {
            return Ok(false);
        }
        // Uses `systemd-inhibit` (standard systemd-logind D-Bus client) holding an inhibitor FD
        // until the child is terminated on `release()`. Zero C dependencies and works across Wayland/X11/headless.
        // Linux-only inhibitor holder: no console window exists to suppress, and the child must
        // keep the inherited stdin pipe as its lifetime FD, so the shared helper is not used here.
        #[expect(
            clippy::disallowed_methods,
            reason = "Audited Linux-only systemd-inhibit holder (guard allowlist: power_linux.rs)."
        )]
        let mut cmd = Command::new("systemd-inhibit");
        cmd.arg("--what=sleep:idle")
            .arg("--mode=block")
            .arg("--who=Bistre")
            .arg(format!("--why={reason}"))
            .arg("cat")
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        // A crashed daemon must not leave the inhibitor holding sleep (`PR_SET_PDEATHSIG`).
        bistre_core::process_util::contain_with_parent(&mut cmd);
        #[expect(
            clippy::disallowed_methods,
            reason = "Audited Linux-only systemd-inhibit holder (guard allowlist: power_linux.rs)."
        )]
        let child = cmd
            .spawn()
            .map_err(|_| BistreError::new(DiagnosticKey::PowerGuardDegraded))?;

        let displaced = {
            let mut guard = lock_or_recover(&self.holder, "holder");
            guard.replace(child)
        };
        if let Some(prev) = displaced {
            reap_inhibitor_off_worker(prev);
        }
        Ok(true)
    }

    fn release(&self) {
        let taken = lock_or_recover(&self.holder, "holder").take();
        if let Some(child) = taken {
            reap_inhibitor_off_worker(child);
        }
    }

    fn is_on_ac_power(&self) -> bool {
        self.trigger_ac_probe();
        self.ac_power.load(Ordering::Acquire)
    }
}

fn probe_sysfs_ac_power() -> bool {
    let Ok(entries) = std::fs::read_dir("/sys/class/power_supply") else {
        return true;
    };
    // sysfs attributes are optional per supply: an unreadable `type` is simply not mains, and
    // an unreadable `online` on a mains supply means "not known to be on AC" (battery rules).
    for entry in entries.flatten() {
        let is_mains = std::fs::read_to_string(entry.path().join("type"))
            .is_ok_and(|kind| kind.trim().eq_ignore_ascii_case("Mains"));
        if is_mains {
            return std::fs::read_to_string(entry.path().join("online"))
                .is_ok_and(|online| online.trim() == "1");
        }
    }
    true
}

fn reap_inhibitor_off_worker(child: Child) {
    if let Ok(handle) = tokio::runtime::Handle::try_current() {
        handle.spawn_blocking(move || reap_inhibitor(child));
    } else {
        reap_inhibitor(child);
    }
}

fn reap_inhibitor(mut child: Child) {
    // `kill` fails only when the inhibitor already exited; `wait` then reaps it.
    if child.kill().is_err() {
        tracing::debug!("systemd-inhibit already exited");
    }
    if child.wait().is_err() {
        tracing::debug!("systemd-inhibit could not be reaped");
    }
}
