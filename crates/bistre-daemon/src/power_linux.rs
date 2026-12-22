//! Linux `systemd-logind` sleep/idle inhibitor and `PrepareForSleep` D-Bus watcher (`bistre-daemon`).
//!
//! 100% safe pure-Rust implementation (zero `unsafe` code):
//! - Holds a run-scoped `systemd-inhibit` lock (`--what=sleep:idle --mode=block`) while active
//!   runs are in flight.
//! - Monitors `org.freedesktop.login1.Manager.PrepareForSleep` on the system bus (via `gdbus` or
//!   `dbus-monitor` contained with `process_util`, with graceful fallback when absent) and delivers
//!   `SystemPowerEvent::WillSuspend` / `DidResume` to `PowerCoordinator` (`3B D5-4`).

#[cfg(target_os = "linux")]
use bistre_core::{
    power::{PowerCoordinator, PowerGuardBackend, PowerLeasePolicy},
    process_util::{
        ContainedStdioConfig, desktop_host_command, find_on_path, spawn_contained_with_stdio,
    },
};
#[cfg(any(target_os = "linux", test))]
use bistre_protocol::SystemPowerEvent;
#[cfg(target_os = "linux")]
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, lock_or_recover};
#[cfg(target_os = "linux")]
use std::{
    path::Path,
    process::{Child, Command, Stdio},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicI64, Ordering},
    },
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
#[cfg(target_os = "linux")]
use tokio::{
    io::{AsyncBufReadExt, BufReader},
    sync::watch,
};

#[cfg(target_os = "linux")]
const AC_PROBE_TTL_MS: i64 = 5_000;
#[cfg(target_os = "linux")]
const MAX_DBUS_LINE_BYTES: usize = 16 * 1024;
#[cfg(target_os = "linux")]
const MAX_RAPID_WATCHER_FAILURES: u32 = 5;

#[cfg(target_os = "linux")]
fn now_unix_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
}

/// Candidate CLI tools for observing `org.freedesktop.login1.Manager.PrepareForSleep` on the
/// Linux system D-Bus without linking `libdbus` or extra crates (`3B D5-4`).
#[cfg(any(target_os = "linux", test))]
pub(crate) const fn sleep_monitor_candidates() -> &'static [(&'static str, &'static [&'static str])]
{
    &[
        (
            "gdbus",
            &[
                "monitor",
                "--system",
                "--dest",
                "org.freedesktop.login1",
                "--object-path",
                "/org/freedesktop/login1",
            ],
        ),
        (
            "dbus-monitor",
            &[
                "--system",
                "--monitor",
                "type='signal',interface='org.freedesktop.login1.Manager',member='PrepareForSleep'",
            ],
        ),
    ]
}

/// Stateful pure-Rust line parser for both `gdbus monitor` (single-line) and `dbus-monitor`
/// (multi-line) `org.freedesktop.login1.Manager.PrepareForSleep` signals (`3B D5-4`).
#[cfg(any(target_os = "linux", test))]
#[derive(Debug, Default)]
pub(crate) struct PrepareForSleepParser {
    awaiting_dbus_bool: bool,
}

#[cfg(any(target_os = "linux", test))]
impl PrepareForSleepParser {
    /// Feeds one stdout line from `gdbus monitor` or `dbus-monitor`.
    /// Returns `Some(WillSuspend)` on `PrepareForSleep(true)` and `Some(DidResume)` on `(false)`.
    pub(crate) fn feed_line(&mut self, line: &str) -> Option<SystemPowerEvent> {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            return None;
        }
        if let Some(idx) = trimmed.find("PrepareForSleep")
            && let Some(after) = trimmed.get(idx + "PrepareForSleep".len()..)
            && let Some(ev) = parse_gdbus_tuple_bool(after.trim())
        {
            self.awaiting_dbus_bool = false;
            return Some(ev);
        }
        if trimmed.starts_with("signal ") || trimmed.starts_with("method ") {
            self.awaiting_dbus_bool = trimmed.contains("member=PrepareForSleep")
                && (!trimmed.contains("interface=")
                    || trimmed.contains("org.freedesktop.login1.Manager"));
            return None;
        }
        if self.awaiting_dbus_bool {
            self.awaiting_dbus_bool = false;
            return match trimmed {
                "boolean true" => Some(SystemPowerEvent::WillSuspend),
                "boolean false" => Some(SystemPowerEvent::DidResume),
                _ => None,
            };
        }
        None
    }
}

#[cfg(any(target_os = "linux", test))]
fn parse_gdbus_tuple_bool(rest: &str) -> Option<SystemPowerEvent> {
    let inner = rest.strip_prefix('(')?.strip_suffix(')')?.trim();
    match inner.strip_suffix(',').unwrap_or(inner).trim() {
        "true" => Some(SystemPowerEvent::WillSuspend),
        "false" => Some(SystemPowerEvent::DidResume),
        _ => None,
    }
}

/// Spawns a background Linux `PrepareForSleep` D-Bus listener delivering OS suspend/resume
/// events to `coordinator`. Exits quietly when neither `gdbus` nor `dbus-monitor` is installed.
#[cfg(target_os = "linux")]
pub(crate) fn spawn_linux_sleep_watcher(
    coordinator: Arc<PowerCoordinator>,
    mut stop: watch::Receiver<bool>,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let Some((exe, args)) = sleep_monitor_candidates()
            .iter()
            .find_map(|&(tool, args)| find_on_path(tool).map(|p| (p, args)))
        else {
            tracing::info!(
                "neither gdbus nor dbus-monitor found; PrepareForSleep watcher disabled"
            );
            return;
        };
        let mut backoff = Duration::from_secs(1);
        let mut rapid_failures = 0_u32;
        while !*stop.borrow() {
            let started = Instant::now();
            if !run_sleep_monitor_once(&exe, args, &coordinator, &mut stop).await {
                break;
            }
            if started.elapsed() < Duration::from_secs(2) {
                rapid_failures = rapid_failures.saturating_add(1);
                if rapid_failures >= MAX_RAPID_WATCHER_FAILURES {
                    tracing::warn!(
                        "PrepareForSleep watcher exited rapidly {rapid_failures} times; disabling"
                    );
                    break;
                }
            } else {
                rapid_failures = 0;
                backoff = Duration::from_secs(1);
            }
            tokio::select! {
                res = stop.wait_for(|&stopped| stopped) => {
                    if res.is_err() {
                        tracing::debug!("sleep watcher stop channel closed");
                    }
                    break;
                }
                () = tokio::time::sleep(backoff) => {}
            }
            backoff = (backoff * 2).min(Duration::from_secs(30));
        }
    })
}

/// Returns `true` if the monitor exited unexpectedly and may restart, `false` if stop was requested.
#[cfg(target_os = "linux")]
async fn run_sleep_monitor_once(
    exe: &Path,
    args: &[&str],
    coordinator: &PowerCoordinator,
    stop: &mut watch::Receiver<bool>,
) -> bool {
    let mut cmd = desktop_host_command(exe);
    cmd.args(args);
    let stdio = ContainedStdioConfig([false, true, false]);
    let Ok((mut child, containment)) = spawn_contained_with_stdio(&mut cmd, stdio) else {
        tracing::warn!("failed to launch Linux PrepareForSleep monitor");
        return true;
    };
    let Some(stdout) = child.stdout.take() else {
        let _killed = containment.kill_tree();
        return true;
    };
    let mut reader = BufReader::new(stdout);
    let mut parser = PrepareForSleepParser::default();
    let mut buf = Vec::with_capacity(256);
    let mut should_restart = true;
    loop {
        buf.clear();
        let read = tokio::select! {
            res = stop.wait_for(|&stopped| stopped) => {
                if res.is_err() {
                    tracing::debug!("sleep watcher stop channel closed");
                }
                should_restart = false;
                break;
            }
            res = read_bounded_line(&mut reader, &mut buf, MAX_DBUS_LINE_BYTES) => res,
        };
        match read {
            Ok(0) => break,
            Ok(_) => {
                if let Some(event) = parser.feed_line(&String::from_utf8_lossy(&buf)) {
                    tracing::info!(?event, "received Linux logind PrepareForSleep signal");
                    coordinator.notify_system_event(event);
                }
            }
            Err(err) => {
                tracing::debug!(error = %err, "Linux PrepareForSleep monitor read ended");
                break;
            }
        }
    }
    let _killed = containment.kill_tree();
    if child.wait().await.is_err() {
        tracing::debug!("sleep monitor wait failed");
    }
    should_restart
}

#[cfg(target_os = "linux")]
async fn read_bounded_line<R: tokio::io::AsyncBufRead + Unpin>(
    reader: &mut R,
    out: &mut Vec<u8>,
    max_bytes: usize,
) -> std::io::Result<usize> {
    let mut total = 0_usize;
    loop {
        let avail = reader.fill_buf().await?;
        if avail.is_empty() {
            return Ok(total);
        }
        let (take, done) = avail
            .iter()
            .position(|&b| b == b'\n')
            .map_or((avail.len(), false), |pos| (pos + 1, true));
        let copy_len = take.min(max_bytes.saturating_sub(out.len()));
        if let Some(slice) = avail.get(..copy_len) {
            out.extend_from_slice(slice);
        }
        reader.consume(take);
        total = total.saturating_add(take);
        if done {
            return Ok(total);
        }
    }
}

/// Pure-safe Linux `systemd-logind` sleep & idle inhibitor.
#[cfg(target_os = "linux")]
#[derive(Debug)]
pub(crate) struct LinuxPowerGuard {
    holder: Mutex<Option<Child>>,
    ac_power: Arc<AtomicBool>,
    last_probe_ms: Arc<AtomicI64>,
    probing: Arc<AtomicBool>,
}

#[cfg(target_os = "linux")]
impl LinuxPowerGuard {
    pub(crate) fn new() -> Arc<Self> {
        let guard = Arc::new(Self {
            holder: Mutex::new(None),
            ac_power: Arc::new(AtomicBool::new(true)),
            last_probe_ms: Arc::new(AtomicI64::new(0)),
            probing: Arc::new(AtomicBool::new(false)),
        });
        guard.trigger_ac_probe();
        guard
    }

    fn trigger_ac_probe(&self) {
        let now = now_unix_ms();
        if now.saturating_sub(self.last_probe_ms.load(Ordering::Acquire)) < AC_PROBE_TTL_MS {
            return;
        }
        if self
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
            stamp.store(now_unix_ms(), Ordering::Release);
            probing.store(false, Ordering::Release);
        };
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            handle.spawn_blocking(run);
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
        #[expect(
            clippy::disallowed_methods,
            reason = "Audited Linux-only systemd-inhibit holder (guard allowlist: power_linux.rs)."
        )]
        let mut cmd = Command::new("systemd-inhibit");
        cmd.args(["--what=sleep:idle", "--mode=block", "--who=Bistre"])
            .arg(format!("--why={reason}"))
            .arg("cat")
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        bistre_core::process_util::contain_with_parent(&mut cmd);
        #[expect(
            clippy::disallowed_methods,
            reason = "Audited Linux-only systemd-inhibit holder (guard allowlist: power_linux.rs)."
        )]
        let child = cmd
            .spawn()
            .map_err(|_| BistreError::new(DiagnosticKey::PowerGuardDegraded))?;

        let displaced = lock_or_recover(&self.holder, "holder").replace(child);
        if let Some(prev) = displaced {
            reap_inhibitor_off_worker(prev);
        }
        Ok(true)
    }

    fn release(&self) {
        if let Some(child) = lock_or_recover(&self.holder, "holder").take() {
            reap_inhibitor_off_worker(child);
        }
    }

    fn is_on_ac_power(&self) -> bool {
        self.trigger_ac_probe();
        self.ac_power.load(Ordering::Acquire)
    }
}

/// Returns `true` when no `Mains` supplies are present (desktop) or ANY `Mains` supply is online
/// (`"1"`), so multi-port USB-C PD laptops stay on AC even if port 0 reports `"0"` (`A-162`).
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
fn probe_sysfs_ac_power() -> bool {
    let Ok(entries) = std::fs::read_dir("/sys/class/power_supply") else {
        return true;
    };
    any_mains_online(entries.flatten().filter_map(|e| {
        let p = e.path();
        std::fs::read_to_string(p.join("type"))
            .is_ok_and(|k| k.trim().eq_ignore_ascii_case("Mains"))
            .then(|| match std::fs::read_to_string(p.join("online")) {
                Ok(v) => v,
                Err(err) => {
                    tracing::trace!(error = %err, path = %p.display(), "sysfs online unreadable");
                    String::new()
                }
            })
    }))
}

#[cfg(target_os = "linux")]
fn reap_inhibitor_off_worker(mut child: Child) {
    let mut reap = move || {
        if child.kill().is_err() {
            tracing::debug!("systemd-inhibit already exited");
        }
        if child.wait().is_err() {
            tracing::debug!("systemd-inhibit could not be reaped");
        }
    };
    if let Ok(handle) = tokio::runtime::Handle::try_current() {
        handle.spawn_blocking(reap);
    } else {
        reap();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_gdbus_monitor_prepare_for_sleep_signals() {
        let mut parser = PrepareForSleepParser::default();
        assert_eq!(
            parser.feed_line("Monitoring signals on object /org/freedesktop/login1 owned by :1.3"),
            None
        );
        assert_eq!(
            parser.feed_line(
                "/org/freedesktop/login1: org.freedesktop.login1.Manager.PrepareForSleep (true,)"
            ),
            Some(SystemPowerEvent::WillSuspend)
        );
        assert_eq!(
            parser.feed_line(
                "/org/freedesktop/login1: org.freedesktop.login1.Manager.PrepareForSleep (false,)"
            ),
            Some(SystemPowerEvent::DidResume)
        );
        assert_eq!(
            parser.feed_line(
                "/org/freedesktop/login1: org.freedesktop.login1.Manager.PrepareForShutdown (true,)"
            ),
            None
        );
    }

    #[test]
    fn parses_dbus_monitor_multiline_prepare_for_sleep_and_ignores_other_signals() {
        let mut parser = PrepareForSleepParser::default();
        assert_eq!(
            parser.feed_line(
                "signal time=1.1 sender=:1.4 path=/org/freedesktop/login1; interface=org.freedesktop.login1.Manager; member=PrepareForSleep"
            ),
            None
        );
        assert_eq!(
            parser.feed_line("   boolean true"),
            Some(SystemPowerEvent::WillSuspend)
        );
        assert_eq!(parser.feed_line("   boolean false"), None);
        assert_eq!(
            parser.feed_line(
                "signal time=2.0 sender=:1.4 path=/org/freedesktop/login1; interface=org.freedesktop.login1.Manager; member=SessionNew"
            ),
            None
        );
        assert_eq!(parser.feed_line("   boolean false"), None);
        assert_eq!(
            parser.feed_line(
                "signal time=3.0 sender=:1.4 path=/org/freedesktop/login1; interface=org.freedesktop.login1.Manager; member=PrepareForSleep"
            ),
            None
        );
        assert_eq!(
            parser.feed_line("   boolean false"),
            Some(SystemPowerEvent::DidResume)
        );
        assert_eq!(sleep_monitor_candidates().len(), 2);
        assert_eq!(
            sleep_monitor_candidates().first().map(|c| c.0),
            Some("gdbus")
        );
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
}
