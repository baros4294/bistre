//! Linux and Windows process RSS, private memory, and daemon PID sampling.

mod parse;

use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::io_util::{canonicalize_existing_dir, read_string_opt, run_cmd};
use crate::size_check::TargetPlatform;

pub use parse::{
    normalize_windows_match_path, parse_linux_proc_memory, parse_linux_proc_status,
    parse_linux_smaps_rollup, parse_windows_cim_memory_json, parse_windows_daemon_cim_json,
};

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

#[expect(
    clippy::disallowed_methods,
    reason = "bistre-tool reads small kernel /proc/<pid>/cmdline entries for local perf telemetry."
)]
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

#[expect(
    clippy::disallowed_methods,
    reason = "bistre-tool reads small kernel /proc/<pid>/cmdline entries for local perf telemetry."
)]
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
    for shell in ["powershell.exe", "pwsh"] {
        if let Ok(out) = run_cmd(shell, &["-NoLogo", "-NoProfile", "-Command", script], cwd)
            && out.status.success()
        {
            return Some(String::from_utf8_lossy(&out.stdout).into_owned());
        }
    }
    None
}
