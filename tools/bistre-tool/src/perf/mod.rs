//! Desktop cold-start, idle RSS, and Dart VM profile heap probes (`bistre-tool perf`).

pub(crate) mod interactive;
mod process;
pub(crate) mod report;
mod seed;
pub(crate) mod vm_service;

use std::io::{BufRead, BufReader, Read};
use std::path::Path;
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use crate::io_util::{read_string_opt, sleep_ms, spawn_piped};
use crate::size_check::TargetPlatform;

pub use interactive::{
    CombinedMemoryFootprint, append_combined_footprint_metrics, evaluate_interactive_metrics,
};
pub use process::{
    LinuxRssBreakdown, LinuxSmapsRollup, ProcessMemory, normalize_windows_match_path,
    parse_daemon_pid_file, parse_linux_proc_memory, parse_linux_proc_status,
    parse_linux_smaps_rollup, parse_windows_cim_memory_json, parse_windows_daemon_cim_json,
};
pub use report::{
    DAEMON_IDLE_PRIVATE_BUDGET_MIB, DAEMON_IDLE_PRIVATE_HARD_FAIL_MIB, DAEMON_IDLE_RSS_BUDGET_MIB,
    DAEMON_IDLE_RSS_HARD_FAIL_MIB, DART_VM_IDLE_HEAP_BUDGET_MIB, DART_VM_IDLE_HEAP_HARD_FAIL_MIB,
    DESKTOP_CHAT_READY_BUDGET_MS, DESKTOP_CHAT_READY_HARD_FAIL_MS, DESKTOP_FIRST_FRAME_BUDGET_MS,
    DESKTOP_FIRST_FRAME_HARD_FAIL_MS, LINUX_IDLE_PRIVATE_BUDGET_MIB,
    LINUX_IDLE_PRIVATE_HARD_FAIL_MIB, MetricStatus, PerfMarkers, PerfMetric, PerfReport,
    WINDOWS_IDLE_PRIVATE_BUDGET_MIB, WINDOWS_IDLE_PRIVATE_HARD_FAIL_MIB,
    WINDOWS_IDLE_RSS_BUDGET_MIB, WINDOWS_IDLE_RSS_HARD_FAIL_MIB, collect_release_diagnostics,
    evaluate_metric, evaluate_profile_metrics, evaluate_release_metrics,
    format_linux_rss_breakdown, format_perf_report, median_u64, parse_perf_markers, parse_probe_kv,
};
pub use seed::{PERF_SYNTHETIC_CHATS, build_desktop_app_env, linux_has_drm_render_node};
pub use vm_service::{
    IsolateMemory, parse_http_host_port_path, parse_vm_memory_usage, parse_vm_service_uri,
    query_dart_vm_memory,
};

use process::{capture_daemon_memory, capture_process_memory};
use seed::{PerfScratch, resolve_desktop_app_env, resolve_perf_binaries};

const PROBE_TIMEOUT_SECS: u64 = 40;

/// Which desktop build mode(s) `bistre-tool perf` should probe.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PerfMode {
    All,
    Release,
    Profile,
    Interactive,
}

impl PerfMode {
    /// Parses a CLI `--mode` flag (`all`, `release`, `profile`, or `interactive`).
    pub fn parse(raw: &str) -> Result<Self, String> {
        match raw.to_ascii_lowercase().as_str() {
            "all" => Ok(Self::All),
            "release" => Ok(Self::Release),
            "profile" => Ok(Self::Profile),
            "interactive" => Ok(Self::Interactive),
            other => Err(format!(
                "invalid perf mode `{other}` (expected `all`, `release`, `profile`, or `interactive`)"
            )),
        }
    }
}

/// CLI options for `bistre-tool perf`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PerfOptions {
    pub mode: PerfMode,
    pub runs: usize,
    pub settle_secs: u64,
}

impl Default for PerfOptions {
    fn default() -> Self {
        Self {
            mode: PerfMode::All,
            runs: 3,
            settle_secs: 10,
        }
    }
}

/// Runs desktop release and/or profile performance probes and enforces committed budgets.
pub fn run_perf(repo_root: &Path, opts: &PerfOptions) -> Result<PerfReport, String> {
    let platform = TargetPlatform::current();
    let mut metrics = Vec::new();
    let mut diagnostics = Vec::new();

    if matches!(opts.mode, PerfMode::All | PerfMode::Release) {
        let (release_metrics, release_diagnostics) = run_release_perf(repo_root, platform, opts)?;
        metrics.extend(release_metrics);
        diagnostics.extend(release_diagnostics);
    }
    if matches!(opts.mode, PerfMode::All | PerfMode::Profile) {
        metrics.extend(run_profile_perf(repo_root, platform, opts)?);
    }
    if opts.mode == PerfMode::Interactive {
        metrics.extend(interactive::run_interactive_perf(
            repo_root,
            platform,
            opts.settle_secs,
        )?);
    }

    let failures = metrics
        .iter()
        .filter(|m| m.status == MetricStatus::Fail)
        .count();

    Ok(PerfReport {
        platform,
        metrics,
        failures,
        diagnostics,
    })
}

fn run_release_perf(
    repo_root: &Path,
    platform: TargetPlatform,
    opts: &PerfOptions,
) -> Result<(Vec<PerfMetric>, Vec<String>), String> {
    let (daemon_path, app_path) = resolve_perf_binaries(repo_root, platform, false)?;
    let scratch = PerfScratch::prepare(&daemon_path, "bistre_perf_rel")?;

    let run_count = opts.runs.max(1);
    let mut first_frames = Vec::with_capacity(run_count);
    let mut chat_readies = Vec::with_capacity(run_count);
    let mut idle_app_mem: Option<ProcessMemory> = None;
    let mut idle_daemon_mem: Option<ProcessMemory> = None;

    for run_idx in 0..run_count {
        let probe_file = scratch.scratch_root.join(format!("probe_{run_idx}.txt"));
        let capture_idle = run_idx == 0;
        let pass = run_app_pass(
            &app_path,
            &scratch.data_dir,
            &probe_file,
            platform,
            capture_idle,
            opts.settle_secs,
        )?;
        let ff = pass
            .first_frame_ms
            .ok_or_else(|| format!("release run {run_idx} did not emit first_frame_ms"))?;
        let cr = pass
            .chat_ready_ms
            .ok_or_else(|| format!("release run {run_idx} did not emit chat_ready_ms"))?;
        first_frames.push(ff);
        chat_readies.push(cr);
        if capture_idle {
            idle_app_mem = pass.idle_app_mem;
            idle_daemon_mem = pass.idle_daemon_mem;
        }
    }

    let metrics = evaluate_release_metrics(
        platform,
        &first_frames,
        &chat_readies,
        idle_app_mem,
        idle_daemon_mem,
    )?;
    let idle_app_rss_breakdown = idle_app_mem.and_then(LinuxRssBreakdown::from_process_memory);
    let diagnostics = collect_release_diagnostics(&metrics, idle_app_rss_breakdown);
    Ok((metrics, diagnostics))
}

fn run_profile_perf(
    repo_root: &Path,
    platform: TargetPlatform,
    opts: &PerfOptions,
) -> Result<Vec<PerfMetric>, String> {
    let (daemon_path, app_path) = resolve_perf_binaries(repo_root, platform, true)?;
    let scratch = PerfScratch::prepare(&daemon_path, "bistre_perf_prof")?;

    let probe_file = scratch.scratch_root.join("profile_probe.txt");
    let env_owned = resolve_desktop_app_env(platform, &scratch.data_dir, &probe_file);
    let env_refs: Vec<(&str, &str)> = env_owned.iter().map(|(k, v)| (*k, v.as_str())).collect();
    let mut child = spawn_piped(&app_path, &[], &env_refs)?;

    let collectors = spawn_pipe_collectors(&mut child);
    let deadline = Instant::now() + Duration::from_secs(PROBE_TIMEOUT_SECS);
    let mut vm_uri: Option<String> = None;
    let mut chat_ready_ms: Option<u64> = None;

    while Instant::now() < deadline {
        drain_profile_lines(&collectors, &mut vm_uri, &mut chat_ready_ms);
        if chat_ready_ms.is_none()
            && let Some(text) = read_string_opt(&probe_file)
        {
            chat_ready_ms = parse_perf_markers(&text).chat_ready_ms;
        }
        if vm_uri.is_some() && chat_ready_ms.is_some() {
            break;
        }
        sleep_ms(100);
    }

    let result = match (vm_uri, chat_ready_ms) {
        (Some(uri), Some(ready_ms)) => {
            if opts.settle_secs > 0 {
                sleep_ms(opts.settle_secs.saturating_mul(1000));
            }
            let idle_daemon_mem = capture_daemon_memory(&scratch.data_dir, platform);
            let iso = query_dart_vm_memory(&uri)?;
            evaluate_profile_metrics(Some(ready_ms), idle_daemon_mem, iso)
        }
        (None, _) => Err(format!(
            "profile app did not print a Dart VM service URI within {PROBE_TIMEOUT_SECS}s"
        )),
        (Some(_), None) => Err(format!(
            "profile app did not emit chat_ready_ms within {PROBE_TIMEOUT_SECS}s"
        )),
    };

    let _ = child.kill();
    let _ = child.wait();
    collectors.join();
    result
}

struct AppPassResult {
    first_frame_ms: Option<u64>,
    chat_ready_ms: Option<u64>,
    idle_app_mem: Option<ProcessMemory>,
    idle_daemon_mem: Option<ProcessMemory>,
}

fn run_app_pass(
    app_path: &Path,
    data_dir: &Path,
    probe_file: &Path,
    platform: TargetPlatform,
    capture_idle: bool,
    settle_secs: u64,
) -> Result<AppPassResult, String> {
    let env_owned = resolve_desktop_app_env(platform, data_dir, probe_file);
    let env_refs: Vec<(&str, &str)> = env_owned.iter().map(|(k, v)| (*k, v.as_str())).collect();
    let mut child = spawn_piped(app_path, &[], &env_refs)?;
    let pid = child.id();
    let collectors = spawn_pipe_collectors(&mut child);
    let deadline = Instant::now() + Duration::from_secs(PROBE_TIMEOUT_SECS);
    let mut combined = String::new();
    let mut first_frame_ms: Option<u64> = None;
    let mut chat_ready_ms: Option<u64> = None;

    while Instant::now() < deadline {
        while let Ok((_, line)) = collectors.try_recv() {
            combined.push_str(&line);
            combined.push('\n');
        }
        let log_markers = parse_perf_markers(&combined);
        first_frame_ms = first_frame_ms.or(log_markers.first_frame_ms);
        chat_ready_ms = chat_ready_ms.or(log_markers.chat_ready_ms);
        if (first_frame_ms.is_none() || chat_ready_ms.is_none())
            && let Some(text) = read_string_opt(probe_file)
        {
            let file_markers = parse_perf_markers(&text);
            first_frame_ms = first_frame_ms.or(file_markers.first_frame_ms);
            chat_ready_ms = chat_ready_ms.or(file_markers.chat_ready_ms);
        }
        if first_frame_ms.is_some() && chat_ready_ms.is_some() {
            break;
        }
        sleep_ms(100);
    }

    let mut idle_app_mem = None;
    let mut idle_daemon_mem = None;
    if capture_idle && first_frame_ms.is_some() && chat_ready_ms.is_some() {
        if settle_secs > 0 {
            sleep_ms(settle_secs.saturating_mul(1000));
        }
        idle_app_mem = capture_process_memory(pid, platform);
        idle_daemon_mem = capture_daemon_memory(data_dir, platform);
    }

    let _ = child.kill();
    let _ = child.wait();
    collectors.join();

    if capture_idle && chat_ready_ms.is_some() && idle_daemon_mem.is_none() {
        return Err("bistre-daemon was not running at idle sample time".to_owned());
    }

    Ok(AppPassResult {
        first_frame_ms,
        chat_ready_ms,
        idle_app_mem,
        idle_daemon_mem,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum PipeStream {
    Stdout,
    Stderr,
}

#[derive(Debug)]
pub(crate) struct PipeCollectors {
    rx: mpsc::Receiver<(PipeStream, String)>,
    handles: Vec<thread::JoinHandle<()>>,
}

impl PipeCollectors {
    pub(super) fn try_recv(&self) -> Result<(PipeStream, String), mpsc::TryRecvError> {
        self.rx.try_recv()
    }

    pub(crate) fn join(self) {
        drop(self.rx);
        for handle in self.handles {
            let _ = handle.join();
        }
    }

    pub(super) fn join_and_drain(self) -> Vec<(PipeStream, String)> {
        let Self { rx, handles } = self;
        for handle in handles {
            let _ = handle.join();
        }
        rx.into_iter().collect()
    }
}

fn spawn_line_reader<R: Read + Send + 'static>(
    reader: R,
    stream: PipeStream,
    tx: mpsc::Sender<(PipeStream, String)>,
) -> thread::JoinHandle<()> {
    thread::spawn(move || {
        for line in BufReader::new(reader).lines().map_while(|l| match l {
            Ok(s) => Some(s),
            Err(_) => None,
        }) {
            if tx.send((stream, line)).is_err() {
                break;
            }
        }
    })
}

pub(crate) fn spawn_pipe_collectors(child: &mut std::process::Child) -> PipeCollectors {
    let (tx, rx) = mpsc::channel();
    let mut handles = Vec::new();
    if let Some(stdout) = child.stdout.take() {
        handles.push(spawn_line_reader(stdout, PipeStream::Stdout, tx.clone()));
    }
    if let Some(stderr) = child.stderr.take() {
        handles.push(spawn_line_reader(stderr, PipeStream::Stderr, tx));
    }
    PipeCollectors { rx, handles }
}

fn drain_profile_lines(
    collectors: &PipeCollectors,
    vm_uri: &mut Option<String>,
    chat_ready_ms: &mut Option<u64>,
) {
    while let Ok((_, line)) = collectors.try_recv() {
        if vm_uri.is_none()
            && let Some(found) = parse_vm_service_uri(&line)
        {
            *vm_uri = Some(found);
        }
        if chat_ready_ms.is_none()
            && let Some(ms) = parse_perf_markers(&line).chat_ready_ms
        {
            *chat_ready_ms = Some(ms);
        }
    }
}
