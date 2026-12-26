//! Desktop cold-start, idle RSS, and Dart VM profile heap probes (`bistre-tool perf`).

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::fs;
use std::io::{BufRead, BufReader, Read, Write as _};
use std::net::TcpStream;
use std::path::{Path, PathBuf};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

use regex_lite::Regex;
use serde::{Deserialize, Serialize};

use crate::io_util::{
    canonicalize_existing_dir, create_scratch_dir, path_is_file, read_string_opt, run_cmd,
    run_program, sleep_ms, spawn_piped, strip_windows_verbatim_str,
};
use crate::size_check::TargetPlatform;

/// Committed Spec 11 desktop performance and memory budgets.
pub const DESKTOP_FIRST_FRAME_BUDGET_MS: u64 = 400;
pub const DESKTOP_FIRST_FRAME_HARD_FAIL_MS: u64 = 600;
pub const DESKTOP_CHAT_READY_BUDGET_MS: u64 = 600;
pub const DESKTOP_CHAT_READY_HARD_FAIL_MS: u64 = 1000;
pub const LINUX_IDLE_PRIVATE_BUDGET_MIB: u64 = 120;
pub const LINUX_IDLE_PRIVATE_HARD_FAIL_MIB: u64 = 160;
pub const WINDOWS_IDLE_RSS_BUDGET_MIB: u64 = 75;
pub const WINDOWS_IDLE_RSS_HARD_FAIL_MIB: u64 = 120;
pub const WINDOWS_IDLE_PRIVATE_BUDGET_MIB: u64 = 75;
pub const WINDOWS_IDLE_PRIVATE_HARD_FAIL_MIB: u64 = 120;
pub const DAEMON_IDLE_RSS_BUDGET_MIB: u64 = 24;
pub const DAEMON_IDLE_RSS_HARD_FAIL_MIB: u64 = 32;
pub const DAEMON_IDLE_PRIVATE_BUDGET_MIB: u64 = 12;
pub const DAEMON_IDLE_PRIVATE_HARD_FAIL_MIB: u64 = 24;
pub const DART_VM_IDLE_HEAP_BUDGET_MIB: u64 = 35;
pub const DART_VM_IDLE_HEAP_HARD_FAIL_MIB: u64 = 50;
pub const PERF_SYNTHETIC_CHATS: usize = 300;
const PROBE_TIMEOUT_SECS: u64 = 40;
const WS_TIMEOUT_SECS: u64 = 20;

/// Which desktop build mode(s) `bistre-tool perf` should probe.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PerfMode {
    All,
    Release,
    Profile,
}

impl PerfMode {
    /// Parses a CLI `--mode` flag (`all`, `release`, or `profile`).
    pub fn parse(raw: &str) -> Result<Self, String> {
        match raw.to_ascii_lowercase().as_str() {
            "all" => Ok(Self::All),
            "release" => Ok(Self::Release),
            "profile" => Ok(Self::Profile),
            other => Err(format!(
                "invalid perf mode `{other}` (expected `all`, `release`, or `profile`)"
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

/// Linux RSS breakdown from `/proc/<pid>/status` and `/proc/<pid>/smaps_rollup`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LinuxRssBreakdown {
    pub rss_anon_bytes: Option<u64>,
    pub rss_file_bytes: Option<u64>,
    pub rss_shmem_bytes: Option<u64>,
    pub pss_bytes: Option<u64>,
}

impl LinuxRssBreakdown {
    /// Extracts the Linux RSS/PSS breakdown from an already-parsed [`ProcessMemory`] snapshot.
    pub const fn from_process_memory(mem: ProcessMemory) -> Option<Self> {
        if mem.rss_anon_bytes.is_none()
            && mem.rss_file_bytes.is_none()
            && mem.rss_shmem_bytes.is_none()
            && mem.pss_bytes.is_none()
        {
            return None;
        }
        Some(Self {
            rss_anon_bytes: mem.rss_anon_bytes,
            rss_file_bytes: mem.rss_file_bytes,
            rss_shmem_bytes: mem.rss_shmem_bytes,
            pss_bytes: mem.pss_bytes,
        })
    }
}

/// OS-level process memory snapshot.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProcessMemory {
    pub working_set_bytes: u64,
    pub private_bytes: Option<u64>,
    pub thread_count: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rss_anon_bytes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rss_file_bytes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rss_shmem_bytes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pss_bytes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub private_clean_bytes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub private_dirty_bytes: Option<u64>,
}

/// Parsed Linux `/proc/<pid>/smaps_rollup` private and proportional memory counters (in bytes).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LinuxSmapsRollup {
    pub pss_bytes: u64,
    pub private_clean_bytes: u64,
    pub private_dirty_bytes: u64,
}

impl LinuxSmapsRollup {
    /// Total private resident bytes (`Private_Dirty + Private_Clean`).
    pub const fn private_bytes(self) -> u64 {
        self.private_dirty_bytes
            .saturating_add(self.private_clean_bytes)
    }
}

/// Dart VM main-isolate memory usage snapshot from `getMemoryUsage`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct IsolateMemory {
    pub heap_usage_bytes: u64,
    pub heap_capacity_bytes: u64,
    pub external_usage_bytes: u64,
}

impl IsolateMemory {
    /// Total Dart-owned bytes (`heapCapacity + externalUsage`), matching Spec 11.
    pub const fn owned_bytes(self) -> u64 {
        self.heap_capacity_bytes
            .saturating_add(self.external_usage_bytes)
    }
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
    let Ok(re) = Regex::new(r"([a-z0-9_]+)=([0-9.]+)") else {
        return out;
    };
    for caps in re.captures_iter(text) {
        if let (Some(k), Some(v)) = (caps.get(1), caps.get(2)) {
            out.insert(k.as_str().to_owned(), v.as_str().to_owned());
        }
    }
    out
}

/// Parsed `[BISTRE_PERF]` startup readiness markers.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct PerfMarkers {
    pub first_frame_ms: Option<u64>,
    pub chat_ready_ms: Option<u64>,
    pub threads: Option<u64>,
}

/// Parses `first_frame_ms`, `chat_ready_ms`, and `threads` from `[BISTRE_PERF]` output.
pub fn parse_perf_markers(text: &str) -> PerfMarkers {
    let kv = parse_probe_kv(text);
    PerfMarkers {
        first_frame_ms: kv.get("first_frame_ms").and_then(|v| parse_u64_str(v)),
        chat_ready_ms: kv.get("chat_ready_ms").and_then(|v| parse_u64_str(v)),
        threads: kv.get("threads").and_then(|v| parse_u64_str(v)),
    }
}

fn parse_u64_str(raw: &str) -> Option<u64> {
    match raw.parse::<u64>() {
        Ok(n) => Some(n),
        Err(_) => None,
    }
}

/// Parses Linux `/proc/<pid>/smaps_rollup` into [`LinuxSmapsRollup`].
pub fn parse_linux_smaps_rollup(smaps_text: &str) -> Option<LinuxSmapsRollup> {
    let mut pss_kb: Option<u64> = None;
    let mut private_clean_kb: Option<u64> = None;
    let mut private_dirty_kb: Option<u64> = None;

    for line in smaps_text.lines() {
        if let Some(rest) = line.strip_prefix("Pss:") {
            pss_kb = parse_first_u64(rest);
        } else if let Some(rest) = line.strip_prefix("Private_Clean:") {
            private_clean_kb = parse_first_u64(rest);
        } else if let Some(rest) = line.strip_prefix("Private_Dirty:") {
            private_dirty_kb = parse_first_u64(rest);
        }
    }

    Some(LinuxSmapsRollup {
        pss_bytes: pss_kb?.saturating_mul(1024),
        private_clean_bytes: private_clean_kb?.saturating_mul(1024),
        private_dirty_bytes: private_dirty_kb?.saturating_mul(1024),
    })
}

/// Parses Linux `/proc/<pid>/status` into a [`ProcessMemory`] snapshot.
pub fn parse_linux_proc_status(status_text: &str) -> Option<ProcessMemory> {
    let mut vm_rss_kb: Option<u64> = None;
    let mut rss_anon_kb: Option<u64> = None;
    let mut rss_file_kb: Option<u64> = None;
    let mut rss_shmem_kb: Option<u64> = None;
    let mut threads: Option<u32> = None;

    for line in status_text.lines() {
        if let Some(rest) = line.strip_prefix("VmRSS:") {
            vm_rss_kb = parse_first_u64(rest);
        } else if let Some(rest) = line.strip_prefix("RssAnon:") {
            rss_anon_kb = parse_first_u64(rest);
        } else if let Some(rest) = line.strip_prefix("RssFile:") {
            rss_file_kb = parse_first_u64(rest);
        } else if let Some(rest) = line.strip_prefix("RssShmem:") {
            rss_shmem_kb = parse_first_u64(rest);
        } else if let Some(rest) = line.strip_prefix("Threads:") {
            threads = parse_first_u64(rest).and_then(|v| match u32::try_from(v) {
                Ok(n) => Some(n),
                Err(_) => None,
            });
        }
    }

    let ws_kb = vm_rss_kb?;
    let rss_anon_bytes = rss_anon_kb.map(|kb| kb.saturating_mul(1024));
    Some(ProcessMemory {
        working_set_bytes: ws_kb.saturating_mul(1024),
        private_bytes: rss_anon_bytes,
        thread_count: threads,
        rss_anon_bytes,
        rss_file_bytes: rss_file_kb.map(|kb| kb.saturating_mul(1024)),
        rss_shmem_bytes: rss_shmem_kb.map(|kb| kb.saturating_mul(1024)),
        ..ProcessMemory::default()
    })
}

/// Parses Linux `/proc/<pid>/status` and optional `/proc/<pid>/smaps_rollup` into [`ProcessMemory`].
///
/// Uses `Private_Dirty + Private_Clean` from `smaps_rollup` when available, falling back
/// deterministically to `RssAnon` from `status` if `smaps_rollup` is unavailable.
pub fn parse_linux_proc_memory(
    status_text: &str,
    smaps_rollup_text: Option<&str>,
) -> Option<ProcessMemory> {
    let mut mem = parse_linux_proc_status(status_text)?;
    if let Some(smaps) = smaps_rollup_text.and_then(parse_linux_smaps_rollup) {
        mem.private_bytes = Some(smaps.private_bytes());
        mem.pss_bytes = Some(smaps.pss_bytes);
        mem.private_clean_bytes = Some(smaps.private_clean_bytes);
        mem.private_dirty_bytes = Some(smaps.private_dirty_bytes);
    }
    Some(mem)
}

/// Formats a concise `smaps_rollup` diagnostic line for Linux desktop memory metrics.
pub fn format_linux_rss_breakdown(breakdown: &LinuxRssBreakdown) -> String {
    let mut parts = Vec::new();
    if let Some(bytes) = breakdown.rss_anon_bytes {
        parts.push(format!("RssAnon={}MiB", bytes / (1024 * 1024)));
    }
    if let Some(bytes) = breakdown.rss_file_bytes {
        parts.push(format!("RssFile={}MiB", bytes / (1024 * 1024)));
    }
    if let Some(bytes) = breakdown.rss_shmem_bytes {
        parts.push(format!("RssShmem={}MiB", bytes / (1024 * 1024)));
    }
    if let Some(bytes) = breakdown.pss_bytes {
        parts.push(format!("Pss={}MiB", bytes / (1024 * 1024)));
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

fn parse_windows_cim_memory_obj(
    obj: &serde_json::Map<String, serde_json::Value>,
) -> Option<ProcessMemory> {
    let ws = obj
        .get("WorkingSetSize")
        .or_else(|| obj.get("WorkingSet"))
        .and_then(serde_json::Value::as_u64)?;
    let priv_bytes = obj
        .get("WorkingSetPrivate")
        .and_then(serde_json::Value::as_u64)
        .or_else(|| {
            obj.get("PrivatePageCount")
                .and_then(serde_json::Value::as_u64)
        })
        .or_else(|| {
            obj.get("PageFileUsage")
                .and_then(serde_json::Value::as_u64)
                .map(|kb| kb.saturating_mul(1024))
        });
    let thread_count = obj
        .get("ThreadCount")
        .and_then(serde_json::Value::as_u64)
        .and_then(|v| match u32::try_from(v) {
            Ok(n) => Some(n),
            Err(_) => None,
        });
    Some(ProcessMemory {
        working_set_bytes: ws,
        private_bytes: priv_bytes,
        thread_count,
        ..ProcessMemory::default()
    })
}

/// Parses Windows `Get-CimInstance Win32_Process | ConvertTo-Json` output into [`ProcessMemory`].
pub fn parse_windows_cim_memory_json(json_text: &str) -> Option<ProcessMemory> {
    let trimmed = json_text.trim();
    if trimmed.is_empty() {
        return None;
    }
    let val: serde_json::Value = match serde_json::from_str(trimmed) {
        Ok(v) => v,
        Err(_) => return None,
    };
    let obj = val.as_object().or_else(|| {
        val.as_array()
            .and_then(|arr| arr.first())
            .and_then(serde_json::Value::as_object)
    })?;
    parse_windows_cim_memory_obj(obj)
}

/// Normalizes a Windows path for case-insensitive, slash-agnostic matching.
pub fn normalize_windows_match_path(raw: &str) -> String {
    let stripped = strip_windows_verbatim_str(raw.trim());
    let mut s = stripped.replace('\\', "/").to_ascii_lowercase();
    while s.len() > 1 && s.ends_with('/') {
        s.pop();
    }
    s
}

fn normalize_windows_cmdline(cmdline: &str) -> String {
    cmdline
        .replace('\\', "/")
        .to_ascii_lowercase()
        .replace("//?/unc/", "//")
        .replace("//?/", "")
}

/// Parses a `Win32_Process` JSON object or array for `bistre-daemon.exe` matching any `data_dirs`.
pub fn parse_windows_daemon_cim_json(json_text: &str, data_dirs: &[&str]) -> Option<ProcessMemory> {
    let trimmed = json_text.trim();
    if trimmed.is_empty() {
        return None;
    }
    let val: serde_json::Value = match serde_json::from_str(trimmed) {
        Ok(v) => v,
        Err(_) => return None,
    };
    let needles: Vec<String> = data_dirs
        .iter()
        .map(|d| normalize_windows_match_path(d))
        .filter(|d| !d.is_empty())
        .collect();
    if needles.is_empty() {
        return None;
    }
    let candidates: Vec<&serde_json::Map<String, serde_json::Value>> =
        if let Some(obj) = val.as_object() {
            vec![obj]
        } else {
            let arr = val.as_array()?;
            arr.iter()
                .filter_map(serde_json::Value::as_object)
                .collect()
        };
    for obj in candidates {
        let Some(cmdline) = obj.get("CommandLine").and_then(serde_json::Value::as_str) else {
            continue;
        };
        let norm_cmd = normalize_windows_cmdline(cmdline);
        if needles.iter().any(|needle| norm_cmd.contains(needle)) {
            return parse_windows_cim_memory_obj(obj);
        }
    }
    None
}

/// Reads a positive daemon PID from `<data_dir>/daemon.pid`.
pub fn parse_daemon_pid_file(pid_path: &Path) -> Option<u32> {
    let text = read_string_opt(pid_path)?;
    match text.trim().parse::<u32>() {
        Ok(pid) if pid > 0 => Some(pid),
        _ => None,
    }
}

/// Extracts the Dart VM Service HTTP URI (`http://127.0.0.1:<port>/<token>/`) from process output.
pub fn parse_vm_service_uri(text: &str) -> Option<String> {
    let Ok(re) = Regex::new(r"(http://127\.0\.0\.1:\d+/[^\s/]+=/)") else {
        return None;
    };
    re.captures(text)
        .and_then(|c| c.get(1))
        .map(|m| m.as_str().to_owned())
}

/// Parses a Dart VM Service `getMemoryUsage` JSON-RPC response object.
pub fn parse_vm_memory_usage(val: &serde_json::Value) -> Option<IsolateMemory> {
    let result = val.get("result").unwrap_or(val);
    let heap_usage_bytes = result
        .get("heapUsage")
        .and_then(serde_json::Value::as_u64)?;
    let heap_capacity_bytes = result
        .get("heapCapacity")
        .and_then(serde_json::Value::as_u64)?;
    let external_usage_bytes = result
        .get("externalUsage")
        .and_then(serde_json::Value::as_u64)?;
    Some(IsolateMemory {
        heap_usage_bytes,
        heap_capacity_bytes,
        external_usage_bytes,
    })
}

/// Parses `http://127.0.0.1:<port>/<path>/` into `(host, port, path)`.
pub fn parse_http_host_port_path(http_uri: &str) -> Result<(String, u16, String), String> {
    let without_scheme = http_uri
        .strip_prefix("http://")
        .or_else(|| http_uri.strip_prefix("ws://"))
        .ok_or_else(|| format!("unsupported VM service URI scheme: {http_uri}"))?;
    let (authority, rest) = match without_scheme.find('/') {
        Some(idx) => {
            let host_part = without_scheme.get(..idx).unwrap_or_default();
            let path_part = without_scheme.get(idx..).unwrap_or("/");
            (host_part, path_part)
        }
        None => (without_scheme, "/"),
    };
    let (host, port_str) = authority
        .rsplit_once(':')
        .ok_or_else(|| format!("missing port in VM service URI: {http_uri}"))?;
    let port = port_str
        .parse::<u16>()
        .map_err(|err| format!("invalid port `{port_str}` in VM service URI: {err}"))?;
    let path = if rest.ends_with('/') {
        rest.to_owned()
    } else {
        format!("{rest}/")
    };
    Ok((host.to_owned(), port, path))
}

/// Connects to a Dart VM Service over RFC 6455 WebSocket and queries `main` isolate memory.
pub fn query_dart_vm_memory(http_uri: &str) -> Result<IsolateMemory, String> {
    let (host, port, path) = parse_http_host_port_path(http_uri)?;
    let ws_path = format!("{path}ws");
    let mut stream = TcpStream::connect((host.as_str(), port))
        .map_err(|err| format!("failed to connect to Dart VM service {host}:{port}: {err}"))?;
    let timeout = Some(Duration::from_secs(WS_TIMEOUT_SECS));
    stream
        .set_read_timeout(timeout)
        .map_err(|err| format!("failed to set socket read timeout: {err}"))?;
    stream
        .set_write_timeout(timeout)
        .map_err(|err| format!("failed to set socket write timeout: {err}"))?;

    let handshake = format!(
        "GET {ws_path} HTTP/1.1\r\n\
         Host: {host}:{port}\r\n\
         Upgrade: websocket\r\n\
         Connection: Upgrade\r\n\
         Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\
         Sec-WebSocket-Version: 13\r\n\r\n"
    );
    stream
        .write_all(handshake.as_bytes())
        .map_err(|err| format!("VM service handshake write failed: {err}"))?;
    stream
        .flush()
        .map_err(|err| format!("VM service handshake flush failed: {err}"))?;

    read_http_upgrade_response(&mut stream)?;

    let vm_resp = ws_json_rpc(&mut stream, "1", "getVM", &serde_json::json!({}))?;
    let isolates = vm_resp
        .get("result")
        .and_then(|r| r.get("isolates"))
        .and_then(serde_json::Value::as_array)
        .ok_or_else(|| format!("VM service getVM missing isolates: {vm_resp}"))?;
    let isolate_id = isolates
        .iter()
        .find(|iso| iso.get("name").and_then(serde_json::Value::as_str) == Some("main"))
        .or_else(|| isolates.first())
        .and_then(|iso| iso.get("id"))
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| "VM service getVM returned no usable isolate id".to_owned())?;

    let mem_resp = ws_json_rpc(
        &mut stream,
        "2",
        "getMemoryUsage",
        &serde_json::json!({ "isolateId": isolate_id }),
    )?;
    parse_vm_memory_usage(&mem_resp)
        .ok_or_else(|| format!("VM service getMemoryUsage response incomplete: {mem_resp}"))
}

fn read_http_upgrade_response(stream: &mut TcpStream) -> Result<(), String> {
    let mut header_buf = Vec::with_capacity(512);
    let mut byte = [0_u8; 1];
    while header_buf.len() < 16_384 {
        stream
            .read_exact(&mut byte)
            .map_err(|err| format!("failed reading VM service HTTP upgrade response: {err}"))?;
        header_buf.push(byte[0]);
        if header_buf.ends_with(b"\r\n\r\n") {
            break;
        }
    }
    let header_str = String::from_utf8_lossy(&header_buf);
    let status_line = header_str.lines().next().unwrap_or_default();
    if !status_line.contains(" 101 ") {
        return Err(format!(
            "VM service WebSocket upgrade rejected: {status_line}"
        ));
    }
    Ok(())
}

fn ws_json_rpc(
    stream: &mut TcpStream,
    id: &str,
    method: &str,
    params: &serde_json::Value,
) -> Result<serde_json::Value, String> {
    let payload = serde_json::json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": method,
        "params": params,
    })
    .to_string();
    ws_send_text(stream, payload.as_bytes())?;

    for _ in 0..32 {
        let text = ws_read_text(stream)?;
        let parsed: serde_json::Value = serde_json::from_str(&text)
            .map_err(|err| format!("invalid JSON-RPC frame from VM service: {err}"))?;
        if parsed.get("id").and_then(serde_json::Value::as_str) == Some(id) {
            if let Some(rpc_err) = parsed.get("error") {
                return Err(format!("VM service `{method}` error: {rpc_err}"));
            }
            return Ok(parsed);
        }
    }
    Err(format!(
        "VM service did not return matching response id `{id}` for `{method}`"
    ))
}

fn ws_send_text(stream: &mut TcpStream, payload: &[u8]) -> Result<(), String> {
    let mask = [0x37_u8, 0xfa, 0x21, 0x3d];
    let mut frame = Vec::with_capacity(payload.len().saturating_add(14));
    frame.push(0x81); // FIN | text opcode
    let len = payload.len();
    if len < 126 {
        frame.push(0x80 | u8::try_from(len).unwrap_or(0));
    } else if let Ok(len16) = u16::try_from(len) {
        frame.push(0x80 | 0x7e);
        frame.extend_from_slice(&len16.to_be_bytes());
    } else {
        frame.push(0x80 | 0x7f);
        let len64 = u64::try_from(len).map_err(|err| format!("frame length overflow: {err}"))?;
        frame.extend_from_slice(&len64.to_be_bytes());
    }
    frame.extend_from_slice(&mask);
    for (idx, &b) in payload.iter().enumerate() {
        let m = mask.get(idx % 4).copied().unwrap_or(0);
        frame.push(b ^ m);
    }
    stream
        .write_all(&frame)
        .map_err(|err| format!("WebSocket write failed: {err}"))?;
    stream
        .flush()
        .map_err(|err| format!("WebSocket flush failed: {err}"))
}

fn ws_read_text(stream: &mut TcpStream) -> Result<String, String> {
    let mut assembled = Vec::new();
    loop {
        let mut head = [0_u8; 2];
        stream
            .read_exact(&mut head)
            .map_err(|err| format!("WebSocket read header failed: {err}"))?;
        let fin = (head[0] & 0x80) != 0;
        let opcode = head[0] & 0x0f;
        let masked = (head[1] & 0x80) != 0;
        let len_code = head[1] & 0x7f;

        let payload_len: usize = match len_code.cmp(&126) {
            std::cmp::Ordering::Less => usize::from(len_code),
            std::cmp::Ordering::Equal => {
                let mut ext = [0_u8; 2];
                stream
                    .read_exact(&mut ext)
                    .map_err(|err| format!("WebSocket read len16 failed: {err}"))?;
                usize::from(u16::from_be_bytes(ext))
            }
            std::cmp::Ordering::Greater => {
                let mut ext = [0_u8; 8];
                stream
                    .read_exact(&mut ext)
                    .map_err(|err| format!("WebSocket read len64 failed: {err}"))?;
                usize::try_from(u64::from_be_bytes(ext))
                    .map_err(|err| format!("WebSocket frame too large: {err}"))?
            }
        };

        let mask_key = if masked {
            let mut k = [0_u8; 4];
            stream
                .read_exact(&mut k)
                .map_err(|err| format!("WebSocket read mask failed: {err}"))?;
            Some(k)
        } else {
            None
        };

        let mut payload = vec![0_u8; payload_len];
        stream
            .read_exact(&mut payload)
            .map_err(|err| format!("WebSocket read payload failed: {err}"))?;
        if let Some(k) = mask_key {
            for (idx, b) in payload.iter_mut().enumerate() {
                let m = k.get(idx % 4).copied().unwrap_or(0);
                *b ^= m;
            }
        }

        match opcode {
            0x08 => return Err("VM service closed WebSocket connection".to_owned()),
            0x09 => {
                // Respond to Ping with masked Pong and keep reading.
                ws_send_pong(stream, &payload)?;
            }
            0x0a => {
                // Ignore Pong frames.
            }
            0x01 | 0x00 => {
                assembled.extend_from_slice(&payload);
                if fin {
                    return String::from_utf8(assembled)
                        .map_err(|err| format!("VM service sent non-UTF-8 text frame: {err}"));
                }
            }
            other => {
                return Err(format!("unexpected WebSocket opcode 0x{other:x}"));
            }
        }
    }
}

fn ws_send_pong(stream: &mut TcpStream, payload: &[u8]) -> Result<(), String> {
    let mask = [0x11_u8, 0x22, 0x33, 0x44];
    let len = payload.len().min(125);
    let mut frame = Vec::with_capacity(len.saturating_add(6));
    frame.push(0x8a); // FIN | Pong
    frame.push(0x80 | u8::try_from(len).unwrap_or(0));
    frame.extend_from_slice(&mask);
    for (idx, &b) in payload.iter().take(len).enumerate() {
        let m = mask.get(idx % 4).copied().unwrap_or(0);
        frame.push(b ^ m);
    }
    stream
        .write_all(&frame)
        .map_err(|err| format!("WebSocket pong write failed: {err}"))
}

/// Runs desktop release and/or profile performance probes and enforces Spec 11 budgets.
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

/// Formats a human-readable summary of `report`.
pub fn format_perf_report(report: &PerfReport) -> String {
    let mut out = String::new();
    let _ = writeln!(out, "bistre-tool perf ({})", report.platform.as_str());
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
        let _ = writeln!(
            out,
            "  {tag} [{}] {:<32} {:>6}{}{}",
            m.mode, m.name, m.value, m.unit, budget_desc
        );
    }
    for diag in &report.diagnostics {
        let _ = writeln!(out, "  DIAG {diag}");
    }
    if report.failures == 0 {
        let _ = writeln!(out, "perf: PASS");
    } else {
        let _ = writeln!(out, "perf: FAIL ({} budget violation(s))", report.failures);
    }
    out
}

struct ScratchCleanup {
    daemon_path: PathBuf,
    data_dir: PathBuf,
    scratch_root: PathBuf,
}

impl Drop for ScratchCleanup {
    fn drop(&mut self) {
        let data_str = self.data_dir.to_string_lossy();
        let _ = run_program(&self.daemon_path, &["--stop", "--data-dir", &data_str]);
        let _ = fs::remove_dir_all(&self.scratch_root);
    }
}

fn desktop_daemon_path(repo_root: &Path, platform: TargetPlatform) -> PathBuf {
    match platform {
        TargetPlatform::Linux => repo_root.join("target/release/bistre-daemon"),
        TargetPlatform::Windows => repo_root.join("target/release/bistre-daemon.exe"),
    }
}

fn desktop_release_app_path(repo_root: &Path, platform: TargetPlatform) -> PathBuf {
    match platform {
        TargetPlatform::Linux => {
            repo_root.join("apps/bistre_app/build/linux/x64/release/bundle/bistre_app")
        }
        TargetPlatform::Windows => {
            repo_root.join("apps/bistre_app/build/windows/x64/runner/Release/bistre_app.exe")
        }
    }
}

fn desktop_profile_app_path(repo_root: &Path, platform: TargetPlatform) -> PathBuf {
    match platform {
        TargetPlatform::Linux => {
            repo_root.join("apps/bistre_app/build/linux/x64/profile/bundle/bistre_app")
        }
        TargetPlatform::Windows => {
            repo_root.join("apps/bistre_app/build/windows/x64/runner/Profile/bistre_app.exe")
        }
    }
}

fn seed_scratch_data(daemon_path: &Path, data_dir: &Path) -> Result<(), String> {
    fs::create_dir_all(data_dir)
        .map_err(|err| format!("failed to create data dir {}: {err}", data_dir.display()))?;
    let count = PERF_SYNTHETIC_CHATS.to_string();
    let data_str = data_dir.to_string_lossy();
    let out = run_program(
        daemon_path,
        &["--seed-synthetic", &count, "--data-dir", &data_str],
    )?;
    if !out.status.success() {
        return Err(format!(
            "bistre-daemon --seed-synthetic failed: {}",
            String::from_utf8_lossy(&out.stderr)
        ));
    }
    Ok(())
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
                raw_bytes / (1024 * 1024),
                "MiB",
                None,
                None,
            ));
        }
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

    let (rss_budget, rss_hard_fail, priv_budget, priv_hard_fail) = match platform {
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
    };

    let mut metrics = vec![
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
        evaluate_metric(
            "desktop_idle_rss_mib",
            "release",
            app_mem.working_set_bytes / (1024 * 1024),
            "MiB",
            rss_budget,
            rss_hard_fail,
        ),
        evaluate_metric(
            "desktop_idle_private_mib",
            "release",
            app_priv / (1024 * 1024),
            "MiB",
            priv_budget,
            priv_hard_fail,
        ),
        evaluate_metric(
            "daemon_idle_rss_mib",
            "release",
            daemon_mem.working_set_bytes / (1024 * 1024),
            "MiB",
            Some(DAEMON_IDLE_RSS_BUDGET_MIB),
            Some(DAEMON_IDLE_RSS_HARD_FAIL_MIB),
        ),
        evaluate_metric(
            "daemon_idle_private_mib",
            "release",
            daemon_priv / (1024 * 1024),
            "MiB",
            Some(DAEMON_IDLE_PRIVATE_BUDGET_MIB),
            Some(DAEMON_IDLE_PRIVATE_HARD_FAIL_MIB),
        ),
    ];

    if platform == TargetPlatform::Linux {
        append_linux_memory_telemetry(&mut metrics, app_mem);
    }

    Ok(metrics)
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
    let owned_mib = iso.owned_bytes() / (1024 * 1024);
    let heap_mib = iso.heap_usage_bytes / (1024 * 1024);
    let ext_mib = iso.external_usage_bytes / (1024 * 1024);
    Ok(vec![
        evaluate_metric(
            "dart_vm_idle_heap_mib",
            "profile",
            owned_mib,
            "MiB",
            Some(DART_VM_IDLE_HEAP_BUDGET_MIB),
            Some(DART_VM_IDLE_HEAP_HARD_FAIL_MIB),
        ),
        evaluate_metric(
            "dart_vm_heap_usage_mib",
            "profile",
            heap_mib,
            "MiB",
            None,
            None,
        ),
        evaluate_metric(
            "dart_vm_external_usage_mib",
            "profile",
            ext_mib,
            "MiB",
            None,
            None,
        ),
    ])
}

fn run_release_perf(
    repo_root: &Path,
    platform: TargetPlatform,
    opts: &PerfOptions,
) -> Result<(Vec<PerfMetric>, Vec<String>), String> {
    let daemon_path = desktop_daemon_path(repo_root, platform);
    let app_path = desktop_release_app_path(repo_root, platform);
    if !path_is_file(&daemon_path) {
        return Err(format!(
            "missing release bistre-daemon binary at {}",
            daemon_path.display()
        ));
    }
    if !path_is_file(&app_path) {
        return Err(format!(
            "missing release desktop app binary at {}",
            app_path.display()
        ));
    }

    let scratch_root = create_scratch_dir("bistre_perf_rel")?;
    let data_dir = scratch_root.join("data");
    let _cleanup = ScratchCleanup {
        daemon_path: daemon_path.clone(),
        data_dir: data_dir.clone(),
        scratch_root: scratch_root.clone(),
    };
    seed_scratch_data(&daemon_path, &data_dir)?;

    let run_count = opts.runs.max(1);
    let mut first_frames = Vec::with_capacity(run_count);
    let mut chat_readies = Vec::with_capacity(run_count);
    let mut idle_app_mem: Option<ProcessMemory> = None;
    let mut idle_daemon_mem: Option<ProcessMemory> = None;

    for run_idx in 0..run_count {
        let probe_file = scratch_root.join(format!("probe_{run_idx}.txt"));
        let capture_idle = run_idx == 0;
        let pass = run_app_pass(
            &app_path,
            &data_dir,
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
    let daemon_path = desktop_daemon_path(repo_root, platform);
    let app_path = desktop_profile_app_path(repo_root, platform);
    if !path_is_file(&daemon_path) {
        return Err(format!(
            "missing release bistre-daemon binary at {}",
            daemon_path.display()
        ));
    }
    if !path_is_file(&app_path) {
        return Err(format!(
            "missing profile desktop app binary at {}",
            app_path.display()
        ));
    }

    let scratch_root = create_scratch_dir("bistre_perf_prof")?;
    let data_dir = scratch_root.join("data");
    let _cleanup = ScratchCleanup {
        daemon_path: daemon_path.clone(),
        data_dir: data_dir.clone(),
        scratch_root: scratch_root.clone(),
    };
    seed_scratch_data(&daemon_path, &data_dir)?;

    let probe_file = scratch_root.join("profile_probe.txt");
    let env_owned = resolve_desktop_app_env(platform, &data_dir, &probe_file);
    let env_refs: Vec<(&str, &str)> = env_owned.iter().map(|(k, v)| (*k, v.as_str())).collect();
    let mut child = spawn_piped(&app_path, &[], &env_refs)?;

    let rx = spawn_pipe_collectors(&mut child);
    let deadline = Instant::now() + Duration::from_secs(PROBE_TIMEOUT_SECS);
    let mut vm_uri: Option<String> = None;
    let mut chat_ready_ms: Option<u64> = None;
    let mut log_tail = String::new();

    while Instant::now() < deadline {
        drain_lines(&rx, &mut log_tail, &mut vm_uri, &mut chat_ready_ms);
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
            let idle_daemon_mem = capture_daemon_memory(&data_dir, platform);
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
    result
}

struct AppPassResult {
    first_frame_ms: Option<u64>,
    chat_ready_ms: Option<u64>,
    idle_app_mem: Option<ProcessMemory>,
    idle_daemon_mem: Option<ProcessMemory>,
}

/// Returns `true` when `dri_dir` (normally `/dev/dri`) contains a hardware DRM render node
/// (`renderD*`). Headless Linux CI runners under `xvfb-run` lack `/dev/dri/renderD*` and
/// fall back to Mesa `llvmpipe` software GL.
pub fn linux_has_drm_render_node(dri_dir: &Path) -> bool {
    let Ok(entries) = fs::read_dir(dri_dir) else {
        return false;
    };
    for entry in entries.flatten() {
        if entry
            .file_name()
            .to_str()
            .is_some_and(|name| name.starts_with("renderD"))
        {
            return true;
        }
    }
    false
}

/// Builds child environment variables for launching the desktop app in `bistre-tool perf`.
///
/// On headless Linux runners lacking a hardware DRM render node (`/dev/dri/renderD*`), Mesa
/// `llvmpipe` compiles OpenGL shaders in-process via `libLLVM` and allocates CPU-side software
/// framebuffers, inflating `VmRSS`/`RssAnon` by ~140-200 MiB that does not exist on hardware GPUs.
/// Setting `GALLIUM_NOOP=1` (when neither `GALLIUM_NOOP` nor an explicit `BISTRE_IMPELLER=on`
/// override is set) isolates real Flutter/Dart/Skia/GTK/FFI process memory from software-GL
/// emulation while leaving hardware-GPU Linux desktops and Windows untouched.
pub fn build_desktop_app_env(
    platform: TargetPlatform,
    data_dir: &str,
    probe_file: &str,
    has_drm_render_node: bool,
    gallium_noop_override: Option<&str>,
    impeller_override: Option<&str>,
) -> Vec<(&'static str, String)> {
    let mut env = vec![
        ("BISTRE_DATA_DIR", data_dir.to_owned()),
        ("BISTRE_PERF_PROBE", probe_file.to_owned()),
    ];
    let explicit_impeller_on = impeller_override.is_some_and(|v| {
        matches!(
            v.trim().to_ascii_lowercase().as_str(),
            "1" | "true" | "on" | "yes"
        )
    });
    if platform == TargetPlatform::Linux
        && !has_drm_render_node
        && gallium_noop_override.is_none()
        && !explicit_impeller_on
    {
        env.push(("GALLIUM_NOOP", "1".to_owned()));
    }
    env
}

fn resolve_desktop_app_env(
    platform: TargetPlatform,
    data_dir: &Path,
    probe_file: &Path,
) -> Vec<(&'static str, String)> {
    let data_str = data_dir.to_string_lossy().into_owned();
    let probe_str = probe_file.to_string_lossy().into_owned();
    let has_drm =
        platform == TargetPlatform::Linux && linux_has_drm_render_node(Path::new("/dev/dri"));
    let gallium_noop = match std::env::var("GALLIUM_NOOP") {
        Ok(val) => Some(val),
        Err(_) => None,
    };
    let impeller = match std::env::var("BISTRE_IMPELLER") {
        Ok(val) => Some(val),
        Err(_) => None,
    };
    build_desktop_app_env(
        platform,
        &data_str,
        &probe_str,
        has_drm,
        gallium_noop.as_deref(),
        impeller.as_deref(),
    )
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
    let rx = spawn_pipe_collectors(&mut child);
    let deadline = Instant::now() + Duration::from_secs(PROBE_TIMEOUT_SECS);
    let mut combined = String::new();
    let mut first_frame_ms: Option<u64> = None;
    let mut chat_ready_ms: Option<u64> = None;

    while Instant::now() < deadline {
        while let Ok(line) = rx.try_recv() {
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

fn spawn_pipe_collectors(child: &mut std::process::Child) -> mpsc::Receiver<String> {
    let (tx, rx) = mpsc::channel();
    if let Some(stdout) = child.stdout.take() {
        let tx_out = tx.clone();
        let _ = thread::spawn(move || {
            let reader = BufReader::new(stdout);
            for line in reader.lines().map_while(|l| match l {
                Ok(s) => Some(s),
                Err(_) => None,
            }) {
                if tx_out.send(line).is_err() {
                    break;
                }
            }
        });
    }
    if let Some(stderr) = child.stderr.take() {
        let _ = thread::spawn(move || {
            let reader = BufReader::new(stderr);
            for line in reader.lines().map_while(|l| match l {
                Ok(s) => Some(s),
                Err(_) => None,
            }) {
                if tx.send(line).is_err() {
                    break;
                }
            }
        });
    }
    rx
}

fn drain_lines(
    rx: &mpsc::Receiver<String>,
    buf: &mut String,
    vm_uri: &mut Option<String>,
    chat_ready_ms: &mut Option<u64>,
) {
    while let Ok(line) = rx.try_recv() {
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
        buf.push_str(&line);
        buf.push('\n');
    }
}

fn windows_pid_memory_ps_script(process_filter: &str, pid: u32) -> String {
    format!(
        "$p = Get-CimInstance Win32_Process -Filter \"{process_filter}\" | Select-Object -First 1; \
         if ($p) {{ \
           $perf = Get-CimInstance Win32_PerfRawData_PerfProc_Process -Filter \"IDProcess={pid}\" -ErrorAction SilentlyContinue | Select-Object -First 1; \
           [pscustomobject]@{{ \
             WorkingSetSize = if ($perf -and $null -ne $perf.WorkingSet) {{ $perf.WorkingSet }} else {{ $p.WorkingSetSize }}; \
             WorkingSetPrivate = if ($perf) {{ $perf.WorkingSetPrivate }} else {{ $null }}; \
             PrivatePageCount = $p.PrivatePageCount; \
             PageFileUsage = $p.PageFileUsage; \
             ThreadCount = $p.ThreadCount \
           }} | ConvertTo-Json -Compress \
         }}"
    )
}

fn read_linux_proc_dir_memory(proc_dir: &Path) -> Option<ProcessMemory> {
    let status = read_string_opt(&proc_dir.join("status"))?;
    let smaps_rollup = read_string_opt(&proc_dir.join("smaps_rollup"));
    parse_linux_proc_memory(&status, smaps_rollup.as_deref())
}

fn capture_process_memory(pid: u32, platform: TargetPlatform) -> Option<ProcessMemory> {
    match platform {
        TargetPlatform::Linux => read_linux_proc_dir_memory(&PathBuf::from(format!("/proc/{pid}"))),
        TargetPlatform::Windows => {
            let cmd = windows_pid_memory_ps_script(&format!("ProcessId={pid}"), pid);
            let out = run_powershell(&cmd)?;
            parse_windows_cim_memory_json(&out)
        }
    }
}

fn capture_daemon_memory_by_pid(pid: u32, platform: TargetPlatform) -> Option<ProcessMemory> {
    match platform {
        TargetPlatform::Linux => {
            let proc_dir = PathBuf::from(format!("/proc/{pid}"));
            let Ok(cmdline_bytes) = fs::read(proc_dir.join("cmdline")) else {
                return None;
            };
            let cmdline = String::from_utf8_lossy(&cmdline_bytes)
                .replace('\0', " ")
                .to_ascii_lowercase();
            if !cmdline.contains("bistre-daemon") {
                return None;
            }
            read_linux_proc_dir_memory(&proc_dir)
        }
        TargetPlatform::Windows => {
            let cmd = windows_pid_memory_ps_script(
                &format!("ProcessId={pid} AND Name='bistre-daemon.exe'"),
                pid,
            );
            let out = run_powershell(&cmd)?;
            parse_windows_cim_memory_json(&out)
        }
    }
}

fn daemon_match_candidates(data_dir: &Path) -> Vec<String> {
    let raw = data_dir.to_string_lossy().into_owned();
    let canon = canonicalize_existing_dir(data_dir)
        .to_string_lossy()
        .into_owned();
    if canon == raw {
        vec![raw]
    } else {
        vec![canon, raw]
    }
}

fn capture_daemon_memory(data_dir: &Path, platform: TargetPlatform) -> Option<ProcessMemory> {
    if let Some(pid) = parse_daemon_pid_file(&data_dir.join("daemon.pid"))
        && let Some(mem) = capture_daemon_memory_by_pid(pid, platform)
    {
        return Some(mem);
    }

    let candidates = daemon_match_candidates(data_dir);
    match platform {
        TargetPlatform::Linux => {
            let needles: Vec<String> = candidates
                .iter()
                .map(|c| c.to_ascii_lowercase().replace('\\', "/"))
                .collect();
            let Ok(entries) = fs::read_dir("/proc") else {
                return None;
            };
            for entry in entries.flatten() {
                let name = entry.file_name();
                let name_str = name.to_string_lossy();
                if !name_str.bytes().all(|b| b.is_ascii_digit()) {
                    continue;
                }
                let Ok(cmdline_bytes) = fs::read(entry.path().join("cmdline")) else {
                    continue;
                };
                let cmdline = String::from_utf8_lossy(&cmdline_bytes)
                    .replace('\0', " ")
                    .to_ascii_lowercase()
                    .replace('\\', "/");
                if !cmdline.contains("bistre-daemon")
                    || !needles.iter().any(|needle| cmdline.contains(needle))
                {
                    continue;
                }
                if let Some(mem) = read_linux_proc_dir_memory(&entry.path()) {
                    return Some(mem);
                }
            }
            None
        }
        TargetPlatform::Windows => {
            let cmd = "$perfByPid = @{}; \
                       Get-CimInstance Win32_PerfRawData_PerfProc_Process -Filter \"Name LIKE 'bistre-daemon%'\" -ErrorAction SilentlyContinue | \
                       ForEach-Object { $perfByPid[[uint32]$_.IDProcess] = $_ }; \
                       Get-CimInstance Win32_Process -Filter \"Name='bistre-daemon.exe'\" | \
                       ForEach-Object { \
                         $perf = $perfByPid[[uint32]$_.ProcessId]; \
                         [pscustomobject]@{ \
                           ProcessId = $_.ProcessId; \
                           CommandLine = $_.CommandLine; \
                           WorkingSetSize = if ($perf -and $null -ne $perf.WorkingSet) { $perf.WorkingSet } else { $_.WorkingSetSize }; \
                           WorkingSetPrivate = if ($perf) { $perf.WorkingSetPrivate } else { $null }; \
                           PrivatePageCount = $_.PrivatePageCount; \
                           PageFileUsage = $_.PageFileUsage; \
                           ThreadCount = $_.ThreadCount \
                         } \
                       } | ConvertTo-Json -Compress";
            let out = run_powershell(cmd)?;
            let refs: Vec<&str> = candidates.iter().map(String::as_str).collect();
            parse_windows_daemon_cim_json(&out, &refs)
        }
    }
}

fn run_powershell(script: &str) -> Option<String> {
    let cwd = Path::new(".");
    for shell in ["pwsh", "powershell.exe"] {
        if let Ok(out) = run_cmd(shell, &["-NoLogo", "-NoProfile", "-Command", script], cwd)
            && out.status.success()
        {
            return Some(String::from_utf8_lossy(&out.stdout).into_owned());
        }
    }
    None
}

fn parse_first_u64(s: &str) -> Option<u64> {
    let token = s.split_whitespace().next()?;
    match token.parse::<u64>() {
        Ok(n) => Some(n),
        Err(_) => None,
    }
}
