//! Path-opening policy, two-stage child-environment scrubbing, and CWD-excluding
//! trusted system binary resolution (`D1-06`).

use std::collections::BTreeMap;
#[cfg(feature = "desktop-host")]
use std::io::Write as _;
use std::path::{Path, PathBuf};

use bistre_crypto::fs_confinement::normalize_windows_verbatim;
#[cfg(feature = "desktop-host")]
use bistre_crypto::fs_confinement::{ConfinedOpen, is_path_reparse_or_symlink, open_confined};
#[cfg(feature = "desktop-host")]
use bistre_crypto::pipe_identity::restrict_path_owner_only;
#[cfg(feature = "desktop-host")]
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
#[cfg(feature = "desktop-host")]
use tokio::process::Command;

/// Returns `true` when `segment` matches a Windows DOS reserved device name (`CON`, `PRN`, `AUX`,
/// `NUL`, `COM0..9`, `LPT0..9`), including extensions, trailing dots/spaces, or NTFS ADS (`:`).
#[must_use]
pub fn is_windows_reserved_device_name(segment: &str) -> bool {
    let before_ads = segment.split(':').next().unwrap_or(segment);
    let cleaned = before_ads.trim().trim_end_matches(['.', ' ']);
    let stem = cleaned.split('.').next().unwrap_or(cleaned);
    let upper = stem.to_ascii_uppercase();
    matches!(upper.as_str(), "CON" | "PRN" | "AUX" | "NUL")
        || upper
            .strip_prefix("COM")
            .or_else(|| upper.strip_prefix("LPT"))
            .is_some_and(|rest| rest.len() == 1 && rest.bytes().all(|b| b.is_ascii_digit()))
}

const UNTRUSTED_WINDOWS_ENV_ALLOWLIST: &[&str] = &[
    "SystemRoot",
    "WINDIR",
    "USERPROFILE",
    "TEMP",
    "TMP",
    "PATH",
    "PATHEXT",
];

const UNTRUSTED_UNIX_ENV_EXACT: &[&str] = &["PATH", "HOME", "TMPDIR", "LANG", "TERM"];

const BLOCKED_OVERLAY_EXACT: &[&str] = &[
    "LD_PRELOAD",
    "LD_LIBRARY_PATH",
    "LD_AUDIT",
    "NODE_OPTIONS",
    "PYTHONPATH",
    "PYTHONSTARTUP",
    "PERL5OPT",
    "RUBYOPT",
    "BASH_ENV",
    "ENV",
    "IFS",
];

/// Returns `true` when `path` must never be handed to the OS opener: NT/UNC paths, NTFS
/// Alternate Data Streams, reserved DOS device names, or any blocked executable/script extension
/// (including after stripping Windows trailing dots/spaces) (`D1-06`).
#[must_use]
pub(crate) fn is_blocked_open_path_with(path: &str, blocked_extensions: &[&str]) -> bool {
    let trimmed = path.trim();
    if trimmed.is_empty() || trimmed.contains('\0') || crate::net::is_windows_unc_path(trimmed) {
        return true;
    }
    let after_drive = if trimmed.len() >= 2
        && trimmed
            .as_bytes()
            .first()
            .is_some_and(u8::is_ascii_alphabetic)
        && trimmed.as_bytes().get(1) == Some(&b':')
    {
        trimmed.get(2..).unwrap_or("")
    } else {
        trimmed
    };
    if after_drive.contains(':') {
        return true;
    }
    let leaf = after_drive
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or(after_drive);
    if is_windows_reserved_device_name(leaf) {
        return true;
    }
    let clean_leaf = leaf.trim_end_matches(['.', ' ']);
    if clean_leaf.is_empty() {
        return false;
    }
    let Some((_, ext)) = clean_leaf.rsplit_once('.') else {
        return false;
    };
    blocked_extensions
        .iter()
        .any(|blocked| blocked.eq_ignore_ascii_case(ext))
}

/// Returns `true` when `key` is forbidden in Stage-2 user-configured child env overlays.
#[must_use]
pub fn is_blocked_overlay_env_key(key: &str) -> bool {
    let trimmed = key.trim();
    if trimmed.is_empty() || trimmed.contains('=') || trimmed.contains('\0') {
        return true;
    }
    let upper = trimmed.to_ascii_uppercase();
    upper.starts_with("BISTRE_")
        || upper.starts_with("DYLD_")
        || upper.starts_with("LD_")
        || BLOCKED_OVERLAY_EXACT.contains(&upper.as_str())
}

/// Returns `true` when `key` belongs to the Stage-1 minimal OS baseline allowlist.
#[must_use]
pub fn is_untrusted_baseline_env_key(key: &str, windows: bool) -> bool {
    if windows {
        UNTRUSTED_WINDOWS_ENV_ALLOWLIST
            .iter()
            .any(|allowed| allowed.eq_ignore_ascii_case(key))
    } else {
        UNTRUSTED_UNIX_ENV_EXACT.contains(&key) || key.starts_with("LC_")
    }
}

/// Pure two-stage untrusted child environment builder for deterministic verification.
#[must_use]
pub fn build_untrusted_env_map<I, K, V>(
    host_env: I,
    overlay: &BTreeMap<String, String>,
    windows: bool,
) -> BTreeMap<String, String>
where
    I: IntoIterator<Item = (K, V)>,
    K: AsRef<str>,
    V: AsRef<str>,
{
    let mut out = BTreeMap::new();
    for (k, v) in host_env {
        let key = k.as_ref();
        if is_untrusted_baseline_env_key(key, windows) {
            out.insert(key.to_owned(), v.as_ref().to_owned());
        }
    }
    for (k, v) in overlay {
        if !is_blocked_overlay_env_key(k) && !v.contains('\0') {
            out.insert(k.clone(), v.clone());
        }
    }
    out
}

/// Pure desktop-host environment builder: retains GUI/session variables while scrubbing secrets.
#[must_use]
pub fn build_desktop_host_env_map<I, K, V>(
    host_env: I,
    scrubbed_exact: &[&str],
    scrubbed_suffixes: &[&str],
) -> BTreeMap<String, String>
where
    I: IntoIterator<Item = (K, V)>,
    K: AsRef<str>,
    V: AsRef<str>,
{
    let mut out = BTreeMap::new();
    for (k, v) in host_env {
        let key = k.as_ref();
        let upper = key.to_ascii_uppercase();
        let drop_var = upper.starts_with("BISTRE_")
            || scrubbed_exact.iter().any(|s| s.eq_ignore_ascii_case(key))
            || scrubbed_suffixes.iter().any(|s| upper.ends_with(s));
        if !drop_var {
            out.insert(key.to_owned(), v.as_ref().to_owned());
        }
    }
    out
}

/// Stage 1: clears inherited env and copies only the minimal OS baseline allowlist.
#[cfg(feature = "desktop-host")]
pub(crate) fn apply_untrusted_child_env(cmd: &mut Command) {
    cmd.env_clear();
    for (k, v) in std::env::vars_os() {
        let key = k.to_string_lossy();
        if is_untrusted_baseline_env_key(&key, cfg!(windows)) {
            cmd.env(&k, &v);
        }
    }
}

/// Stage 2: overlays explicit user-configured variables while blocking loader/interpreter
/// injection and internal `BISTRE_*` keys.
#[cfg(feature = "desktop-host")]
pub fn apply_user_env_overlay(cmd: &mut Command, overlay: &BTreeMap<String, String>) {
    for (k, v) in overlay {
        if is_blocked_overlay_env_key(k) || v.contains('\0') {
            tracing::warn!(key = %k, "blocked unsafe user env overlay key");
            continue;
        }
        cmd.env(k, v);
    }
}

pub fn canonicalize_norm(path: &Path) -> Option<PathBuf> {
    match std::fs::canonicalize(path) {
        Ok(c) => Some(normalize_windows_verbatim(c)),
        Err(_) => None,
    }
}

pub fn canonicalize_or_normalize(path: &Path) -> PathBuf {
    canonicalize_norm(path).unwrap_or_else(|| normalize_windows_verbatim(path.to_path_buf()))
}

fn normalized_cwd() -> Option<PathBuf> {
    match std::env::current_dir() {
        Ok(cwd) => Some(canonicalize_or_normalize(&cwd)),
        Err(_) => None,
    }
}

fn same_dir(a: &Path, b: &Path) -> bool {
    let (na, nb) = (canonicalize_or_normalize(a), canonicalize_or_normalize(b));
    if cfg!(windows) {
        na.to_string_lossy()
            .eq_ignore_ascii_case(&nb.to_string_lossy())
    } else {
        na == nb
    }
}

fn is_executable_file(path: &Path) -> bool {
    let Ok(meta) = std::fs::metadata(path) else {
        return false;
    };
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        meta.is_file() && (meta.permissions().mode() & 0o111 != 0)
    }
    #[cfg(not(unix))]
    {
        meta.is_file()
    }
}

/// Resolves a bare trusted system executable (`cmd.exe`, `taskkill.exe`, `git`, `sh`, `kill`,
/// etc.) to an absolute path, strictly excluding relative `PATH` entries and the current working
/// directory.
#[must_use]
pub fn resolve_trusted_system_exe(exe: &str) -> Option<PathBuf> {
    let trimmed = exe.trim();
    if trimmed.is_empty()
        || trimmed.contains(['/', '\\', ':', '\0'])
        || trimmed.starts_with('.')
        || trimmed.contains("..")
    {
        return None;
    }
    #[cfg(windows)]
    {
        let file_name = if trimmed.to_ascii_lowercase().ends_with(".exe") {
            trimmed.to_owned()
        } else {
            format!("{trimmed}.exe")
        };
        if let Some(sys_root) = std::env::var_os("SystemRoot") {
            let sys32 = PathBuf::from(&sys_root).join("System32");
            let direct = sys32.join(&file_name);
            if is_executable_file(&direct) {
                return Some(direct);
            }
            if file_name.eq_ignore_ascii_case("powershell.exe") {
                let ps = sys32
                    .join("WindowsPowerShell")
                    .join("v1.0")
                    .join("powershell.exe");
                if is_executable_file(&ps) {
                    return Some(ps);
                }
            }
        }
        search_trusted_path(&file_name)
    }
    #[cfg(not(windows))]
    {
        if let Some(found) = search_trusted_path(trimmed) {
            return Some(found);
        }
        for dir in ["/usr/bin", "/bin", "/usr/sbin", "/sbin"] {
            let candidate = Path::new(dir).join(trimmed);
            if is_executable_file(&candidate) {
                return Some(candidate);
            }
        }
        None
    }
}

fn search_trusted_path(file_name: &str) -> Option<PathBuf> {
    let path_var = std::env::var_os("PATH")?;
    let cwd = normalized_cwd();
    for dir in std::env::split_paths(&path_var) {
        if !dir.is_absolute() {
            continue;
        }
        if let Some(ref cur) = cwd
            && same_dir(&dir, cur)
        {
            continue;
        }
        let candidate = dir.join(file_name);
        if is_executable_file(&candidate)
            && (!cfg!(windows) || !is_windows_app_exec_alias(&candidate))
        {
            return Some(candidate);
        }
    }
    None
}

/// Returns `true` when `path` points into a Windows Store `WindowsApps` directory (`AppExecAlias`
/// or MSIX) whose grandchildren escape Win32 Job Object containment.
#[must_use]
pub fn is_windows_app_exec_alias(path: &Path) -> bool {
    path.to_string_lossy()
        .split(['\\', '/'])
        .any(|segment| segment.eq_ignore_ascii_case("windowsapps"))
}

/// Finds a containable non-MSIX `pwsh.exe` (PowerShell 7+) on Windows.
pub(crate) fn containable_pwsh_path() -> Option<&'static Path> {
    #[cfg(not(windows))]
    {
        None
    }
    #[cfg(windows)]
    {
        static PWSH: std::sync::LazyLock<Option<PathBuf>> = std::sync::LazyLock::new(|| {
            let ok_file = |p: &Path| {
                std::fs::metadata(p).is_ok_and(|m| m.is_file()) && !is_windows_app_exec_alias(p)
            };
            if let Some(path) = std::env::var_os("PATH")
                && let Some(c) = std::env::split_paths(&path)
                    .filter(|d| d.is_absolute())
                    .map(|d| d.join("pwsh.exe"))
                    .find(|c| ok_file(c))
            {
                return Some(c);
            }
            if let Some(pf) = std::env::var_os("ProgramFiles")
                && let Some(c) = ["PowerShell\\7\\pwsh.exe", "PowerShell\\7-preview\\pwsh.exe"]
                    .into_iter()
                    .map(|sub| PathBuf::from(&pf).join(sub))
                    .find(|c| ok_file(c))
            {
                return Some(c);
            }
            std::env::var_os("LOCALAPPDATA")
                .map(|local| PathBuf::from(local).join("Programs\\PowerShell\\7\\pwsh.exe"))
                .filter(|c| ok_file(c))
        });
        PWSH.as_deref()
    }
}

/// Finds Windows PowerShell 5.1 (`powershell.exe`) as a containable fallback before `cmd.exe`.
pub(crate) fn containable_powershell_path() -> Option<&'static Path> {
    #[cfg(not(windows))]
    {
        None
    }
    #[cfg(windows)]
    {
        static POWERSHELL: std::sync::LazyLock<Option<PathBuf>> = std::sync::LazyLock::new(|| {
            let ok_file = |p: &Path| {
                std::fs::metadata(p).is_ok_and(|m| m.is_file()) && !is_windows_app_exec_alias(p)
            };
            if let Some(sys_root) = std::env::var_os("SystemRoot") {
                let canonical = PathBuf::from(sys_root)
                    .join("System32")
                    .join("WindowsPowerShell")
                    .join("v1.0")
                    .join("powershell.exe");
                if ok_file(&canonical) {
                    return Some(canonical);
                }
            }
            let path = std::env::var_os("PATH")?;
            std::env::split_paths(&path)
                .filter(|d| d.is_absolute())
                .map(|dir| dir.join("powershell.exe"))
                .find(|candidate| ok_file(candidate))
        });
        POWERSHELL.as_deref()
    }
}

/// Validates and canonicalizes a local file path before handing it to the OS opener (`D1-06`).
#[cfg(feature = "desktop-host")]
pub(crate) fn checked_open_file_path(path: &str) -> BistreResult<PathBuf> {
    let refused = || BistreError::with_detail(DiagnosticKey::InvalidInput, "open_file_refused");
    let file = Path::new(path);
    if crate::process_util::is_blocked_open_path(path)
        || !file.is_absolute()
        || !matches!(is_path_reparse_or_symlink(file), Ok(false))
        || !std::fs::symlink_metadata(file)
            .is_ok_and(|m| m.is_file() && !m.file_type().is_symlink())
    {
        return Err(refused());
    }
    let canon = normalize_windows_verbatim(std::fs::canonicalize(file).map_err(|_| refused())?);
    if crate::process_util::is_blocked_open_path(&canon.to_string_lossy()) {
        return Err(refused());
    }
    Ok(canon)
}

/// Writes a private `0600`/owner-only `O_EXCL` chime WAV file inside a private user dir (`D1-06`).
#[cfg(feature = "desktop-host")]
pub(crate) fn write_private_chime_wav(dir: &Path, name: &str, wav: &[u8]) -> BistreResult<()> {
    std::fs::create_dir_all(dir).map_err(|err| {
        BistreError::with_detail(DiagnosticKey::StorageIoError, format!("chime_dir:{err}"))
    })?;
    restrict_path_owner_only(dir)?;
    let (mut f, _) = open_confined(
        dir,
        Path::new(name),
        ConfinedOpen::CreateNew { private: true },
    )
    .map_err(|err| {
        BistreError::with_detail(DiagnosticKey::StorageIoError, format!("chime_create:{err}"))
    })?;
    f.write_all(wav).and_then(|()| f.sync_all()).map_err(|err| {
        BistreError::with_detail(DiagnosticKey::StorageIoError, format!("chime_write:{err}"))
    })
}

#[cfg(test)]
#[path = "path_policy_tests.rs"]
mod tests;
