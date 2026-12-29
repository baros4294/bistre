//! Bundled `bistre-daemon` binary discovery and detached relauncher factory.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use bistre_protocol::{BistreError, DiagnosticKey};

use super::DaemonRelauncher;

fn is_regular_file(path: &Path) -> bool {
    std::fs::symlink_metadata(path).is_ok_and(|meta| meta.is_file())
}

/// Resolves the `bistre-daemon` binary to launch:
/// 1. Installed sibling beside `current_exe()` (production installs).
/// 2. Explicit `BISTRE_DAEMON_EXE` environment override (when pointing to a regular file).
/// 3. Local workspace checkout `target/{release,debug}/bistre-daemon[.exe]` (dev, `flutter test`,
///    and local `just perf` runs where Flutter builds into `apps/bistre_app/build/`).
pub fn bundled_daemon_exe() -> Option<PathBuf> {
    let name = if cfg!(windows) {
        "bistre-daemon.exe"
    } else {
        "bistre-daemon"
    };
    if let Ok(current) = std::env::current_exe() {
        let sibling = current.with_file_name(name);
        if is_regular_file(&sibling) {
            return Some(sibling);
        }
    }
    if let Some(override_path) = std::env::var_os("BISTRE_DAEMON_EXE") {
        let path = PathBuf::from(override_path);
        if is_regular_file(&path) {
            return Some(path);
        }
    }
    #[cfg(debug_assertions)]
    {
        if let Some(found) = discover_workspace_daemon_exe(name) {
            return Some(found);
        }
    }
    None
}

#[cfg(debug_assertions)]
fn discover_workspace_daemon_exe(name: &str) -> Option<PathBuf> {
    let profiles: [&str; 2] = ["debug", "release"];
    let mut seeds = Vec::new();
    if let Ok(exe) = std::env::current_exe() {
        seeds.push(exe);
    }
    if let Ok(cwd) = std::env::current_dir() {
        seeds.push(cwd);
    }
    for seed in seeds {
        for ancestor in seed.ancestors().take(10) {
            if !is_regular_file(&ancestor.join("Cargo.toml")) {
                continue;
            }
            for profile in profiles {
                let candidate = ancestor.join("target").join(profile).join(name);
                if is_regular_file(&candidate) {
                    return Some(candidate);
                }
            }
        }
    }
    None
}

/// Builds a [`DaemonRelauncher`] using the audited OS detached daemon spawner.
pub fn detached_daemon_relauncher(exe: PathBuf, data_dir: PathBuf) -> DaemonRelauncher {
    Arc::new(move || {
        bistre_crypto::containment::spawn_detached_daemon(&exe, &data_dir)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "spawn"))
    })
}
