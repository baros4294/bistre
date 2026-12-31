//! Synthetic 300-chat fixture seeding, binary resolution, and isolated scratch setup.

use std::fs;
use std::path::{Path, PathBuf};

use crate::io_util::{create_scratch_dir, path_is_file, run_program, warn_stderr};
use crate::size_check::TargetPlatform;

/// Number of synthetic chat threads seeded before desktop perf probes.
pub const PERF_SYNTHETIC_CHATS: usize = 300;

/// Isolated per-probe scratch workspace that stops `bistre-daemon` and deletes files on drop.
pub(super) struct PerfScratch {
    daemon_path: PathBuf,
    pub(super) data_dir: PathBuf,
    pub(super) scratch_root: PathBuf,
}

impl PerfScratch {
    /// Creates an isolated scratch directory and seeds `PERF_SYNTHETIC_CHATS` threads.
    pub(super) fn prepare(daemon_path: &Path, prefix: &str) -> Result<Self, String> {
        let scratch_root = create_scratch_dir(prefix)?;
        let data_dir = scratch_root.join("data");
        let scratch = Self {
            daemon_path: daemon_path.to_path_buf(),
            data_dir,
            scratch_root,
        };
        seed_scratch_data(&scratch.daemon_path, &scratch.data_dir)?;
        Ok(scratch)
    }
}

impl Drop for PerfScratch {
    fn drop(&mut self) {
        let data_str = self.data_dir.to_string_lossy();
        if let Err(err) = run_program(&self.daemon_path, &["--stop", "--data-dir", &data_str]) {
            warn_stderr(&format!("failed to stop scratch bistre-daemon: {err}"));
        }
        if let Err(err) = fs::remove_dir_all(&self.scratch_root)
            && err.kind() != std::io::ErrorKind::NotFound
        {
            warn_stderr(&format!(
                "failed to remove perf scratch dir {}: {err}",
                self.scratch_root.display()
            ));
        }
    }
}

/// Resolves and verifies the daemon and desktop app binaries for release or profile probes.
pub(super) fn resolve_perf_binaries(
    repo_root: &Path,
    platform: TargetPlatform,
    profile_mode: bool,
) -> Result<(PathBuf, PathBuf), String> {
    let daemon_path = desktop_daemon_path(repo_root, platform);
    let (app_path, label) = if profile_mode {
        (desktop_profile_app_path(repo_root, platform), "profile")
    } else {
        (desktop_release_app_path(repo_root, platform), "release")
    };
    if !path_is_file(&daemon_path) {
        return Err(format!(
            "missing release bistre-daemon binary at {}",
            daemon_path.display()
        ));
    }
    if !path_is_file(&app_path) {
        return Err(format!(
            "missing {label} desktop app binary at {}",
            app_path.display()
        ));
    }
    Ok((daemon_path, app_path))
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

pub(super) fn resolve_desktop_app_env(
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
