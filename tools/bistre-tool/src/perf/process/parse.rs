//! Pure parsing helpers for Linux `/proc` files and Windows CIM process JSON.

use crate::io_util::strip_windows_verbatim_str;

use super::{LinuxSmapsRollup, ProcessMemory};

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
