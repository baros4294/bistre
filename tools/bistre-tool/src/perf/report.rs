//! Desktop performance metric evaluation, marker parsing, and report rendering.

use std::collections::BTreeMap;
use std::sync::LazyLock;

use regex_lite::Regex;
use serde::{Deserialize, Serialize};

use crate::scan_util::{StaticRegex, push_fmt};
use crate::size_check::TargetPlatform;

use super::process::{LinuxRssBreakdown, ProcessMemory};
use super::vm_service::IsolateMemory;

/// Committed desktop performance and memory budgets (30 ms release AOT boot budget; 60 ms first-frame and 180 ms chat-ready hard-fail).
pub const DESKTOP_FIRST_FRAME_BUDGET_MS: u64 = 30;
pub const DESKTOP_FIRST_FRAME_HARD_FAIL_MS: u64 = 60;
pub const DESKTOP_CHAT_READY_BUDGET_MS: u64 = 30;
pub const DESKTOP_CHAT_READY_HARD_FAIL_MS: u64 = 180;
pub const LINUX_IDLE_PRIVATE_BUDGET_MIB: u64 = 75;
pub const LINUX_IDLE_PRIVATE_HARD_FAIL_MIB: u64 = 110;
pub const WINDOWS_IDLE_RSS_BUDGET_MIB: u64 = 120;
pub const WINDOWS_IDLE_RSS_HARD_FAIL_MIB: u64 = 160;
pub const WINDOWS_IDLE_PRIVATE_BUDGET_MIB: u64 = 75;
pub const WINDOWS_IDLE_PRIVATE_HARD_FAIL_MIB: u64 = 110;
pub const DAEMON_IDLE_RSS_BUDGET_MIB: u64 = 24;
pub const DAEMON_IDLE_RSS_HARD_FAIL_MIB: u64 = 32;
pub const DAEMON_IDLE_PRIVATE_BUDGET_MIB: u64 = 12;
pub const DAEMON_IDLE_PRIVATE_HARD_FAIL_MIB: u64 = 24;
pub const DART_VM_IDLE_HEAP_BUDGET_MIB: u64 = 30;
pub const DART_VM_IDLE_HEAP_HARD_FAIL_MIB: u64 = 40;

const MIB: u64 = 1024 * 1024;

pub(crate) static PROBE_KV_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r"([a-z0-9_]+)=([0-9.]+)"));

/// Threshold status for a single performance metric.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "UPPERCASE")]
pub enum MetricStatus {
    Ok,
    Over,
    Fail,
}

/// One measured performance metric and its budget evaluation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PerfMetric {
    pub name: String,
    pub mode: String,
    pub value: u64,
    pub unit: String,
    pub budget: Option<u64>,
    pub hard_fail: Option<u64>,
    pub status: MetricStatus,
}

/// Complete `bistre-tool perf` report.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PerfReport {
    pub platform: TargetPlatform,
    pub metrics: Vec<PerfMetric>,
    pub failures: usize,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub diagnostics: Vec<String>,
}

/// Parsed `[BISTRE_PERF]` startup readiness markers.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct PerfMarkers {
    pub first_frame_ms: Option<u64>,
    pub chat_ready_ms: Option<u64>,
    pub threads: Option<u64>,
}

/// Evaluates one integer metric against optional budget and hard-fail thresholds.
pub fn evaluate_metric(
    name: &str,
    mode: &str,
    value: u64,
    unit: &str,
    budget: Option<u64>,
    hard_fail: Option<u64>,
) -> PerfMetric {
    let status = if hard_fail.is_some_and(|cap| value > cap) {
        MetricStatus::Fail
    } else if budget.is_some_and(|cap| value > cap) {
        MetricStatus::Over
    } else {
        MetricStatus::Ok
    };
    PerfMetric {
        name: name.to_owned(),
        mode: mode.to_owned(),
        value,
        unit: unit.to_owned(),
        budget,
        hard_fail,
        status,
    }
}

/// Computes the median of a slice of `u64` samples (average of two middle values when even).
pub fn median_u64(samples: &[u64]) -> Option<u64> {
    if samples.is_empty() {
        return None;
    }
    let mut sorted = samples.to_vec();
    sorted.sort_unstable();
    let mid = sorted.len() / 2;
    if sorted.len() % 2 == 1 {
        sorted.get(mid).copied()
    } else {
        let lo = sorted.get(mid.saturating_sub(1)).copied()?;
        let hi = sorted.get(mid).copied()?;
        Some(lo.saturating_add(hi) / 2)
    }
}

/// Parses `key=value` pairs from `[BISTRE_PERF]` output or probe files.
pub fn parse_probe_kv(text: &str) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    let Ok(re) = PROBE_KV_RE.as_ref() else {
        return out;
    };
    for caps in re.captures_iter(text) {
        if let (Some(k), Some(v)) = (caps.get(1), caps.get(2)) {
            out.insert(k.as_str().to_owned(), v.as_str().to_owned());
        }
    }
    out
}

/// Parses `first_frame_ms`, `chat_ready_ms`, and `threads` from `[BISTRE_PERF]` output.
pub fn parse_perf_markers(text: &str) -> PerfMarkers {
    let kv = parse_probe_kv(text);
    PerfMarkers {
        first_frame_ms: kv.get("first_frame_ms").and_then(|v| parse_u64(v)),
        chat_ready_ms: kv.get("chat_ready_ms").and_then(|v| parse_u64(v)),
        threads: kv.get("threads").and_then(|v| parse_u64(v)),
    }
}

fn parse_u64(raw: &str) -> Option<u64> {
    match raw.parse::<u64>() {
        Ok(n) => Some(n),
        Err(_) => None,
    }
}

/// Formats a concise `smaps_rollup` diagnostic line for Linux desktop memory metrics.
pub fn format_linux_rss_breakdown(breakdown: &LinuxRssBreakdown) -> String {
    let mut parts = Vec::new();
    if let Some(bytes) = breakdown.rss_anon_bytes {
        parts.push(format!("RssAnon={}MiB", bytes / MIB));
    }
    if let Some(bytes) = breakdown.rss_file_bytes {
        parts.push(format!("RssFile={}MiB", bytes / MIB));
    }
    if let Some(bytes) = breakdown.rss_shmem_bytes {
        parts.push(format!("RssShmem={}MiB", bytes / MIB));
    }
    if let Some(bytes) = breakdown.pss_bytes {
        parts.push(format!("Pss={}MiB", bytes / MIB));
    }
    format!(
        "desktop_idle_rss_mib smaps_rollup breakdown: {}",
        parts.join(" ")
    )
}

/// Returns diagnostic lines when a gated desktop idle memory metric exceeds its budget.
pub fn collect_release_diagnostics(
    metrics: &[PerfMetric],
    idle_app_rss_breakdown: Option<LinuxRssBreakdown>,
) -> Vec<String> {
    let memory_over_budget = metrics.iter().any(|m| {
        matches!(
            m.name.as_str(),
            "desktop_idle_rss_mib" | "desktop_idle_private_mib"
        ) && m.status != MetricStatus::Ok
    });
    if memory_over_budget && let Some(breakdown) = idle_app_rss_breakdown {
        return vec![format_linux_rss_breakdown(&breakdown)];
    }
    Vec::new()
}

fn append_linux_memory_telemetry(metrics: &mut Vec<PerfMetric>, app_mem: ProcessMemory) {
    let breakdown = [
        ("desktop_idle_rss_anon_mib", app_mem.rss_anon_bytes),
        ("desktop_idle_rss_file_mib", app_mem.rss_file_bytes),
        ("desktop_idle_rss_shmem_mib", app_mem.rss_shmem_bytes),
        ("desktop_idle_pss_mib", app_mem.pss_bytes),
        (
            "desktop_idle_private_dirty_mib",
            app_mem.private_dirty_bytes,
        ),
        (
            "desktop_idle_private_clean_mib",
            app_mem.private_clean_bytes,
        ),
    ];
    for (name, bytes) in breakdown {
        if let Some(raw_bytes) = bytes {
            metrics.push(evaluate_metric(
                name,
                "release",
                raw_bytes / MIB,
                "MiB",
                None,
                None,
            ));
        }
    }
}

fn platform_idle_memory_budgets(
    platform: TargetPlatform,
) -> (Option<u64>, Option<u64>, Option<u64>, Option<u64>) {
    match platform {
        TargetPlatform::Linux => (
            None,
            None,
            Some(LINUX_IDLE_PRIVATE_BUDGET_MIB),
            Some(LINUX_IDLE_PRIVATE_HARD_FAIL_MIB),
        ),
        TargetPlatform::Windows => (
            Some(WINDOWS_IDLE_RSS_BUDGET_MIB),
            Some(WINDOWS_IDLE_RSS_HARD_FAIL_MIB),
            Some(WINDOWS_IDLE_PRIVATE_BUDGET_MIB),
            Some(WINDOWS_IDLE_PRIVATE_HARD_FAIL_MIB),
        ),
    }
}

/// Evaluates release startup, chat-ready, and 10s idle app/daemon memory budgets.
pub fn evaluate_release_metrics(
    platform: TargetPlatform,
    first_frames: &[u64],
    chat_readies: &[u64],
    idle_app_mem: Option<ProcessMemory>,
    idle_daemon_mem: Option<ProcessMemory>,
) -> Result<Vec<PerfMetric>, String> {
    let median_ff = median_u64(first_frames)
        .ok_or_else(|| "no cold-start first_frame_ms samples collected".to_owned())?;
    let median_chat_ready =
        median_u64(chat_readies).ok_or_else(|| "no chat_ready_ms samples collected".to_owned())?;
    let app_mem =
        idle_app_mem.ok_or_else(|| "desktop app idle memory sample is missing".to_owned())?;
    let daemon_mem = idle_daemon_mem
        .ok_or_else(|| "bistre-daemon was not running at idle sample time".to_owned())?;
    let app_priv = app_mem
        .private_bytes
        .ok_or_else(|| "desktop app idle private memory sample is missing".to_owned())?;
    let daemon_priv = daemon_mem
        .private_bytes
        .ok_or_else(|| "bistre-daemon idle private memory sample is missing".to_owned())?;

    let mut metrics = build_release_metric_list(
        platform,
        median_ff,
        median_chat_ready,
        app_mem,
        app_priv,
        daemon_mem,
        daemon_priv,
    );
    if platform == TargetPlatform::Linux {
        append_linux_memory_telemetry(&mut metrics, app_mem);
    }
    if let Ok(combined) =
        super::interactive::CombinedMemoryFootprint::from_pair(app_mem, daemon_mem)
    {
        super::interactive::append_combined_footprint_metrics(
            &mut metrics,
            "release",
            "combined_idle",
            combined,
        );
    }
    Ok(metrics)
}

fn build_release_metric_list(
    platform: TargetPlatform,
    median_ff: u64,
    median_chat_ready: u64,
    app_mem: ProcessMemory,
    app_priv: u64,
    daemon_mem: ProcessMemory,
    daemon_priv: u64,
) -> Vec<PerfMetric> {
    let (rss_budget, rss_hard_fail, priv_budget, priv_hard_fail) =
        platform_idle_memory_budgets(platform);
    let mib_metric = |name, bytes: u64, budget, hard_fail| {
        evaluate_metric(name, "release", bytes / MIB, "MiB", budget, hard_fail)
    };
    vec![
        evaluate_metric(
            "desktop_first_frame_ms",
            "release",
            median_ff,
            "ms",
            Some(DESKTOP_FIRST_FRAME_BUDGET_MS),
            Some(DESKTOP_FIRST_FRAME_HARD_FAIL_MS),
        ),
        evaluate_metric(
            "desktop_chat_ready_ms",
            "release",
            median_chat_ready,
            "ms",
            Some(DESKTOP_CHAT_READY_BUDGET_MS),
            Some(DESKTOP_CHAT_READY_HARD_FAIL_MS),
        ),
        mib_metric(
            "desktop_idle_rss_mib",
            app_mem.working_set_bytes,
            rss_budget,
            rss_hard_fail,
        ),
        mib_metric(
            "desktop_idle_private_mib",
            app_priv,
            priv_budget,
            priv_hard_fail,
        ),
        mib_metric(
            "daemon_idle_rss_mib",
            daemon_mem.working_set_bytes,
            Some(DAEMON_IDLE_RSS_BUDGET_MIB),
            Some(DAEMON_IDLE_RSS_HARD_FAIL_MIB),
        ),
        mib_metric(
            "daemon_idle_private_mib",
            daemon_priv,
            Some(DAEMON_IDLE_PRIVATE_BUDGET_MIB),
            Some(DAEMON_IDLE_PRIVATE_HARD_FAIL_MIB),
        ),
    ]
}

/// Evaluates 1-pass desktop live UI boot smoke telemetry without VM latency/RSS hard-fail ratchets.
pub fn evaluate_smoke_metrics(
    first_frame_ms: Option<u64>,
    chat_ready_ms: Option<u64>,
    daemon_mem: Option<ProcessMemory>,
) -> Result<Vec<PerfMetric>, String> {
    let ff = first_frame_ms
        .ok_or_else(|| "smoke run did not emit first_frame_ms readiness marker".to_owned())?;
    let cr = chat_ready_ms
        .ok_or_else(|| "smoke run did not emit chat_ready_ms readiness marker".to_owned())?;
    let daemon =
        daemon_mem.ok_or_else(|| "bistre-daemon was not running at smoke check time".to_owned())?;
    Ok(vec![
        evaluate_metric("desktop_first_frame_ms", "smoke", ff, "ms", None, None),
        evaluate_metric("desktop_chat_ready_ms", "smoke", cr, "ms", None, None),
        evaluate_metric(
            "daemon_rss_mib",
            "smoke",
            daemon.working_set_bytes / MIB,
            "MiB",
            None,
            None,
        ),
    ])
}

/// Evaluates profile Dart VM idle heap budgets after verifying `chat_ready_ms` and daemon liveness.
pub fn evaluate_profile_metrics(
    chat_ready_ms: Option<u64>,
    idle_daemon_mem: Option<ProcessMemory>,
    iso: IsolateMemory,
) -> Result<Vec<PerfMetric>, String> {
    let _ready_ms = chat_ready_ms
        .ok_or_else(|| "profile app did not emit chat_ready_ms before idle sampling".to_owned())?;
    let _daemon_mem = idle_daemon_mem
        .ok_or_else(|| "bistre-daemon was not running at profile idle sample time".to_owned())?;
    Ok(vec![
        evaluate_metric(
            "dart_vm_idle_heap_mib",
            "profile",
            iso.owned_bytes() / MIB,
            "MiB",
            Some(DART_VM_IDLE_HEAP_BUDGET_MIB),
            Some(DART_VM_IDLE_HEAP_HARD_FAIL_MIB),
        ),
        evaluate_metric(
            "dart_vm_heap_usage_mib",
            "profile",
            iso.heap_usage_bytes / MIB,
            "MiB",
            None,
            None,
        ),
        evaluate_metric(
            "dart_vm_external_usage_mib",
            "profile",
            iso.external_usage_bytes / MIB,
            "MiB",
            None,
            None,
        ),
    ])
}

/// Formats a human-readable summary of `report`.
pub fn format_perf_report(report: &PerfReport) -> String {
    let mut out = format!("bistre-tool perf ({})\n", report.platform.as_str());
    for m in &report.metrics {
        let tag = match m.status {
            MetricStatus::Ok => "OK  ",
            MetricStatus::Over => "OVER",
            MetricStatus::Fail => "FAIL",
        };
        let budget_desc = match (m.budget, m.hard_fail) {
            (Some(b), Some(hf)) => format!(" [budget {b}{}, hard-fail {hf}{}]", m.unit, m.unit),
            (Some(b), None) => format!(" [budget {b}{}]", m.unit),
            (None, Some(hf)) => format!(" [hard-fail {hf}{}]", m.unit),
            (None, None) => String::new(),
        };
        push_fmt(
            &mut out,
            format_args!(
                "  {tag} [{}] {:<32} {:>6}{}{}\n",
                m.mode, m.name, m.value, m.unit, budget_desc
            ),
        );
    }
    for diag in &report.diagnostics {
        push_fmt(&mut out, format_args!("  DIAG {diag}\n"));
    }
    if report.failures == 0 {
        out.push_str("perf: PASS\n");
    } else {
        push_fmt(
            &mut out,
            format_args!("perf: FAIL ({} budget violation(s))\n", report.failures),
        );
    }
    out
}
