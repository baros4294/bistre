//! Centralized child-process creation (`AGENTS.md` §7, enforced by `just guard`).
//!
//! Every Bistre child process is created through [`no_window_command`]:
//! - Windows: `CREATE_NO_WINDOW` (`0x0800_0000`) so consoles never flash or steal focus.
//! - Unix: the child leads its own process group so a timeout kills the whole tree.
//! - `stdin` is null and `kill_on_drop(true)` is set, so dropped futures never leak children.
//! - Lifetime containment (`bistre_crypto::containment`): Linux/Android children get
//!   `PR_SET_PDEATHSIG(SIGKILL)`; on Windows [`spawn_contained`] assigns every child to the
//!   process-wide `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` (+ `DIE_ON_UNHANDLED_EXCEPTION`) Job Object, so a crashed Bistre never
//!   leaves tool, hook, or git children running. Spawning goes through [`spawn_contained`]
//!   (`clippy.toml` bans direct `spawn` / `output` / `status`).
//!
//! The Windows shell prefers `pwsh -NoLogo -NoProfile -NonInteractive -OutputFormat Text`
//! (falling back to `cmd /C`), with `#< CLIXML` stderr decoded back into plain text.

use std::ffi::OsStr;
use std::path::{Path, PathBuf};
use std::process::{Output, Stdio};
use std::time::Duration;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use tokio::process::Command;

pub use crate::platform::contained_child::{
    ChildContainment, ContainedChild, ContainedStderr, ContainedStdin, ContainedStdioConfig,
    ContainedStdout, spawn_contained, spawn_contained_with_stdio,
};
pub use crate::platform::path_policy::{
    apply_user_env_overlay, build_desktop_host_env_map, build_untrusted_env_map,
    is_blocked_overlay_env_key, is_untrusted_baseline_env_key, is_windows_app_exec_alias,
    resolve_trusted_system_exe, resolve_trusted_system_exe as find_on_path,
};
use crate::platform::path_policy::{containable_powershell_path, containable_pwsh_path};

/// Win32 `CREATE_NO_WINDOW` process creation flag.
pub const CREATE_NO_WINDOW: u32 = 0x0800_0000;

const SCRUBBED_ENV_VARS_ARRAY: [&str; 1 + bistre_crypto::env_scrub::SCRUBBED_EXACT_ENV_VARS.len()] = {
    let mut vars = [""; 1 + bistre_crypto::env_scrub::SCRUBBED_EXACT_ENV_VARS.len()];
    if let Some((first, rest)) = vars.split_first_mut() {
        *first = "BISTRE_VAULT_PASSPHRASE";
        rest.copy_from_slice(bistre_crypto::env_scrub::SCRUBBED_EXACT_ENV_VARS);
    }
    vars
};

/// Environment variables never inherited by tool, hook, MCP, or subagent children.
pub const SCRUBBED_ENV_VARS: &[&str] = &SCRUBBED_ENV_VARS_ARRAY;

fn should_scrub_child_env_key(key: &OsStr) -> bool {
    let u = key.to_string_lossy().to_ascii_uppercase();
    let s = bistre_crypto::env_scrub::SCRUBBED_ENV_SUFFIXES;
    u.starts_with("BISTRE_") || u.ends_with("_PASSPHRASE") || s.iter().any(|x| u.ends_with(x))
}

/// Removes sensitive Bistre, provider, cloud, and dynamic-linker variables from `cmd`.
pub(crate) fn scrub_child_env(cmd: &mut Command) {
    for var in SCRUBBED_ENV_VARS {
        cmd.env_remove(var);
    }
    for (k, _) in std::env::vars_os().filter(|(k, _)| should_scrub_child_env_key(k)) {
        cmd.env_remove(&k);
    }
}

/// Shell used for a user/agent-supplied command line.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ShellKind {
    Pwsh,
    PowerShell,
    Cmd,
    Sh,
}

impl ShellKind {
    /// Stable lowercase shell name for prompts, tool descriptions, and diagnostics.
    #[must_use]
    pub const fn display_name(self) -> &'static str {
        match self {
            Self::Pwsh => "pwsh",
            Self::PowerShell => "powershell",
            Self::Cmd => "cmd",
            Self::Sh => "sh",
        }
    }

    /// Whether this shell uses PowerShell syntax and may emit `#< CLIXML` on stderr.
    #[must_use]
    pub const fn is_powershell(self) -> bool {
        matches!(self, Self::Pwsh | Self::PowerShell)
    }
}

fn build_contained_command(program: impl AsRef<OsStr>, desktop_host_env: bool) -> Command {
    #[expect(
        clippy::disallowed_methods,
        reason = "Single audited construction site; every other crate path goes through this helper."
    )]
    let mut cmd = Command::new(program);
    cmd.stdin(Stdio::null()).kill_on_drop(true);
    #[cfg(windows)]
    cmd.creation_flags(CREATE_NO_WINDOW);
    #[cfg(unix)]
    cmd.process_group(0);
    contain_with_parent(cmd.as_std_mut());
    if desktop_host_env {
        scrub_child_env(&mut cmd);
    } else {
        crate::platform::path_policy::apply_untrusted_child_env(&mut cmd);
    }
    cmd
}

/// The ONLY constructor for untrusted child processes (agent shell, hooks, MCP, subagents):
/// clears inherited env to the minimal OS baseline allowlist (`A-021`) and starts suspended on
/// Windows so [`spawn_contained`] assigns the Job Object before child code runs (`A-131`).
pub fn no_window_command(program: impl AsRef<OsStr>) -> Command {
    build_contained_command(program, false)
}

/// Constructor for OS desktop-host helpers (`xdg-open`, `zenity`, `notify-send`, `pkexec`, audio
/// players): retains GUI/session variables while scrubbing Bistre and provider secrets (`A-021`).
pub fn desktop_host_command(program: impl AsRef<OsStr>) -> Command {
    build_contained_command(program, true)
}

/// Ties a `std::process::Command` child's lifetime to Bistre's on Linux/Android
/// (`PR_SET_PDEATHSIG(SIGKILL)`); a no-op elsewhere (Windows uses [`spawn_contained`]).
#[cfg(any(target_os = "linux", target_os = "android"))]
pub fn contain_with_parent(cmd: &mut std::process::Command) {
    bistre_crypto::containment::kill_with_parent(cmd);
}

/// Ties a `std::process::Command` child's lifetime to Bistre's on Linux/Android
/// (`PR_SET_PDEATHSIG(SIGKILL)`); a no-op elsewhere (Windows uses [`spawn_contained`]).
#[cfg(not(any(target_os = "linux", target_os = "android")))]
pub fn contain_with_parent(_cmd: &mut std::process::Command) {}

/// Win32 `CREATE_NEW_PROCESS_GROUP`: a console Ctrl+C in the app never reaches the child.
#[cfg(windows)]
const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
/// Win32 `CREATE_BREAKAWAY_FROM_JOB`: the child leaves a job the app itself was started in.
#[cfg(windows)]
const CREATE_BREAKAWAY_FROM_JOB: u32 = 0x0100_0000;

/// The daemon, `bistre-daemon --active-scoped --data-dir <dir>`: it must outlive the window so
/// runs survive closing it (ADR-0003), and bounds its own life by exiting once no app is
/// attached and no work is live.
pub fn spawn_detached_daemon(exe: &Path, data_dir: &Path) -> std::io::Result<()> {
    let args = [
        OsStr::new("--active-scoped"),
        OsStr::new("--data-dir"),
        data_dir.as_os_str(),
    ];
    spawn_detached(exe, &args)
}

/// The only children that are NOT contained, because they must outlive the window: the daemon
/// and an update's installer or relaunched app (Spec 10). Each gets no window, its own process
/// group, no parent-death signal, no kill-on-close job, and no provider keys.
pub fn spawn_detached(exe: &Path, args: &[&OsStr]) -> std::io::Result<()> {
    spawn_detached_with_env(exe, args, &[])
}

/// Like [`spawn_detached`], also passing non-secret `extra_env` variables (for example a Linux
/// Wayland `XDG_ACTIVATION_TOKEN` when relaunching the UI from the system tray).
pub fn spawn_detached_with_env(
    exe: &Path,
    args: &[&OsStr],
    extra_env: &[(&str, &str)],
) -> std::io::Result<()> {
    let build = || {
        #[expect(
            clippy::disallowed_methods,
            reason = "Audited: these children must outlive the app, so they skip the contained helpers."
        )]
        let mut cmd = Command::new(exe);
        cmd.args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .kill_on_drop(false);
        scrub_child_env(&mut cmd);
        for (k, v) in extra_env {
            if !is_blocked_overlay_env_key(k) && !v.contains('\0') {
                cmd.env(k, v);
            }
        }
        #[cfg(unix)]
        {
            cmd.process_group(0);
        }
        cmd
    };
    #[cfg(windows)]
    {
        // Breaking away is refused inside a job that does not allow it; then start it plainly.
        let mut cmd = build();
        cmd.creation_flags(CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP | CREATE_BREAKAWAY_FROM_JOB);
        #[expect(
            clippy::disallowed_methods,
            reason = "Audited detached spawn; containment would kill it with the window."
        )]
        let first = cmd.spawn();
        if first.is_ok() {
            return first.map(drop);
        }
        let mut cmd = build();
        cmd.creation_flags(CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP);
        #[expect(
            clippy::disallowed_methods,
            reason = "Audited detached spawn; containment would kill it with the window."
        )]
        let child = cmd.spawn();
        child.map(drop)
    }
    #[cfg(not(windows))]
    {
        // tokio reaps the exited child in the background, so it never lingers as a zombie.
        let mut cmd = build();
        #[expect(
            clippy::disallowed_methods,
            reason = "Audited detached spawn; containment would kill it with the window."
        )]
        let child = cmd.spawn();
        child.map(drop)
    }
}

/// Picks the platform shell for a command line.
pub fn preferred_shell() -> ShellKind {
    if !cfg!(windows) {
        ShellKind::Sh
    } else if containable_pwsh_path().is_some() {
        ShellKind::Pwsh
    } else if containable_powershell_path().is_some() {
        ShellKind::PowerShell
    } else {
        ShellKind::Cmd
    }
}

/// Builds a no-window shell command for `script` using `kind`, rooted at `cwd`.
pub fn shell_command(kind: ShellKind, script: &str, cwd: &Path) -> Command {
    const PWSH: &[&str] = &[
        "-NoLogo",
        "-NoProfile",
        "-NonInteractive",
        "-OutputFormat",
        "Text",
        "-Command",
    ];
    let to_buf = Path::to_path_buf;
    let (preferred, fallback, args): (Option<PathBuf>, &str, &[&str]) = match kind {
        ShellKind::Pwsh => (containable_pwsh_path().map(to_buf), "pwsh", PWSH),
        ShellKind::PowerShell => (
            containable_powershell_path().map(to_buf),
            "powershell",
            PWSH,
        ),
        ShellKind::Cmd => (resolve_trusted_system_exe("cmd"), "cmd.exe", &["/C"]),
        ShellKind::Sh => (resolve_trusted_system_exe("sh"), "/bin/sh", &["-c"]),
    };
    let mut cmd = preferred
        .or_else(|| resolve_trusted_system_exe(fallback))
        .map_or_else(|| no_window_command(fallback), no_window_command);
    cmd.args(args)
        .arg(script)
        .current_dir(cwd)
        .env("PYTHONUNBUFFERED", "1");
    cmd
}

/// Decodes PowerShell `#< CLIXML` serialized error streams back into plain text lines.
/// Non-CLIXML input is returned unchanged.
pub fn decode_clixml(stderr: &str) -> String {
    const MAP: &[(&str, &str)] = &[
        ("_x000D__x000A_", "\n"),
        ("_x000A_", "\n"),
        ("_x000D_", ""),
        ("_x0009_", "\t"),
        ("&lt;", "<"),
        ("&gt;", ">"),
        ("&quot;", "\""),
        ("&apos;", "'"),
        ("&amp;", "&"),
    ];
    let Some(mut rest) = stderr.trim_start().strip_prefix("#< CLIXML") else {
        return stderr.to_owned();
    };
    let mut out = String::new();
    while let Some((_, after)) = rest.split_once("<S S=\"Error\">")
        && let Some((chunk, next)) = after.split_once("</S>")
    {
        out.push_str(
            &MAP.iter()
                .fold(chunk.to_owned(), |s, (a, b)| s.replace(a, b)),
        );
        rest = next;
    }
    if out.is_empty() {
        stderr
    } else {
        out.trim_end()
    }
    .to_owned()
}

/// Per-stream capture cap for [`run_bounded`]; output beyond it is drained and discarded so a
/// chatty child can never block on a full pipe or grow Bistre's memory without bound (`A-132`).
pub const MAX_CAPTURE_BYTES: u64 = 8 * 1024 * 1024;

async fn capture_pipe<R: tokio::io::AsyncRead + Unpin>(
    pipe: Option<R>,
    progress: Option<tokio::sync::mpsc::Sender<Vec<u8>>>,
) -> std::io::Result<Vec<u8>> {
    use tokio::io::AsyncReadExt;

    let Some(mut pipe) = pipe else {
        return Ok(Vec::new());
    };
    let (mut buf, mut chunk) = (Vec::new(), vec![0_u8; 8 * 1024]);
    let cap = usize::try_from(MAX_CAPTURE_BYTES).unwrap_or(usize::MAX);
    while buf.len() < cap {
        let end = pipe.read(&mut chunk).await?.min(cap - buf.len());
        let Some(slice) = chunk.get(..end).filter(|s| !s.is_empty()) else {
            return Ok(buf);
        };
        buf.extend_from_slice(slice);
        if let Some(tx) = &progress
            && tx.try_send(slice.to_vec()).is_err()
        {
            tracing::trace!("progress channel full; output still captured");
        }
    }
    tokio::io::copy(&mut pipe, &mut tokio::io::sink()).await?;
    Ok(buf)
}

/// Spawns `cmd`, waits up to `timeout`, and on expiry kills the whole process tree while the root
/// is still alive (so the tree walk can find every descendant) before reaping it.
pub async fn run_bounded(cmd: Command, timeout: Duration) -> BistreResult<Output> {
    run_bounded_with_progress(cmd, timeout, None).await
}

/// [`run_bounded`], also sending each piece of stdout and stderr to `progress` as it arrives
/// (a long shell command shows its output while it runs). A slow reader loses progress
/// copies, never output.
pub async fn run_bounded_with_progress(
    mut cmd: Command,
    timeout: Duration,
    progress: Option<tokio::sync::mpsc::Sender<Vec<u8>>>,
) -> BistreResult<Output> {
    let wait_err = |_| BistreError::with_detail(DiagnosticKey::InternalError, "process_wait");
    let (mut child, containment) =
        spawn_contained_with_stdio(&mut cmd, ContainedStdioConfig::PIPED_OUTPUT)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "process_spawn"))?;
    let (pid, out, err) = (child.id(), child.stdout.take(), child.stderr.take());
    let io_fut = async {
        tokio::join!(
            child.wait(),
            capture_pipe(out, progress.clone()),
            capture_pipe(err, progress)
        )
    };
    if let Ok((status, stdout, stderr)) = tokio::time::timeout(timeout, io_fut).await {
        return Ok(Output {
            status: status.map_err(wait_err)?,
            stdout: stdout.map_err(wait_err)?,
            stderr: stderr.map_err(wait_err)?,
        });
    }
    if let Some(pid) = pid.filter(|_| !containment.kill_tree()) {
        kill_process_tree(pid).await;
    }
    if child.kill().await.is_err() {
        tracing::debug!("timed-out child already exited before the final kill");
    }
    Err(BistreError::with_detail(
        DiagnosticKey::ProviderRequestFailed,
        "process_timeout",
    ))
}

/// Best-effort kill of `pid` and all of its descendants (no `unsafe`, no extra crates).
pub async fn kill_process_tree(pid: u32) {
    #[cfg(unix)]
    if !bistre_crypto::containment::kill_process_group(pid) {
        tracing::debug!(pid, "process group already exited before kill_process_tree");
    }
    #[cfg(not(unix))]
    {
        let mut killer = resolve_trusted_system_exe("taskkill")
            .map_or_else(|| no_window_command("taskkill.exe"), no_window_command);
        killer.args(["/PID", &pid.to_string(), "/T", "/F"]);
        let Ok((mut child, _guard)) = spawn_contained(&mut killer) else {
            tracing::warn!("process tree killer could not be spawned");
            return;
        };
        if tokio::time::timeout(Duration::from_secs(5), child.wait())
            .await
            .is_err()
        {
            tracing::warn!("process tree killer timed out");
        }
    }
}

/// Executable / script extensions that Bistre never hands to the OS shell "open" verb (`D1-06`).
pub const BLOCKED_OPEN_EXTENSIONS: &[&str] = &[
    "exe", "com", "bat", "cmd", "ps1", "psm1", "vbs", "vbe", "js", "jse", "wsf", "wsh", "msi",
    "msp", "scr", "pif", "cpl", "hta", "jar", "lnk", "url", "reg", "inf", "dll", "sys", "drv",
    "msc", "sh", "bash", "appimage", "desktop", "command", "pkg", "dmg", "apk", "msix", "appx",
    "py", "rb", "pl", "scf", "svg", "chm", "iso", "vhd", "vhdx", "html", "htm", "xlsm",
];

/// Returns `true` when `path` must never be opened by the OS (executables, scripts, shortcuts,
/// NTFS ADS, reserved DOS device names, or NT/UNC network paths) (`D1-06`, `A-130`).
pub fn is_blocked_open_path(path: &str) -> bool {
    crate::platform::path_policy::is_blocked_open_path_with(path, BLOCKED_OPEN_EXTENSIONS)
}

/// Validates a link before handing it to the OS browser: only an `http` or `https` URL with a
/// host and no user name or password. Any other scheme would hand the opener a local file or
/// another app's handler.
pub fn validate_web_link(url: &str) -> BistreResult<reqwest::Url> {
    let refused = || BistreError::with_detail(DiagnosticKey::InvalidInput, "web_link_refused");
    let link = reqwest::Url::parse(url.trim()).map_err(|_| refused())?;
    let ok = matches!(link.scheme(), "http" | "https")
        && link.host_str().is_some_and(|h| !h.is_empty())
        && link.username().is_empty()
        && link.password().is_none();
    ok.then_some(link).ok_or_else(refused)
}

#[cfg(test)]
#[path = "process_util_tests.rs"]
mod tests;
