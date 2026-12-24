//! Adaptive host-RAM scheduler, shared build/test semaphore, and parent-scoped negative-cache
//! environment probe registry (`4A-1`).

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use bistre_protocol::lock_or_recover;
use tokio::sync::{OwnedSemaphorePermit, Semaphore};

/// 3.0 GiB threshold below which concurrency clamps to 1 writer and `CARGO_BUILD_JOBS=1`.
const LOW_FREE_RAM_BYTES: u64 = 3 * 1024 * 1024 * 1024;
/// 16 GiB total-RAM threshold above which user-configured writer concurrency is unlocked.
const HIGH_TOTAL_RAM_BYTES: u64 = 16 * 1024 * 1024 * 1024;
/// Upper safety cap on concurrent writer worktrees.
const HARD_MAX_WRITER_WORKTREES: usize = 6;

/// Snapshot of live host memory and logical CPU cores.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct HostResources {
    pub(crate) total_ram_bytes: u64,
    pub(crate) available_ram_bytes: u64,
    pub(crate) logical_cpus: usize,
}

impl HostResources {
    /// Queries live host RAM and logical CPU count (Linux `/proc/meminfo` with safe fallbacks).
    #[must_use]
    pub(crate) fn probe_live() -> Self {
        let logical_cpus =
            std::thread::available_parallelism().map_or(2, std::num::NonZeroUsize::get);
        let (total_ram_bytes, available_ram_bytes) = probe_system_ram_bytes();
        Self {
            total_ram_bytes,
            available_ram_bytes,
            logical_cpus,
        }
    }

    /// Computes safe concurrent writer worktree cap based on live available and total RAM:
    /// - `< 3.0 GiB` free -> `1`
    /// - `< 16 GiB` total (e.g., 8 GiB hosts) with `>= 3.0 GiB` free -> `min(2, user_cap)`
    /// - `>= 16 GiB` total with `>= 3.0 GiB` free -> `min(user_cap, HARD_MAX_WRITER_WORKTREES)`
    #[must_use]
    pub(crate) fn max_concurrent_writer_worktrees(self, user_cap: usize) -> usize {
        let clamped_user = user_cap.clamp(1, HARD_MAX_WRITER_WORKTREES);
        if self.available_ram_bytes < LOW_FREE_RAM_BYTES {
            1
        } else if self.total_ram_bytes < HIGH_TOTAL_RAM_BYTES {
            clamped_user.min(2)
        } else {
            clamped_user
        }
    }

    /// Computes `CARGO_BUILD_JOBS`: `1` under `< 3.0 GiB` free RAM, else `2`.
    #[must_use]
    pub(crate) const fn cargo_build_jobs(self) -> usize {
        if self.available_ram_bytes < LOW_FREE_RAM_BYTES {
            1
        } else {
            2
        }
    }
}

/// Environment overrides applied to `cargo`/`flutter` build/test commands inside subagent workers.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct BuildCommandEnv {
    pub(crate) cargo_build_jobs: usize,
    pub(crate) cargo_target_dir: PathBuf,
}

/// Adaptive coordinator shared across all subagent workers to prevent OOM and build thrashing.
#[derive(Debug, Clone)]
pub(crate) struct AdaptiveScheduler {
    build_semaphore: Arc<Semaphore>,
    shared_target_dir: PathBuf,
    writer_semaphores: Arc<Mutex<HashMap<PathBuf, Arc<Semaphore>>>>,
    merge_locks: Arc<Mutex<HashMap<PathBuf, Arc<tokio::sync::Mutex<()>>>>>,
}

impl AdaptiveScheduler {
    pub(crate) fn new(data_dir: &Path) -> Self {
        Self {
            build_semaphore: Arc::new(Semaphore::new(1)),
            shared_target_dir: data_dir.join("subagent-cargo-target"),
            writer_semaphores: Arc::new(Mutex::new(HashMap::new())),
            merge_locks: Arc::new(Mutex::new(HashMap::new())),
        }
    }

    fn get_or_init_ws<T>(
        map: &Mutex<HashMap<PathBuf, Arc<T>>>,
        label: &'static str,
        workspace_root: &Path,
        init: impl FnOnce() -> T,
    ) -> Arc<T> {
        let key = crate::platform::path_policy::canonicalize_or_normalize(workspace_root);
        Arc::clone(
            lock_or_recover(map, label)
                .entry(key)
                .or_insert_with(|| Arc::new(init())),
        )
    }

    /// Returns the shared workspace-scoped writer concurrency semaphore across foreground,
    /// background, and resumed writers.
    #[must_use]
    pub(crate) fn writer_semaphore(&self, workspace_root: &Path, cap: usize) -> Arc<Semaphore> {
        Self::get_or_init_ws(
            &self.writer_semaphores,
            "subagent_writer_semaphores",
            workspace_root,
            || Semaphore::new(cap.max(1)),
        )
    }

    /// Returns the shared per-workspace merge mutex serializing `apply_worktree_diff`.
    #[must_use]
    pub(crate) fn merge_lock(&self, workspace_root: &Path) -> Arc<tokio::sync::Mutex<()>> {
        Self::get_or_init_ws(
            &self.merge_locks,
            "subagent_merge_locks",
            workspace_root,
            || tokio::sync::Mutex::new(()),
        )
    }

    /// Returns whether `command` invokes a heavy `cargo` or `flutter` build/test toolchain.
    #[must_use]
    pub(crate) fn is_heavy_build_command(command: &str) -> bool {
        let lower = command.to_ascii_lowercase();
        lower.contains("cargo ")
            || lower.starts_with("cargo")
            || lower.contains("flutter ")
            || lower.starts_with("flutter")
    }

    /// Acquires the shared build/test semaphore so sibling workers serialize heavy builds.
    pub(crate) async fn acquire_build_permit(&self) -> Option<OwnedSemaphorePermit> {
        match Arc::clone(&self.build_semaphore).acquire_owned().await {
            Ok(permit) => Some(permit),
            Err(_) => None,
        }
    }

    /// Computes live `CARGO_BUILD_JOBS` and shared `CARGO_TARGET_DIR` for a worker build.
    #[must_use]
    pub(crate) fn build_env(&self, host: HostResources) -> BuildCommandEnv {
        BuildCommandEnv {
            cargo_build_jobs: host.cargo_build_jobs(),
            cargo_target_dir: self.shared_target_dir.clone(),
        }
    }
}

/// Negative-cache status for one environment/toolchain probe key (`4A-1`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum EnvProbeStatus {
    Available,
    Unavailable(String),
}

/// Lightweight parent-scoped negative-cache registry (`probe_key -> Available | Unavailable(reason)`)
/// so sibling workers immediately see missing SDKs, locked toolchains, or unavailable services.
#[derive(Debug, Clone, Default)]
pub(crate) struct WorkspaceEnvRegistry {
    entries: Arc<Mutex<HashMap<String, HashMap<String, EnvProbeStatus>>>>,
    active_children: Arc<Mutex<HashMap<String, usize>>>,
}

/// RAII guard tracking one active child subagent for a `parent_run_id`; when the last child
/// guard drops, `WorkspaceEnvRegistry::clear_parent` runs automatically.
pub(crate) struct WorkspaceEnvParentGuard {
    registry: WorkspaceEnvRegistry,
    parent_run_id: String,
}

impl Drop for WorkspaceEnvParentGuard {
    fn drop(&mut self) {
        let should_clear = {
            let mut counts = lock_or_recover(&self.registry.active_children, "workspace_env_refs");
            if let Some(count) = counts.get_mut(&self.parent_run_id) {
                *count = count.saturating_sub(1);
                if *count == 0 {
                    counts.remove(&self.parent_run_id);
                    true
                } else {
                    false
                }
            } else {
                true
            }
        };
        if should_clear {
            self.registry.clear_parent(&self.parent_run_id);
        }
    }
}

impl WorkspaceEnvRegistry {
    /// Acquires a reference-counted RAII guard for one child under `parent_run_id`.
    #[must_use]
    pub(crate) fn acquire_parent_guard(&self, parent_run_id: &str) -> WorkspaceEnvParentGuard {
        let mut counts = lock_or_recover(&self.active_children, "workspace_env_refs");
        let entry = counts.entry(parent_run_id.to_owned()).or_insert(0);
        *entry = entry.saturating_add(1);
        WorkspaceEnvParentGuard {
            registry: self.clone(),
            parent_run_id: parent_run_id.to_owned(),
        }
    }
    pub(crate) fn record(&self, parent_run_id: &str, probe_key: &str, status: EnvProbeStatus) {
        let mut map = lock_or_recover(&self.entries, "workspace_env_registry");
        map.entry(parent_run_id.to_owned())
            .or_default()
            .insert(probe_key.trim().to_ascii_lowercase(), status);
    }

    #[must_use]
    pub(crate) fn lookup(&self, parent_run_id: &str, probe_key: &str) -> Option<EnvProbeStatus> {
        let map = lock_or_recover(&self.entries, "workspace_env_registry");
        map.get(parent_run_id)?
            .get(&probe_key.trim().to_ascii_lowercase())
            .cloned()
    }

    /// Formats a compact summary of known unavailable probes for sibling worker prompts.
    #[must_use]
    pub(crate) fn unavailable_summary(&self, parent_run_id: &str) -> Option<String> {
        let map = lock_or_recover(&self.entries, "workspace_env_registry");
        let scope = map.get(parent_run_id)?;
        let mut lines: Vec<String> = scope
            .iter()
            .filter_map(|(k, v)| match v {
                EnvProbeStatus::Unavailable(reason) => {
                    Some(format!("- {k}: unavailable ({reason})"))
                }
                EnvProbeStatus::Available => None,
            })
            .collect();
        if lines.is_empty() {
            return None;
        }
        lines.sort();
        Some(format!(
            "[Workspace environment status: do not retry unavailable probes]\n{}",
            lines.join("\n")
        ))
    }

    pub(crate) fn clear_parent(&self, parent_run_id: &str) {
        lock_or_recover(&self.entries, "workspace_env_registry").remove(parent_run_id);
    }
}

#[cfg(target_os = "linux")]
fn probe_system_ram_bytes() -> (u64, u64) {
    let Ok(raw) = std::fs::read_to_string("/proc/meminfo") else {
        return (8 * 1024 * 1024 * 1024, 4 * 1024 * 1024 * 1024);
    };
    let mut total_kib = 0_u64;
    let mut avail_kib = 0_u64;
    let mut free_kib = 0_u64;
    for line in raw.lines() {
        if let Some(rest) = line.strip_prefix("MemTotal:") {
            total_kib = parse_meminfo_kib(rest);
        } else if let Some(rest) = line.strip_prefix("MemAvailable:") {
            avail_kib = parse_meminfo_kib(rest);
        } else if let Some(rest) = line.strip_prefix("MemFree:") {
            free_kib = parse_meminfo_kib(rest);
        }
    }
    let total = total_kib.saturating_mul(1024);
    let avail = if avail_kib > 0 { avail_kib } else { free_kib }.saturating_mul(1024);
    if total == 0 {
        (8 * 1024 * 1024 * 1024, 4 * 1024 * 1024 * 1024)
    } else {
        (total, avail)
    }
}

#[cfg(target_os = "linux")]
fn parse_meminfo_kib(raw: &str) -> u64 {
    raw.split_whitespace()
        .next()
        .and_then(|num| match num.parse::<u64>() {
            Ok(v) => Some(v),
            Err(_) => None,
        })
        .unwrap_or(0)
}

#[cfg(not(target_os = "linux"))]
fn probe_system_ram_bytes() -> (u64, u64) {
    // Conservative default on non-Linux hosts where /proc/meminfo is absent.
    (8 * 1024 * 1024 * 1024, 4 * 1024 * 1024 * 1024)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn host_resources_clamps_writer_worktrees_and_cargo_jobs() {
        let low = HostResources {
            total_ram_bytes: 8 * 1024 * 1024 * 1024,
            available_ram_bytes: 2 * 1024 * 1024 * 1024,
            logical_cpus: 4,
        };
        assert_eq!(low.max_concurrent_writer_worktrees(4), 1);
        assert_eq!(low.cargo_build_jobs(), 1);

        let mid = HostResources {
            total_ram_bytes: 8 * 1024 * 1024 * 1024,
            available_ram_bytes: 4 * 1024 * 1024 * 1024,
            logical_cpus: 8,
        };
        assert_eq!(mid.max_concurrent_writer_worktrees(4), 2);
        assert_eq!(mid.cargo_build_jobs(), 2);

        let high = HostResources {
            total_ram_bytes: 32 * 1024 * 1024 * 1024,
            available_ram_bytes: 16 * 1024 * 1024 * 1024,
            logical_cpus: 16,
        };
        assert_eq!(high.max_concurrent_writer_worktrees(4), 4);
    }

    #[test]
    fn negative_cache_registry_shares_unavailable_probes_per_parent() {
        let reg = WorkspaceEnvRegistry::default();
        reg.record(
            "parent-1",
            "android_ndk",
            EnvProbeStatus::Unavailable("missing clang".to_owned()),
        );
        reg.record("parent-1", "cargo", EnvProbeStatus::Available);
        assert_eq!(
            reg.lookup("parent-1", "ANDROID_NDK"),
            Some(EnvProbeStatus::Unavailable("missing clang".to_owned()))
        );
        let summary = reg.unavailable_summary("parent-1");
        assert!(summary.as_deref().is_some_and(|s| {
            s.contains("android_ndk: unavailable (missing clang)") && !s.contains("cargo")
        }));
        assert!(reg.unavailable_summary("parent-2").is_none());
    }
}
