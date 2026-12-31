//! Combined `bistre_app + bistre-daemon` steady-state RSS telemetry and interactive
//! local hardware probe (`bistre-tool perf --mode interactive`).

use std::collections::VecDeque;
use std::io::{self, IsTerminal, Write};
use std::path::Path;
use std::process::{Child, ExitStatus};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use crate::io_util::{read_string_opt, sleep_ms, spawn_piped, stop_child};
use crate::size_check::TargetPlatform;

use super::process::{ProcessMemory, capture_daemon_memory, capture_process_memory};
use super::report::{PerfMetric, evaluate_metric, parse_perf_markers};
use super::seed::{PerfScratch, resolve_desktop_app_env, resolve_perf_binaries};
use super::{PipeCollectors, PipeStream, spawn_pipe_collectors};

const MIB: u64 = 1024 * 1024;
const INTERACTIVE_BOOT_TIMEOUT_SECS: u64 = 45;
pub(super) const STDERR_TAIL_LIMIT: usize = 20;

/// Combined steady-state memory footprint across `bistre_app` and `bistre-daemon`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CombinedMemoryFootprint {
    pub working_set_bytes: u64,
    pub private_bytes: u64,
    pub private_dirty_bytes: Option<u64>,
    pub rss_anon_bytes: Option<u64>,
    pub pss_bytes: Option<u64>,
}

impl CombinedMemoryFootprint {
    /// Aggregates simultaneous `bistre_app` and `bistre-daemon` snapshots.
    pub fn from_pair(app: ProcessMemory, daemon: ProcessMemory) -> Result<Self, String> {
        let app_priv = app
            .private_bytes
            .ok_or_else(|| "desktop app private memory sample is missing".to_owned())?;
        let daemon_priv = daemon
            .private_bytes
            .ok_or_else(|| "bistre-daemon private memory sample is missing".to_owned())?;
        let private_dirty_bytes = match (app.private_dirty_bytes, daemon.private_dirty_bytes) {
            (Some(a), Some(d)) => Some(a.saturating_add(d)),
            _ => None,
        };
        let rss_anon_bytes = match (app.rss_anon_bytes, daemon.rss_anon_bytes) {
            (Some(a), Some(d)) => Some(a.saturating_add(d)),
            _ => None,
        };
        let pss_bytes = match (app.pss_bytes, daemon.pss_bytes) {
            (Some(a), Some(d)) => Some(a.saturating_add(d)),
            _ => None,
        };
        Ok(Self {
            working_set_bytes: app
                .working_set_bytes
                .saturating_add(daemon.working_set_bytes),
            private_bytes: app_priv.saturating_add(daemon_priv),
            private_dirty_bytes,
            rss_anon_bytes,
            pss_bytes,
        })
    }
}

/// Appends combined `bistre_app + bistre-daemon` footprint metrics for a given mode/prefix.
pub fn append_combined_footprint_metrics(
    metrics: &mut Vec<PerfMetric>,
    mode: &str,
    prefix: &str,
    combined: CombinedMemoryFootprint,
) {
    let push_mib = |out: &mut Vec<PerfMetric>, suffix: &str, bytes: u64| {
        out.push(evaluate_metric(
            &format!("{prefix}_{suffix}"),
            mode,
            bytes / MIB,
            "MiB",
            None,
            None,
        ));
    };
    push_mib(metrics, "rss_mib", combined.working_set_bytes);
    push_mib(metrics, "private_mib", combined.private_bytes);
    if let Some(bytes) = combined.private_dirty_bytes {
        push_mib(metrics, "private_dirty_mib", bytes);
    }
    if let Some(bytes) = combined.rss_anon_bytes {
        push_mib(metrics, "rss_anon_mib", bytes);
    }
    if let Some(bytes) = combined.pss_bytes {
        push_mib(metrics, "pss_mib", bytes);
    }
}

/// Evaluates steady-state per-process and combined `bistre_app + bistre-daemon` metrics
/// after an interactive session on real hardware.
pub fn evaluate_interactive_metrics(
    app_mem: Option<ProcessMemory>,
    daemon_mem: Option<ProcessMemory>,
) -> Result<Vec<PerfMetric>, String> {
    let app =
        app_mem.ok_or_else(|| "desktop app steady-state memory sample is missing".to_owned())?;
    let daemon = daemon_mem
        .ok_or_else(|| "bistre-daemon was not running at interactive sample time".to_owned())?;
    let combined = CombinedMemoryFootprint::from_pair(app, daemon)?;

    let mut metrics = Vec::new();
    append_process_steady_metrics(&mut metrics, "desktop_steady", app);
    append_process_steady_metrics(&mut metrics, "daemon_steady", daemon);
    append_combined_footprint_metrics(&mut metrics, "interactive", "combined_steady", combined);
    Ok(metrics)
}

fn append_process_steady_metrics(metrics: &mut Vec<PerfMetric>, prefix: &str, mem: ProcessMemory) {
    metrics.push(evaluate_metric(
        &format!("{prefix}_rss_mib"),
        "interactive",
        mem.working_set_bytes / MIB,
        "MiB",
        None,
        None,
    ));
    if let Some(bytes) = mem.private_bytes {
        metrics.push(evaluate_metric(
            &format!("{prefix}_private_mib"),
            "interactive",
            bytes / MIB,
            "MiB",
            None,
            None,
        ));
    }
    if let Some(bytes) = mem.private_dirty_bytes {
        metrics.push(evaluate_metric(
            &format!("{prefix}_private_dirty_mib"),
            "interactive",
            bytes / MIB,
            "MiB",
            None,
            None,
        ));
    }
    if let Some(bytes) = mem.rss_anon_bytes {
        metrics.push(evaluate_metric(
            &format!("{prefix}_rss_anon_mib"),
            "interactive",
            bytes / MIB,
            "MiB",
            None,
            None,
        ));
    }
    if let Some(bytes) = mem.pss_bytes {
        metrics.push(evaluate_metric(
            &format!("{prefix}_pss_mib"),
            "interactive",
            bytes / MIB,
            "MiB",
            None,
            None,
        ));
    }
}

pub(super) fn push_pipe_line(
    stream: PipeStream,
    line: String,
    combined: &mut String,
    stderr_tail: &mut VecDeque<String>,
) {
    combined.push_str(&line);
    combined.push('\n');
    if stream == PipeStream::Stderr {
        if stderr_tail.len() == STDERR_TAIL_LIMIT {
            stderr_tail.pop_front();
        }
        stderr_tail.push_back(line);
    }
}

fn has_chat_ready_marker(combined: &str, probe_file: &Path) -> bool {
    if parse_perf_markers(combined).chat_ready_ms.is_some() {
        return true;
    }
    read_string_opt(probe_file)
        .is_some_and(|text| parse_perf_markers(&text).chat_ready_ms.is_some())
}

pub(super) fn format_stderr_tail(stderr_tail: &VecDeque<String>) -> String {
    stderr_tail
        .iter()
        .map(String::as_str)
        .collect::<Vec<_>>()
        .join("\n")
}

fn format_early_exit_error(status: ExitStatus, stderr_tail: &str) -> String {
    if stderr_tail.is_empty() {
        format!("interactive app exited early ({status}) before emitting chat_ready_ms")
    } else {
        format!(
            "interactive app exited early ({status}) before emitting chat_ready_ms; stderr tail:\n{stderr_tail}"
        )
    }
}

fn format_timeout_error(timeout: Duration, stderr_tail: &str) -> String {
    let secs = timeout.as_secs();
    if stderr_tail.is_empty() {
        format!("interactive app did not emit chat_ready_ms within {secs}s")
    } else {
        format!(
            "interactive app did not emit chat_ready_ms within {secs}s; stderr tail:\n{stderr_tail}"
        )
    }
}

pub(crate) fn wait_for_interactive_ready(
    child: &mut Child,
    collectors: PipeCollectors,
    probe_file: &Path,
    timeout: Duration,
) -> Result<PipeCollectors, String> {
    let deadline = Instant::now() + timeout;
    let mut combined = String::new();
    let mut stderr_tail = VecDeque::with_capacity(STDERR_TAIL_LIMIT);

    while Instant::now() < deadline {
        while let Ok((stream, line)) = collectors.try_recv() {
            push_pipe_line(stream, line, &mut combined, &mut stderr_tail);
        }
        if has_chat_ready_marker(&combined, probe_file) {
            return Ok(collectors);
        }
        match child.try_wait() {
            Ok(Some(status)) => {
                for (stream, line) in collectors.join_and_drain() {
                    push_pipe_line(stream, line, &mut combined, &mut stderr_tail);
                }
                let tail = format_stderr_tail(&stderr_tail);
                return Err(format_early_exit_error(status, &tail));
            }
            Ok(None) => {}
            Err(err) => {
                stop_child(child);
                collectors.join();
                return Err(format!("failed to poll interactive app status: {err}"));
            }
        }
        sleep_ms(100);
    }

    stop_child(child);
    for (stream, line) in collectors.join_and_drain() {
        push_pipe_line(stream, line, &mut combined, &mut stderr_tail);
    }
    let tail = format_stderr_tail(&stderr_tail);
    Err(format_timeout_error(timeout, &tail))
}

/// Runs a single local interactive steady-state probe: launches the release desktop app
/// with the seeded workspace, waits for readiness, lets the user exercise real flows
/// (or settles for `settle_secs`), then samples `bistre_app` and `bistre-daemon` together.
pub(super) fn run_interactive_perf(
    repo_root: &Path,
    platform: TargetPlatform,
    settle_secs: u64,
) -> Result<Vec<PerfMetric>, String> {
    let (daemon_path, app_path) = resolve_perf_binaries(repo_root, platform, false)?;
    let scratch = PerfScratch::prepare(&daemon_path, "bistre_perf_interactive")?;
    let probe_file = scratch.scratch_root.join("interactive_probe.txt");
    let env_owned = resolve_desktop_app_env(platform, &scratch.data_dir, &probe_file);
    let env_refs: Vec<(&str, &str)> = env_owned.iter().map(|(k, v)| (*k, v.as_str())).collect();

    let mut child = spawn_piped(&app_path, &[], &env_refs)?;
    let pid = child.id();
    let collectors = spawn_pipe_collectors(&mut child);
    let timeout = Duration::from_secs(INTERACTIVE_BOOT_TIMEOUT_SECS);
    let collectors = wait_for_interactive_ready(&mut child, collectors, &probe_file, timeout)?;

    if io::stdin().is_terminal() && settle_secs == 0 {
        let mut stderr = io::stderr().lock();
        writeln!(
            stderr,
            "bistre-tool perf interactive: run interactive flows in Bistre, then press Enter to sample..."
        )
        .map_err(|err| format!("failed to write interactive prompt: {err}"))?;
        stderr
            .flush()
            .map_err(|err| format!("failed to flush interactive prompt: {err}"))?;
        let mut line = String::new();
        io::stdin()
            .read_line(&mut line)
            .map_err(|err| format!("failed to read interactive prompt input: {err}"))?;
    } else if settle_secs > 0 {
        sleep_ms(settle_secs.saturating_mul(1000));
    }

    let app_mem = capture_process_memory(pid, platform);
    let daemon_mem = capture_daemon_memory(&scratch.data_dir, platform);

    stop_child(&mut child);
    collectors.join();

    evaluate_interactive_metrics(app_mem, daemon_mem)
}
