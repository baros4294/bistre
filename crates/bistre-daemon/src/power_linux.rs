//! Linux `systemd-logind` sleep/idle inhibitor and `PrepareForSleep` D-Bus watcher (`bistre-daemon`).
//!
//! 100% safe pure-Rust implementation over the raw Unix-socket D-Bus v1 wire client (zero
//! `zbus`/`zvariant`/`async-io` crates, zero subprocesses):
//! - Holds a run-scoped `org.freedesktop.login1.Manager.Inhibit` (`sleep:idle`, `block`) file
//!   descriptor received via `SCM_RIGHTS` while active runs are in flight, degrading cleanly when
//!   `logind` is absent.
//! - Monitors `org.freedesktop.login1.Manager.PrepareForSleep` directly on the system bus and
//!   delivers `SystemPowerEvent::WillSuspend` / `DidResume` to `PowerCoordinator` (`3B D5-4`).

#[cfg(target_os = "linux")]
use bistre_platform::power::{PowerCoordinator, PowerGuardBackend, PowerLeasePolicy};
#[cfg(any(target_os = "linux", test))]
use bistre_protocol::SystemPowerEvent;
#[cfg(target_os = "linux")]
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, lock_or_recover};
#[cfg(target_os = "linux")]
use std::{
    os::fd::OwnedFd,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicI64, Ordering},
    },
    time::Duration,
};
#[cfg(target_os = "linux")]
use tokio::sync::watch;

#[cfg(target_os = "linux")]
use crate::dbus_conn::DbusConn;
#[cfg(target_os = "linux")]
use crate::dbus_wire::{MSG_SIGNAL, MsgWriter};

#[cfg(target_os = "linux")]
const AC_PROBE_TTL_MS: i64 = 5_000;
#[cfg(target_os = "linux")]
const LOGIND_INHIBIT_TIMEOUT: Duration = Duration::from_secs(3);
#[cfg(target_os = "linux")]
const LOGIND_DEST: &str = "org.freedesktop.login1";
#[cfg(target_os = "linux")]
const LOGIND_PATH: &str = "/org/freedesktop/login1";
#[cfg(target_os = "linux")]
const LOGIND_MANAGER_IFACE: &str = "org.freedesktop.login1.Manager";
#[cfg(target_os = "linux")]
const PREPARE_FOR_SLEEP_MATCH: &str = "type='signal',sender='org.freedesktop.login1',interface='org.freedesktop.login1.Manager',member='PrepareForSleep',path='/org/freedesktop/login1'";

#[cfg(any(target_os = "linux", test))]
pub(crate) const fn map_prepare_for_sleep(sleeping: bool) -> SystemPowerEvent {
    if sleeping {
        SystemPowerEvent::WillSuspend
    } else {
        SystemPowerEvent::DidResume
    }
}

/// Spawns a background Linux `PrepareForSleep` D-Bus listener over [`DbusConn`] delivering OS
/// suspend/resume events to `coordinator`. Exits quietly when system D-Bus or `logind` is absent.
#[cfg(target_os = "linux")]
pub(crate) fn spawn_linux_sleep_watcher(
    coordinator: Arc<PowerCoordinator>,
    mut stop: watch::Receiver<bool>,
) -> tokio::task::JoinHandle<()> {
    bistre_core::task_spawn::spawn_erased(async move {
        let Some(Ok(conn)) = crate::race_stop(&mut stop, DbusConn::connect_system(false)).await
        else {
            return;
        };
        watch_prepare_for_sleep_on_conn(conn, coordinator, &mut stop).await;
    })
}

#[cfg(target_os = "linux")]
async fn watch_prepare_for_sleep_on_conn(
    mut conn: DbusConn,
    coordinator: Arc<PowerCoordinator>,
    stop: &mut watch::Receiver<bool>,
) {
    let Some(Ok(())) = crate::race_stop(stop, conn.add_match(PREPARE_FOR_SLEEP_MATCH)).await else {
        return;
    };
    while let Some(Ok(msg)) = crate::race_stop(stop, conn.recv_msg()).await {
        if msg.msg_type == MSG_SIGNAL
            && msg.interface == LOGIND_MANAGER_IFACE
            && msg.member == "PrepareForSleep"
            && let Ok(sleeping) = msg.reader().read_bool()
        {
            let event = map_prepare_for_sleep(sleeping);
            tracing::info!(?event, "received Linux logind PrepareForSleep signal");
            coordinator.notify_system_event(event);
        }
    }
}

/// Pure-safe Linux `systemd-logind` sleep & idle inhibitor backed by an `OwnedFd` from D-Bus.
#[cfg(target_os = "linux")]
#[derive(Debug)]
pub(crate) struct LinuxPowerGuard {
    holder: Mutex<Option<OwnedFd>>,
    inhibit: fn(&str) -> BistreResult<OwnedFd>,
    ac_power: Arc<AtomicBool>,
    last_probe_ms: Arc<AtomicI64>,
    probing: Arc<AtomicBool>,
}

#[cfg(target_os = "linux")]
impl LinuxPowerGuard {
    pub(crate) fn new() -> Arc<Self> {
        Self::with_inhibit(acquire_logind_inhibitor_sync)
    }

    fn with_inhibit(inhibit: fn(&str) -> BistreResult<OwnedFd>) -> Arc<Self> {
        let guard = Arc::new(Self {
            holder: Mutex::new(None),
            inhibit,
            ac_power: Arc::new(AtomicBool::new(true)),
            last_probe_ms: Arc::new(AtomicI64::new(0)),
            probing: Arc::new(AtomicBool::new(false)),
        });
        guard.trigger_ac_probe();
        guard
    }

    fn trigger_ac_probe(&self) {
        let stale = crate::housekeeping::unix_now_ms()
            .saturating_sub(self.last_probe_ms.load(Ordering::Acquire))
            >= AC_PROBE_TTL_MS;
        if !stale
            || self
                .probing
                .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
                .is_err()
        {
            return;
        }
        let (ac, stamp, probing) = (
            Arc::clone(&self.ac_power),
            Arc::clone(&self.last_probe_ms),
            Arc::clone(&self.probing),
        );
        let run = move || {
            ac.store(probe_sysfs_ac_power(), Ordering::Release);
            stamp.store(crate::housekeeping::unix_now_ms(), Ordering::Release);
            probing.store(false, Ordering::Release);
        };
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            drop(bistre_core::task_spawn::spawn_blocking_on_erased(
                &handle, run,
            ));
        } else {
            run();
        }
    }
}

#[cfg(target_os = "linux")]
impl Drop for LinuxPowerGuard {
    fn drop(&mut self) {
        self.release();
    }
}

#[cfg(target_os = "linux")]
impl PowerGuardBackend for LinuxPowerGuard {
    fn platform_name(&self) -> &'static str {
        "linux"
    }

    fn acquire(&self, policy: PowerLeasePolicy, reason: &str) -> BistreResult<bool> {
        self.release();
        if !policy.keep_awake_while_running {
            return Ok(false);
        }
        drop(lock_or_recover(&self.holder, "holder").replace((self.inhibit)(reason)?));
        Ok(true)
    }

    fn release(&self) {
        drop(lock_or_recover(&self.holder, "holder").take());
    }

    fn is_on_ac_power(&self) -> bool {
        self.trigger_ac_probe();
        self.ac_power.load(Ordering::Acquire)
    }
}

#[cfg(target_os = "linux")]
async fn acquire_logind_inhibitor_on_conn(
    mut conn: DbusConn,
    reason: &str,
) -> Result<OwnedFd, String> {
    let mut w = MsgWriter::new();
    w.write_str("sleep:idle");
    w.write_str("Bistre");
    w.write_str(reason);
    w.write_str("block");
    let mut reply = conn
        .call_method(
            LOGIND_DEST,
            LOGIND_PATH,
            LOGIND_MANAGER_IFACE,
            "Inhibit",
            "ssss",
            &w.into_bytes(),
        )
        .await?;
    let fd_index = usize::try_from(reply.reader().read_u32()?)
        .map_err(|_| "inhibit fd index overflow".to_owned())?;
    if fd_index >= reply.fds.len() {
        return Err(format!(
            "inhibit fd index {fd_index} out of range (received {} fds)",
            reply.fds.len()
        ));
    }
    Ok(reply.fds.swap_remove(fd_index))
}

#[cfg(target_os = "linux")]
async fn acquire_logind_inhibitor_async(reason: &str) -> BistreResult<OwnedFd> {
    let call = async {
        let conn = DbusConn::connect_system(true).await?;
        acquire_logind_inhibitor_on_conn(conn, reason).await
    };
    if let Ok(Ok(fd)) = tokio::time::timeout(LOGIND_INHIBIT_TIMEOUT, call).await {
        return Ok(fd);
    }
    tracing::debug!("logind Inhibit D-Bus call failed or timed out");
    Err(BistreError::new(DiagnosticKey::PowerGuardDegraded))
}

#[cfg(target_os = "linux")]
fn run_inhibit_on_current_thread_rt(reason: &str) -> BistreResult<OwnedFd> {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|_| BistreError::new(DiagnosticKey::PowerGuardDegraded))?
        .block_on(acquire_logind_inhibitor_async(reason))
}

#[cfg(target_os = "linux")]
fn acquire_logind_inhibitor_sync(reason: &str) -> BistreResult<OwnedFd> {
    let Ok(handle) = tokio::runtime::Handle::try_current() else {
        return run_inhibit_on_current_thread_rt(reason);
    };
    if handle.runtime_flavor() == tokio::runtime::RuntimeFlavor::MultiThread {
        #[expect(
            clippy::disallowed_methods,
            reason = "Audited synchronous Linux logind inhibitor bridge running inside a multi-thread runtime."
        )]
        return tokio::task::block_in_place(|| {
            handle.block_on(acquire_logind_inhibitor_async(reason))
        });
    }
    let owned_reason = reason.to_owned();
    std::thread::spawn(move || run_inhibit_on_current_thread_rt(&owned_reason))
        .join()
        .unwrap_or_else(|_| Err(BistreError::new(DiagnosticKey::PowerGuardDegraded)))
}

/// Returns `true` when no `Mains` supplies are present (desktop) or ANY `Mains` supply is online
/// (`"1"`), so multi-port USB-C PD laptops stay on AC even if port 0 reports `"0"`.
#[cfg(any(target_os = "linux", test))]
fn any_mains_online<S: AsRef<str>>(mains_online: impl IntoIterator<Item = S>) -> bool {
    let mut saw_mains = false;
    for raw in mains_online {
        saw_mains = true;
        if raw.as_ref().trim() == "1" {
            return true;
        }
    }
    !saw_mains
}

#[cfg(target_os = "linux")]
const MAX_SYSFS_ATTR_BYTES: usize = 256;

#[cfg(target_os = "linux")]
fn probe_sysfs_ac_power() -> bool {
    let Ok(entries) = std::fs::read_dir("/sys/class/power_supply") else {
        return true;
    };
    any_mains_online(entries.flatten().filter_map(|e| {
        let p = e.path();
        bistre_protocol::read_bounded_to_string(&p.join("type"), MAX_SYSFS_ATTR_BYTES)
            .is_ok_and(|k| k.trim().eq_ignore_ascii_case("Mains"))
            .then(|| {
                match bistre_protocol::read_bounded_to_string(
                    &p.join("online"),
                    MAX_SYSFS_ATTR_BYTES,
                ) {
                    Ok(v) => v,
                    Err(err) => {
                        tracing::trace!(error = %err, "sysfs online unreadable");
                        String::new()
                    }
                }
            })
    }))
}

#[cfg(test)]
#[path = "power_linux_tests.rs"]
mod tests;
