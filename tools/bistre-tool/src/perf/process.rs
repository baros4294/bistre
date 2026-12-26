//! Linux and Windows process RSS, private memory, and daemon PID sampling.

use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::io_util::{
    canonicalize_existing_dir, read_string_opt, run_cmd, strip_windows_verbatim_str,
};
use crate::size_check::TargetPlatform;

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
            threads = parse_first_u64(rest).and_then(u64_to_u32);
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
        .and_then(u64_to_u32);
    Some(ProcessMemory {
        working_set_bytes: ws,
        private_bytes: priv_bytes,
        thread_count,
        ..ProcessMemory::default()
    })
}

/// Parses Windows `Get-CimInstance Win32_Process | ConvertTo-Json` output into [`ProcessMemory`].
pub fn parse_windows_cim_memory_json(json_text: &str) -> Option<ProcessMemory> {
    let val = parse_json_value(json_text)?;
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
    let val = parse_json_value(json_text)?;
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
            val.as_array()?
                .iter()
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

pub(super) fn capture_process_memory(pid: u32, platform: TargetPlatform) -> Option<ProcessMemory> {
    match platform {
        TargetPlatform::Linux => read_linux_proc_dir_memory(&PathBuf::from(format!("/proc/{pid}"))),
        TargetPlatform::Windows => {
            let cmd = windows_pid_memory_ps_script(&format!("ProcessId={pid}"), pid);
            let out = run_powershell(&cmd)?;
            parse_windows_cim_memory_json(&out)
        }
    }
}

pub(super) fn capture_daemon_memory(
    data_dir: &Path,
    platform: TargetPlatform,
) -> Option<ProcessMemory> {
    if let Some(pid) = parse_daemon_pid_file(&data_dir.join("daemon.pid"))
        && let Some(mem) = capture_daemon_memory_by_pid(pid, platform)
    {
        return Some(mem);
    }

    let candidates = daemon_match_candidates(data_dir);
    match platform {
        TargetPlatform::Linux => scan_linux_proc_for_daemon(&candidates),
        TargetPlatform::Windows => query_windows_daemon_cim(&candidates),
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

fn scan_linux_proc_for_daemon(candidates: &[String]) -> Option<ProcessMemory> {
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

fn query_windows_daemon_cim(candidates: &[String]) -> Option<ProcessMemory> {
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

fn parse_json_value(json_text: &str) -> Option<serde_json::Value> {
    let trimmed = json_text.trim();
    if trimmed.is_empty() {
        return None;
    }
    match serde_json::from_str(trimmed) {
        Ok(v) => Some(v),
        Err(_) => None,
    }
}

fn parse_first_u64(s: &str) -> Option<u64> {
    let token = s.split_whitespace().next()?;
    match token.parse::<u64>() {
        Ok(n) => Some(n),
        Err(_) => None,
    }
}

fn u64_to_u32(v: u64) -> Option<u32> {
    match u32::try_from(v) {
        Ok(n) => Some(n),
        Err(_) => None,
    }
}
